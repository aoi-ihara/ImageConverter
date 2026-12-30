import CAVIF
import CoreGraphics
import CoreImage
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageDecoders
import ImageEncoders
import ImageIO
import ImageProcessing
import ImageVerification
import ImageConverterKit
import Testing

func fixture(
  _ name: CFString, alpha: Bool = false, jpeg: Bool = false, width: Int = 256, height: Int = 128
) throws -> Data {
  let ctx = try #require(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: name)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  for x in 0..<width {
    ctx.setFillColor(
      red: CGFloat(x % 256) / 255, green: CGFloat(x % 128) / 127, blue: 0.6,
      alpha: alpha ? 0.5 : 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: height))
  }
  let buffer = NSMutableData()
  let d = try #require(
    CGImageDestinationCreateWithData(
      buffer, jpeg ? "public.jpeg" as CFString : "public.png" as CFString, 1, nil))
  let properties: [CFString: Any] = [
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: [
      kCGImagePropertyGPSLatitude: 35.5, kCGImagePropertyGPSLatitudeRef: "N",
      kCGImagePropertyGPSLongitude: 139.25, kCGImagePropertyGPSLongitudeRef: "E",
    ],
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2023:04:01 23:00:01"],
    kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "TestCamera"],
  ]
  CGImageDestinationAddImage(d, ctx.makeImage()!, jpeg ? properties as CFDictionary : nil)
  try #require(CGImageDestinationFinalize(d))
  return buffer as Data
}

func convertBytes(_ data: Data, _ options: ConversionOptions = ConversionOptions()) throws -> Data {
  try ImageConverterEngine.convert(data, options: options)
}

func rendition(_ data: Data, _ request: CFString) throws -> CGImage {
  let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
  return try #require(
    CGImageSourceCreateImageAtIndex(
      source, 0,
      [
        kCGImageSourceDecodeRequest: request, kCGImageSourceShouldAllowFloat: true,
      ] as CFDictionary))
}

@Test func sdrAndAlpha() throws {
  for alpha in [true, false] {
    var options = ConversionOptions()
    options.verify = .full
    let bytes = try convertBytes(fixture(CGColorSpace.sRGB, alpha: alpha), options)
    try AVIFSupport.read(bytes, full: true) { ptr, hasAlpha in
      #expect(hasAlpha == alpha)
      #expect(ptr.pointee.gainMap == nil)
      #expect(ptr.pointee.colorPrimaries == 1)
      #expect(ptr.pointee.transferCharacteristics == 13)
      if alpha {
        let pixels = try Pixels(ptr)
        try AVIFSupport.check(avifImageYUVToRGB(ptr, &pixels.rgb))
        let opacity = pixels.rgb.pixels.withMemoryRebound(to: UInt16.self, capacity: 4) { $0[3] }
        #expect((32000...33500).contains(opacity))
      }
    }
  }
}

@Test func p3Orientation() throws {
  let bytes = try convertBytes(fixture(CGColorSpace.displayP3, jpeg: true))
  let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
  let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?)
  let gps = try #require(props[kCGImagePropertyGPSDictionary] as? NSDictionary)
  #expect(gps[kCGImagePropertyGPSLatitude] as? Double == 35.5)
  #expect(props[kCGImagePropertyOrientation] as? Int == 6)
  let exif = try #require(props[kCGImagePropertyExifDictionary] as? NSDictionary)
  #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == 256)
  try AVIFSupport.read(bytes, full: true) { ptr, _ in
    let i = ptr.pointee
    #expect(i.colorPrimaries == 12)
    #expect(i.irot.angle == 3)
    #expect(i.width == 256)
    #expect(i.icc.size > 0)
    #expect(AVIFSupport.payload(i.exif).range(of: Data("TestCamera".utf8)) != nil)
    #expect(AVIFSupport.payload(i.exif).range(of: Data("2023:04:01".utf8)) != nil)
    #expect(AVIFSupport.payload(i.xmp).range(of: Data("TestCamera".utf8)) != nil)
  }
}

@Test func hdr() throws {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  for name in [CGColorSpace.itur_2100_PQ, CGColorSpace.itur_2100_HLG, CGColorSpace.displayP3] {
    let space = CGColorSpace(name: name)!
    let iso = name == CGColorSpace.displayP3
    let data =
      try iso
      ? context.heifRepresentation(
        of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright])
      : context.heif10Representation(of: bright, colorSpace: space)
    let input = try #require(data)
    let descriptor = try ImageDecoders.probe(input)
    #expect(descriptor.isHDR)
    if iso { #expect(descriptor.gainMap.present) }
    var options = ConversionOptions()
    options.verify = .full
    let out = try convertBytes(input, options)
    let reused = try convertBytes(out, options)
    for avif in [out, reused] {
      try AVIFSupport.read(avif, full: true) { ptr, _ in
        if descriptor.hdrRepresentation == .pq {
          #expect(ptr.pointee.transferCharacteristics == 16)
          #expect(ptr.pointee.gainMap == nil)
          return
        }
        #expect(ptr.pointee.transferCharacteristics == 13)
        let g = try #require(ptr.pointee.gainMap?.pointee)
        #expect(g.image.pointee.width == 128)
        #expect(g.altTransferCharacteristics == 16)
        let h = Double(g.alternateHdrHeadroom.n) / Double(g.alternateHdrHeadroom.d)
        #expect(h > (iso ? 0 : 1.5))
        var rgb = avifRGBImage()
        var diag = avifDiagnostics()
        avifRGBImageSetDefaults(&rgb, ptr)
        rgb.depth = 16
        defer { avifRGBImageFreePixels(&rgb) }
        try AVIFSupport.check(
          avifImageApplyGainMap(ptr, ptr.pointee.gainMap, Float(h), 9, 16, &rgb, nil, &diag))
        #expect(rgb.width == 256)
        if !iso {
          let peak = rgb.pixels.withMemoryRebound(to: UInt16.self, capacity: 1024) { $0[1016] }
          #expect(peak > 40000)
        }
      }
    }
  }
}

@Test func corrupt() {
  #expect(throws: Failure.self) { try convertBytes(Data([1, 2, 3])) }
  #expect(throws: Failure.self) { try convertBytes(Data()) }
  #expect(throws: Failure.self) { try convertBytes(Data("not an image".utf8)) }
}

@Test func batchResume() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let src = dir.appendingPathComponent("input/sub")
  let dest = dir.appendingPathComponent("out")
  try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
  let file = src.appendingPathComponent("a.png")
  let bytes = try fixture(CGColorSpace.sRGB)
  try bytes.write(to: file)
  let root = src.deletingLastPathComponent()
  let options = ConversionOptions()
  for _ in 0..<2 { try await ImageConverterBatch.run(input: root, output: dest, options: options, jobs: 2) }
  let output = dest.appendingPathComponent("sub/a.png.avif")
  #expect(!options.receiptKey.contains("limits:"))
  let resized = dir.appendingPathComponent("resized")
  var resizeOptions = ConversionOptions()
  resizeOptions.limits.width = 80
  for _ in 0..<2 {
    try await ImageConverterBatch.run(input: root, output: resized, options: resizeOptions, jobs: 2)
  }
  let result = try Data(contentsOf: resized.appendingPathComponent("sub/a.png.avif"))
  try AVIFSupport.read(result, full: true) { image, _ in
    #expect(image.pointee.width == 80)
    #expect(image.pointee.height == 40)
  }
  var changed = resizeOptions
  changed.limits.height = 100
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(input: root, output: resized, options: changed, jobs: 2)
  }
  try Data([1]).write(to: output)
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(input: root, output: dest, options: options, jobs: 2)
  }
  #expect(try Data(contentsOf: file) == bytes)
  #expect(throws: (any Error).self) { try publish(bytes, to: output, receipt: nil) }
  #expect(try Data(contentsOf: output) == Data([1]))
}

@Test func noMetadataAndOptions() throws {
  let image = try #require(avifImageCreate(128, 64, 8, AVIF_PIXEL_FORMAT_YUV444))
  defer { avifImageDestroy(image) }
  image.pointee.colorPrimaries = 1
  image.pointee.transferCharacteristics = 13
  image.pointee.matrixCoefficients = 1
  let pixels = try Pixels(image)
  memset(pixels.rgb.pixels, 255, Int(pixels.rgb.rowBytes) * 64)
  pixels.rgb.ignoreAlpha = 1
  try AVIFSupport.check(avifImageRGBToYUV(image, &pixels.rgb))
  let input = try AVIFSupport.encode(image, AVIFEncodeSettings())
  var options = ConversionOptions()
  options.depth = 12
  options.yuv = .yuv422
  options.verify = .full
  let output = try convertBytes(input, options)
  try AVIFSupport.read(output, full: true) { ptr, _ in
    #expect(ptr.pointee.exif.size == 0)
    #expect(ptr.pointee.xmp.size == 0)
    #expect(ptr.pointee.depth == 12)
  }
  var small = ConversionOptions()
  small.maxPixels = 100
  #expect(throws: Failure.self) { try convertBytes(input, small) }
}

@Test func darkHDRWithDeclaredHeadroom() throws {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
    .applyingFilter("CIExposureAdjust", parameters: ["inputEV": -4])
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  for name in [CGColorSpace.itur_2100_PQ, CGColorSpace.itur_2100_HLG, CGColorSpace.displayP3] {
    let space = try #require(CGColorSpace(name: name))
    let data = try name == CGColorSpace.displayP3
      ? context.heifRepresentation(
        of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright])
      : context.heif10Representation(of: bright, colorSpace: space)
    let input = try #require(data)
    let hdr = try rendition(input, kCGImageSourceDecodeToHDR)
    #expect(hdr.calculatedContentHeadroom < 1)
    #expect(hdr.contentHeadroom > 1)
    let descriptor = try ImageDecoders.probe(input)
    var options = ConversionOptions()
    options.hdrMode = .gainmap
    options.verify = .full
    let output = try convertBytes(input, options)
    try AVIFSupport.read(output, full: true) { image, _ in
      let map = try #require(image.pointee.gainMap)
      let fraction = map.pointee.alternateHdrHeadroom
      let stops = Float(fraction.n) / Float(fraction.d)
      #expect(abs(stops - log2(hdr.contentHeadroom)) < 0.001)
      var rgb = avifRGBImage()
      var diag = avifDiagnostics()
      avifRGBImageSetDefaults(&rgb, image)
      rgb.depth = 16
      defer { avifRGBImageFreePixels(&rgb) }
      try AVIFSupport.check(avifImageApplyGainMap(image, map, stops, 9, 16, &rgb, nil, &diag))
      let expected = try Pixels(image)
      try expected.draw(
        hdr, space: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!, alpha: descriptor.alpha)
      let sample = 240 * 4
      let actualRed = rgb.pixels.withMemoryRebound(to: UInt16.self, capacity: 1024) { $0[sample] }
      let sourceRed = expected.rgb.pixels.withMemoryRebound(to: UInt16.self, capacity: 1024) {
        $0[sample]
      }
      #expect(abs(Int(actualRed) - Int(sourceRed)) < 2000)
    }
  }
}

@Test func sdrWhiteRoundingInComputedMap() throws {
  let map = try #require(avifGainMapCreate())
  defer { avifGainMapDestroy(map) }
  map.pointee.baseHdrHeadroom = avifUnsignedFraction(n: 1314292, d: 3606875113)
  map.pointee.alternateHdrHeadroom = avifUnsignedFraction(n: 1428703, d: 2097152)
  try AVIFGainMap.normalizeSDRHeadroom(&map.pointee)
  #expect(map.pointee.baseHdrHeadroom.n == 0)
  #expect(map.pointee.baseHdrHeadroom.d == 1)
  #expect(map.pointee.alternateHdrHeadroom.n == 1428703)
  let reported = 0.0016086883842945099
  try #require(avifDoubleToUnsignedFraction(reported, &map.pointee.baseHdrHeadroom) != 0)
  try AVIFGainMap.normalizeSDRHeadroom(&map.pointee)
  #expect(map.pointee.baseHdrHeadroom.n == 0)
  #expect(map.pointee.alternateHdrHeadroom.d == 2097152)
  for invalid in [
    avifUnsignedFraction(n: 1, d: 1), map.pointee.alternateHdrHeadroom,
    avifUnsignedFraction(n: 0, d: 0),
  ] {
    map.pointee.baseHdrHeadroom = invalid
    #expect(throws: Failure.self) { try AVIFGainMap.normalizeSDRHeadroom(&map.pointee) }
  }
}

@Test func preserveEDRHighlightsInImageIO() throws {
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let data = try #require(
    context.heifRepresentation(
      of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright]))
  var options = ConversionOptions()
  // Exercise direct HDR in Image I/O even when it only renders the SDR base of gain-map AVIF.
  options.hdrMode = .pq
  options.verify = .full
  let output = try convertBytes(data, options)

  func measure(_ bytes: Data) throws -> (peak: Float, mean: Double, highlights: Int) {
    let hdr = try rendition(bytes, kCGImageSourceDecodeToHDR)
    let image = CIImage(cgImage: hdr)
    var rgba = [Float](repeating: 0, count: hdr.width * hdr.height * 4)
    context.render(
      image, toBitmap: &rgba, rowBytes: hdr.width * 16, bounds: image.extent, format: .RGBAf,
      colorSpace: linear)
    var peak: Float = 0
    var sum: Double = 0
    var highlights = 0
    for i in stride(from: 0, to: rgba.count, by: 4) {
      let y = 0.229 * rgba[i] + 0.692 * rgba[i + 1] + 0.079 * rgba[i + 2]
      peak = max(peak, y)
      sum += Double(y)
      if y > 1 {
        highlights += 1
      }
    }
    // PQ contentHeadroom can describe the transfer function's range.
    // Compare the actual decoded linear luminance of both renditions.
    return (peak, sum / Double(hdr.width * hdr.height), highlights)
  }

  let source = try measure(data)
  let decoded = try measure(output)
  #expect(source.highlights > 0)
  #expect(abs(decoded.peak / source.peak - 1) < 0.1)
  #expect(abs(decoded.mean / source.mean - 1) < 0.05)
  #expect(abs(Double(decoded.highlights) / Double(source.highlights) - 1) < 0.1)
}

@Test func pqDefaultDecode() throws {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let input = try #require(
    context.heifRepresentation(
      of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright]))
  var pq = ConversionOptions()
  pq.hdrMode = .pq
  pq.verify = .full
  let adaptive = try convertBytes(input)
  for bytes in [input, adaptive] {
    let output = try convertBytes(bytes, pq)
    try AVIFSupport.read(output, full: true) { image, _ in
      #expect(image.pointee.colorPrimaries == 9)
      #expect(image.pointee.transferCharacteristics == 16)
      #expect(image.pointee.matrixCoefficients == 9)
      #expect(image.pointee.gainMap == nil)
    }
    let source = try #require(CGImageSourceCreateWithData(output as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.calculatedContentHeadroom > 2)
  }
  var depth8 = pq
  depth8.depth = 8
  #expect(throws: Failure.self) { try convertBytes(input, depth8) }
  let sdr = try convertBytes(fixture(CGColorSpace.sRGB), pq)
  try AVIFSupport.read(sdr, full: true) { image, _ in
    #expect(image.pointee.transferCharacteristics == 13)
  }
}

@Test func resolutionLimits() throws {
  let input = try fixture(CGColorSpace.sRGB, alpha: true)
  for (limits, width, height) in [
    (ResolutionLimits(), 256, 128),
    (ResolutionLimits(width: 512, height: 256, longEdge: 4096), 256, 128),
    (ResolutionLimits(width: 120), 120, 60),
    (ResolutionLimits(height: 42), 84, 42),
    (ResolutionLimits(longEdge: 98), 98, 49),
    (ResolutionLimits(megapixels: 0.008192), 128, 64),
    (ResolutionLimits(megapixels: 0.008191, width: 220, height: 94, longEdge: 160), 127, 64),
  ] {
    var options = ConversionOptions()
    options.limits = limits
    options.verify = .full
    let bytes = try convertBytes(input, options)
    try AVIFSupport.read(bytes, full: true) { image, alpha in
      #expect(alpha)
      #expect(Int(image.pointee.width) == width)
      #expect(Int(image.pointee.height) == height)
    }
  }
  for (w, h) in [(100, 100), (150, 300), (300, 150), (1, 100)] {
    let limits = ResolutionLimits(megapixels: 0.005, width: 120, height: 140, longEdge: 130)
    let size = limits.dimensions(w, h, rotated: false)
    #expect(size.width <= 120 && size.height <= 130)
    #expect(size.width * size.height <= 5000)
    #expect(abs(Int(size.width) * h - Int(size.height) * w) <= max(w, h))
  }
  let portrait = try fixture(CGColorSpace.sRGB, width: 120, height: 240)
  let square = try fixture(CGColorSpace.sRGB, width: 128, height: 128)
  for (data, w, h) in [(portrait, 45, 90), (square, 64, 64)] {
    var options = ConversionOptions()
    options.limits = ResolutionLimits(megapixels: 0.004096, height: 90)
    let output = try convertBytes(data, options)
    try AVIFSupport.read(output, full: true) { image, _ in
      #expect(Int(image.pointee.width) == w && Int(image.pointee.height) == h)
    }
  }
  let tiny = ResolutionLimits(megapixels: 0.000001)
  #expect(tiny.dimensions(100, 200, rotated: false).height == 1)
  var small = ConversionOptions()
  small.maxPixels = 100
  small.limits = tiny
  for data in [input, try convertBytes(input)] {
    #expect(throws: Failure.self) { try convertBytes(data, small) }
  }
}

@Test func resizeOrientationAndMetadata() throws {
  let jpeg = try fixture(CGColorSpace.displayP3, jpeg: true)
  let avif = try convertBytes(jpeg)
  for input in [jpeg, avif] {
    var options = ConversionOptions()
    options.verify = .full
    options.limits = ResolutionLimits(width: 50, height: 110)
    let bytes = try convertBytes(input, options)
    let src = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as NSDictionary?)
    #expect(props[kCGImagePropertyOrientation] as? Int == 6)
    #expect(props[kCGImagePropertyGPSDictionary] != nil)
    let exif = try #require(props[kCGImagePropertyExifDictionary] as? NSDictionary)
    #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == 100)
    #expect(exif[kCGImagePropertyExifPixelYDimension] as? Int == 50)
    try AVIFSupport.read(bytes, full: true) { image, _ in
      let i = image.pointee
      #expect(i.width == 100 && i.height == 50)
      #expect(i.irot.angle == 3)
      #expect(i.colorPrimaries == 12 && i.icc.size > 0)
      #expect(AVIFSupport.payload(i.xmp).range(of: Data("TestCamera".utf8)) != nil)
      let tags = try #require(CGImageMetadataCreateFromXMPData(AVIFSupport.payload(i.xmp) as CFData))
      for (key, expected) in [
        ("exif:PixelXDimension", "100"), ("exif:PixelYDimension", "50"),
        ("tiff:ImageWidth", "100"), ("tiff:ImageLength", "50"),
      ] {
        if let value = CGImageMetadataCopyStringValueWithPath(tags, nil, key as CFString) {
          #expect(value as String == expected)
        }
      }
    }
  }
}

@Test func resizedHDR() throws {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let input = try #require(
    context.heifRepresentation(
      of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright]))
  let adaptive = try convertBytes(input)
  for bytes in [input, adaptive] {
    var options = ConversionOptions()
    options.verify = .full
    options.limits = ResolutionLimits(longEdge: 128)
    let result = try convertBytes(bytes, options)
    try AVIFSupport.read(result, full: true) { image, _ in
      #expect(image.pointee.width == 128 && image.pointee.height == 64)
      let map = try #require(image.pointee.gainMap?.pointee)
      #expect(map.image.pointee.width == 64 && map.image.pointee.height == 32)
      #expect(map.alternateHdrHeadroom.n > 0)
    }
    for depth in [10, 12] {
      var pq = options
      pq.depth = depth
      pq.hdrMode = .pq
      let output = try convertBytes(bytes, pq)
      try AVIFSupport.read(output, full: true) { image, _ in
        #expect(image.pointee.width == 128 && image.pointee.height == 64)
        #expect(image.pointee.depth == UInt32(depth) && image.pointee.transferCharacteristics == 16)
        #expect(image.pointee.colorPrimaries == 9 && image.pointee.gainMap == nil)
        let pixels = try Pixels(image)
        try AVIFSupport.check(avifImageYUVToRGB(image, &pixels.rgb))
        let width = Int(image.pointee.width)
        pixels.rgb.pixels.withMemoryRebound(to: UInt16.self, capacity: width * 4) { row in
          #expect(row[4] < 30000)
          #expect(row[(width - 2) * 4] > 40000)
        }
      }
      if depth == 10 {
        let source = try #require(CGImageSourceCreateWithData(output as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.calculatedContentHeadroom > 2)
      }
    }
  }
}

@Test func invalidResolutionOptions() async {
  for (option, value) in [
    ("--max-width", "0"), ("--max-height", "-1"), ("--max-long-edge", "1.5"),
    ("--max-megapixels", "0"), ("--max-megapixels", "-2"), ("--max-megapixels", "NaN"),
    ("--max-megapixels", "inf"), ("--max-megapixels", "1x"), ("--max-megapixels", "0.0000009"),
    ("--depth", "9"), ("--quality", "101"), ("--speed", "11"),
  ] {
    await #expect(throws: Failure.self) {
      try await ImageConverterCLI.run(["convert", "-", "-o", "-", option, value])
    }
  }
}

#if SWIFT_PACKAGE
private final class TestBundleMarker {}

@Test func convertStreams() throws {
  let tool = Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent()
    .appendingPathComponent("imageconverter")
  let input = try fixture(CGColorSpace.sRGB)
  for (value, expectedStatus) in [("0.002048", 0), ("NaN", 1)] {
    let process = Process()
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    process.executableURL = tool
    process.arguments = [
      "convert", "-", "-o", "-", "--max-megapixels", value, "--verify", "full",
    ]
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    if expectedStatus == 0 { try stdin.fileHandleForWriting.write(contentsOf: input) }
    try stdin.fileHandleForWriting.close()
    let bytes = try stdout.fileHandleForReading.readToEnd() ?? Data()
    let diagnostics = try stderr.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    #expect(process.terminationStatus == expectedStatus)
    if expectedStatus == 0 {
      #expect(diagnostics.isEmpty)
      try AVIFSupport.read(bytes, full: true) { image, _ in
        #expect(image.pointee.width == 64 && image.pointee.height == 32)
      }
    } else {
      #expect(bytes.isEmpty)
      #expect(String(decoding: diagnostics, as: UTF8.self).contains("--max-megapixels"))
    }
  }
}
#endif
