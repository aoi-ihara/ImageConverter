import CoreGraphics
import CoreImage
import Foundation
import ImageCore
import ImageDecoders
@testable import ImageConverterKit
import Testing

@Test func sharedDecodeMatchesIndependentConversions() throws {
  let source = try fixture(CGColorSpace.displayP3, jpeg: true)
  let session = try ImageConverterEngine.SharedInput(source, maxPixels: 1_000_000)
  for width in [32, 80, 32] {
    for codec in [Codec.png, .jpeg, .avif, .heic] {
      var options = ConversionOptions()
      options.format = codec
      options.verify = .full
      options.limits.width = width
      options.metadata = .web
      if codec == .jpeg || codec == .png {
        options.dynamicRange = .sdr
        options.colorSpace = .srgb
      }
      if codec == .avif { options.speed = 6 }
      let independent = try ImageConverterEngine.convert(source, options: options)
      let shared = try session.convert(options: options).data
      let expected = try ImageDecoders.decode(independent)
      let actual = try ImageDecoders.decode(shared)
      #expect(actual.descriptor.displayWidth == expected.descriptor.displayWidth)
      #expect(actual.descriptor.displayHeight == expected.descriptor.displayHeight)
      #expect(actual.descriptor.color.primaries == expected.descriptor.color.primaries)
      #expect(actual.descriptor.color.transfer == expected.descriptor.color.transfer)
      #expect(actual.descriptor.orientation == expected.descriptor.orientation)
      #expect(actual.base.rgba == expected.base.rgba)
    }
  }
}

@Test func sharedHDRRenditionsMatchIndependentConversions() throws {
  let context = CIContext()
  let base = try #require(CIImage(data: fixture(CGColorSpace.displayP3)))
  let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2])
  for name in [CGColorSpace.itur_2100_PQ, CGColorSpace.itur_2100_HLG, CGColorSpace.displayP3] {
    let space = try #require(CGColorSpace(name: name))
    let input = try #require(
      name == CGColorSpace.displayP3
        ? context.heifRepresentation(of: base, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright])
        : context.heif10Representation(of: bright, colorSpace: space))
    let session = try ImageConverterEngine.SharedInput(input, maxPixels: 1_000_000)
    #expect(session.descriptor.isHDR)
    for width in [32, 80] {
      for codec in [Codec.png, .avif, .heic, .jpeg] {
        var options = ConversionOptions()
        options.format = codec
        options.verify = .full
        options.limits.width = width
        options.metadata = .web
        if codec == .png || codec == .jpeg {
          options.dynamicRange = .sdr
          options.colorSpace = .srgb
        }
        if codec == .avif { options.speed = 6 }
        let expected = try ImageDecoders.decode(ImageConverterEngine.convert(input, options: options))
        let actual = try ImageDecoders.decode(session.convert(options: options).data)
        #expect(actual.descriptor.dynamicRange == expected.descriptor.dynamicRange)
        #expect(actual.descriptor.hdrRepresentation == expected.descriptor.hdrRepresentation)
        #expect(actual.descriptor.color.primaries == expected.descriptor.color.primaries)
        #expect(actual.descriptor.color.transfer == expected.descriptor.color.transfer)
        #expect(actual.descriptor.gainMap.present == expected.descriptor.gainMap.present)
        #expect(actual.descriptor.displayWidth == expected.descriptor.displayWidth)
        #expect(abs(actual.base.peakChannel - expected.base.peakChannel) < 0.02)
        #expect(abs((actual.alternateHDR?.peakChannel ?? 0) - (expected.alternateHDR?.peakChannel ?? 0)) < 0.02)
      }
    }
  }
}
