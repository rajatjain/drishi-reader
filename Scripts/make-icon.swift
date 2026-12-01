import AppKit
import Foundation
import ImageIO

let args = CommandLine.arguments
let package = URL(fileURLWithPath: args[1])
struct Icon: Decodable {
  struct Group: Decodable { let layers: [Layer] }
  struct Layer: Decodable {
    let imageName: String
    enum CodingKeys: String, CodingKey { case imageName = "image-name" }
  }
  let groups: [Group]
}
let icon = try JSONDecoder().decode(Icon.self, from: Data(contentsOf: package.appendingPathComponent("icon.json")))
// Legacy ICNS files carry their own mask. Use the Mac grid exactly once,
// with every layer drawn into the same tile (including its outermost pixels).
let master = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: master)
NSGraphicsContext.current?.imageInterpolation = .high
NSBezierPath(roundedRect: tile, xRadius: 185.4, yRadius: 185.4).addClip()
for layer in icon.groups.flatMap(\.layers) {
  let url = package.appendingPathComponent("Assets").appendingPathComponent(layer.imageName)
  guard let image = NSImage(contentsOf: url) else { fatalError("Cannot open icon layer: " + url.path) }
  image.draw(in: tile)
}
NSGraphicsContext.restoreGraphicsState()
let png = master.representation(using: .png, properties: [:])!
if args.count > 3 { try png.write(to: URL(fileURLWithPath: args[3]), options: .atomic) }
let source = CGImageSourceCreateWithData(png as CFData, nil)!
let destination = URL(fileURLWithPath: args[2])
func chunk(_ code: String, _ payload: Data) -> Data {
  var size = UInt32(payload.count + 8).bigEndian
  return Data(code.utf8) + withUnsafeBytes(of: &size) { Data($0) } + payload
}
let codes = [
  ["icp4", "ic11"], ["icp5", "ic12"], ["ic07", "ic13"], ["ic08", "ic14"], ["ic09", "ic10"],
]
var contents = Data()
for (i, size) in [16, 32, 128, 256, 512].enumerated() {
  for scale in [1, 2] {
    let pixels = size * scale
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: pixels
    ]
    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { fatalError("Cannot render icon at \(pixels) pixels") }
    let rep = NSBitmapImageRep(cgImage: thumbnail)
    contents.append(chunk(codes[i][scale - 1], rep.representation(using: .png, properties: [:])!))
  }
}
try chunk("icns", contents).write(to: destination, options: .atomic)
