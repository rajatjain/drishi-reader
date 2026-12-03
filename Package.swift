// swift-tools-version: 5.9
import Foundation
import PackageDescription

let rustLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(
  "Core/target/release/libdrishi_reader_core.a"
).path

let package = Package(
  name: "DrishiReader", platforms: [.macOS(.v14)],
  targets: [
    .target(name: "CDrishiReader"),
    .executableTarget(
      name: "DrishiReader", dependencies: ["CDrishiReader"], resources: [.copy("Resources")],
      linkerSettings: [.unsafeFlags([rustLib])]),
    .testTarget(name: "DrishiReaderTests", dependencies: ["DrishiReader"]),
  ])
