import CoreGraphics
import Foundation
import ImageCore
import ImageIO

/// Builds policy-filtered output metadata for AVIF libavif fields and Image I/O
/// destinations. Color signaling (ICC/CICP/transfer/headroom/gain map) is always
/// handled by the encoder independently of the privacy policy.
public enum MetadataEncoder {
  public struct AVIFPayload: Sendable {
    public var exif: Data?
    public var xmp: Data?
  }

  public static func avifPayload(
    metadata: SourceMetadata, policy: MetadataPolicy, width: Int, height: Int,
    colorPrimaries: UInt16
  ) throws -> AVIFPayload {
    let orientation = metadata.orientation
    guard policy != .none else {
      return AVIFPayload(exif: nil, xmp: nil)
    }

    // XMP: preserve all tags (updating dimensions if needed), or use the
    // filtered copy for the web policy.
    var xmpData: Data?
    if policy == .preserve {
      if let raw = metadata.xmpRaw, !raw.isEmpty {
        if let tags = CGImageMetadataCreateFromXMPData(raw as CFData),
          let copy = CGImageMetadataCreateMutableCopy(tags)
        {
          stripStaleContainerTags(copy)
          if let remaining = CGImageMetadataCopyTags(copy) as? [CGImageMetadataTag],
            !remaining.isEmpty
          {
            _ = try updateXMPDimensions(copy, width: width, height: height)
            xmpData = CGImageMetadataCreateXMPData(copy, nil) as Data?
          }
        } else {
          xmpData = raw
        }
      } else if let tags = metadata.cgMetadata,
        let copy = CGImageMetadataCreateMutableCopy(tags)
      {
        stripStaleContainerTags(copy)
        if let remaining = CGImageMetadataCopyTags(copy) as? [CGImageMetadataTag],
          !remaining.isEmpty
        {
          _ = try updateXMPDimensions(copy, width: width, height: height)
          xmpData = CGImageMetadataCreateXMPData(copy, nil) as Data?
        }
      }
    } else if policy == .web, let filtered = metadata.filteredMetadata(policy: .web) {
      if let copy = CGImageMetadataCreateMutableCopy(filtered) {
        stripStaleContainerTags(copy)
        if let remaining = CGImageMetadataCopyTags(copy) as? [CGImageMetadataTag],
          !remaining.isEmpty
        {
          _ = try updateXMPDimensions(copy, width: width, height: height)
          xmpData = CGImageMetadataCreateXMPData(copy, nil) as Data?
        }
      }
    }
    if let data = xmpData, data.isEmpty { xmpData = nil }

    // EXIF: serialize the filtered property dictionaries through a 1x1 JPEG
    // because Image I/O has no standalone Exif writer.
    var props = adjustedProperties(metadata, policy: policy, width: width, height: height)
    if policy == .preserve {
      props[kCGImagePropertyOrientation] = orientation
    }
    let hasExifContent =
      props[kCGImagePropertyExifDictionary] != nil
      || props[kCGImagePropertyTIFFDictionary] != nil
      || props[kCGImagePropertyGPSDictionary] != nil
      || props[kCGImagePropertyExifAuxDictionary] != nil
      || metadata.orientation != 1
    var exifData: Data?
    if hasExifContent {
      var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
      exif[kCGImagePropertyExifColorSpace] = colorPrimaries == 1 ? 1 : 65535
      exif[kCGImagePropertyExifPixelXDimension] = width
      exif[kCGImagePropertyExifPixelYDimension] = height
      props[kCGImagePropertyExifDictionary] = exif
      if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
        tiff["ImageWidth" as CFString] = width
        tiff["ImageLength" as CFString] = height
        props[kCGImagePropertyTIFFDictionary] = tiff
      }
      if metadata.orientation != 1 || policy == .preserve {
        props[kCGImagePropertyOrientation] = orientation
      }
      exifData = try serializeEXIF(properties: props, width: width, height: height)
    } else if policy == .preserve, let raw = metadata.exifRaw, !raw.isEmpty {
      var patched = raw
      fixDimensions(&patched, width, height)
      exifData = patched
    }
    return AVIFPayload(exif: exifData, xmp: xmpData)
  }

  /// Properties for Image I/O destinations. Orientation is kept as a display
  /// essential for all policies; PII tags are removed by SourceMetadata.
  public static func imageIOProperties(
    metadata: SourceMetadata, policy: MetadataPolicy, width: Int, height: Int
  ) -> [CFString: Any] {
    guard policy != .none else {
      let orientation = metadata.orientation
      return orientation == 1 ? [:] : [kCGImagePropertyOrientation: orientation]
    }
    var props = adjustedProperties(metadata, policy: policy, width: width, height: height)
    if metadata.orientation != 1 || policy == .preserve {
      props[kCGImagePropertyOrientation] = metadata.orientation
    }
    // Dimensions are display-oriented metadata describing the stored raster.
    if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      exif[kCGImagePropertyExifPixelXDimension] = width
      exif[kCGImagePropertyExifPixelYDimension] = height
      props[kCGImagePropertyExifDictionary] = exif
    }
    if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff["ImageWidth" as CFString] = width
      tiff["ImageLength" as CFString] = height
      props[kCGImagePropertyTIFFDictionary] = tiff
    }
    return props
  }

  public static func imageIOMetadata(
    metadata: SourceMetadata, policy: MetadataPolicy, width: Int, height: Int
  ) -> CGImageMetadata? {
    guard policy == .preserve else {
      return policy == .web ? metadata.filteredMetadata(policy: .web) : nil
    }
    guard let tags = metadata.cgMetadata, let copy = CGImageMetadataCreateMutableCopy(tags) else {
      return metadata.cgMetadata
    }
    stripStaleContainerTags(copy)
    _ = try? updateXMPDimensions(copy, width: width, height: height)
    return copy
  }

  private static func adjustedProperties(
    _ metadata: SourceMetadata, policy: MetadataPolicy, width: Int, height: Int
  ) -> [CFString: Any] {
    var props = metadata.filteredProperties(policy: policy)
    props.removeValue(forKey: kCGImagePropertyPixelWidth)
    props.removeValue(forKey: kCGImagePropertyPixelHeight)
    props.removeValue(forKey: kCGImagePropertyDepth)
    props.removeValue(forKey: kCGImagePropertyProfileName)
    props.removeValue(forKey: kCGImagePropertyColorModel)
    props.removeValue(forKey: "Headroom" as CFString)
    props.removeValue(forKey: kCGImagePropertyThumbnailImages)
    for key in [
      kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
      kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
    ] {
      if var dict = props[key] as? [CFString: Any] {
        if key == kCGImagePropertyTIFFDictionary {
          dict.removeValue(forKey: "TileWidth" as CFString)
          dict.removeValue(forKey: "TileLength" as CFString)
          dict.removeValue(forKey: kCGImagePropertyOrientation)
        }
        if dict.isEmpty {
          props.removeValue(forKey: key)
        } else {
          props[key] = dict
        }
      } else if let dict = props[key] as? NSDictionary, dict.count == 0 {
        props.removeValue(forKey: key)
      }
    }
    if (props[kCGImagePropertyOrientation] as? Int) == 1 && policy == .preserve {
      props.removeValue(forKey: kCGImagePropertyOrientation)
    }
    return props
  }

  private static func stripStaleContainerTags(_ tags: CGMutableImageMetadata) {
    for key in [
      "exif:ColorSpace", "tiff:BitsPerSample", "tiff:PhotometricInterpretation",
      "tiff:TileWidth", "tiff:TileLength", "tiff:Orientation", "photoshop:ICCProfile", "hdrgm:Version",
      "hdrgm:GainMapMax", "hdrgm:GainMapMin", "hdrgm:HDRCapacityMax",
      "hdrgm:HDRCapacityMin", "Container:Directory",
    ] {
      CGImageMetadataRemoveTagWithPath(tags, nil, key as CFString)
    }
  }

  private static func updateXMPDimensions(
    _ tags: CGMutableImageMetadata, width: Int, height: Int
  ) throws -> Bool {
    var changed = false
    for (key, value) in [
      ("exif:PixelXDimension", width), ("exif:PixelYDimension", height),
      ("tiff:ImageWidth", width), ("tiff:ImageLength", height),
    ] where CGImageMetadataCopyTagWithPath(tags, nil, key as CFString) != nil {
      guard CGImageMetadataSetValueWithPath(tags, nil, key as CFString, String(value) as CFString)
      else { throw Failure("cannot update XMP dimensions") }
      changed = true
    }
    return changed
  }

  private static func serializeEXIF(
    properties: [CFString: Any], width: Int, height: Int
  ) throws -> Data {
    let buffer = NSMutableData()
    guard
      let dest = CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil),
      let pixel = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
      )?.makeImage()
    else { throw Failure("Exif writer unavailable") }
    CGImageDestinationAddImage(dest, pixel, properties as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw Failure("Exif serialization failed") }
    let jpeg = buffer as Data
    guard let start = jpeg.range(of: Data("Exif\0\0".utf8))?.lowerBound, start >= 4 else {
      throw Failure("missing Exif")
    }
    let end = start - 2 + Int(jpeg[start - 2]) * 256 + Int(jpeg[start - 1])
    guard end <= jpeg.count, end >= start + 14 else { throw Failure("invalid APP1") }
    var tiff = Data(jpeg[start + 6..<end])
    fixDimensions(&tiff, width, height)
    return tiff
  }

  /// Replace dimensions in IFD0 and ExifIFD.
  public static func fixDimensions(_ bytes: inout Data, _ width: Int, _ height: Int) {
    guard bytes.count >= 8 else { return }
    let little = bytes[0] == 73
    func read(_ index: Int, _ size: Int) -> Int {
      guard index >= 0, index + size <= bytes.count else { return 0 }
      return (0..<size).reduce(0) {
        $0 | (Int(bytes[index + $1]) << (8 * (little ? $1 : size - 1 - $1)))
      }
    }
    var offset = read(4, 4)
    for _ in 0..<2 {
      guard offset > 0, offset + 2 <= bytes.count else { return }
      var next = 0
      for j in 0..<read(offset, 2) {
        let entry = offset + 2 + j * 12
        guard entry + 12 <= bytes.count else { return }
        let tag = read(entry, 2)
        if tag == 0x8769 { next = read(entry + 8, 4) }
        guard [256, 257, 40962, 40963].contains(tag) else { continue }
        let value = tag.isMultiple(of: 2) ? width : height
        bytes[entry + (little ? 2 : 3)] = 4
        for k in 0..<4 {
          bytes[entry + 8 + k] = UInt8(truncatingIfNeeded: value >> (8 * (little ? k : 3 - k)))
        }
      }
      offset = next
    }
  }
}
