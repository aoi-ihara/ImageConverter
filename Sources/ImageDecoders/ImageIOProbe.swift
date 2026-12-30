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
    let lower = (rawName ?? "").lowercased()
    let primaries: ColorPrimaries
    if lower.contains("p3") || lower.contains("displayp3") {
      primaries = .displayP3
    } else if lower.contains("2020") || lower.contains("2100") || lower.contains("bt.2020") {
      primaries = .bt2020
    } else if lower.contains("srgb") || lower.contains("709") || lower.contains("generic rgb") {
      primaries = .srgb
    } else if cs?.copyICCData() != nil || cs?.model == .rgb {
      primaries = .other
    } else if profileName != nil {
      primaries = .other
    } else {
      primaries = .unknown
    }

    let transfer: TransferFunction
    let looksHDR = lower.contains("pq") || lower.contains("hlg") || lower.contains("bt.2100")
      || lower.contains("2100")
    if lower.contains("pq") {
      transfer = .pq
    } else if lower.contains("hlg") {
      transfer = .hlg
    } else if CGColorSpaceUsesITUR_2100TF(cs ?? CGColorSpaceCreateDeviceRGB()) {
      transfer = looksHDR ? .pq : .unknown
    } else if lower.contains("linear") {
      transfer = .linear
    } else if lower.contains("srgb") || lower.contains("p3") || lower.contains("2020")
      || lower.contains("709")
    {
      transfer = .sRGB
    } else if cs?.model == .rgb || profileName != nil {
      transfer = .unknown
    } else {
      transfer = .unknown
    }

    let white: WhitePoint
    switch primaries {
    case .srgb, .displayP3, .bt2020: white = .d65
    default: white = .unknown
    }

    let icc = cs?.copyICCData() as Data?
    let iccSize = icc?.count ?? 0
    return ColorSpaceInfo(
      name: rawName, primaries: primaries, whitePoint: white, transfer: transfer,
      iccProfile: icc, iccProfileSize: iccSize, cicp: nil)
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
    let color = colorInfo(image: image, properties: props, data: data)
    let alphaInfo = image.alphaInfo
    let alpha = !(alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast)
    let bitDepth = (props[kCGImagePropertyDepth] as? Int) ?? image.bitsPerComponent
    let iso = auxInfo(source, kCGImageAuxiliaryDataTypeISOGainMap)
    let apple = auxInfo(source, kCGImageAuxiliaryDataTypeHDRGainMap)
    let hasGainMap = iso != nil || apple != nil
    let hdrRendition: CGImage? =
      hasGainMap
      ? CGImageSourceCreateImageAtIndex(
        source, 0,
        [
          kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR,
          kCGImageSourceShouldAllowFloat: true,
        ] as CFDictionary)
      : nil
    let gainInfo = hasGainMap ? gainMapInfo(source: source, hdrImage: hdrRendition) : GainMapInfo()
    let directHDR =
      CGColorSpaceUsesITUR_2100TF(image.colorSpace ?? CGColorSpaceCreateDeviceRGB())
      || color.transfer == .pq || color.transfer == .hlg
      || image.contentHeadroom > 1
      || (image.bitmapInfo.contains(.floatComponents) && image.calculatedContentHeadroom > 1)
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
    } else if directHDR && image.contentHeadroom > 1 {
      headroom = Double(image.contentHeadroom)
      stops = log2(Double(image.contentHeadroom))
    } else if directHDR && image.calculatedContentHeadroom > 1 {
      headroom = Double(image.calculatedContentHeadroom)
      stops = log2(Double(image.calculatedContentHeadroom))
    }
    let orientation = meta.orientation
    let rotated = (5...8).contains(orientation)
    return ImageDescriptor(
      codec: codec, width: w, height: h, displayWidth: rotated ? h : w,
      displayHeight: rotated ? w : h, bitDepth: bitDepth, alpha: alpha, color: color,
      dynamicRange: isHDR ? .hdr : .sdr, hdrRepresentation: representation, headroom: headroom,
      headroomStops: stops, gainMap: gainInfo, metadata: meta.info, frameCount: 1,
      fileSize: data.count)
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

  static func decode(_ data: Data, descriptor: ImageDescriptor, maxPixels: Int) throws
    -> DecodedImage
  {
    guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else {
      throw Failure("invalid or unsupported input")
    }
    guard CGImageSourceGetCount(source) == 1 else {
      throw Failure("multi-image, animated or multi-page input is not supported")
    }
    let metadata = SourceMetadata(source: source)
    guard
      let original = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { throw Failure("invalid or multi-image input") }
    guard
      original.width == descriptor.width, original.height == descriptor.height,
      original.width * original.height <= maxPixels
    else { throw Failure("input exceeds decode budget or dimensions changed") }
    let hasAlpha = descriptor.alpha
    if descriptor.gainMap.present {
      let baseImage: CGImage
      if descriptor.color.transfer.isHDR || original.contentHeadroom > 1 {
        baseImage = try rendition(
          source, request: kCGImageSourceDecodeToSDR, expectedWidth: original.width,
          expectedHeight: original.height)
      } else {
        baseImage = original
      }
      let hdrImage = try rendition(
        source, request: kCGImageSourceDecodeToHDR, expectedWidth: original.width,
        expectedHeight: original.height)
      let base = try ImageConversion.renderCGImageToLinear(baseImage, hasAlpha: hasAlpha)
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
    let base = try ImageConversion.renderCGImageToLinear(original, hasAlpha: hasAlpha)
    return DecodedImage(descriptor: descriptor, base: base, metadata: metadata)
  }
}
