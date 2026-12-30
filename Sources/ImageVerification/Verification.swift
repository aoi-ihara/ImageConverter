import Foundation
import ImageCore
import ImageDecoders

public struct VerificationReport: Sendable {
  public let descriptor: ImageDescriptor
  public let mode: VerificationMode
  public let fullDecodePassed: Bool

  public init(descriptor: ImageDescriptor, mode: VerificationMode, fullDecodePassed: Bool) {
    self.descriptor = descriptor
    self.mode = mode
    self.fullDecodePassed = fullDecodePassed
  }
}

public enum ImageVerification {
  public static func verify(
    _ data: Data, mode: VerificationMode = .header, maxPixels: Int = 100_000_000,
    threads: Int = 1
  ) throws -> VerificationReport {
    guard !data.isEmpty else { throw Failure("empty output") }
    let descriptor = try ImageDecoders.probe(data, maxPixels: maxPixels)
    guard descriptor.codec != .unknown else { throw Failure("unrecognized output format") }
    if mode == .header {
      return VerificationReport(descriptor: descriptor, mode: .header, fullDecodePassed: false)
    }
    let decoded = try ImageDecoders.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    try validatePixels(decoded.base)
    if let alternate = decoded.alternateHDR {
      try validatePixels(alternate)
      guard alternate.width == decoded.base.width, alternate.height == decoded.base.height else {
        throw Failure("gain map alternate dimensions mismatch")
      }
    }
    if decoded.descriptor.gainMap.present, decoded.alternateHDR == nil {
      throw Failure("gain map declared but no HDR rendition could be decoded")
    }
    return VerificationReport(
      descriptor: decoded.descriptor, mode: .full, fullDecodePassed: true)
  }

  private static func validatePixels(_ image: PixelImage) throws {
    let count = image.width * image.height
    for i in 0..<count {
      let o = i * 4
      let r = image.rgba[o], g = image.rgba[o + 1], b = image.rgba[o + 2], a = image.rgba[o + 3]
      guard r.isFinite, g.isFinite, b.isFinite, a.isFinite else {
        throw Failure("non-finite pixel value in decoded output")
      }
      guard r >= -0.001, g >= -0.001, b >= -0.001 else {
        throw Failure("negative pixel value in decoded output")
      }
      guard a >= -0.001, a <= 1.001 else {
        throw Failure("alpha value outside 0..1 in decoded output")
      }
    }
  }
}
