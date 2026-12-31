// swift-tools-version: 5.9
import Foundation
import PackageDescription

let rustLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(
  "Core/target/release/libdrishi_reader_core.a"
).path

let package = Package(
  name: "DrishiReader", platforms: [.macOS(.v14)],
  dependencies: [.package(path: "../drishi-ai")],
  targets: [
    .target(name: "CDrishiReader"),
    .executableTarget(
      name: "DrishiReader", dependencies: ["CDrishiReader", .product(name: "DrishiAI", package: "drishi-ai"), .product(name: "DrishiAIUI", package: "drishi-ai")], resources: [.copy("Resources")],
      linkerSettings: [.unsafeFlags([rustLib])]),
    .testTarget(name: "DrishiReaderTests", dependencies: ["DrishiReader", .product(name: "DrishiAI", package: "drishi-ai"), .product(name: "DrishiAIUI", package: "drishi-ai")]),
  ])
