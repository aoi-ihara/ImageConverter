import Foundation
import ImageCore
import ImageEncoders
import Testing

private let sdrDescriptor = ImageDescriptor(
  codec: .png, width: 10, height: 10, bitDepth: 8, alpha: false,
  color: ColorSpaceInfo(primaries: .srgb, whitePoint: .d65, transfer: .sRGB),
  dynamicRange: .sdr, hdrRepresentation: .sdr)

@Test func capabilityTableIsTruthful() {
  let avif = ImageEncoders.capabilities(for: .avif)
  #expect(avif.canEncode && avif.supportsAlpha && avif.supportsDirectPQ && avif.supportsDirectHLG)
  #expect(avif.supportsISOGainMap && avif.supportsLossless && avif.bitDepths == [8, 10, 12])
  let heic = ImageEncoders.capabilities(for: .heic)
  #expect(heic.canEncode && heic.supportsDirectPQ && !heic.supportsDirectHLG)
  #expect(!heic.supportsISOGainMap && heic.bitDepths == [8, 10])
  let png = ImageEncoders.capabilities(for: .png)
  #expect(png.canEncode && png.supportsDirectPQ && !png.supportsQuality)
  #expect(png.bitDepths == [8, 16])
  let jpeg = ImageEncoders.capabilities(for: .jpeg)
  #expect(jpeg.canEncode && !jpeg.supportsAlpha && !jpeg.supportsDirectPQ)
  #expect(!jpeg.supportsLossless && jpeg.supportsQuality && jpeg.bitDepths == [8])
  for codec in [Codec.tiff, .webp, .heif, .unknown] {
    #expect(!ImageEncoders.capabilities(for: codec).canEncode)
    #expect(throws: Failure.self) {
      try ImageEncoders.validate(
        options: ConversionOptions(), codec: codec, descriptor: sdrDescriptor,
        representation: .sdr, depth: 8, primaries: .srgb)
    }
  }
}

@Test func defaultDepthsFollowInputAndClosestSupported() {
  let options = ConversionOptions()
  // Legacy fallback without inputDepth remains intact.
  #expect(ImageEncoders.defaultDepth(codec: .avif, representation: .sdr, options: options) == 10)
  #expect(ImageEncoders.defaultDepth(codec: .heic, representation: .sdr, options: options) == 8)
  #expect(ImageEncoders.defaultDepth(codec: .heic, representation: .pq, options: options) == 10)
  #expect(ImageEncoders.defaultDepth(codec: .png, representation: .sdr, options: options) == 8)
  #expect(ImageEncoders.defaultDepth(codec: .png, representation: .pq, options: options) == 16)
  #expect(ImageEncoders.defaultDepth(codec: .jpeg, representation: .sdr, options: options) == 8)

  // Input depth inheritance (exact match -> no adjustment notice).
  let avif8 = ImageEncoders.resolveDepth(
    codec: .avif, representation: .sdr, options: options, inputDepth: 8)
  #expect(avif8.depth == 8 && !avif8.adjusted && avif8.notice == nil)
  let heic10 = ImageEncoders.resolveDepth(
    codec: .heic, representation: .sdr, options: options, inputDepth: 10)
  #expect(heic10.depth == 10 && !heic10.adjusted && heic10.notice == nil)
  let png16 = ImageEncoders.resolveDepth(
    codec: .png, representation: .pq, options: options, inputDepth: 16)
  #expect(png16.depth == 16 && !png16.adjusted && png16.notice == nil)

  // Unsupported input depth -> closest supported depth with notice.
  let avifFrom16 = ImageEncoders.resolveDepth(
    codec: .avif, representation: .sdr, options: options, inputDepth: 16)
  #expect(avifFrom16.depth == 12 && avifFrom16.adjusted && avifFrom16.notice != nil)
  let heicFrom16 = ImageEncoders.resolveDepth(
    codec: .heic, representation: .sdr, options: options, inputDepth: 16)
  #expect(heicFrom16.depth == 10 && heicFrom16.adjusted && heicFrom16.notice != nil)
  let jpegFrom16 = ImageEncoders.resolveDepth(
    codec: .jpeg, representation: .sdr, options: options, inputDepth: 16)
  #expect(jpegFrom16.depth == 8 && jpegFrom16.adjusted && jpegFrom16.notice != nil)
  let pngSDRFrom10 = ImageEncoders.resolveDepth(
    codec: .png, representation: .sdr, options: options, inputDepth: 10)
  #expect(pngSDRFrom10.depth == 8 && pngSDRFrom10.adjusted && pngSDRFrom10.notice != nil)
  // Tie between 8 and 16 prefers higher precision (16).
  let pngSDRFrom12 = ImageEncoders.resolveDepth(
    codec: .png, representation: .sdr, options: options, inputDepth: 12)
  #expect(pngSDRFrom12.depth == 16 && pngSDRFrom12.adjusted)
  // Direct PQ/HLG restricts compatible depths.
  let pngPQFrom10 = ImageEncoders.resolveDepth(
    codec: .png, representation: .pq, options: options, inputDepth: 10)
  #expect(pngPQFrom10.depth == 16 && pngPQFrom10.adjusted && pngPQFrom10.notice != nil)
  let avifPQFrom8 = ImageEncoders.resolveDepth(
    codec: .avif, representation: .pq, options: options, inputDepth: 8)
  #expect(avifPQFrom8.depth == 10 && avifPQFrom8.adjusted && avifPQFrom8.notice != nil)

  // Explicit --depth always wins.
  var explicit = options
  explicit.depth = 12
  let forced = ImageEncoders.resolveDepth(
    codec: .avif, representation: .sdr, options: explicit, inputDepth: 8)
  #expect(forced.depth == 12 && !forced.adjusted && forced.notice == nil)
}

@Test func inapplicableOptionsAreRejected() {
  func rejects(_ modify: (inout ConversionOptions) -> Void, codec: Codec = .avif,
               representation: EncodingRepresentation = .sdr, depth: Int = 8,
               primaries: ColorPrimaries = .srgb, descriptor: ImageDescriptor = sdrDescriptor) {
    var options = ConversionOptions()
    modify(&options)
    #expect(throws: Failure.self) {
      try ImageEncoders.validate(
        options: options, codec: codec, descriptor: descriptor, representation: representation,
        depth: depth, primaries: primaries)
    }
  }
  rejects({ $0.speed = 4 }, codec: .png)
  rejects({ $0.speed = 4 }, codec: .heic)
  rejects({ $0.yuv = .yuv420 }, codec: .heic)
  rejects({ $0.yuv = .yuv420 }, codec: .png)
  rejects({ $0.yuv = .yuv400 }, codec: .avif)
  rejects({ $0.quality = 80 }, codec: .png)
  rejects({ $0.quality = 101 })
  rejects({ $0.lossless = true }, codec: .heic)
  rejects({ $0.lossless = true }, codec: .jpeg)
  rejects({ $0.lossless = false }, codec: .png)
  rejects({ $0.gainQuality = 50 }, representation: .sdr)
  rejects({ $0.gainQuality = 50 }, codec: .heic, representation: .gainmap)
  rejects({ $0.gainScale = 0 })
  rejects({ $0.gainDepth = 9 })
  rejects({ _ in }, codec: .jpeg, representation: .pq, depth: 10, primaries: .bt2020)
  rejects({ _ in }, codec: .png, representation: .pq, depth: 10, primaries: .bt2020)
  rejects({ _ in }, representation: .pq, depth: 10, primaries: .displayP3)
  rejects({ _ in }, representation: .pq, depth: 8, primaries: .bt2020)
  rejects({ _ in }, codec: .heic, representation: .hlg, depth: 10, primaries: .bt2020)
  rejects({ _ in }, codec: .png, representation: .hlg, depth: 16, primaries: .bt2020)
  rejects({ _ in }, codec: .heic, representation: .gainmap, depth: 10, primaries: .bt2020)
  rejects({ _ in }, codec: .png, representation: .gainmap, depth: 16, primaries: .bt2020)
  rejects({ $0.depth = 16 }, depth: 16)
  rejects({ $0.depth = 9 }, depth: 9)
}

@Test func applicableOptionsValidate() throws {
  var avif = ConversionOptions()
  avif.speed = 5
  avif.yuv = .yuv420
  avif.quality = 64
  avif.lossless = false
  avif.gainQuality = 80
  avif.gainDepth = 10
  avif.gainYUV = .yuv444
  avif.gainScale = 2
  try ImageEncoders.validate(
    options: avif, codec: .avif, descriptor: sdrDescriptor, representation: .gainmap,
    depth: 10, primaries: .displayP3)
  var png = ConversionOptions()
  png.lossless = true
  try ImageEncoders.validate(
    options: png, codec: .png, descriptor: sdrDescriptor, representation: .pq,
    depth: 16, primaries: .bt2020)
  var jpeg = ConversionOptions()
  jpeg.quality = 85
  try ImageEncoders.validate(
    options: jpeg, codec: .jpeg, descriptor: sdrDescriptor, representation: .sdr,
    depth: 8, primaries: .srgb)
  var heic = ConversionOptions()
  try ImageEncoders.validate(
    options: heic, codec: .heic, descriptor: sdrDescriptor, representation: .pq,
    depth: 10, primaries: .bt2020)
  heic.quality = 50
  try ImageEncoders.validate(
    options: heic, codec: .heic, descriptor: sdrDescriptor, representation: .pq,
    depth: 10, primaries: .bt2020)
}
