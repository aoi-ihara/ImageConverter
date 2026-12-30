import CoreGraphics
import Foundation
import ImageIO

/// Immutable metadata extracted by a decoder. Core Graphics metadata objects are
/// not declared Sendable, but this wrapper only exposes read/copy operations and
/// is safe to move between tasks by value.
public final class SourceMetadata: @unchecked Sendable {
  public let properties: NSDictionary
  public let cgMetadata: CGImageMetadata?
  public let orientation: Int
  public let exifRaw: Data?
  public let xmpRaw: Data?
  public let iccData: Data?
  public let colorSpaceName: String?
  public let info: MetadataInfo

  public init(
    properties: NSDictionary = [:], cgMetadata: CGImageMetadata? = nil, orientation: Int = 1,
    exifRaw: Data? = nil, xmpRaw: Data? = nil, iccData: Data? = nil,
    colorSpaceName: String? = nil
  ) {
    self.properties = properties
    self.cgMetadata = cgMetadata
    self.exifRaw = exifRaw
    self.xmpRaw = xmpRaw
    self.iccData = iccData
    self.colorSpaceName = colorSpaceName
    let propOrientation = properties[kCGImagePropertyOrientation] as? Int ?? orientation
    self.orientation = (1...8).contains(propOrientation) ? propOrientation : 1

    let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
    let exifAux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
    let hasEXIF =
      properties[kCGImagePropertyExifDictionary] != nil || exifRaw != nil || cgMetadata != nil
    let hasXMP = xmpRaw != nil || Self.containsXMP(cgMetadata)
    let hasGPS = !gps.isEmpty
    let cameraKeys: [CFString] = [
      kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel,
      kCGImagePropertyExifLensModel, kCGImagePropertyExifBodySerialNumber,
      kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifCameraOwnerName,
      kCGImagePropertyExifAuxSerialNumber,
    ]
    let hasCamera =
      cameraKeys.contains { key in
        (tiff[key] as? String)?.isEmpty == false || (exif[key] as? String)?.isEmpty == false
          || (exifAux[key] as? String)?.isEmpty == false
      } || !exifAux.isEmpty
    let dateKeys: [CFString] = [
      kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized,
      kCGImagePropertyTIFFDateTime,
    ]
    let hasDate = dateKeys.contains { key in
      (exif[key] as? String)?.isEmpty == false || (tiff[key] as? String)?.isEmpty == false
    }
    let makerNote = exif[kCGImagePropertyExifMakerNote] != nil
    let thumbnail = properties[kCGImagePropertyThumbnailImages] != nil
    let serialKeys: [CFString] = [
      kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensSerialNumber,
      kCGImagePropertyExifCameraOwnerName, kCGImagePropertyExifAuxSerialNumber,
    ]
    let hasSerial =
      serialKeys.contains { key in
        (exif[key] as? String)?.isEmpty == false || (exifAux[key] as? String)?.isEmpty == false
      }
      || (tiff[kCGImagePropertyTIFFArtist] as? String)?.isEmpty == false
    self.info = MetadataInfo(
      orientation: self.orientation, hasEXIF: hasEXIF, hasXMP: hasXMP, hasGPS: hasGPS,
      hasCameraInfo: hasCamera, hasDateTime: hasDate, hasMakerNote: makerNote,
      hasThumbnail: thumbnail, hasSerialNumber: hasSerial)
  }

  /// CGImageMetadata may expose synthesized EXIF/TIFF tags even when no XMP
  /// packet exists in the container. Treat only XMP-specific namespaces as
  /// evidence of an XMP packet; AVIF callers also pass the raw XMP payload.
  private static func containsXMP(_ metadata: CGImageMetadata?) -> Bool {
    guard let metadata else { return false }
    let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
    let nonXMP: Set<String> = ["exif", "tiff", "aux", "gps", "icc", "iptc"]
    for tag in tags {
      let prefix = ((CGImageMetadataTagCopyPrefix(tag) as String?) ?? "").lowercased()
      if !prefix.isEmpty, !nonXMP.contains(prefix) { return true }
    }
    return false
  }

  /// Returns metadata with a normalized display orientation. Used when the
  /// container's normative orientation (AVIF irot/imir) or a parsed EXIF tag
  /// is more authoritative than Image I/O's synthesized property.
  public func overridingOrientation(_ orientation: Int) -> SourceMetadata {
    let normalized = (1...8).contains(orientation) ? orientation : 1
    var copied = properties as? [CFString: Any] ?? [:]
    copied[kCGImagePropertyOrientation] = normalized
    return SourceMetadata(
      properties: copied as NSDictionary, cgMetadata: cgMetadata, orientation: normalized,
      exifRaw: exifRaw, xmpRaw: xmpRaw, iccData: iccData, colorSpaceName: colorSpaceName)
  }

  /// Decodes metadata from an Image I/O source. Image I/O may not expose raw
  /// CICP or XMP packets; those remain nil and are reported as unknown.
  public convenience init(source: CGImageSource) {
    let props =
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary? ?? [:]
    let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
    self.init(properties: props, cgMetadata: meta)
  }

  public func filteredProperties(policy: MetadataPolicy) -> [CFString: Any] {
    var result: [CFString: Any] = [:]
    let orientation = self.orientation
    if orientation != 1 || policy == .preserve {
      result[kCGImagePropertyOrientation] = orientation
    }
    switch policy {
    case .preserve:
      for key in [
        kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
        kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
      ] {
        if let value = properties[key] { result[key] = value }
      }
    case .web:
      // Copy known, flat camera settings only. Unknown fields can include
      // free-form descriptions, identifiers or nested metadata dictionaries.
      if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
        let allowed: Set<CFString> = [
          kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber,
          kCGImagePropertyExifFocalLength, kCGImagePropertyExifExposureBiasValue,
          kCGImagePropertyExifMeteringMode, kCGImagePropertyExifFlash,
          kCGImagePropertyExifWhiteBalance, kCGImagePropertyExifExposureProgram,
        ]
        let neutral = exif.filter { allowed.contains($0.key) && $0.value is NSNumber }
        if !neutral.isEmpty { result[kCGImagePropertyExifDictionary] = neutral }
      }
      if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
        let model = tiff[kCGImagePropertyTIFFModel] as? String
      {
        result[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: model]
      }
    case .none:
      break
    }
    return result
  }

  public func filteredMetadata(policy: MetadataPolicy) -> CGImageMetadata? {
    switch policy {
    case .preserve:
      return cgMetadata
    case .web:
      // XMP is an open extension tree: unknown namespaces and nested
      // structures can carry owner names, locations or edit history that a
      // finite blocklist cannot reliably catch. Drop the entire XMP packet for
      // the web policy while retaining allowlisted neutral EXIF/TIFF fields
      // through `filteredProperties`. Display color (ICC/CICP) and orientation
      // are handled independently of metadata privacy.
      return nil
    case .none:
      return nil
    }
  }
}
