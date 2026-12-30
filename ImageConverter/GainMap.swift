import CAVIF
import CoreImage
import Foundation
import ImageIO

private let hdrContext = CIContext(options: [.cacheIntermediates: false])

private func renderPQ(_ photo: Photo, _ image: Image) throws -> (Pixels, Float) {
  let hdr = try photo.direct ? photo.original : photo.rendition(kCGImageSourceDecodeToHDR)
  guard let cs = hdr.colorSpace,
    CGColorSpaceUsesITUR_2100TF(cs) || hdr.contentHeadroom > 1 || hdr.calculatedContentHeadroom > 1,
    let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
  else { throw Failure("cannot reconstruct HDR") }
  let alternate = try Pixels(image)
  // Render the HDR rendition directly to PQ. Drawing into an integer
  // CGContext can compress highlights even with EDR target headroom set to 0.
  var input = CIImage(cgImage: hdr)
  let bounds = CGRect(x: 0, y: 0, width: Int(image.pointee.width), height: Int(image.pointee.height))
  if input.extent.size != bounds.size {
    let sx = bounds.width / input.extent.width, sy = bounds.height / input.extent.height
    input = input.clampedToExtent().transformed(
      by: CGAffineTransform(scaleX: sx, y: sy), highQualityDownsample: true).cropped(to: bounds)
  }
  hdrContext.render(
    input, toBitmap: alternate.rgb.pixels, rowBytes: Int(alternate.rgb.rowBytes),
    bounds: bounds, format: .RGBA16, colorSpace: pq)
  if photo.alpha { try check(avifRGBImageUnpremultiplyAlpha(&alternate.rgb)) }
  alternate.rgb.ignoreAlpha = photo.alpha ? 0 : 1
  return (alternate, hdr.contentHeadroom)
}

private func pqImage(_ width: UInt32, _ height: UInt32, _ o: Settings) throws -> Image {
  guard o.depth >= 10 else { throw Failure("PQ output requires 10 or 12 bits") }
  guard let image = avifImageCreate(width, height, o.depth, o.format)
  else { throw Failure("PQ image allocation") }
  image.pointee.colorPrimaries = 9
  image.pointee.transferCharacteristics = 16
  image.pointee.matrixCoefficients = 9
  return image
}

func encodePQ(_ photo: Photo, _ o: Settings) throws -> Data {
  let size = photo.dimensions(o.limits)
  let image = try pqImage(size.width, size.height, o)
  defer { avifImageDestroy(image) }
  let (pixels, _) = try renderPQ(photo, image)
  try check(avifImageRGBToYUV(image, &pixels.rgb))
  try metadata(photo, image)
  return try encode(image, o)
}

// Image I/O can return only the base for some AVIF maps. Apply the
// decoded map at its full declared headroom before encoding the PQ image.
func flattenGainMap(_ data: Data, _ o: Settings) throws -> Data {
  try readAVIF(data, full: true, threads: o.threads) { source, alpha in
    guard let map = source.pointee.gainMap, validMap(map) != 0 else { throw Failure("invalid gain map") }
    let h = map.pointee.alternateHdrHeadroom
    let resized = try resizeAVIF(source, o.limits)
    let base = source.pointee
    if resized {
      guard let plane = map.pointee.image else { throw Failure("missing map") }
      let w = min(base.width, plane.pointee.width)
      let h = min(base.height, plane.pointee.height)
      if w != plane.pointee.width || h != plane.pointee.height {
        var diag = avifDiagnostics()
        try check(avifImageScale(plane, w, h, &diag))
      }
    }
    let image = try pqImage(base.width, base.height, o)
    defer { avifImageDestroy(image) }
    var rgb = avifRGBImage()
    avifRGBImageSetDefaults(&rgb, source)
    rgb.depth = 16
    defer { avifRGBImageFreePixels(&rgb) }
    var diag = avifDiagnostics()
    try check(avifImageApplyGainMap(source, map, Float(h.n) / Float(h.d), 9, 16, &rgb, nil, &diag))
    rgb.ignoreAlpha = alpha ? 0 : 1
    try check(avifImageRGBToYUV(image, &rgb))
    try check(avifImageSetMetadataExif(image, base.exif.data, base.exif.size))
    try check(avifImageSetMetadataXMP(image, base.xmp.data, base.xmp.size))
    image.pointee.transformFlags = base.transformFlags
    image.pointee.irot = base.irot
    image.pointee.imir = base.imir
    image.pointee.clap = base.clap
    image.pointee.pasp = base.pasp
    return try encode(image, o)
  }
}

func addMap(_ photo: Photo, _ image: Image, _ base: Pixels, _ o: Settings) throws {
  guard let g = avifGainMapCreate() else { throw Failure("gain map allocation") }
  image.pointee.gainMap = g
  let i = image.pointee
  guard
    let plane = avifImageCreate(
      max(1, i.width / o.scale), max(1, i.height / o.scale), o.gainDepth, o.gainFormat)
  else { throw Failure("gain map allocation") }
  g.pointee.image = plane
  let (alternate, headroom) = try renderPQ(photo, image)
  var diag = avifDiagnostics()
  try check(
    avifRGBImageComputeGainMap(&base.rgb, i.colorPrimaries, 13, &alternate.rgb, 9, 16, g, &diag))
  g.pointee.altColorPrimaries = 9
  g.pointee.altTransferCharacteristics = 16
  g.pointee.altMatrixCoefficients = 9
  g.pointee.altDepth = 10
  g.pointee.altPlaneCount = 3
  // libavif clamps the measured peak to SDR white. A dark scene can still
  // have a gain map and a declared HDR display headroom above that peak.
  if g.pointee.alternateHdrHeadroom.n == 0 {
    guard headroom.isFinite, headroom > 1,
      avifDoubleToUnsignedFraction(log2(Double(headroom)), &g.pointee.alternateHdrHeadroom) != 0
    else { throw Failure("HDR headroom unavailable from both pixels and metadata") }
  }
  try normalizeSDRHeadroom(&g.pointee)
  guard validMap(g) != 0 else { throw Failure("invalid computed HDR gain map") }
}

// Only for maps computed from our bounded, integer sRGB/P3 SDR rendition.
// The peak after conversion to BT.2020 can exceed 1 for saturated colors.
// SDR white is still 0 stops. libavif reverses the gain ratios for a
// brighter base, so check the original direction before setting that value.
func normalizeSDRHeadroom(_ map: inout avifGainMap) throws {
  let base = map.baseHdrHeadroom
  let alternate = map.alternateHdrHeadroom
  guard base.d > 0, alternate.d > 0,
    UInt64(base.n) * UInt64(alternate.d) < UInt64(alternate.n) * UInt64(base.d)
  else { throw Failure("HDR rendition must have greater headroom than the SDR base") }
  map.baseHdrHeadroom = avifUnsignedFraction(n: 0, d: 1)
}

// Scale the decoded planes directly, preserving their range, bit depth and color signaling.
@discardableResult
private func resizeAVIF(_ image: Image, _ limits: ResolutionLimits) throws -> Bool {
  guard limits != ResolutionLimits() else { return false }
  let src = image.pointee
  let rotated = src.transformFlags & AVIF_TRANSFORM_IROT.rawValue != 0 && src.irot.angle % 2 == 1
  let size = limits.dimensions(Int(src.width), Int(src.height), rotated: rotated)
  guard size.width != src.width || size.height != src.height else { return false }
  var diag = avifDiagnostics()
  if src.transformFlags & AVIF_TRANSFORM_CLAP.rawValue != 0 {
    var crop = avifCropRect()
    guard avifCropRectFromCleanApertureBox(&crop, &image.pointee.clap, src.width, src.height, &diag) != 0
    else { throw Failure("invalid clean aperture") }
    func scaled(_ value: UInt32, _ from: UInt32, _ to: UInt32) -> UInt32 {
      UInt32((UInt64(value) * UInt64(to) + UInt64(from / 2)) / UInt64(from))
    }
    crop.x = min(size.width - 1, scaled(crop.x, src.width, size.width))
    crop.y = min(size.height - 1, scaled(crop.y, src.height, size.height))
    crop.width = min(size.width - crop.x, max(1, scaled(crop.width, src.width, size.width)))
    crop.height = min(size.height - crop.y, max(1, scaled(crop.height, src.height, size.height)))
    guard avifCleanApertureBoxFromCropRect(&image.pointee.clap, &crop, size.width, size.height, &diag) != 0
    else { throw Failure("cannot scale clean aperture") }
  }
  try check(avifImageScale(image, size.width, size.height, &diag))
  try updateDimensions(image)
  return true
}

// Keep the decoder alive until the encoder has consumed both sets of planes.
func transcodeAVIF(_ data: Data, _ o: Settings) throws -> Data {
  try readAVIF(data, full: true, threads: o.threads) { image, _ in
    try resizeAVIF(image, o.limits)
    var layers = [(image, o.depth, o.format)]
    if let g = image.pointee.gainMap {
      guard let plane = g.pointee.image else { throw Failure("missing map") }
      let w = max(1, image.pointee.width / o.scale)
      let h = max(1, image.pointee.height / o.scale)
      if plane.pointee.width != w || plane.pointee.height != h {
        var diag = avifDiagnostics()
        try check(avifImageScale(plane, w, h, &diag))
      }
      layers.append((plane, o.gainDepth, o.gainFormat))
    }
    for (ptr, depth, format) in layers {
      if ptr.pointee.depth == depth && ptr.pointee.yuvFormat == format { continue }
      let pixels = try Pixels(ptr)
      try check(avifImageYUVToRGB(ptr, &pixels.rgb))
      pixels.rgb.ignoreAlpha = ptr.pointee.alphaPlane == nil ? 1 : 0
      avifImageFreePlanes(ptr, UInt32(AVIF_PLANES_ALL.rawValue))
      ptr.pointee.depth = depth
      ptr.pointee.yuvFormat = format
      try check(avifImageRGBToYUV(ptr, &pixels.rgb))
    }
    return try encode(image, o)
  }
}
