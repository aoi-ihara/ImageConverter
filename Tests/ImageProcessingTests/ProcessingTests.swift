import Foundation
import ImageCore
import ImageProcessing
import Testing

private func image(_ pixels: [(Float, Float, Float, Float)], width: Int, height: Int, alpha: Bool = false)
  -> PixelImage
{
  var rgba = [Float]()
  rgba.reserveCapacity(pixels.count * 4)
  for p in pixels { rgba.append(contentsOf: [p.0, p.1, p.2, p.3]) }
  return PixelImage(width: width, height: height, rgba: rgba, hasAlpha: alpha)
}

@Test func transferFunctionsRoundTrip() {
  #expect(abs(ColorMath.srgbToLinear(1) - 1) < 1e-5)
  #expect(ColorMath.srgbToLinear(0) == 0)
  for value: Float in [0, 0.01, 0.18, 0.5, 1] {
    #expect(abs(ColorMath.linearToSRGB(ColorMath.srgbToLinear(value)) - value) < 1e-4)
  }
  for nits: Float in [0.01, 1, 10, 100, 203, 1000, 4000] {
    // PQ round trips to within 8-bit quantization of the 10-bit signal.
    let linear = nits / Float(ColorMath.sdrReferenceWhiteNits)
    let back = ColorMath.pqToLinear(ColorMath.linearToPQ(linear))
    #expect(abs(back - linear) <= max(0.005, linear * 0.005))
  }
  // sRGB white and PQ 203 nits both map to 1.0 relative to SDR white.
  #expect(abs(ColorMath.pqToLinear(ColorMath.linearToPQ(1)) - 1) < 0.01)
  // HLG RGB includes the BT.2100 OOTF, so bright neutral input exceeds SDR white.
  let whiteHLG = ColorMath.linearRGBToHLG(1, 1, 1)
  #expect(abs(whiteHLG.0 - 0.75) < 0.02)
  let hlgLinear = ColorMath.hlgRGBToLinear(whiteHLG.0, whiteHLG.1, whiteHLG.2)
  #expect(abs(hlgLinear.0 - 1) < 0.03)
  #expect(abs(hlgLinear.1 - 1) < 0.03)
  #expect(abs(hlgLinear.2 - 1) < 0.03)
}

@Test func primaryConversionRoundTripsColor() {
  // A color inside both BT.2020 and Display P3 round trips through P3.
  let source = ColorMath.decodeRGB(0.8, 0.4, 0.2, primaries: .srgb, transfer: .sRGB)
  let encodedP3 = ColorMath.encodeRGB(source.0, source.1, source.2, primaries: .displayP3, transfer: .sRGB)
  let k = ColorMath.decodeRGB(encodedP3.0, encodedP3.1, encodedP3.2, primaries: .displayP3, transfer: .sRGB)
  #expect(abs(k.0 - source.0) < 0.02)
  #expect(abs(k.1 - source.1) < 0.02)
  #expect(abs(k.2 - source.2) < 0.02)
  // sRGB and Display P3 whites agree; green differs.
  let white = ColorMath.convert((1, 1, 1), from: .srgb, to: .displayP3)
  #expect(abs(white.0 - 1) < 0.001 && abs(white.1 - 1) < 0.001 && abs(white.2 - 1) < 0.001)
  let p3Green = ColorMath.convert((0, 1, 0), from: .displayP3, to: .srgb)
  #expect(p3Green.0 < -0.05 && p3Green.1 > 1)
  // Out-of-gamut mapping preserves luminance.
  let mapped = ColorMath.fitGamut(1.2, -0.1, 0.4, upper: 1)
  #expect(mapped.0 <= 1.0001 && mapped.1 >= -0.0001 && mapped.2 <= 1.0001)
  #expect(abs(ColorMath.luminance(mapped.0, mapped.1, mapped.2) - ColorMath.luminance(1.2, -0.1, 0.4)) < 0.01)
}

@Test func toneMappingIsSmoothMonotonicAndKeepsHue() {
  let values: [Float] = [0.01, 0.1, 0.5, 0.9, 0.95, 1, 1.5, 2, 4, 8, 16]
  for method in [ToneMappingMethod.referenceWhite, .reinhard, .hable] {
    let image = image(values.enumerated().map { i, v in (v, v * 0.5, v * 0.25, 1) }, width: values.count, height: 1)
    let mapped = ToneMapper.toneMap(image, method: method, sourceHeadroomStops: 4)
    var previous: Float = -1
    for i in values.indices {
      let r = mapped.rgba[i * 4]
      let g = mapped.rgba[i * 4 + 1]
      let b = mapped.rgba[i * 4 + 2]
      #expect(r >= previous - 1e-5, "non-monotonic for \\(method) at \\(i)")
      previous = r
      #expect(r <= 1.0001 && g <= 1.0001 && b <= 1.0001)
      #expect(abs(g / r - 0.5) < 1e-4 && abs(b / r - 0.25) < 1e-4)
      #expect(mapped.rgba[i * 4 + 3] == 1)
    }
    if method == .referenceWhite {
      // Below the knee the linear EDR gradient is preserved bit-for-bit.
      #expect(mapped.rgba[0] == 0.01)
      #expect(mapped.rgba[2 * 4] == 0.5)
      #expect(mapped.rgba[4 * 4] == 0.95)
      // Above the knee, rolloff is smooth and asymptotic rather than clipped.
      let justAbove = ToneMapper.rolloffReferenceWhite(0.951)
      #expect(justAbove > 0.95 && justAbove < 0.951)
      #expect(ToneMapper.rolloffReferenceWhite(1.5) <= 1)
      // The rational shoulder retains highlight gradation instead of the old
      // exponential curve that saturated above 0.999 at 1.5x SDR white.
      #expect(ToneMapper.rolloffReferenceWhite(1.5) > 0.98)
      #expect(ToneMapper.rolloffReferenceWhite(1.5) < 0.995)
      #expect(ToneMapper.rolloffReferenceWhite(2) > ToneMapper.rolloffReferenceWhite(1.5))
      #expect(ToneMapper.rolloffReferenceWhite(4) > ToneMapper.rolloffReferenceWhite(2))
      #expect(ToneMapper.rolloffReferenceWhite(16) > ToneMapper.rolloffReferenceWhite(4))
    }
  }
  // Tone mapping is deterministic for reproduction.
  let source = image([(3, 2, 1, 1)], width: 1, height: 1)
  let a = ToneMapper.toneMap(source, method: .referenceWhite, sourceHeadroomStops: 2)
  let b = ToneMapper.toneMap(source, method: .referenceWhite, sourceHeadroomStops: 2)
  #expect(a.rgba == b.rgba)
}

@Test func linearResamplerAveragesLightAndPreservesHeadroomAndAlpha() throws {
  // 2x1 black/white downscaled to 1x1 in linear light must be mid-gray 0.5,
  // not the sRGB-encoded 0.735 that gamma-space averaging would produce.
  let gradient = image([(0, 0, 0, 1), (1, 1, 1, 1)], width: 2, height: 1)
  let average = try LinearResampler.resize(gradient, width: 1, height: 1)
  #expect(abs(average.rgba[0] - 0.5) < 0.001)

  let hdr = image([(8, 4, 2, 1), (8, 4, 2, 1), (8, 4, 2, 1), (8, 4, 2, 1)], width: 2, height: 2)
  let shrunk = try LinearResampler.resize(hdr, width: 1, height: 1)
  #expect(abs(shrunk.rgba[0] - 8) < 0.001)
  #expect(shrunk.hasAlpha == false)

  // Premultiplied filtering ignores color of fully transparent pixels.
  let alpha = image([(1, 0, 0, 1), (0, 1, 0, 0)], width: 2, height: 1, alpha: true)
  let alphaAverage = try LinearResampler.resize(alpha, width: 1, height: 1)
  #expect(abs(alphaAverage.rgba[0] - 1) < 0.05)  // un-premultiplied by 0.5 alpha
  #expect(abs(alphaAverage.rgba[1]) < 0.05)
  #expect(abs(alphaAverage.rgba[3] - 0.5) < 0.001)
  #expect(alphaAverage.hasAlpha)

  #expect(throws: Failure.self) {
    try LinearResampler.resize(gradient, width: 4, height: 1)
  }
  #expect(throws: Failure.self) {
    try LinearResampler.resize(gradient, width: 0, height: 1)
  }
}

@Test func bt709SignalUsesItsOwnTransferCurve() {
  for code: UInt16 in [1, 6, 14, 15] {
    #expect(TransferFunction(cicp: code) == .bt709)
  }
  #expect(TransferFunction(cicp: 13) == .sRGB)
  let gray = ColorMath.decodeTransferRGB(0.5, 0.5, 0.5, transfer: .bt709)
  #expect(abs(gray.0 - 0.2595894) < 0.0001)
  #expect(abs(ColorMath.encodeTransfer(gray.0, transfer: .bt709) - 0.5) < 0.0001)
  #expect(ICCProfile.canonicalData(primaries: .srgb, transfer: .bt709) == nil)
}
