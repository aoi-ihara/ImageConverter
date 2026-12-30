import Foundation
import ImageAVIFSupport
import ImageCore
import ImageIO
import UniformTypeIdentifiers

public enum CodecDetector {
  public static func detect(_ data: Data) -> Codec {
    if AVIFSupport.isAVIF(data) { return .avif }
    let bytes = [UInt8](data.prefix(32))
    if bytes.count >= 8, Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
      return .png
    }
    if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
      return .jpeg
    }
    // Some camera RAW formats use a TIFF signature and expose only a
    // preview through Image I/O. Reject them before accepting a TIFF raster.
    if let source = CGImageSourceCreateWithData(data as CFData, nil),
      let type = CGImageSourceGetType(source) as String?,
      UTType(type)?.conforms(to: .rawImage) == true
    {
      return .unknown
    }
    if bytes.count >= 4,
      (bytes[0] == 0x49 && bytes[1] == 0x49 && bytes[2] == 0x2A && bytes[3] == 0x00)
        || (bytes[0] == 0x4D && bytes[1] == 0x4D && bytes[2] == 0x00 && bytes[3] == 0x2A)
    {
      return .tiff
    }
    if bytes.count >= 12,
      String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
      String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP"
    {
      return .webp
    }
    if let brand = ftypBrand(bytes) {
      if ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"].contains(brand) {
        return .heic
      }
      if ["mif1", "msf1"].contains(brand) {
        // Distinguish HEIF still image containers from plain HEIC brands.
        return .heif
      }
    }
    if let source = CGImageSourceCreateWithData(data as CFData, nil),
      let type = CGImageSourceGetType(source) as String?
    {
      if let ut = UTType(type) {
        if ut.conforms(to: .png) { return .png }
        if ut.conforms(to: .jpeg) { return .jpeg }
        if ut.conforms(to: .tiff) { return .tiff }
        if ut.conforms(to: .webP) { return .webp }
        if ut.conforms(to: .heic) { return .heic }
        if ut.conforms(to: .heif) { return .heif }
      }
      if type.contains("avif") { return .avif }
      if type.contains("heic") { return .heic }
      if type.contains("heif") { return .heif }
    }
    return .unknown
  }

  private static func ftypBrand(_ bytes: [UInt8]) -> String? {
    guard bytes.count >= 12 else { return nil }
    let box = String(bytes: bytes[4..<8], encoding: .ascii)
    guard box == "ftyp" else { return nil }
    return String(bytes: bytes[8..<12], encoding: .ascii)
  }

  public static func isSupportedInput(_ codec: Codec) -> Bool {
    switch codec {
    case .avif, .heic, .heif, .png, .jpeg, .tiff, .webp: return true
    case .unknown: return false
    }
  }
}
