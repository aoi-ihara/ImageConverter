import Foundation
import ImageCore
import ImageDecoders
import ImageEncoders
import ImageProcessing
import ImageVerification

public enum ImageConverterEngine {
  public static func describe(
    _ data: Data, maxPixels: Int = 100_000_000
  ) throws -> ImageDescriptor {
    guard !data.isEmpty else { throw Failure("empty input") }
    guard maxPixels > 0 else { throw Failure("invalid pixel budget") }
    return try ImageDecoders.probe(data, maxPixels: maxPixels)
  }

  public static func convert(_ data: Data, options: ConversionOptions) throws -> Data {
    guard !data.isEmpty else { throw Failure("empty input") }
    guard options.maxPixels > 0 else { throw Failure("invalid pixel budget") }
    guard options.threads >= 1 else { throw Failure("threads must be at least 1") }
    let targetCodec = options.format ?? .avif
    let capability = EncoderCapabilities.capability(for: targetCodec)
    guard capability.canEncode else {
      throw Failure(
        targetCodec == .unknown
          ? "unsupported output format"
          : "\(targetCodec.displayName) encoding is not supported (decode only)")
    }

    let input = try ImageDecoders.probe(data, maxPixels: options.maxPixels)
    let inputHDR = input.isHDR
    let desiredHDR: Bool
    switch options.dynamicRange {
    case .preserve:
      desiredHDR = inputHDR
    case .hdr:
      guard inputHDR else {
        throw Failure(
          "--dynamic-range hdr requires an HDR input; SDR input cannot be promoted without an HDR source")
      }
      desiredHDR = true
    case .sdr:
      desiredHDR = false
    }

    let representation: EncodingRepresentation
    if desiredHDR {
      switch options.hdrMode {
      case .gainmap: representation = .gainmap
      case .pq: representation = .pq
      case .hlg: representation = .hlg
      case .auto:
        // Historical default and the most compatible HDR AVIF representation
        // is an SDR base + ISO gain map. Image I/O formats support only direct
        // PQ output in this implementation.
        representation = targetCodec == .avif ? .gainmap : .pq
      }
    } else {
      representation = .sdr
    }

    let primaries = resolvePrimaries(
      options: options, desiredHDR: desiredHDR, representation: representation, input: input)
    let depth = ImageEncoders.defaultDepth(
      codec: targetCodec, representation: representation, options: options)
    try ImageEncoders.validate(
      options: options, codec: targetCodec, descriptor: input,
      representation: representation, depth: depth, primaries: primaries)

    let decoded = try ImageDecoders.decode(data, descriptor: input, maxPixels: options.maxPixels)

    // Select SDR base / HDR alternate in linear working space.
    var base: PixelImage
    var alternateHDR: PixelImage?
    if desiredHDR {
      let hdrPixels: PixelImage
      if let alternate = decoded.alternateHDR {
        hdrPixels = alternate
      } else {
        hdrPixels = decoded.base
      }
      if representation == .gainmap {
        // Direct HDR has no separate SDR base: tone map explicitly and
        // deterministically. Sources with a gain map reuse their decoded SDR
        // base directly without touching its highlights.
        if decoded.alternateHDR != nil, input.gainMap.present {
          base = decoded.base
        } else {
          base = ToneMapper.toneMap(
            hdrPixels, method: options.toneMapping, sourceHeadroomStops: input.headroomStops)
        }
        alternateHDR = hdrPixels
      } else {
        base = hdrPixels
      }
    } else {
      if inputHDR {
        if decoded.alternateHDR != nil, input.gainMap.present {
          // Reuse the SDR base contained in the gain map file.
          base = decoded.base
        } else {
          base = ToneMapper.toneMap(
            decoded.base, method: options.toneMapping, sourceHeadroomStops: input.headroomStops)
        }
      } else {
        base = decoded.base
      }
    }

    // Resolution limits are applied in linear light after orientation-aware
    // dimension calculation.
    let rotated = (5...8).contains(input.metadata.orientation)
    let target = options.limits.dimensions(
      input.width, input.height, rotated: rotated)
    if Int(target.width) != base.width || Int(target.height) != base.height {
      base = try LinearResampler.resize(
        base, width: Int(target.width), height: Int(target.height))
      if let alternate = alternateHDR {
        alternateHDR = try LinearResampler.resize(
          alternate, width: Int(target.width), height: Int(target.height))
      }
    }

    // Preserve the source ICC profile only when colors were not remapped.
    let iccProfile = selectICC(
      options: options, input: input, decoded: decoded,
      desiredHDR: desiredHDR, representation: representation, primaries: primaries)

    let encoded: Data
    if targetCodec == .avif {
      encoded = try ImageEncoders.encodeAVIF(
        base: base, alternateHDR: alternateHDR, representation: representation,
        primaries: primaries, depth: depth, metadata: decoded.metadata, options: options,
        iccProfile: iccProfile, headroomStops: input.headroomStops)
    } else {
      encoded = try ImageEncoders.encodeImageIO(
        codec: targetCodec, image: base, representation: representation,
        primaries: primaries, depth: depth, metadata: decoded.metadata, options: options,
        iccProfile: iccProfile)
    }

    let report = try ImageVerification.verify(
      encoded, mode: options.verify, maxPixels: options.maxPixels, threads: options.threads)
    let out = report.descriptor
    let codecOK = out.codec == targetCodec || (targetCodec == .heic && out.codec == .heif)
    guard codecOK, out.width == base.width, out.height == base.height else {
      throw Failure("output verification failed: codec or dimensions mismatch")
    }
    if desiredHDR {
      if representation == .gainmap {
        guard out.gainMap.present else {
          throw Failure("output verification failed: gain map missing")
        }
      } else {
        guard out.isHDR else {
          throw Failure("output verification failed: HDR signaling missing")
        }
      }
    }
    return encoded
  }

  private static func resolvePrimaries(
    options: ConversionOptions, desiredHDR: Bool, representation: EncodingRepresentation,
    input: ImageDescriptor
  ) -> ColorPrimaries {
    switch options.colorSpace {
    case .srgb: return .srgb
    case .displayP3: return .displayP3
    case .bt2020: return .bt2020
    case .preserve:
      let source = input.color.primaries
      if desiredHDR, representation == .pq || representation == .hlg {
        return .bt2020
      }
      if desiredHDR, representation == .gainmap {
        switch source {
        case .srgb, .displayP3, .bt2020: return source
        default: return .displayP3
        }
      }
      switch source {
      case .srgb, .displayP3, .bt2020: return source
      case .other:
        return input.color.hasICC ? .other : .srgb
      case .unknown:
        return input.color.hasICC ? .other : .srgb
      }
    }
  }

  private static func selectICC(
    options: ConversionOptions, input: ImageDescriptor, decoded: DecodedImage,
    desiredHDR: Bool, representation: EncodingRepresentation, primaries: ColorPrimaries
  ) -> Data? {
    let candidate = input.color.iccProfile ?? decoded.metadata.iccData
    guard let candidate, !candidate.isEmpty else { return nil }
    // HDR outputs carry CICP/gain-map signaling; a source ICC (often an SDR
    // base or PQ profile) would contradict the remapped base/target space.
    if desiredHDR { return nil }
    if primaries == .other {
      return candidate
    }
    guard options.colorSpace == .preserve else { return nil }
    let source = input.color.primaries
    if primaries == source {
      return candidate
    }
    return nil
  }
}
