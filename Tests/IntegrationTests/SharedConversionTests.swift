import CoreGraphics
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
