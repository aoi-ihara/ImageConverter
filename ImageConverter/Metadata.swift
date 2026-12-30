import CAVIF
import Foundation
import ImageIO

func metadata(_ photo: Photo, _ image: Image) throws {
  let p = photo.properties
  if let tags = CGImageSourceCopyMetadataAtIndex(photo.source, 0, nil),
    let copy = CGImageMetadataCreateMutableCopy(tags)
  {
    for key in [
      "exif:ColorSpace", "tiff:BitsPerSample", "tiff:PhotometricInterpretation",
      "tiff:TileWidth", "tiff:TileLength", "photoshop:ICCProfile", "hdrgm:Version",
      "hdrgm:GainMapMax", "hdrgm:GainMapMin",
      "hdrgm:HDRCapacityMax", "hdrgm:HDRCapacityMin", "Container:Directory",
    ] {
      CGImageMetadataRemoveTagWithPath(copy, nil, key as CFString)
    }
    if image.pointee.width != photo.original.width || image.pointee.height != photo.original.height {
      _ = try updateXMP(copy, image.pointee)
    }
    if let xmp = CGImageMetadataCreateXMPData(copy, nil) as Data? {
      try xmp.withUnsafeBytes {
        try check(
          avifImageSetMetadataXMP(image, $0.bindMemory(to: UInt8.self).baseAddress, $0.count))
      }
    }
  }
  var props = [CFString: Any]()
  for key in [
    kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
    kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
  ] {
    props[key] = p[key]
  }
  guard !props.isEmpty || photo.orientation != 1 else { return }
  props[kCGImagePropertyOrientation] = photo.orientation
  var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
  exif[kCGImagePropertyExifColorSpace] = image.pointee.colorPrimaries == 1 ? 1 : 65535
  props[kCGImagePropertyExifDictionary] = exif
  // Image I/O has no standalone Exif writer. Serialize only a single pixel in memory.
  let buffer = NSMutableData()
  guard let dest = CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil),
    let pixel = CGContext(
      data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
      .makeImage()
  else { throw Failure("Exif writer unavailable") }
  CGImageDestinationAddImage(dest, pixel, props as CFDictionary)
  guard CGImageDestinationFinalize(dest) else { throw Failure("Exif serialization failed") }
  let jpeg = buffer as Data
  guard let start = jpeg.range(of: Data("Exif\0\0".utf8))?.lowerBound, start >= 4 else {
    throw Failure("missing Exif")
  }
  let end = start - 2 + Int(jpeg[start - 2]) * 256 + Int(jpeg[start - 1])
  guard end <= jpeg.count, end >= start + 14 else { throw Failure("invalid APP1") }
  var tiff = Data(jpeg[start + 6..<end])
  fixDimensions(&tiff, Int(image.pointee.width), Int(image.pointee.height))
  try tiff.withUnsafeBytes {
    try check(avifImageSetMetadataExif(image, $0.bindMemory(to: UInt8.self).baseAddress, $0.count))
  }
}

private func updateXMP(_ tags: CGMutableImageMetadata, _ image: avifImage) throws -> Bool {
  var changed = false
  for (key, value) in [
    ("exif:PixelXDimension", image.width), ("exif:PixelYDimension", image.height),
    ("tiff:ImageWidth", image.width), ("tiff:ImageLength", image.height),
  ] where CGImageMetadataCopyTagWithPath(tags, nil, key as CFString) != nil {
    guard CGImageMetadataSetValueWithPath(tags, nil, key as CFString, String(value) as CFString)
    else { throw Failure("cannot update XMP dimensions") }
    changed = true
  }
  return changed
}

// Patch existing AVIF metadata without rebuilding unrelated Exif entries.
func updateDimensions(_ image: Image) throws {
  let i = image.pointee
  if i.exif.size > 0 {
    var start = 0
    try check(avifGetExifTiffHeaderOffset(i.exif.data, i.exif.size, &start))
    guard start + 8 <= i.exif.size else { throw Failure("invalid Exif header") }
    var bytes = Data(bytes: i.exif.data + start, count: i.exif.size - start)
    fixDimensions(&bytes, Int(i.width), Int(i.height))
    bytes.copyBytes(to: i.exif.data + start, count: bytes.count)
  }
  if i.xmp.size > 0 {
    guard let tags = CGImageMetadataCreateFromXMPData(payload(i.xmp) as CFData),
      let copy = CGImageMetadataCreateMutableCopy(tags)
    else { throw Failure("invalid XMP") }
    guard try updateXMP(copy, i) else { return }
    guard let xmp = CGImageMetadataCreateXMPData(copy, nil) as Data?
    else { throw Failure("cannot serialize XMP") }
    try xmp.withUnsafeBytes {
      try check(avifImageSetMetadataXMP(image, $0.bindMemory(to: UInt8.self).baseAddress, $0.count))
    }
  }
}

// Replace dimensions in IFD0 and ExifIFD.
private func fixDimensions(_ bytes: inout Data, _ width: Int, _ height: Int) {
  let little = bytes[0] == 73
  func read(_ index: Int, _ size: Int) -> Int {
    (0..<size).reduce(0) { $0 | (Int(bytes[index + $1]) << (8 * (little ? $1 : size - 1 - $1))) }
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
