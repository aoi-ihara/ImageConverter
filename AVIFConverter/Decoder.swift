import CAVIF
import CoreImage
import Foundation
import ImageIO

func isAVIF(_ data: Data) -> Bool {
  data.withUnsafeBytes { raw in
    var ro = avifROData(data: raw.bindMemory(to: UInt8.self).baseAddress, size: raw.count)
    return raw.count >= 12 && avifPeekCompatibleFileType(&ro) != 0
  }
}

struct Photo {
  let source: CGImageSource
  let properties: NSDictionary
  let original: CGImage
  let map: String?
  let direct: Bool
  var alpha: Bool { ![.none, .noneSkipFirst, .noneSkipLast].contains(original.alphaInfo) }
  var hdr: Bool { direct || map != nil }
  var orientation: Int { properties[kCGImagePropertyOrientation] as? Int ?? 1 }
  func dimensions(_ limits: ResolutionLimits) -> (width: UInt32, height: UInt32) {
    limits.dimensions(original.width, original.height, rotated: (5...8).contains(orientation))
  }
  init(_ data: Data, forceHDR: Bool = false, maxPixels: Int = 100_000_000) throws {
    guard let s = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetCount(s) == 1,
      let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as NSDictionary?,
      let w = p[kCGImagePropertyPixelWidth] as? Int,
      let h = p[kCGImagePropertyPixelHeight] as? Int,
      h > 0, w > 0
    else { throw Failure("invalid or multi-image input") }
    guard w <= maxPixels / h else { throw Failure("input exceeds decode budget of \(maxPixels) pixels") }
    guard
      let image = CGImageSourceCreateImageAtIndex(
        s, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary),
      CGImageSourceGetStatusAtIndex(s, 0) == .statusComplete,
      let cs = image.colorSpace
    else { throw Failure("invalid, multi-image or oversized input") }
    source = s
    properties = p
    original = image
    map =
      CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
      ? "ISO"
      : CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        ? "Apple" : nil
    direct =
      forceHDR || CGColorSpaceUsesITUR_2100TF(cs) || image.contentHeadroom > 1
      || (image.bitmapInfo.contains(.floatComponents) && image.calculatedContentHeadroom > 1)
  }
  func rendition(_ request: CFString) throws -> CGImage {
    let opts =
      [kCGImageSourceDecodeRequest: request as Any, kCGImageSourceShouldAllowFloat: true]
      as CFDictionary
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, opts),
      image.width == original.width, image.height == original.height
    else { throw Failure("HDR/SDR rendition unavailable") }
    return image
  }
}

final class Pixels {
  var rgb = avifRGBImage()
  init(_ image: Image) throws {
    avifRGBImageSetDefaults(&rgb, image)
    rgb.depth = 16
    rgb.format = AVIF_RGB_FORMAT_RGBA
    try check(avifRGBImageAllocatePixels(&rgb))
  }
  deinit { avifRGBImageFreePixels(&rgb) }
  func draw(_ cg: CGImage, space: CGColorSpace, alpha: Bool) throws {
    let flags =
      CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard
      let ctx = CGContext(
        data: rgb.pixels, width: Int(rgb.width), height: Int(rgb.height), bitsPerComponent: 16,
        bytesPerRow: Int(rgb.rowBytes), space: space, bitmapInfo: flags)
    else { throw Failure("unsupported RGB bitmap") }
    ctx.setBlendMode(.copy)
    if rgb.width != cg.width || rgb.height != cg.height { ctx.interpolationQuality = .high }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: Int(rgb.width), height: Int(rgb.height)))
    if alpha { try check(avifRGBImageUnpremultiplyAlpha(&rgb)) }
    rgb.ignoreAlpha = alpha ? 0 : 1
  }
}

func convert(_ data: Data, _ o: Settings) throws -> Data {
  var forceHDR = false
  if isAVIF(data) {
    let result: Data? = try readAVIF(data, full: false, threads: o.threads) { image, _ in
      let i = image.pointee
      guard Int(i.width) * Int(i.height) <= o.maxPixels else {
        throw Failure("pixel budget exceeded")
      }
      if let plane = i.gainMap?.pointee.image?.pointee,
        Int(plane.width) * Int(plane.height) > o.maxPixels
      { throw Failure("gain map pixel budget exceeded") }
      forceHDR = [16, 18].contains(i.transferCharacteristics)
      if i.gainMap == nil {
        if forceHDR || i.transferCharacteristics == 8 { return nil }
        return try transcodeAVIF(data, o)
      }
      guard !forceHDR, validMap(i.gainMap) != 0 else {
        throw Failure("unsupported HDR base or gain map")
      }
      if o.hdrMode == .pq {
        return try flattenGainMap(data, o)
      }
      return try transcodeAVIF(data, o)
    }
    if let result { return result }
  }
  let photo = try Photo(data, forceHDR: forceHDR, maxPixels: o.maxPixels)
  let preservePQ = o.hdrMode == .auto && CGImageSourceGetType(photo.source) == "public.png" as CFString
    && CGColorSpaceIsPQBased(photo.original.colorSpace!)
  if preservePQ || (photo.hdr && o.hdrMode == .pq) { return try encodePQ(photo, o) }
  let base = try photo.direct ? photo.rendition(kCGImageSourceDecodeToSDR) : photo.original
  let size = photo.dimensions(o.limits)
  guard let cs = base.colorSpace, !CGColorSpaceUsesITUR_2100TF(cs), base.contentHeadroom <= 1,
    let image = avifImageCreate(size.width, size.height, o.depth, o.format)
  else { throw Failure("SDR base unavailable") }
  defer { avifImageDestroy(image) }
  let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
  let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
  let custom =
    !photo.hdr && cs.model == .rgb && cs != srgb && cs != p3 && cs.copyICCData() != nil
    && !base.bitmapInfo.contains(.floatComponents)
  let space = custom || cs == srgb || cs == p3 ? cs : (photo.hdr || cs.isWideGamutRGB ? p3 : srgb)
  let cp: UInt16 = custom ? 2 : (space == p3 ? 12 : 1)
  image.pointee.colorPrimaries = cp
  image.pointee.transferCharacteristics = custom ? 2 : 13
  image.pointee.matrixCoefficients = 1
  if !photo.hdr, let icc = space.copyICCData() as Data? {
    try icc.withUnsafeBytes {
      try check(avifImageSetProfileICC(image, $0.bindMemory(to: UInt8.self).baseAddress, $0.count))
    }
  }
  let pixels = try Pixels(image)
  try pixels.draw(base, space: space, alpha: photo.alpha)
  try check(avifImageRGBToYUV(image, &pixels.rgb))
  if photo.hdr { try addMap(photo, image, pixels, o) }
  try metadata(photo, image)
  return try encode(image, o)
}
