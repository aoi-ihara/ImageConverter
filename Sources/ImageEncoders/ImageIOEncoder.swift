import CoreGraphics
import Foundation
import ImageCore
import ImageIO
import ImageProcessing
import UniformTypeIdentifiers

enum ImageIOEncoder {
  static func encode(
    codec: Codec, image: PixelImage, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata,
    options: ConversionOptions, iccProfile: Data?
  ) throws -> Data {
    let type: UTType
    switch codec {
    case .heic: type = .heic
    case .png: type = .png
    case .jpeg: type = .jpeg
    default: throw Failure("\(codec.displayName) encoding is not supported")
    }
    var pixels = image
    if codec == .jpeg {
      if pixels.hasAlpha {
        var transparent = false
        let count = pixels.width * pixels.height
        for i in 0..<count where pixels.rgba[i * 4 + 3] < 0.9995 {
          transparent = true
          break
        }
        if transparent {
          throw Failure("JPEG does not support alpha transparency")
        }
        pixels.hasAlpha = false
      }
    }
    let transfer: TransferFunction = representation == .pq ? .pq : .sRGB
    let cgImage = try ImageConversion.makeCGImage(
      from: pixels, primaries: primaries, transfer: transfer, bitDepth: depth,
      iccProfile: iccProfile)
    let width = pixels.width
    let height = pixels.height
    var props = MetadataEncoder.imageIOProperties(
      metadata: metadata, policy: options.metadata, width: width, height: height)
    if let quality = options.quality {
      props[kCGImageDestinationLossyCompressionQuality] = quality / 100.0
    }
    if representation == .pq {
      props[kCGImageDestinationEncodeRequest] = kCGImageDestinationEncodeToISOHDR
    }
    let buffer = NSMutableData()
    guard
      let dest = CGImageDestinationCreateWithData(buffer, type.identifier as CFString, 1, nil)
    else { throw Failure("\(codec.displayName) destination unavailable") }
    if let cgMetadata = MetadataEncoder.imageIOMetadata(
      metadata: metadata, policy: options.metadata, width: width, height: height)
    {
      CGImageDestinationAddImageAndMetadata(dest, cgImage, cgMetadata, props as CFDictionary)
    } else {
      CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    }
    guard CGImageDestinationFinalize(dest) else {
      throw Failure("\(codec.displayName) encoding failed")
    }
    return buffer as Data
  }
}
