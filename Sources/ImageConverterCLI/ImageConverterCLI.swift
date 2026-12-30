import Foundation
import ImageConverterKit

@main
struct ImageConverterCLIEntry {
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    do {
      try await ImageConverterCLI.run(args)
    } catch {
      log("error: \(error)")
      exit(1)
    }
  }
}
