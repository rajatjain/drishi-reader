import AppKit
import PDFKit
import ImageIO
import UniformTypeIdentifiers

/// Replacing a file, an incremental append, and an in-place edit each invalidate its renders.
struct RenderRevision: Codable, Equatable {
  let device: Int32
  let inode: UInt64
  let length: Int64
  let seconds, nanos, changeSeconds, changeNanos: Int

  init?(_ url: URL) {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    device = info.st_dev; inode = info.st_ino; length = info.st_size
    seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
    changeSeconds = info.st_ctimespec.tv_sec; changeNanos = info.st_ctimespec.tv_nsec
  }
  var key: String { "\(device)-\(inode)-\(length)-\(seconds)-\(nanos)-\(changeSeconds)-\(changeNanos)" }
}

struct PreviewState: Codable, Equatable {
  let revision: RenderRevision
  let page: Int
  let x, y, zoom: Double
  let fit, hiddenSidebar, dark: Bool
  let layout: String
  let sidebarWidth: CGFloat
  let windowSize: CGSize
  let backingScale: Double
  var centerPage: Int?
  var center: CGPoint?

  mutating func setCenter(page: Int?, point: CGPoint?) {
    centerPage = page
    center = point.map { CGPoint(x: $0.x.rounded(), y: $0.y.rounded()) }
  }
}

private struct PreviewFile: Codable {
  let state: PreviewState
  let rect: CGRect
  let image: Data
}

actor RenderCache {
  let directory: URL
  private let budget: Int
  private var diskBytes: Int?
  private var thumbnailDocument: PDFDocument?
  private var thumbnailSource = ""
  init(directory: URL, budget: Int = 128 * 1024 * 1024) {
    self.directory = directory; self.budget = budget
  }
  private func file(_ key: String, _ ext: String) -> URL {
    directory.appendingPathComponent(digest(Data(key.utf8))).appendingPathExtension(ext)
  }
  private func write(_ data: Data, to url: URL) {
    guard data.count <= budget else { return }
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let previousSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
      try data.write(to: url, options: .atomic)
      if let bytes = diskBytes {
        diskBytes = max(0, bytes - previousSize) + data.count
        if let diskBytes, diskBytes <= budget { return }
      }
      let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
      let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
      let files = urls.compactMap { f -> (URL, Int, Date)? in
        guard let v = try? f.resourceValues(forKeys: keys) else { return nil }
        return (f, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
      }
      var total = files.reduce(0) { $0 + $1.1 }
      if total > budget {
        for (f, bytes, _) in files.sorted(by: { $0.2 < $1.2 }) where total > budget * 9 / 10 {
          try fm.removeItem(at: f); total -= bytes
        }
      }
      diskBytes = total
    } catch { diskBytes = nil }
  }
  private func touch(_ url: URL) {
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
  }
  private func encode(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
  }
  private func decode(_ data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  }
  func thumbnail(url: URL, revision: RenderRevision, page: Int, draft: Data?, generation: String) -> CGImage? {
    guard !Task.isCancelled, (draft != nil || RenderRevision(url) == revision) else { return nil }
    let source = url.path + revision.key + (draft == nil ? "" : generation)
    let target = file(source + "-\(page)", "thumb")
    if draft == nil, let data = try? Data(contentsOf: target), let image = decode(data) {
      touch(target); return image
    }
    if thumbnailSource != source {
      if let draft { thumbnailDocument = PDFDocument(data: draft) }
      else { thumbnailDocument = PDFDocument(url: url) }
      thumbnailSource = source
    }
    guard !Task.isCancelled, let pdf = thumbnailDocument, !pdf.isLocked, let p = pdf.page(at: page) else { return nil }
    Canvas.hideEmptyMarkupPopups(on: p)
    let thumb = p.thumbnail(of: NSSize(width: 320, height: 320), for: .cropBox)
    guard let image = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil),
          !Task.isCancelled, (draft != nil || RenderRevision(url) == revision) else { return nil }
    if draft == nil, !pdf.isEncrypted, let data = encode(image) { write(data, to: target) }
    return image
  }
  func savePreview(for url: URL, state: PreviewState, visiblePage: Int, pageSize: CGSize, crop: CGRect, rect: CGRect) {
    guard !Task.isCancelled, RenderRevision(url) == state.revision,
          let pdf = PDFDocument(url: url), !pdf.isEncrypted, let page = pdf.page(at: visiblePage) else { return }
    Canvas.hideEmptyMarkupPopups(on: page)
    // PDFKit's tiled document surface can return a blank bitmap when snapshotted.
    // Render the visible page with an independent document, off the UI thread.
    let scale = min(state.backingScale, 4096 / max(pageSize.width, pageSize.height))
    let size = NSSize(width: max(1, pageSize.width * scale), height: max(1, pageSize.height * scale))
    let thumbnail = page.thumbnail(of: size, for: .cropBox)
    guard let full = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    let pixels = CGRect(x: crop.minX * CGFloat(full.width), y: (1 - crop.maxY) * CGFloat(full.height),
                        width: crop.width * CGFloat(full.width), height: crop.height * CGFloat(full.height))
    guard let image = full.cropping(to: pixels.integral), !Task.isCancelled,
          RenderRevision(url) == state.revision, let bytes = encode(image), !Task.isCancelled else { return }
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    if let data = try? encoder.encode(PreviewFile(state: state, rect: rect, image: bytes)) {
      write(data, to: file(url.path, "preview"))
    }
  }
  func preview(for url: URL, state: PreviewState) -> (CGImage, CGRect)? {
    let target = file(url.path, "preview")
    guard !Task.isCancelled, RenderRevision(url) == state.revision, let data = try? Data(contentsOf: target),
          let preview = try? PropertyListDecoder().decode(PreviewFile.self, from: data),
          preview.state == state, let image = decode(preview.image) else { return nil }
    touch(target)
    return (image, preview.rect)
  }
}
