import CAVIF
import Foundation

struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}
func check(_ result: avifResult) throws {
  if result != AVIF_RESULT_OK { throw Failure(String(cString: avifResultToString(result))) }
}
enum HDRMode: String, Sendable { case auto, gainmap, pq }

struct Settings: Sendable {
  var speed: Int32 = 5, quality: Int32 = 64, gainQuality: Int32 = 80
  var depth: UInt32 = 10, gainDepth: UInt32 = 10, scale: UInt32 = 2
  var format = AVIF_PIXEL_FORMAT_YUV420, gainFormat = AVIF_PIXEL_FORMAT_YUV444
  var threads: Int32 = 1
  var hdrMode: HDRMode = .auto
  var full = false
  var maxPixels = 100_000_000
  var limits = ResolutionLimits()

  // v1 used Swift's memberwise description. Omit the new trailing field
  // only for unrestricted conversions so existing receipts remain usable.
  var receiptKey: String {
    let key = "v1/\(self)"
    let suffix = ", limits: \(String(reflecting: ResolutionLimits())))"
    if limits == ResolutionLimits(), key.hasSuffix(suffix) {
      return String(key.dropLast(suffix.count)) + ")"
    }
    return key
  }
}

struct ResolutionLimits: Sendable, Equatable {
  var megapixels: Decimal?
  var width: Int?
  var height: Int?
  var longEdge: Int?

  // Search by the longer side. Rounding both sides of a continuous MP
  // scale independently can exceed the budget or waste a whole pixel.
  func dimensions(_ w: Int, _ h: Int, rotated: Bool) -> (width: UInt32, height: UInt32) {
    let landscape = w >= h
    let major = max(w, h), minor = min(w, h)
    let maxW = rotated ? height : width
    let maxH = rotated ? width : height
    let majorLimit = (landscape ? maxW : maxH) ?? major
    let minorLimit = (landscape ? maxH : maxW) ?? minor
    let budget = megapixels.map { $0 * 1_000_000 }
    func shortSide(_ length: Int) -> Int {
      max(1, (length * minor + major / 2) / major)
    }
    let scaledMajor = max(1, min(minor, minorLimit) * major / minor)
    var high = min(major, majorLimit, longEdge ?? major, scaledMajor)
    var low = high
    if let budget, budget < Decimal(high * shortSide(high)) {
      low = 1
      while low < high {
        let length = (low + high + 1) / 2
        if Decimal(length * shortSide(length)) <= budget {
          low = length
        } else {
          high = length - 1
        }
      }
    }
    let a = UInt32(low), b = UInt32(shortSide(low))
    return landscape ? (a, b) : (b, a)
  }
}

typealias Image = UnsafeMutablePointer<avifImage>
func readAVIF<T>(_ data: Data, full: Bool, threads: Int32, _ body: (Image, Bool) throws -> T) throws
  -> T
{
  try data.withUnsafeBytes { bytes in
    guard let decoder = avifDecoderCreate() else { throw Failure("decoder allocation") }
    defer { avifDecoderDestroy(decoder) }
    decoder.pointee.imageSizeLimit = 100_000_000
    decoder.pointee.maxThreads = threads
    decoder.pointee.imageContentToDecode = UInt32(AVIF_IMAGE_CONTENT_ALL.rawValue)
    try check(
      avifDecoderSetIOMemory(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
    try check(avifDecoderParse(decoder))
    guard decoder.pointee.imageCount == 1 else { throw Failure("AVIF sequence") }
    if full { try check(avifDecoderNextImage(decoder)) }
    return try body(decoder.pointee.image, decoder.pointee.alphaPresent != 0)
  }
}
func payload(_ data: avifRWData) -> Data {
  data.size == 0 ? Data() : Data(bytes: data.data, count: data.size)
}
func encode(_ image: Image, _ options: Settings) throws -> Data {
  guard let encoder = avifEncoderCreate() else { throw Failure("encoder allocation") }
  defer { avifEncoderDestroy(encoder) }
  encoder.pointee.codecChoice = AVIF_CODEC_CHOICE_AOM
  encoder.pointee.speed = options.speed
  encoder.pointee.quality = options.quality
  encoder.pointee.qualityAlpha = 100
  encoder.pointee.qualityGainMap = options.gainQuality
  encoder.pointee.maxThreads = options.threads
  encoder.pointee.autoTiling = 1
  var output = avifRWData()
  defer { avifRWDataFree(&output) }
  try check(avifEncoderWrite(encoder, image, &output))
  let data = payload(output)
  try validate(data, against: image, options)
  return data
}
func validate(_ data: Data, against source: Image, _ options: Settings) throws {
  try readAVIF(data, full: options.full, threads: options.threads) { decoded, alpha in
    let a = source.pointee
    let b = decoded.pointee
    guard a.width == b.width, a.height == b.height, a.depth == b.depth,
      a.yuvFormat == b.yuvFormat, alpha == (avifImageIsOpaque(source) == 0),
      a.colorPrimaries == b.colorPrimaries, a.transferCharacteristics == b.transferCharacteristics,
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
        !options.full || other.image.pointee.yuvPlanes.0 != nil
      else { throw Failure("invalid HDR gain map") }
    }
  }
}
