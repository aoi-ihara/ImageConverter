import Foundation
import ImageCore

/// Explicit color math used by both decoders and encoders.
/// All linear RGB values in the processing pipeline are BT.2020, D65, relative
/// to SDR reference white (203 cd/m²). Values above 1.0 are HDR highlights.
public enum ColorMath {
  public static let sdrReferenceWhiteNits = 203.0
  public static let pqPeakNits = 10000.0
  public static let hlgPeakNits = 1000.0

  public typealias Matrix = (
    (Float, Float, Float), (Float, Float, Float), (Float, Float, Float)
  )

  public static func srgbToLinear(_ v: Float) -> Float {
    let s: Float = v < 0 ? -1 : 1
    let x = abs(v)
    let y = x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    return y * s
  }

  public static func linearToSRGB(_ v: Float) -> Float {
    let s: Float = v < 0 ? -1 : 1
    let x = abs(v)
    let y = x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    return y * s
  }

  public static func pqToLinear(_ signal: Float) -> Float {
    let m1: Double = 2610.0 / 16384.0
    let m2: Double = 2523.0 / 4096.0 * 128.0
    let c1: Double = 3424.0 / 4096.0
    let c2: Double = 2413.0 / 4096.0 * 32.0
    let c3: Double = 2392.0 / 4096.0 * 32.0
    let n = max(0, Double(signal))
    let p = pow(n, 1 / m2)
    let num = max(p - c1, 0)
    let den = c2 - c3 * p
    guard den > 0 else { return 0 }
    let y = pow(num / den, 1 / m1)  // normalized 0..1 = 0..10000 nits
    return Float(y * pqPeakNits / sdrReferenceWhiteNits)
  }

  public static func linearToPQ(_ linear: Float) -> Float {
    let m1: Double = 2610.0 / 16384.0
    let m2: Double = 2523.0 / 4096.0 * 128.0
    let c1: Double = 3424.0 / 4096.0
    let c2: Double = 2413.0 / 4096.0 * 32.0
    let c3: Double = 2392.0 / 4096.0 * 32.0
    let nits = max(0, Double(linear)) * sdrReferenceWhiteNits
    let y = min(nits / pqPeakNits, 1.0)
    let ym = pow(y, m1)
    let n = pow((c1 + c2 * ym) / (1 + c3 * ym), m2)
    return Float(n)
  }

  private static let hlgA = 0.17883277
  private static let hlgB = 0.28466892
  private static let hlgC = 0.55991073

  private static func hlgSignalToScene(_ e: Float) -> Float {
    let x = max(0, Double(e))
    if x <= 0.5 {
      return Float(x * x / 3.0)
    }
    return Float((exp((x - hlgC) / hlgA) + hlgB) / 12.0)
  }

  private static func hlgSceneToSignal(_ scene: Float) -> Float {
    let s = max(0, Double(scene))
    if s <= 1.0 / 12.0 {
      return Float(sqrt(3.0 * s))
    }
    return Float(hlgA * log(12.0 * s - hlgB) + hlgC)
  }

  public static func hlgToLinear(_ signal: Float) -> Float {
    // HLG RGB is stored as BT.2020 primaries. Convert per-pixel in RGB with
    // the BT.2100 OOTF applied using the pixel's scene luminance.
    // The channel-wise helper is exposed for encoders that already have RGB.
    hlgSignalToScene(signal)
  }

  public static func hlgRGBToLinear(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
    let rs = hlgSignalToScene(r)
    let gs = hlgSignalToScene(g)
    let bs = hlgSignalToScene(b)
    let ys = max(0, 0.2627 * rs + 0.6780 * gs + 0.0593 * bs)
    let gain = pow(ys, 0.2)
    let scale = Float(Double(hlgPeakNits) / sdrReferenceWhiteNits) * gain
    return (rs * scale, gs * scale, bs * scale)
  }

  public static func linearRGBToHLG(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
    // Invert the OOTF: display linear (normalized to 1000 nits) ->
    // scene linear -> HLG signal.
    let peakNits = Double(hlgPeakNits) / sdrReferenceWhiteNits
    let dr = Double(max(r, 0)) / peakNits
    let dg = Double(max(g, 0)) / peakNits
    let db = Double(max(b, 0)) / peakNits
    let yd = max(0, 0.2627 * dr + 0.6780 * dg + 0.0593 * db)
    let ys = pow(yd, 1.0 / 1.2)
    let invGain = ys > 0 ? pow(ys, -0.2) : 0
    return (
      hlgSceneToSignal(Float(dr * invGain)),
      hlgSceneToSignal(Float(dg * invGain)),
      hlgSceneToSignal(Float(db * invGain))
    )
  }

  public static func applyMatrix(_ m: Matrix, to rgb: (Float, Float, Float)) -> (Float, Float, Float)
  {
    (
      m.0.0 * rgb.0 + m.0.1 * rgb.1 + m.0.2 * rgb.2,
      m.1.0 * rgb.0 + m.1.1 * rgb.1 + m.1.2 * rgb.2,
      m.2.0 * rgb.0 + m.2.1 * rgb.1 + m.2.2 * rgb.2
    )
  }

  /// Transfer-decode only, before converting primaries. Kept public so callers
  /// can hoist the constant 3x3 matrix out of per-pixel loops.
  public static func decodeTransferRGB(
    _ r: Float, _ g: Float, _ b: Float, transfer: TransferFunction
  ) -> (Float, Float, Float) {
    switch transfer {
    case .hlg:
      return hlgRGBToLinear(r, g, b)
    case .pq:
      return (pqToLinear(r), pqToLinear(g), pqToLinear(b))
    case .linear:
      return (r, g, b)
    case .bt709:
      return (bt709ToLinear(r), bt709ToLinear(g), bt709ToLinear(b))
    case .sRGB, .unknown:
      return (srgbToLinear(r), srgbToLinear(g), srgbToLinear(b))
    }
  }

  /// Decode encoded RGB (in `primaries`/`transfer`) to linear BT.2020 relative
  /// to SDR white using a precomputed primaries matrix. HLG uses the RGB OOTF
  /// and therefore cannot be decoded one channel at a time.
  public static func decodeRGB(
    _ r: Float, _ g: Float, _ b: Float, primaries: ColorPrimaries, transfer: TransferFunction,
    matrix: Matrix
  ) -> (Float, Float, Float) {
    let decoded = decodeTransferRGB(r, g, b, transfer: transfer)
    return primaries == .bt2020 ? decoded : applyMatrix(matrix, to: decoded)
  }

  /// Decode encoded RGB (in `primaries`/`transfer`) to linear BT.2020 relative
  /// to SDR white. HLG uses the RGB OOTF and therefore cannot be decoded one
  /// channel at a time.
  public static func decodeRGB(
    _ r: Float, _ g: Float, _ b: Float, primaries: ColorPrimaries, transfer: TransferFunction
  ) -> (Float, Float, Float) {
    decodeRGB(
      r, g, b, primaries: primaries, transfer: transfer,
      matrix: conversionMatrix(from: primaries, to: .bt2020))
  }

  /// Encode linear BT.2020 into target primaries/transfer using a precomputed
  /// BT.2020 -> target matrix. HLG is always BT.2020 and ignores the matrix.
  public static func encodeRGB(
    _ r: Float, _ g: Float, _ b: Float, primaries: ColorPrimaries, transfer: TransferFunction,
    matrix: Matrix
  ) -> (Float, Float, Float) {
    if transfer == .hlg {
      return linearRGBToHLG(r, g, b)
    }
    let raw: (Float, Float, Float)
    if primaries == .bt2020 {
      raw = (r, g, b)
    } else {
      raw = applyMatrix(matrix, to: (r, g, b))
    }
    let upper: Float = transfer == .pq ? Float(pqPeakNits / sdrReferenceWhiteNits) : 1
    let converted = fitGamut(raw.0, raw.1, raw.2, upper: upper)
    return (
      encodeTransfer(converted.0, transfer: transfer),
      encodeTransfer(converted.1, transfer: transfer),
      encodeTransfer(converted.2, transfer: transfer)
    )
  }

  /// Encode linear BT.2020 (relative to SDR white) into target primaries and
  /// transfer. HLG output is always stored with BT.2020 primaries.
  public static func encodeRGB(
    _ r: Float, _ g: Float, _ b: Float, primaries: ColorPrimaries, transfer: TransferFunction
  ) -> (Float, Float, Float) {
    if transfer == .hlg { return linearRGBToHLG(r, g, b) }
    return encodeRGB(
      r, g, b, primaries: primaries, transfer: transfer,
      matrix: conversionMatrix(from: .bt2020, to: primaries))
  }

  private static func bt709ToLinear(_ value: Float) -> Float {
    value < 0.081 ? value / 4.5 : powf((value + 0.099) / 1.099, 1 / 0.45)
  }

  /// Decode an encoded RGB value to linear BT.2020 relative to SDR white.
  public static func decodeTransfer(_ value: Float, transfer: TransferFunction) -> Float {
    switch transfer {
    case .bt709: return bt709ToLinear(value)
    case .sRGB, .unknown: return srgbToLinear(value)
    case .linear: return value
    case .pq: return pqToLinear(value)
    case .hlg: return hlgToLinear(value)
    }
  }

  public static func encodeTransfer(_ linear: Float, transfer: TransferFunction) -> Float {
    switch transfer {
    case .bt709:
      return linear < 0.018 ? linear * 4.5 : 1.099 * powf(linear, 0.45) - 0.099
    case .sRGB, .unknown: return linearToSRGB(linear)
    case .linear: return linear
    case .pq: return linearToPQ(linear)
    case .hlg: return linearRGBToHLG(linear, linear, linear).0
    }
  }

  // D65 RGB -> XYZ matrices for the three supported primaries.
  private static let srgbToXYZ: Matrix = (
    (0.4124564, 0.3575761, 0.1804375),
    (0.2126729, 0.7151522, 0.0721750),
    (0.0193339, 0.1191920, 0.9503041)
  )
  private static let p3ToXYZ: Matrix = (
    (0.4865709, 0.2656677, 0.1982173),
    (0.2289746, 0.6917385, 0.0792869),
    (0.0000000, 0.0451134, 1.0439444)
  )
  private static let bt2020ToXYZ: Matrix = (
    (0.6369580, 0.1446169, 0.1688810),
    (0.2627002, 0.6779981, 0.0593017),
    (0.0000000, 0.0280727, 1.0609851)
  )

  private static func inverse(_ m: Matrix) -> Matrix {
    let a = m.0.0, b = m.0.1, c = m.0.2
    let d = m.1.0, e = m.1.1, f = m.1.2
    let g = m.2.0, h = m.2.1, i = m.2.2
    let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    let invDet: Float = 1 / det
    return (
      ((e * i - f * h) * invDet, (c * h - b * i) * invDet, (b * f - c * e) * invDet),
      ((f * g - d * i) * invDet, (a * i - c * g) * invDet, (c * d - a * f) * invDet),
      ((d * h - e * g) * invDet, (b * g - a * h) * invDet, (a * e - b * d) * invDet)
    )
  }

  private static func multiply(_ a: Matrix, _ b: Matrix) -> Matrix {
    func dot(_ x: (Float, Float, Float), _ y: (Float, Float, Float)) -> Float {
      x.0 * y.0 + x.1 * y.1 + x.2 * y.2
    }
    return (
      (dot(a.0, (b.0.0, b.1.0, b.2.0)), dot(a.0, (b.0.1, b.1.1, b.2.1)),
        dot(a.0, (b.0.2, b.1.2, b.2.2))),
      (dot(a.1, (b.0.0, b.1.0, b.2.0)), dot(a.1, (b.0.1, b.1.1, b.2.1)),
        dot(a.1, (b.0.2, b.1.2, b.2.2))),
      (dot(a.2, (b.0.0, b.1.0, b.2.0)), dot(a.2, (b.0.1, b.1.1, b.2.1)),
        dot(a.2, (b.0.2, b.1.2, b.2.2)))
    )
  }

  public static func xyzMatrix(for primaries: ColorPrimaries) -> Matrix {
    switch primaries {
    case .displayP3: return p3ToXYZ
    case .bt2020, .other, .unknown: return bt2020ToXYZ
    case .srgb: return srgbToXYZ
    }
  }

  public static func conversionMatrix(from: ColorPrimaries, to: ColorPrimaries) -> Matrix {
    let fromM = xyzMatrix(for: from)
    let toM = inverse(xyzMatrix(for: to))
    return multiply(toM, fromM)
  }

  public static func convert(_ rgb: (Float, Float, Float), from: ColorPrimaries, to: ColorPrimaries)
    -> (Float, Float, Float)
  {
    if from == to { return rgb }
    return applyMatrix(conversionMatrix(from: from, to: to), to: rgb)
  }

  public static func luminance(_ r: Float, _ g: Float, _ b: Float) -> Float {
    0.2627 * r + 0.6780 * g + 0.0593 * b
  }

  /// Hue-preserving gamut fit: scale chroma toward the pixel's luminance so
  /// luminance is preserved while RGB stays inside [0, 1].
  public static func fitGamut(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
    fitGamut(r, g, b, upper: 1)
  }

  public static func fitGamut(
    _ r: Float, _ g: Float, _ b: Float, upper: Float
  ) -> (Float, Float, Float) {
    if r >= 0 && g >= 0 && b >= 0 && r <= upper && g <= upper && b <= upper { return (r, g, b) }
    let y = min(upper, max(0, luminance(r, g, b)))
    // Find the largest s in [0, 1] so y + s*(c-y) lies in [0, upper].
    var lo: Float = 0
    var hi: Float = 1
    func fits(_ s: Float) -> Bool {
      let rr = y + s * (r - y)
      let gg = y + s * (g - y)
      let bb = y + s * (b - y)
      return rr >= -0.00001 && gg >= -0.00001 && bb >= -0.00001
        && rr <= upper + 0.00001 && gg <= upper + 0.00001 && bb <= upper + 0.00001
    }
    if fits(1) {
      return (
        min(upper, max(0, r)), min(upper, max(0, g)), min(upper, max(0, b))
      )
    }
    for _ in 0..<18 {
      let mid = (lo + hi) / 2
      if fits(mid) { lo = mid } else { hi = mid }
    }
    let rr = y + lo * (r - y)
    let gg = y + lo * (g - y)
    let bb = y + lo * (b - y)
    return (min(upper, max(0, rr)), min(upper, max(0, gg)), min(upper, max(0, bb)))
  }
}
