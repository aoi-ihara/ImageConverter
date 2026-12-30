import Foundation

/// Errors surfaced by every ImageConverter layer. The CLI prints the description
/// to stderr and exits with status 1.
public struct Failure: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
  public let description: String
  public init(_ message: String) { description = message }
  public var errorDescription: String? { description }
}

public enum Codec: String, Codable, Sendable, CaseIterable {
  case avif, heic, heif, png, jpeg, tiff, webp, unknown

  public var displayName: String {
    switch self {
    case .avif: return "AVIF"
    case .heic: return "HEIC"
    case .heif: return "HEIF"
    case .png: return "PNG"
    case .jpeg: return "JPEG"
    case .tiff: return "TIFF"
    case .webp: return "WebP"
    case .unknown: return "unknown"
    }
  }

  public var fileExtension: String {
    switch self {
    case .avif: return "avif"
    case .heic, .heif: return "heic"
    case .png: return "png"
    case .jpeg: return "jpg"
    case .tiff: return "tiff"
    case .webp: return "webp"
    case .unknown: return "bin"
    }
  }

  public static func fromExtension(_ ext: String) -> Codec? {
    switch ext.lowercased() {
    case "avif": return .avif
    case "heic": return .heic
    case "heif": return .heif
    case "png": return .png
    case "jpg", "jpeg": return .jpeg
    case "tif", "tiff": return .tiff
    case "webp": return .webp
    default: return nil
    }
  }
}

public enum TransferFunction: String, Codable, Sendable {
  case sRGB = "srgb"
  case linear = "linear"
  case pq = "pq"
  case hlg = "hlg"
  case bt709 = "bt709"
  case unknown = "unknown"

  public var displayName: String {
    switch self {
    case .sRGB: return "sRGB"
    case .linear: return "Linear"
    case .pq: return "PQ"
    case .hlg: return "HLG"
    case .bt709: return "BT.709"
    case .unknown: return "unknown"
    }
  }

  public var isHDR: Bool { self == .pq || self == .hlg }

  public init(cicp: UInt16?) {
    switch cicp {
    case 1, 6, 14, 15: self = .bt709
    case 13: self = .sRGB
    case 8: self = .linear
    case 16: self = .pq
    case 18: self = .hlg
    default: self = .unknown
    }
  }

  public var cicpCode: UInt16? {
    switch self {
    case .sRGB: return 13
    case .bt709: return 1
    case .linear: return 8
    case .pq: return 16
    case .hlg: return 18
    case .unknown: return nil
    }
  }
}

public enum ColorPrimaries: String, Codable, Sendable {
  case srgb = "srgb"
  case displayP3 = "display-p3"
  case bt2020 = "bt2020"
  case other = "other"
  case unknown = "unknown"

  public var displayName: String {
    switch self {
    case .srgb: return "sRGB"
    case .displayP3: return "Display P3"
    case .bt2020: return "BT.2020"
    case .other: return "other"
    case .unknown: return "unknown"
    }
  }

  public init(cicp: UInt16?) {
    switch cicp {
    case 1: self = .srgb
    case 9: self = .bt2020
    case 12: self = .displayP3
    case nil, 0, 2: self = .unknown
    default: self = .other
    }
  }

  public var cicpCode: UInt16? {
    switch self {
    case .srgb: return 1
    case .bt2020: return 9
    case .displayP3: return 12
    case .other, .unknown: return nil
    }
  }
}

public enum WhitePoint: String, Codable, Sendable {
  case d65 = "D65"
  case d50 = "D50"
  case other = "other"
  case unknown = "unknown"
}

public struct CICP: Codable, Sendable, Equatable {
  public var colorPrimaries: UInt16?
  public var transferCharacteristics: UInt16?
  public var matrixCoefficients: UInt16?

  public init(
    colorPrimaries: UInt16? = nil, transferCharacteristics: UInt16? = nil,
    matrixCoefficients: UInt16? = nil
  ) {
    self.colorPrimaries = colorPrimaries
    self.transferCharacteristics = transferCharacteristics
    self.matrixCoefficients = matrixCoefficients
  }

  public var isEmpty: Bool {
    colorPrimaries == nil && transferCharacteristics == nil && matrixCoefficients == nil
  }
}

public struct ColorSpaceInfo: Sendable, Equatable {
  public var name: String?
  public var primaries: ColorPrimaries
  public var whitePoint: WhitePoint
  public var transfer: TransferFunction
  public var iccProfile: Data?
  public var iccProfileSize: Int
  public var cicp: CICP?

  public init(
    name: String? = nil, primaries: ColorPrimaries = .unknown,
    whitePoint: WhitePoint = .unknown, transfer: TransferFunction = .unknown,
    iccProfile: Data? = nil, iccProfileSize: Int? = nil, cicp: CICP? = nil
  ) {
    self.name = name
    self.primaries = primaries
    self.whitePoint = whitePoint
    self.transfer = transfer
    self.iccProfile = iccProfile
    self.iccProfileSize = iccProfileSize ?? iccProfile?.count ?? 0
    self.cicp = cicp
  }

  public var hasICC: Bool { iccProfileSize > 0 }
}

public enum HDRRepresentation: String, Codable, Sendable {
  case sdr = "sdr"
  case pq = "pq"
  case hlg = "hlg"
  case isoGainMap = "iso-gain-map"
  case appleGainMap = "apple-gain-map"
  case unknown = "unknown"

  public var isGainMap: Bool { self == .isoGainMap || self == .appleGainMap }
}

public enum DynamicRange: String, Codable, Sendable {
  case sdr, hdr, unknown
}

public enum GainMapFormat: String, Codable, Sendable {
  case iso21496_1 = "iso-21496-1"
  case apple = "apple"
}

public struct GainMapInfo: Sendable, Equatable {
  public var present: Bool
  public var format: GainMapFormat?
  public var width: Int?
  public var height: Int?
  public var bitDepth: Int?
  public var headroomStops: Double?
  public var baseHeadroomStops: Double?
  public var alternateTransfer: TransferFunction?
  public var alternatePrimaries: ColorPrimaries?
  public var alternateCICP: CICP?

  public init(
    present: Bool = false, format: GainMapFormat? = nil, width: Int? = nil,
    height: Int? = nil, bitDepth: Int? = nil, headroomStops: Double? = nil,
    baseHeadroomStops: Double? = nil, alternateTransfer: TransferFunction? = nil,
    alternatePrimaries: ColorPrimaries? = nil, alternateCICP: CICP? = nil
  ) {
    self.present = present
    self.format = format
    self.width = width
    self.height = height
    self.bitDepth = bitDepth
    self.headroomStops = headroomStops
    self.baseHeadroomStops = baseHeadroomStops
    self.alternateTransfer = alternateTransfer
    self.alternatePrimaries = alternatePrimaries
    self.alternateCICP = alternateCICP
  }
}

public enum MetadataPolicy: String, Codable, Sendable, CaseIterable {
  case preserve, web, none
}

public struct MetadataInfo: Sendable, Equatable {
  public var orientation: Int
  public var hasEXIF: Bool
  public var hasXMP: Bool
  public var hasGPS: Bool
  public var hasCameraInfo: Bool
  public var hasDateTime: Bool
  public var hasMakerNote: Bool
  public var hasThumbnail: Bool
  public var hasSerialNumber: Bool

  public init(
    orientation: Int = 1, hasEXIF: Bool = false, hasXMP: Bool = false,
    hasGPS: Bool = false, hasCameraInfo: Bool = false, hasDateTime: Bool = false,
    hasMakerNote: Bool = false, hasThumbnail: Bool = false, hasSerialNumber: Bool = false
  ) {
    self.orientation = orientation
    self.hasEXIF = hasEXIF
    self.hasXMP = hasXMP
    self.hasGPS = hasGPS
    self.hasCameraInfo = hasCameraInfo
    self.hasDateTime = hasDateTime
    self.hasMakerNote = hasMakerNote
    self.hasThumbnail = hasThumbnail
    self.hasSerialNumber = hasSerialNumber
  }

  public static let empty = MetadataInfo()
}

public struct ImageDescriptor: Sendable, Equatable {
  public var schemaVersion: Int = 1
  public var codec: Codec
  public var width: Int
  public var height: Int
  public var displayWidth: Int
  public var displayHeight: Int
  public var bitDepth: Int
  public var alpha: Bool
  public var color: ColorSpaceInfo
  public var dynamicRange: DynamicRange
  public var hdrRepresentation: HDRRepresentation
  /// Linear luminance multiplier relative to SDR reference white (203 nits for PQ).
  public var headroom: Double?
  /// Headroom in stops (log2 of the linear multiplier).
  public var headroomStops: Double?
  public var gainMap: GainMapInfo
  public var metadata: MetadataInfo
  public var frameCount: Int
  public var fileSize: Int?
  public var yuvFormat: YUVFormat?

  public init(
    schemaVersion: Int = 1, codec: Codec, width: Int, height: Int, displayWidth: Int? = nil,
    displayHeight: Int? = nil, bitDepth: Int, alpha: Bool, color: ColorSpaceInfo,
    dynamicRange: DynamicRange, hdrRepresentation: HDRRepresentation, headroom: Double? = nil,
    headroomStops: Double? = nil, gainMap: GainMapInfo = GainMapInfo(),
    metadata: MetadataInfo = .empty, frameCount: Int = 1, fileSize: Int? = nil,
    yuvFormat: YUVFormat? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.codec = codec
    self.width = width
    self.height = height
    self.displayWidth = displayWidth ?? width
    self.displayHeight = displayHeight ?? height
    self.bitDepth = bitDepth
    self.alpha = alpha
    self.color = color
    self.dynamicRange = dynamicRange
    self.hdrRepresentation = hdrRepresentation
    self.headroom = headroom
    self.headroomStops = headroomStops
    self.gainMap = gainMap
    self.metadata = metadata
    self.frameCount = frameCount
    self.fileSize = fileSize
    self.yuvFormat = yuvFormat
  }

  public var isHDR: Bool { dynamicRange == .hdr }
  public var orientation: Int { metadata.orientation }
}

public enum YUVFormat: String, Codable, Sendable {
  case yuv400 = "400"
  case yuv420 = "420"
  case yuv422 = "422"
  case yuv444 = "444"
}

public struct ResolutionLimits: Sendable, Equatable, Codable {
  public var megapixels: Decimal?
  public var width: Int?
  public var height: Int?
  public var longEdge: Int?

  public init(
    megapixels: Decimal? = nil, width: Int? = nil, height: Int? = nil, longEdge: Int? = nil
  ) {
    self.megapixels = megapixels
    self.width = width
    self.height = height
    self.longEdge = longEdge
  }

  public var isUnrestricted: Bool {
    megapixels == nil && width == nil && height == nil && longEdge == nil
  }

  /// Search by the longer side. Rounding both sides of a continuous MP scale
  /// independently can exceed the budget or waste a whole pixel.
  public func dimensions(_ w: Int, _ h: Int, rotated: Bool) -> (width: UInt32, height: UInt32) {
    let landscape = w >= h
    let major = max(w, h), minor = min(w, h)
    let maxW = rotated ? height : width
    let maxH = rotated ? width : height
    let majorLimit = (landscape ? maxW : maxH) ?? major
    let minorLimit = (landscape ? maxH : maxW) ?? minor
    let budget = megapixels.map { $0 * 1_000_000 }
    func shortSide(_ length: Int) -> Int {
      max(1, (length * minor + major / 2) / major)
    }
    let scaledMajor = max(1, min(minor, minorLimit) * major / minor)
    var high = min(major, majorLimit, longEdge ?? major, scaledMajor)
    var low = high
    if let budget, budget < Decimal(high * shortSide(high)) {
      low = 1
      while low < high {
        let length = (low + high + 1) / 2
        if Decimal(length * shortSide(length)) <= budget {
          low = length
        } else {
          high = length - 1
        }
      }
    }
    let a = UInt32(low), b = UInt32(shortSide(low))
    return landscape ? (a, b) : (b, a)
  }
}

public enum DynamicRangeMode: String, Codable, Sendable, CaseIterable {
  case preserve, hdr, sdr
}

public enum HDRModeOption: String, Codable, Sendable, CaseIterable {
  case auto, pq, hlg, gainmap
}

public enum ColorSpaceOption: String, Codable, Sendable, CaseIterable {
  case preserve, srgb, displayP3 = "display-p3", bt2020
}

public enum ToneMappingMethod: String, Codable, Sendable, CaseIterable {
  case referenceWhite = "reference-white"
  case reinhard
  case hable
}

public enum VerificationMode: String, Codable, Sendable, CaseIterable {
  case header, full
}

public struct ConversionOptions: Sendable, Equatable {
  public static let defaultQuality: Int = 75

  public var format: Codec?
  public var dynamicRange: DynamicRangeMode = .preserve
  public var hdrMode: HDRModeOption = .auto
  public var colorSpace: ColorSpaceOption = .preserve
  public var toneMapping: ToneMappingMethod = .referenceWhite
  public var metadata: MetadataPolicy = .preserve
  public var limits = ResolutionLimits()
  public var quality: Double?
  public var speed: Int?
  public var depth: Int?
  public var yuv: YUVFormat?
  public var lossless: Bool?
  public var gainQuality: Double?
  public var gainDepth: Int?
  public var gainYUV: YUVFormat?
  public var gainScale: Int?
  public var verify: VerificationMode = .header
  public var threads: Int = 1
  public var maxPixels: Int = 100_000_000
  public var overwrite: Bool = false

  public init() {}

  /// True when any option affecting decoding, encoding parameters, color/HDR
  /// signaling, resolution, or metadata policy has been explicitly changed from
  /// its default. Execution/I/O flags (`format`, `verify`, `threads`,
  /// `maxPixels`, `overwrite`) are excluded.
  public var hasConversionOptions: Bool {
    dynamicRange != .preserve
      || hdrMode != .auto
      || colorSpace != .preserve
      || toneMapping != .referenceWhite
      || metadata != .preserve
      || !limits.isUnrestricted
      || quality != nil
      || speed != nil
      || depth != nil
      || yuv != nil
      || lossless != nil
      || hasGainMapOptions
  }

  public var hasGainMapOptions: Bool {
    gainQuality != nil || gainDepth != nil || gainYUV != nil || gainScale != nil
  }

  /// Stable key persisted in the resume receipt. It deliberately excludes the
  /// batch scheduling fields (threads/jobs) because output is independent of them.
  public var receiptKey: String {
    let mp = limits.megapixels.map { NSDecimalNumber(decimal: $0).stringValue } ?? "-"
    let limitsPart =
      limits.isUnrestricted
      ? ""
      : ", limits: w=\(limits.width.map { String($0) } ?? "-") h=\(limits.height.map { String($0) } ?? "-") l=\(limits.longEdge.map { String($0) } ?? "-") mp=\(mp)"
    let fields = [
      "format=\(format?.rawValue ?? "-")",
      "dr=\(dynamicRange.rawValue)",
      "hdr=\(hdrMode.rawValue)",
      "cs=\(colorSpace.rawValue)",
      "tm=\(toneMapping.rawValue)",
      "meta=\(metadata.rawValue)",
      "q=\(quality.map { String($0) } ?? "-")",
      "speed=\(speed.map { String($0) } ?? "-")",
      "depth=\(depth.map { String($0) } ?? "-")",
      "yuv=\(yuv?.rawValue ?? "444")",
      "lossless=\(lossless.map { String($0) } ?? "-")",
      "gq=\(gainQuality.map { String($0) } ?? "-")",
      "gd=\(gainDepth.map { String($0) } ?? "-")",
      "gyuv=\(gainYUV?.rawValue ?? "-")",
      "gs=\(gainScale.map { String($0) } ?? "-")",
      "verify=\(verify.rawValue)",
    ].joined(separator: ",")
    // Bump the prefix whenever pixel processing, color conversion, tone
    // mapping, metadata filtering or verification semantics change so stale
    // resumed outputs cannot silently pass the receipt check.
    return "v9/\(fields)\(limitsPart)"
  }
}

public struct HDRSettings: Sendable, Equatable {
  public var speed: Int32
  public var quality: Int32
  public var gainQuality: Int32
  public var depth: UInt32
  public var gainDepth: UInt32
  public var scale: UInt32
  public var yuv: String
  public var gainYUV: String
  public var threads: Int32
  public var lossless: Bool
  public var full: Bool

  public init(
    speed: Int32 = 5, quality: Int32 = Int32(ConversionOptions.defaultQuality),
    gainQuality: Int32 = 80, depth: UInt32 = 10,
    gainDepth: UInt32 = 10, scale: UInt32 = 2, yuv: String = "444", gainYUV: String = "444",
    threads: Int32 = 1, lossless: Bool = false, full: Bool = false
  ) {
    self.speed = speed
    self.quality = quality
    self.gainQuality = gainQuality
    self.depth = depth
    self.gainDepth = gainDepth
    self.scale = scale
    self.yuv = yuv
    self.gainYUV = gainYUV
    self.threads = threads
    self.lossless = lossless
    self.full = full
  }
}
