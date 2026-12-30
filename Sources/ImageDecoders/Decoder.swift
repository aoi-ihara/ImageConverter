import CoreGraphics
import Foundation
import ImageAVIFSupport
import ImageCore
import ImageIO

/// Optional per-conversion decode context. For Image I/O formats it retains the
/// CGImage/CGImageSource already created while probing so decoding does not
/// repeat the container parse and image creation. Callers should release it as
/// soon as decoding finishes to keep peak memory low.
public final class DecodeContext: @unchecked Sendable {
  let codec: Codec
  let source: CGImageSource?
  let image: CGImage?
  let hdrImage: CGImage?
  let metadata: SourceMetadata?

  init(
    codec: Codec, source: CGImageSource? = nil, image: CGImage? = nil,
    hdrImage: CGImage? = nil, metadata: SourceMetadata? = nil
  ) {
    self.codec = codec
    self.source = source
    self.image = image
    self.hdrImage = hdrImage
    self.metadata = metadata
  }
}

public enum ImageDecoders {
  public static func detectCodec(_ data: Data) -> Codec {
    CodecDetector.detect(data)
  }

  public static func probe(_ data: Data, maxPixels: Int = 100_000_000) throws -> ImageDescriptor {
    try prepare(data, maxPixels: maxPixels).descriptor
  }

  /// Probe and retain reusable decode state for the subsequent decode call.
  public static func prepare(
    _ data: Data, maxPixels: Int = 100_000_000
  ) throws -> (descriptor: ImageDescriptor, context: DecodeContext) {
    guard !data.isEmpty else { throw Failure("empty input") }
    guard data.count >= 12 else { throw Failure("invalid or truncated input") }
    let codec = CodecDetector.detect(data)
    guard CodecDetector.isSupportedInput(codec) else {
      throw Failure("unsupported input format")
    }
    switch codec {
    case .avif:
      return (try AVIFDecoder.probe(data, maxPixels: maxPixels), DecodeContext(codec: .avif))
    default:
      return try ImageIOProbe.prepare(data, maxPixels: maxPixels)
    }
  }

  public static func decode(
    _ data: Data, descriptor: ImageDescriptor? = nil, maxPixels: Int = 100_000_000,
    context: DecodeContext? = nil
  ) throws -> DecodedImage {
    let descriptor = try descriptor ?? probe(data, maxPixels: maxPixels)
    guard descriptor.width * descriptor.height <= maxPixels else {
      throw Failure("input exceeds decode budget of \(maxPixels) pixels")
    }
    switch descriptor.codec {
    case .avif:
      return try AVIFDecoder.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    default:
      return try ImageIOProbe.decode(
        data, descriptor: descriptor, maxPixels: maxPixels, context: context)
    }
  }
}
