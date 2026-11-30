import AppKit
import Foundation
import ImageIO

let args = CommandLine.arguments
guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil) else {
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
