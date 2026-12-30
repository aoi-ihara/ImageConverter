import CryptoKit
import Foundation
import ImageCore
import ImageEncoders

public func log(_ message: String) {
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

private let receiptAttribute = "com.imageconverter.receipt"

/// Atomically publishes output without ever overwriting an existing path.
/// The optional receipt is stored in an extended attribute on the temporary
/// file before the exclusive rename.
public func publish(_ data: Data, to dest: URL, receipt: Data?) throws {
  let temp = dest.deletingLastPathComponent().appendingPathComponent(
    ".\(UUID().uuidString).partial")
  try data.write(to: temp, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: temp) }
  if let receipt {
    let status = receipt.withUnsafeBytes {
      setxattr(temp.path, receiptAttribute, $0.baseAddress, $0.count, 0, 0)
    }
    guard status == 0 else { throw Failure("cannot store resume receipt") }
  }
  guard renamex_np(temp.path, dest.path, UInt32(RENAME_EXCL)) == 0 else {
    throw Failure("cannot publish \(dest.path): \(String(cString: strerror(errno)))")
  }
}

private struct BatchWork: Sendable {
  let input: URL
  let output: URL

  func process(_ options: ConversionOptions, jobs: Int) -> (Int, Int) {
    autoreleasepool {
      do {
        let data = try Data(contentsOf: input, options: .mappedIfSafe)
        var hash = SHA256()
        hash.update(data: data)
        hash.update(data: Data(options.receiptKey.utf8))
        func receipt(_ result: Data) -> Data {
          var copy = hash
          copy.update(data: result)
          return Data(copy.finalize())
        }
        if FileManager.default.fileExists(atPath: output.path) {
          var saved = Data(count: 32)
          let count = saved.withUnsafeMutableBytes {
            getxattr(output.path, receiptAttribute, $0.baseAddress, 32, 0, XATTR_NOFOLLOW)
          }
          guard count == 32, saved == receipt(try Data(contentsOf: output)) else {
            throw Failure("existing output differs")
          }
          return (0, 0)
        }
        let result = try ImageConverterEngine.convert(data, options: options)
        try publish(result, to: output, receipt: receipt(result))
        return (data.count, result.count)
      } catch {
        log("error: \(input.path): \(error)")
        return (-1, 0)
      }
    }
  }
}

public enum ImageConverterBatch {
  public static func run(
    input: URL, output: URL, options: ConversionOptions, jobs: Int
  ) async throws {
    let start = ContinuousClock.now
    let fm = FileManager.default
    let root = input.standardizedFileURL.resolvingSymlinksInPath()
    let dest = output.standardizedFileURL.resolvingSymlinksInPath()
    let a = root.path.lowercased()
    let b = dest.path.lowercased()
    guard a != "/", b != "/", a != b, !b.hasPrefix(a + "/"), !a.hasPrefix(b + "/"),
      try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    else { throw Failure("use separate directory trees") }
    guard jobs >= 1 else { throw Failure("jobs must be at least 1") }
    guard options.threads > 0, jobs <= ProcessInfo.processInfo.activeProcessorCount / options.threads else {
      throw Failure("jobs × threads exceeds CPU count")
    }
    var adjusted = options
    adjusted.maxPixels = min(
      options.maxPixels, max(1, Int(ProcessInfo.processInfo.physicalMemory) / 192 / jobs))
    let workerOptions = adjusted
    let targetCodec = options.format ?? .avif
    guard EncoderCapabilities.canEncode(targetCodec) else {
      throw Failure("\(targetCodec.displayName) encoding is not supported (decode only)")
    }
    var list = [BatchWork]()
    var outputDirectories = [URL]()
    func scan(_ dir: URL, _ out: URL) throws {
      if (try? fm.destinationOfSymbolicLink(atPath: out.path)) != nil {
        throw Failure("output symlink: \(out.path)")
      }
      outputDirectories.append(out)
      for file in try fm.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
      {
        let flags = try file.resourceValues(forKeys: [
          .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
        ])
        if flags.isSymbolicLink == true { continue }
        let target = out.appendingPathComponent(file.lastPathComponent)
        if flags.isDirectory == true {
          try scan(file, target)
        } else if flags.isRegularFile == true
          && ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "avif"].contains(
            file.pathExtension.lowercased())
        {
          let output: URL
          if targetCodec == .avif {
            // Historical AVIF batch naming: a.png -> a.png.avif.
            output = target.appendingPathExtension("avif")
          } else {
            output = target.deletingPathExtension().appendingPathExtension(
              targetCodec.fileExtension)
          }
          list.append(BatchWork(input: file, output: output))
        }
      }
    }
    try scan(root, dest)
    // Detect deterministic output collisions before touching the filesystem.
    // This covers same-stem/different-extension inputs (a.jpg + a.png -> a.png)
    // and case-insensitive collisions on default APFS volumes.
    let directoryPaths = Set(outputDirectories.map { $0.standardizedFileURL.path.lowercased() })
    var seen: [String: URL] = [:]
    for item in list {
      let key = item.output.standardizedFileURL.path.lowercased()
      guard !directoryPaths.contains(key) else {
        throw Failure("output collides with directory: \(item.output.path)")
      }
      if let previous = seen[key] {
        throw Failure(
          "output collision: \(previous.path) and \(item.input.path) both map to \(item.output.path)"
        )
      }
      seen[key] = item.input
    }
    for directory in outputDirectories {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    var errors = 0
    var skipped = 0
    var original = 0
    var compressed = 0
    let work = list
    if work.isEmpty {
      log(
        "converted=0 skipped=0 errors=0 time=\(start.duration(to: .now)) bytes=0->0 output/input=-"
      )
      return
    }
    let workerCount = min(jobs, work.count)
    await withTaskGroup(of: (Int, Int).self) { group in
      var nextIndex = 0
      for _ in 0..<workerCount {
        let item = work[nextIndex]
        nextIndex += 1
        group.addTask { item.process(workerOptions, jobs: jobs) }
      }
      var done = 0
      for await (size, result) in group {
        done += 1
        if size < 0 {
          errors += 1
        } else if size == 0 {
          skipped += 1
        } else {
          original += size
          compressed += result
        }
        log("[\(done)/\(work.count)]")
        if nextIndex < work.count {
          let item = work[nextIndex]
          nextIndex += 1
          group.addTask { item.process(workerOptions, jobs: jobs) }
        }
      }
    }
    let ratio =
      original == 0 ? "-" : String(format: "%.2f%%", 100 * Double(compressed) / Double(original))
    log(
      "converted=\(list.count-errors-skipped) skipped=\(skipped) errors=\(errors) time=\(start.duration(to: .now)) bytes=\(original)->\(compressed) output/input=\(ratio)"
    )
    if errors != 0 { throw Failure("batch incomplete") }
  }
}
