import AppKit
import Foundation

let args = CommandLine.arguments
guard let source = NSImage(contentsOfFile: args[1]) else {
  fatalError("Cannot open the icon artwork")
}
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
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    source.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    contents.append(chunk(codes[i][scale - 1], rep.representation(using: .png, properties: [:])!))
  }
}
try chunk("icns", contents).write(to: destination, options: .atomic)
