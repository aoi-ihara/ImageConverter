import CoreGraphics
import CoreImage
import Foundation
import ImageCore

public enum ImageConversion {
  // Shared context: no intermediate caching to keep peak memory bounded.
  public static let ciContext = CIContext(options: [.cacheIntermediates: false])

  /// Render any CGImage (SDR, PQ, HLG, ICC-based, gain-map reconstruction)
  /// into the linear BT.2020 working representation while keeping HDR values
  /// above SDR white whenever the source has them.
  public static func renderCGImageToLinear(
    _ image: CGImage, hasAlpha: Bool
  ) throws -> PixelImage {
    guard
      let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
    else { throw Failure("linear BT.2020 color space unavailable") }
    let width = image.width
    let height = image.height
    guard width > 0, height > 0, width <= Int.max / (height * 4) else {
      throw Failure("invalid image dimensions")
    }
    let ci = CIImage(cgImage: image)
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    var pixels = [Float](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes { buffer in
      ciContext.render(
        ci, toBitmap: buffer.baseAddress!, rowBytes: width * 16, bounds: bounds,
        format: .RGBAf, colorSpace: linearSpace)
    }
    // Core Image/ColorSync matrix conversions of saturated colors can leave
    // tiny negative linear components (well below one code value in practice).
    // Clamp to physical light while keeping HDR values above SDR white.
    for i in 0..<(width * height) {
      let o = i * 4
      if pixels[o] < 0 { pixels[o] = 0 }
      if pixels[o + 1] < 0 { pixels[o + 1] = 0 }
      if pixels[o + 2] < 0 { pixels[o + 2] = 0 }
    }
    var result = PixelImage(width: width, height: height, rgba: pixels, hasAlpha: hasAlpha)
    if hasAlpha { result = result.unpremultiply() }
    return result
  }

  public static func cgColorSpace(
    primaries: ColorPrimaries, transfer: TransferFunction, iccProfile: Data? = nil
  ) -> CGColorSpace? {
    if let iccProfile, let space = CGColorSpace(iccData: iccProfile as CFData) {
      return space
    }
    switch (primaries, transfer) {
    case (.srgb, .sRGB), (.srgb, .bt709):
      return CGColorSpace(name: CGColorSpace.sRGB)
    case (.srgb, .linear):
      return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    case (.displayP3, .sRGB), (.displayP3, .bt709):
      return CGColorSpace(name: CGColorSpace.displayP3)
    case (.displayP3, .linear):
      return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    case (.displayP3, .pq):
      return CGColorSpace(name: CGColorSpace.displayP3_PQ)
    case (.displayP3, .hlg):
      return CGColorSpace(name: CGColorSpace.displayP3_HLG)
    case (.bt2020, .sRGB), (.bt2020, .bt709):
      return CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma)
    case (.bt2020, .linear):
      return CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
    case (.bt2020, .pq):
      return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
    case (.bt2020, .hlg):
      return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
    case (.srgb, .pq):
      return CGColorSpace(name: CGColorSpace.itur_709_PQ)
    case (.srgb, .hlg):
      return CGColorSpace(name: CGColorSpace.itur_709_HLG)
    case (_, .pq):
      return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
    case (_, .hlg):
      return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
    default:
      return CGColorSpace(name: CGColorSpace.sRGB)
    }
  }

  /// Encode the linear working image to an SDR/HDR CGImage in the requested
  /// color space. HDR PQ values are kept on the full PQ scale; no clamp to
  /// SDR white is performed.
  public static func makeCGImage(
    from image: PixelImage, primaries: ColorPrimaries, transfer: TransferFunction,
    bitDepth: Int, iccProfile: Data? = nil
  ) throws -> CGImage {
    let bits = bitDepth <= 8 ? 8 : 16
    guard
      let space = cgColorSpace(primaries: primaries, transfer: transfer, iccProfile: iccProfile)
    else { throw Failure("output color space unavailable") }
    let width = image.width
    let height = image.height
    let count = width * height
    if primaries == .unknown || primaries == .other {
      // Unknown/custom ICC: let Core Image perform the color conversion into the
      // ICC profile and render an encoded 16-bit RGBA image.
      let linear = try makeLinearFloatCGImage(image)
      let ci = CIImage(cgImage: linear)
      guard
        let out = ciContext.createCGImage(
          ci, from: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA16,
          colorSpace: space)
      else { throw Failure("Core Image profile conversion failed") }
      return out
    }

    let use8 = bits == 8
    let maxValue: Float = use8 ? 255 : 65535
    let hasAlpha = image.hasAlpha
    if use8 {
      let channels = hasAlpha ? 4 : 3
      var bytes = [UInt8](repeating: 0, count: count * channels)
      for i in 0..<count {
        let s = i * 4
        let d = i * channels
        let encoded = ColorMath.encodeRGB(
          image.rgba[s], image.rgba[s + 1], image.rgba[s + 2],
          primaries: primaries, transfer: transfer)
        bytes[d] = UInt8(max(0, min(255, (encoded.0 * maxValue).rounded())))
        bytes[d + 1] = UInt8(max(0, min(255, (encoded.1 * maxValue).rounded())))
        bytes[d + 2] = UInt8(max(0, min(255, (encoded.2 * maxValue).rounded())))
        if hasAlpha {
          bytes[d + 3] = UInt8(max(0, min(255, (image.rgba[s + 3] * maxValue).rounded())))
        }
      }
      let data = Data(bytes)
      guard
        let provider = CGDataProvider(data: data as CFData),
        let cg = CGImage(
          width: width, height: height, bitsPerComponent: 8, bitsPerPixel: channels * 8,
          bytesPerRow: width * channels, space: space,
          bitmapInfo: CGBitmapInfo(
            rawValue: hasAlpha ? CGImageAlphaInfo.last.rawValue : CGImageAlphaInfo.none.rawValue),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      else { throw Failure("CGImage creation failed") }
      return cg
    } else {
      let channels = hasAlpha ? 4 : 3
      var words = [UInt16](repeating: 0, count: count * channels)
      for i in 0..<count {
        let s = i * 4
        let d = i * channels
        let encoded = ColorMath.encodeRGB(
          image.rgba[s], image.rgba[s + 1], image.rgba[s + 2],
          primaries: primaries, transfer: transfer)
        words[d] = UInt16(max(0, min(65535, (encoded.0 * maxValue).rounded())))
        words[d + 1] = UInt16(max(0, min(65535, (encoded.1 * maxValue).rounded())))
        words[d + 2] = UInt16(max(0, min(65535, (encoded.2 * maxValue).rounded())))
        if hasAlpha {
          words[d + 3] = UInt16(max(0, min(65535, (image.rgba[s + 3] * maxValue).rounded())))
        }
      }
      let data = words.withUnsafeBytes { Data($0) }
      let bitmapInfo =
        hasAlpha
        ? CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        : CGBitmapInfo.byteOrder16Little.rawValue
      guard
        let provider = CGDataProvider(data: data as CFData),
        let cg = CGImage(
          width: width, height: height, bitsPerComponent: 16, bitsPerPixel: channels * 16,
          bytesPerRow: width * channels * 2, space: space,
          bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      else { throw Failure("CGImage creation failed") }
      return cg
    }
  }

  public static func makeLinearFloatCGImage(_ image: PixelImage) throws -> CGImage {
    guard
      let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
    else { throw Failure("linear BT.2020 color space unavailable") }
    var floats = image.rgba
    if image.hasAlpha {
      let count = image.width * image.height
      for i in 0..<count {
        let o = i * 4
        let a = floats[o + 3]
        floats[o] *= a
        floats[o + 1] *= a
        floats[o + 2] *= a
      }
    }
    let data = floats.withUnsafeBytes { Data($0) }
    guard
      let provider = CGDataProvider(data: data as CFData),
      let cg = CGImage(
        width: image.width, height: image.height, bitsPerComponent: 32, bitsPerPixel: 128,
        bytesPerRow: image.width * 16, space: space,
        bitmapInfo: CGBitmapInfo(
          rawValue: CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { throw Failure("linear CGImage creation failed") }
    return cg
  }
}

extension ImageConversion {
  /// Render linear working pixels into encoded 16-bit RGBA in an arbitrary ICC
  /// profile (or the requested primaries/transfer for unknown profiles).
  public static func renderEncodedRGBA16(
    _ image: PixelImage, iccProfile: Data, primaries: ColorPrimaries,
    transfer: TransferFunction
  ) throws -> [UInt16] {
    guard
      let iccSpace = CGColorSpace(iccData: iccProfile as CFData)
    else { throw Failure("invalid ICC profile") }
    let linear = try makeLinearFloatCGImage(image)
    let ci = CIImage(cgImage: linear)
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    var words = [UInt16](repeating: 0, count: image.width * image.height * 4)
    words.withUnsafeMutableBytes { buffer in
      ciContext.render(
        ci, toBitmap: buffer.baseAddress!, rowBytes: image.width * 8, bounds: bounds,
        format: .RGBA16, colorSpace: iccSpace)
    }
    if image.hasAlpha {
      let count = image.width * image.height
      for i in 0..<count {
        let o = i * 4
        let a = Int(words[o + 3])
        if a > 0 && a < 65535 {
          words[o] = UInt16(min(65535, Int(words[o]) * 65535 / a))
          words[o + 1] = UInt16(min(65535, Int(words[o + 1]) * 65535 / a))
          words[o + 2] = UInt16(min(65535, Int(words[o + 2]) * 65535 / a))
        }
      }
    }
    return words
  }
}
