import CAVIF
import CoreGraphics
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageIO
import ImageProcessing

enum AVIFDecoder {
  private static func metadata(
    _ data: Data, exif: Data, xmp: Data, icc: Data, colorName: String?,
    orientationOverride: Int? = nil
  ) -> SourceMetadata {
    let source = CGImageSourceCreateWithData(data as CFData, nil)
    let props = source.flatMap {
      CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as NSDictionary?
    } ?? [:]
    let cgMeta = source.flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
    let base = SourceMetadata(
      properties: props, cgMetadata: cgMeta,
      orientation: props[kCGImagePropertyOrientation] as? Int ?? 1,
      exifRaw: exif.isEmpty ? nil : exif, xmpRaw: xmp.isEmpty ? nil : xmp,
      iccData: icc.isEmpty ? nil : icc, colorSpaceName: colorName)
    if let orientationOverride {
      return base.overridingOrientation(orientationOverride)
    }
    return base
  }

  /// Canonical EXIF orientation (1...8) represented by AVIF irot/imir boxes.
  /// Transform order is irot followed by imir, matching ISO/IEC 23008-12.
  static func transformOrientation(angle: Int, axis: Int, transformFlags: UInt32) -> Int {
    let hasRot = transformFlags & UInt32(AVIF_TRANSFORM_IROT.rawValue) != 0
    let hasMir = transformFlags & UInt32(AVIF_TRANSFORM_IMIR.rawValue) != 0
    let a = hasRot ? ((angle % 4) + 4) % 4 : 0
    if !hasRot && !hasMir { return 1 }
    if !hasMir {
      switch a {
      case 1: return 8
      case 2: return 3
      case 3: return 6
      default: return 1
      }
    }
    if hasMir && !hasRot {
      return axis == 1 ? 2 : 4
    }
    // Both boxes. Compose mirror * rotation; map the dihedral result to EXIF.
    switch (axis, a) {
    case (0, 1): return 5
    case (0, 2): return 2
    case (0, 3): return 7
    case (1, 1): return 7
    case (1, 2): return 4
    case (1, 3): return 5
    default: return axis == 1 ? 2 : 4
    }
  }

  private static func displayOrientation(
    rawExifOrientation: Int?, angle: Int, axis: Int, transformFlags: UInt32
  ) throws -> Int {
    let hasTransform = transformFlags
      & UInt32(AVIF_TRANSFORM_IROT.rawValue | AVIF_TRANSFORM_IMIR.rawValue) != 0
    let transformed = hasTransform
      ? transformOrientation(angle: angle, axis: axis, transformFlags: transformFlags) : 1
    if hasTransform {
      if let exif = rawExifOrientation, exif != 1, transformed != 1, exif != transformed {
        throw Failure("conflicting EXIF orientation and AVIF irot/imir transforms")
      }
      if transformed != 1 { return transformed }
      return rawExifOrientation ?? 1
    }
    return rawExifOrientation ?? 1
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
      var axis: Int
      var flags: UInt32
      var yuvFormat: YUVFormat?
      var gain: GainMapInfo
      var hasGainMap: Bool
    }
    let raw: Raw = try AVIFSupport.read(data, full: false, maxPixels: maxPixels) { image, alpha in
      let i = image.pointee
      guard i.width > 0, i.height > 0,
        Int(i.width) <= maxPixels / max(1, Int(i.height))
      else { throw Failure("input exceeds decode budget") }
      let yuv: YUVFormat?
      switch i.yuvFormat {
      case AVIF_PIXEL_FORMAT_YUV420: yuv = .yuv420
      case AVIF_PIXEL_FORMAT_YUV422: yuv = .yuv422
      case AVIF_PIXEL_FORMAT_YUV444: yuv = .yuv444
      case AVIF_PIXEL_FORMAT_YUV400: yuv = .yuv400
      default: yuv = nil
      }
      var gain = GainMapInfo()
      var hasGainMap = false
      if let gm = i.gainMap {
        guard validMap(gm) != 0 else { throw Failure("invalid AVIF gain map metadata") }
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
        icc: AVIFSupport.payload(i.icc), angle: Int(i.irot.angle), axis: Int(i.imir.axis),
        flags: UInt32(i.transformFlags), yuvFormat: yuv, gain: gain, hasGainMap: hasGainMap)
    }
    let initialMeta = metadata(data, exif: raw.exif, xmp: raw.xmp, icc: raw.icc, colorName: nil)
    let rawExifOrientation = EXIFOrientation.parse(raw.exif)
    let hasTransform = raw.flags
      & UInt32(AVIF_TRANSFORM_IROT.rawValue | AVIF_TRANSFORM_IMIR.rawValue) != 0
    let orientation: Int
    if hasTransform {
      orientation = try displayOrientation(
        rawExifOrientation: rawExifOrientation, angle: raw.angle, axis: raw.axis,
        transformFlags: raw.flags)
    } else {
      orientation =
        rawExifOrientation
        ?? (initialMeta.orientation != 1 ? initialMeta.orientation : 1)
    }
    let meta = initialMeta.overridingOrientation(orientation)

    let cicp = CICP(
      colorPrimaries: raw.cp, transferCharacteristics: raw.tc, matrixCoefficients: raw.mc)
    let cpFromCICP = ColorPrimaries(cicp: raw.cp)
    let tfFromCICP = TransferFunction(cicp: raw.tc)
    let initialColor: ColorSpaceInfo
    if !raw.icc.isEmpty {
      let analysis = ICCProfile.analyze(raw.icc)
      if analysis.isClassifiable {
        initialColor = ColorSpaceInfo(
          name: analysis.descriptionText ?? analysis.primaries.displayName,
          primaries: analysis.primaries, whitePoint: analysis.whitePoint,
          transfer: analysis.transfer, iccProfile: raw.icc, iccProfileSize: raw.icc.count,
          cicp: cicp)
      } else {
        initialColor = ColorSpaceInfo(
          name: analysis.descriptionText ?? "custom ICC", primaries: .other,
          whitePoint: .unknown, transfer: .unknown, iccProfile: raw.icc,
          iccProfileSize: raw.icc.count, cicp: cicp)
      }
    } else {
      initialColor = ColorSpaceInfo(
        name: cpFromCICP == .unknown ? nil : cpFromCICP.displayName,
        primaries: cpFromCICP,
        whitePoint: cpFromCICP == .srgb || cpFromCICP == .displayP3 || cpFromCICP == .bt2020
          ? .d65 : .unknown,
        transfer: tfFromCICP, iccProfile: nil, iccProfileSize: 0, cicp: cicp)
    }
    let color = try ColorSignaling.reconcile(initialColor, cicp: cicp, container: "AVIF")
    let tf = color.transfer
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
    let gainInfo = raw.gain
    let stops = raw.hasGainMap
      ? max(gainInfo.baseHeadroomStops ?? 0, gainInfo.headroomStops ?? 0) : nil
    let headroom = stops.map { pow(2, $0) }
    let rotated = (5...8).contains(orientation)
    return ImageDescriptor(
      codec: .avif, width: raw.width, height: raw.height,
      displayWidth: rotated ? raw.height : raw.width,
      displayHeight: rotated ? raw.width : raw.height,
      bitDepth: raw.depth, alpha: raw.alpha, color: color,
      dynamicRange: isHDR ? .hdr : .sdr, hdrRepresentation: representation,
      headroom: headroom, headroomStops: stops, gainMap: gainInfo, metadata: meta.info,
      frameCount: 1, fileSize: data.count, yuvFormat: raw.yuvFormat)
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
    let matrix = ColorMath.conversionMatrix(from: primaries, to: .bt2020)
    let directMatrix = primaries == .bt2020
    var rgba = [Float](repeating: 0, count: count * 4)
    for i in 0..<count {
      let o = i * 4
      let r = Float(ptr[o]) * (1.0 / 65535.0)
      let g = Float(ptr[o + 1]) * (1.0 / 65535.0)
      let b = Float(ptr[o + 2]) * (1.0 / 65535.0)
      let decoded = ColorMath.decodeTransferRGB(r, g, b, transfer: transfer)
      let rgb = directMatrix ? decoded : ColorMath.applyMatrix(matrix, to: decoded)
      rgba[o] = rgb.0
      rgba[o + 1] = rgb.1
      rgba[o + 2] = rgb.2
      rgba[o + 3] = hasAlpha ? Float(ptr[o + 3]) * (1.0 / 65535.0) : 1
    }
    return PixelImage(width: width, height: height, rgba: rgba, hasAlpha: hasAlpha)
  }

  static func decode(_ data: Data, descriptor: ImageDescriptor, maxPixels: Int) throws
    -> DecodedImage
  {
    // Prefer Core Image/ColorSync whenever the profile is custom or the
    // container lacks a complete CICP description, so the embedded ICC is
    // actually applied. Standard, mutually-consistent ICC+CICP uses the fast
    // libavif path with the reconciled color coordinates.
    let cp = descriptor.color.primaries
    let tf = descriptor.color.transfer
    let standardColor =
      (cp == .srgb || cp == .displayP3 || cp == .bt2020)
      && (tf == .sRGB || tf == .bt709 || tf == .linear || tf == .pq || tf == .hlg)
    let completeCICP =
      descriptor.color.cicp?.hasColorPrimaries == true
      && descriptor.color.cicp?.hasTransferCharacteristics == true
    if descriptor.color.hasICC,
      !standardColor || !completeCICP || descriptor.gainMap.present
    {
      // libavif's avifImageApplyGainMap cannot combine an embedded base ICC
      // with a gain map, so let Image I/O/ColorSync handle that representation.
      return try ImageIOProbe.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    }
    guard standardColor else {
      throw Failure("AVIF input has unknown or unsupported color representation")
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
      let effectiveCP = descriptor.color.primaries
      let effectiveTF = descriptor.color.transfer
      var base = try basePixels(
        image, primaries: effectiveCP, transfer: effectiveTF, hasAlpha: alpha)
      var alternate: PixelImage?
      var gainInfo = descriptor.gainMap
      if let map = i.gainMap {
        guard validMap(map) != 0 else { throw Failure("invalid gain map") }
        let mapValue = map.pointee
        let fraction = mapValue.alternateHdrHeadroom
        let stops = Float(fraction.n) / Float(fraction.d)
        let inverse = mapValue.baseHdrHeadroom.n > 0
        guard inverse != (stops > 0) else {
          throw Failure("gain map requires one SDR and one HDR rendition")
        }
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
            image, map, stops, 9, inverse ? 13 : 16, &rgb, nil, &diag))
        guard let raw = rgb.pixels else { throw Failure("gain map reconstruction failed") }
        let width = Int(rgb.width), height = Int(rgb.height)
        let count = width * height
        let ptr = UnsafeRawPointer(raw).assumingMemoryBound(to: UInt16.self)
        // Interpret the RGB buffer in the requested reconstruction space,
        // independent of the alternate rendition's original color signaling.
        let outputTransfer: TransferFunction = inverse ? .sRGB : .pq
        var rgba = [Float](repeating: 0, count: count * 4)
        for p in 0..<count {
          let o = p * 4
          let r = Float(ptr[o]) * (1.0 / 65535.0)
          let g = Float(ptr[o + 1]) * (1.0 / 65535.0)
          let b = Float(ptr[o + 2]) * (1.0 / 65535.0)
          let rgb = ColorMath.decodeTransferRGB(r, g, b, transfer: outputTransfer)
          rgba[o] = rgb.0
          rgba[o + 1] = rgb.1
          rgba[o + 2] = rgb.2
          rgba[o + 3] = alpha ? Float(ptr[o + 3]) * (1.0 / 65535.0) : 1
        }
        let reconstructed = PixelImage(width: width, height: height, rgba: rgba, hasAlpha: alpha)
        // DecodedImage always exposes the SDR rendition first.
        alternate = inverse ? base : reconstructed
        if inverse { base = reconstructed }
      }
      let meta = metadata(
        data, exif: AVIFSupport.payload(i.exif), xmp: AVIFSupport.payload(i.xmp),
        icc: AVIFSupport.payload(i.icc), colorName: descriptor.color.name,
        orientationOverride: descriptor.orientation)
      return Values(base: base, alternate: alternate, gainInfo: gainInfo, metadata: meta)
    }
    var desc = descriptor
    desc.gainMap = values.gainInfo
    if values.alternate != nil, let stops = descriptor.headroomStops {
      desc.headroomStops = stops
      desc.headroom = pow(2, stops)
    }
    return DecodedImage(
      descriptor: desc, base: values.base, alternateHDR: values.alternate,
      gainMap: values.gainInfo.present ? GainMapData(info: values.gainInfo) : nil,
      metadata: values.metadata)
  }
}

