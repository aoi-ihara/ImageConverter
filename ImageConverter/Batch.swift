import CryptoKit
import Foundation

private let attribute = "com.avifconverter.receipt"
func publish(_ data: Data, _ dest: URL, _ receipt: Data?) throws {
  let temp = dest.deletingLastPathComponent().appendingPathComponent(".\(UUID()).partial")
  try data.write(to: temp, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: temp) }
  if let receipt {
    let status = receipt.withUnsafeBytes {
      setxattr(temp.path, attribute, $0.baseAddress, $0.count, 0, 0)
    }
    guard status == 0 else { throw Failure("cannot store resume receipt") }
  }
  guard renamex_np(temp.path, dest.path, UInt32(RENAME_EXCL)) == 0 else {
    throw Failure("cannot publish \(dest.path): \(String(cString:strerror(errno)))")
  }
}
private struct Work: Sendable {
  let input: URL, output: URL
  func process(_ o: Settings) -> (Int, Int) {
    autoreleasepool {
      do {
        let data = try Data(contentsOf: input, options: .mappedIfSafe)
        var hash = SHA256()
        hash.update(data: data)
        hash.update(data: Data(o.receiptKey.utf8))
        func receipt(_ result: Data) -> Data {
          var copy = hash
          copy.update(data: result)
          return Data(copy.finalize())
        }
        if FileManager.default.fileExists(atPath: output.path) {
          var saved = Data(count: 32)
          let count = saved.withUnsafeMutableBytes {
            getxattr(output.path, attribute, $0.baseAddress, 32, 0, XATTR_NOFOLLOW)
          }
          guard count == 32, saved == receipt(try Data(contentsOf: output)) else {
            throw Failure("existing output differs")
          }
          return (0, 0)
        }
        let result = try convert(data, o)
        try publish(result, output, receipt(result))
        return (data.count, result.count)
      } catch {
        log("error: \(input.path): \(error)")
        return (-1, 0)
      }
    }
  }
}
func batch(_ input: URL, _ output: URL, _ o: Settings, _ jobs: Int) async throws {
  let start = ContinuousClock.now
  let fm = FileManager.default
  let root = input.standardizedFileURL.resolvingSymlinksInPath()
  let dest = output.standardizedFileURL.resolvingSymlinksInPath()
  let a = root.path.lowercased()
  let b = dest.path.lowercased()
  guard a != "/", b != "/", a != b, !b.hasPrefix(a + "/"), !a.hasPrefix(b + "/"),
    try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
  else { throw Failure("use separate directory trees") }
  var list = [Work]()
  func scan(_ dir: URL, _ out: URL) throws {
    if (try? fm.destinationOfSymbolicLink(atPath: out.path)) != nil {
      throw Failure("output symlink: \(out.path)")
    }
    try fm.createDirectory(at: out, withIntermediateDirectories: true)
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
        list.append(Work(input: file, output: target.appendingPathExtension("avif")))
      }
    }
  }
  try scan(root, dest)
  var errors = 0
  var skipped = 0
  var original = 0
  var compressed = 0
  await withTaskGroup(of: (Int, Int).self) { group in
    var pending = list.makeIterator()
    func enqueue(_ group: inout TaskGroup<(Int, Int)>) {
      if let work = pending.next() { group.addTask { work.process(o) } }
    }
    for _ in 0..<jobs { enqueue(&group) }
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
      log("[\(done)/\(list.count)]")
      enqueue(&group)
    }
  }
  let ratio =
    original == 0 ? "-" : String(format: "%.2f%%", 100 * Double(compressed) / Double(original))
  log(
    "converted=\(list.count-errors-skipped) skipped=\(skipped) errors=\(errors) time=\(start.duration(to:.now)) bytes=\(original)->\(compressed) output/input=\(ratio)"
  )
  if errors != 0 { throw Failure("batch incomplete") }
}
