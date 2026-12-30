import CAVIF
import Foundation
import ImageIO

func log(_ message: String) {
  FileHandle.standardError.write(Data((message + "\n").utf8))
}
let usage = """
  avifconverter convert INPUT -o OUTPUT | batch DIR -o DIR | info INPUT
  Use - for stdin/stdout with convert.
  --quality 64 --speed 5 --depth 10 --yuv 420
  --gain-quality 80 --gain-depth 10 --gain-yuv 444 --gain-scale 2
  --hdr-mode auto|gainmap|pq --verify header|full --jobs N --threads N
  convert/batch: preserve resolution by default. Combine optional limits to downscale only:
  --max-megapixels MP (decimal, minimum 0.000001, 1 MP = 1,000,000 pixels)
  --max-width PX --max-height PX --max-long-edge PX (positive integers, displayed orientation)
  Preserve aspect ratio and apply all limits together. No upscaling.
  The separate memory safety limit applies to the original input and rejects oversized images.
  """
func describe(_ data: Data) throws {
  if isAVIF(data) {
    try readAVIF(data, full: false, threads: 1) { ptr, alpha in
      let i = ptr.pointee
      print(
        "AVIF \(i.width)x\(i.height) depth=\(i.depth) alpha=\(alpha) CICP=\(i.colorPrimaries)/\(i.transferCharacteristics)/\(i.matrixCoefficients) ICC=\(i.icc.size) Exif=\(i.exif.size) XMP=\(i.xmp.size) transforms=\(i.transformFlags) irot=\(i.irot.angle) imir=\(i.imir.axis) HDR=\(i.gainMap != nil || [16,18].contains(i.transferCharacteristics))"
      )
      if let g = i.gainMap?.pointee, let plane = g.image?.pointee {
        print(
          "ISO gain map \(plane.width)x\(plane.height) depth=\(plane.depth) alternate=\(g.altColorPrimaries)/\(g.altTransferCharacteristics) headroom(log2)=\(g.alternateHdrHeadroom.n)/\(g.alternateHdrHeadroom.d)"
        )
      }
    }
  } else {
    let p = try Photo(data)
    let i = p.original
    print(
      "\(i.width)x\(i.height) depth=\(p.properties[kCGImagePropertyDepth] ?? i.bitsPerComponent) alpha=\(p.alpha) color=\(p.properties[kCGImagePropertyProfileName] as? String ?? i.colorSpace?.name as String? ?? "unknown") ICC=\(i.colorSpace?.copyICCData().map { CFDataGetLength($0) } ?? 0) orientation=\(p.orientation) HDR=\(p.hdr) gain=\(p.map ?? "none") headroom=\(i.contentHeadroom) Exif=\(p.properties[kCGImagePropertyExifDictionary] != nil) metadata=\(CGImageSourceCopyMetadataAtIndex(p.source,0,nil) != nil)"
    )
  }
}
func run(_ args: [String]) async throws {
  guard args.count >= 2, ["info", "convert", "batch"].contains(args[0]), args.count % 2 == 0 else {
    throw Failure(usage)
  }
  let cpu = ProcessInfo.processInfo.activeProcessorCount
  var jobs = args[0] == "batch" ? min(cpu, 2) : 1
  var o = Settings()
  var output: String?
  o.threads = 0
  for k in stride(from: 2, to: args.count, by: 2) {
    let key = args[k]
    let v = args[k + 1]
    let invalid = Failure("invalid option \(key) \(v)")
    func number(_ range: ClosedRange<Int>) throws -> Int {
      guard let n = Int(v), range.contains(n) else { throw invalid }
      return n
    }
    func depth() throws -> UInt32 {
      guard let n = UInt32(v), [8, 10, 12].contains(n) else { throw invalid }
      return n
    }
    func format() throws -> avifPixelFormat {
      switch v {
      case "420": return AVIF_PIXEL_FORMAT_YUV420
      case "422": return AVIF_PIXEL_FORMAT_YUV422
      case "444": return AVIF_PIXEL_FORMAT_YUV444
      case "400" where key == "--gain-yuv": return AVIF_PIXEL_FORMAT_YUV400
      default: throw invalid
      }
    }
    switch key {
    case "-o": output = v
    case "--jobs" where args[0] == "batch": jobs = try number(1...cpu)
    case "--threads": o.threads = Int32(try number(1...cpu))
    case "--quality": o.quality = Int32(try number(0...100))
    case "--gain-quality": o.gainQuality = Int32(try number(0...100))
    case "--speed": o.speed = Int32(try number(0...10))
    case "--depth": o.depth = try depth()
    case "--gain-depth": o.gainDepth = try depth()
    case "--yuv": o.format = try format()
    case "--gain-yuv": o.gainFormat = try format()
    case "--gain-scale": o.scale = UInt32(try number(1...64))
    case "--max-width" where args[0] != "info": o.limits.width = try number(1...Int.max)
    case "--max-height" where args[0] != "info": o.limits.height = try number(1...Int.max)
    case "--max-long-edge" where args[0] != "info": o.limits.longEdge = try number(1...Int.max)
    case "--max-megapixels" where args[0] != "info":
      guard v.wholeMatch(of: #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil,
        let mp = Decimal(string: v, locale: Locale(identifier: "en_US_POSIX")),
        mp >= 0.000001, mp <= Decimal.greatestFiniteMagnitude / 1_000_000
      else { throw invalid }
      o.limits.megapixels = mp
    case "--hdr-mode":
      guard let mode = HDRMode(rawValue: v) else { throw invalid }
      o.hdrMode = mode
    case "--verify" where ["header", "full"].contains(v): o.full = v == "full"
    default: throw invalid
    }
  }
  // Budget 96 bytes per pixel per active worker, reserving half of RAM for the OS and codec overhead.
  o.maxPixels = min(o.maxPixels, Int(ProcessInfo.processInfo.physicalMemory) / 192 / jobs)
  if o.threads == 0 { o.threads = Int32(max(1, cpu / jobs)) }
  guard Int(o.threads) * jobs <= cpu else { throw Failure("jobs × threads exceeds CPU count") }
  let input = URL(fileURLWithPath: args[1])
  if args[0] == "info" { return try describe(Data(contentsOf: input)) }
  guard let output else { throw Failure(usage) }
  let dest = URL(fileURLWithPath: output)
  if args[0] == "batch" {
    guard output != "-", args[1] != "-" else { throw Failure(usage) }
    return try await batch(input, dest, o, jobs)
  }
  let data =
    try args[1] == "-" ? FileHandle.standardInput.readToEnd() ?? Data() : Data(contentsOf: input)
  let result = try convert(data, o)
  if output == "-" {
    try FileHandle.standardOutput.write(contentsOf: result)
  } else {
    try publish(result, dest, nil)
  }
}
if CommandLine.arguments.dropFirst().first == "--help" {
  print(usage)
} else {
  do { try await run(Array(CommandLine.arguments.dropFirst())) } catch {
    log("error: \(error)")
    exit(1)
  }
}
