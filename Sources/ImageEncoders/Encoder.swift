import Foundation
import ImageCore

public struct ResolvedDepth: Sendable, Equatable {
  public let depth: Int
  public let requestedDepth: Int?
  public let adjusted: Bool
  public let notice: String?

  public init(depth: Int, requestedDepth: Int?, adjusted: Bool, notice: String?) {
    self.depth = depth
    self.requestedDepth = requestedDepth
    self.adjusted = adjusted
    self.notice = notice
  }
}

public enum ImageEncoders {
  public static func capabilities(for codec: Codec) -> EncoderCapabilities.Capability {
    EncoderCapabilities.capability(for: codec)
  }

  public static func resolveDepth(
    codec: Codec, representation: EncodingRepresentation, options: ConversionOptions,
    inputDepth: Int
  ) -> ResolvedDepth {
    if let depth = options.depth {
      return ResolvedDepth(depth: depth, requestedDepth: depth, adjusted: false, notice: nil)
    }
    if codec == .heic && representation == .gainmap {
      return ResolvedDepth(depth: 8, requestedDepth: inputDepth, adjusted: inputDepth != 8,
        notice: inputDepth == 8 ? nil : "note: HEIC gain maps use an 8-bit SDR base")
    }
    let cap = EncoderCapabilities.capability(for: codec)
    let compatible = cap.bitDepths.filter { depth in
      switch representation {
      case .pq, .hlg:
        return codec == .png ? depth == 16 : depth >= 10
      case .sdr, .gainmap:
        return true
      }
    }
    let candidates = compatible.isEmpty ? cap.bitDepths : compatible
    guard let first = candidates.first else {
      return ResolvedDepth(depth: inputDepth, requestedDepth: inputDepth, adjusted: false, notice: nil)
    }
    if candidates.contains(inputDepth) {
      return ResolvedDepth(depth: inputDepth, requestedDepth: inputDepth, adjusted: false, notice: nil)
    }
    let closest = candidates.dropFirst().reduce(first) { best, candidate in
      let dBest = abs(best - inputDepth)
      let dCand = abs(candidate - inputDepth)
      if dCand < dBest || (dCand == dBest && candidate > best) {
        return candidate
      }
      return best
    }
    let notice =
      "note: \(codec.displayName) does not support \(inputDepth)-bit output; using closest supported depth \(closest)-bit"
    return ResolvedDepth(depth: closest, requestedDepth: inputDepth, adjusted: true, notice: notice)
  }

  public static func defaultDepth(
    codec: Codec, representation: EncodingRepresentation, options: ConversionOptions,
    inputDepth: Int? = nil
  ) -> Int {
    if let depth = options.depth { return depth }
    if let inputDepth {
      return resolveDepth(
        codec: codec, representation: representation, options: options, inputDepth: inputDepth
      ).depth
    }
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
    if options.hasGainMapOptions {
      guard codec == .avif else {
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
      if codec == .heic && depth != 8 { throw Failure("HEIC gain maps require an 8-bit SDR base") }
      guard depth >= 8 else { throw Failure("invalid gain map base depth") }
    }
  }

  public static func encodeAVIF(
    base: PixelImage, alternateHDR: PixelImage?, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata,
    options: ConversionOptions, iccProfile: Data?, headroomStops: Double?,
    sourceYUV: YUVFormat? = nil
  ) throws -> Data {
    try AVIFEncoder.encode(
      base: base, alternateHDR: alternateHDR, representation: representation,
      primaries: primaries, depth: depth, metadata: metadata, options: options,
      iccProfile: iccProfile, headroomStops: headroomStops, sourceYUV: sourceYUV)
  }

  public static func encodeImageIO(
    codec: Codec, image: PixelImage, alternateHDR: PixelImage? = nil, representation: EncodingRepresentation,
    primaries: ColorPrimaries, depth: Int, metadata: SourceMetadata,
    options: ConversionOptions, iccProfile: Data?
  ) throws -> Data {
    try ImageIOEncoder.encode(
      codec: codec, image: image, alternateHDR: alternateHDR, representation: representation, primaries: primaries,
      depth: depth, metadata: metadata, options: options, iccProfile: iccProfile)
  }
}
