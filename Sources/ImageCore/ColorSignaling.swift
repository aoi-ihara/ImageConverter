import Foundation
import zlib

/// Parsers for container color/orientation signaling that Image I/O does not
/// consistently expose (AVIF EXIF orientation is parsed from the raw Exif
/// payload, PNG cICP from the chunk stream).
public enum EXIFOrientation {
  /// Returns the IFD0 orientation (1...8) from a TIFF/Exif payload.
  public static func parse(_ data: Data) -> Int? {
    var bytes = [UInt8](data)
    if bytes.count >= 6, String(bytes: bytes[0..<6], encoding: .ascii) == "Exif\0\0" {
      bytes.removeFirst(6)
    }
    guard bytes.count >= 8 else { return nil }
    let little: Bool
    if bytes[0] == 0x49, bytes[1] == 0x49 {
      little = true
    } else if bytes[0] == 0x4D, bytes[1] == 0x4D {
      little = false
    } else {
      return nil
    }
    func u16(_ offset: Int) -> Int {
      guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
      return little
        ? Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        : Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }
    func u32(_ offset: Int) -> Int {
      guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
      if little {
        return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16
          | Int(bytes[offset + 3]) << 24
      }
      return Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
        | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
    }
    guard u16(2) == 42 else { return nil }
    let ifd = u32(4)
    guard ifd > 0, ifd + 2 <= bytes.count else { return nil }
    let count = u16(ifd)
    for i in 0..<min(count, 512) {
      let entry = ifd + 2 + i * 12
      guard entry + 12 <= bytes.count else { break }
      guard u16(entry) == 0x0112 else { continue }
      // Orientation is SHORT with count 1 and the value in the first two bytes
      // of the value/offset field.
      let value = u16(entry + 8)
      return (1...8).contains(value) ? value : nil
    }
    return nil
  }
}

public enum PNGColorSignaling {
  private static func chunks(_ data: Data, _ body: (String, Int, Int) throws -> Void) rethrows {
    let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard data.startIndex == 0, data.count >= 8, Array(data.prefix(8)) == signature else { return }
    var offset = 8
    func u32(_ at: Int) -> Int? {
      guard at >= 0, at + 4 <= data.count else { return nil }
      return Int(data[at]) << 24 | Int(data[at + 1]) << 16 | Int(data[at + 2]) << 8
        | Int(data[at + 3])
    }
    while offset + 12 <= data.count {
      guard let length = u32(offset), length >= 0, length <= data.count - offset - 12 else {
        return
      }
      let typeOffset = offset + 4
      let type = String(bytes: data[typeOffset..<(typeOffset + 4)], encoding: .ascii) ?? ""
      try body(type, typeOffset + 4, length)
      if type == "IEND" { break }
      offset += 12 + length
    }
  }

  /// Validate embedded signals before using Image I/O's resolved space.
  /// A malformed profile must not silently become a platform default.
  public static func validate(_ data: Data) throws {
    var seen = Set<String>()
    try chunks(data) { type, payload, length in
      guard ["sRGB", "iCCP", "cICP"].contains(type) else { return }
      guard seen.insert(type).inserted else { throw Failure("duplicate PNG \(type) chunk") }
      if type == "cICP" {
        guard length == 4, data[payload + 2] == 0, data[payload + 3] == 1 else {
          throw Failure("PNG cICP requires full-range RGB")
        }
      }
      if type == "sRGB" {
        guard length == 1, data[payload] <= 3 else { throw Failure("invalid PNG sRGB chunk") }
      }
    }
    if seen.contains("iCCP") && seen.contains("sRGB") {
      throw Failure("PNG contains both iCCP and sRGB")
    }
    if seen.contains("sRGB"), let signal = cicp(data),
      signal.colorPrimaries != 1 || signal.transferCharacteristics != 13
    {
      throw Failure("conflicting PNG sRGB and cICP")
    }
  }

  /// Parses the PNG `cICP` chunk if present.
  public static func cicp(_ data: Data) -> CICP? {
    var result: CICP?
    chunks(data) { type, payload, length in
      guard result == nil, type == "cICP", length == 4 else { return }
      // cICP payload is four single-byte fields:
      // colour primaries, transfer characteristics, matrix coefficients,
      // video full range flag.
      result = CICP(
        colorPrimaries: UInt16(data[payload]),
        transferCharacteristics: UInt16(data[payload + 1]),
        matrixCoefficients: UInt16(data[payload + 2]))
    }
    return result
  }

  /// Extracts and decompresses the raw ICC profile from the PNG `iCCP` chunk.
  /// Image I/O may silently prefer cICP over iCCP when building a CGImage, so
  /// reading the profile here is necessary to detect conflicting signaling.
  public static func iccProfile(_ data: Data) throws -> Data? {
    var compressed: Data?
    try chunks(data) { type, payload, length in
      guard type == "iCCP" else { return }
      guard length > 3 else { throw Failure("truncated PNG iCCP") }
      let end = payload + length
      guard let terminator = data[payload..<end].firstIndex(of: 0),
        (1...79).contains(terminator - payload)
      else { throw Failure("invalid PNG iCCP name") }
      guard terminator + 2 < end, data[terminator + 1] == 0 else { throw Failure("invalid PNG iCCP payload") }
      compressed = Data(data[(terminator + 2)..<end])
    }
    guard let compressed, !compressed.isEmpty else { return nil }
    guard let profile = decompress(compressed) else {
      throw Failure("invalid or oversized compressed PNG ICC profile")
    }
    return profile
  }

  private static func decompress(_ input: Data) -> Data? {
    let maximum = 16 * 1024 * 1024
    var capacity = min(maximum, max(1024, input.count * 4))
    while capacity <= maximum {
      var output = [UInt8](repeating: 0, count: capacity)
      var length = uLongf(capacity)
      let status: Int32 = input.withUnsafeBytes { raw in
        withUnsafeMutablePointer(to: &length) { lengthPtr in
          uncompress(
            &output, lengthPtr,
            raw.bindMemory(to: Bytef.self).baseAddress,
            uLong(raw.count))
        }
      }
      if status == Z_OK {
        return Data(output.prefix(Int(length)))
      }
      guard status == Z_BUF_ERROR else { return nil }
      capacity *= 2
    }
    return nil
  }
}

extension CICP {
  /// CICP code 2 (unspecified) and reserved 0 are treated as absent.
  public var hasColorPrimaries: Bool {
    guard let p = colorPrimaries else { return false }
    return p != 0 && p != 2
  }
  public var hasTransferCharacteristics: Bool {
    guard let t = transferCharacteristics else { return false }
    return t != 0 && t != 2
  }
}

/// HEIF may carry both an ICC profile and nclx. Only properties associated
/// with the primary item describe its pixels. Auxiliary planes can have their
/// own, intentionally different, color spaces.
public struct HEIFColorSignaling {
  public private(set) var bitDepth: Int?
  public private(set) var icc: Data?
  public private(set) var cicp: CICP?

  private struct Box {
    let type: String
    let payload: Range<Int>
  }

  private struct Reader {
    let data: Data
    var position: Int
    let end: Int

    init(_ data: Data, _ range: Range<Int>) {
      self.data = data
      position = range.lowerBound
      end = range.upperBound
    }

    mutating func integer(_ size: Int) throws -> Int {
      guard size <= end - position else { throw Failure("truncated HEIF property") }
      var value: UInt64 = 0
      for _ in 0..<size {
        value = value << 8 | UInt64(data[position])
        position += 1
      }
      guard let result = Int(exactly: value) else { throw Failure("oversized HEIF field") }
      return result
    }

    mutating func boxes() throws -> [Box] {
      var result = [Box]()
      while position < end {
        let start = position
        var size = try integer(4)
        _ = try integer(4)
        if size == 1 { size = try integer(8) }
        if size == 0 { size = end - start }
        guard size >= position - start, size <= end - start, result.count < 65536 else {
          throw Failure("invalid HEIF box size or count")
        }
        let name = String(decoding: data[(start + 4)..<(start + 8)], as: UTF8.self)
        result.append(Box(type: name, payload: position..<(start + size)))
        position = start + size
      }
      return result
    }
  }

  public init(_ data: Data) throws {
    var file = Reader(data, data.startIndex..<data.endIndex)
    guard let meta = try file.boxes().first(where: { $0.type == "meta" }) else { return }
    var metadata = Reader(data, meta.payload)
    _ = try metadata.integer(4)
    let items = try metadata.boxes()
    guard let pitm = items.first(where: { $0.type == "pitm" }),
      let iprp = items.first(where: { $0.type == "iprp" })
    else { return }
    var item = Reader(data, pitm.payload)
    let primaryVersion = try item.integer(4) >> 24
    let primaryID = try item.integer(primaryVersion == 0 ? 2 : 4)
    var properties = Reader(data, iprp.payload)
    let children = try properties.boxes()
    guard let ipco = children.first(where: { $0.type == "ipco" }) else { return }
    var container = Reader(data, ipco.payload)
    let definitions = try container.boxes()
    for table in children where table.type == "ipma" {
      var associations = Reader(data, table.payload)
      let flags = try associations.integer(4)
      let wide = (flags & 1) != 0
      let entries = try associations.integer(4)
      for _ in 0..<entries {
        let id = try associations.integer((flags >> 24) == 0 ? 2 : 4)
        let count = try associations.integer(1)
        for _ in 0..<count {
          let index = try associations.integer(wide ? 2 : 1) & (wide ? 0x7fff : 0x7f)
          guard id == primaryID, index != 0 else { continue }
          guard index <= definitions.count else { throw Failure("invalid HEIF property index") }
          let box = definitions[index - 1]
          if box.type == "pixi" {
            var plane = Reader(data, box.payload)
            _ = try plane.integer(4)
            let channels = try plane.integer(1)
            guard channels > 0 else { throw Failure("empty HEIF pixel information") }
            let depth = try plane.integer(1)
            for _ in 1..<channels {
              guard try plane.integer(1) == depth else { throw Failure("mixed HEIF channel depths") }
            }
            guard bitDepth == nil, depth > 0 else { throw Failure("invalid HEIF pixel depth") }
            bitDepth = depth
          }
          guard box.type == "colr" else { continue }
          var color = Reader(data, box.payload)
          switch try color.integer(4) {
          case 0x6e636c78:  // nclx
            guard cicp == nil else { throw Failure("duplicate HEIF nclx") }
            cicp = CICP(
              colorPrimaries: UInt16(try color.integer(2)),
              transferCharacteristics: UInt16(try color.integer(2)),
              matrixCoefficients: UInt16(try color.integer(2)))
            _ = try color.integer(1)
          case 0x70726f66, 0x72494343:  // prof, rICC
            guard icc == nil, color.position < color.end, color.end - color.position <= 16 << 20
            else { throw Failure("invalid or duplicate HEIF ICC") }
            icc = Data(data[color.position..<color.end])
          default: break
          }
        }
      }
    }
  }
}
