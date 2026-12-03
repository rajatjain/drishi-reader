import CDrishiReader
import Darwin
import Foundation

enum CoreRevision {
  static func inspect(_ bytes: Data) throws -> Merge.Snapshot {
    guard !bytes.isEmpty else { throw Failure("Empty PDF") }
    return try bytes.withUnsafeBytes { b in
      let out = sp_inspect(b.bindMemory(to: UInt8.self).baseAddress!, b.count)
      defer { sp_free(out.data, out.len) }
      let data = Data(bytes: out.data, count: out.len)
      guard out.failed == 0 else { throw Failure(String(decoding: data, as: UTF8.self)) }
      return try JSONDecoder().decode(Merge.Snapshot.self, from: data)
    }
  }
  static func tail(base: Data, edits: [[String: Any]]) throws -> Data {
    guard !base.isEmpty else { throw Failure("Cannot edit an empty PDF.") }
    let json = try JSONSerialization.data(withJSONObject: edits)
    return try base.withUnsafeBytes { b in
      try json.withUnsafeBytes { j in
        let out = sp_revision(
          b.bindMemory(to: UInt8.self).baseAddress!, b.count,
          j.bindMemory(to: UInt8.self).baseAddress!, j.count)
        defer { sp_free(out.data, out.len) }
        let data = Data(bytes: out.data, count: out.len)
        if out.failed != 0 { throw Failure(String(decoding: data, as: UTF8.self)) }
        return data
      }
    }
  }

  // Clone on APFS, append and flush before replacing the user's file. A crash
  // before replacement leaves the old document readable.
  static func commit(_ bytes: Data, baseLength: Int, to url: URL) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(
      ".drishi-reader-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    if clonefile(url.path, tmp.path, 0) != 0 { try FileManager.default.copyItem(at: url, to: tmp) }
    let handle = try FileHandle(forWritingTo: tmp)
    do {
      guard try handle.seekToEnd() == UInt64(baseLength),
        try Data(contentsOf: tmp, options: .mappedIfSafe).elementsEqual(bytes.prefix(baseLength))
      else { throw Failure("The base PDF changed.") }
      try handle.write(contentsOf: bytes[baseLength...])
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
  }
}
