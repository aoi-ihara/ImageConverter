import CAVIF
import CoreGraphics
import Foundation
import ImageCore

public typealias AVIFImagePointer = UnsafeMutablePointer<avifImage>

public struct AVIFEncodeSettings: Sendable {
  public var speed: Int32
  public var quality: Int32
  public var qualityAlpha: Int32
  public var qualityGainMap: Int32
  public var threads: Int32
  public var fullVerify: Bool

  public init(
    speed: Int32 = 5, quality: Int32 = Int32(ConversionOptions.defaultQuality),
    qualityAlpha: Int32 = 100,
    qualityGainMap: Int32 = 80, threads: Int32 = 1, fullVerify: Bool = false
  ) {
    self.speed = speed
    self.quality = quality
    self.qualityAlpha = qualityAlpha
    self.qualityGainMap = qualityGainMap
    self.threads = threads
    self.fullVerify = fullVerify
  }
}

public enum AVIFSupport {
  public static func check(_ result: avifResult) throws {
    if result != AVIF_RESULT_OK {
      throw Failure(String(cString: avifResultToString(result)))
    }
  }

  public static func isAVIF(_ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
      var ro = avifROData(data: raw.bindMemory(to: UInt8.self).baseAddress, size: raw.count)
      return raw.count >= 12 && avifPeekCompatibleFileType(&ro) != 0
    }
  }

  public static func payload(_ data: avifRWData) -> Data {
    data.size == 0 ? Data() : Data(bytes: data.data, count: data.size)
  }

  public static func read<T>(
    _ data: Data, full: Bool, threads: Int32 = 1, maxPixels: Int = 100_000_000,
    _ body: (AVIFImagePointer, Bool) throws -> T
  ) throws -> T {
    try data.withUnsafeBytes { bytes in
      guard let decoder = avifDecoderCreate() else { throw Failure("decoder allocation") }
      defer { avifDecoderDestroy(decoder) }
      decoder.pointee.imageSizeLimit = UInt32(min(maxPixels, Int(UInt32.max)))
      decoder.pointee.maxThreads = threads
      decoder.pointee.imageContentToDecode = UInt32(AVIF_IMAGE_CONTENT_ALL.rawValue)
      try check(
        avifDecoderSetIOMemory(
          decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
      try check(avifDecoderParse(decoder))
      guard decoder.pointee.imageCount == 1 else { throw Failure("AVIF sequence") }
      if full { try check(avifDecoderNextImage(decoder)) }
      return try body(decoder.pointee.image, decoder.pointee.alphaPresent != 0)
    }
  }

  public static func encode(_ image: AVIFImagePointer, _ options: AVIFEncodeSettings) throws -> Data {
    guard let encoder = avifEncoderCreate() else { throw Failure("encoder allocation") }
    defer { avifEncoderDestroy(encoder) }
    encoder.pointee.codecChoice = AVIF_CODEC_CHOICE_AOM
    encoder.pointee.speed = options.speed
    encoder.pointee.quality = options.quality
    encoder.pointee.qualityAlpha = options.qualityAlpha
    encoder.pointee.qualityGainMap = options.qualityGainMap
    encoder.pointee.maxThreads = options.threads
    encoder.pointee.autoTiling = 1
    var output = avifRWData()
    defer { avifRWDataFree(&output) }
    try check(avifEncoderWrite(encoder, image, &output))
    let data = payload(output)
    try validate(data, against: image, options)
    return data
  }

  public static func validate(
    _ data: Data, against source: AVIFImagePointer, _ options: AVIFEncodeSettings
  ) throws {
    try read(data, full: options.fullVerify, threads: options.threads) { decoded, alpha in
      let a = source.pointee
      let b = decoded.pointee
      guard a.width == b.width, a.height == b.height, a.depth == b.depth,
        a.yuvFormat == b.yuvFormat, alpha == (avifImageIsOpaque(source) == 0),
        a.colorPrimaries == b.colorPrimaries,
        a.transferCharacteristics == b.transferCharacteristics,
        a.matrixCoefficients == b.matrixCoefficients, a.yuvRange == b.yuvRange,
        a.transformFlags == b.transformFlags, a.irot.angle == b.irot.angle,
        a.imir.axis == b.imir.axis,
        payload(a.icc) == payload(b.icc), payload(a.exif) == payload(b.exif),
        payload(a.xmp) == payload(b.xmp), (a.gainMap == nil) == (b.gainMap == nil)
      else {
        throw Failure(
          "AVIF header/metadata mismatch alpha=\(a.alphaPlane != nil) vs \(alpha) flags=\(a.transformFlags) vs \(b.transformFlags)"
        )
      }
      if let map = a.gainMap?.pointee {
        guard validMap(b.gainMap) != 0, sameGainMetadata(a.gainMap, b.gainMap) != 0,
          let other = b.gainMap?.pointee,
          map.altTransferCharacteristics == other.altTransferCharacteristics,
          map.altColorPrimaries == other.altColorPrimaries,
          payload(map.altICC) == payload(other.altICC),
          map.image.pointee.yuvFormat == other.image.pointee.yuvFormat,
          map.image.pointee.width == other.image.pointee.width,
          map.image.pointee.height == other.image.pointee.height,
          map.image.pointee.depth == other.image.pointee.depth,
          !options.fullVerify || other.image.pointee.yuvPlanes.0 != nil
        else { throw Failure("invalid HDR gain map") }
      }
    }
  }

  public static func avifPixelFormat(_ format: YUVFormat?) -> avifPixelFormat {
    switch format {
    case .yuv400: return AVIF_PIXEL_FORMAT_YUV400
    case .yuv422: return AVIF_PIXEL_FORMAT_YUV422
    case .yuv444, .none: return AVIF_PIXEL_FORMAT_YUV444
    case .yuv420: return AVIF_PIXEL_FORMAT_YUV420
    }
  }
}

public final class Pixels {
  public var rgb = avifRGBImage()
  public init(_ image: AVIFImagePointer, depth: UInt32 = 16) throws {
    avifRGBImageSetDefaults(&rgb, image)
    rgb.depth = depth
    rgb.format = AVIF_RGB_FORMAT_RGBA
    try AVIFSupport.check(avifRGBImageAllocatePixels(&rgb))
  }
  deinit { avifRGBImageFreePixels(&rgb) }
  public func draw(_ cg: CGImage, space: CGColorSpace, alpha: Bool) throws {
    let flags =
      CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard
      let ctx = CGContext(
        data: rgb.pixels, width: Int(rgb.width), height: Int(rgb.height), bitsPerComponent: 16,
        bytesPerRow: Int(rgb.rowBytes), space: space, bitmapInfo: flags)
    else { throw Failure("unsupported RGB bitmap") }
    ctx.setBlendMode(.copy)
    if rgb.width != cg.width || rgb.height != cg.height { ctx.interpolationQuality = .high }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: Int(rgb.width), height: Int(rgb.height)))
    if alpha { try AVIFSupport.check(avifRGBImageUnpremultiplyAlpha(&rgb)) }
    rgb.ignoreAlpha = alpha ? 0 : 1
  }
}
