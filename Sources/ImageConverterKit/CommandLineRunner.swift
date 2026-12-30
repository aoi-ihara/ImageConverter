import Foundation
import ImageCore
import ImageDecoders
import ImageEncoders
import ImageVerification

public enum ImageConverterCLI {
  public static let usage = """
    imageconverter convert INPUT -o OUTPUT | batch DIR -o DIR | info INPUT [--json] | verify INPUT
    Commands: convert, batch, info, verify. Use - for stdin/stdout with convert (and stdin for info/verify).
    Output format: --format avif|heic|png|jpeg (default: infer from OUTPUT for convert, avif for batch).
    Tone/color: --dynamic-range preserve|hdr|sdr --hdr-mode auto|pq|hlg|gainmap
      --color-space preserve|srgb|display-p3|bt2020 --tone-mapping reference-white|reinhard|hable
    Privacy: --metadata preserve|web|none (default preserve)
    AVIF/codec: --quality 0..100 --speed 0..10 --depth 8|10|12|16 --yuv 420|422|444
      --lossless [true|false] --gain-quality 0..100 --gain-depth 8|10|12
      --gain-yuv 400|420|422|444 --gain-scale 1..64 (gain-* require AVIF gain map output)
    Output verification: --verify header|full (default header)
    Execution: --threads N (convert/batch) --jobs N (batch only)
    Resolution limits (downscale only, aspect preserved, display orientation):
      --max-width PX --max-height PX --max-long-edge PX --max-megapixels MP
      (MP accepts decimals with minimum 0.000001; 1 MP = 1,000,000 pixels)
    Encoders: AVIF (8/10/12-bit, alpha, PQ/HLG/ISO gain map), HEIC (8/10-bit, PQ),
      PNG (8/16-bit, PQ), JPEG (8-bit SDR). TIFF and WebP are decode-only.
    """

  public static func run(_ args: [String]) async throws {
    guard let command = args.first else { throw Failure(usage) }
    if command == "--help" || command == "-h" {
      print(usage)
      return
    }
    guard ["convert", "batch", "info", "verify"].contains(command) else {
      throw Failure(usage)
    }
    let cpu = ProcessInfo.processInfo.activeProcessorCount
    var options = ConversionOptions()
    options.threads = 1
    var inputPath: String?
    var outputPath: String?
    var json = false
    var jobs = command == "batch" ? min(cpu, 2) : 1
    var threadsExplicit: Int?
    var index = 1
    let conversionCommand = command == "convert" || command == "batch"

    func invalid(_ key: String, _ value: String) -> Failure {
      Failure("invalid option \(key) \(value)")
    }
    func requireConversion(_ key: String, _ value: String) throws {
      guard conversionCommand else { throw invalid(key, value) }
    }
    func intValue(_ key: String, _ raw: String, _ range: ClosedRange<Int>) throws -> Int {
      guard let n = Int(raw), range.contains(n) else { throw invalid(key, raw) }
      return n
    }

    while index < args.count {
      let token = args[index]
      if token == "--help" || token == "-h" {
        print(usage)
        return
      }
      if token == "--json" {
        guard command == "info" else { throw invalid(token, "") }
        json = true
        index += 1
        continue
      }
      if token == "--lossless" {
        try requireConversion(token, "")
        if index + 1 < args.count,
          ["true", "false", "1", "0"].contains(args[index + 1].lowercased())
        {
          let value = args[index + 1].lowercased()
          options.lossless = value == "true" || value == "1"
          index += 2
        } else {
          options.lossless = true
          index += 1
        }
        continue
      }
      if token == "-o" {
        guard conversionCommand else { throw invalid(token, "") }
        guard index + 1 < args.count else { throw Failure("missing value for \(token)") }
        outputPath = args[index + 1]
        index += 2
        continue
      }
      guard token.hasPrefix("--") else {
        if inputPath == nil {
          inputPath = token
          index += 1
          continue
        }
        throw Failure("unexpected argument \(token)")
      }
      guard index + 1 < args.count else { throw Failure("missing value for \(token)") }
      let value = args[index + 1]
      index += 2

      switch token {
      case "--format":
        try requireConversion(token, value)
        guard let codec = parseCodec(value) else { throw invalid(token, value) }
        options.format = codec
      case "--dynamic-range":
        try requireConversion(token, value)
        guard let mode = DynamicRangeMode(rawValue: value) else { throw invalid(token, value) }
        options.dynamicRange = mode
      case "--hdr-mode":
        try requireConversion(token, value)
        guard let mode = HDRModeOption(rawValue: value) else { throw invalid(token, value) }
        options.hdrMode = mode
      case "--color-space":
        try requireConversion(token, value)
        guard let mode = ColorSpaceOption(rawValue: value) else { throw invalid(token, value) }
        options.colorSpace = mode
      case "--tone-mapping":
        try requireConversion(token, value)
        guard let method = ToneMappingMethod(rawValue: value) else { throw invalid(token, value) }
        options.toneMapping = method
      case "--metadata":
        try requireConversion(token, value)
        guard let policy = MetadataPolicy(rawValue: value) else { throw invalid(token, value) }
        options.metadata = policy
      case "--quality":
        try requireConversion(token, value)
        options.quality = Double(try intValue(token, value, 0...100))
      case "--speed":
        try requireConversion(token, value)
        options.speed = try intValue(token, value, 0...10)
      case "--depth":
        try requireConversion(token, value)
        options.depth = try intValue(token, value, 8...16)
        guard [8, 10, 12, 16].contains(options.depth!) else { throw invalid(token, value) }
      case "--yuv":
        try requireConversion(token, value)
        guard let yuv = parseYUV(value, allow400: false) else { throw invalid(token, value) }
        options.yuv = yuv
      case "--gain-quality":
        try requireConversion(token, value)
        options.gainQuality = Double(try intValue(token, value, 0...100))
      case "--gain-depth":
        try requireConversion(token, value)
        options.gainDepth = try intValue(token, value, 8...12)
        guard [8, 10, 12].contains(options.gainDepth!) else { throw invalid(token, value) }
      case "--gain-yuv":
        try requireConversion(token, value)
        guard let yuv = parseYUV(value, allow400: true) else { throw invalid(token, value) }
        options.gainYUV = yuv
      case "--gain-scale":
        try requireConversion(token, value)
        options.gainScale = try intValue(token, value, 1...64)
      case "--max-width":
        try requireConversion(token, value)
        options.limits.width = try intValue(token, value, 1...Int.max)
      case "--max-height":
        try requireConversion(token, value)
        options.limits.height = try intValue(token, value, 1...Int.max)
      case "--max-long-edge":
        try requireConversion(token, value)
        options.limits.longEdge = try intValue(token, value, 1...Int.max)
      case "--max-megapixels":
        try requireConversion(token, value)
        guard value.wholeMatch(of: #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil,
          let mp = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
          mp >= 0.000001, mp <= Decimal.greatestFiniteMagnitude / 1_000_000
        else { throw invalid(token, value) }
        options.limits.megapixels = mp
      case "--verify":
        guard command == "verify" || conversionCommand else { throw invalid(token, value) }
        guard let mode = VerificationMode(rawValue: value) else { throw invalid(token, value) }
        options.verify = mode
      case "--threads":
        try requireConversion(token, value)
        threadsExplicit = try intValue(token, value, 1...cpu)
      case "--jobs":
        guard command == "batch" else { throw invalid(token, value) }
        jobs = try intValue(token, value, 1...cpu)
      default:
        throw invalid(token, value)
      }
    }

    guard let inputPath, !inputPath.isEmpty else { throw Failure(usage) }
    if conversionCommand {
      guard let outputPath, !outputPath.isEmpty else { throw Failure(usage) }
      if command == "batch", inputPath == "-" || outputPath == "-" {
        throw Failure(usage)
      }
    } else if outputPath != nil {
      throw Failure(usage)
    }

    var explicitFormat: Codec?
    if command == "convert", let outputPath, outputPath != "-" {
      let ext = URL(fileURLWithPath: outputPath).pathExtension.lowercased()
      if let explicit = options.format {
        // Validate option/format compatibility inside the engine first so the
        // most specific diagnostic wins; the extension mismatch is enforced
        // before any bytes are published below.
        explicitFormat = explicit
      } else {
        guard !ext.isEmpty, let inferred = parseCodec(ext) else {
          throw Failure(
            "cannot infer output format from extension \(ext.isEmpty ? "(none)" : ".\(ext)"); specify --format or use a supported extension")
        }
        options.format = inferred
      }
    }

    let threads = threadsExplicit ?? max(1, cpu / jobs)
    guard threads * jobs <= cpu else { throw Failure("jobs × threads exceeds CPU count") }
    options.threads = threads
    let memoryBudget = max(1, Int(ProcessInfo.processInfo.physicalMemory) / 192 / jobs)
    options.maxPixels = min(100_000_000, memoryBudget)

    if command == "info" {
      let data = try readInput(inputPath)
      let descriptor = try ImageConverterEngine.describe(data, maxPixels: options.maxPixels)
      if json {
        try writeStdout(try InfoJSON.string(for: descriptor))
      } else {
        print(describe(descriptor))
      }
      return
    }
    if command == "verify" {
      let data = try readInput(inputPath)
      let report = try ImageVerification.verify(
        data, mode: options.verify, maxPixels: options.maxPixels, threads: threads)
      let d = report.descriptor
      print(
        "ok \(d.codec.displayName) \(d.width)x\(d.height) depth=\(d.bitDepth) alpha=\(d.alpha) hdr=\(d.isHDR) mode=\(report.mode.rawValue) full=\(report.fullDecodePassed)"
      )
      return
    }
    if command == "batch" {
      try await ImageConverterBatch.run(
        input: URL(fileURLWithPath: inputPath), output: URL(fileURLWithPath: outputPath!),
        options: options, jobs: jobs)
      return
    }
    let data = try readInput(inputPath)
    let result = try ImageConverterEngine.convert(data, options: options)
    if outputPath == "-" {
      try writeStdout(result)
    } else {
      let outputURL = URL(fileURLWithPath: outputPath!)
      if let explicitFormat {
        let ext = outputURL.pathExtension.lowercased()
        guard !ext.isEmpty, allowedExtensions(for: explicitFormat).contains(ext) else {
          throw Failure(
            "output extension \(ext.isEmpty ? "(none)" : ".\(ext)") does not match --format \(explicitFormat.rawValue)"
          )
        }
      }
      try publish(result, to: outputURL, receipt: nil)
    }
  }

  private static func parseCodec(_ value: String) -> Codec? {
    switch value.lowercased() {
    case "avif": return .avif
    case "heic": return .heic
    case "heif": return .heif
    case "png": return .png
    case "jpeg", "jpg": return .jpeg
    case "tiff", "tif": return .tiff
    case "webp": return .webp
    default: return nil
    }
  }

  private static func allowedExtensions(for codec: Codec) -> Set<String> {
    switch codec {
    case .avif: return ["avif"]
    case .heic: return ["heic", "heif"]
    case .png: return ["png"]
    case .jpeg: return ["jpg", "jpeg"]
    case .tiff: return ["tif", "tiff"]
    case .webp: return ["webp"]
    case .heif: return ["heif"]
    case .unknown: return []
    }
  }

  private static func parseYUV(_ value: String, allow400: Bool) -> YUVFormat? {
    switch value {
    case "420": return .yuv420
    case "422": return .yuv422
    case "444": return .yuv444
    case "400" where allow400: return .yuv400
    default: return nil
    }
  }

  private static func readInput(_ path: String) throws -> Data {
    if path == "-" {
      return try FileHandle.standardInput.readToEnd() ?? Data()
    }
    return try Data(contentsOf: URL(fileURLWithPath: path))
  }

  private static func writeStdout(_ data: Data) throws {
    try FileHandle.standardOutput.write(contentsOf: data)
  }

  private static func writeStdout(_ string: String) throws {
    try writeStdout(Data(string.utf8))
  }

  public static func describe(_ d: ImageDescriptor) -> String {
    var lines: [String] = []
    let gain = d.gainMap
    let cicp =
      d.color.cicp.map {
        "\($0.colorPrimaries.map(String.init) ?? "null")/\($0.transferCharacteristics.map(String.init) ?? "null")/\($0.matrixCoefficients.map(String.init) ?? "null")"
      } ?? "unknown"
    lines.append(
      "\(d.codec.displayName) \(d.width)x\(d.height) display=\(d.displayWidth)x\(d.displayHeight) depth=\(d.bitDepth) alpha=\(d.alpha)"
    )
    lines.append(
      "color=\(d.color.name ?? "unknown") primaries=\(d.color.primaries.rawValue) transfer=\(d.color.transfer.rawValue) white=\(d.color.whitePoint.rawValue) CICP=\(cicp) ICC=\(d.color.iccProfileSize)"
    )
    lines.append(
      "dynamicRange=\(d.dynamicRange.rawValue) hdr=\(d.isHDR) representation=\(d.hdrRepresentation.rawValue) headroom=\(d.headroom.map { String($0) } ?? "unknown") headroomStops=\(d.headroomStops.map { String($0) } ?? "unknown")"
    )
    lines.append(
      "gainMap=\(gain.present ? (gain.format?.rawValue ?? "present") : "none")\(gain.present ? " \(gain.width.map(String.init) ?? "?")x\(gain.height.map(String.init) ?? "?") depth=\(gain.bitDepth.map(String.init) ?? "?") stops=\(gain.headroomStops.map { String($0) } ?? "unknown")" : "")"
    )
    lines.append(
      "metadata: orientation=\(d.metadata.orientation) exif=\(d.metadata.hasEXIF) xmp=\(d.metadata.hasXMP) gps=\(d.metadata.hasGPS) camera=\(d.metadata.hasCameraInfo) date=\(d.metadata.hasDateTime) makerNote=\(d.metadata.hasMakerNote) thumbnail=\(d.metadata.hasThumbnail)"
    )
    return lines.joined(separator: "\n")
  }
}
