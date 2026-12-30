import Foundation
import ImageAVIFSupport
import ImageCore

public enum ImageDecoders {
  public static func detectCodec(_ data: Data) -> Codec {
    CodecDetector.detect(data)
  }

  public static func probe(_ data: Data, maxPixels: Int = 100_000_000) throws -> ImageDescriptor {
    guard !data.isEmpty else { throw Failure("empty input") }
    guard data.count >= 12 else { throw Failure("invalid or truncated input") }
    let codec = CodecDetector.detect(data)
    guard CodecDetector.isSupportedInput(codec) else {
      throw Failure("unsupported input format")
    }
    switch codec {
    case .avif:
      return try AVIFDecoder.probe(data, maxPixels: maxPixels)
    default:
      return try ImageIOProbe.probe(data, maxPixels: maxPixels)
    }
  }

  public static func decode(
    _ data: Data, descriptor: ImageDescriptor? = nil, maxPixels: Int = 100_000_000
  ) throws -> DecodedImage {
    let descriptor = try descriptor ?? probe(data, maxPixels: maxPixels)
    guard descriptor.width * descriptor.height <= maxPixels else {
      throw Failure("input exceeds decode budget of \(maxPixels) pixels")
    }
    switch descriptor.codec {
    case .avif:
      return try AVIFDecoder.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    default:
      return try ImageIOProbe.decode(data, descriptor: descriptor, maxPixels: maxPixels)
    }
  }
}
