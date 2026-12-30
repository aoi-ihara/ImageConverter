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
    let hasXMP = xmpRaw != nil || cgMetadata != nil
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
    self.info = MetadataInfo(
      orientation: self.orientation, hasEXIF: hasEXIF, hasXMP: hasXMP, hasGPS: hasGPS,
      hasCameraInfo: hasCamera, hasDateTime: hasDate, hasMakerNote: makerNote,
      hasThumbnail: thumbnail)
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
      // Remove location, owner/artist, serial numbers, dates, MakerNote and
      // edit history. Keep orientation and neutral display/camera settings that
      // are not personally identifying.
      if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
        for key in [
          "DateTimeOriginal", "DateTimeDigitized", "UserComment", "MakerNote",
          "CameraOwnerName", "BodySerialNumber", "LensSerialNumber",
          "LensMake", "LensModel", "BodySerialNumber", "SubsecTime",
          "SubsecTimeOriginal", "SubsecTimeDigitized", "OffsetTime",
          "OffsetTimeOriginal", "OffsetTimeDigitized",
        ] {
          exif.removeValue(forKey: key as CFString)
        }
        exif.filterRemoveKeys([
          kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized,
          kCGImagePropertyExifUserComment, kCGImagePropertyExifMakerNote,
          kCGImagePropertyExifCameraOwnerName, kCGImagePropertyExifBodySerialNumber,
          kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifLensMake,
          kCGImagePropertyExifLensModel,
        ])
        if !exif.isEmpty { result[kCGImagePropertyExifDictionary] = exif }
      }
      // ExifAux mostly contains serial numbers, lens IDs and edit history.
      if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
        for key in [
          kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFSoftware,
          kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFCopyright,
          kCGImagePropertyTIFFDocumentName, kCGImagePropertyTIFFHostComputer,
        ] {
          tiff.removeValue(forKey: key)
        }
        if !tiff.isEmpty { result[kCGImagePropertyTIFFDictionary] = tiff }
      }
      // GPS and ExifAux are deliberately not copied.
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
      guard let cgMetadata, let copy = CGImageMetadataCreateMutableCopy(cgMetadata) else {
        return nil
      }
      let removePaths = [
        "exif:GPSLatitude", "exif:GPSLongitude", "exif:GPSAltitude", "exif:GPSDateStamp",
        "exif:GPSTimeStamp", "exif:DateTimeOriginal", "exif:DateTimeDigitized",
        "exif:UserComment", "exif:MakerNote", "exif:BodySerialNumber",
        "exif:LensSerialNumber", "exif:CameraOwnerName", "exif:LensModel",
        "tiff:Artist", "tiff:Copyright", "tiff:Software", "tiff:DateTime",
        "tiff:HostComputer", "tiff:DocumentName", "photoshop:Credit",
        "photoshop:Source", "photoshop:AuthorsPosition", "photoshop:CaptionWriter",
        "photoshop:DateCreated", "photoshop:Credit", "dc:creator", "dc:rights",
        "xmp:CreatorTool", "xmp:CreateDate", "xmp:ModifyDate", "xmp:MetadataDate",
        "xmp:Creator", "xmp:Rights", "xmpRights:Marked", "xmpRights:WebStatement",
        "xmpMM:History", "xmpMM:DerivedFrom", "xmpMM:DocumentID", "xmpMM:InstanceID",
        "xmp:Thumbnails", "exif:GPSInfo", "exifEX:LensModel", "exifEX:LensMake",
        "exifEX:BodySerialNumber", "exifEX:LensSerialNumber", "exifEX:CameraOwnerName",
        "exifEX:SerialNumber", "tiff:Artist", "tiff:Copyright", "tiff:Software",
        "tiff:DateTime", "tiff:DocumentName", "tiff:HostComputer",
      ]
      for path in removePaths {
        CGImageMetadataRemoveTagWithPath(copy, nil, path as CFString)
      }
      // Remove any remaining GPS/thumbnail children enumerable as top-level tags.
      if let tags = CGImageMetadataCopyTags(copy) as? [CGImageMetadataTag] {
        for tag in tags {
          let name = (CGImageMetadataTagCopyName(tag) as String?) ?? ""
          let prefix = (CGImageMetadataTagCopyPrefix(tag) as String?) ?? ""
          let lower = (prefix + ":" + name).lowercased()
          let blocked = [
            "gps", "thumbnail", "serial", "history", "creator", "date", "created",
            "artist", "copyright", "makernote", "comment", "owner", "lens",
            "software", "derivedfrom", "documentid", "instanceid", "webstatement", "rights",
          ]
          if blocked.contains(where: { lower.contains($0) }) {
            CGImageMetadataRemoveTagWithPath(copy, nil, "\(prefix):\(name)" as CFString)
          }
        }
      }
      return copy
    case .none:
      return nil
    }
  }
}

extension Dictionary where Key == CFString, Value == Any {
  fileprivate mutating func filterRemoveKeys(_ keys: [CFString]) {
    for key in keys { removeValue(forKey: key) }
  }
}
