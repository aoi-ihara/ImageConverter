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

    // End the input pixel and Image I/O object lifetimes before the optional
    // full decode of the output, including in unoptimized builds.
    let (encoded, expected) = try autoreleasepool {
      try encode(data, targetCodec: targetCodec, options: options)
    }
    _ = try ImageVerification.verify(
      encoded, mode: options.verify, expected: expected, maxPixels: options.maxPixels,
      threads: options.threads)
    return encoded
  }

  private static func encode(
    _ data: Data, targetCodec: Codec, options: ConversionOptions
  ) throws -> (Data, ExpectedOutputSpec) {
    let (input, decodeContext) = try ImageDecoders.prepare(data, maxPixels: options.maxPixels)
    try validateInputColor(input)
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

    let primaries = try resolvePrimaries(
      options: options, desiredHDR: desiredHDR, representation: representation, input: input)
    let depth = ImageEncoders.defaultDepth(
      codec: targetCodec, representation: representation, options: options)
    try ImageEncoders.validate(
      options: options, codec: targetCodec, descriptor: input,
      representation: representation, depth: depth, primaries: primaries)

    let outputICC = try selectICC(
      options: options, input: input, desiredHDR: desiredHDR,
      representation: representation, primaries: primaries)

    let decoded = try ImageDecoders.decode(
      data, descriptor: input, maxPixels: options.maxPixels, context: decodeContext)

    var base: PixelImage
    var alternateHDR: PixelImage?
    // Both decoders normalize gain maps to an SDR base and an HDR rendition,
    // including inverse maps whose stored primary image is HDR.
    if input.gainMap.present && decoded.alternateHDR == nil {
      throw Failure("gain map did not yield both SDR and HDR renditions")
    }
    if desiredHDR && representation != .gainmap {
      base = decoded.alternateHDR ?? decoded.base
    } else {
      if inputHDR && !input.gainMap.present {
        base = ToneMapper.toneMap(
          decoded.base, method: options.toneMapping, sourceHeadroomStops: input.headroomStops)
      } else {
        base = decoded.base
      }
      if representation == .gainmap {
        alternateHDR = decoded.alternateHDR ?? decoded.base
      }
    }

    // Resolution limits are applied in linear light after orientation-aware
    // dimension calculation.
    let orientation = decoded.metadata.orientation
    let rotated = (5...8).contains(orientation)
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

    // libavif omits alpha when every sample rounds to opaque at the output
    // depth. RGB input is first rounded to 16 bits, then scaled to that depth.
    let opaqueThreshold: Float
    if targetCodec == .avif {
      let maxCode = (1 << depth) - 1
      let minOpaque16 = 65535 - 32767 / maxCode
      opaqueThreshold = (Float(minOpaque16) - 0.5) / 65535
    } else {
      opaqueThreshold = 1 - 0.5 / 65535
    }
    func allOpaque(_ image: PixelImage) -> Bool {
      guard image.hasAlpha else { return true }
      let count = image.width * image.height
      for i in 0..<count where image.rgba[i * 4 + 3] < opaqueThreshold { return false }
      return true
    }
    let dropAlpha = allOpaque(base) && (alternateHDR.map(allOpaque) ?? true)
    if dropAlpha {
      base.hasAlpha = false
      alternateHDR?.hasAlpha = false
    }
    let finalAlpha = targetCodec == .jpeg ? false : base.hasAlpha
    let encoded: Data
    if targetCodec == .avif {
      encoded = try ImageEncoders.encodeAVIF(
        base: base, alternateHDR: alternateHDR, representation: representation,
        primaries: primaries, depth: depth, metadata: decoded.metadata, options: options,
        iccProfile: outputICC.data, headroomStops: input.headroomStops)
    } else {
      encoded = try ImageEncoders.encodeImageIO(
        codec: targetCodec, image: base, representation: representation,
        primaries: primaries, depth: depth, metadata: decoded.metadata, options: options,
        iccProfile: outputICC.data)
    }

    let outputTransfer: TransferFunction
    let outputWhite: WhitePoint
    if primaries == .other {
      outputTransfer = .unknown
      outputWhite = .unknown
    } else {
      switch representation {
      case .pq: outputTransfer = .pq
      case .hlg: outputTransfer = .hlg
      case .sdr, .gainmap: outputTransfer = .sRGB
      }
      outputWhite = .d65
    }
    let displayWidth = rotated ? base.height : base.width
    let displayHeight = rotated ? base.width : base.height
    let hdrRepresentation: HDRRepresentation
    switch representation {
    case .sdr: hdrRepresentation = .sdr
    case .pq: hdrRepresentation = .pq
    case .hlg: hdrRepresentation = .hlg
    case .gainmap: hdrRepresentation = .isoGainMap
    }
    var expectedCICP: CICP?
    if targetCodec == .avif {
      switch representation {
      case .pq:
        expectedCICP = CICP(colorPrimaries: 9, transferCharacteristics: 16, matrixCoefficients: 9)
      case .hlg:
        expectedCICP = CICP(colorPrimaries: 9, transferCharacteristics: 18, matrixCoefficients: 9)
      case .gainmap:
        expectedCICP = CICP(
          colorPrimaries: primaries.cicpCode ?? 1, transferCharacteristics: 13,
          matrixCoefficients: 1)
      case .sdr:
        expectedCICP =
          primaries == .other
          ? CICP(colorPrimaries: 2, transferCharacteristics: 2, matrixCoefficients: 1)
          : CICP(
            colorPrimaries: primaries.cicpCode ?? 2, transferCharacteristics: 13,
            matrixCoefficients: 1)
      }
    }
    var expected = ExpectedOutputSpec(
      codec: targetCodec, width: base.width, height: base.height, orientation: orientation,
      displayWidth: displayWidth, displayHeight: displayHeight, bitDepth: depth,
      alpha: finalAlpha, dynamicRange: desiredHDR ? .hdr : .sdr,
      hdrRepresentation: hdrRepresentation, primaries: primaries, transfer: outputTransfer,
      whitePoint: outputWhite, icc: outputICC.expected, cicp: expectedCICP,
      expectGainMap: desiredHDR && representation == .gainmap,
      metadataPolicy: options.metadata, inputMetadata: input.metadata)
    if (targetCodec == .heic || targetCodec == .png) && expected.icc == .matching {
      expected.icc = .matchingOrCICP
    }
    if representation == .gainmap {
      expected.gainMapDepth = options.gainDepth ?? 10
      expected.gainMapScale = options.gainScale ?? 2
    }
    if desiredHDR && options.verify == .full {
      expected.sourceHDRPeak = (alternateHDR ?? base).peakChannel
    }
    return (encoded, expected)
  }

  private static func validateInputColor(_ input: ImageDescriptor) throws {
    let color = input.color
    if color.hasICC {
      guard let icc = color.iccProfile, !icc.isEmpty else {
        throw Failure("input ICC profile data is missing")
      }
      let analysis = ICCProfile.analyze(icc)
      guard analysis.isValid, analysis.isRGB else {
        throw Failure("input has an invalid or non-RGB ICC profile")
      }
      if !analysis.isClassifiable, color.primaries != .other {
        throw Failure("unclassified custom ICC profile was mislabeled")
      }
      return
    }
    guard color.primaries == .srgb || color.primaries == .displayP3
      || color.primaries == .bt2020,
      color.transfer == .sRGB || color.transfer == .bt709 || color.transfer == .linear
        || color.transfer == .pq || color.transfer == .hlg
    else {
      throw Failure(
        "input has no valid ICC profile or recognized CICP/container color space; refusing to assume sRGB")
    }
  }

  private static func resolvePrimaries(
    options: ConversionOptions, desiredHDR: Bool, representation: EncodingRepresentation,
    input: ImageDescriptor
  ) throws -> ColorPrimaries {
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
        case .other:
          throw Failure(
            "custom ICC input cannot be preserved with gain map output; use --color-space srgb|display-p3|bt2020")
        case .unknown:
          throw Failure("input color primaries are unknown")
        }
      }
      switch source {
      case .srgb, .displayP3, .bt2020: return source
      case .other: return .other
      case .unknown: throw Failure("input color space is unknown; specify --color-space")
      }
    }
  }

  private struct SelectedICC {
    var data: Data?
    var expected: ExpectedICC
  }

  private static func selectICC(
    options: ConversionOptions, input: ImageDescriptor, desiredHDR: Bool,
    representation: EncodingRepresentation, primaries: ColorPrimaries
  ) throws -> SelectedICC {
    if primaries == .other {
      guard representation == .sdr, !desiredHDR else {
        throw Failure("custom ICC output is only supported for SDR output")
      }
      guard let candidate = input.color.iccProfile, !candidate.isEmpty,
        input.color.primaries == .other
      else {
        throw Failure("custom output profile requires a validated custom input ICC")
      }
      return SelectedICC(data: candidate, expected: .exact(candidate))
    }
    if representation == .gainmap {
      // libavif's gain-map reconstruction does not accept an embedded base
      // ICC (avifImageApplyGainMap returns NOT_IMPLEMENTED), and CICP already
      // fully describes the SDR base and PQ/BT.2020 alternate. Never carry a
      // source profile into the gain-map container.
      return SelectedICC(data: nil, expected: .none)
    }
    let transfer: TransferFunction
    switch representation {
    case .pq: transfer = .pq
    case .hlg: transfer = .hlg
    case .sdr, .gainmap: transfer = .sRGB
    }
    guard let canonical = ICCProfile.canonicalData(primaries: primaries, transfer: transfer),
      !canonical.isEmpty
    else {
      throw Failure(
        "cannot generate canonical ICC profile for \(primaries.rawValue)/\(transfer.rawValue)")
    }
    // Never blindly reuse the input ICC: every output gets a profile that
    // describes the actual primaries/transfer used to encode its pixels.
    return SelectedICC(data: canonical, expected: .matching)
  }
}
