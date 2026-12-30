import CAVIF
import CoreGraphics
import CoreImage
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageConverterKit
import ImageDecoders
import ImageEncoders
import ImageIO
import ImageProcessing
import ImageVerification
import Testing

private func pngChunk(_ type: String, _ payload: [UInt8]) -> Data {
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
  for b in typeBytes + payload {
    crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
  }
  crc ^= 0xFFFFFFFF
  var be = crc.bigEndian
  withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
  return out
}

private func injectPNGChunk(_ png: Data, after type: String, chunkType: String, payload: [UInt8]) throws -> Data {
  let bytes = [UInt8](png)
  var offset = 8
  while offset + 12 <= bytes.count {
    let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
      | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
    let name = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
    let end = offset + 12 + length
    if name == type {
      var out = Data(bytes[0..<end])
      out.append(pngChunk(chunkType, payload))
      out.append(contentsOf: bytes[end...])
      return out
    }
    offset = end
  }
  throw Failure("chunk not found")
}

private func customICCData() throws -> Data {
  guard var icc = ICCProfile.canonicalData(primaries: .srgb, transfer: .sRGB) else {
    throw Failure("canonical sRGB ICC unavailable")
  }
  let bytes = [UInt8](icc)
  func be32(_ o: Int) -> Int {
    Int(bytes[o]) << 24 | Int(bytes[o + 1]) << 16 | Int(bytes[o + 2]) << 8 | Int(bytes[o + 3])
  }
  let count = min(be32(128), (bytes.count - 132) / 12)
  var mutated = false
  for i in 0..<count {
    let entry = 132 + i * 12
    let sig = String(bytes: bytes[entry..<(entry + 4)], encoding: .ascii) ?? ""
    let offset = be32(entry + 4)
    if sig == "desc" {
      // Make the description unrecognizable so classification relies on the
      // deliberately non-standard colorant matrix values.
      let start = offset + 12
      let length = min(32, be32(offset + 8))
      if start + length <= icc.count, length > 4 {
        icc.replaceSubrange(start..<(start + length), with: Data(repeating: 0x58, count: length))
      }
      mutated = true
    }
    if sig == "rXYZ" {
      // Shift the red X colorant away from all standard primaries.
      let value = Int32(0.55 * 65536).bigEndian
      withUnsafeBytes(of: value) { icc.replaceSubrange((offset + 8)..<(offset + 12), with: $0) }
      mutated = true
    }
  }
  guard mutated else { throw Failure("could not mutate ICC") }
  return icc
}

private func customICCPNG(_ icc: Data) throws -> Data {
  let space = try #require(CGColorSpace(iccData: icc as CFData))
  let ctx = try #require(
    CGContext(
      data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  for x in 0..<48 {
    ctx.setFillColor(red: CGFloat(x) / 47, green: 0.35, blue: 0.6, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: 24))
  }
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func orientedPNG(orientation: Int) throws -> Data {
  let w = 36, h = 20
  let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
  let ctx = try #require(
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  // Four solid quadrants in raster coordinates: LL red, LR green, UL blue, UR white.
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
    CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil))
  let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
  CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func regDirectHDRPNG(
  _ spaceName: CFString, width: Int = 64, height: Int = 32
) throws -> Data {
  let space = try #require(CGColorSpace(name: spaceName))
  var words = [UInt16](repeating: 0, count: width * height * 4)
  for y in 0..<height {
    for x in 0..<width {
      let v = Float(x) / Float(width - 1)
      let o = (y * width + x) * 4
      words[o] = UInt16(min(65535, (v * 65535).rounded()))
      words[o + 1] = UInt16(min(65535, (v * 0.6 * 65535).rounded()))
      words[o + 2] = UInt16(min(65535, (v * 0.3 * 65535).rounded()))
      words[o + 3] = 65535
    }
  }
  let data = words.withUnsafeBytes { Data($0) }
  let provider = try #require(CGDataProvider(data: data as CFData))
  let image = try #require(
    CGImage(
      width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
      space: space,
      bitmapInfo: CGBitmapInfo(
        rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil))
  CGImageDestinationAddImage(dest, image, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func regGainMapHEIC() throws -> Data {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  return try #require(
    context.heifRepresentation(
      of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright]))
}

private func regSDRFixture(_ spaceName: CFString) throws -> Data {
  let space = try #require(CGColorSpace(name: spaceName))
  let ctx = try #require(
    CGContext(
      data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  for x in 0..<64 {
    ctx.setFillColor(red: CGFloat(x) / 63, green: 0.4, blue: 0.7, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: 32))
  }
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

// MARK: - Color, ICC, CICP

@Test func hdrToSDRReplacesHDRICCAndNeverRetainsIt() throws {
  let pq = try regDirectHDRPNG(CGColorSpace.itur_2100_PQ as CFString)
  let pqDescriptor = try ImageDecoders.probe(pq)
  let inputICC = try #require(pqDescriptor.color.iccProfile)
  for codec in [Codec.avif, .png, .jpeg, .heic] {
    var options = ConversionOptions()
    options.format = codec
    options.dynamicRange = .sdr
    options.verify = .full
    let output = try ImageConverterEngine.convert(pq, options: options)
    let d = try ImageDecoders.probe(output)
    #expect(d.dynamicRange == .sdr)
    #expect(d.color.transfer == .sRGB)
    #expect(d.color.primaries == .bt2020)
    let icc = try #require(d.color.iccProfile)
    #expect(icc != inputICC)
    let analysis = ICCProfile.analyze(icc)
    #expect(analysis.isClassifiable)
    #expect(analysis.transfer == .sRGB)
    #expect(analysis.primaries == .bt2020)
    #expect(!(analysis.transfer == .pq || analysis.transfer == .hlg))
    #expect(ICCProfile.matches(icc, primaries: .bt2020, transfer: .sRGB, whitePoint: .d65))
  }
}

@Test func conflictingICCAndCICPInputsAreRejected() throws {
  let p3 = try regSDRFixture(CGColorSpace.displayP3)
  #expect(try ImageDecoders.probe(p3).color.primaries == .displayP3)
  // PNG cICP payload: BT.2020 primaries (9), PQ transfer (16), matrix 0, full range 1.
  let conflictingPNG = try injectPNGChunk(
    p3, after: "IHDR", chunkType: "cICP", payload: [9, 16, 0, 1])
  #expect(throws: Failure.self) { _ = try ImageDecoders.probe(conflictingPNG) }
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(conflictingPNG, options: ConversionOptions())
  }

  // AVIF with a valid sRGB ICC but conflicting BT.2020/PQ CICP.
  let image = try #require(avifImageCreate(32, 16, 8, AVIF_PIXEL_FORMAT_YUV444))
  defer { avifImageDestroy(image) }
  image.pointee.colorPrimaries = 9
  image.pointee.transferCharacteristics = 18
  image.pointee.matrixCoefficients = 9
  let srgbICC = try #require(ICCProfile.canonicalData(primaries: .srgb, transfer: .sRGB))
  try srgbICC.withUnsafeBytes { bytes in
    try AVIFSupport.check(
      avifImageSetProfileICC(
        image, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
  }
  let pixels = try Pixels(image)
  memset(pixels.rgb.pixels, 128, Int(pixels.rgb.rowBytes) * 16)
  pixels.rgb.ignoreAlpha = 1
  try AVIFSupport.check(avifImageRGBToYUV(image, &pixels.rgb))
  let avif = try AVIFSupport.encode(image, AVIFEncodeSettings())
  #expect(throws: Failure.self) { _ = try ImageDecoders.probe(avif) }
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(avif, options: ConversionOptions())
  }
}

@Test func unknownColorRepresentationIsRejectedInsteadOfAssumedSRGB() throws {
  let image = try #require(avifImageCreate(16, 16, 8, AVIF_PIXEL_FORMAT_YUV444))
  defer { avifImageDestroy(image) }
  image.pointee.colorPrimaries = 2  // unspecified
  image.pointee.transferCharacteristics = 2  // unspecified
  image.pointee.matrixCoefficients = 1
  let pixels = try Pixels(image)
  memset(pixels.rgb.pixels, 200, Int(pixels.rgb.rowBytes) * 16)
  pixels.rgb.ignoreAlpha = 1
  try AVIFSupport.check(avifImageRGBToYUV(image, &pixels.rgb))
  let data = try AVIFSupport.encode(image, AVIFEncodeSettings())
  let descriptor = try ImageDecoders.probe(data)
  #expect(descriptor.color.primaries == .unknown)
  #expect(descriptor.color.transfer == .unknown)
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(data, options: ConversionOptions())
  }
}

@Test func customICCIsPreservedOnlyWhenPixelsAreActuallyRenderedThroughIt() throws {
  let customICC = try customICCData()
  let input = try customICCPNG(customICC)
  let descriptor = try ImageDecoders.probe(input)
  #expect(descriptor.color.primaries == .other)
  #expect(descriptor.color.transfer == .unknown)
  let embeddedICC = try #require(descriptor.color.iccProfile)
  #expect(embeddedICC.count > 0)

  var preserve = ConversionOptions()
  preserve.verify = .full
  for codec in [Codec.avif, .png, .heic] {
    preserve.format = codec
    let output = try ImageConverterEngine.convert(input, options: preserve)
    let d = try ImageDecoders.probe(output)
    #expect(d.color.primaries == .other)
    #expect(d.color.iccProfile == embeddedICC)
    #expect(d.codec == codec)
  }

  var convert = ConversionOptions()
  convert.colorSpace = .srgb
  convert.verify = .full
  let converted = try ImageConverterEngine.convert(input, options: convert)
  let d = try ImageDecoders.probe(converted)
  #expect(d.color.primaries == .srgb)
  #expect(d.color.transfer == .sRGB)
  let icc = try #require(d.color.iccProfile)
  #expect(icc != customICC)
  #expect(ICCProfile.matches(icc, primaries: .srgb, transfer: .sRGB))

  // Custom ICC cannot be claimed for gain-map output.
  var gain = ConversionOptions()
  gain.hdrMode = .gainmap
  gain.dynamicRange = .hdr
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(input, options: gain)
  }
}

// MARK: - Orientation

@Test func orientationOneThroughEightSurvivesMetadataNoneRoundTrips() throws {
  for orientation in 1...8 {
    let input = try orientedPNG(orientation: orientation)
    let d = try ImageDecoders.probe(input)
    #expect(d.metadata.orientation == orientation)
    let rotated = (5...8).contains(orientation)
    #expect(d.width == 36 && d.height == 20)
    #expect(d.displayWidth == (rotated ? 20 : 36))
    #expect(d.displayHeight == (rotated ? 36 : 20))

    for codec in [Codec.avif, .heic, .png] {
      var options = ConversionOptions()
      options.format = codec
      options.metadata = .none
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let od = try ImageDecoders.probe(output)
      #expect(od.metadata.orientation == orientation, "codec \(codec.rawValue) orientation \(orientation)")
      #expect(od.width == 36 && od.height == 20)
      #expect(od.displayWidth == (rotated ? 20 : 36))
      #expect(od.displayHeight == (rotated ? 36 : 20))

      // Convert back to PNG with metadata none; orientation must not double-apply.
      var back = ConversionOptions()
      back.format = .png
      back.metadata = .none
      back.verify = .full
      let png = try ImageConverterEngine.convert(output, options: back)
      let pd = try ImageDecoders.probe(png)
      #expect(pd.metadata.orientation == orientation)
      #expect(pd.width == 36 && pd.height == 20)
      #expect(pd.displayWidth == (rotated ? 20 : 36))

      // Raster pixels should remain in the same underlying orientation.
      let srcPixels = try ImageDecoders.decode(input).base
      let outPixels = try ImageDecoders.decode(png).base
      let samples = [(4, 4), (30, 4), (4, 15), (30, 15)]
      for (sx, sy) in samples {
        let i = (sy * 36 + sx) * 4
        let diff = abs(srcPixels.rgba[i] - outPixels.rgba[i])
          + abs(srcPixels.rgba[i + 1] - outPixels.rgba[i + 1])
          + abs(srcPixels.rgba[i + 2] - outPixels.rgba[i + 2])
        #expect(diff < 0.35, "orientation \(orientation) codec \(codec.rawValue) sample \(sx),\(sy) diff \(diff)")
      }
    }
  }
}

@Test func resizedOrientedImagePreservesDisplayDimensionsAndRasterOrientation() throws {
  let input = try orientedPNG(orientation: 6)
  var options = ConversionOptions()
  options.limits.width = 10
  options.metadata = .none
  options.verify = .full
  let output = try ImageConverterEngine.convert(input, options: options)
  let d = try ImageDecoders.probe(output)
  #expect(d.metadata.orientation == 6)
  #expect(d.displayWidth == 10 && d.displayHeight == 18)
  #expect(d.width == 18 && d.height == 10)
  #expect(d.displayWidth <= 10 && d.displayHeight <= 18)
}

// MARK: - HDR/codec compatibility matrix

@Test func hdrCompatibilityMatrix() throws {
  let pqPNG = try regDirectHDRPNG(CGColorSpace.itur_2100_PQ as CFString)
  let hlgPNG = try regDirectHDRPNG(CGColorSpace.itur_2100_HLG as CFString)
  let isoHEIC = try regGainMapHEIC()
  let isoDescriptor = try ImageDecoders.probe(isoHEIC)
  #expect(isoDescriptor.hdrRepresentation == .isoGainMap)
  #expect(try ImageDecoders.probe(pqPNG).hdrRepresentation == .pq)
  #expect(try ImageDecoders.probe(hlgPNG).hdrRepresentation == .hlg)

  // HEIC gain-map input -> AVIF PQ/HLG/ISO gain map.
  for mode in [HDRModeOption.pq, .hlg, .gainmap] {
    var options = ConversionOptions()
    options.format = .avif
    options.hdrMode = mode
    options.verify = .full
    let output = try ImageConverterEngine.convert(isoHEIC, options: options)
    let d = try ImageDecoders.probe(output)
    #expect(d.isHDR)
    switch mode {
    case .pq: #expect(d.hdrRepresentation == .pq)
    case .hlg: #expect(d.hdrRepresentation == .hlg)
    default: #expect(d.hdrRepresentation == .isoGainMap)
    }
  }

  // Direct PQ/HLG PNG -> AVIF PQ/HLG/gain map.
  for input in [pqPNG, hlgPNG] {
    for mode in [HDRModeOption.pq, .hlg, .gainmap] {
      var options = ConversionOptions()
      options.format = .avif
      options.hdrMode = mode
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let d = try ImageDecoders.probe(output)
      #expect(d.isHDR)
      switch mode {
      case .pq: #expect(d.hdrRepresentation == .pq)
      case .hlg: #expect(d.hdrRepresentation == .hlg)
      default: #expect(d.hdrRepresentation == .isoGainMap)
      }
    }
  }

  // HDR HEIC (gain map) -> direct PQ HEIC, AVIF PQ -> HEIC PQ, PNG PQ -> HEIC PQ.
  let heicPQ = try {
    var options = ConversionOptions()
    options.format = .heic
    options.hdrMode = .pq
    options.verify = .full
    return try ImageConverterEngine.convert(isoHEIC, options: options)
  }()
  #expect(try ImageDecoders.probe(heicPQ).hdrRepresentation == .pq)
  #expect(try ImageDecoders.probe(heicPQ).codec == .heic)

  // Use a direct PQ primary too, independently of the auxiliary HEIC path.
  for mode in [HDRModeOption.pq, .hlg, .gainmap] {
    var options = ConversionOptions()
    options.format = .avif
    options.hdrMode = mode
    options.verify = .full
    let result = try ImageConverterEngine.convert(heicPQ, options: options)
    let output = try ImageDecoders.probe(result)
    #expect(output.isHDR)
    #expect(output.gainMap.present == (mode == .gainmap))
    if mode == .pq { #expect(output.color.transfer == .pq) }
    if mode == .hlg { #expect(output.color.transfer == .hlg) }
  }

  var avifPQOptions = ConversionOptions()
  avifPQOptions.format = .avif
  avifPQOptions.hdrMode = .pq
  avifPQOptions.verify = .full
  let avifPQ = try ImageConverterEngine.convert(pqPNG, options: avifPQOptions)
  var avifToHEIC = ConversionOptions()
  avifToHEIC.format = .heic
  avifToHEIC.hdrMode = .pq
  avifToHEIC.verify = .full
  let avifHEIC = try ImageConverterEngine.convert(avifPQ, options: avifToHEIC)
  #expect(try ImageDecoders.probe(avifHEIC).hdrRepresentation == .pq)

  avifToHEIC.hdrMode = .gainmap
  let mappedHEIC = try ImageConverterEngine.convert(avifPQ, options: avifToHEIC)
  let mapped = try ImageDecoders.decode(mappedHEIC)
  #expect(mapped.descriptor.hdrRepresentation == .isoGainMap)
  #expect(mapped.descriptor.bitDepth == 8)
  let restored = try #require(mapped.alternateHDR)
  #expect(restored.peakChannel > mapped.base.peakChannel)

  avifToHEIC.hdrMode = .auto
  let mappedAVIF = try ImageConverterEngine.convert(isoHEIC, options: ConversionOptions())
  let automatic = try ImageConverterEngine.convert(mappedAVIF, options: avifToHEIC)
  #expect(try ImageDecoders.probe(automatic).hdrRepresentation == .isoGainMap)

  var pngToHEIC = ConversionOptions()
  pngToHEIC.format = .heic
  pngToHEIC.verify = .full
  let pngHEIC = try ImageConverterEngine.convert(pqPNG, options: pngToHEIC)
  #expect(try ImageDecoders.probe(pngHEIC).hdrRepresentation == .pq)

  // HDR AVIF/HEIC -> SDR JPEG/PNG.
  for input in [isoHEIC, avifPQ, heicPQ] {
    for codec in [Codec.jpeg, .png] {
      var options = ConversionOptions()
      options.format = codec
      options.dynamicRange = .sdr
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let d = try ImageDecoders.probe(output)
      #expect(d.dynamicRange == .sdr && d.color.transfer == .sRGB)
      #expect(d.codec == codec)
    }
  }

  // Unsupported paths are rejected explicitly, never silently degraded.
  for (input, codec, mode) in [
    (hlgPNG, Codec.heic, HDRModeOption.hlg),
    (hlgPNG, Codec.png, HDRModeOption.hlg),
    (hlgPNG, Codec.png, HDRModeOption.gainmap),
    (hlgPNG, Codec.jpeg, HDRModeOption.auto),
  ] {
    var options = ConversionOptions()
    options.format = codec
    options.hdrMode = mode
    #expect(throws: Failure.self) {
      _ = try ImageConverterEngine.convert(input, options: options)
    }
  }
}

@Test func displayP3AndBT2020SDRConvertToEveryOutput() throws {
  let p3 = try regSDRFixture(CGColorSpace.displayP3)
  let bt2020 = try regSDRFixture(CGColorSpace.itur_2020_sRGBGamma)
  for (input, expected) in [(p3, ColorPrimaries.displayP3), (bt2020, ColorPrimaries.bt2020)] {
    let d = try ImageDecoders.probe(input)
    #expect(d.color.primaries == expected)
    #expect(!d.isHDR)
    for codec in [Codec.avif, .heic, .png, .jpeg] {
      var options = ConversionOptions()
      options.format = codec
      options.verify = .full
      let output = try ImageConverterEngine.convert(input, options: options)
      let od = try ImageDecoders.probe(output)
      #expect(od.codec == codec)
      #expect(od.color.primaries == expected)
      #expect(od.color.transfer == .sRGB)
      #expect(!od.isHDR)
      let icc = try #require(od.color.iccProfile)
      #expect(ICCProfile.matches(icc, primaries: expected, transfer: .sRGB))
    }
  }
}

// MARK: - Verification

@Test func verificationDetectsExpectedSpecMismatches() throws {
  let input = try regSDRFixture(CGColorSpace.sRGB)
  var options = ConversionOptions()
  options.verify = .header
  let output = try ImageConverterEngine.convert(input, options: options)
  let d = try ImageDecoders.probe(output)
  let icc = try #require(d.color.iccProfile)
  let base = ExpectedOutputSpec(
    codec: .avif, width: d.width, height: d.height, orientation: d.metadata.orientation,
    displayWidth: d.displayWidth, displayHeight: d.displayHeight, bitDepth: d.bitDepth,
    alpha: d.alpha, dynamicRange: .sdr, hdrRepresentation: .sdr, primaries: .srgb,
    transfer: .sRGB, whitePoint: .d65, icc: .matching, cicp: d.color.cicp,
    expectGainMap: false, metadataPolicy: .preserve, inputMetadata: d.metadata)
  #expect(try ImageVerification.verify(output, mode: .header, expected: base).descriptor.codec == .avif)

  var wrongCodec = base
  wrongCodec.codec = .png
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: wrongCodec)
  }
  var wrongDepth = base
  wrongDepth.bitDepth = d.bitDepth == 8 ? 10 : 8
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: wrongDepth)
  }
  var wrongDims = base
  wrongDims.width += 1
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: wrongDims)
  }
  var wrongICC = base
  wrongICC.icc = .exact(Data([1, 2, 3]))
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: wrongICC)
  }
  var wrongAlpha = base
  wrongAlpha.alpha = true
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: wrongAlpha)
  }
  var expectsGainMap = base
  expectsGainMap.expectGainMap = true
  #expect(throws: Failure.self) {
    _ = try ImageVerification.verify(output, mode: .header, expected: expectsGainMap)
  }
  _ = icc
}

// MARK: - Batch / CLI

@Test func batchEmptyInputSucceedsAndCollisionsFailBeforeWriting() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let emptyIn = dir.appendingPathComponent("empty")
  let emptyOut = dir.appendingPathComponent("empty-out")
  try FileManager.default.createDirectory(at: emptyIn, withIntermediateDirectories: true)
  try await ImageConverterBatch.run(
    input: emptyIn, output: emptyOut, options: ConversionOptions(), jobs: 2)
  #expect(try FileManager.default.contentsOfDirectory(atPath: emptyOut.path).isEmpty)

  // Same stem, different extension, non-AVIF format collides.
  let collisionIn = dir.appendingPathComponent("collision")
  let collisionOut = dir.appendingPathComponent("collision-out")
  let nested = collisionIn.appendingPathComponent("sub")
  try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
  let png = try regSDRFixture(CGColorSpace.sRGB)
  let jpeg = try fixture(CGColorSpace.sRGB, jpeg: true)
  try png.write(to: nested.appendingPathComponent("a.png"))
  try jpeg.write(to: nested.appendingPathComponent("a.jpg"))
  var options = ConversionOptions()
  options.format = .png
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(
      input: collisionIn, output: collisionOut, options: options, jobs: 2)
  }
  #expect(!FileManager.default.fileExists(atPath: collisionOut.path))

  // Corrupt file yields a nonzero batch error after processing valid files.
  let partialIn = dir.appendingPathComponent("partial")
  let partialOut = dir.appendingPathComponent("partial-out")
  try FileManager.default.createDirectory(at: partialIn, withIntermediateDirectories: true)
  try png.write(to: partialIn.appendingPathComponent("good.png"))
  try Data("not an image".utf8).write(to: partialIn.appendingPathComponent("bad.png"))
  var partialOptions = ConversionOptions()
  partialOptions.verify = .full
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(
      input: partialIn, output: partialOut, options: partialOptions, jobs: 2)
  }
  #expect(
    FileManager.default.fileExists(atPath: partialOut.appendingPathComponent("good.png.avif").path))
}

@Test func cliRejectsFormatExtensionMismatchAndUnknownExtensionWithoutOutput() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let inputURL = dir.appendingPathComponent("in.png")
  try regSDRFixture(CGColorSpace.sRGB).write(to: inputURL)

  for (args, outputName) in [
    (["--format", "png"], "wrong.jpg"),
    (["--format", "jpeg"], "wrong.png"),
    ([], "noextension"),
    ([], "wrong.xyz"),
    (["--format", "heic"], "wrong.png"),
  ] {
    let outputURL = dir.appendingPathComponent(outputName)
    let result = try runCLIRegression(
      ["convert", inputURL.path, "-o", outputURL.path] + args)
    #expect(result.status == 1, "expected failure for \(args) -> \(outputName)")
    #expect(result.stdout.isEmpty)
    #expect(!result.stderr.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: outputURL.path))
  }

  // Required streaming example remains supported.
  let pqURL = dir.appendingPathComponent("hdr.png")
  let pq = try regDirectHDRPNG(CGColorSpace.itur_2100_PQ as CFString)
  try pq.write(to: pqURL)
  let stream = try runCLIRegression(
    [
      "convert", "-", "-o", "-", "--hdr-mode", "pq", "--speed", "5", "--quality", "75",
      "--depth", "10", "--yuv", "444", "--verify", "full",
    ], stdin: pq)
  #expect(stream.status == 0 && stream.stderr.isEmpty)
  let d = try ImageDecoders.probe(stream.stdout)
  #expect(d.codec == .avif && d.hdrRepresentation == .pq && d.bitDepth == 10)

  // CLI corpus rejects unknown color representation with a clear error.
  let unknown = dir.appendingPathComponent("unknown.avif")
  let image = try #require(avifImageCreate(8, 8, 8, AVIF_PIXEL_FORMAT_YUV444))
  defer { avifImageDestroy(image) }
  image.pointee.colorPrimaries = 2
  image.pointee.transferCharacteristics = 2
  image.pointee.matrixCoefficients = 1
  let pixels = try Pixels(image)
  memset(pixels.rgb.pixels, 0, Int(pixels.rgb.rowBytes) * 8)
  pixels.rgb.ignoreAlpha = 1
  try AVIFSupport.check(avifImageRGBToYUV(image, &pixels.rgb))
  try AVIFSupport.encode(image, AVIFEncodeSettings()).write(to: unknown)
  let out = dir.appendingPathComponent("unknown-out.avif")
  let bad = try runCLIRegression(["convert", unknown.path, "-o", out.path])
  #expect(bad.status == 1 && !FileManager.default.fileExists(atPath: out.path))
}

private final class RegressionBundleMarker {}
private struct CLIRegressionResult {
  let status: Int32
  let stdout: Data
  let stderr: Data
}

private func runCLIRegression(_ args: [String], stdin: Data? = nil) throws -> CLIRegressionResult {
  let tool = Bundle(for: RegressionBundleMarker.self).bundleURL.deletingLastPathComponent()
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
  return CLIRegressionResult(status: process.terminationStatus, stdout: out, stderr: err)
}

@Test func invalidPNGColorChunksCannotFallBackToAnInferredProfile() throws {
  let original = try regSDRFixture(CGColorSpace.displayP3)
  for payload: [UInt8] in [[1, 13, 0], [1, 13, 9, 1], [1, 13, 0, 0]] {
    let image = try injectPNGChunk(original, after: "IHDR", chunkType: "cICP", payload: payload)
    #expect(throws: Failure.self) { _ = try ImageDecoders.probe(image) }
  }
  let broken = try injectPNGChunk(
    original, after: "IHDR", chunkType: "iCCP", payload: [65, 0, 0, 0xff])
  #expect(throws: Failure.self) { _ = try ImageDecoders.probe(broken) }
}
