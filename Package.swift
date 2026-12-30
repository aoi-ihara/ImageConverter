// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ImageConverter",
  platforms: [.macOS("26.0")],
  products: [
    .library(name: "ImageConverterKit", targets: ["ImageConverterKit"]),
    .library(name: "ImageCore", targets: ["ImageCore"]),
    .library(name: "ImageProcessing", targets: ["ImageProcessing"]),
    .library(name: "ImageEncoders", targets: ["ImageEncoders"]),
    .library(name: "ImageDecoders", targets: ["ImageDecoders"]),
    .library(name: "ImageVerification", targets: ["ImageVerification"]),
    .executable(name: "imageconverter", targets: ["ImageConverterCLI"]),
  ],
  targets: [
    .systemLibrary(
      name: "CAVIF", pkgConfig: "libavif", providers: [.brew(["libavif", "pkgconf"])]),
    .target(name: "ImageCore"),
    .target(name: "ImageAVIFSupport", dependencies: ["ImageCore", "CAVIF"]),
    .target(name: "ImageDecoders", dependencies: ["ImageCore", "ImageAVIFSupport", "ImageProcessing", "CAVIF"]),
    .target(name: "ImageProcessing", dependencies: ["ImageCore"]),
    .target(
      name: "ImageEncoders",
      dependencies: ["ImageCore", "ImageProcessing", "ImageAVIFSupport", "CAVIF"]),
    .target(name: "ImageVerification", dependencies: ["ImageCore", "ImageDecoders", "CAVIF"]),
    .target(
      name: "ImageConverterKit",
      dependencies: [
        "ImageCore", "ImageDecoders", "ImageProcessing", "ImageEncoders", "ImageVerification",
      ]),
    .executableTarget(name: "ImageConverterCLI", dependencies: ["ImageConverterKit"]),
    .testTarget(name: "ImageCoreTests", dependencies: ["ImageCore", "ImageProcessing"]),
    .testTarget(
      name: "ImageProcessingTests",
      dependencies: ["ImageProcessing", "ImageDecoders", "ImageEncoders", "ImageConverterKit"]),
    .testTarget(
      name: "ImageEncoderTests",
      dependencies: ["ImageEncoders", "ImageCore", "ImageDecoders", "CAVIF"]),
    .testTarget(
      name: "IntegrationTests",
      dependencies: [
        "ImageConverterKit", "ImageCore", "ImageDecoders", "ImageEncoders",
        "ImageProcessing", "ImageVerification", "ImageAVIFSupport", "CAVIF",
      ]),
  ])
