import CoreGraphics
import Foundation

/// Result of inspecting an embedded ICC profile. Unknown or custom profiles
/// keep `primaries`/`transfer`/`whitePoint` explicit instead of guessing sRGB.
public struct ICCProfileAnalysis: Sendable, Equatable {
  public var isValid: Bool
  public var dataColorSpace: String?
  public var descriptionText: String?
  public var primaries: ColorPrimaries
  public var whitePoint: WhitePoint
  public var transfer: TransferFunction

  public init(
    isValid: Bool = false, dataColorSpace: String? = nil, descriptionText: String? = nil,
    primaries: ColorPrimaries = .unknown, whitePoint: WhitePoint = .unknown,
    transfer: TransferFunction = .unknown
  ) {
    self.isValid = isValid
    self.dataColorSpace = dataColorSpace
    self.descriptionText = descriptionText
    self.primaries = primaries
    self.whitePoint = whitePoint
    self.transfer = transfer
  }

  public var isRGB: Bool { isValid && (dataColorSpace ?? "") == "RGB " }

  /// True only when all color coordinates can be identified without guessing.
  public var isClassifiable: Bool {
    isRGB && primaries != .unknown && primaries != .other && whitePoint == .d65
      && transfer != .unknown
  }
}

/// Minimal, dependency-light ICC parser plus canonical profile generation.
/// It is used to verify that embedded profiles agree with CICP and with the
/// transfer function of the actual encoded pixels, rather than blindly copying
/// a source profile to a converted output.
public enum ICCProfile {
  private struct MatrixValues {
    let r: (Double, Double, Double)
    let g: (Double, Double, Double)
    let b: (Double, Double, Double)
  }

  private static let srgbMatrix = MatrixValues(
    r: (0.436065673828125, 0.2224884033203125, 0.013916015625),
    g: (0.3851470947265625, 0.7168731689453125, 0.097076416015625),
    b: (0.14306640625, 0.06060791015625, 0.7140960693359375))
  private static let p3Matrix = MatrixValues(
    r: (0.5151214599609375, 0.2411956787109375, -0.0010528564453125),
    g: (0.2919769287109375, 0.6922454833984375, 0.0418853759765625),
    b: (0.1571044921875, 0.0665740966796875, 0.7840728759765625))
  private static let bt2020Matrix = MatrixValues(
    r: (0.6734771728515625, 0.2790374755859375, -0.0019378662109375),
    g: (0.1656646728515625, 0.6753387451171875, 0.0299835205078125),
    b: (0.1250457763671875, 0.0456085205078125, 0.796844482421875))

  public static func analyze(_ data: Data) -> ICCProfileAnalysis {
    guard data.startIndex == 0, data.count >= 132 else { return ICCProfileAnalysis() }
    func byte(_ offset: Int) -> UInt8 { data[offset] }
    func u16(_ offset: Int) -> Int {
      Int(byte(offset)) << 8 | Int(byte(offset + 1))
    }
    func u32(_ offset: Int) -> Int {
      Int(byte(offset)) << 24 | Int(byte(offset + 1)) << 16 | Int(byte(offset + 2)) << 8
        | Int(byte(offset + 3))
    }
    func s15Fixed16(_ offset: Int) -> Double {
      Double(Int32(bitPattern: UInt32(clamping: u32(offset)))) / 65536.0
    }
    func signature(_ offset: Int) -> String {
      String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
    }
    guard signature(36) == "acsp" else { return ICCProfileAnalysis() }
    let colorSpace = signature(16)
    var analysis = ICCProfileAnalysis(
      isValid: true, dataColorSpace: colorSpace, primaries: .unknown,
      whitePoint: .unknown, transfer: .unknown)
    guard colorSpace == "RGB " else {
      analysis.primaries = .other
      return analysis
    }

    let tagCount = u32(128)
    guard tagCount > 0, tagCount <= (data.count - 132) / 12, u32(0) == data.count,
      CGColorSpace(iccData: data as CFData) != nil
    else { return ICCProfileAnalysis() }
    var tags: [String: (offset: Int, size: Int)] = [:]
    for i in 0..<tagCount {
      let entry = 132 + i * 12
      let sig = signature(entry)
      let offset = u32(entry + 4)
      let size = u32(entry + 8)
      guard offset >= 132 + tagCount * 12, size >= 8, offset <= data.count,
        size <= data.count - offset
      else { return ICCProfileAnalysis() }
      tags[sig] = (offset, size)
    }

    if let tag = tags["desc"], tag.size >= 12 {
      let text = description(data, tag.offset)
      analysis.descriptionText = text
    }

    // Some ICC profiles (including Apple's HDR HEIC profiles) are LUT based
    // and carry an ICC `cicp` tag rather than matrix/TRC tags. Its four data
    // bytes are colour primaries, transfer characteristics, matrix
    // coefficients and video full-range flag.
    if let tag = tags["cicp"], tag.size >= 12, signature(tag.offset) == "cicp" {
      let cp = UInt16(data[tag.offset + 8])
      let tc = UInt16(data[tag.offset + 9])
      let parsedPrimaries = ColorPrimaries(cicp: cp)
      if parsedPrimaries == .srgb || parsedPrimaries == .displayP3
        || parsedPrimaries == .bt2020
      {
        analysis.primaries = parsedPrimaries
        analysis.whitePoint = .d65
      }
      let parsedTransfer = TransferFunction(cicp: tc)
      if parsedTransfer != .unknown { analysis.transfer = parsedTransfer }
    }

    func matrix(_ tag: String) -> (Double, Double, Double)? {
      guard let t = tags[tag], t.size >= 20, signature(t.offset) == "XYZ " else { return nil }
      return (
        s15Fixed16(t.offset + 8), s15Fixed16(t.offset + 12), s15Fixed16(t.offset + 16)
      )
    }
    if let r = matrix("rXYZ"), let g = matrix("gXYZ"), let b = matrix("bXYZ") {
      if analysis.primaries == .unknown {
        analysis.primaries = classifyPrimaries(r, g, b)
      }
      // All supported standard RGB profiles use D65. ICC matrix values are
      // stored in D50-adapted PCS, so deriving the media white from those
      // columns alone would be misleading. Custom profiles remain explicit.
      if analysis.primaries == .srgb || analysis.primaries == .displayP3
        || analysis.primaries == .bt2020
      {
        analysis.whitePoint = .d65
      }
    }

    // Profile names are free-form. A name alone cannot establish the
    // chromaticities or the transfer curve of a custom profile.
    if let mediaWhite = matrix("wtpt") {
      // RGB display profiles use either a D50 PCS white (adapted RGB
      // colorants) or the native D65 media white in legacy version 2.
      let (x, y, z) = mediaWhite
      let d50 = abs(x - 0.9642) < 0.005 && abs(z - 0.8249) < 0.005
      let d65 = abs(x - 0.9505) < 0.005 && abs(z - 1.0888) < 0.005
      if abs(y - 1) > 0.005 || !(d50 || d65) {
        analysis.whitePoint = .other
        return analysis
      }
    }
    if analysis.transfer != .unknown {
      return analysis
    }

    if let rTRC = tags["rTRC"], let gTRC = tags["gTRC"], let bTRC = tags["bTRC"] {
      let r = TRC(data, rTRC.offset, rTRC.size)
      let g = TRC(data, gTRC.offset, gTRC.size)
      let b = TRC(data, bTRC.offset, bTRC.size)
      if let r, let g, let b, approximateEqual(r, g), approximateEqual(r, b) {
        if matchesSRGB(r) {
          analysis.transfer = .sRGB
        } else if matchesLinear(r) {
          analysis.transfer = .linear
        }
      }
    }
    return analysis
  }

  private static func description(_ data: Data, _ offset: Int) -> String? {
    func u32(_ o: Int) -> Int {
      Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3])
    }
    let type = String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
    if type == "mluc" {
      let records = min(u32(offset + 8), 16)
      for r in 0..<records {
        let record = offset + 16 + r * 12
        guard record + 12 <= data.count else { break }
        let length = u32(record + 4)
        let stringOffset = u32(record + 8)
        let start = offset + stringOffset
        guard length > 0, start >= offset, start + length <= data.count else { continue }
        let slice = data[start..<(start + length)]
        if let text = String(data: Data(slice), encoding: .utf16BigEndian) {
          return text
        }
      }
    } else if type == "desc" {
      let length = u32(offset + 8)
      guard length > 0 else { return nil }
      let start = offset + 12
      let end = min(data.count, start + length)
      guard start < end else { return nil }
      let raw = data[start..<end]
      let trimmed = raw.last == 0 ? raw.dropLast() : raw
      return String(data: Data(trimmed), encoding: .macOSRoman)
        ?? String(data: Data(trimmed), encoding: .utf8)
    } else if type == "text" {
      return String(bytes: data[(offset + 8)..<min(data.count, offset + 128)], encoding: .ascii)
    }
    return nil
  }

  private static func classifyPrimaries(
    _ r: (Double, Double, Double), _ g: (Double, Double, Double), _ b: (Double, Double, Double)
  ) -> ColorPrimaries {
    func close(_ value: MatrixValues, _ tolerance: Double = 0.004) -> Bool {
      func diff(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Bool {
        abs(a.0 - b.0) <= tolerance && abs(a.1 - b.1) <= tolerance
          && abs(a.2 - b.2) <= tolerance
      }
      return diff(value.r, r) && diff(value.g, g) && diff(value.b, b)
    }
    if close(srgbMatrix) { return .srgb }
    if close(p3Matrix) { return .displayP3 }
    if close(bt2020Matrix) { return .bt2020 }
    return .other
  }

  private static let sampleX: [Double] = [0, 0.01, 0.05, 0.1, 0.2, 0.4, 0.6, 0.8, 1.0]

  private struct TRCCurve {
    var values: [Double]
  }

  private static func TRC(_ data: Data, _ offset: Int, _ size: Int) -> TRCCurve? {
    guard size >= 12 else { return nil }
    func u16(_ o: Int) -> Int { Int(data[o]) << 8 | Int(data[o + 1]) }
    func u32(_ o: Int) -> Int {
      Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3])
    }
    func s15(_ o: Int) -> Double {
      Double(Int32(bitPattern: UInt32(u32(o)))) / 65536.0
    }
    var evaluate: ((Double) -> Double)?
    let type = String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
    if type == "curv" {
      let count = u32(offset + 8)
      guard count <= (size - 12) / 2 else { return nil }
      if count == 0 {
        evaluate = { $0 }
      } else if count == 1 {
        let gamma = Double(u16(offset + 12)) / 256.0
        evaluate = { x in pow(max(0, x), gamma) }
      } else if offset + 12 + count * 2 <= data.count {
        var table = [Double](repeating: 0, count: count)
        for i in 0..<count { table[i] = Double(u16(offset + 12 + i * 2)) / 65535.0 }
        evaluate = { x in
          let p = min(1, max(0, x)) * Double(count - 1)
          let lo = Int(floor(p)), hi = min(count - 1, lo + 1)
          return table[lo] + (table[hi] - table[lo]) * (p - Double(lo))
        }
      }
    } else if type == "para", offset + 12 <= data.count {
      let function = u16(offset + 8)
      let parameterCount = [1, 3, 4, 5, 7][min(function, 4)]
      guard function <= 4, 12 + parameterCount * 4 <= size else { return nil }
      let parameters = (0..<parameterCount).map { s15(offset + 12 + 4 * $0) }
      func parameter(_ index: Int) -> Double { index < parameterCount ? parameters[index] : 0 }
      let g = parameter(0), a = parameter(1), b = parameter(2)
      let c = parameter(3), d = parameter(4), e = parameter(5), f = parameter(6)
      switch function {
      case 0:
        evaluate = { x in pow(max(0, x), g) }
      case 1:
        evaluate = { x in x >= -b / max(a, 1e-9) ? pow(max(0, a * x + b), g) : 0 }
      case 2:
        evaluate = { x in x >= -b / max(a, 1e-9) ? pow(max(0, a * x + b), g) + c : c }
      case 3:
        evaluate = { x in x >= d ? pow(max(0, a * x + b), g) : c * x }
      case 4:
        evaluate = { x in x >= d ? pow(max(0, a * x + b), g) + e : c * x + f }
      default:
        evaluate = nil
      }
    }
    guard let evaluate else { return nil }
    return TRCCurve(values: sampleX.map { evaluate($0) })
  }

  private static func approximateEqual(_ a: TRCCurve, _ b: TRCCurve) -> Bool {
    zip(a.values, b.values).allSatisfy { abs($0 - $1) <= 0.002 }
  }

  private static func matchesSRGB(_ curve: TRCCurve) -> Bool {
    for (i, x) in sampleX.enumerated() {
      let expected =
        x <= 0.04045 ? Float(x) / 12.92 : powf(Float((x + 0.055) / 1.055), 2.4)
      if abs(curve.values[i] - Double(expected)) > 0.003 { return false }
    }
    return true
  }

  private static func matchesLinear(_ curve: TRCCurve) -> Bool {
    for (i, x) in sampleX.enumerated() {
      if abs(curve.values[i] - x) > 0.01 { return false }
    }
    return true
  }

  /// Canonical ICC data appropriate for pixels encoded in the requested
  /// primaries and transfer function. Used for output rather than blindly
  /// carrying a source profile whose transfer/primaries may no longer match.
  public static func canonicalData(
    primaries: ColorPrimaries, transfer: TransferFunction
  ) -> Data? {
    let name: CFString?
    switch (primaries, transfer) {
    case (.srgb, .sRGB):
      name = CGColorSpace.sRGB
    case (.srgb, .linear):
      name = CGColorSpace.extendedLinearSRGB
    case (.displayP3, .sRGB):
      name = CGColorSpace.displayP3
    case (.displayP3, .linear):
      name = CGColorSpace.extendedLinearDisplayP3
    case (.bt2020, .sRGB):
      name = CGColorSpace.itur_2020_sRGBGamma
    case (.bt2020, .linear):
      name = CGColorSpace.extendedLinearITUR_2020
    case (.bt2020, .pq):
      name = CGColorSpace.itur_2100_PQ
    case (.bt2020, .hlg):
      name = CGColorSpace.itur_2100_HLG
    default:
      name = nil
    }
    guard let name, let space = CGColorSpace(name: name) else { return nil }
    return space.copyICCData() as Data?
  }

  /// Verifies that ICC data parses and semantically agrees with the expected
  /// primaries/transfer/white point. Custom profiles are compared byte-for-byte
  /// by the caller when exact preservation is required.
  public static func matches(
    _ data: Data, primaries: ColorPrimaries, transfer: TransferFunction,
    whitePoint: WhitePoint = .d65
  ) -> Bool {
    let info = analyze(data)
    if primaries == .other || primaries == .unknown {
      if info.isRGB, info.primaries == .other { return true }
      return false
    }
    guard info.isClassifiable else { return false }
    return info.primaries == primaries && info.transfer == transfer
      && info.whitePoint == whitePoint
  }

  /// Returns true when two ICC payloads are byte-identical. Used for custom
  /// profiles where semantic classification cannot prove pixel compatibility.
  public static func identical(_ a: Data?, _ b: Data?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case let (lhs?, rhs?): return lhs == rhs
    default: return false
    }
  }
}

/// Applies the documented ICC/CICP precedence rules to probed signaling:
/// - A valid embedded ICC profile describes the pixels. If it can be fully
///   classified, any specified CICP primaries/transfer must agree.
/// - A valid but unclassifiable (custom) RGB ICC is authoritative and is kept
///   as an explicit custom profile; it is never translated into sRGB guesses.
/// - Without ICC, specified CICP is authoritative when it maps to a supported
///   color space; an unspecified/unknown representation remains unknown.
/// - Conflicting standard ICC and CICP is rejected rather than silently picking
///   one.
public enum ColorSignaling {
  public static func reconcile(
    _ color: ColorSpaceInfo, cicp: CICP?, container: String
  ) throws -> ColorSpaceInfo {
    var result = color
    result.cicp = cicp
    if let icc = color.iccProfile, !icc.isEmpty {
      let analysis = ICCProfile.analyze(icc)
      guard analysis.isValid, analysis.isRGB else {
        throw Failure("invalid or non-RGB ICC profile in \(container)")
      }
      if analysis.isClassifiable {
        let p = analysis.primaries, t = analysis.transfer
        if let cicp {
          let cp = ColorPrimaries(cicp: cicp.colorPrimaries)
          let tf = TransferFunction(cicp: cicp.transferCharacteristics)
          if cicp.hasColorPrimaries, cp != p {
            throw Failure(
              "conflicting ICC primaries (\(p.rawValue)) and \(container) CICP primaries (\(cp.rawValue))"
            )
          }
          if cicp.hasTransferCharacteristics, tf != t {
            throw Failure(
              "conflicting ICC transfer (\(t.rawValue)) and \(container) CICP transfer (\(tf.rawValue))"
            )
          }
        }
        result.primaries = p
        result.whitePoint = analysis.whitePoint
        result.transfer = t
        if result.name == nil { result.name = analysis.descriptionText }
      } else {
        if let cicp, cicp.hasColorPrimaries || cicp.hasTransferCharacteristics {
          throw Failure("custom ICC cannot be reconciled with explicit CICP in \(container)")
        }
        // Custom profile: ColorSync/Core Image interprets it directly. Do not
        // encode unsupported assumptions about its primaries or transfer.
        result.primaries = .other
        result.whitePoint = .unknown
        result.transfer = .unknown
        result.iccProfile = icc
        result.iccProfileSize = icc.count
        result.name = analysis.descriptionText ?? result.name ?? "custom ICC"
      }
      return result
    }

    guard let cicp else { return result }
    let cp = ColorPrimaries(cicp: cicp.colorPrimaries)
    let tf = TransferFunction(cicp: cicp.transferCharacteristics)
    if cicp.hasColorPrimaries, cicp.hasTransferCharacteristics {
      guard cp == .srgb || cp == .displayP3 || cp == .bt2020, tf != .unknown else {
        throw Failure("unknown \(container) CICP color representation")
      }
      if color.primaries != .unknown, color.primaries != cp {
        throw Failure("conflicting color space name and \(container) CICP primaries")
      }
      if color.transfer != .unknown, color.transfer != tf {
        throw Failure("conflicting color space name and \(container) CICP transfer")
      }
      result.primaries = cp
      result.whitePoint = .d65
      result.transfer = tf
      if result.name == nil { result.name = cp.displayName }
    } else if cicp.hasColorPrimaries || cicp.hasTransferCharacteristics {
      // Partial/unsupported CICP cannot define a complete conversion.
      result.primaries = .unknown
      result.whitePoint = .unknown
      result.transfer = .unknown
    }
    return result
  }
}
