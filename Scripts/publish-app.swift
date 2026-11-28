// Replace the complete signed bundle in one filesystem operation.
import Foundation
import Darwin
let source = CommandLine.arguments[1], destination = CommandLine.arguments[2]
if FileManager.default.fileExists(atPath: destination) {
  guard renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_SWAP)) == 0
  else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
} else {
  try FileManager.default.moveItem(atPath: source, toPath: destination)
}
