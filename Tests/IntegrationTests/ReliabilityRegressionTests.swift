import CAVIF
import CoreGraphics
import CryptoKit
import Foundation
import ImageAVIFSupport
import ImageConverterKit
import ImageCore
import ImageDecoders
import ImageEncoders
import ImageIO
import ImageProcessing
import ImageVerification
import Testing
import UniformTypeIdentifiers

// MARK: - Fixtures/helpers

private func relPNG(
  _ spaceName: CFString, width: Int = 64, height: Int = 32,
  files: ((CGContext, Int, Int) -> Void)? = nil
) throws -> Data {
  let space = try #require(CGColorSpace(name: spaceName))
  let ctx = try #require(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  if let files {
    files(ctx, width, height)
  } else {
    for x in 0..<width {
      ctx.setFillColor(
        red: CGFloat(x) / CGFloat(max(1, width - 1)), green: 0.4, blue: 0.7, alpha: 1)
      ctx.fill(CGRect(x: x, y: 0, width: 1, height: height))
    }
  }
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func relOrientedQuadrants(_ orientation: Int) throws -> Data {
  let w = 36, h = 20
  let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
  let ctx = try #require(
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  ctx.setFillColor(red: 0.9, green: 0.05, blue: 0.05, alpha: 1)
  ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h / 2))
  ctx.setFillColor(red: 0.05, green: 0.9, blue: 0.05, alpha: 1)
  ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h / 2))
  ctx.setFillColor(red: 0.05, green: 0.05, blue: 0.9, alpha: 1)
  ctx.fill(CGRect(x: 0, y: h / 2, width: w / 2, height: h / 2))
  ctx.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
  ctx.fill(CGRect(x: w / 2, y: h / 2, width: w / 2, height: h / 2))
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(
    dest, ctx.makeImage()!,
    [kCGImagePropertyOrientation: orientation] as CFDictionary)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private struct ThumbnailSummary: Equatable {
  var width: Int
  var height: Int
  var labels: [String]
}

private func relThumbnailSummary(_ data: Data) throws -> ThumbnailSummary {
  let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
  let options: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceThumbnailMaxPixelSize: 128,
  ]
  let image = try #require(
    CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
  let w = image.width, h = image.height
  let ctx = try #require(
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  ctx.interpolationQuality = .none
  ctx.setBlendMode(.copy)
  ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
  let raw = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
  func label(_ x: Int, _ y: Int) -> String {
    let i = (y * w + x) * 4
    let r = Int(raw[i]), g = Int(raw[i + 1]), b = Int(raw[i + 2])
    if r > 180 && g > 180 && b > 180 { return "W" }
    if r > 135 && g < 110 && b < 110 { return "R" }
    if g > 135 && r < 110 && b < 110 { return "G" }
    if b > 135 && r < 110 && g < 110 { return "B" }
    return "?\(r),\(g),\(b)"
  }
  return ThumbnailSummary(
    width: w, height: h,
    labels: [
      label(w / 4, h / 4), label(3 * w / 4, h / 4),
      label(w / 4, 3 * h / 4), label(3 * w / 4, 3 * h / 4),
    ])
}

private func relMinimalExif(orientation: Int) -> Data {
  let bytes: [UInt8] = [
    0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08,  // TIFF header, big endian
    0x00, 0x01,  // one IFD entry
    0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01,  // Orientation SHORT[1]
    UInt8((orientation >> 8) & 0xFF), UInt8(orientation & 0xFF), 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,  // no next IFD
  ]
  return Data(bytes)
}

private func relQuadrantAVIF(
  angle: Int? = nil, axis: Int? = nil, exifOrientation: Int? = nil
) throws -> Data {
  let source = try ImageDecoders.decode(relOrientedQuadrants(1)).base
  let image = try #require(avifImageCreate(36, 20, 8, AVIF_PIXEL_FORMAT_YUV444))
  defer { avifImageDestroy(image) }
  image.pointee.yuvRange = AVIF_RANGE_FULL
  image.pointee.colorPrimaries = 1
  image.pointee.transferCharacteristics = 13
  image.pointee.matrixCoefficients = 1
  if let exifOrientation {
    let exif = relMinimalExif(orientation: exifOrientation)
    try exif.withUnsafeBytes { bytes in
      try AVIFSupport.check(
        avifImageSetMetadataExif(
          image, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
    }
  }
  var flags: UInt32 = 0
  if let angle {
    flags |= UInt32(AVIF_TRANSFORM_IROT.rawValue)
    image.pointee.irot.angle = UInt8(angle)
  }
  if let axis {
    flags |= UInt32(AVIF_TRANSFORM_IMIR.rawValue)
    image.pointee.imir.axis = UInt8(axis)
  }
  // Override any transform inferred from EXIF by avifImageSetMetadataExif.
  image.pointee.transformFlags = flags
  if angle == nil { image.pointee.irot.angle = 0 }
  if axis == nil { image.pointee.imir.axis = 0 }

  let rgb = try Pixels(image)
  let out = UnsafeMutableRawPointer(rgb.rgb.pixels).assumingMemoryBound(to: UInt16.self)
  let count = source.width * source.height
  for i in 0..<count {
    let o = i * 4
    let encoded = ColorMath.encodeRGB(
      source.rgba[o], source.rgba[o + 1], source.rgba[o + 2],
      primaries: .srgb, transfer: .sRGB)
    out[o] = UInt16(max(0, min(65535, (encoded.0 * 65535).rounded())))
    out[o + 1] = UInt16(max(0, min(65535, (encoded.1 * 65535).rounded())))
    out[o + 2] = UInt16(max(0, min(65535, (encoded.2 * 65535).rounded())))
    out[o + 3] = 65535
  }
  rgb.rgb.ignoreAlpha = 1
  try AVIFSupport.check(avifImageRGBToYUV(image, &rgb.rgb))
  let settings = AVIFEncodeSettings(
    speed: 10, quality: 100, qualityAlpha: 100, qualityGainMap: 100,
    threads: 1, fullVerify: false)
  return try AVIFSupport.encode(image, settings)
}

private func relPQPNG() throws -> Data {
  let width = 64, height = 32
  let space = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
  var words = [UInt16](repeating: 0, count: width * height * 4)
  for y in 0..<height {
    for x in 0..<width {
      let v = Float(x) / Float(width - 1)
      let o = (y * width + x) * 4
      words[o] = UInt16(min(65535, (ColorMath.linearToPQ(v) * 65535).rounded()))
      words[o + 1] = UInt16(min(65535, (ColorMath.linearToPQ(v * 0.6) * 65535).rounded()))
      words[o + 2] = UInt16(min(65535, (ColorMath.linearToPQ(v * 0.3) * 65535).rounded()))
      words[o + 3] = 65535
    }
  }
  let provider = try #require(CGDataProvider(data: words.withUnsafeBytes { Data($0) } as CFData))
  let image = try #require(
    CGImage(
      width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
      bytesPerRow: width * 8, space: space,
      bitmapInfo: CGBitmapInfo(
        rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, image, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func relMetadataPNG() throws -> Data {
  let w = 48, h = 24
  let ctx = try #require(
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  for x in 0..<w {
    ctx.setFillColor(red: CGFloat(x) / CGFloat(w - 1), green: 0.3, blue: 0.6, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: h))
  }
  let props: [CFString: Any] = [
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: [
      kCGImagePropertyGPSLatitude: 35.5, kCGImagePropertyGPSLatitudeRef: "N",
    ],
    kCGImagePropertyExifDictionary: [
      kCGImagePropertyExifDateTimeOriginal: "2023:04:01 23:00:01",
      kCGImagePropertyExifMakerNote: Data("REL_MAKERNOTE".utf8),
    ],
  ]
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func relPNGChunk(_ type: String, _ payload: [UInt8]) -> Data {
  var out = Data()
  var length = UInt32(payload.count).bigEndian
  withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
  let typeBytes = Array(type.utf8)
  out.append(contentsOf: typeBytes)
  out.append(contentsOf: payload)
  var crcTable = [UInt32](repeating: 0, count: 256)
  for i in 0..<256 {
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    crcTable[i] = c
  }
  var crc: UInt32 = 0xFFFFFFFF
  for byte in typeBytes + payload {
    crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
  }
  crc ^= 0xFFFFFFFF
  var big = crc.bigEndian
  withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
  return out
}

private func relPNGWithNestedXMP() throws -> Data {
  let png = try relPNG(CGColorSpace.sRGB, width: 32, height: 16)
  let xmp = """
    <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
     <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about="" xmlns:evil="https://example.com/ns/1.0/">
       <evil:Nested><rdf:Bag><rdf:li>SECRET_NESTED_PII</rdf:li></rdf:Bag></evil:Nested>
      </rdf:Description>
     </rdf:RDF>
    </x:xmpmeta>
    <?xpacket end="w"?>
    """
  let payload =
    Array("XML:com.adobe.xmp".utf8) + [0, 0, 0, 0, 0] + Array(xmp.utf8)
  let chunk = relPNGChunk("iTXt", payload)
  let bytes = [UInt8](png)
  // Insert right after IHDR.
  let ihdrEnd = 8 + 12 + 13
  var out = Data(bytes[0..<ihdrEnd])
  out.append(chunk)
  out.append(contentsOf: bytes[ihdrEnd...])
  return out
}

private func relColorBarsPNG() throws -> Data {
  let colors: [(CGFloat, CGFloat, CGFloat, String)] = [
    (0.9, 0.05, 0.05, "R"), (0.05, 0.9, 0.05, "G"), (0.05, 0.05, 0.9, "B"),
    (0.5, 0.5, 0.5, "Gray"), (0.95, 0.95, 0.95, "W"),
  ]
  return try relPNG(CGColorSpace.sRGB, width: 100, height: 20) { ctx, w, h in
    for (i, color) in colors.enumerated() {
      ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
      ctx.fill(CGRect(x: i * (w / colors.count), y: 0, width: w / colors.count, height: h))
    }
  }
}

// MARK: - Orientation

@Test func avifIrotImirAndExifOrientationHandlingIsCorrect() throws {
  var references: [Int: ThumbnailSummary] = [:]
  for orientation in 1...8 {
    references[orientation] = try relThumbnailSummary(
      relOrientedQuadrants(orientation))
  }

  let rotateOnly: [(Int, Int)] = [(1, 8), (2, 3), (3, 6)]
  for (angle, expectedOrientation) in rotateOnly {
    let data = try relQuadrantAVIF(angle: angle)
    let descriptor = try ImageDecoders.probe(data)
    #expect(descriptor.metadata.orientation == expectedOrientation)
    let thumb = try relThumbnailSummary(data)
    #expect(thumb.width == references[expectedOrientation]!.width)
    #expect(thumb.height == references[expectedOrientation]!.height)
    #expect(thumb.labels == references[expectedOrientation]!.labels)
  }

  let mirrorOnly: [(Int, Int)] = [(0, 4), (1, 2)]
  for (axis, expectedOrientation) in mirrorOnly {
    let data = try relQuadrantAVIF(axis: axis)
    let descriptor = try ImageDecoders.probe(data)
    #expect(descriptor.metadata.orientation == expectedOrientation)
    #expect(try relThumbnailSummary(data).labels == references[expectedOrientation]!.labels)
  }

  let both: [(Int, Int, Int)] = [
    (0, 1, 5), (0, 2, 2), (0, 3, 7),
    (1, 1, 7), (1, 2, 4), (1, 3, 5),
  ]
  for (axis, angle, expectedOrientation) in both {
    let data = try relQuadrantAVIF(angle: angle, axis: axis)
    let descriptor = try ImageDecoders.probe(data)
    #expect(descriptor.metadata.orientation == expectedOrientation)
    #expect(try relThumbnailSummary(data).labels == references[expectedOrientation]!.labels)
  }

  // EXIF-only orientation (no irot/imir) is honored as a fallback and
  // materialized into normative transform signaling when converting.
  // (Some AVIF readers ignore EXIF orientation when no transform box exists.)
  let exifOnly = try relQuadrantAVIF(exifOrientation: 6)
  let exifOnlyDescriptor = try ImageDecoders.probe(exifOnly)
  #expect(exifOnlyDescriptor.metadata.orientation == 6)
  var exifOptions = ConversionOptions()
  exifOptions.format = .png
  exifOptions.metadata = .none
  exifOptions.verify = .full
  let exifPNG = try ImageConverterEngine.convert(exifOnly, options: exifOptions)
  #expect(try ImageDecoders.probe(exifPNG).metadata.orientation == 6)
  let exifThumb = try relThumbnailSummary(exifPNG)
  #expect(exifThumb.width == references[6]!.width && exifThumb.height == references[6]!.height)
  #expect(exifThumb.labels == references[6]!.labels)

  // Matching EXIF and transform orientation is accepted, never double-applied.
  let matching = try relQuadrantAVIF(angle: 3, exifOrientation: 6)
  let matchingDescriptor = try ImageDecoders.probe(matching)
  #expect(matchingDescriptor.metadata.orientation == 6)
  #expect(matchingDescriptor.displayWidth == 20 && matchingDescriptor.displayHeight == 36)
  #expect(try relThumbnailSummary(matching).labels == references[6]!.labels)
  var convertOptions = ConversionOptions()
  convertOptions.metadata = .none
  convertOptions.verify = .full
  let converted = try ImageConverterEngine.convert(matching, options: convertOptions)
  #expect(try ImageDecoders.probe(converted).metadata.orientation == 6)
  #expect(try relThumbnailSummary(converted).labels == references[6]!.labels)

  // Conflict between EXIF orientation 6 and irot representing orientation 8.
  let conflicting = try relQuadrantAVIF(angle: 1, exifOrientation: 6)
  #expect(throws: Failure.self) { _ = try ImageDecoders.probe(conflicting) }
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(conflicting, options: ConversionOptions())
  }
}

@Test func orientationVisualAppearanceSurvivesAllCodecsAndResize() throws {
  var references: [Int: ThumbnailSummary] = [:]
  for orientation in 1...8 {
    references[orientation] = try relThumbnailSummary(relOrientedQuadrants(orientation))
  }
  for orientation in 1...8 {
    let input = try relOrientedQuadrants(orientation)
    let reference = references[orientation]!
    for codec in [Codec.avif, .heic, .png] {
      var options = ConversionOptions()
      options.format = codec
      options.metadata = .none
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let thumb = try relThumbnailSummary(output)
      #expect(thumb.width == reference.width && thumb.height == reference.height)
      #expect(thumb.labels == reference.labels, "orientation \(orientation) \(codec.rawValue)")
    }
  }

  var resized = ConversionOptions()
  resized.limits.width = 10
  resized.metadata = .none
  resized.verify = .full
  let output = try ImageConverterEngine.convert(
    relOrientedQuadrants(6), options: resized)
  let thumb = try relThumbnailSummary(output)
  #expect(thumb.width == 10 && thumb.height == 18)
  #expect(thumb.labels == references[6]!.labels)
}

// MARK: - Verification and metadata

@Test func verificationChecksGainMapHeadroomMetadataAndFormat() throws {
  let pq = try relPQPNG()
  var options = ConversionOptions()
  options.format = .avif
  options.hdrMode = .gainmap
  options.metadata = .none
  options.verify = .header
  let gainMap = try ImageConverterEngine.convert(pq, options: options)
  let header = try ImageVerification.verify(gainMap, mode: .header)
  #expect(!header.fullDecodePassed)
  let full = try ImageVerification.verify(gainMap, mode: .full)
  #expect(full.fullDecodePassed)
  let d = header.descriptor
  #expect(d.dynamicRange == .hdr && d.hdrRepresentation == .isoGainMap)
  #expect(d.gainMap.present && d.gainMap.format == .iso21496_1)
  #expect((d.gainMap.headroomStops ?? 0) > 0)
  #expect(d.gainMap.alternateTransfer == .pq && d.gainMap.alternatePrimaries == .bt2020)
  #expect(d.color.cicp?.transferCharacteristics == 13)

  let baseSpec = ExpectedOutputSpec(
    codec: .avif, width: d.width, height: d.height,
    orientation: d.metadata.orientation, displayWidth: d.displayWidth,
    displayHeight: d.displayHeight, bitDepth: d.bitDepth, alpha: d.alpha,
    dynamicRange: .hdr, hdrRepresentation: .isoGainMap, primaries: .bt2020,
    transfer: .sRGB, whitePoint: .d65, icc: .none, cicp: d.color.cicp,
    expectGainMap: true, metadataPolicy: .none, inputMetadata: d.metadata)
  #expect(
    try ImageVerification.verify(gainMap, mode: .full, expected: baseSpec).fullDecodePassed)

  var wrongPlane = baseSpec
  wrongPlane.gainMapDepth = 8
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(gainMap, mode: .header, expected: wrongPlane)
  }
  wrongPlane.gainMapDepth = nil
  wrongPlane.gainMapScale = 4
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(gainMap, mode: .header, expected: wrongPlane)
  }
  var noGainMap = baseSpec
  noGainMap.expectGainMap = false
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(gainMap, mode: .header, expected: noGainMap)
  }
  var wrongHeadroom = baseSpec
  wrongHeadroom.dynamicRange = .sdr
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(gainMap, mode: .header, expected: wrongHeadroom)
  }
  var metadataExpectation = baseSpec
  metadataExpectation.metadataPolicy = .preserve
  metadataExpectation.inputMetadata = MetadataInfo(orientation: 1, hasGPS: true)
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(gainMap, mode: .header, expected: metadataExpectation)
  }

  // A preserved metadata output must fail an expected metadata=none check.
  let metadataInput = try relMetadataPNG()
  let metadataDescriptor = try ImageDecoders.probe(metadataInput)
  #expect(metadataDescriptor.metadata.hasGPS && metadataDescriptor.metadata.hasDateTime)
  var keptOptions = ConversionOptions()
  keptOptions.verify = .full
  keptOptions.metadata = .preserve
  let kept = try ImageConverterEngine.convert(metadataInput, options: keptOptions)
  let keptDescriptor = try ImageDecoders.probe(kept)
  #expect(keptDescriptor.metadata.hasGPS)
  let keptSpec = ExpectedOutputSpec(
    codec: keptDescriptor.codec, width: keptDescriptor.width, height: keptDescriptor.height,
    orientation: keptDescriptor.metadata.orientation,
    displayWidth: keptDescriptor.displayWidth, displayHeight: keptDescriptor.displayHeight,
    bitDepth: keptDescriptor.bitDepth, alpha: keptDescriptor.alpha,
    dynamicRange: keptDescriptor.dynamicRange,
    hdrRepresentation: keptDescriptor.hdrRepresentation,
    primaries: keptDescriptor.color.primaries, transfer: keptDescriptor.color.transfer,
    whitePoint: keptDescriptor.color.whitePoint, icc: .matching,
    cicp: keptDescriptor.color.cicp, expectGainMap: false, metadataPolicy: .none,
    inputMetadata: metadataDescriptor.metadata)
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(kept, mode: .header, expected: keptSpec)
  }

  // Image I/O output containers are really encoded with the requested format.
  let pngInput = try relPNG(CGColorSpace.sRGB)
  for codec in [Codec.png, .heic, .jpeg] {
    var formatOptions = ConversionOptions()
    formatOptions.format = codec
    formatOptions.verify = .header
    let output = try ImageConverterEngine.convert(pngInput, options: formatOptions)
    let bytes = [UInt8](output.prefix(16))
    switch codec {
    case .png:
      #expect(Array(bytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    case .jpeg:
      #expect(Array(bytes.prefix(3)) == [0xFF, 0xD8, 0xFF])
    case .heic:
      #expect(String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp")
      let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
      #expect(["heic", "heix", "hevc", "hevx", "mif1"].contains(brand))
    default:
      Issue.record("unexpected codec")
    }
    #expect(try ImageDecoders.probe(output).codec == codec)
    let report = try ImageVerification.verify(output, mode: .full)
    #expect(report.descriptor.codec == codec)
  }
}

@Test func nestedUnknownXMPIsDroppedForWebAndNoneButPreserved() throws {
  let input = try relPNGWithNestedXMP()
  let descriptor = try ImageDecoders.probe(input)
  #expect(descriptor.metadata.hasXMP)
  for codec in [Codec.avif, .png, .heic, .jpeg] {
    for policy in [MetadataPolicy.web, .none] {
      var options = ConversionOptions()
      options.format = codec
      options.metadata = policy
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let outDescriptor = try ImageDecoders.probe(output)
      #expect(!outDescriptor.metadata.hasXMP, "\(codec.rawValue) \(policy.rawValue)")
      #expect(output.range(of: Data("SECRET_NESTED_PII".utf8)) == nil)
      #expect(output.range(of: Data("example.com/ns/1.0".utf8)) == nil)
    }
    var preserve = ConversionOptions()
    preserve.format = codec
    preserve.metadata = .preserve
    preserve.verify = .full
    let preserved = try ImageConverterEngine.convert(input, options: preserve)
    let preservedDescriptor = try ImageDecoders.probe(preserved)
    #expect(preservedDescriptor.metadata.hasXMP, "preserve \(codec.rawValue)")
    #expect(preserved.range(of: Data("SECRET_NESTED_PII".utf8)) != nil)
  }
}

// MARK: - Batch, receipts, concurrency

private final class RelBundleMarker {}
private struct RelCLIResult {
  let status: Int32
  let stdout: Data
  let stderr: Data
}

private func relRunCLI(_ args: [String], stdin: Data? = nil) throws -> RelCLIResult {
  let tool = Bundle(for: RelBundleMarker.self).bundleURL.deletingLastPathComponent()
    .appendingPathComponent("imageconverter")
  let process = Process()
  let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
  process.executableURL = tool
  process.arguments = args
  process.standardInput = stdinPipe
  process.standardOutput = stdoutPipe
  process.standardError = stderrPipe
  try process.run()
  if let stdin { try stdinPipe.fileHandleForWriting.write(contentsOf: stdin) }
  try stdinPipe.fileHandleForWriting.close()
  let out = try stdoutPipe.fileHandleForReading.readToEnd() ?? Data()
  let err = try stderrPipe.fileHandleForReading.readToEnd() ?? Data()
  process.waitUntilExit()
  return RelCLIResult(status: process.terminationStatus, stdout: out, stderr: err)
}

@Test func batchReceiptsHandlePartialsStaleVersionsAndParallelPublish() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let inputDir = dir.appendingPathComponent("in")
  let outputDir = dir.appendingPathComponent("out")
  try FileManager.default.createDirectory(at: inputDir, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
  let inputFile = inputDir.appendingPathComponent("a.png")
  let pixels = try relPNG(CGColorSpace.sRGB)
  try pixels.write(to: inputFile)
  // A leftover interrupted temp file must not block conversion or resume.
  try Data("partial".utf8).write(to: outputDir.appendingPathComponent(".old.partial"))

  var options = ConversionOptions()
  options.verify = .full
  try await ImageConverterBatch.run(
    input: inputDir, output: outputDir, options: options, jobs: 2)
  let final = outputDir.appendingPathComponent("a.png.avif")
  let bytes = try Data(contentsOf: final)
  var receipt = Data(count: 32)
  let count = receipt.withUnsafeMutableBytes {
    getxattr(final.path, "com.imageconverter.receipt", $0.baseAddress, 32, 0, 0)
  }
  #expect(count == 32)
  let staleKey = options.receiptKey.replacingOccurrences(of: "v6/", with: "v5/")
  #expect(staleKey != options.receiptKey)
  var staleHash = SHA256()
  staleHash.update(data: pixels)
  staleHash.update(data: Data(staleKey.utf8))
  staleHash.update(data: bytes)
  let staleReceipt = Data(staleHash.finalize())
  let staleStatus = staleReceipt.withUnsafeBytes {
    setxattr(final.path, "com.imageconverter.receipt", $0.baseAddress, $0.count, 0, 0)
  }
  #expect(staleStatus == 0)
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(
      input: inputDir, output: outputDir, options: options, jobs: 2)
  }
  #expect(try Data(contentsOf: final) == bytes)

  var goodHash = SHA256()
  goodHash.update(data: pixels)
  goodHash.update(data: Data(options.receiptKey.utf8))
  goodHash.update(data: bytes)
  let goodReceipt = Data(goodHash.finalize())
  let goodStatus = goodReceipt.withUnsafeBytes {
    setxattr(final.path, "com.imageconverter.receipt", $0.baseAddress, $0.count, 0, 0)
  }
  #expect(goodStatus == 0)
  try await ImageConverterBatch.run(
    input: inputDir, output: outputDir, options: options, jobs: 2)
  #expect(try Data(contentsOf: final) == bytes)

  // Concurrent publishers never overwrite each other; exactly one wins.
  let raceDir = dir.appendingPathComponent("race")
  try FileManager.default.createDirectory(at: raceDir, withIntermediateDirectories: true)
  let raceFile = raceDir.appendingPathComponent("same.avif")
  let payloads = (0..<8).map { Data("payload-\($0)".utf8) }
  let successes = await withTaskGroup(of: Bool.self) { group -> Int in
    for payload in payloads {
      group.addTask {
        do {
          try publish(payload, to: raceFile, receipt: nil)
          return true
        } catch {
          return false
        }
      }
    }
    var result = 0
    for await ok in group where ok { result += 1 }
    return result
  }
  #expect(successes == 1)
  #expect(payloads.contains(try Data(contentsOf: raceFile)))
}

@Test func batchAndConvertCLIPreserveOutputsOnPartialFailure() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let inputDir = dir.appendingPathComponent("in")
  let outputDir = dir.appendingPathComponent("out")
  try FileManager.default.createDirectory(at: inputDir, withIntermediateDirectories: true)
  try relPNG(CGColorSpace.sRGB).write(to: inputDir.appendingPathComponent("good.png"))
  try Data("not an image".utf8).write(to: inputDir.appendingPathComponent("bad.png"))
  let batch = try relRunCLI([
    "batch", inputDir.path, "-o", outputDir.path, "--verify", "full",
  ])
  #expect(batch.status == 1)
  #expect(batch.stdout.isEmpty)
  #expect(!batch.stderr.isEmpty)
  let goodOutput = outputDir.appendingPathComponent("good.png.avif")
  #expect(FileManager.default.fileExists(atPath: goodOutput.path))
  #expect(try ImageDecoders.probe(try Data(contentsOf: goodOutput)).codec == .avif)
  #expect(!FileManager.default.fileExists(atPath: outputDir.appendingPathComponent("bad.png.avif").path))

  let existing = dir.appendingPathComponent("existing.png")
  try Data("keep me".utf8).write(to: existing)
  let single = try relRunCLI([
    "convert", inputDir.appendingPathComponent("good.png").path, "-o", existing.path,
  ])
  #expect(single.status == 1)
  #expect(single.stdout.isEmpty)
  #expect(try Data(contentsOf: existing) == Data("keep me".utf8))
}

// MARK: - Gradients and independent references

@Test func highChromaHDRGradientConvertsWithoutClippingOrAlphaChange() throws {
  let width = 256, height = 16
  var rgba = [Float](repeating: 0, count: width * height * 4)
  for y in 0..<height {
    for x in 0..<width {
      let intensity = Float(x % 64) / 63.0 * 4.0
      let band = x / 64
      let o = (y * width + x) * 4
      switch band {
      case 0: rgba[o] = intensity
      case 1: rgba[o + 1] = intensity
      case 2: rgba[o + 2] = intensity
      default:
        rgba[o] = intensity
        rgba[o + 1] = intensity * 0.5
      }
      rgba[o + 3] = 0.4
    }
  }
  let source = PixelImage(width: width, height: height, rgba: rgba, hasAlpha: true)
  let pqICC = try #require(ICCProfile.canonicalData(primaries: .bt2020, transfer: .pq))
  let pqPNG = try ImageEncoders.encodeImageIO(
    codec: .png, image: source, representation: .pq, primaries: .bt2020,
    depth: 16, metadata: SourceMetadata(), options: ConversionOptions(),
    iccProfile: pqICC)
  let descriptor = try ImageDecoders.probe(pqPNG)
  #expect(descriptor.isHDR && descriptor.color.transfer == .pq)

  for method in [ToneMappingMethod.referenceWhite, .reinhard, .hable] {
    var options = ConversionOptions()
    options.format = .png
    options.dynamicRange = .sdr
    options.toneMapping = method
    options.verify = .full
    let output = try ImageConverterEngine.convert(pqPNG, options: options)
    let decoded = try ImageDecoders.decode(output).base
    #expect(decoded.hasAlpha)
    var previousBandLuminance = [Float](repeating: -1, count: 4)
    var distinctLevels = Set<Int>()
    for y in stride(from: 1, to: height, by: 5) {
      for x in 0..<width {
        let o = (y * width + x) * 4
        let r = decoded.rgba[o], g = decoded.rgba[o + 1], b = decoded.rgba[o + 2]
        #expect(r.isFinite && g.isFinite && b.isFinite)
        #expect(r >= -0.001 && g >= -0.001 && b >= -0.001)
        #expect(r <= 1.05 && g <= 1.05 && b <= 1.05)
        #expect(abs(decoded.rgba[o + 3] - 0.4) < 0.03)
        let band = x / 64
        let local = x % 64
        if local == 0 { previousBandLuminance[band] = -1 }
        let lum = ColorMath.luminance(r, g, b)
        #expect(lum >= previousBandLuminance[band] - 0.04, "non-monotonic \(method)")
        previousBandLuminance[band] = lum
        distinctLevels.insert(Int((lum * 255).rounded()))
      }
    }
    #expect(distinctLevels.count > 32)
  }
}

@Test func independentDecodersConfirmKnownColorsAndActualFormats() throws {
  let bars = try relColorBarsPNG()
  let expected = ["R", "G", "B", "Gray", "W"]
  for codec in [Codec.avif, .heic, .png, .jpeg] {
    var options = ConversionOptions()
    options.format = codec
    options.verify = .full
    let output = try ImageConverterEngine.convert(bars, options: options)
    let bytes = [UInt8](output.prefix(16))
    switch codec {
    case .avif:
      #expect(String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp")
      try AVIFSupport.read(output, full: true) { image, _ in
        let rgb = try Pixels(image)
        try AVIFSupport.check(avifImageYUVToRGB(image, &rgb.rgb))
        let ptr = UnsafeMutableRawPointer(rgb.rgb.pixels).assumingMemoryBound(to: UInt16.self)
        let w = Int(rgb.rgb.width), h = Int(rgb.rgb.height), row = Int(rgb.rgb.rowBytes) / 2
        for (i, want) in expected.enumerated() {
          let x = i * (w / expected.count) + w / (expected.count * 2)
          let y = h / 2
          let o = y * row + x * 4
          let r = Int(ptr[o]) >> 8, g = Int(ptr[o + 1]) >> 8, b = Int(ptr[o + 2]) >> 8
          #expect(relColorLabel(r, g, b) == want, "libavif \(want): \(r),\(g),\(b)")
        }
      }
    default:
      let source = try #require(CGImageSourceCreateWithData(output as CFData, nil))
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      let w = image.width, h = image.height
      let ctx = try #require(
        CGContext(
          data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      let raw = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
      for (i, want) in expected.enumerated() {
        let x = i * (w / expected.count) + w / (expected.count * 2)
        let y = h / 2
        let o = (y * w + x) * 4
        #expect(
          relColorLabel(Int(raw[o]), Int(raw[o + 1]), Int(raw[o + 2])) == want,
          "ImageIO \(codec.rawValue) \(want): \(raw[o]),\(raw[o + 1]),\(raw[o + 2])")
      }
    }
  }
}

private func relColorLabel(_ r: Int, _ g: Int, _ b: Int) -> String {
  if r > 190 && g > 190 && b > 190 { return "W" }
  if abs(r - 128) < 35 && abs(g - 128) < 35 && abs(b - 128) < 35 { return "Gray" }
  if r > 130 && g < 110 && b < 110 { return "R" }
  if g > 130 && r < 110 && b < 110 { return "G" }
  if b > 130 && r < 110 && g < 110 { return "B" }
  return "?\(r),\(g),\(b)"
}

@Test func malformedProfileOffsetsAndCountsAreRejected() throws {
  let profile = try #require(ICCProfile.canonicalData(primaries: .srgb, transfer: .sRGB))
  for field in [0, 128, 136, 140] {
    var invalid = profile
    invalid.replaceSubrange(field..<(field + 4), with: [0xff, 0xff, 0xff, 0xff])
    #expect(!ICCProfile.analyze(invalid).isValid)
  }
  #expect(!ICCProfile.analyze(Data(profile.prefix(132))).isValid)
}

@Test func fullVerificationRejectsLostHighlightsWithValidPQSignaling() throws {
  let image = PixelImage(
    width: 32, height: 32, rgba: [Float](repeating: 1, count: 32 * 32 * 4), hasAlpha: false)
  let profile = try #require(ICCProfile.canonicalData(primaries: .bt2020, transfer: .pq))
  let bytes = try ImageEncoders.encodeImageIO(
    codec: .png, image: image, representation: .pq, primaries: .bt2020,
    depth: 16, metadata: SourceMetadata(), options: ConversionOptions(), iccProfile: profile)
  let d = try ImageDecoders.probe(bytes)
  var expected = ExpectedOutputSpec(
    codec: .png, width: 32, height: 32, orientation: 1, displayWidth: 32, displayHeight: 32,
    bitDepth: 16, alpha: false, dynamicRange: .hdr, hdrRepresentation: .pq,
    primaries: .bt2020, transfer: .pq, whitePoint: .d65, icc: .matching,
    expectGainMap: false, metadataPolicy: .preserve, inputMetadata: d.metadata)
  expected.sourceHDRPeak = 3
  _ = try ImageVerification.verify(bytes, mode: .header, expected: expected)
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(bytes, mode: .full, expected: expected)
  }
}

@Test func nearOpaque16BitAlphaSurvivesPNGAndPreventJPEGExport() throws {
  var rgba = [Float](repeating: 0.25, count: 16 * 16 * 4)
  for i in 0..<(16 * 16) { rgba[4 * i + 3] = 1 - 16.0 / 65535 }
  let image = PixelImage(width: 16, height: 16, rgba: rgba, hasAlpha: true)
  let profile = try #require(ICCProfile.canonicalData(primaries: .srgb, transfer: .sRGB))
  let bytes = try ImageEncoders.encodeImageIO(
    codec: .png, image: image, representation: .sdr, primaries: .srgb, depth: 16,
    metadata: SourceMetadata(), options: ConversionOptions(), iccProfile: profile)
  var options = ConversionOptions()
  options.format = .png
  options.depth = 16
  options.verify = .full
  let png = try ImageConverterEngine.convert(bytes, options: options)
  #expect(try ImageDecoders.probe(png).alpha)
  options.format = .avif
  for depth in [8, 10, 12] {
    options.depth = depth
    let avif = try ImageConverterEngine.convert(bytes, options: options)
    #expect(try ImageDecoders.probe(avif).alpha == (depth == 12))
  }
  options.format = .jpeg
  options.depth = 8
  #expect(throws: Failure.self) { _ = try ImageConverterEngine.convert(bytes, options: options) }
}
