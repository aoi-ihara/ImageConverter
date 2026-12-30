import CoreGraphics
import Foundation
import ImageCore
import ImageIO
import Testing

@Test func infoJSONIsStableAndExplicitAboutUnknowns() throws {
  let descriptor = ImageDescriptor(
    codec: .png, width: 10, height: 20, bitDepth: 8, alpha: false,
    color: ColorSpaceInfo(name: nil, primaries: .unknown, whitePoint: .unknown, transfer: .unknown),
    dynamicRange: .unknown, hdrRepresentation: .unknown, headroom: nil, headroomStops: nil,
    gainMap: GainMapInfo(), metadata: MetadataInfo(orientation: 1), frameCount: 1, fileSize: nil)
  let data = try InfoJSON.data(for: descriptor)
  let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  let required = [
    "schemaVersion", "codec", "width", "height", "displayWidth", "displayHeight", "bitDepth",
    "alpha", "colorSpace", "transferFunction", "colorPrimaries", "whitePoint", "dynamicRange",
    "hdr", "hdrRepresentation", "headroom", "headroomStops", "iccPresent", "iccSize", "cicp",
    "frameCount", "fileSize", "gainMap", "metadata",
  ]
  for key in required { #expect(object[key] != nil, "missing \\(key)") }
  #expect(object["schemaVersion"] as? Int == 1)
  #expect(object["codec"] as? String == "png")
  #expect(object["colorSpace"] is NSNull)
  #expect(object["hdr"] is NSNull)
  #expect(object["headroom"] is NSNull)
  #expect(object["headroomStops"] is NSNull)
  #expect(object["fileSize"] is NSNull)
  #expect(object["cicp"] is NSNull)
  let gain = try #require(object["gainMap"] as? [String: Any])
  #expect(gain["present"] as? Bool == false)
  for key in ["format", "width", "height", "bitDepth", "headroomStops", "alternateCICP"] {
    #expect(gain[key] is NSNull, "\\(key) should be null")
  }
  let metadata = try #require(object["metadata"] as? [String: Any])
  #expect(metadata["orientation"] as? Int == 1)
  #expect(metadata["exif"] as? Bool == false)

  var known = descriptor
  known.color = ColorSpaceInfo(
    name: "Test", primaries: .bt2020, whitePoint: .d65, transfer: .pq,
    iccProfileSize: 12, cicp: CICP(colorPrimaries: 9, transferCharacteristics: 16, matrixCoefficients: 9))
  known.dynamicRange = .hdr
  known.hdrRepresentation = .isoGainMap
  known.headroom = 4
  known.headroomStops = 2
  known.gainMap = GainMapInfo(
    present: true, format: .iso21496_1, width: 5, height: 6, bitDepth: 8, headroomStops: 1.5,
    baseHeadroomStops: 0, alternateTransfer: .pq, alternatePrimaries: .bt2020,
    alternateCICP: CICP(colorPrimaries: 9, transferCharacteristics: 16, matrixCoefficients: 9))
  known.fileSize = 1234
  let knownObject = try #require(
    JSONSerialization.jsonObject(with: InfoJSON.data(for: known)) as? [String: Any])
  #expect(knownObject["hdr"] as? Bool == true)
  #expect(knownObject["headroom"] as? Double == 4)
  #expect(knownObject["iccPresent"] as? Bool == true)
  let c = try #require(knownObject["cicp"] as? [String: Any])
  #expect(c["colorPrimaries"] as? Int == 9)
  let g = try #require(knownObject["gainMap"] as? [String: Any])
  #expect(g["present"] as? Bool == true)
  #expect(g["format"] as? String == "iso-21496-1")
  #expect(g["headroomStops"] as? Double == 1.5)
  let alternate = try #require(g["alternateCICP"] as? [String: Any])
  #expect(alternate["transferCharacteristics"] as? Int == 16)
}

@Test func receiptKeyIsStableAndIgnoresScheduling() {
  var options = ConversionOptions()
  let base = options.receiptKey
  #expect(base.hasPrefix("v6/"))
  options.threads = 8
  #expect(options.receiptKey == base)
  options.maxPixels = 42
  #expect(options.receiptKey == base)
  options.overwrite = true
  #expect(options.receiptKey == base)
  options.limits.width = 100
  #expect(options.receiptKey != base)
  #expect(options.receiptKey.contains("limits:"))
  options.limits.megapixels = Decimal(string: "2.5")
  #expect(options.receiptKey != base)
  var other = ConversionOptions()
  other.metadata = .web
  #expect(other.receiptKey != base)
  other = ConversionOptions()
  other.gainQuality = 70
  #expect(other.receiptKey != base)
}

@Test func conversionOptionsDetectionAndDefaultQuality() {
  #expect(ConversionOptions.defaultQuality == 75)
  #expect(HDRSettings().quality == 75)

  var base = ConversionOptions()
  #expect(!base.hasConversionOptions)
  base.format = .png
  base.verify = .full
  base.threads = 4
  base.maxPixels = 1000
  base.overwrite = true
  #expect(!base.hasConversionOptions)

  let mutations: [(inout ConversionOptions) -> Void] = [
    { $0.dynamicRange = .sdr },
    { $0.hdrMode = .pq },
    { $0.colorSpace = .srgb },
    { $0.toneMapping = .hable },
    { $0.metadata = .web },
    { $0.limits.width = 100 },
    { $0.quality = 75 },
    { $0.speed = 5 },
    { $0.depth = 8 },
    { $0.yuv = .yuv444 },
    { $0.lossless = true },
    { $0.gainQuality = 80 },
    { $0.gainDepth = 10 },
    { $0.gainYUV = .yuv444 },
    { $0.gainScale = 2 },
  ]
  for mutate in mutations {
    var copy = ConversionOptions()
    mutate(&copy)
    #expect(copy.hasConversionOptions)
  }
}

@Test func metadataFilteringPolicies() {
  let props: [CFString: Any] = [
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: [
      kCGImagePropertyGPSLatitude: 35.5, kCGImagePropertyGPSLatitudeRef: "N",
    ],
    kCGImagePropertyTIFFDictionary: [
      kCGImagePropertyTIFFModel: "Camera", kCGImagePropertyTIFFArtist: "Alice",
      kCGImagePropertyTIFFDateTime: "2023:04:01 10:00:00", kCGImagePropertyTIFFSoftware: "Editor",
    ],
    kCGImagePropertyExifDictionary: [
      kCGImagePropertyExifDateTimeOriginal: "2023:04:01 10:00:00",
      kCGImagePropertyExifMakerNote: Data([1, 2, 3]),
      kCGImagePropertyExifBodySerialNumber: "SERIAL",
      kCGImagePropertyExifUserComment: "private",
      kCGImagePropertyExifExposureTime: 0.01,
      "ImageUniqueID" as CFString: "private-unique-id",
      "PrivateExtension" as CFString: ["nested": ["owner": "sample"]],
    ],
  ]
  let metadata = SourceMetadata(properties: props as NSDictionary)
  #expect(metadata.info.orientation == 6)
  #expect(metadata.info.hasGPS)
  #expect(metadata.info.hasCameraInfo)
  #expect(metadata.info.hasDateTime)
  #expect(metadata.info.hasMakerNote)

  let preserve = metadata.filteredProperties(policy: .preserve)
  #expect(preserve[kCGImagePropertyGPSDictionary] != nil)
  #expect(preserve[kCGImagePropertyExifDictionary] != nil)
  #expect(preserve[kCGImagePropertyOrientation] as? Int == 6)

  let web = metadata.filteredProperties(policy: .web)
  #expect(web[kCGImagePropertyGPSDictionary] == nil)
  #expect(web[kCGImagePropertyOrientation] as? Int == 6)
  let webExif = web[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
  #expect(webExif[kCGImagePropertyExifDateTimeOriginal] == nil)
  #expect(webExif[kCGImagePropertyExifMakerNote] == nil)
  #expect(webExif[kCGImagePropertyExifBodySerialNumber] == nil)
  #expect(webExif[kCGImagePropertyExifUserComment] == nil)
  #expect(webExif[kCGImagePropertyExifExposureTime] != nil)
  #expect(webExif["ImageUniqueID" as CFString] == nil)
  #expect(webExif["PrivateExtension" as CFString] == nil)
  let webTIFF = web[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
  #expect(webTIFF[kCGImagePropertyTIFFArtist] == nil)
  #expect(webTIFF[kCGImagePropertyTIFFDateTime] == nil)
  #expect(webTIFF[kCGImagePropertyTIFFSoftware] == nil)
  #expect(webTIFF[kCGImagePropertyTIFFModel] as? String == "Camera")

  let none = metadata.filteredProperties(policy: .none)
  #expect(none[kCGImagePropertyExifDictionary] == nil)
  #expect(none[kCGImagePropertyGPSDictionary] == nil)
  #expect(none[kCGImagePropertyTIFFDictionary] == nil)
  #expect(none[kCGImagePropertyOrientation] as? Int == 6)
  #expect(metadata.filteredMetadata(policy: .none) == nil)
}

@Test func resolutionLimitsPreserveAspectAndNeverUpscale() {
  let unrestricted = ResolutionLimits()
  #expect(unrestricted.dimensions(400, 200, rotated: false).width == 400)
  let rotated = unrestricted.dimensions(400, 200, rotated: true)
  #expect(rotated.width == 400 && rotated.height == 200)
  let oriented = ResolutionLimits(width: 50, height: 110).dimensions(256, 128, rotated: true)
  #expect(oriented.width == 100 && oriented.height == 50)
  let limits = ResolutionLimits(megapixels: 0.01, width: 90, height: 70, longEdge: 85)
  let size = limits.dimensions(400, 200, rotated: false)
  #expect(size.width <= 90 && size.height <= 70 && max(size.width, size.height) <= 85)
  #expect(Int(size.width) * Int(size.height) <= 10_000)
  #expect(abs(Int(size.width) * 200 - Int(size.height) * 400) <= 400)
  // Upscale requests are ignored.
  #expect(limits.dimensions(20, 10, rotated: false).width == 20)
}

@Test func heifColorPropertiesBelongToThePrimaryItemOnly() throws {
  func box(_ type: String, _ contents: Data) -> Data {
    var length = UInt32(8 + contents.count).bigEndian
    return withUnsafeBytes(of: &length) { Data($0) } + Data(type.utf8) + contents
  }
  let pq = box("colr", Data("nclx".utf8) + Data([0, 9, 0, 16, 0, 9, 128]))
  let sdr = box("colr", Data("nclx".utf8) + Data([0, 1, 0, 13, 0, 1, 128]))
  let profile = try #require(ICCProfile.canonicalData(primaries: .srgb, transfer: .sRGB))
  let pixi = box("pixi", Data([0, 0, 0, 0, 3, 10, 10, 10]))
  let properties = box("ipco", pq + sdr + box("colr", Data("prof".utf8) + profile) + pixi)
  func container(_ index: UInt8) -> Data {
    let primary = box("pitm", Data([0, 0, 0, 0, 0, 7]))
    let associations = box("ipma", Data([
      0, 0, 0, 0, 0, 0, 0, 2, 0, 3, 1, 1, 0, 7, 3, index, 0x83, 4,
    ]))
    return box("meta", Data(repeating: 0, count: 4) + primary + box("iprp", properties + associations))
  }
  let signal = try HEIFColorSignaling(container(2))
  #expect(signal.cicp?.transferCharacteristics == 13)
  #expect(signal.icc == profile)
  #expect(signal.bitDepth == 10)
  let conflict = try HEIFColorSignaling(container(1))
  let color = ColorSpaceInfo(iccProfile: conflict.icc)
  #expect(throws: Failure.self) {
    _ = try ColorSignaling.reconcile(color, cicp: conflict.cicp, container: "HEIC")
  }
  #expect(throws: Failure.self) { _ = try HEIFColorSignaling(container(5)) }
  #expect(throws: Failure.self) { _ = try HEIFColorSignaling(Data(container(2).dropLast())) }
}
