import CoreGraphics
import Foundation
import ImageCore
import ImageIO
import ImageProcessing

enum ImageIOProbe {
  static func colorInfo(image: CGImage, properties: NSDictionary, data: Data) -> ColorSpaceInfo {
    let cs = image.colorSpace
    let profileName = properties[kCGImagePropertyProfileName] as? String
    let rawName = (cs?.name as String?) ?? profileName
    let icc = cs?.copyICCData() as Data?
    if let icc, !icc.isEmpty {
      let analysis = ICCProfile.analyze(icc)
      if analysis.isClassifiable {
        return ColorSpaceInfo(
          name: rawName ?? analysis.descriptionText, primaries: analysis.primaries,
          whitePoint: analysis.whitePoint, transfer: analysis.transfer, iccProfile: icc,
          iccProfileSize: icc.count, cicp: nil)
      }
      if analysis.isValid, analysis.isRGB {
        // A valid RGB profile whose primaries/transfer/white point cannot be
        // identified is still usable through ColorSync/Core Image, but must
        // never be reported as sRGB. Preserve it as an explicit custom profile.
        return ColorSpaceInfo(
          name: rawName ?? analysis.descriptionText, primaries: .other,
          whitePoint: .unknown, transfer: .unknown, iccProfile: icc,
          iccProfileSize: icc.count, cicp: nil)
      }
      // Invalid or non-RGB profile: report unknown rather than guessing sRGB.
      return ColorSpaceInfo(
        name: rawName, primaries: .unknown, whitePoint: .unknown, transfer: .unknown,
        iccProfile: icc, iccProfileSize: icc.count, cicp: nil)
    }

    let lower = (rawName ?? "").lowercased()
    let primaries: ColorPrimaries
    if lower.contains("p3") || lower.contains("displayp3") {
      primaries = .displayP3
    } else if lower.contains("2020") || lower.contains("2100") || lower.contains("bt.2020") {
      primaries = .bt2020
    } else if lower.contains("srgb") || lower.contains("709") {
      primaries = .srgb
    } else {
      primaries = .unknown
    }

    let transfer: TransferFunction
    if lower.contains("pq") {
      transfer = .pq
    } else if lower.contains("hlg") {
      transfer = .hlg
    } else if lower.contains("linear") {
      transfer = .linear
    } else if lower.contains("709") || lower.contains("2020") && !lower.contains("srgb") {
      transfer = .bt709
    } else if lower.contains("srgb") || lower.contains("p3") || lower.contains("2020")
      || lower.contains("709") || lower.contains("2100")
    {
      transfer = primaries == .unknown ? .unknown : .sRGB
    } else {
      transfer = .unknown
    }

    let white: WhitePoint
    switch primaries {
    case .srgb, .displayP3, .bt2020:
      white = .d65
    default:
      white = .unknown
    }
    return ColorSpaceInfo(
      name: rawName, primaries: primaries, whitePoint: white, transfer: transfer,
      iccProfile: nil, iccProfileSize: 0, cicp: nil)
  }

  private static func auxInfo(
    _ source: CGImageSource, _ type: CFString
  ) -> (format: GainMapFormat, dict: [String: Any])? {
    guard
      let raw = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type),
      let dict = raw as? [String: Any]
    else { return nil }
    let format: GainMapFormat =
      (type as String) == (kCGImageAuxiliaryDataTypeISOGainMap as String) ? .iso21496_1 : .apple
    return (format, dict)
  }

  /// Older Image I/O versions can expose an Apple auxiliary plane but
  /// return the SDR primary for the HDR decode request. Honor explicit
  /// single-channel Adobe signaling when that plane has an hdrgm description.
  private struct ScalarGain {
    let stops: Double
    let minimum, maximum, gamma, offsetSDR, offsetHDR: Float

    init?(_ source: CGImageSource) throws {
      guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
        let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]
      else { return nil }
      var fields: [String: String] = [:]
      for tag in tags where CGImageMetadataTagCopyNamespace(tag) as String?
        == "http://ns.adobe.com/hdr-gain-map/1.0/"
      {
        guard let key = CGImageMetadataTagCopyName(tag) as String? else { continue }
        guard let value = CGImageMetadataTagCopyValue(tag) as? String else {
          throw Failure("non-scalar hdrgm field \(key) is unsupported")
        }
        fields[key] = value
      }
      guard let capacity = fields["HDRCapacityMax"] else { return nil }
      func scalar(_ key: String, _ fallback: Float) throws -> Float {
        guard let text = fields[key] else { return fallback }
        guard let value = Float(text), value.isFinite, abs(value) <= 32 else {
          throw Failure("invalid gain map field \(key)")
        }
        return value
      }
      guard fields["Version"] == "1.0", fields["BaseRenditionIsHDR"]?.lowercased() != "true",
        let value = Double(capacity), value.isFinite, value > 0, value <= 32
      else { throw Failure("unsupported hdrgm base or capacity") }
      stops = value
      minimum = try scalar("GainMapMin", 0)
      maximum = try scalar("GainMapMax", 1)
      gamma = try scalar("Gamma", 1)
      offsetSDR = try scalar("OffsetSDR", 1.0 / 64)
      offsetHDR = try scalar("OffsetHDR", 1.0 / 64)
      guard minimum <= maximum, gamma > 0, offsetSDR >= 0, offsetHDR >= 0 else {
        throw Failure("invalid hdrgm gain parameters")
      }
    }

    func reconstruct(_ base: PixelImage, source: CGImageSource) throws -> PixelImage {
      guard let aux = auxInfo(source, kCGImageAuxiliaryDataTypeHDRGainMap),
        let bytes = aux.dict[kCGImageAuxiliaryDataInfoData as String] as? Data,
        let desc = aux.dict[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any],
        let width = desc["Width"] as? Int, let height = desc["Height"] as? Int,
        let stride = desc["BytesPerRow"] as? Int,
        desc["PixelFormat"] as? Int == 0x4c303038,  // L008
        width > 0, height > 0, width <= base.width, height <= base.height,
        stride >= width, height <= bytes.count / stride
      else { throw Failure("unsupported or truncated hdrgm auxiliary data") }
      var result = base
      // Sample the scalar plane at pixel centers, before exponentiation.
      func sample(_ x: Int, _ y: Int) -> Float {
        Float(bytes[min(height - 1, max(0, y)) * stride + min(width - 1, max(0, x))]) / 255
      }
      for y in 0..<base.height {
        let v = (Float(y) + 0.5) * Float(height) / Float(base.height) - 0.5
        let j = Int(floor(v)), dy = v - Float(j)
        for x in 0..<base.width {
          let u = (Float(x) + 0.5) * Float(width) / Float(base.width) - 0.5
          let i = Int(floor(u)), dx = u - Float(i)
          let top = sample(i, j) * (1 - dx) + sample(i + 1, j) * dx
          let bottom = sample(i, j + 1) * (1 - dx) + sample(i + 1, j + 1) * dx
          let weight = powf(top * (1 - dy) + bottom * dy, 1 / gamma)
          let gain = exp2f(minimum + weight * (maximum - minimum))
          let offset = (y * base.width + x) * 4
          for c in offset..<(offset + 3) {
            result.rgba[c] = max(0, (base.rgba[c] + offsetSDR) * gain - offsetHDR)
          }
        }
      }
      return result
    }
  }

  static func gainMapInfo(
    source: CGImageSource, hdrImage: CGImage?
  ) -> GainMapInfo {
    let iso = auxInfo(source, kCGImageAuxiliaryDataTypeISOGainMap)
    let apple = auxInfo(source, kCGImageAuxiliaryDataTypeHDRGainMap)
    guard let found = iso ?? apple else { return GainMapInfo() }
    var info = GainMapInfo(present: true, format: found.format)
    if let desc = found.dict[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any]
      ?? found.dict[kCGImageAuxiliaryDataInfoDataDescription as String] as? NSDictionary
        as? [String: Any]
    {
      func intValue(_ keys: [String]) -> Int? {
        for k in keys {
          if let v = desc[k] as? Int { return v }
          if let v = desc[k] as? NSNumber { return v.intValue }
        }
        return nil
      }
      info.width = intValue(["Width", "PixelWidth", "width", "pixelWidth"])
      info.height = intValue(["Height", "PixelHeight", "height", "pixelHeight"])
      info.bitDepth = intValue(["BitsPerComponent", "Depth", "bitDepth"])
      if info.bitDepth == nil && desc["PixelFormat"] as? Int == 0x4c303038 {
        info.bitDepth = 8
      }
    }
    if let hdr = hdrImage {
      info.alternateTransfer = colorInfo(
        image: hdr, properties: [:], data: Data()
      ).transfer
      info.alternatePrimaries = colorInfo(
        image: hdr, properties: [:], data: Data()
      ).primaries
      if hdr.contentHeadroom > 1 {
        info.headroomStops = log2(Double(hdr.contentHeadroom))
      }
    }
    return info
  }

  static func probe(_ data: Data, maxPixels: Int = 100_000_000) throws -> ImageDescriptor {
    try prepare(data, maxPixels: maxPixels).descriptor
  }

  static func prepare(
    _ data: Data, maxPixels: Int = 100_000_000
  ) throws -> (descriptor: ImageDescriptor, context: DecodeContext) {
    guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else {
      throw Failure("invalid or unsupported input")
    }
    guard CGImageSourceGetCount(source) == 1 else {
      throw Failure("multi-image, animated or multi-page input is not supported")
    }
    guard
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
      let w = props[kCGImagePropertyPixelWidth] as? Int,
      let h = props[kCGImagePropertyPixelHeight] as? Int,
      w > 0, h > 0, w <= maxPixels / max(1, h)
    else { throw Failure("invalid or oversized input") }
    guard
      let image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { throw Failure("invalid or multi-image input") }
    let codec = CodecDetector.detect(data)
    guard CodecDetector.isSupportedInput(codec) else {
      throw Failure("unsupported input format")
    }
    let meta = SourceMetadata(source: source)
    var color = colorInfo(image: image, properties: props, data: data)
    var containerDepth: Int?
    let embeddedICC: Data?
    let signal: CICP?
    switch codec {
    case .png:
      try PNGColorSignaling.validate(data)
      embeddedICC = try PNGColorSignaling.iccProfile(data)
      signal = PNGColorSignaling.cicp(data)
    case .heic, .heif:
      let primary = try HEIFColorSignaling(data)
      containerDepth = primary.bitDepth
      embeddedICC = primary.icc
      signal = primary.cicp
    default:
      embeddedICC = nil
      signal = nil
    }
    if let embeddedICC {
      let analysis = ICCProfile.analyze(embeddedICC)
      if analysis.isValid, analysis.isRGB, analysis.isClassifiable {
        color = ColorSpaceInfo(
          name: analysis.descriptionText ?? analysis.primaries.displayName,
          primaries: analysis.primaries, whitePoint: analysis.whitePoint,
          transfer: analysis.transfer, iccProfile: embeddedICC,
          iccProfileSize: embeddedICC.count, cicp: nil)
      } else {
        color = ColorSpaceInfo(
          name: analysis.descriptionText ?? "custom ICC",
          primaries: analysis.isValid && analysis.isRGB ? .other : .unknown,
          whitePoint: .unknown, transfer: .unknown, iccProfile: embeddedICC,
          iccProfileSize: embeddedICC.count, cicp: nil)
      }
    } else if let signal, signal.hasColorPrimaries && signal.hasTransferCharacteristics {
      if color.primaries != .unknown && color.primaries != .other,
        color.primaries != ColorPrimaries(cicp: signal.colorPrimaries)
      {
        throw Failure("decoded primaries conflict with container color signaling")
      }
      if color.transfer != .unknown, color.transfer != TransferFunction(cicp: signal.transferCharacteristics) {
        throw Failure("decoded transfer conflicts with container color signaling")
      }
      // The profile returned by Image I/O here is synthesized from the
      // container. Keep raw CICP as the authoritative signal.
      color = ColorSpaceInfo(
        name: color.name, primaries: .unknown, whitePoint: .unknown, transfer: .unknown)
    }
    if let signal {
      color = try ColorSignaling.reconcile(color, cicp: signal, container: codec.displayName)
    }
    if codec == .png && data.count >= 25 {
      containerDepth = Int(data[24])  // IHDR bit depth, before Image I/O expansion.
    }
    let alphaInfo = image.alphaInfo
    let alpha = !(alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast)
    let bitDepth = containerDepth ?? (props[kCGImagePropertyDepth] as? Int) ?? image.bitsPerComponent
    let iso = auxInfo(source, kCGImageAuxiliaryDataTypeISOGainMap)
    let apple = auxInfo(source, kCGImageAuxiliaryDataTypeHDRGainMap)
    let hasGainMap = iso != nil || apple != nil
    let scalar = try iso == nil && apple != nil ? ScalarGain(source) : nil
    let hdrRendition: CGImage? =
      (scalar == nil && (hasGainMap || color.transfer.isHDR))
      ? CGImageSourceCreateImageAtIndex(
        source, 0,
        [
          kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR,
          kCGImageSourceShouldAllowFloat: true,
        ] as CFDictionary)
      : nil
    var gainInfo = hasGainMap ? gainMapInfo(source: source, hdrImage: hdrRendition) : GainMapInfo()
    if let scalar {
      gainInfo.alternateTransfer = .linear
      gainInfo.alternatePrimaries = .bt2020
      gainInfo.headroomStops = scalar.stops
    }
    let directHDR =
      CGColorSpaceUsesITUR_2100TF(image.colorSpace ?? CGColorSpaceCreateDeviceRGB())
      || color.transfer == .pq || color.transfer == .hlg
      || image.contentHeadroom > 1
      || (image.bitmapInfo.contains(.floatComponents) && image.calculatedContentHeadroom > 1)
    if hasGainMap && directHDR {
      let stops = gainInfo.headroomStops ?? log2(Double(image.contentHeadroom))
      guard stops.isFinite, stops > 0 else { throw Failure("HDR base lacks valid headroom") }
      gainInfo.baseHeadroomStops = stops
      gainInfo.headroomStops = 0
      gainInfo.alternateTransfer = .sRGB
      gainInfo.alternatePrimaries = color.primaries
    }
    let isHDR = directHDR || hasGainMap
    let representation: HDRRepresentation
    if hasGainMap {
      representation = gainInfo.format == .apple ? .appleGainMap : .isoGainMap
    } else if directHDR {
      switch color.transfer {
      case .pq: representation = .pq
      case .hlg: representation = .hlg
      default: representation = .unknown
      }
    } else {
      representation = .sdr
    }
    var headroom: Double?
    var stops: Double?
    if hasGainMap, let s = gainInfo.headroomStops, s > 0 {
      stops = s
      headroom = pow(2, s)
    } else if directHDR, let hdr = hdrRendition, hdr.contentHeadroom > 1 {
      // The default and explicitly requested HDR decodes can have different
      // white levels. Measure the same rendition that is converted below.
      headroom = Double(hdr.contentHeadroom)
      stops = log2(Double(hdr.contentHeadroom))
    } else if directHDR && image.contentHeadroom > 1 {
      headroom = Double(image.contentHeadroom)
      stops = log2(Double(image.contentHeadroom))
    } else if directHDR && image.calculatedContentHeadroom > 1 {
      headroom = Double(image.calculatedContentHeadroom)
      stops = log2(Double(image.calculatedContentHeadroom))
    }
    let orientation = meta.orientation
    let rotated = (5...8).contains(orientation)
    let descriptor = ImageDescriptor(
      codec: codec, width: w, height: h, displayWidth: rotated ? h : w,
      displayHeight: rotated ? w : h, bitDepth: bitDepth, alpha: alpha, color: color,
      dynamicRange: isHDR ? .hdr : .sdr, hdrRepresentation: representation, headroom: headroom,
      headroomStops: stops, gainMap: gainInfo, metadata: meta.info, frameCount: 1,
      fileSize: data.count)
    let context = DecodeContext(
      codec: codec, source: source, image: image, hdrImage: hdrRendition, metadata: meta)
    return (descriptor, context)
  }

  private static func rendition(
    _ source: CGImageSource, request: CFString, expectedWidth: Int, expectedHeight: Int
  ) throws -> CGImage {
    let opts =
      [kCGImageSourceDecodeRequest: request as Any, kCGImageSourceShouldAllowFloat: true]
      as CFDictionary
    guard
      let image = CGImageSourceCreateImageAtIndex(source, 0, opts),
      image.width == expectedWidth, image.height == expectedHeight
    else { throw Failure("HDR/SDR rendition unavailable") }
    return image
  }

  static func decode(
    _ data: Data, descriptor: ImageDescriptor, maxPixels: Int,
    context: DecodeContext? = nil
  ) throws -> DecodedImage {
    guard !data.isEmpty else { throw Failure("invalid or unsupported input") }
    let source: CGImageSource
    let original: CGImage
    let baseMeta: SourceMetadata
    if let context, context.codec != .avif, let cachedSource = context.source,
      let cachedImage = context.image
    {
      source = cachedSource
      original = cachedImage
      baseMeta = context.metadata ?? SourceMetadata(source: cachedSource)
    } else {
      guard let created = CGImageSourceCreateWithData(data as CFData, nil) else {
        throw Failure("invalid or unsupported input")
      }
      guard CGImageSourceGetCount(created) == 1 else {
        throw Failure("multi-image, animated or multi-page input is not supported")
      }
      source = created
      baseMeta = SourceMetadata(source: created)
      guard
        let createdImage = CGImageSourceCreateImageAtIndex(
          created, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary),
        CGImageSourceGetStatusAtIndex(created, 0) == .statusComplete
      else { throw Failure("invalid or multi-image input") }
      original = createdImage
    }
    let metadata = baseMeta.overridingOrientation(descriptor.orientation)
    guard
      original.width == descriptor.width, original.height == descriptor.height,
      original.width * original.height <= maxPixels
    else { throw Failure("input exceeds decode budget or dimensions changed") }
    let hasAlpha = descriptor.alpha
    if descriptor.gainMap.present {
      let baseImage: CGImage
      if descriptor.color.transfer.isHDR || original.contentHeadroom > 1 {
        // The context does not retain an SDR rendition separately; decode it
        // only when the source rendition itself is HDR.
        baseImage = try rendition(
          source, request: kCGImageSourceDecodeToSDR, expectedWidth: original.width,
          expectedHeight: original.height)
      } else {
        baseImage = original
      }
      let base = try ImageConversion.renderCGImageToLinear(baseImage, hasAlpha: hasAlpha)
      if descriptor.gainMap.format == .apple, let scalar = try ScalarGain(source) {
        let hdr = try scalar.reconstruct(base, source: source)
        return DecodedImage(
          descriptor: descriptor, base: base, alternateHDR: hdr,
          gainMap: GainMapData(info: descriptor.gainMap), metadata: metadata)
      }
      let hdrImage: CGImage
      if let cached = context?.hdrImage, cached.width == original.width,
        cached.height == original.height
      {
        hdrImage = cached
      } else {
        hdrImage = try rendition(
          source, request: kCGImageSourceDecodeToHDR, expectedWidth: original.width,
          expectedHeight: original.height)
      }
      guard hdrImage.width == original.width, hdrImage.height == original.height else {
        throw Failure("gain map HDR rendition size mismatch")
      }
      let hdr = try ImageConversion.renderCGImageToLinear(hdrImage, hasAlpha: hasAlpha)
      var info = descriptor.gainMap
      if info.headroomStops == nil, hdrImage.contentHeadroom > 1 {
        info.headroomStops = log2(Double(hdrImage.contentHeadroom))
      }
      var updated = descriptor
      updated.gainMap = info
      return DecodedImage(
        descriptor: updated, base: base, alternateHDR: hdr,
        gainMap: GainMapData(info: info), metadata: metadata)
    }
    let pixels: CGImage
    if descriptor.color.transfer.isHDR {
      pixels = try context?.hdrImage ?? rendition(
        source, request: kCGImageSourceDecodeToHDR, expectedWidth: original.width,
        expectedHeight: original.height)
      guard pixels.width == original.width, pixels.height == original.height else {
        throw Failure("direct HDR rendition dimensions changed")
      }
    } else {
      pixels = original
    }
    let base = try ImageConversion.renderCGImageToLinear(pixels, hasAlpha: hasAlpha)
    return DecodedImage(descriptor: descriptor, base: base, metadata: metadata)
  }
}
