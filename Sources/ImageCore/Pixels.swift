import Foundation

/// A decoded or processed image in a single, codec-independent working space.
///
/// Pixels are straight-alpha RGBA, 32-bit float, linear light, BT.2020 primaries
/// and D65 white point. `1.0` represents SDR reference white (203 cd/m² for PQ).
/// HDR highlights are represented by values greater than 1.0 instead of being
/// clipped, so the values can be carried through resize and tone mapping without
/// losing headroom.
public struct PixelImage: Sendable, Equatable {
  public var width: Int
  public var height: Int
  /// 4 * width * height floats: R, G, B, A.
  public var rgba: [Float]
  public var hasAlpha: Bool

  public init(width: Int, height: Int, rgba: [Float], hasAlpha: Bool) {
    precondition(width > 0 && height > 0)
    precondition(rgba.count == width * height * 4)
    self.width = width
    self.height = height
    self.rgba = rgba
    self.hasAlpha = hasAlpha
  }

  public init(width: Int, height: Int, hasAlpha: Bool, fill: Float = 0) {
    self.width = width
    self.height = height
    self.rgba = [Float](repeating: fill, count: width * height * 4)
    self.hasAlpha = hasAlpha
  }

  public func pixel(x: Int, y: Int) -> (Float, Float, Float, Float) {
    let i = (y * width + x) * 4
    return (rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3])
  }

  public mutating func setPixel(x: Int, y: Int, r: Float, g: Float, b: Float, a: Float = 1) {
    let i = (y * width + x) * 4
    rgba[i] = r
    rgba[i + 1] = g
    rgba[i + 2] = b
    rgba[i + 3] = a
  }

  /// Maximum linear luminance of the image (Rec.2020 coefficients), ignoring alpha.
  public var peakLuminance: Float {
    var peak: Float = 0
    var i = 0
    let count = width * height
    while i < count {
      let o = i * 4
      let y = 0.2627 * rgba[o] + 0.6780 * rgba[o + 1] + 0.0593 * rgba[o + 2]
      if y > peak { peak = y }
      i += 1
    }
    return peak
  }

  /// Maximum channel value (used for highlight/rolloff calculations).
  public var peakChannel: Float {
    var peak: Float = 0
    var i = 0
    let count = width * height
    while i < count {
      let o = i * 4
      let m = max(rgba[o], max(rgba[o + 1], rgba[o + 2]))
      if m > peak { peak = m }
      i += 1
    }
    return peak
  }

  public func unpremultiply() -> PixelImage {
    guard hasAlpha else { return self }
    var out = self
    let count = width * height
    for i in 0..<count {
      let o = i * 4
      let a = out.rgba[o + 3]
      if a > 0.00001 && a < 0.99999 {
        let inv = 1 / a
        out.rgba[o] *= inv
        out.rgba[o + 1] *= inv
        out.rgba[o + 2] *= inv
      }
    }
    return out
  }
}

/// Gain-map information attached to a decoded image. The reconstructed HDR
/// alternate lives alongside the SDR base in `DecodedImage.alternateHDR`.
public struct GainMapData: Sendable {
  public var info: GainMapInfo
  /// Raw map values in storage order when available (may be subsampled).
  public var mapValues: [Float]?
  public var mapWidth: Int?
  public var mapHeight: Int?

  public init(
    info: GainMapInfo, mapValues: [Float]? = nil, mapWidth: Int? = nil, mapHeight: Int? = nil
  ) {
    self.info = info
    self.mapValues = mapValues
    self.mapWidth = mapWidth
    self.mapHeight = mapHeight
  }
}

public struct DecodedImage: Sendable {
  public var descriptor: ImageDescriptor
  /// Linear BT.2020 image relative to SDR white. For gain-map images this is
  /// the SDR base; for direct HDR this is the HDR image itself.
  public var base: PixelImage
  /// Reconstructed HDR image for gain-map inputs (linear BT.2020 relative to
  /// SDR white). Nil for direct or SDR inputs.
  public var alternateHDR: PixelImage?
  public var gainMap: GainMapData?
  public var metadata: SourceMetadata

  public init(
    descriptor: ImageDescriptor, base: PixelImage, alternateHDR: PixelImage? = nil,
    gainMap: GainMapData? = nil, metadata: SourceMetadata
  ) {
    self.descriptor = descriptor
    self.base = base
    self.alternateHDR = alternateHDR
    self.gainMap = gainMap
    self.metadata = metadata
  }
}
