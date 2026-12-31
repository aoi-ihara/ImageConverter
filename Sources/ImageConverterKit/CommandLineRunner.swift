import Foundation
import ImageCore
import ImageDecoders
import ImageEncoders
import ImageVerification

public struct ParsedCLIArguments: Sendable, Equatable {
  public var command: String
  public var options: ConversionOptions
  public var inputPath: String
  public var outputPath: String?
  public var json: Bool
  public var jobs: Int
  public var quiet: Bool
  public var verbose: Bool
  public var explicitFormat: Codec?

  public init(
    command: String, options: ConversionOptions, inputPath: String, outputPath: String?,
    json: Bool, jobs: Int, quiet: Bool, verbose: Bool, explicitFormat: Codec?
  ) {
    self.command = command
    self.options = options
    self.inputPath = inputPath
    self.outputPath = outputPath
    self.json = json
    self.jobs = jobs
    self.quiet = quiet
    self.verbose = verbose
    self.explicitFormat = explicitFormat
  }
}

public enum ImageConverterCLI {
  public static let usage = """
    imageconverter convert INPUT -o OUTPUT | batch DIR -o DIR | info INPUT [--json] | verify INPUT
    With no options specified, original image characteristics are preserved as closely as possible.
    Commands: convert, batch, info, verify, serve (JSONL multi-output worker). Use - for stdin/stdout with convert (and stdin for info/verify).
    Output format: -f/--format avif|heic|png|jpeg (default: infer from OUTPUT for convert, avif for batch).
    Tone/color: --dynamic-range preserve|hdr|sdr --hdr-mode auto|pq|hlg|gainmap
      --color-space preserve|srgb|display-p3|bt2020 --tone-mapping reference-white|reinhard|hable
    Privacy: --metadata preserve|web|none (default preserve)
    Codec: -q/--quality 0..100 (default 75) -s/--speed 0..10 -d/--depth 8|10|12|16 (default: match input)
      -y/--yuv 420|422|444 (default 444) --lossless [true|false] --gain-quality 0..100 --gain-depth 8|10|12
      --gain-yuv 400|420|422|444 --gain-scale 1..64 (gain-* require AVIF gain map output)
    Output verification: --verify header|full (default header)
    Output & logging: -o OUTPUT --overwrite (-y without a value) --quiet --verbose
    Execution: -t/--threads N (convert/batch) -j/--jobs N (batch only)
    Resolution limits (downscale only, aspect preserved, display orientation):
      --max-width PX --max-height PX --max-long-edge PX --max-megapixels MP
      (MP accepts decimals with minimum 0.000001; 1 MP = 1,000,000 pixels)
    Encoders: AVIF (8/10/12-bit, alpha, PQ/HLG/ISO gain map), HEIC (8/10-bit, PQ),
      PNG (8/16-bit, PQ), JPEG (8-bit SDR). TIFF and WebP are decode-only.
    """

  private static let shortOptionAliases: [String: String] = [
    "-q": "--quality",
    "-s": "--speed",
    "-d": "--depth",
    "-f": "--format",
    "-j": "--jobs",
    "-t": "--threads",
    "-y": "--yuv",
  ]

  public static func normalizedPath(_ url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
  }

  public static func isSamePath(_ input: URL, _ output: URL) -> Bool {
    let a = normalizedPath(input)
    let b = normalizedPath(output)
    if a == b { return true }
    var stA = stat()
    var stB = stat()
    if stat(a, &stA) == 0 && stat(b, &stB) == 0 {
      return stA.st_dev == stB.st_dev && stA.st_ino == stB.st_ino
    }
    return false
  }

  /// Parses CLI arguments without performing I/O. Returns `nil` when `--help` / `-h` is requested.
  public static func parse(_ args: [String]) throws -> ParsedCLIArguments? {
    guard let command = args.first else { throw Failure(usage) }
    if command == "--help" || command == "-h" {
      return nil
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
    var quiet = false
    var verbose = false
    var jobs = command == "batch" ? min(cpu, 2) : 1
    var threadsExplicit: Int?
    var index = 1
    let conversionCommand = command == "convert" || command == "batch"

    func invalid(_ key: String, _ value: String) -> Failure {
      value.isEmpty ? Failure("invalid option \(key)") : Failure("invalid option \(key) \(value)")
    }
    func requireConversion(_ key: String, _ value: String) throws {
      guard conversionCommand else { throw invalid(key, value) }
    }
    func intValue(_ key: String, _ raw: String, _ range: ClosedRange<Int>) throws -> Int {
      guard let n = Int(raw), range.contains(n) else { throw invalid(key, raw) }
      return n
    }

    while index < args.count {
      let rawToken = args[index]
      if rawToken == "--help" || rawToken == "-h" {
        return nil
      }
      var token = shortOptionAliases[rawToken] ?? rawToken
      // Keep the original standalone -y flag, including before an input path.
      if rawToken == "-y" {
        let next = args.dropFirst(index + 1).first
        if let next, !next.hasPrefix("-") {
          if inputPath == nil && parseYUV(next, allow400: false) == nil {
            token = "--overwrite"
          }
        } else {
          token = "--overwrite"
        }
      }
      if token == "--json" {
        guard command == "info" else { throw invalid(rawToken, "") }
        json = true
        index += 1
        continue
      }
      if token == "--overwrite" {
        try requireConversion(rawToken, "")
        options.overwrite = true
        index += 1
        continue
      }
      if token == "--quiet" {
        guard conversionCommand else { throw invalid(rawToken, "") }
        quiet = true
        index += 1
        continue
      }
      if token == "--verbose" {
        guard conversionCommand else { throw invalid(rawToken, "") }
        verbose = true
        index += 1
        continue
      }
      if token == "--lossless" {
        try requireConversion(rawToken, "")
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
        guard conversionCommand else { throw invalid(rawToken, "") }
        guard index + 1 < args.count else { throw Failure("missing value for \(rawToken)") }
        outputPath = args[index + 1]
        index += 2
        continue
      }
      if token != "-", token.hasPrefix("-"), !token.hasPrefix("--") {
        throw invalid(rawToken, "")
      }
      guard token.hasPrefix("--") else {
        if inputPath == nil {
          inputPath = token
          index += 1
          continue
        }
        throw Failure("unexpected argument \(token)")
      }
      guard index + 1 < args.count else { throw Failure("missing value for \(rawToken)") }
      let value = args[index + 1]
      index += 2

      switch token {
      case "--format":
        try requireConversion(rawToken, value)
        guard let codec = parseCodec(value) else { throw invalid(rawToken, value) }
        options.format = codec
      case "--dynamic-range":
        try requireConversion(rawToken, value)
        guard let mode = DynamicRangeMode(rawValue: value) else { throw invalid(rawToken, value) }
        options.dynamicRange = mode
      case "--hdr-mode":
        try requireConversion(rawToken, value)
        guard let mode = HDRModeOption(rawValue: value) else { throw invalid(rawToken, value) }
        options.hdrMode = mode
      case "--color-space":
        try requireConversion(rawToken, value)
        guard let mode = ColorSpaceOption(rawValue: value) else { throw invalid(rawToken, value) }
        options.colorSpace = mode
      case "--tone-mapping":
        try requireConversion(rawToken, value)
        guard let method = ToneMappingMethod(rawValue: value) else { throw invalid(rawToken, value) }
        options.toneMapping = method
      case "--metadata":
        try requireConversion(rawToken, value)
        guard let policy = MetadataPolicy(rawValue: value) else { throw invalid(rawToken, value) }
        options.metadata = policy
      case "--quality":
        try requireConversion(rawToken, value)
        options.quality = Double(try intValue(rawToken, value, 0...100))
      case "--speed":
        try requireConversion(rawToken, value)
        options.speed = try intValue(rawToken, value, 0...10)
      case "--depth":
        try requireConversion(rawToken, value)
        options.depth = try intValue(rawToken, value, 8...16)
        guard [8, 10, 12, 16].contains(options.depth!) else { throw invalid(rawToken, value) }
      case "--yuv":
        try requireConversion(rawToken, value)
        guard let yuv = parseYUV(value, allow400: false) else { throw invalid(rawToken, value) }
        options.yuv = yuv
      case "--gain-quality":
        try requireConversion(rawToken, value)
        options.gainQuality = Double(try intValue(rawToken, value, 0...100))
      case "--gain-depth":
        try requireConversion(rawToken, value)
        options.gainDepth = try intValue(rawToken, value, 8...12)
        guard [8, 10, 12].contains(options.gainDepth!) else { throw invalid(rawToken, value) }
      case "--gain-yuv":
        try requireConversion(rawToken, value)
        guard let yuv = parseYUV(value, allow400: true) else { throw invalid(rawToken, value) }
        options.gainYUV = yuv
      case "--gain-scale":
        try requireConversion(rawToken, value)
        options.gainScale = try intValue(rawToken, value, 1...64)
      case "--max-width":
        try requireConversion(rawToken, value)
        options.limits.width = try intValue(rawToken, value, 1...Int.max)
      case "--max-height":
        try requireConversion(rawToken, value)
        options.limits.height = try intValue(rawToken, value, 1...Int.max)
      case "--max-long-edge":
        try requireConversion(rawToken, value)
        options.limits.longEdge = try intValue(rawToken, value, 1...Int.max)
      case "--max-megapixels":
        try requireConversion(rawToken, value)
        guard value.wholeMatch(of: #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil,
          let mp = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
          mp >= 0.000001, mp <= Decimal.greatestFiniteMagnitude / 1_000_000
        else { throw invalid(rawToken, value) }
        options.limits.megapixels = mp
      case "--verify":
        guard command == "verify" || conversionCommand else { throw invalid(rawToken, value) }
        guard let mode = VerificationMode(rawValue: value) else { throw invalid(rawToken, value) }
        options.verify = mode
      case "--threads":
        try requireConversion(rawToken, value)
        threadsExplicit = try intValue(rawToken, value, 1...cpu)
      case "--jobs":
        guard command == "batch" else { throw invalid(rawToken, value) }
        jobs = try intValue(rawToken, value, 1...cpu)
      default:
        throw invalid(rawToken, value)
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
            "cannot infer output format from extension \(ext.isEmpty ? "(none)" : ".\(ext)"); specify -f/--format or use a supported extension")
        }
        options.format = inferred
      }
    }

    let threads = threadsExplicit ?? max(1, cpu / jobs)
    guard threads * jobs <= cpu else { throw Failure("jobs × threads exceeds CPU count") }
    options.threads = threads
    let memoryBudget = max(1, Int(ProcessInfo.processInfo.physicalMemory) / 192 / jobs)
    options.maxPixels = min(100_000_000, memoryBudget)

    return ParsedCLIArguments(
      command: command, options: options, inputPath: inputPath, outputPath: outputPath,
      json: json, jobs: jobs, quiet: quiet, verbose: verbose, explicitFormat: explicitFormat)
  }

  public static func run(_ args: [String]) async throws {
    if args == ["serve"] {
      try serve()
      return
    }
    guard let parsed = try parse(args) else {
      print(usage)
      return
    }
    let command = parsed.command
    let options = parsed.options
    let inputPath = parsed.inputPath
    let outputPath = parsed.outputPath
    let json = parsed.json
    let jobs = parsed.jobs
    let quiet = parsed.quiet
    let verbose = parsed.verbose
    let explicitFormat = parsed.explicitFormat
    let threads = options.threads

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
        options: options, jobs: jobs, quiet: quiet, verbose: verbose)
      return
    }

    let destination = outputPath!
    let isStdout = destination == "-"
    if inputPath != "-", !isStdout {
      let inputURL = URL(fileURLWithPath: inputPath)
      let outputURL = URL(fileURLWithPath: destination)
      guard !isSamePath(inputURL, outputURL) else {
        throw Failure("input and output refer to the same path: \(normalizedPath(outputURL))")
      }
    }
    if !isStdout, !options.overwrite {
      let outputURL = URL(fileURLWithPath: destination)
      guard !FileManager.default.fileExists(atPath: outputURL.path) else {
        throw Failure(
          "output file already exists: \(outputURL.path) (use -y or --overwrite to replace)")
      }
    }

    let data = try readInput(inputPath)
    let result = try ImageConverterEngine.convertWithResult(data, options: options)
    if isStdout {
      try writeStdout(result.data)
    } else {
      let outputURL = URL(fileURLWithPath: destination)
      if let explicitFormat {
        let ext = outputURL.pathExtension.lowercased()
        guard !ext.isEmpty, allowedExtensions(for: explicitFormat).contains(ext) else {
          throw Failure(
            "output extension \(ext.isEmpty ? "(none)" : ".\(ext)") does not match --format \(explicitFormat.rawValue)"
          )
        }
      }
      try publish(result.data, to: outputURL, receipt: nil, overwrite: options.overwrite)
    }

    if !quiet && (!isStdout || verbose) {
      for notice in result.notices {
        log(notice)
      }
      switch result.action {
      case .copied:
        log("copied (no options)")
      case .converted:
        if result.usedDefaultQuality {
          let q = result.qualityUsed ?? ConversionOptions.defaultQuality
          if verbose, let depth = result.effectiveDepth {
            log("converted (using default quality \(q), depth=\(depth))")
          } else {
            log("converted (quality \(q) default)")
          }
        } else if verbose, let depth = result.effectiveDepth {
          if let q = result.qualityUsed {
            log("converted (quality \(q), depth=\(depth))")
          } else {
            log("converted (depth=\(depth))")
          }
        } else {
          log("converted")
        }
      }
    }
  }

  // Local parent-process protocol: one JSON request and one JSON reply per
  // line. A source is prepared once, then discarded after convert (or reset).
  private struct WorkerRequest: Decodable {
    let operation: String
    let input: String?
    let outputs: [[String]]?
  }

  private struct WorkerOutput: Encodable {
    let ok: Bool
    let error: String?
    let ms: Int
  }

  private struct WorkerReply: Encodable {
    var info: String? = nil
    var results: [WorkerOutput]? = nil
    var error: String? = nil
  }

  private static func serve() throws {
    var source: (path: String, image: ImageConverterEngine.SharedInput)?
    let budget = min(24_000_000, max(1, Int(ProcessInfo.processInfo.physicalMemory) / 384))
    func prepare(_ input: String) throws -> ImageConverterEngine.SharedInput {
      guard input.hasPrefix("/") else { throw Failure("worker requires absolute input paths") }
      let url = URL(fileURLWithPath: input)
      let attributes = try FileManager.default.attributesOfItem(atPath: input)
      guard let size = attributes[.size] as? NSNumber,
        size.int64Value > 0, size.int64Value <= 50 * 1024 * 1024
      else { throw Failure("worker input exceeds byte budget") }
      return try ImageConverterEngine.SharedInput(
        Data(contentsOf: url, options: .mappedIfSafe), maxPixels: budget)
    }
    while let line = readLine() {
      let reply: WorkerReply = autoreleasepool {
        do {
          guard line.utf8.count <= 128 * 1024 else { throw Failure("worker request too large") }
          let request = try JSONDecoder().decode(WorkerRequest.self, from: Data(line.utf8))
          switch request.operation {
          case "reset":
            source = nil
            return WorkerReply()
          case "inspect":
            source = nil
            guard let input = request.input else { throw Failure("missing worker input") }
            let image = try prepare(input)
            source = (input, image)
            return WorkerReply(info: try InfoJSON.string(for: image.descriptor))
          case "convert":
            defer { source = nil }
            guard let input = request.input, let outputs = request.outputs,
              !outputs.isEmpty, outputs.count <= 16
            else { throw Failure("invalid worker conversion request") }
            let image: ImageConverterEngine.SharedInput
            if let source, source.path == input {
              image = source.image
            } else {
              source = nil
              image = try prepare(input)
            }
            let results = outputs.map { arguments -> WorkerOutput in
              let start = ProcessInfo.processInfo.systemUptime
              func elapsed() -> Int {
                Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
              }
              return autoreleasepool {
                do {
                  guard let parsed = try parse(["convert", input] + arguments),
                    let destination = parsed.outputPath, destination.hasPrefix("/"),
                    !parsed.options.overwrite,
                    !isSamePath(URL(fileURLWithPath: input), URL(fileURLWithPath: destination))
                  else { throw Failure("invalid worker output path or options") }
                  let url = URL(fileURLWithPath: destination)
                  guard !FileManager.default.fileExists(atPath: destination),
                    let codec = parsed.options.format,
                    allowedExtensions(for: codec).contains(url.pathExtension.lowercased())
                  else { throw Failure("invalid or existing worker destination") }
                  var options = parsed.options
                  options.maxPixels = min(options.maxPixels, budget)
                  let result = try image.convert(options: options)
                  try publish(result.data, to: url, receipt: nil)
                  return WorkerOutput(ok: true, error: nil, ms: elapsed())
                } catch {
                  return WorkerOutput(ok: false, error: String(describing: error), ms: elapsed())
                }
              }
            }
            return WorkerReply(results: results)
          default:
            throw Failure("unknown worker operation")
          }
        } catch {
          source = nil
          return WorkerReply(error: String(describing: error))
        }
      }
      var data = try JSONEncoder().encode(reply)
      data.append(0x0a)
      try writeStdout(data)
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
