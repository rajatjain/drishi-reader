import AppKit
import PDFKit
import Testing

@testable import DrishiReader

@Test func renderCacheSurvivesRelaunchAndRejectsReplacedPDF() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Pages.pdf")
  var box = CGRect(x: 0, y: 0, width: 80, height: 120)
  let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
  for _ in 0..<2 {
    context.beginPDFPage(nil)
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 10, y: 10, width: 60, height: 90))
    context.endPDFPage()
  }
  context.closePDF()
  let directory = dir.appendingPathComponent("cache")
  let cache = RenderCache(directory: directory)
  let revision = try #require(RenderRevision(url))
  let state = PreviewState(revision: revision, page: 1, x: 0, y: 1, zoom: 1, fit: true,
    hiddenSidebar: false, dark: false, layout: "Continuous scroll", sidebarWidth: 228,
    windowSize: CGSize(width: 640, height: 640), backingScale: 1)
  let crop = CGRect(x: 0, y: 0, width: 1, height: 1)
  await cache.savePreview(for: url, state: state, visiblePage: 1, pageSize: box.size, crop: crop, rect: box)
  let reopened = RenderCache(directory: directory)
  let (image, rect) = try #require(await reopened.preview(for: url, state: state))
  #expect(rect == box)
  let bitmap = NSBitmapImageRep(cgImage: image)
  let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.genericGray))
  #expect(color.whiteComponent < 0.1)
  let draft = try Data(contentsOf: url)
  let edited = await cache.thumbnail(url: url, revision: revision, page: 1, draft: draft, generation: "edit")
  #expect(edited != nil)
  func thumbs() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".thumb") }
  }
  #expect(try thumbs().isEmpty)
  let saved = await cache.thumbnail(url: url, revision: revision, page: 1, draft: nil, generation: "")
  #expect(saved != nil)
  #expect(try thumbs().count == 1)
  let fromDisk = await reopened.thumbnail(url: url, revision: revision, page: 1, draft: nil, generation: "")
  #expect(fromDisk?.width == saved?.width)
  let file = directory.appendingPathComponent(try #require(try thumbs().first))
  let correct = try Data(contentsOf: file)
  let legacy = directory.appendingPathComponent(digest(Data((url.path + revision.key + "-1").utf8)))
    .appendingPathExtension("thumb")
  try FileManager.default.moveItem(at: file, to: legacy)
  let current = RenderCache(directory: directory)
  #expect(await current.savedThumbnail(url: url, openRevision: revision, page: 1) != nil)
  #expect(try Data(contentsOf: file) == correct)
  try Data("damaged".utf8).write(to: file)
  #expect(await current.savedThumbnail(url: url, openRevision: revision, page: 1) != nil)
  #expect(try Data(contentsOf: file) == correct)
  try draft.write(to: url, options: .atomic)
  #expect(RenderRevision(url) != revision)
  let stalePreview = await reopened.preview(for: url, state: state)
  let staleThumb = await reopened.thumbnail(url: url, revision: revision, page: 1, draft: nil, generation: "")
  #expect(stalePreview == nil)
  #expect(staleThumb == nil)
  // A file-provider change to the saved copy cannot invalidate the in-memory draft.
  let unsaved = await reopened.thumbnail(url: url, revision: revision, page: 1, draft: draft, generation: "unsaved")
  #expect(unsaved != nil)
  #expect(try thumbs().count == 2)
  // An open reader keeps its own page, but the new original is cached for the next open.
  #expect(await current.savedThumbnail(url: url, openRevision: revision, page: 1) == nil)
  #expect(try thumbs().count == 3)
  let replacement = try #require(RenderRevision(url))
  #expect(await RenderCache(directory: directory).savedThumbnail(url: url, openRevision: replacement, page: 1) != nil)
}

@MainActor @Test func restoredTabsDeferDocumentsAndOnlyRenderVisibleRows() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  let app = App()
  defer {
    app.readers.forEach { $0.close() }
    app.libraryWindows.forEach { $0.close() }
    try? FileManager.default.removeItem(at: dir)
  }
  let paths = ["First.pdf", "Second.pdf"].map { dir.appendingPathComponent($0) }
  let source = PDFDocument()
  for index in 0..<100 { source.insert(PDFPage(), at: index) }
  for url in paths { try #require(source.write(to: url)) }
  var session = ReadingSession(legacy: [paths.map(\.path)])
  session.groups[0].tabs[0].bookmarks = true
  let screen = try #require(NSScreen.main).visibleFrame
  let savedFrame = CGRect(x: screen.minX + 12, y: screen.minY + 14,
                          width: min(817, screen.width - 24), height: min(583, screen.height - 28))
  session.groups[0].frame = savedFrame
  session.restore(in: app, store: store)
  for _ in 0..<100 where app.readers.isEmpty { try await Task.sleep(for: .milliseconds(30)) }
  let reader = try #require(app.readers.first)
  #expect(reader.window?.frame == savedFrame)
  #expect(reader.url == paths[0])
  #expect(reader.sidebar.bookmarks)
  let second = try #require(app.libraryWindows.first { $0.pendingTab?.path == paths[1].path })
  #expect(second.loadTask == nil)
  let directory = await store.renderCache.directory
  func thumbCount() -> Int {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
      .filter { $0.hasSuffix(".thumb") }.count
  }
  #expect(thumbCount() == 0)
  reader.switcher.selectedSegment = 0
  reader.toggleMode()
  reader.window?.displayIfNeeded()
  for _ in 0..<100 where thumbCount() == 0 { try await Task.sleep(for: .milliseconds(30)) }
  #expect((1..<10).contains(thumbCount()))
  second.makeKeyAndOrderFront(nil)
  app.loadPending(second)
  for _ in 0..<100 where app.readers.count < 2 { try await Task.sleep(for: .milliseconds(30)) }
  #expect(app.readers.map(\.url) == paths)
  #expect(second.frame == savedFrame)
}

@MainActor @Test func annotationsKeepVisiblePageThumbnails() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Annotated book.pdf")
  var box = CGRect(x: 0, y: 0, width: 500, height: 700)
  let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
  for _ in 0..<240 {
    context.beginPDFPage(nil)
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 50, y: 60, width: 100, height: 12))
    context.endPDFPage()
  }
  context.closePDF()
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  let window = try #require(reader.window)
  window.makeKeyAndOrderFront(nil)
  reader.finishOpening(nil, position: nil)
  let row = 221
  reader.showPage(try #require(reader.pdf.page(at: row)))
  let sidebar = reader.sidebar
  func cell(_ row: Int) -> ThumbnailCell? {
    sidebar.view(atColumn: 0, row: row, makeIfNecessary: false) as? ThumbnailCell
  }
  func waitForImage(_ row: Int, replacing previous: NSImage? = nil) async throws -> NSImage {
    for _ in 0..<100 {
      window.displayIfNeeded()
      if let view = cell(row), let image = view.paper.image, image !== previous,
         view.paper.frame.width > 10, view.paper.frame.height > 10 { return image }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw Failure("Page \(row + 1) has no visible updated thumbnail.")
  }
  let original = try await waitForImage(row)
  let range = sidebar.rows(in: sidebar.visibleRect)
  let neighbor = try #require((range.location..<NSMaxRange(range)).first { $0 != row })
  let unchanged = try await waitForImage(neighbor)
  try reader.applyCore([["kind": "mark", "subtype": "Highlight", "id": "visible-mark", "page": row,
    "rect": [40,80,300,112], "quads": [40,112,300,112,40,80,300,80], "color": [1,0,0]]])
  #expect(reader.dirty)
  window.displayIfNeeded()
  #expect(cell(neighbor)?.paper.image === unchanged)
  #expect(cell(row)?.paper.image != nil)
  let updated = try await waitForImage(row, replacing: original)
  #expect(updated.tiffRepresentation != original.tiffRepresentation)
  #expect(reader.save())
  #expect(try await waitForImage(neighbor) === unchanged)
  #expect(try await waitForImage(row).tiffRepresentation == updated.tiffRepresentation)

  let savedRevision = reader.renderRevision
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  #expect(RenderRevision(url) != savedRevision)
  for next in 226...230 {
    reader.showPage(try #require(reader.pdf.page(at: next)))
    sidebar.scrollRowToVisible(next)
    let visible = sidebar.rows(in: sidebar.visibleRect)
    for index in visible.location..<NSMaxRange(visible) { _ = try await waitForImage(index) }
  }
}
