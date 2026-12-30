import Foundation
import ImageCore

/// Explicit, deterministic HDR-to-SDR tone mapping operators.
///
/// The default `reference-white` operator keeps the linear gradient at or
/// below the 0.95 knee bit-for-bit, then uses a rational shoulder with a long
/// tail above the knee. Compared with the previous exponential shoulder (which
/// reached >0.999 at only 1.5x SDR white), the rational shoulder retains
/// visibly separated highlight steps over a much wider headroom range while
/// never exceeding SDR white. It scales RGB together so chromaticity/hue is
/// preserved; output gamut mapping is performed by the encoder for the chosen
/// primaries, and alpha is never modified. It is intentionally a fixed,
/// documented curve rather than an unpredictable display-adaptive transform.
public enum ToneMapper {
  public static let referenceWhiteKnee: Float = 0.95
  /// Larger values stretch the shoulder and give more highlight gradation.
  public static let referenceWhiteShoulderScale: Float = 4

  public static func toneMap(
    _ image: PixelImage, method: ToneMappingMethod, sourceHeadroomStops: Double? = nil
  ) -> PixelImage {
    switch method {
    case .referenceWhite:
      return apply(image) { rolloffReferenceWhite($0) }
    case .reinhard:
      let peak = max(1, Double(image.peakChannel))
      let white = max(peak, sourceHeadroomStops.map { pow(2.0, $0) } ?? peak)
      return apply(image) { reinhard($0, white: Float(white)) }
    case .hable:
      let peak = max(1, Double(image.peakChannel))
      let white = max(peak, sourceHeadroomStops.map { pow(2.0, $0) } ?? peak)
      let w = Float(white)
      let norm = max(1e-6, hable(w))
      return apply(image) { hable($0) / norm }
    }
  }

  /// Apply a monotonic tone curve to the maximum channel and scale RGB
  /// equally. Alpha and values below the knee remain unchanged.
  private static func apply(_ image: PixelImage, curve: (Float) -> Float) -> PixelImage {
    var out = image
    let count = image.width * image.height
    for i in 0..<count {
      let o = i * 4
      let r = image.rgba[o], g = image.rgba[o + 1], b = image.rgba[o + 2]
      let m = max(r, max(g, b))
      if m <= 0 { continue }
      let mapped = curve(m)
      let scale = mapped / m
      out.rgba[o] = r * scale
      out.rgba[o + 1] = g * scale
      out.rgba[o + 2] = b * scale
    }
    return out
  }

  public static func rolloffReferenceWhite(_ x: Float) -> Float {
    guard x.isFinite else { return x > 0 ? 1 : 0 }
    let k = referenceWhiteKnee
    if x <= k { return max(0, x) }
    let d = 1 - k
    let t = (x - k) / d
    // Smooth, monotonic rational shoulder approaching 1.0 asymptotically.
    // At x=1.5 this is ~0.9867 (old exponential: ~0.99995), so highlights
    // remain distinguishable instead of collapsing into near-white.
    return k + d * (t / (t + referenceWhiteShoulderScale))
  }

  private static func reinhard(_ x: Float, white: Float) -> Float {
    let w2 = max(1, white * white)
    return x * (1 + x / w2) / (1 + x)
  }

  private static func hable(_ x: Float) -> Float {
    let a: Float = 0.15, b: Float = 0.50, c: Float = 0.10
    let d: Float = 0.20, e: Float = 0.02, f: Float = 0.30
    let v = max(0, x)
    return (v * (a * v + c * b) + d * e) / (v * (a * v + b) + d * f) - e / f
  }
}
