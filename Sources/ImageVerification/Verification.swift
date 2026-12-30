import Foundation
import ImageCore
import ImageDecoders

public enum ExpectedICC: Sendable, Equatable {
  case none
  case matching
  case matchingOrCICP
  case exact(Data)
}

/// Complete description of the output the caller requested. Header
/// verification checks every container/metadata/spec field that can be
/// validated without decoding pixels; full verification additionally decodes
/// the stored pixels and any HDR/gain-map rendition.
public struct ExpectedOutputSpec: Sendable, Equatable {
  public var codec: Codec
  public var width: Int
  public var height: Int
  public var orientation: Int
  public var displayWidth: Int
  public var displayHeight: Int
  public var bitDepth: Int
  public var alpha: Bool
  public var dynamicRange: DynamicRange
  public var hdrRepresentation: HDRRepresentation
  public var primaries: ColorPrimaries
  public var transfer: TransferFunction
  public var whitePoint: WhitePoint
  public var icc: ExpectedICC
  public var cicp: CICP?
  public var expectGainMap: Bool
  public var gainMapDepth: Int? = nil
  public var gainMapScale: Int? = nil
  public var sourceHDRPeak: Float? = nil
  public var metadataPolicy: MetadataPolicy
  public var inputMetadata: MetadataInfo

  public init(
    codec: Codec, width: Int, height: Int, orientation: Int, displayWidth: Int,
    displayHeight: Int, bitDepth: Int, alpha: Bool, dynamicRange: DynamicRange,
    hdrRepresentation: HDRRepresentation, primaries: ColorPrimaries,
    transfer: TransferFunction, whitePoint: WhitePoint, icc: ExpectedICC,
    cicp: CICP? = nil, expectGainMap: Bool, metadataPolicy: MetadataPolicy,
    inputMetadata: MetadataInfo
  ) {
    self.codec = codec
    self.width = width
    self.height = height
    self.orientation = orientation
    self.displayWidth = displayWidth
    self.displayHeight = displayHeight
    self.bitDepth = bitDepth
    self.alpha = alpha
    self.dynamicRange = dynamicRange
    self.hdrRepresentation = hdrRepresentation
    self.primaries = primaries
    self.transfer = transfer
    self.whitePoint = whitePoint
    self.icc = icc
    self.cicp = cicp
    self.expectGainMap = expectGainMap
    self.metadataPolicy = metadataPolicy
    self.inputMetadata = inputMetadata
  }
}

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
    _ data: Data, mode: VerificationMode = .header, expected: ExpectedOutputSpec? = nil,
    maxPixels: Int = 100_000_000, threads: Int = 1
  ) throws -> VerificationReport {
    guard !data.isEmpty else { throw Failure("empty output") }
    let (descriptor, decodeContext) = try ImageDecoders.prepare(
      data, maxPixels: maxPixels)
    guard descriptor.codec != .unknown else { throw Failure("unrecognized output format") }
    try validateOrientationAndDimensions(descriptor)
    try validateColorConsistency(descriptor)
    try validateGainMapHeader(descriptor)
    if let expected {
      try validateExpected(descriptor, expected)
    }
    if mode == .header {
      return VerificationReport(descriptor: descriptor, mode: .header, fullDecodePassed: false)
    }

    let decoded = try ImageDecoders.decode(
      data, descriptor: descriptor, maxPixels: maxPixels, context: decodeContext)
    try validatePixels(decoded.base)
    if let alternate = decoded.alternateHDR {
      try validatePixels(alternate)
      guard alternate.width == decoded.base.width, alternate.height == decoded.base.height else {
        throw Failure("gain map alternate dimensions mismatch")
      }
      guard alternate.hasAlpha == decoded.base.hasAlpha else {
        throw Failure("gain map alternate alpha channel mismatch")
      }
    }
    if descriptor.gainMap.present {
      guard decoded.alternateHDR != nil else {
        throw Failure("gain map declared but no HDR rendition could be decoded")
      }
    } else if decoded.alternateHDR != nil {
      throw Failure("unexpected HDR alternate rendition without gain map")
    }
    if let sourcePeak = expected?.sourceHDRPeak, sourcePeak > 1.5 {
      // Allow quantization and chroma losses, but catch an HDR-tagged
      // rendition whose meaningful highlights have all collapsed to SDR.
      let peak = (decoded.alternateHDR ?? decoded.base).peakChannel
      guard peak > 1.05 else { throw Failure("HDR highlights lost during encoding") }
    }
    if descriptor.dynamicRange == .sdr {
      let peak = decoded.base.peakChannel
      // Lossy codecs can ring slightly above SDR white around saturated
      // edges after chroma subsampling. This tolerance still rejects real
      // HDR signal residue, which is far brighter than 1.5x SDR white.
      let tolerance: Float = descriptor.codec == .png ? 1.02 : 1.5
      guard peak.isFinite, peak <= tolerance else {
        throw Failure(
          "SDR output contains out-of-range HDR pixel values (peak \(peak), tolerance \(tolerance))")
      }
    }
    return VerificationReport(
      descriptor: decoded.descriptor, mode: .full, fullDecodePassed: true)
  }

  private static func validateOrientationAndDimensions(_ d: ImageDescriptor) throws {
    guard (1...8).contains(d.metadata.orientation) else {
      throw Failure("invalid display orientation \(d.metadata.orientation)")
    }
    let rotated = (5...8).contains(d.metadata.orientation)
    let expectedW = rotated ? d.height : d.width
    let expectedH = rotated ? d.width : d.height
    guard d.displayWidth == expectedW, d.displayHeight == expectedH else {
      throw Failure("display dimensions do not match raster dimensions and orientation")
    }
  }

  private static func validateColorConsistency(_ d: ImageDescriptor) throws {
    let color = d.color
    if color.hasICC {
      guard let icc = color.iccProfile, !icc.isEmpty else {
        throw Failure("ICC size reported but profile data missing")
      }
      let analysis = ICCProfile.analyze(icc)
      guard analysis.isValid, analysis.isRGB else {
        throw Failure("output contains an invalid or non-RGB ICC profile")
      }
      if analysis.isClassifiable {
        guard analysis.primaries == color.primaries, analysis.transfer == color.transfer,
          analysis.whitePoint == color.whitePoint
        else {
          throw Failure(
            "output ICC profile disagrees with declared primaries/transfer/white point")
        }
        if let cicp = color.cicp {
          if cicp.hasColorPrimaries {
            let p = ColorPrimaries(cicp: cicp.colorPrimaries)
            guard p == analysis.primaries else {
              throw Failure("output ICC primaries conflict with CICP")
            }
          }
          if cicp.hasTransferCharacteristics {
            let t = TransferFunction(cicp: cicp.transferCharacteristics)
            guard t == analysis.transfer else {
              throw Failure("output ICC transfer conflicts with CICP")
            }
          }
        }
      } else {
        // Custom profile: the probe must not pretend it is a standard space.
        guard color.primaries == .other, color.transfer == .unknown,
          color.whitePoint == .unknown
        else {
          throw Failure("custom ICC profile was mislabeled as a standard color space")
        }
      }
    } else {
      if let cicp = color.cicp,
        cicp.hasColorPrimaries, cicp.hasTransferCharacteristics
      {
        guard ColorPrimaries(cicp: cicp.colorPrimaries) == color.primaries,
          TransferFunction(cicp: cicp.transferCharacteristics) == color.transfer
        else {
          throw Failure("output CICP disagrees with declared color space")
        }
      }
      guard color.primaries != .unknown, color.primaries != .other,
        color.transfer != .unknown
      else {
        throw Failure("output has no verifiable color space or usable ICC profile")
      }
    }
    if color.primaries == .srgb || color.primaries == .displayP3
      || color.primaries == .bt2020
    {
      guard color.whitePoint == .d65 else {
        throw Failure("standard output primaries require D65 white point")
      }
    }
  }

  private static func validateGainMapHeader(_ d: ImageDescriptor) throws {
    guard d.gainMap.present else { return }
    guard let format = d.gainMap.format, format == .iso21496_1 || format == .apple else {
      throw Failure("unsupported or missing gain map format")
    }
    guard let w = d.gainMap.width, let h = d.gainMap.height, w > 0, h > 0,
      w <= d.width, h <= d.height
    else { throw Failure("invalid gain map dimensions") }
    guard let depth = d.gainMap.bitDepth, [8, 10, 12].contains(depth) else {
      throw Failure("invalid gain map bit depth")
    }
    let base = d.gainMap.baseHeadroomStops ?? 0
    guard let stops = d.gainMap.headroomStops, stops.isFinite, base.isFinite,
      base >= 0, stops >= 0, max(base, stops) > 0, min(base, stops) == 0
    else { throw Failure("invalid gain map rendition headrooms") }
    // Image I/O can return extended linear RGB for an Apple HDR rendition.
    if d.codec == .avif {
      guard let transfer = d.gainMap.alternateTransfer, transfer != .unknown,
        let primaries = d.gainMap.alternatePrimaries,
        [.srgb, .displayP3, .bt2020].contains(primaries),
        d.color.transfer.isHDR == (base > 0), transfer.isHDR == (stops > 0)
      else { throw Failure("gain map color signaling disagrees with rendition headrooms") }
    }
  }

  private static func validateExpected(
    _ d: ImageDescriptor, _ e: ExpectedOutputSpec
  ) throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
      if !condition() { throw Failure("output verification failed: \(message)") }
    }
    try require(d.codec == e.codec, "codec is \(d.codec.rawValue), expected \(e.codec.rawValue)")
    try require(d.width == e.width && d.height == e.height, "raster dimensions mismatch")
    try require(
      d.metadata.orientation == e.orientation, "orientation mismatch")
    try require(
      d.displayWidth == e.displayWidth && d.displayHeight == e.displayHeight,
      "display dimensions mismatch")
    try require(d.bitDepth == e.bitDepth, "bit depth is \(d.bitDepth), expected \(e.bitDepth)")
    try require(
      d.alpha == e.alpha, "alpha channel presence is \(d.alpha), expected \(e.alpha)")
    try require(d.dynamicRange == e.dynamicRange, "dynamic range mismatch")
    try require(d.hdrRepresentation == e.hdrRepresentation, "HDR representation is \(d.hdrRepresentation.rawValue), expected \(e.hdrRepresentation.rawValue)")
    try require(d.color.primaries == e.primaries, "primaries mismatch")
    try require(d.color.transfer == e.transfer, "transfer mismatch")
    try require(d.color.whitePoint == e.whitePoint, "white point mismatch")

    switch e.icc {
    case .none:
      try require(!d.color.hasICC, "unexpected ICC profile")
    case .matchingOrCICP where !d.color.hasICC:
      // Image I/O can encode a standard space as nclx or PNG cICP alone.
      // A color space synthesized by a decoder is insufficient evidence.
      guard let signal = d.color.cicp,
        signal.colorPrimaries == e.primaries.cicpCode,
        signal.transferCharacteristics == e.transfer.cicpCode,
        signal.colorPrimaries != nil, signal.transferCharacteristics != nil
      else { throw Failure("output verification failed: missing ICC or matching CICP") }
    case .matching, .matchingOrCICP:
      guard let got = d.color.iccProfile, !got.isEmpty else {
        throw Failure("output verification failed: missing canonical ICC profile")
      }
      try require(
        ICCProfile.matches(got, primaries: e.primaries, transfer: e.transfer, whitePoint: e.whitePoint),
        "ICC profile does not match output color space")
    case .exact(let want):
      guard let got = d.color.iccProfile, !got.isEmpty else {
        throw Failure("output verification failed: missing custom ICC profile")
      }
      try require(got == want, "custom ICC profile payload changed")
    }

    if let want = e.cicp {
      guard let got = d.color.cicp else {
        throw Failure("output verification failed: missing CICP")
      }
      try require(got.colorPrimaries == want.colorPrimaries, "CICP primaries mismatch")
      try require(
        got.transferCharacteristics == want.transferCharacteristics, "CICP transfer mismatch")
      if let wantMatrix = want.matrixCoefficients {
        try require(got.matrixCoefficients == wantMatrix, "CICP matrix mismatch")
      }
    }

    if e.expectGainMap {
      try require(d.gainMap.present, "gain map missing")
      try require(d.gainMap.format == .iso21496_1, "gain map is not ISO 21496-1")
      guard let stops = d.gainMap.headroomStops else {
        throw Failure("output verification failed: gain map headroom missing")
      }
      if let depth = e.gainMapDepth {
        try require(d.gainMap.bitDepth == depth, "gain map depth mismatch")
      }
      if let scale = e.gainMapScale {
        guard scale > 0 else { throw Failure("invalid expected gain map scale") }
        try require(d.gainMap.width == max(1, d.width / scale)
          && d.gainMap.height == max(1, d.height / scale), "gain map resolution mismatch")
      }
      try require((d.gainMap.baseHeadroomStops ?? 0) == 0, "expected an SDR gain map base")
      try require(stops.isFinite && stops > 0, "invalid gain map headroom")
      if d.codec == .avif {
        try require(d.gainMap.alternateTransfer == .pq, "gain map alternate transfer mismatch")
        try require(d.gainMap.alternatePrimaries == .bt2020, "gain map alternate primaries mismatch")
      }
    } else {
      try require(!d.gainMap.present, "unexpected gain map")
      if e.dynamicRange == .hdr, e.hdrRepresentation == .pq || e.hdrRepresentation == .hlg {
        // Direct HDR must carry recognizable HDR transfer/primaries; headroom
        // may come from content metadata or pixel decode. Probes fill it when
        // the container exposes it, so only reject contradictory values.
        if let stops = d.headroomStops {
          try require(stops.isFinite && stops > 0, "invalid direct HDR headroom")
        }
      }
    }

    switch e.metadataPolicy {
    case .none:
      try require(!d.metadata.hasGPS, "GPS metadata survived metadata=none")
      try require(!d.metadata.hasXMP, "XMP metadata survived metadata=none")
      try require(!d.metadata.hasDateTime, "date/time metadata survived metadata=none")
      try require(!d.metadata.hasMakerNote, "MakerNote metadata survived metadata=none")
      try require(!d.metadata.hasThumbnail, "thumbnail metadata survived metadata=none")
      try require(!d.metadata.hasSerialNumber, "serial/owner metadata survived metadata=none")
      try require(!d.metadata.hasCameraInfo, "camera metadata survived metadata=none")
    case .web:
      try require(!d.metadata.hasGPS, "GPS metadata survived metadata=web")
      // Open XMP namespaces/nested structures are dropped wholesale for web.
      try require(!d.metadata.hasXMP, "XMP metadata survived metadata=web")
      try require(!d.metadata.hasDateTime, "date/time metadata survived metadata=web")
      try require(!d.metadata.hasMakerNote, "MakerNote metadata survived metadata=web")
      try require(!d.metadata.hasThumbnail, "thumbnail metadata survived metadata=web")
      try require(!d.metadata.hasSerialNumber, "serial/owner metadata survived metadata=web")
    case .preserve:
      if e.inputMetadata.hasGPS {
        try require(d.metadata.hasGPS, "GPS metadata was not preserved")
      }
      if e.inputMetadata.hasDateTime {
        try require(d.metadata.hasDateTime, "date/time metadata was not preserved")
      }
      if e.inputMetadata.hasSerialNumber {
        try require(d.metadata.hasSerialNumber, "serial/owner metadata was not preserved")
      }
    }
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
