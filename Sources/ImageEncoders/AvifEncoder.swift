import CAVIF
import CoreGraphics
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageProcessing

public enum AVIFGainMap {
  /// Only for maps computed from our bounded SDR base rendition. The peak after
  /// conversion to BT.2020 can exceed 1 for saturated colors, but SDR white is
  /// still 0 stops. libavif reverses the gain ratios for a brighter base, so
  /// check the original direction before setting that value.
  public static func normalizeSDRHeadroom(_ map: inout avifGainMap) throws {
    let base = map.baseHdrHeadroom
    let alternate = map.alternateHdrHeadroom
    guard base.d > 0, alternate.d > 0,
      UInt64(base.n) * UInt64(alternate.d) < UInt64(alternate.n) * UInt64(base.d)
    else { throw Failure("HDR rendition must have greater headroom than the SDR base") }
    map.baseHdrHeadroom = avifUnsignedFraction(n: 0, d: 1)
  }
}

public enum EncodingRepresentation: Sendable, Equatable {
  case sdr
  case pq
  case hlg
  case gainmap
}

struct AVIFEncoder {
  static func pixelFormat(_ yuv: YUVFormat?) -> avifPixelFormat {
    switch yuv {
    case .yuv400: return AVIF_PIXEL_FORMAT_YUV400
    case .yuv422: return AVIF_PIXEL_FORMAT_YUV422
    case .yuv444: return AVIF_PIXEL_FORMAT_YUV444
    case .yuv420, .none: return AVIF_PIXEL_FORMAT_YUV420
    }
  }

  private static func fillRGB(
    _ rgb: inout avifRGBImage, image: PixelImage, primaries: ColorPrimaries,
    transfer: TransferFunction, iccProfile: Data? = nil
  ) throws {
    let width = image.width, height = image.height
    let count = width * height
    guard let pixels = rgb.pixels else { throw Failure("AVIF RGB buffer missing") }
    let out = UnsafeMutableRawPointer(pixels).assumingMemoryBound(to: UInt16.self)
    if (primaries == .other || primaries == .unknown), let iccProfile,
      transfer != .pq, transfer != .hlg
    {
      let encoded = try ImageConversion.renderEncodedRGBA16(
        image, iccProfile: iccProfile, primaries: primaries, transfer: transfer)
      guard encoded.count == count * 4 else { throw Failure("ICC render size mismatch") }
      out.update(from: encoded, count: encoded.count)
      return
    }
    let matrix = ColorMath.conversionMatrix(from: .bt2020, to: primaries)
    func clamp16(_ value: Float) -> UInt16 {
      UInt16(max(0, min(65535, (value * 65535).rounded())))
    }
    for i in 0..<count {
      let o = i * 4
      let r = image.rgba[o], g = image.rgba[o + 1], b = image.rgba[o + 2]
      let rgbEncoded = ColorMath.encodeRGB(
        r, g, b, primaries: primaries, transfer: transfer, matrix: matrix)
      out[o] = clamp16(rgbEncoded.0)
      out[o + 1] = clamp16(rgbEncoded.1)
      out[o + 2] = clamp16(rgbEncoded.2)
      out[o + 3] = image.hasAlpha ? clamp16(image.rgba[o + 3]) : 65535
    }
  }

  private static func makeRGB(
    _ image: AVIFImagePointer, pixels: PixelImage, primaries: ColorPrimaries,
    transfer: TransferFunction, iccProfile: Data? = nil
  ) throws -> avifRGBImage {
    var rgb = avifRGBImage()
    avifRGBImageSetDefaults(&rgb, image)
    rgb.depth = 16
    rgb.format = AVIF_RGB_FORMAT_RGBA
    try AVIFSupport.check(avifRGBImageAllocatePixels(&rgb))
    do {
      try fillRGB(&rgb, image: pixels, primaries: primaries, transfer: transfer, iccProfile: iccProfile)
    } catch {
      avifRGBImageFreePixels(&rgb)
      throw error
    }
    rgb.ignoreAlpha = pixels.hasAlpha ? 0 : 1
    return rgb
  }

  private static func applyOrientation(_ image: AVIFImagePointer, orientation: Int) {
    // Replace any transforms libavif inferred from EXIF so the canonical
    // mapping is written exactly once (never double-applied).
    let keep = image.pointee.transformFlags
      & ~UInt32(AVIF_TRANSFORM_IROT.rawValue | AVIF_TRANSFORM_IMIR.rawValue)
    image.pointee.transformFlags = keep
    image.pointee.irot.angle = 0
    image.pointee.imir.axis = 0
    switch orientation {
    case 3:
      image.pointee.transformFlags |= UInt32(AVIF_TRANSFORM_IROT.rawValue)
      image.pointee.irot.angle = 2
    case 6:
      image.pointee.transformFlags |= UInt32(AVIF_TRANSFORM_IROT.rawValue)
      image.pointee.irot.angle = 3
    case 8:
      image.pointee.transformFlags |= UInt32(AVIF_TRANSFORM_IROT.rawValue)
      image.pointee.irot.angle = 1
    case 2:
      image.pointee.transformFlags |= UInt32(AVIF_TRANSFORM_IMIR.rawValue)
      image.pointee.imir.axis = 1
    case 4:
      image.pointee.transformFlags |= UInt32(AVIF_TRANSFORM_IMIR.rawValue)
      image.pointee.imir.axis = 0
    case 5:
      image.pointee.transformFlags |= UInt32(
        AVIF_TRANSFORM_IROT.rawValue | AVIF_TRANSFORM_IMIR.rawValue)
      image.pointee.irot.angle = 1
      image.pointee.imir.axis = 0
    case 7:
      image.pointee.transformFlags |= UInt32(
        AVIF_TRANSFORM_IROT.rawValue | AVIF_TRANSFORM_IMIR.rawValue)
      image.pointee.irot.angle = 3
      image.pointee.imir.axis = 0
    default:
      break
    }
  }

  static func encode(
    base: PixelImage, alternateHDR: PixelImage?, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata, options: ConversionOptions,
    iccProfile: Data?, headroomStops: Double?, sourceYUV: YUVFormat? = nil
  ) throws -> Data {
    let lossless = options.lossless == true
    let quality = Int32(lossless ? 100 : (options.quality ?? Double(ConversionOptions.defaultQuality)))
    let yuv: YUVFormat
    if lossless {
      if let requested = options.yuv, requested != .yuv444 {
        throw Failure("--lossless requires --yuv 444 for AVIF")
      }
      yuv = .yuv444
    } else if let requested = options.yuv {
      yuv = requested
    } else if let sourceYUV, sourceYUV != .yuv400 {
      yuv = sourceYUV
    } else {
      yuv = .yuv420
    }
    let format = pixelFormat(yuv)
    let width = UInt32(base.width), height = UInt32(base.height)
    guard let image = avifImageCreate(width, height, UInt32(depth), format) else {
      throw Failure("AVIF image allocation")
    }
    defer { avifImageDestroy(image) }
    image.pointee.yuvRange = AVIF_RANGE_FULL
    let baseCP: ColorPrimaries
    switch representation {
    case .sdr:
      baseCP = primaries
      image.pointee.colorPrimaries =
        primaries.cicpCode ?? 2
      image.pointee.transferCharacteristics = (primaries == .other || primaries == .unknown) && iccProfile != nil
        ? 2 : 13
      image.pointee.matrixCoefficients = 1
    case .pq:
      baseCP = .bt2020
      image.pointee.colorPrimaries = 9
      image.pointee.transferCharacteristics = 16
      image.pointee.matrixCoefficients = 9
    case .hlg:
      baseCP = .bt2020
      image.pointee.colorPrimaries = 9
      image.pointee.transferCharacteristics = 18
      image.pointee.matrixCoefficients = 9
    case .gainmap:
      baseCP = primaries
      image.pointee.colorPrimaries = primaries.cicpCode ?? 1
      image.pointee.transferCharacteristics = 13
      image.pointee.matrixCoefficients = 1
    }
    if let iccProfile, !iccProfile.isEmpty {
      try iccProfile.withUnsafeBytes { bytes in
        try AVIFSupport.check(
          avifImageSetProfileICC(
            image, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
      }
    }
    var baseRGB = try makeRGB(
      image, pixels: base, primaries: baseCP,
      transfer: representation == .pq ? .pq : representation == .hlg ? .hlg : .sRGB,
      iccProfile: (baseCP == .other || baseCP == .unknown) ? iccProfile : nil)
    defer { avifRGBImageFreePixels(&baseRGB) }

    if representation == .gainmap {
      guard let alternate = alternateHDR else {
        throw Failure("gain map encoding requires an HDR alternate image")
      }
      guard alternate.width == base.width, alternate.height == base.height else {
        throw Failure("gain map base and alternate dimensions differ")
      }
      guard let g = avifGainMapCreate() else { throw Failure("gain map allocation") }
      image.pointee.gainMap = g
      let scale = UInt32(options.gainScale ?? 2)
      let gainDepth = UInt32(options.gainDepth ?? 10)
      let gainFormat = pixelFormat(options.gainYUV ?? .yuv444)
      guard
        let plane = avifImageCreate(
          max(1, width / scale), max(1, height / scale), gainDepth, gainFormat)
      else { throw Failure("gain map allocation") }
      g.pointee.image = plane

      var altRGB = avifRGBImage()
      avifRGBImageSetDefaults(&altRGB, image)
      altRGB.depth = 16
      altRGB.format = AVIF_RGB_FORMAT_RGBA
      try AVIFSupport.check(avifRGBImageAllocatePixels(&altRGB))
      defer { avifRGBImageFreePixels(&altRGB) }
      try fillRGB(
        &altRGB, image: alternate, primaries: .bt2020, transfer: .pq)
      altRGB.ignoreAlpha = alternate.hasAlpha ? 0 : 1

      var diag = avifDiagnostics()
      let baseCPCode: UInt16 = primaries.cicpCode ?? 1
      try AVIFSupport.check(
        avifRGBImageComputeGainMap(
          &baseRGB, baseCPCode, 13, &altRGB, 9, 16, g, &diag))
      g.pointee.altColorPrimaries = 9
      g.pointee.altTransferCharacteristics = 16
      g.pointee.altMatrixCoefficients = 9
      g.pointee.altDepth = 10
      g.pointee.altPlaneCount = 3
      if g.pointee.alternateHdrHeadroom.n == 0 {
        guard let stops = headroomStops, stops.isFinite, stops > 0,
          avifDoubleToUnsignedFraction(stops, &g.pointee.alternateHdrHeadroom) != 0
        else { throw Failure("HDR headroom unavailable from both pixels and metadata") }
      }
      try AVIFGainMap.normalizeSDRHeadroom(&g.pointee)
      guard validMap(g) != 0 else { throw Failure("invalid computed HDR gain map") }
    }

    try AVIFSupport.check(avifImageRGBToYUV(image, &baseRGB))

    let payload = try MetadataEncoder.avifPayload(
      metadata: metadata, policy: options.metadata, width: Int(width), height: Int(height),
      colorPrimaries: image.pointee.colorPrimaries)
    if let exif = payload.exif, !exif.isEmpty {
      try exif.withUnsafeBytes { bytes in
        try AVIFSupport.check(
          avifImageSetMetadataExif(image, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
      }
    }
    if let xmp = payload.xmp, !xmp.isEmpty {
      try xmp.withUnsafeBytes { bytes in
        try AVIFSupport.check(
          avifImageSetMetadataXMP(image, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
      }
    }
    applyOrientation(image, orientation: metadata.orientation)

    // Header/container consistency is checked inside AVIFSupport.encode.
    // Full pixel verification is performed once by ImageVerification.verify so
    // `--verify full` does not decode the same payload twice.
    let settings = AVIFEncodeSettings(
      speed: Int32(options.speed ?? 5), quality: quality, qualityAlpha: 100,
      qualityGainMap: Int32(options.gainQuality ?? 80),
      threads: Int32(max(1, options.threads)), fullVerify: false)
    return try AVIFSupport.encode(image, settings)
  }
}
