import Foundation

/// Stable machine-readable image information document (schema version 1).
/// Fields that are genuinely unavailable are emitted as JSON null instead of
/// being guessed.
public enum InfoJSON {
  public static let schemaVersion = 1

  public static func object(for d: ImageDescriptor) -> [String: Any] {
    var root: [String: Any] = [
      "schemaVersion": schemaVersion,
      "codec": d.codec.rawValue,
      "width": d.width,
      "height": d.height,
      "displayWidth": d.displayWidth,
      "displayHeight": d.displayHeight,
      "bitDepth": d.bitDepth,
      "alpha": d.alpha,
      "colorSpace": d.color.name ?? NSNull(),
      "transferFunction": d.color.transfer.rawValue,
      "colorPrimaries": d.color.primaries.rawValue,
      "whitePoint": d.color.whitePoint.rawValue,
      "dynamicRange": d.dynamicRange.rawValue,
      "hdr": d.dynamicRange == .unknown ? NSNull() : d.isHDR,
      "hdrRepresentation": d.hdrRepresentation.rawValue,
      "headroom": d.headroom ?? NSNull(),
      "headroomStops": d.headroomStops ?? NSNull(),
      "iccPresent": d.color.hasICC,
      "iccSize": d.color.iccProfileSize,
      "cicp": cicpObject(d.color.cicp),
      "frameCount": d.frameCount,
      "fileSize": d.fileSize ?? NSNull(),
      "gainMap": gainMapObject(d.gainMap),
      "metadata": metadataObject(d.metadata),
    ]
    root["schemaVersion"] = schemaVersion
    return root
  }

  public static func data(for d: ImageDescriptor) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: object(for: d), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  }

  public static func string(for d: ImageDescriptor) throws -> String {
    String(decoding: try data(for: d), as: UTF8.self) + "\n"
  }

  private static func cicpObject(_ c: CICP?) -> Any {
    guard let c, !c.isEmpty else { return NSNull() }
    return [
      "colorPrimaries": c.colorPrimaries.map { $0 as Any } ?? NSNull(),
      "transferCharacteristics": c.transferCharacteristics.map { $0 as Any } ?? NSNull(),
      "matrixCoefficients": c.matrixCoefficients.map { $0 as Any } ?? NSNull(),
    ]
  }

  private static func gainMapObject(_ g: GainMapInfo) -> [String: Any] {
    if !g.present {
      return [
        "present": false,
        "format": NSNull(),
        "width": NSNull(),
        "height": NSNull(),
        "bitDepth": NSNull(),
        "headroomStops": NSNull(),
        "baseHeadroomStops": NSNull(),
        "alternateTransfer": NSNull(),
        "alternatePrimaries": NSNull(),
        "alternateCICP": NSNull(),
      ]
    }
    return [
      "present": true,
      "format": g.format?.rawValue ?? NSNull(),
      "width": g.width ?? NSNull(),
      "height": g.height ?? NSNull(),
      "bitDepth": g.bitDepth ?? NSNull(),
      "headroomStops": g.headroomStops ?? NSNull(),
      "baseHeadroomStops": g.baseHeadroomStops ?? NSNull(),
      "alternateTransfer": g.alternateTransfer?.rawValue ?? NSNull(),
      "alternatePrimaries": g.alternatePrimaries?.rawValue ?? NSNull(),
      "alternateCICP": cicpObject(g.alternateCICP),
    ]
  }

  private static func metadataObject(_ m: MetadataInfo) -> [String: Any] {
    [
      "orientation": m.orientation,
      "exif": m.hasEXIF,
      "xmp": m.hasXMP,
      "gps": m.hasGPS,
      "camera": m.hasCameraInfo,
      "dateTime": m.hasDateTime,
      "makerNote": m.hasMakerNote,
      "thumbnail": m.hasThumbnail,
      "serialNumber": m.hasSerialNumber,
    ]
  }
}
