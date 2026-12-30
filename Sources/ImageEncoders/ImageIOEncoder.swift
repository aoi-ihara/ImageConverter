import CoreGraphics
import CoreImage
import Foundation
import ImageCore
import ImageIO
import ImageProcessing
import UniformTypeIdentifiers

enum ImageIOEncoder {
  static func encode(
    codec: Codec, image: PixelImage, alternateHDR: PixelImage? = nil, representation: EncodingRepresentation,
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
        for i in 0..<count where pixels.rgba[i * 4 + 3] < 1 - 0.5 / 65535 {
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
    if EncoderCapabilities.capability(for: codec).supportsQuality {
      let quality = options.quality ?? Double(ConversionOptions.defaultQuality)
      props[kCGImageDestinationLossyCompressionQuality] = quality / 100.0
    }
    if representation == .pq {
      props[kCGImageDestinationEncodeRequest] = kCGImageDestinationEncodeToISOHDR
    }
    if representation == .gainmap {
      guard codec == .heic, let alternateHDR,
        alternateHDR.width == width, alternateHDR.height == height
      else { throw Failure("HEIC gain map requires matching SDR and HDR images") }
      let hdr = try ImageConversion.makeCGImage(
        from: alternateHDR, primaries: .bt2020, transfer: .pq, bitDepth: 16)
      guard let space = cgImage.colorSpace else { throw Failure("missing HEIC base color space") }
      let properties = props as NSDictionary as? [String: Any] ?? [:]
      let base = CIImage(cgImage: cgImage).settingProperties(properties)
      let hdrImage = CIImage(cgImage: hdr)
      let quality = options.quality ?? Double(ConversionOptions.defaultQuality)
      guard let output = ImageConversion.ciContext.heifRepresentation(
        of: base, format: .RGBA8, colorSpace: space,
        options: [.hdrImage: hdrImage,
          CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality / 100])
      else { throw Failure("HEIC gain map encoding failed") }
      return output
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
    var data = buffer as Data
    // Image I/O's PNG encoder synthesizes an XMP packet from TIFF/Exif
    // properties even when no CGImageMetadata was supplied. For privacy
    // policies that drop XMP, remove any such packet after finalization.
    if codec == .png, options.metadata != .preserve {
      data = removingPNGXMP(data)
    }
    guard !data.isEmpty, encodedFormat(data, matches: codec) else {
      throw Failure(
        "\(codec.displayName) encoder produced an unexpected container format")
    }
    return data
  }

  private static func removingPNGXMP(_ data: Data) -> Data {
    let bytes = data
    guard bytes.count >= 8,
      Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    else { return data }
    var result: Data?
    var offset = 8
    let signature: [UInt8] = Array("XML:com.adobe.xmp".utf8)
    while offset + 12 <= bytes.count {
      let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
        | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
      let end = offset + 12 + length
      guard length >= 0, end <= bytes.count else { return data }
      let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
      let payloadStart = offset + 8
      let payloadEnd = payloadStart + length
      let isXMPSection = ["iTXt", "tEXt", "zTXt"].contains(type)
        && bytes[payloadStart..<payloadEnd].starts(with: signature)
      if isXMPSection {
        if result == nil { result = Data(bytes.prefix(offset)) }
      } else {
        result?.append(bytes[offset..<end])
      }
      offset = end
    }
    return offset == bytes.count ? (result ?? data) : data
  }

  /// Image I/O can silently fall back to another container if a destination is
  /// unavailable. Independently check the finalized magic bytes instead of
  /// trusting the requested UTType.
  private static func encodedFormat(_ data: Data, matches codec: Codec) -> Bool {
    let bytes = [UInt8](data.prefix(40))
    switch codec {
    case .png:
      return bytes.count >= 8
        && Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    case .jpeg:
      return bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
    case .heic:
      guard bytes.count >= 12,
        String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp"
      else { return false }
      let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
      if ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"].contains(brand) {
        return true
      }
      // Compatible brands follow the minor version in the ftyp box.
      let ascii = String(bytes: bytes, encoding: .isoLatin1) ?? ""
      return ["heic", "heix", "hevc", "hevx"].contains { ascii.contains($0) }
    default:
      return false
    }
  }
}
