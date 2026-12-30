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
import UniformTypeIdentifiers

private func opaqueFixture(_ name: CFString, width: Int = 64, height: Int = 32) throws -> Data {
  let space = try #require(CGColorSpace(name: name))
  let ctx = try #require(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  for x in 0..<width {
    ctx.setFillColor(
      red: CGFloat(x) / CGFloat(max(1, width - 1)), green: 0.4, blue: 0.7, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: height))
  }
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func bt2020SDRFixture() throws -> Data {
  let width = 48, height = 24
  let space = try #require(CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma))
  let ctx = try #require(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  for x in 0..<width {
    ctx.setFillColor(red: CGFloat(x) / CGFloat(width - 1), green: 0.5, blue: 0.25, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: height))
  }
  return try convertFixture(try #require(ctx.makeImage()), type: .png)
}

private func convertFixture(_ image: CGImage, type: UTType) throws -> Data {
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, type.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, image, nil)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func directHDRFixture(
  _ spaceName: CFString, format: UTType = .png, width: Int = 64, height: Int = 32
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
  return try convertFixture(image, type: format)
}

private func metadataFixture() throws -> Data {
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let ctx = try #require(
    CGContext(
      data: nil, width: 96, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  for x in 0..<96 {
    ctx.setFillColor(red: CGFloat(x) / 95, green: 0.4, blue: 0.5, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: 48))
  }
  let properties: [CFString: Any] = [
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: [
      kCGImagePropertyGPSLatitude: 35.5, kCGImagePropertyGPSLatitudeRef: "N",
      kCGImagePropertyGPSLongitude: 139.25, kCGImagePropertyGPSLongitudeRef: "E",
    ],
    kCGImagePropertyExifDictionary: [
      kCGImagePropertyExifDateTimeOriginal: "2023:04:01 23:00:01",
      kCGImagePropertyExifMakerNote: Data("MAKERNOTE_SECRET".utf8),
      kCGImagePropertyExifBodySerialNumber: "SERIAL123",
      kCGImagePropertyExifUserComment: "private comment",
      kCGImagePropertyExifLensModel: "TestLens",
    ],
    kCGImagePropertyTIFFDictionary: [
      kCGImagePropertyTIFFModel: "TestCamera", kCGImagePropertyTIFFMake: "Maker",
      kCGImagePropertyTIFFArtist: "Alice", kCGImagePropertyTIFFSoftware: "PrivateEditor",
    ],
  ]
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(dest, ctx.makeImage()!, properties as CFDictionary)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func isoGainMapFixture() throws -> Data {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  return try #require(
    context.heifRepresentation(
      of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright]))
}

private func appleGainMapFixture() throws -> Data {
  // Build a valid gain map payload using Image I/O's ISO gain map encoder, then
  // attach it as an Apple HDR gain map auxiliary image (the workflow used by
  // Apple photos and older HEIC writers).
  let w = 64, h = 32
  let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let ctx = try #require(
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  for x in 0..<w {
    ctx.setFillColor(
      red: CGFloat(x) / CGFloat(w - 1) * 0.8 + 0.1, green: 0.35, blue: 0.25, alpha: 1)
    ctx.fill(CGRect(x: x, y: 0, width: 1, height: h))
  }
  let baseCG = try #require(ctx.makeImage())
  let baseCI = CIImage(cgImage: baseCG)
  let bright = baseCI.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  let isoData = try #require(
    CIContext().heifRepresentation(
      of: baseCI, format: .RGBA8, colorSpace: p3, options: [.hdrImage: bright]))
  let isoSource = try #require(CGImageSourceCreateWithData(isoData as CFData, nil))
  let aux = try #require(
    CGImageSourceCopyAuxiliaryDataInfoAtIndex(
      isoSource, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [String: Any])
  let desc = try #require(aux[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any])
  let mapData = try #require(aux[kCGImageAuxiliaryDataInfoData as String] as? Data)
  let appleAux: [String: Any] = [
    kCGImageAuxiliaryDataInfoData as String: mapData,
    kCGImageAuxiliaryDataInfoDataDescription as String: desc,
  ]
  // Apple gain map HEICs carry hdrgm XMP metadata (ISO 21496-1 stores its
  // equivalent in a dedicated box); Image I/O uses it for the HDR rendition.
  let meta = CGImageMetadataCreateMutable()
  var nsError: Unmanaged<CFError>?
  let registered = CGImageMetadataRegisterNamespaceForPrefix(
    meta, "http://ns.adobe.com/hdr-gain-map/1.0/" as CFString, "hdrgm" as CFString, &nsError)
  #expect(registered)
  for (key, value) in [
    ("hdrgm:Version", "1.0"), ("hdrgm:GainMapMin", "-1.0"), ("hdrgm:GainMapMax", "1.0"),
    ("hdrgm:Gamma", "1.0"), ("hdrgm:OffsetSDR", "0.015625"),
    ("hdrgm:OffsetHDR", "0.015625"), ("hdrgm:HDRCapacityMin", "0.0"),
    ("hdrgm:HDRCapacityMax", "2.0"),
  ] {
    #expect(CGImageMetadataSetValueWithPath(meta, nil, key as CFString, value as CFString))
  }
  let buffer = NSMutableData()
  let dest = try #require(
    CGImageDestinationCreateWithData(buffer, UTType.heic.identifier as CFString, 1, nil))
  CGImageDestinationAddImageAndMetadata(dest, baseCG, meta, nil)
  CGImageDestinationAddAuxiliaryDataInfo(
    dest, kCGImageAuxiliaryDataTypeHDRGainMap as CFString, appleAux as CFDictionary)
  try #require(CGImageDestinationFinalize(dest))
  return buffer as Data
}

private func pqLinearGradientFixture(maxLinear: Float, width: Int = 64, height: Int = 32)
  throws -> Data
{
  let space = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
  var words = [UInt16](repeating: 0, count: width * height * 4)
  for y in 0..<height {
    for x in 0..<width {
      let linear = maxLinear * Float(x) / Float(width - 1)
      let encoded = ColorMath.linearToPQ(linear)
      let o = (y * width + x) * 4
      let value = UInt16(max(0, min(65535, (encoded * 65535).rounded())))
      words[o] = value
      words[o + 1] = value
      words[o + 2] = value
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
  return try convertFixture(image, type: .png)
}

@Test func codecMatrixAndAlpha() throws {
  let opaque = try opaqueFixture(CGColorSpace.sRGB)
  let source = try ImageDecoders.probe(opaque)
  #expect(source.codec == .png)
  #expect(!source.alpha)
  #expect(source.color.primaries == .srgb)
  #expect(!source.isHDR)

  for codec in [Codec.avif, .heic, .png, .jpeg] {
    var options = ConversionOptions()
    options.format = codec
    options.verify = .full
    if codec == .jpeg { options.quality = 85 }
    let output = try ImageConverterEngine.convert(opaque, options: options)
    let descriptor = try ImageDecoders.probe(output, maxPixels: options.maxPixels)
    #expect(descriptor.codec == codec || (codec == .heic && descriptor.codec == .heif))
    #expect(descriptor.width == 64 && descriptor.height == 32)
    #expect(descriptor.bitDepth == 8)
    #expect(descriptor.alpha == false)
    #expect(!descriptor.isHDR)
    #expect(descriptor.metadata.orientation == 1)
    #expect(descriptor.color.primaries == .srgb)
    let report = try ImageVerification.verify(output, mode: .full)
    #expect(report.fullDecodePassed)
  }

  var heicOptions = ConversionOptions()
  heicOptions.format = .heic
  heicOptions.depth = 10
  heicOptions.verify = .full
  let heic = try ImageConverterEngine.convert(opaque, options: heicOptions)
  #expect(try ImageDecoders.probe(heic).bitDepth == 10)

  var png16 = ConversionOptions()
  png16.format = .png
  png16.depth = 16
  png16.verify = .full
  let png16Data = try ImageConverterEngine.convert(opaque, options: png16)
  #expect(try ImageDecoders.probe(png16Data).bitDepth == 16)

  // Transparent input keeps its alpha channel in alpha-capable formats and is
  // explicitly rejected for JPEG.
  let alpha = try fixture(CGColorSpace.sRGB, alpha: true)
  for codec in [Codec.avif, .heic, .png] {
    var options = ConversionOptions()
    options.format = codec
    options.verify = .full
    let descriptor = try ImageDecoders.probe(
      try ImageConverterEngine.convert(alpha, options: options))
    #expect(descriptor.alpha)
  }
  var jpegAlpha = ConversionOptions()
  jpegAlpha.format = .jpeg
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(alpha, options: jpegAlpha)
  }
}

@Test func directHDRCodecMatrix() throws {
  let pqPNG = try directHDRFixture(CGColorSpace.itur_2100_PQ as CFString)
  let hlgPNG = try directHDRFixture(CGColorSpace.itur_2100_HLG as CFString)
  for (data, transfer) in [(pqPNG, TransferFunction.pq), (hlgPNG, TransferFunction.hlg)] {
    let descriptor = try ImageDecoders.probe(data)
    #expect(descriptor.isHDR)
    #expect(descriptor.color.primaries == .bt2020)
    #expect(descriptor.color.transfer == transfer)
    #expect(descriptor.bitDepth == 16)
    #expect(!descriptor.gainMap.present)
    #expect(descriptor.headroomStops ?? 0 > 1)
  }

  // Auto keeps PQ at the requested depth, including at low quality.
  var automatic = ConversionOptions()
  automatic.depth = 10
  automatic.quality = 25
  automatic.verify = .full
  let direct = try ImageConverterEngine.convert(pqPNG, options: automatic)
  let decoded = try ImageDecoders.decode(direct)
  #expect(decoded.descriptor.hdrRepresentation == .pq)
  #expect(decoded.descriptor.color.transfer == .pq && decoded.descriptor.bitDepth == 10)
  #expect(!decoded.descriptor.gainMap.present && decoded.base.peakChannel > 1.5)

  automatic.gainScale = 2
  let mapped = try ImageConverterEngine.convert(pqPNG, options: automatic)
  #expect(try ImageDecoders.probe(mapped).gainMap.present)

  // A 16-bit PQ PNG falls back to 12-bit (closest supported by
  // AVIF). Verify its decoded HDR peak via libavif, and check Image I/O's
  // calculatedContentHeadroom at 10-bit (macOS Image I/O mis-scales 12-bit PQ
  // AVIF into 16-bit CGImage; see ConversionTests.resizedHDR).
  var pqOptions = ConversionOptions()
  pqOptions.hdrMode = .pq
  pqOptions.verify = .full
  let pqAVIF = try ImageConverterEngine.convert(pqPNG, options: pqOptions)
  var source = try ImageDecoders.probe(pqAVIF)
  #expect(source.codec == .avif)
  #expect(source.isHDR)
  #expect(source.hdrRepresentation == .pq)
  #expect(source.color.primaries == .bt2020 && source.color.transfer == .pq)
  #expect(!source.gainMap.present)
  #expect(source.bitDepth == 12)
  #expect(try ImageDecoders.decode(pqAVIF).base.peakChannel > 1.5)

  var pq10Options = pqOptions
  pq10Options.depth = 10
  let pqAVIF10 = try ImageConverterEngine.convert(pqPNG, options: pq10Options)
  #expect(try ImageDecoders.probe(pqAVIF10).bitDepth == 10)
  let pqSource = try #require(CGImageSourceCreateWithData(pqAVIF10 as CFData, nil))
  let pqImage = try #require(CGImageSourceCreateImageAtIndex(pqSource, 0, nil))
  #expect(pqImage.calculatedContentHeadroom > 1.5)

  var pngOptions = ConversionOptions()
  pngOptions.format = .png
  pngOptions.verify = .full
  let pqPNGOut = try ImageConverterEngine.convert(pqPNG, options: pngOptions)
  source = try ImageDecoders.probe(pqPNGOut)
  #expect(source.codec == .png && source.isHDR && source.color.transfer == .pq)
  #expect(source.bitDepth == 16 && source.hdrRepresentation == .pq)

  var heicOptions = ConversionOptions()
  heicOptions.format = .heic
  heicOptions.verify = .full
  let pqHEIC = try ImageConverterEngine.convert(pqPNG, options: heicOptions)
  source = try ImageDecoders.probe(pqHEIC)
  #expect(source.isHDR && source.color.transfer == .pq && source.color.primaries == .bt2020)
  #expect(source.bitDepth == 10 && !source.gainMap.present)

  // Explicit HLG works for AVIF, and is rejected for formats that cannot store it.
  var hlgOptions = ConversionOptions()
  hlgOptions.hdrMode = .hlg
  hlgOptions.verify = .full
  let hlgAVIF = try ImageConverterEngine.convert(hlgPNG, options: hlgOptions)
  source = try ImageDecoders.probe(hlgAVIF)
  #expect(source.isHDR && source.color.transfer == .hlg && source.color.primaries == .bt2020)
  #expect(source.hdrRepresentation == .hlg && !source.gainMap.present)
  for codec in [Codec.heic, .png] {
    var options = hlgOptions
    options.format = codec
    #expect(throws: Failure.self) {
      _ = try ImageConverterEngine.convert(hlgPNG, options: options)
    }
    var gain = hlgOptions
    gain.format = codec
    gain.hdrMode = .gainmap
    if codec == .heic {
      let mappedHEIC = try ImageConverterEngine.convert(hlgPNG, options: gain)
      #expect(try ImageDecoders.probe(mappedHEIC).hdrRepresentation == .isoGainMap)
    } else {
      #expect(throws: Failure.self) {
        _ = try ImageConverterEngine.convert(hlgPNG, options: gain)
      }
    }
  }

  // Explicit PQ on an SDR input stays SDR (legacy compatibility), while
  // --dynamic-range hdr on an SDR input is an explicit error.
  let sdr = try opaqueFixture(CGColorSpace.sRGB)
  let pqOnSDR = try ImageConverterEngine.convert(sdr, options: pqOptions)
  #expect(try ImageDecoders.probe(pqOnSDR).isHDR == false)
  var promote = ConversionOptions()
  promote.dynamicRange = .hdr
  #expect(throws: Failure.self) { _ = try ImageConverterEngine.convert(sdr, options: promote) }
}

@Test func gainMapSourcesAndHDRToSDRReuse() throws {
  let iso = try isoGainMapFixture()
  let isoDescriptor = try ImageDecoders.probe(iso)
  #expect(isoDescriptor.isHDR)
  #expect(isoDescriptor.gainMap.present && isoDescriptor.gainMap.format == .iso21496_1)
  #expect(isoDescriptor.hdrRepresentation == .isoGainMap)
  #expect(isoDescriptor.headroomStops ?? 0 > 0)

  let apple = try appleGainMapFixture()
  let appleDescriptor = try ImageDecoders.probe(apple)
  #expect(appleDescriptor.isHDR)
  #expect(appleDescriptor.gainMap.present && appleDescriptor.gainMap.format == .apple)
  #expect(appleDescriptor.hdrRepresentation == .appleGainMap)
  #expect(appleDescriptor.headroomStops ?? 0 > 0)

  for input in [iso, apple] {
    var options = ConversionOptions()
    options.verify = .full
    let output = try ImageConverterEngine.convert(input, options: options)
    let descriptor = try ImageDecoders.probe(output)
    #expect(descriptor.codec == .avif && descriptor.gainMap.present)
    #expect(descriptor.hdrRepresentation == .isoGainMap)
    #expect(descriptor.headroomStops ?? 0 > 0)

    options.hdrMode = .pq
    let direct = try ImageConverterEngine.convert(input, options: options)
    let hdr = try ImageDecoders.decode(direct)
    #expect(hdr.descriptor.codec == .avif && hdr.descriptor.bitDepth == 10)
    #expect(hdr.descriptor.hdrRepresentation == .pq && !hdr.descriptor.gainMap.present)
    let reference = try #require(ImageDecoders.decode(input).alternateHDR)
    #expect(abs(hdr.base.peakChannel / reference.peakChannel - 1) < 0.1)

    // HDR -> SDR reuses the SDR base rendition already present in the gain map
    // instead of applying a tone curve. The result is a plain SDR AVIF.
    var sdrOptions = ConversionOptions()
    sdrOptions.dynamicRange = .sdr
    sdrOptions.verify = .full
    let sdrOutput = try ImageConverterEngine.convert(input, options: sdrOptions)
    let sdrDescriptor = try ImageDecoders.probe(sdrOutput)
    #expect(sdrDescriptor.codec == .avif && !sdrDescriptor.isHDR)
    #expect(!sdrDescriptor.gainMap.present)
    #expect(sdrDescriptor.color.primaries == .displayP3)

    let sourceDecoded = try ImageDecoders.decode(input)
    let sourceBase = sourceDecoded.base
    let hdrPixels = try #require(sourceDecoded.alternateHDR)
    #expect(hdrPixels.peakChannel > sourceBase.peakChannel * 1.05)
    if sourceDecoded.descriptor.gainMap.format == .apple {
      // A constant white auxiliary plane selects GainMapMax (one stop).
      let expected = (sourceBase.peakChannel + 1.0 / 64) * 2 - 1.0 / 64
      #expect(abs(hdrPixels.peakChannel - expected) < 0.08)
    }
    let outputDecoded = try ImageDecoders.decode(sdrOutput)
    let outputBase = outputDecoded.base
    var sumDifference: Double = 0
    let samples = min(sourceBase.rgba.count / 4, outputBase.rgba.count / 4)
    for i in 0..<samples {
      let o = i * 4
      let a = ColorMath.luminance(
        sourceBase.rgba[o], sourceBase.rgba[o + 1], sourceBase.rgba[o + 2])
      let b = ColorMath.luminance(
        outputBase.rgba[o], outputBase.rgba[o + 1], outputBase.rgba[o + 2])
      sumDifference += Double(abs(a - b))
    }
    #expect(sumDifference / Double(samples) < 0.08)
  }
}

@Test func hdrToSDRToneMapsLinearGradientSmoothly() throws {
  let pq = try pqLinearGradientFixture(maxLinear: 1.5)
  let sourceDecoded = try ImageDecoders.decode(pq)
  let source = sourceDecoded.base
  let sourceLuminance = stride(from: 0, to: 64, by: 8).map { x in
    let o = (x * 4)
    return ColorMath.luminance(source.rgba[o], source.rgba[o + 1], source.rgba[o + 2])
  }
  #expect(sourceLuminance.last ?? 0 > 1.3)
  for method in [ToneMappingMethod.referenceWhite, .reinhard, .hable] {
    var options = ConversionOptions()
    options.dynamicRange = .sdr
    options.toneMapping = method
    options.verify = .full
    let output = try ImageConverterEngine.convert(pq, options: options)
    let descriptor = try ImageDecoders.probe(output)
    #expect(!descriptor.isHDR && descriptor.hdrRepresentation == .sdr)
    let decoded = try ImageDecoders.decode(output).base
    let luminance = stride(from: 0, to: 64, by: 8).map { x in
      let o = (x * 4)
      return ColorMath.luminance(decoded.rgba[o], decoded.rgba[o + 1], decoded.rgba[o + 2])
    }
    for i in 1..<luminance.count {
      #expect(luminance[i] >= luminance[i - 1] - 0.03, "non-monotonic output for \(method)")
    }
    #expect((luminance.last ?? 2) <= 1.05)
    if method == .referenceWhite {
      // Below the 0.95 knee, linear light is preserved rather than clipped;
      // above it the documented rolloff closely matches direct tone mapping.
      let expected = ToneMapper.toneMap(source, method: .referenceWhite)
      for index in stride(from: 0, to: 64, by: 8) {
        let o = index * 4
        let expectedLum = ColorMath.luminance(
          expected.rgba[o], expected.rgba[o + 1], expected.rgba[o + 2])
        #expect(abs(luminance[index / 8] - expectedLum) < 0.08)
      }
      // The full linear gradient remains distinguishable from the midtones.
      #expect(luminance.last! - luminance[4] > 0.15)
    }
  }
}

@Test func colorSpacesPreserveAndConvertSDR() throws {
  let sRGB = try opaqueFixture(CGColorSpace.sRGB)
  let p3 = try fixture(CGColorSpace.displayP3)
  let bt2020 = try bt2020SDRFixture()

  let p3Descriptor = try ImageDecoders.probe(p3)
  #expect(!p3Descriptor.isHDR && p3Descriptor.color.primaries == .displayP3)
  let btDescriptor = try ImageDecoders.probe(bt2020)
  #expect(!btDescriptor.isHDR)
  #expect(btDescriptor.color.primaries == .bt2020)
  #expect(btDescriptor.color.transfer == .sRGB)

  // Preserve keeps P3 and BT.2020 primaries (and BT.2020 SDR is not HDR).
  for (input, expected) in [
    (sRGB, ColorPrimaries.srgb), (p3, .displayP3), (bt2020, .bt2020),
  ] {
    var options = ConversionOptions()
    options.verify = .full
    let output = try ImageConverterEngine.convert(input, options: options)
    let d = try ImageDecoders.probe(output)
    #expect(d.color.primaries == expected)
    #expect(!d.isHDR)
    #expect(d.color.transfer == .sRGB)
  }

  // Explicit --color-space converts into the requested gamut and drops the
  // source ICC (which would contradict the new primaries).
  for target in [
    ColorSpaceOption.srgb, .displayP3, .bt2020,
  ] {
    var options = ConversionOptions()
    options.colorSpace = target
    options.verify = .full
    let output = try ImageConverterEngine.convert(p3, options: options)
    let d = try ImageDecoders.probe(output)
    let expected: ColorPrimaries =
      target == .srgb ? .srgb : target == .displayP3 ? .displayP3 : .bt2020
    #expect(d.color.primaries == expected)
    #expect(!d.isHDR)
  }

  // HDR direct output requires BT.2020 primaries.
  let pq = try directHDRFixture(CGColorSpace.itur_2100_PQ as CFString)
  var badPrimaries = ConversionOptions()
  badPrimaries.hdrMode = .pq
  badPrimaries.colorSpace = .displayP3
  #expect(throws: Failure.self) {
    _ = try ImageConverterEngine.convert(pq, options: badPrimaries)
  }
}

@Test func metadataPoliciesPreserveDisplayAndStripPII() throws {
  let input = try metadataFixture()
  let inputDescriptor = try ImageDecoders.probe(input)
  #expect(inputDescriptor.metadata.orientation == 6)
  #expect(inputDescriptor.metadata.hasGPS)
  #expect(inputDescriptor.metadata.hasDateTime)
  #expect(inputDescriptor.metadata.hasCameraInfo)
  #expect(inputDescriptor.color.primaries == .displayP3)

  var options = ConversionOptions()
  options.metadata = .preserve
  options.verify = .full
  let preserved = try ImageConverterEngine.convert(input, options: options)
  let preservedDescriptor = try ImageDecoders.probe(preserved)
  #expect(preservedDescriptor.metadata.orientation == 6)
  #expect(preservedDescriptor.metadata.hasGPS)
  #expect(preservedDescriptor.metadata.hasDateTime)
  #expect(preservedDescriptor.color.primaries == .displayP3)
  #expect(preservedDescriptor.color.hasICC)
  try AVIFSupport.read(preserved, full: false) { ptr, _ in
    let exif = AVIFSupport.payload(ptr.pointee.exif)
    let xmp = AVIFSupport.payload(ptr.pointee.xmp)
    #expect(ptr.pointee.colorPrimaries == 12)
    #expect(ptr.pointee.icc.size > 0)
    #expect(ptr.pointee.irot.angle == 3)
    #expect(exif.range(of: Data("SERIAL123".utf8)) != nil)
    #expect(exif.range(of: Data("private comment".utf8)) != nil)
    #expect(exif.range(of: Data("2023:04:01".utf8)) != nil)
    #expect(exif.range(of: Data("Alice".utf8)) != nil)
    #expect(xmp.range(of: Data("TestCamera".utf8)) != nil)
  }

  options.metadata = .web
  let web = try ImageConverterEngine.convert(input, options: options)
  let webDescriptor = try ImageDecoders.probe(web)
  #expect(webDescriptor.metadata.orientation == 6)
  #expect(!webDescriptor.metadata.hasGPS)
  #expect(!webDescriptor.metadata.hasDateTime)
  #expect(!webDescriptor.metadata.hasMakerNote)
  #expect(!webDescriptor.metadata.hasThumbnail)
  #expect(webDescriptor.color.primaries == .displayP3)
  #expect(webDescriptor.color.hasICC)
  try AVIFSupport.read(web, full: false) { ptr, _ in
    let exif = AVIFSupport.payload(ptr.pointee.exif)
    let xmp = AVIFSupport.payload(ptr.pointee.xmp)
    #expect(ptr.pointee.colorPrimaries == 12)
    #expect(ptr.pointee.icc.size > 0)
    #expect(ptr.pointee.irot.angle == 3)
    #expect(exif.range(of: Data("SERIAL123".utf8)) == nil)
    #expect(exif.range(of: Data("MAKERNOTE_SECRET".utf8)) == nil)
    #expect(exif.range(of: Data("private comment".utf8)) == nil)
    #expect(exif.range(of: Data("2023:04:01".utf8)) == nil)
    #expect(exif.range(of: Data("Alice".utf8)) == nil)
    #expect(xmp.range(of: Data("Alice".utf8)) == nil)
    #expect(xmp.range(of: Data("2023:04:01".utf8)) == nil)
    #expect(xmp.range(of: Data("2023-04-01".utf8)) == nil)
    #expect(xmp.range(of: Data("MAKERNOTE_SECRET".utf8)) == nil)
    #expect(xmp.range(of: Data("SERIAL123".utf8)) == nil)
  }

  options.metadata = .none
  let none = try ImageConverterEngine.convert(input, options: options)
  let noneDescriptor = try ImageDecoders.probe(none)
  #expect(noneDescriptor.metadata.orientation == 6)
  #expect(!noneDescriptor.metadata.hasGPS)
  #expect(noneDescriptor.color.primaries == .displayP3)
  #expect(noneDescriptor.color.hasICC)
  try AVIFSupport.read(none, full: false) { ptr, _ in
    #expect(ptr.pointee.exif.size == 0)
    #expect(ptr.pointee.xmp.size == 0)
    #expect(ptr.pointee.irot.angle == 3)
    #expect(ptr.pointee.colorPrimaries == 12)
    #expect(ptr.pointee.icc.size > 0)
  }

  // Color/ICC/orientation survive all policies for Image I/O outputs too.
  for codec in [Codec.png, .heic, .jpeg] {
    for policy in [MetadataPolicy.preserve, .web, .none] {
      var opts = ConversionOptions()
      opts.format = codec
      opts.metadata = policy
      opts.verify = .full
      let output = try ImageConverterEngine.convert(input, options: opts)
      let d = try ImageDecoders.probe(output)
      #expect(d.color.primaries == .displayP3)
      #expect(d.color.hasICC)
      #expect(d.metadata.orientation == 6)
      if policy == .web || policy == .none {
        #expect(!d.metadata.hasGPS)
        #expect(!d.metadata.hasDateTime)
        #expect(!d.metadata.hasMakerNote)
      } else {
        #expect(d.metadata.hasGPS)
        #expect(d.metadata.hasDateTime)
      }
      if codec == .png || codec == .heic {
        let source = try #require(CGImageSourceCreateWithData(output as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary? ?? [:]
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
          if policy == .web || policy == .none {
            #expect((exif[kCGImagePropertyExifMakerNote] as? Data)?.range(of: Data("MAKERNOTE_SECRET".utf8)) == nil)
            #expect(exif[kCGImagePropertyExifBodySerialNumber] == nil)
            #expect(exif[kCGImagePropertyExifDateTimeOriginal] == nil)
            #expect(exif[kCGImagePropertyExifUserComment] == nil)
          } else {
            #expect(exif[kCGImagePropertyExifBodySerialNumber] as? String == "SERIAL123")
            #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2023:04:01 23:00:01")
          }
        }
        if let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
          let tags = CGImageMetadataCopyTags(meta) as? [CGImageMetadataTag] ?? []
          for tag in tags {
            let prefix = (CGImageMetadataTagCopyPrefix(tag) as String?) ?? ""
            let name = (CGImageMetadataTagCopyName(tag) as String?) ?? ""
            let path = "\(prefix):\(name)".lowercased()
            if policy == .none {
              // Display essentials only: orientation, dimensions/container tile.
              let allowed = [
                "tiff:orientation", "exif:pixelxdimension", "exif:pixelydimension",
                "tiff:tilewidth", "tiff:tilelength",
              ]
              #expect(allowed.contains(path), "unexpected metadata tag \(path) for none")
            } else if policy == .web {
              let blocked = [
                "gps", "thumbnail", "serial", "history", "creator", "date", "artist",
                "copyright", "makernote", "comment", "owner", "lens", "software",
              ]
              #expect(!blocked.contains(where: { path.contains($0) }), "PII-looking tag \(path) survived web filtering")
            }
          }
        }
      }
    }
  }
}

@Test func tiffAndWebPDecodeOnly() throws {
  let png = try opaqueFixture(CGColorSpace.sRGB)
  let pngSource = try #require(CGImageSourceCreateWithData(png as CFData, nil))
  let cg = try #require(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
  let tiff = try convertFixture(cg, type: .tiff)
  // 16x16 sRGB WebP produced by libwebp's cwebp, embedded to avoid requiring
  // an Image I/O WebP encoder (macOS can decode WebP but does not write it).
  let webpBase64 =
    "UklGRjwAAABXRUJQVlA4IDAAAACwAQCdASoQABAAAgA0JagCdADGKEkAAP7svWrYrtK8uHD3woffMf+NWZytvk3oAAA="
  let webp = try #require(Data(base64Encoded: webpBase64))
  for (data, expected, width, height) in [
    (tiff, Codec.tiff, 64, 32), (webp, Codec.webp, 16, 16),
  ] {
    let descriptor = try ImageDecoders.probe(data)
    #expect(descriptor.codec == expected)
    #expect(descriptor.width == width && descriptor.height == height)
    var options = ConversionOptions()
    options.verify = .full
    let output = try ImageConverterEngine.convert(data, options: options)
    let result = try ImageDecoders.probe(output)
    #expect(result.codec == .avif && result.width == width && result.height == height)
    var unsupported = ConversionOptions()
    unsupported.format = expected
    #expect(throws: Failure.self) {
      _ = try ImageConverterEngine.convert(png, options: unsupported)
    }
  }
}

@Test func unsupportedAndCorruptInputs() throws {
  let png = try opaqueFixture(CGColorSpace.sRGB)
  let corruptPNG = Data(png.prefix(max(16, png.count / 2)))
  for data in [
    Data(), Data("not an image".utf8), Data("GIF89a".utf8),
    Data(corruptPNG),
  ] {
    #expect(throws: Failure.self) { _ = try ImageConverterEngine.convert(data, options: ConversionOptions()) }
    #expect(throws: Failure.self) { _ = try ImageDecoders.probe(data) }
  }
  // Unsupported output containers are rejected before decoding any pixels.
  for format in [Codec.tiff, .webp, .heif] {
    var options = ConversionOptions()
    options.format = format
    #expect(throws: Failure.self) { _ = try ImageConverterEngine.convert(png, options: options) }
  }
}

@Test func batchPNGFormatReplacesExtensionAndResumes() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let src = dir.appendingPathComponent("in")
  let dest = dir.appendingPathComponent("out")
  try FileManager.default.createDirectory(at: src.appendingPathComponent("nested"), withIntermediateDirectories: true)
  let jpeg = try fixture(CGColorSpace.sRGB, jpeg: true, width: 32, height: 16)
  try jpeg.write(to: src.appendingPathComponent("a.jpg"))
  try jpeg.write(to: src.appendingPathComponent("nested/b.jpg"))
  var options = ConversionOptions()
  options.format = .png
  try await ImageConverterBatch.run(input: src, output: dest, options: options, jobs: 2)
  let a = dest.appendingPathComponent("a.png")
  let b = dest.appendingPathComponent("nested/b.png")
  #expect(FileManager.default.fileExists(atPath: a.path))
  #expect(FileManager.default.fileExists(atPath: b.path))
  #expect(try ImageDecoders.probe(try Data(contentsOf: a)).codec == .png)
  let first = try Data(contentsOf: b)
  try await ImageConverterBatch.run(input: src, output: dest, options: options, jobs: 2)
  #expect(try Data(contentsOf: b) == first)
  // Jobs and threads do not alter the resume key.
  #expect(options.receiptKey == ConversionOptions().receiptKey.replacingOccurrences(of: "format=-", with: "format=png"))
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(input: src, output: dest, options: options, jobs: 0)
  }
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(input: src, output: src, options: options, jobs: 1)
  }
}

// MARK: - CLI

private struct CLIResult {
  let status: Int32
  let stdout: Data
  let stderr: Data
}

private final class CLIBundleMarker {}

private func cliBinary() -> URL {
  Bundle(for: CLIBundleMarker.self).bundleURL.deletingLastPathComponent()
    .appendingPathComponent("imageconverter")
}

private func runCLI(_ args: [String], stdin: Data? = nil) throws -> CLIResult {
  let process = Process()
  let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
  process.executableURL = cliBinary()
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
  return CLIResult(status: process.terminationStatus, stdout: out, stderr: err)
}

@Test func infoJSONAndVerifyCommands() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let jpegURL = dir.appendingPathComponent("photo.jpg")
  let jpeg = try metadataFixture()
  try jpeg.write(to: jpegURL)
  let pqURL = dir.appendingPathComponent("hdr.png")
  try directHDRFixture(CGColorSpace.itur_2100_PQ as CFString).write(to: pqURL)

  let jpegInfo = try runCLI(["info", jpegURL.path, "--json"])
  #expect(jpegInfo.status == 0)
  #expect(jpegInfo.stderr.isEmpty)
  let object = try #require(JSONSerialization.jsonObject(with: jpegInfo.stdout) as? [String: Any])
  #expect(object["schemaVersion"] as? Int == 1)
  #expect(object["codec"] as? String == "jpeg")
  #expect(object["width"] as? Int == 96 && object["height"] as? Int == 48)
  #expect(object["displayWidth"] as? Int == 48 && object["displayHeight"] as? Int == 96)
  #expect(object["hdr"] as? Bool == false)
  #expect(object["colorPrimaries"] as? String == "display-p3")
  #expect(object["iccPresent"] as? Bool == true)
  let gain = try #require(object["gainMap"] as? [String: Any])
  #expect(gain["present"] as? Bool == false)
  #expect(gain["format"] is NSNull)
  let metadata = try #require(object["metadata"] as? [String: Any])
  #expect(metadata["orientation"] as? Int == 6)
  #expect(metadata["gps"] as? Bool == true)

  // Stdin works for info and --json output contains only JSON.
  let pqInfo = try runCLI(["info", "-", "--json"], stdin: try Data(contentsOf: pqURL))
  #expect(pqInfo.status == 0 && pqInfo.stderr.isEmpty)
  let pqObject = try #require(JSONSerialization.jsonObject(with: pqInfo.stdout) as? [String: Any])
  #expect(pqObject["codec"] as? String == "png")
  #expect(pqObject["hdr"] as? Bool == true)
  #expect(pqObject["transferFunction"] as? String == "pq")
  #expect(pqObject["colorPrimaries"] as? String == "bt2020")
  #expect(pqObject["bitDepth"] as? Int == 16)
  #expect((pqObject["headroom"] as? Double ?? 0) > 1)
  let pqCICP = try #require(pqObject["cicp"] as? [String: Any])
  #expect(pqCICP["colorPrimaries"] as? Int == 9)
  #expect(pqCICP["transferCharacteristics"] as? Int == 16)
  let pqGain = try #require(pqObject["gainMap"] as? [String: Any])
  #expect(pqGain["present"] as? Bool == false)

  let humanInfo = try runCLI(["info", jpegURL.path])
  #expect(humanInfo.status == 0 && humanInfo.stderr.isEmpty)
  #expect(String(decoding: humanInfo.stdout, as: UTF8.self).contains("JPEG 96x48"))

  let verify = try runCLI(["verify", jpegURL.path, "--verify", "full"])
  #expect(verify.status == 0 && verify.stderr.isEmpty)
  #expect(String(decoding: verify.stdout, as: UTF8.self).contains("ok"))

  let badURL = dir.appendingPathComponent("bad.bin")
  try Data([1, 2, 3]).write(to: badURL)
  let badVerify = try runCLI(["verify", badURL.path, "--verify", "full"])
  #expect(badVerify.status == 1)
  #expect(badVerify.stdout.isEmpty)
  #expect(!badVerify.stderr.isEmpty)
  let badInfo = try runCLI(["info", badURL.path, "--json"])
  #expect(badInfo.status == 1 && badInfo.stdout.isEmpty && !badInfo.stderr.isEmpty)

  let help = try runCLI(["--help"])
  #expect(help.status == 0)
  #expect(String(decoding: help.stdout, as: UTF8.self).contains("convert, batch, info, verify"))
}

@Test func cliRejectsBadOptionsWithoutPartialOutput() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let input = dir.appendingPathComponent("in.png")
  let sdr = try opaqueFixture(CGColorSpace.sRGB)
  try sdr.write(to: input)

  let cases: [([String], String)] = [
    (["--format", "png", "--quality", "80"], "--quality"),
    (["--format", "tiff"], "not supported"),
    (["--format", "avif", "--gain-quality", "70"], "gain"),
    (["--dynamic-range", "hdr"], "HDR input"),
    (["--format", "avif", "--speed", "11"], "invalid option"),
    (["--format", "avif", "--lossless", "--yuv", "420"], "--lossless"),
  ]
  for (index, (extra, diagnostic)) in cases.enumerated() {
    let output = dir.appendingPathComponent("out\(index).avif")
    let result = try runCLI(["convert", input.path, "-o", output.path] + extra)
    #expect(result.status == 1)
    #expect(result.stdout.isEmpty)
    #expect(String(decoding: result.stderr, as: UTF8.self).contains(diagnostic))
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  // --jobs is batch-only, and jobs × threads must fit in available CPUs.
  let jobsOnConvert = try runCLI(["convert", input.path, "-o", dir.appendingPathComponent("x.png").path, "--jobs", "2"])
  #expect(jobsOnConvert.status == 1)
  let tooMany = try runCLI([
    "batch", input.path, "-o", dir.appendingPathComponent("out").path,
    "--jobs", "999", "--threads", "999",
  ])
  #expect(tooMany.status == 1)

  // Extension is inferred from -o when --format is omitted; same-format without
  // conversion options copies bytes directly.
  let inferred = dir.appendingPathComponent("inferred.png")
  let ok = try runCLI(["convert", input.path, "-o", inferred.path, "--verify", "full"])
  #expect(ok.status == 0 && ok.stdout.isEmpty)
  #expect(String(decoding: ok.stderr, as: UTF8.self).contains("copied (no options)"))
  #expect(try Data(contentsOf: inferred) == sdr)
  #expect(try ImageDecoders.probe(try Data(contentsOf: inferred)).codec == .png)

  // SDR gain map options are accepted for HDR gain map output.
  let pqURL = dir.appendingPathComponent("pq.png")
  try directHDRFixture(CGColorSpace.itur_2100_PQ as CFString).write(to: pqURL)
  let gainOutput = dir.appendingPathComponent("gain.avif")
  let gain = try runCLI([
    "convert", pqURL.path, "-o", gainOutput.path, "--format", "avif",
    "--hdr-mode", "gainmap", "--gain-quality", "70", "--gain-scale", "2",
    "--verify", "full",
  ])
  #expect(gain.status == 0 && gain.stdout.isEmpty)
  #expect(String(decoding: gain.stderr, as: UTF8.self).contains("converted"))
  let descriptor = try ImageDecoders.probe(try Data(contentsOf: gainOutput))
  #expect(descriptor.codec == .avif && descriptor.gainMap.present)

  // HDR -> SDR JPEG with explicit tone mapping and sRGB color space parses all
  // documented controls and produces a plain SDR file.
  let sdrJPEG = dir.appendingPathComponent("tone.jpg")
  let tone = try runCLI([
    "convert", pqURL.path, "-o", sdrJPEG.path, "--format", "jpeg",
    "--dynamic-range", "sdr", "--tone-mapping", "hable", "--color-space", "srgb",
    "--quality", "80", "--metadata", "none", "--verify", "full",
  ])
  #expect(tone.status == 0 && tone.stdout.isEmpty)
  #expect(String(decoding: tone.stderr, as: UTF8.self).contains("converted"))
  let toneDescriptor = try ImageDecoders.probe(try Data(contentsOf: sdrJPEG))
  #expect(toneDescriptor.codec == .jpeg && !toneDescriptor.isHDR)
  #expect(toneDescriptor.color.primaries == .srgb)
}

@Test func passthroughCopiesSameFormatByteForByte() throws {
  let png = try opaqueFixture(CGColorSpace.sRGB)
  #expect(ImageConverterEngine.shouldPassthrough(
    inputCodec: .png, targetCodec: .png, options: ConversionOptions()))
  #expect(!ImageConverterEngine.shouldPassthrough(
    inputCodec: .png, targetCodec: .avif, options: ConversionOptions()))
  var withMeta = ConversionOptions()
  withMeta.metadata = .none
  #expect(!ImageConverterEngine.shouldPassthrough(
    inputCodec: .png, targetCodec: .png, options: withMeta))
  #expect(!ImageConverterEngine.shouldPassthrough(
    inputCodec: .unknown, targetCodec: .unknown, options: ConversionOptions()))

  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let src = dir.appendingPathComponent("input.png")
  let copied = dir.appendingPathComponent("copied.png")
  let reencoded = dir.appendingPathComponent("reencoded.png")
  try png.write(to: src)

  let copyRun = try runCLI(["convert", src.path, "-o", copied.path])
  #expect(copyRun.status == 0 && copyRun.stdout.isEmpty)
  #expect(String(decoding: copyRun.stderr, as: UTF8.self).contains("copied (no options)"))
  #expect(try Data(contentsOf: copied) == png)

  let metaRun = try runCLI(["convert", src.path, "-o", reencoded.path, "--metadata", "none"])
  #expect(metaRun.status == 0 && metaRun.stdout.isEmpty)
  #expect(String(decoding: metaRun.stderr, as: UTF8.self).contains("converted"))
  #expect(try ImageDecoders.probe(try Data(contentsOf: reencoded)).codec == .png)
}

@Test func defaultQualityIs75AcrossLossyFormats() throws {
  let png = try opaqueFixture(CGColorSpace.sRGB)
  for codec in [Codec.avif, .heic, .jpeg] {
    var defaultOptions = ConversionOptions()
    defaultOptions.format = codec
    let res = try ImageConverterEngine.convertWithResult(png, options: defaultOptions)
    #expect(res.action == .converted)
    #expect(res.usedDefaultQuality)
    #expect(res.qualityUsed == 75)

    var explicit75 = defaultOptions
    explicit75.quality = 75
    let res75 = try ImageConverterEngine.convertWithResult(png, options: explicit75)
    #expect(!res75.usedDefaultQuality)
    #expect(res75.qualityUsed == 75)
    if codec == .jpeg {
      #expect(res.data == res75.data)
    }
  }
  var pngOptions = ConversionOptions()
  pngOptions.format = .png
  pngOptions.metadata = .none
  let pngRes = try ImageConverterEngine.convertWithResult(png, options: pngOptions)
  #expect(!pngRes.usedDefaultQuality && pngRes.qualityUsed == nil)
}

@Test func shortYUVDoesNotEnableOverwrite() throws {
  for (command, input, output) in [("convert", "input.png", "out.avif"), ("batch", "in", "out")] {
    for format in [YUVFormat.yuv420, .yuv422, .yuv444] {
      let args = [command, input, "-o", output, "-y", format.rawValue]
      let parsed = try #require(try ImageConverterCLI.parse(args))
      #expect(parsed.options.yuv == format)
      #expect(!parsed.options.overwrite)
    }
  }
  let both = try #require(try ImageConverterCLI.parse(["convert", "-y", "444", "in.png", "-o", "out.avif", "-y"]))
  #expect(both.options.yuv == .yuv444 && both.options.overwrite)
  #expect(throws: Failure.self) {
    _ = try ImageConverterCLI.parse(["convert", "in.png", "-o", "out.avif", "-y", "400"])
  }
}

@Test func shortOptionsParseAndRejectV() throws {
  let parsed = try #require(try ImageConverterCLI.parse([
    "convert", "in.png", "-o", "out.avif",
    "-f", "avif", "-q", "82", "-s", "4", "-d", "10", "-t", "1", "-y", "--quiet",
  ]))
  #expect(parsed.command == "convert")
  #expect(parsed.options.format == .avif)
  #expect(parsed.options.quality == 82)
  #expect(parsed.options.speed == 4)
  #expect(parsed.options.depth == 10)
  #expect(parsed.options.threads == 1)
  #expect(parsed.options.overwrite)
  #expect(parsed.quiet)

  let batchParsed = try #require(try ImageConverterCLI.parse([
    "batch", "in", "-o", "out", "-j", "1", "-t", "1", "-y", "--verbose",
  ]))
  #expect(batchParsed.command == "batch")
  #expect(batchParsed.jobs == 1)
  #expect(batchParsed.options.threads == 1)
  #expect(batchParsed.options.overwrite)
  #expect(batchParsed.verbose)

  #expect(throws: Failure.self) {
    _ = try ImageConverterCLI.parse(["convert", "in.png", "-o", "out.avif", "-j", "1"])
  }
  #expect(throws: Failure.self) {
    _ = try ImageConverterCLI.parse(["convert", "in.png", "-o", "out.avif", "-v"])
  }
  #expect(throws: Failure.self) {
    _ = try ImageConverterCLI.parse(["info", "in.png", "--quiet"])
  }

  let help = try runCLI(["--help"])
  let helpText = String(decoding: help.stdout, as: UTF8.self)
  #expect(help.status == 0)
  #expect(helpText.contains("-q/--quality"))
  #expect(helpText.contains("-s/--speed"))
  #expect(helpText.contains("-d/--depth"))
  #expect(helpText.contains("-f/--format"))
  #expect(helpText.contains("-j/--jobs"))
  #expect(helpText.contains("-t/--threads"))
  #expect(helpText.contains("-y/--yuv"))
  #expect(helpText.contains("--overwrite (-y without a value)"))
  #expect(helpText.contains("--quiet"))
  #expect(helpText.contains("original image characteristics are preserved"))
}

@Test func overwriteAndSamePathProtection() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let sub = dir.appendingPathComponent("sub")
  try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
  let png = try opaqueFixture(CGColorSpace.sRGB)
  let input = dir.appendingPathComponent("photo.png")
  try png.write(to: input)
  let symlink = dir.appendingPathComponent("link.png")
  try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: input)
  let relative = sub.appendingPathComponent("../photo.png")

  #expect(ImageConverterCLI.isSamePath(input, input))
  #expect(ImageConverterCLI.isSamePath(input, symlink))
  #expect(ImageConverterCLI.isSamePath(input, relative))

  // Same path must fail before starting, even with -y.
  for target in [input.path, symlink.path, relative.path] {
    let sameRun = try runCLI(["convert", input.path, "-o", target, "-y"])
    #expect(sameRun.status == 1)
    #expect(!sameRun.stderr.isEmpty)
    #expect(try Data(contentsOf: input) == png)
  }

  // Existing output fails by default, succeeds with -y/--overwrite.
  let out = dir.appendingPathComponent("out.png")
  try Data("old".utf8).write(to: out)
  let blocked = try runCLI(["convert", input.path, "-o", out.path])
  #expect(blocked.status == 1)
  #expect(String(decoding: blocked.stderr, as: UTF8.self).contains("--overwrite"))
  #expect(try Data(contentsOf: out) == Data("old".utf8))

  let replaced = try runCLI(["convert", input.path, "-o", out.path, "-y"])
  #expect(replaced.status == 0)
  #expect(try Data(contentsOf: out) == png)

  // Atomic publish helper respects overwrite flag.
  try Data("first".utf8).write(to: out)
  #expect(throws: (any Error).self) {
    try publish(Data("second".utf8), to: out, receipt: nil, overwrite: false)
  }
  #expect(try Data(contentsOf: out) == Data("first".utf8))
  try publish(Data("second".utf8), to: out, receipt: nil, overwrite: true)
  #expect(try Data(contentsOf: out) == Data("second".utf8))

  // Batch overwrite replaces differing output.
  let batchIn = dir.appendingPathComponent("bin")
  let batchOut = dir.appendingPathComponent("bout")
  try FileManager.default.createDirectory(at: batchIn, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: batchOut, withIntermediateDirectories: true)
  try png.write(to: batchIn.appendingPathComponent("a.png"))
  let batchTarget = batchOut.appendingPathComponent("a.png.avif")
  try Data("stale".utf8).write(to: batchTarget)
  var opts = ConversionOptions()
  opts.overwrite = false
  await #expect(throws: Failure.self) {
    try await ImageConverterBatch.run(input: batchIn, output: batchOut, options: opts, jobs: 1)
  }
  opts.overwrite = true
  try await ImageConverterBatch.run(input: batchIn, output: batchOut, options: opts, jobs: 1)
  #expect(try ImageDecoders.probe(try Data(contentsOf: batchTarget)).codec == .avif)
}

@Test func statusOutputQuietVerboseAndDepthInheritance() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let sdr8 = try opaqueFixture(CGColorSpace.sRGB)
  let pq16 = try directHDRFixture(CGColorSpace.itur_2100_PQ as CFString)
  let sdrURL = dir.appendingPathComponent("sdr8.png")
  let pqURL = dir.appendingPathComponent("pq16.png")
  try sdr8.write(to: sdrURL)
  try pq16.write(to: pqURL)

  // 8-bit PNG -> AVIF inherits 8-bit and reports default quality 75 in --verbose.
  let avif8URL = dir.appendingPathComponent("out8.avif")
  let verboseRun = try runCLI(["convert", sdrURL.path, "-o", avif8URL.path, "--verbose"])
  #expect(verboseRun.status == 0)
  let verboseErr = String(decoding: verboseRun.stderr, as: UTF8.self)
  #expect(verboseErr.contains("converted"))
  #expect(verboseErr.contains("default quality 75"))
  #expect(try ImageDecoders.probe(try Data(contentsOf: avif8URL)).bitDepth == 8)

  // --quiet suppresses all non-error output.
  let quietURL = dir.appendingPathComponent("quiet.avif")
  let quietRun = try runCLI(["convert", sdrURL.path, "-o", quietURL.path, "--quiet"])
  #expect(quietRun.status == 0 && quietRun.stdout.isEmpty && quietRun.stderr.isEmpty)

  // 16-bit PQ PNG -> AVIF falls back to closest supported 12-bit and prints notice.
  let avif12URL = dir.appendingPathComponent("out12.avif")
  let fallbackRun = try runCLI(["convert", pqURL.path, "-o", avif12URL.path])
  #expect(fallbackRun.status == 0)
  let fallbackErr = String(decoding: fallbackRun.stderr, as: UTF8.self)
  #expect(fallbackErr.contains("16-bit"))
  #expect(fallbackErr.contains("12-bit"))
  #expect(try ImageDecoders.probe(try Data(contentsOf: avif12URL)).bitDepth == 12)

  // Explicit -d 10 overrides fallback.
  let avif10URL = dir.appendingPathComponent("out10.avif")
  let explicitRun = try runCLI(["convert", pqURL.path, "-o", avif10URL.path, "-d", "10"])
  #expect(explicitRun.status == 0)
  #expect(try ImageDecoders.probe(try Data(contentsOf: avif10URL)).bitDepth == 10)

  // Re-encoding a 12-bit YUV444 AVIF with only -s 8 preserves depth and YUV format.
  let yuv444URL = dir.appendingPathComponent("yuv444_12.avif")
  var make444 = ConversionOptions()
  make444.format = .avif
  make444.depth = 12
  make444.yuv = .yuv444
  try ImageConverterEngine.convert(sdr8, options: make444).write(to: yuv444URL)
  let reenc444URL = dir.appendingPathComponent("reenc444.avif")
  let reenc444 = try runCLI(["convert", yuv444URL.path, "-o", reenc444URL.path, "-s", "8"])
  #expect(reenc444.status == 0)
  let reenc444Desc = try ImageDecoders.probe(try Data(contentsOf: reenc444URL))
  #expect(reenc444Desc.bitDepth == 12)
  #expect(reenc444Desc.yuvFormat == .yuv444)

  // Batch prints per-file progress unless --quiet is specified.
  let bIn = dir.appendingPathComponent("batchIn")
  let bOut1 = dir.appendingPathComponent("batchOut1")
  let bOut2 = dir.appendingPathComponent("batchOut2")
  try FileManager.default.createDirectory(at: bIn, withIntermediateDirectories: true)
  try sdr8.write(to: bIn.appendingPathComponent("foo.png"))
  let batchRun = try runCLI(["batch", bIn.path, "-o", bOut1.path, "-j", "1"])
  #expect(batchRun.status == 0)
  let batchErr = String(decoding: batchRun.stderr, as: UTF8.self)
  #expect(batchErr.contains("1/1 converting foo.png → foo.png.avif"))

  let batchQuiet = try runCLI(["batch", bIn.path, "-o", bOut2.path, "-j", "1", "--quiet"])
  #expect(batchQuiet.status == 0 && batchQuiet.stderr.isEmpty)
}
