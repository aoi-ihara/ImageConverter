import CAVIF
import CoreGraphics
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageIO
import ImageProcessing

enum AVIFDecoder {
  private static func metadata(
    _ data: Data, exif: Data, xmp: Data, icc: Data, colorName: String?
  ) -> SourceMetadata {
    let source = CGImageSourceCreateWithData(data as CFData, nil)
    let props = source.flatMap {
      CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as NSDictionary?
    } ?? [:]
    let cgMeta = source.flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
    return SourceMetadata(
      properties: props, cgMetadata: cgMeta,
      orientation: props[kCGImagePropertyOrientation] as? Int ?? 1,
      exifRaw: exif.isEmpty ? nil : exif, xmpRaw: xmp.isEmpty ? nil : xmp,
      iccData: icc.isEmpty ? nil : icc, colorSpaceName: colorName)
  }

  private static func displayOrientation(
    metadata: SourceMetadata, angle: Int, transformFlags: UInt32
  ) -> Int {
    if metadata.orientation != 1 { return metadata.orientation }
    // Infer an EXIF-equivalent orientation when only AVIF transforms exist.
    let rotated =
      transformFlags & UInt32(AVIF_TRANSFORM_IROT.rawValue) != 0 && angle % 2 == 1
    let mirrored = transformFlags & UInt32(AVIF_TRANSFORM_IMIR.rawValue) != 0
    if !mirrored && !rotated { return 1 }
    if !mirrored {
      switch angle {
      case 1: return 8
      case 2: return 3
      case 3: return 6
      default: return 1
      }
    }
    return metadata.orientation
  }

  static func probe(_ data: Data, maxPixels: Int = 100_000_000) throws -> ImageDescriptor {
    struct Raw {
      var width: Int
      var height: Int
      var depth: Int
      var alpha: Bool
      var cp: UInt16
      var tc: UInt16
      var mc: UInt16
      var exif: Data
      var xmp: Data
      var icc: Data
      var angle: Int
      var flags: UInt32
      var gain: GainMapInfo
      var hasGainMap: Bool
    }
    let raw: Raw = try AVIFSupport.read(data, full: false, maxPixels: maxPixels) { image, alpha in
      let i = image.pointee
      guard i.width > 0, i.height > 0,
        Int(i.width) <= maxPixels / max(1, Int(i.height))
      else { throw Failure("input exceeds decode budget") }
      var gain = GainMapInfo()
      var hasGainMap = false
      if let gm = i.gainMap, validMap(gm) != 0 {
        let map = gm.pointee
        hasGainMap = true
        gain = GainMapInfo(
          present: true, format: .iso21496_1,
          width: map.image.map { Int($0.pointee.width) },
          height: map.image.map { Int($0.pointee.height) },
          bitDepth: map.image.map { Int($0.pointee.depth) },
          headroomStops: Double(map.alternateHdrHeadroom.n) / Double(map.alternateHdrHeadroom.d),
          baseHeadroomStops: Double(map.baseHdrHeadroom.n) / Double(map.baseHdrHeadroom.d),
          alternateTransfer: TransferFunction(cicp: map.altTransferCharacteristics),
          alternatePrimaries: ColorPrimaries(cicp: map.altColorPrimaries),
          alternateCICP: CICP(
            colorPrimaries: map.altColorPrimaries,
            transferCharacteristics: map.altTransferCharacteristics,
            matrixCoefficients: map.altMatrixCoefficients))
      }
      return Raw(
        width: Int(i.width), height: Int(i.height), depth: Int(i.depth), alpha: alpha,
        cp: i.colorPrimaries, tc: i.transferCharacteristics, mc: i.matrixCoefficients,
        exif: AVIFSupport.payload(i.exif), xmp: AVIFSupport.payload(i.xmp),
        icc: AVIFSupport.payload(i.icc), angle: Int(i.irot.angle),
        flags: UInt32(i.transformFlags), gain: gain, hasGainMap: hasGainMap)
    }
    let meta = metadata(data, exif: raw.exif, xmp: raw.xmp, icc: raw.icc, colorName: nil)
    let orientation = displayOrientation(
      metadata: meta, angle: raw.angle, transformFlags: raw.flags)
    let cp = ColorPrimaries(cicp: raw.cp)
    let tf = TransferFunction(cicp: raw.tc)
    var color = ColorSpaceInfo(
      name: cp == .unknown ? nil : cp.displayName,
      primaries: cp,
      whitePoint: cp == .srgb || cp == .displayP3 || cp == .bt2020 ? .d65 : .unknown,
      transfer: tf,
      iccProfile: raw.icc.isEmpty ? nil : raw.icc,
      iccProfileSize: raw.icc.count,
      cicp: CICP(
        colorPrimaries: raw.cp, transferCharacteristics: raw.tc, matrixCoefficients: raw.mc))
    if tf == .unknown, !raw.icc.isEmpty,
      let imageIO = try? ImageIOProbe.probe(data, maxPixels: maxPixels)
    {
      color.name = imageIO.color.name
      color.primaries = imageIO.color.primaries
      color.transfer = imageIO.color.transfer
      color.whitePoint = imageIO.color.whitePoint
    }
    let directHDR = tf == .pq || tf == .hlg
    let isHDR = directHDR || raw.hasGainMap
    let representation: HDRRepresentation
    if raw.hasGainMap {
      representation = .isoGainMap
    } else if tf == .pq {
      representation = .pq
    } else if tf == .hlg {
      representation = .hlg
    } else if directHDR {
      representation = .unknown
    } else {
      representation = .sdr
    }
    let stops = raw.hasGainMap ? raw.gain.headroomStops : nil
    let headroom = stops.map { pow(2, $0) }
    let rotated = (5...8).contains(orientation)
    var gainInfo = raw.gain
    if gainInfo.present {
      gainInfo.headroomStops = stops
      gainInfo.alternateTransfer = gainInfo.alternateTransfer ?? .pq
      gainInfo.alternatePrimaries = gainInfo.alternatePrimaries ?? .bt2020
    }
    return ImageDescriptor(
      codec: .avif, width: raw.width, height: raw.height,
      displayWidth: rotated ? raw.height : raw.width,
      displayHeight: rotated ? raw.width : raw.height,
      bitDepth: raw.depth, alpha: raw.alpha, color: color,
      dynamicRange: isHDR ? .hdr : .sdr, hdrRepresentation: representation,
      headroom: headroom, headroomStops: stops, gainMap: gainInfo, metadata: meta.info,
      frameCount: 1, fileSize: data.count)
  }

  private static func basePixels(
    _ image: AVIFImagePointer, primaries: ColorPrimaries, transfer: TransferFunction,
    hasAlpha: Bool
  ) throws -> PixelImage {
    let pixels = try Pixels(image)
    try AVIFSupport.check(avifImageYUVToRGB(image, &pixels.rgb))
    pixels.rgb.ignoreAlpha = hasAlpha ? 0 : 1
    let width = Int(pixels.rgb.width)
    let height = Int(pixels.rgb.height)
    guard let base = pixels.rgb.pixels else { throw Failure("missing AVIF RGB pixels") }
    let count = width * height
    let ptr = UnsafeRawPointer(base).assumingMemoryBound(to: UInt16.self)
    var rgba = [Float](repeating: 0, count: count * 4)
    for i in 0..<count {
      let o = i * 4
      let r = Float(ptr[o]) / 65535
      let g = Float(ptr[o + 1]) / 65535
      let b = Float(ptr[o + 2]) / 65535
      let rgb = ColorMath.decodeRGB(
        r, g, b, primaries: primaries, transfer: transfer)
      rgba[o] = rgb.0
      rgba[o + 1] = rgb.1
      rgba[o + 2] = rgb.2
      rgba[o + 3] = hasAlpha ? Float(ptr[o + 3]) / 65535 : 1
    }
    return PixelImage(width: width, height: height, rgba: rgba, hasAlpha: hasAlpha)
  }

  static func decode(_ data: Data, descriptor: ImageDescriptor, maxPixels: Int) throws
    -> DecodedImage
  {
    // A custom ICC profile without usable CICP is decoded through Image I/O so
    // Core Image/ColorSync performs the profile conversion.
    let cp = descriptor.color.primaries
    let tf = descriptor.color.transfer
    let usableCICP =
      (cp == .srgb || cp == .displayP3 || cp == .bt2020)
      && (tf == .sRGB || tf == .bt709 || tf == .linear || tf == .pq || tf == .hlg)
    if !usableCICP, descriptor.color.hasICC {
      return try ImageIOProbe.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    }

    struct Values {
      var base: PixelImage
      var alternate: PixelImage?
      var gainInfo: GainMapInfo
      var metadata: SourceMetadata
    }
    let values: Values = try AVIFSupport.read(data, full: true, maxPixels: maxPixels) {
      image, alpha in
      let i = image.pointee
      guard Int(i.width) * Int(i.height) <= maxPixels else {
        throw Failure("input exceeds decode budget")
      }
      if let map = i.gainMap?.pointee, let plane = map.image?.pointee,
        Int(plane.width) * Int(plane.height) > maxPixels
      {
        throw Failure("gain map exceeds decode budget")
      }
      let baseTF = TransferFunction(cicp: i.transferCharacteristics)
      let baseCP = ColorPrimaries(cicp: i.colorPrimaries)
      let effectiveCP: ColorPrimaries =
        (baseCP == .srgb || baseCP == .displayP3 || baseCP == .bt2020)
        ? baseCP : (baseTF == .pq || baseTF == .hlg ? .bt2020 : .srgb)
      let effectiveTF: TransferFunction =
        baseTF == .unknown ? .sRGB : baseTF
      let base = try basePixels(
        image, primaries: effectiveCP, transfer: effectiveTF, hasAlpha: alpha)
      var alternate: PixelImage?
      var gainInfo = descriptor.gainMap
      if let map = i.gainMap {
        guard validMap(map) != 0 else { throw Failure("invalid gain map") }
        let mapValue = map.pointee
        let fraction = mapValue.alternateHdrHeadroom
        let stops = Float(fraction.n) / Float(fraction.d)
        gainInfo = GainMapInfo(
          present: true, format: .iso21496_1,
          width: mapValue.image.map { Int($0.pointee.width) },
          height: mapValue.image.map { Int($0.pointee.height) },
          bitDepth: mapValue.image.map { Int($0.pointee.depth) },
          headroomStops: Double(fraction.n) / Double(fraction.d),
          baseHeadroomStops: Double(mapValue.baseHdrHeadroom.n)
            / Double(mapValue.baseHdrHeadroom.d),
          alternateTransfer: TransferFunction(cicp: mapValue.altTransferCharacteristics),
          alternatePrimaries: ColorPrimaries(cicp: mapValue.altColorPrimaries),
          alternateCICP: CICP(
            colorPrimaries: mapValue.altColorPrimaries,
            transferCharacteristics: mapValue.altTransferCharacteristics,
            matrixCoefficients: mapValue.altMatrixCoefficients))
        var rgb = avifRGBImage()
        avifRGBImageSetDefaults(&rgb, image)
        rgb.depth = 16
        defer { avifRGBImageFreePixels(&rgb) }
        var diag = avifDiagnostics()
        try AVIFSupport.check(
          avifImageApplyGainMap(
            image, map, stops, 9, 16, &rgb, nil, &diag))
        guard let raw = rgb.pixels else { throw Failure("gain map reconstruction failed") }
        let width = Int(rgb.width), height = Int(rgb.height)
        let count = width * height
        let ptr = UnsafeRawPointer(raw).assumingMemoryBound(to: UInt16.self)
        var rgba = [Float](repeating: 0, count: count * 4)
        for p in 0..<count {
          let o = p * 4
          let r = ColorMath.pqToLinear(Float(ptr[o]) / 65535)
          let g = ColorMath.pqToLinear(Float(ptr[o + 1]) / 65535)
          let b = ColorMath.pqToLinear(Float(ptr[o + 2]) / 65535)
          rgba[o] = r
          rgba[o + 1] = g
          rgba[o + 2] = b
          rgba[o + 3] = alpha ? Float(ptr[o + 3]) / 65535 : 1
        }
        alternate = PixelImage(width: width, height: height, rgba: rgba, hasAlpha: alpha)
      }
      let meta = metadata(
        data, exif: AVIFSupport.payload(i.exif), xmp: AVIFSupport.payload(i.xmp),
        icc: AVIFSupport.payload(i.icc), colorName: descriptor.color.name)
      return Values(base: base, alternate: alternate, gainInfo: gainInfo, metadata: meta)
    }
    var desc = descriptor
    desc.gainMap = values.gainInfo
    if values.alternate != nil, let stops = values.gainInfo.headroomStops {
      desc.headroomStops = stops
      desc.headroom = pow(2, stops)
    }
    return DecodedImage(
      descriptor: desc, base: values.base, alternateHDR: values.alternate,
      gainMap: values.gainInfo.present ? GainMapData(info: values.gainInfo) : nil,
      metadata: values.metadata)
  }
}

