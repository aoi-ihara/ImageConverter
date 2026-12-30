// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "AVIFConverter", platforms: [.macOS("26.0")],
  targets: [
    .systemLibrary(
      name: "CAVIF", pkgConfig: "libavif", providers: [.brew(["libavif", "pkgconf"])]),
    .executableTarget(name: "avifconverter", dependencies: ["CAVIF"], path: "AVIFConverter"),
    .testTarget(name: "ConverterTests", dependencies: ["avifconverter"], path: "Tests"),
  ])
