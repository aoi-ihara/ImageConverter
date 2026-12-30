import Foundation
import ImageCore

public enum ImageEncoders {
  public static func capabilities(for codec: Codec) -> EncoderCapabilities.Capability {
    EncoderCapabilities.capability(for: codec)
  }

  public static func defaultDepth(
    codec: Codec, representation: EncodingRepresentation, options: ConversionOptions,
    inputBitDepth: Int = 8
  ) -> Int {
    if let depth = options.depth { return depth }
    // Prefer the input image's bit depth when the target codec supports it.
    let supported = EncoderCapabilities.capability(for: codec).bitDepths
    if supported.contains(inputBitDepth) {
      return inputBitDepth
    }
    // Fall back to codec-specific defaults when the input depth is unsupported.
    switch codec {
    case .avif: return 10
    case .heic: return representation == .sdr ? 8 : 10
    case .png: return representation == .sdr ? 8 : 16
    case .jpeg: return 8
    default: return 8
    }
  }

  /// Capability and option validation. Called with the resolved target
  /// representation before heavy pixel work whenever possible.
  public static func validate(
    options: ConversionOptions, codec: Codec, descriptor: ImageDescriptor,
    representation: EncodingRepresentation, depth: Int, primaries: ColorPrimaries
  ) throws {
    let cap = EncoderCapabilities.capability(for: codec)
    guard cap.canEncode else {
      if codec == .unknown {
        throw Failure("unsupported output format")
      }
      throw Failure("\(codec.displayName) encoding is not supported (decode only)")
    }
    if let q = options.quality {
      guard cap.supportsQuality else {
        throw Failure("--quality is not supported for \(codec.displayName)")
      }
      guard (0...100).contains(q) else { throw Failure("quality must be between 0 and 100") }
    }
    if options.speed != nil, !cap.supportsSpeed {
      throw Failure("--speed is only supported for AVIF")
    }
    if options.speed != nil, !(0...10).contains(options.speed!) {
      throw Failure("speed must be between 0 and 10")
    }
    if options.yuv != nil, !cap.supportsYUV {
      throw Failure("--yuv is only supported for AVIF")
    }
    if options.lossless != nil {
      if codec == .png {
        if options.lossless == false { throw Failure("PNG is always lossless") }
      } else if !cap.supportsLossless {
        throw Failure("--lossless is not supported for \(codec.displayName)")
      }
    }
    let gainOptionsGiven =
      options.gainQuality != nil || options.gainDepth != nil || options.gainYUV != nil
      || options.gainScale != nil
    if gainOptionsGiven {
      guard cap.supportsISOGainMap else {
        throw Failure("--gain-* options are only supported for AVIF gain map output")
      }
      guard representation == .gainmap else {
        throw Failure("--gain-* options require gain map HDR output (use --dynamic-range preserve or hdr and HDR input)")
      }
    }
    if let gq = options.gainQuality, !(0...100).contains(gq) {
      throw Failure("gain quality must be between 0 and 100")
    }
    if let gs = options.gainScale, !(1...64).contains(gs) {
      throw Failure("gain scale must be between 1 and 64")
    }
    if let gd = options.gainDepth, ![8, 10, 12].contains(gd) {
      throw Failure("gain depth must be 8, 10 or 12")
    }
    if let y = options.yuv, y == .yuv400 {
      throw Failure("YUV 400 is only supported for gain maps")
    }
    guard cap.bitDepths.contains(depth) else {
      throw Failure(
        "\(codec.displayName) supports bit depth(s) \(cap.bitDepths.map(String.init).joined(separator: ", ")); got \(depth)"
      )
    }
    if descriptor.alpha, !cap.supportsAlpha {
      // JPEG with an alpha channel that may be fully opaque is rejected after
      // decode only if any pixel is actually transparent; see ImageIOEncoder.
    }
    switch representation {
    case .sdr:
      break
    case .pq:
      guard cap.supportsDirectPQ else {
        throw Failure("\(codec.displayName) does not support HDR PQ output")
      }
      guard depth >= 10 else {
        throw Failure("HDR PQ output requires 10 or more bits per component")
      }
      if codec == .png, depth != 16 {
        throw Failure("HDR PNG output requires 16-bit depth")
      }
      guard primaries == .bt2020 else {
        throw Failure("HDR output requires BT.2020 primaries (use --color-space preserve or bt2020)")
      }
    case .hlg:
      guard cap.supportsDirectHLG else {
        throw Failure(
          "\(codec.displayName) does not support direct HLG output; use --hdr-mode pq or --hdr-mode gainmap")
      }
      guard depth >= 10 else {
        throw Failure("HDR HLG output requires 10 or more bits per component")
      }
      guard primaries == .bt2020 else {
        throw Failure("HDR output requires BT.2020 primaries (use --color-space preserve or bt2020)")
      }
    case .gainmap:
      guard cap.supportsISOGainMap else {
        throw Failure("\(codec.displayName) does not support ISO gain map output")
      }
      guard depth >= 8 else { throw Failure("invalid gain map base depth") }
    }
  }

  public static func encodeAVIF(
    base: PixelImage, alternateHDR: PixelImage?, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata, options: ConversionOptions,
    iccProfile: Data?, headroomStops: Double?
  ) throws -> Data {
    try AVIFEncoder.encode(
      base: base, alternateHDR: alternateHDR, representation: representation,
      primaries: primaries, depth: depth, metadata: metadata, options: options,
      iccProfile: iccProfile, headroomStops: headroomStops)
  }

  public static func encodeImageIO(
    base: PixelImage, codec: Codec, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata, options: ConversionOptions,
    iccProfile: Data?
  ) throws -> Data {
    try ImageIOEncoder.encode(
      base: base, codec: codec, representation: representation, primaries: primaries, depth: depth,
      metadata: metadata, options: options, iccProfile: iccProfile)
  }
}
