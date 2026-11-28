// swift-tools-version: 5.9
import Foundation
import PackageDescription

let rustLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(
  "Core/target/release/libsimplepdf_core.a"
).path

let package = Package(
  name: "SimplePDF", platforms: [.macOS(.v14)],
  targets: [
    .target(name: "CSimplePDF"),
    .executableTarget(
      name: "SimplePDF", dependencies: ["CSimplePDF"], resources: [.copy("Resources")],
      linkerSettings: [.unsafeFlags([rustLib])]),
    .testTarget(name: "SimplePDFTests", dependencies: ["SimplePDF"]),
  ])
