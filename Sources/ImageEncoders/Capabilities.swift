import Foundation
import ImageCore

/// Truthful, static encoder capability table. Calls that request a feature
/// outside this table fail before any pixels are processed.
public enum EncoderCapabilities {
  public struct Capability: Sendable {
    public let codec: Codec
    public let canEncode: Bool
    public let bitDepths: [Int]
    public let supportsAlpha: Bool
    public let supportsDirectPQ: Bool
    public let supportsDirectHLG: Bool
    public let supportsISOGainMap: Bool
    public let supportsLossless: Bool
    public let supportsQuality: Bool
    public let supportsSpeed: Bool
    public let supportsYUV: Bool
    public let supportsICC: Bool
    public let container: String
  }

  private static let table: [Codec: Capability] = [
    .avif: Capability(
      codec: .avif, canEncode: true, bitDepths: [8, 10, 12], supportsAlpha: true,
      supportsDirectPQ: true, supportsDirectHLG: true, supportsISOGainMap: true,
      supportsLossless: true, supportsQuality: true, supportsSpeed: true, supportsYUV: true,
      supportsICC: true, container: "AVIF (libavif/AOM)"),
    .heic: Capability(
      codec: .heic, canEncode: true, bitDepths: [8, 10], supportsAlpha: true,
      supportsDirectPQ: true, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: true, supportsSpeed: false, supportsYUV: false,
      supportsICC: true, container: "HEIC (Image I/O)"),
    .png: Capability(
      codec: .png, canEncode: true, bitDepths: [8, 16], supportsAlpha: true,
      supportsDirectPQ: true, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: true, supportsQuality: false, supportsSpeed: false, supportsYUV: false,
      supportsICC: true, container: "PNG (Image I/O)"),
    .jpeg: Capability(
      codec: .jpeg, canEncode: true, bitDepths: [8], supportsAlpha: false,
      supportsDirectPQ: false, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: true, supportsSpeed: false, supportsYUV: false,
      supportsICC: true, container: "JPEG (Image I/O)"),
    .tiff: Capability(
      codec: .tiff, canEncode: false, bitDepths: [], supportsAlpha: true,
      supportsDirectPQ: false, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: false, supportsSpeed: false, supportsYUV: false,
      supportsICC: false, container: "decode only"),
    .webp: Capability(
      codec: .webp, canEncode: false, bitDepths: [], supportsAlpha: true,
      supportsDirectPQ: false, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: false, supportsSpeed: false, supportsYUV: false,
      supportsICC: false, container: "decode only"),
    .heif: Capability(
      codec: .heif, canEncode: false, bitDepths: [], supportsAlpha: true,
      supportsDirectPQ: false, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: false, supportsSpeed: false, supportsYUV: false,
      supportsICC: false, container: "decode only"),
    .unknown: Capability(
      codec: .unknown, canEncode: false, bitDepths: [], supportsAlpha: false,
      supportsDirectPQ: false, supportsDirectHLG: false, supportsISOGainMap: false,
      supportsLossless: false, supportsQuality: false, supportsSpeed: false, supportsYUV: false,
      supportsICC: false, container: "unsupported"),
  ]

  public static func capability(for codec: Codec) -> Capability {
    table[codec] ?? table[.unknown]!
  }

  public static func canEncode(_ codec: Codec) -> Bool {
    capability(for: codec).canEncode
  }

  public static func encodableCodecs() -> [Codec] {
    Codec.allCases.filter { canEncode($0) }
  }

  public static func decodableCodecs() -> [Codec] {
    [.avif, .heic, .heif, .png, .jpeg, .tiff, .webp]
  }
}
