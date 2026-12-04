import AppKit
import PDFKit
import Testing

@testable import DrishiReader

@MainActor @Test func page233MarkupKeepsViewportAndRefreshesThumbnail() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Reading copy.pdf")
  if let source = (ProcessInfo.processInfo.environment["DRISHI_READER_TEST_BOOK"] ?? ProcessInfo.processInfo.environment["SIMPLEPDF_TEST_BOOK"]) {
    try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: url)
  } else {
    var box = CGRect(x: 0, y: 0, width: 500, height: 700)
    let ctx = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
    for index in 0..<235 {
      ctx.beginPDFPage(nil)
      if index == 232 {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Select a whole line for testing the live annotation." as NSString).draw(
          at: CGPoint(x: 40, y: 350), withAttributes: [.font: NSFont.systemFont(ofSize: 16)])
        NSGraphicsContext.restoreGraphicsState()
      }
      ctx.endPDFPage()
    }
    ctx.closePDF()
  }
  let preferencesName = UUID().uuidString
  let preferences = try #require(UserDefaults(suiteName: preferencesName))
  defer { preferences.removePersistentDomain(forName: preferencesName) }
  let reader = try Reader(url: url, store: store, markupColors: MarkupColors(preferences: preferences))
  defer { reader.close() }
  let window = try #require(reader.window)
  reader.showWindow(nil)
  reader.finishOpening(nil, position: nil)
  let document = reader.pdf
  let page = try #require(document.page(at: 232))
  let clip = try #require(reader.canvas.documentView?.enclosingScrollView?.contentView)
  let count = (page.string as NSString?)?.length ?? 0
  try #require(count >= 12)
  let selection = try #require(page.selection(for: NSRange(location: count / 2, length: min(40, count / 2))))
  let bounds = page.bounds(for: reader.canvas.displayBox)
  func thumbnail(after prior: NSImage? = nil) async throws -> NSImage {
    for _ in 0..<120 {
      window.displayIfNeeded()
      if let cell = reader.sidebar.view(atColumn: 0, row: 232, makeIfNecessary: false) as? ThumbnailCell,
         let image = cell.paper.image, image !== prior, cell.paper.frame.width > 10 { return image }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw Failure("Page 233 did not receive its updated thumbnail.")
  }
  // Compare colors in the decoded images. TIFF representations can carry
  // different profiles and compression even when their visible pixels match.
  func colors(_ image: NSImage) throws -> (yellow: Int, red: Int) {
    let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let ctx = try #require(CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
      bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
    var yellow = 0, red = 0
    for i in stride(from: 0, to: cg.height * ctx.bytesPerRow, by: 4) {
      if bytes[i] > 180, bytes[i+1] > 140, bytes[i+2] < 110 { yellow += 1 }
      if bytes[i] > 180, bytes[i+1] < 110, bytes[i+2] < 110 { red += 1 }
    }
    return (yellow, red)
  }
  func liveColors() throws -> (yellow: Int, red: Int) {
    try colors(page.thumbnail(of: NSSize(width: 320, height: 320), for: .cropBox))
  }
  for fit in [true, false] {
    reader.showPage(page)
    if fit { reader.fit() } else {
      reader.setZoom(1.5)
      let center = selection.bounds(for: page)
      reader.canvas.go(to: PDFDestination(page: page, at: CGPoint(x: center.minX, y: center.midY + 160)))
    }
    reader.sidebar.selectPage(232)
    reader.canvas.currentSelection = selection
    try await Task.sleep(for: .milliseconds(150))
    let original = try await thumbnail()
    let originalColors = try liveColors()
    let originalThumbnailColors = try colors(original)
    let originalRect = reader.canvas.convert(bounds, from: page)
    let originalClip = clip.bounds
    let originalZoom = reader.canvas.scaleFactor
    func checkViewport() {
      #expect(reader.canvas.document === document)
      #expect(reader.canvas.currentPage === page)
      #expect(reader.canvas.convert(bounds, from: page) == originalRect)
      #expect(clip.bounds == originalClip)
      #expect(reader.canvas.scaleFactor == originalZoom)
      #expect(reader.fitsPage == fit)
    }
    let previous = page.annotations
    reader.highlight()
    let added = try #require(page.annotations.first { a in !previous.contains(where: { $0 === a }) && a.type == "Highlight" })
    let yellow = try await thumbnail(after: original)
    let yellowColors = try liveColors()
    #expect(try colors(yellow).yellow > originalThumbnailColors.yellow)
    #expect(yellowColors.yellow > originalColors.yellow)
    checkViewport()
    try #require(reader.editMarkup(added, subtype: .highlight, color: .systemRed))
    let red = try await thumbnail(after: yellow)
    #expect(try colors(red).red > colors(yellow).red)
    #expect(try liveColors().red > yellowColors.red)
    checkViewport()
    try #require(reader.editMarkup(added, subtype: nil, color: nil))
    let removed = try await thumbnail(after: red)
    #expect(try colors(removed) == originalThumbnailColors)
    #expect(try liveColors() == originalColors)
    checkViewport()
  }
}
