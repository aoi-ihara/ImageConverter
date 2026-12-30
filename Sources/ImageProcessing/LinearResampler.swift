import Foundation
import ImageCore

/// Linear-light separable Lanczos-3 resampling. Working in the linear common
/// representation avoids the darkening/halo differences that occur when SDR
/// gamma-encoded pixels are resampled directly, and preserves HDR headroom
/// beyond 1.0. Alpha is premultiplied only for the filter and restored after.
public enum LinearResampler {
  public static func resize(_ image: PixelImage, width: Int, height: Int) throws -> PixelImage {
    guard width > 0, height > 0 else { throw Failure("invalid resize dimensions") }
    guard width <= image.width, height <= image.height else {
      throw Failure("upscaling is not supported")
    }
    if width == image.width && height == image.height { return image }

    var source = image
    if source.hasAlpha {
      let count = source.width * source.height
      for i in 0..<count {
        let o = i * 4
        let a = source.rgba[o + 3]
        source.rgba[o] *= a
        source.rgba[o + 1] *= a
        source.rgba[o + 2] *= a
      }
    }

    let horizontal = filter(
      source.rgba, srcW: source.width, srcH: source.height, dstW: width, dstH: source.height)
    let vertical = filter(
      horizontal, srcW: width, srcH: source.height, dstW: width, dstH: height)

    var out = PixelImage(width: width, height: height, rgba: vertical, hasAlpha: image.hasAlpha)
    if image.hasAlpha {
      let count = width * height
      for i in 0..<count {
        let o = i * 4
        let a = min(1, max(0, out.rgba[o + 3]))
        out.rgba[o + 3] = a
        if a > 0.00001 && a < 0.99999 {
          let inv = 1 / a
          out.rgba[o] *= inv
          out.rgba[o + 1] *= inv
          out.rgba[o + 2] *= inv
        }
      }
    }
    return out
  }

  private struct Contributor {
    let index: Int
    let weight: Float
  }

  private static func weights(src: Int, dst: Int) -> [[Contributor]] {
    guard src != dst else {
      return (0..<dst).map { [Contributor(index: $0, weight: 1)] }
    }
    let scale = max(1.0, Double(src) / Double(dst))
    let filterScale = scale
    let support = 3.0 * filterScale
    var result = [[Contributor]]()
    result.reserveCapacity(dst)
    for x in 0..<dst {
      let center = (Double(x) + 0.5) * Double(src) / Double(dst) - 0.5
      let minIndex = max(0, Int(floor(center - support + 1)))
      let maxIndex = min(src - 1, Int(ceil(center + support - 1)))
      var entries = [Contributor]()
      var total = 0.0
      for i in minIndex...maxIndex {
        let distance = (Double(i) - center) / filterScale
        let w = lanczos3(distance)
        if w != 0 {
          entries.append(Contributor(index: i, weight: Float(w)))
          total += w
        }
      }
      if total != 0 {
        let inv = Float(1.0 / total)
        for j in entries.indices { entries[j] = Contributor(index: entries[j].index, weight: entries[j].weight * inv) }
      }
      result.append(entries)
    }
    return result
  }

  private static func lanczos3(_ x: Double) -> Double {
    let a = abs(x)
    if a < 1e-9 { return 1 }
    if a >= 3 { return 0 }
    let pi = Double.pi
    return (sin(pi * a) / (pi * a)) * (sin(pi * a / 3) / (pi * a / 3))
  }

  private static func filter(
    _ input: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int
  ) -> [Float] {
    if srcW == dstW && srcH == dstH { return input }
    let horizontalWeights = weights(src: srcW, dst: dstW)
    let verticalWeights = weights(src: srcH, dst: dstH)
    // Horizontal pass (or copy if unchanged).
    var temp: [Float]
    if srcW == dstW {
      temp = input
    } else {
      temp = [Float](repeating: 0, count: dstW * srcH * 4)
      for y in 0..<srcH {
        let srcRow = y * srcW * 4
        let dstRow = y * dstW * 4
        for x in 0..<dstW {
          let ws = horizontalWeights[x]
          var r: Float = 0, g: Float = 0, b: Float = 0, a: Float = 0
          for c in ws {
            let o = srcRow + c.index * 4
            r += input[o] * c.weight
            g += input[o + 1] * c.weight
            b += input[o + 2] * c.weight
            a += input[o + 3] * c.weight
          }
          let o = dstRow + x * 4
          temp[o] = r
          temp[o + 1] = g
          temp[o + 2] = b
          temp[o + 3] = a
        }
      }
    }
    if srcH == dstH { return temp }
    var out = [Float](repeating: 0, count: dstW * dstH * 4)
    for y in 0..<dstH {
      let ws = verticalWeights[y]
      let dstRow = y * dstW * 4
      for x in 0..<dstW {
        var r: Float = 0, g: Float = 0, b: Float = 0, a: Float = 0
        for c in ws {
          let o = (c.index * dstW + x) * 4
          r += temp[o] * c.weight
          g += temp[o + 1] * c.weight
          b += temp[o + 2] * c.weight
          a += temp[o + 3] * c.weight
        }
        let o = dstRow + x * 4
        out[o] = r
        out[o + 1] = g
        out[o + 2] = b
        out[o + 3] = a
      }
    }
    return out
  }
}
