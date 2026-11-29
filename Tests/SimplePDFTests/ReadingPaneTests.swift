import PDFKit
import Testing

@testable import SimplePDF

@MainActor @Test func fitTracksViewportAndManualZoomLeavesFit() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Mixed pages.pdf")
  let source = PDFDocument()
  for angle in [0, 90, 0, 90] {
    let page = PDFPage()
    page.setBounds(CGRect(x: 0, y: 0, width: 500, height: 800), for: .mediaBox)
    page.rotation = angle
    source.insert(page, at: source.pageCount)
  }
  try #require(source.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  let window = try #require(reader.window)
  let canvas = reader.canvas
  await Task.yield()
  func verifyFit() throws {
    let page = try #require(canvas.currentPage)
    let rendered = canvas.convert(page.bounds(for: canvas.displayBox), from: page)
    let visible = try #require(canvas.documentView?.enclosingScrollView?.contentSize)
    #expect(rendered.width <= visible.width + 1)
    #expect(rendered.height <= visible.height + 1)
    #expect(min(visible.width - rendered.width, visible.height - rendered.height) < 15)
    #expect(reader.fitsPage)
    let percent = Int((canvas.scaleFactor * 100).rounded())
    #expect(reader.readingPane.zoom.title == "Fit Page · \(percent)% ▾")
    #expect(reader.readingPane.zoomMenu.items.filter { $0.state == .on }.map(\.title) == ["Fit Page"])
  }
  for mode in [PDFDisplayMode.singlePageContinuous, .singlePage] {
    canvas.displayMode = mode
    for (index, size) in [(0, NSSize(width: 1060, height: 495)), (1, NSSize(width: 670, height: 750))] {
      window.setContentSize(size)
      window.contentView?.layoutSubtreeIfNeeded()
      canvas.go(to: try #require(reader.pdf.page(at: index)))
      reader.setZoom(2)
      reader.fit()
      try verifyFit()
      let anchor = canvas.currentPage
      let before = reader.readingPane.zoom.title
      window.setContentSize(NSSize(width: size.width + 95, height: size.height + 105))
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
      try verifyFit()
      #expect(canvas.currentPage === anchor)
      #expect(reader.readingPane.zoom.title != before)
      reader.actualSize()
      window.setContentSize(size)
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
      #expect(!reader.fitsPage)
      #expect(canvas.scaleFactor == 1)
      #expect(reader.readingPane.zoom.title == "100% ▾")
      #expect(reader.readingPane.zoomMenu.item(withTag: 100)?.state == .on)
      reader.setZoom(1.25)
      reader.zoomInAction()
      #expect(abs(canvas.scaleFactor - 1.5) < 0.001)
      reader.zoomOutAction()
      #expect(abs(canvas.scaleFactor - 1.25) < 0.001)
      #expect(!reader.fitsPage)
    }
  }
}

@MainActor @Test func readerToolbarShowsSyncStatusOnlyForDrivePDFs() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let pdf = PDFDocument()
  pdf.insert(PDFPage(), at: 0)
  var readers: [Reader] = []
  defer { readers.forEach { $0.close() } }
  for isDrive in [false, true] {
    let url = dir.appendingPathComponent(isDrive ? "Drive.pdf" : "Local.pdf")
    try #require(pdf.write(to: url))
    if isDrive { store.put(Entry(path: url.path, name: "Drive.pdf", driveID: "sample-id", opened: Date())) }
    readers.append(try Reader(url: url, store: store))
  }
  for (index, reader) in readers.enumerated() {
    let bar = try #require(reader.window?.toolbar)
    let status = NSToolbarItem.Identifier("status")
    #expect(reader.toolbarAllowedItemIdentifiers(bar).contains(status) == (index == 1))
    let item = bar.items.first { $0.itemIdentifier == status }
    if index == 1 { #expect(item?.view === reader.cloudLabel) }
    else { #expect(item == nil) }
  }
}

@MainActor @Test func viewMenuZoomShortcuts() throws {
  let app = NSApplication.shared
  let previous = app.mainMenu
  defer { app.mainMenu = previous }
  App.shared.menu()
  let view = try #require(app.mainMenu?.item(withTitle: "View")?.submenu)
  for (title, key, action) in [("Fit Page", "1", #selector(Reader.fit)),
                               ("Actual Size", "2", #selector(Reader.actualSize))] {
    let item = try #require(view.item(withTitle: title))
    #expect(item.keyEquivalent == key)
    #expect(item.keyEquivalentModifierMask == .command)
    #expect(item.action == action)
    #expect(item.target == nil)
  }
}

@MainActor @Test func navigationRestoresLocationAfterScrollingAndBranching() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("History.pdf")
  let pdf = PDFDocument()
  for index in 0..<5 {
    let page = PDFPage()
    page.setBounds(CGRect(x: 0, y: 0, width: 600, height: 1200), for: .mediaBox)
    pdf.insert(page, at: index)
  }
  try #require(pdf.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  await Task.yield()
  let canvas = reader.canvas
  canvas.displayMode = .singlePageContinuous
  reader.setZoom(1.5)
  let clip = try #require(canvas.documentView?.enclosingScrollView?.contentView)
  canvas.go(to: try #require(reader.pdf.page(at: 1)))
  clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + 87))
  let origin = clip.bounds.origin
  #expect(!reader.canGoBack)
  let third = try #require(reader.pdf.page(at: 2))
  reader.visit { canvas.go(to: third) }
  #expect(reader.canGoBack)
  reader.historyBack()
  #expect(abs(clip.bounds.minY - origin.y) <= 1)
  #expect(reader.canGoForward)
  reader.historyForward()
  #expect(canvas.currentPage === third)
  reader.historyBack()
  let fourth = try #require(reader.pdf.page(at: 3))
  reader.visit { canvas.go(to: fourth) }
  #expect(!reader.canGoForward)
}

@MainActor @Test func sessionSkipsMissingPDFsAndRestoresLibraryShelf() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let app = App()
  var session = ReadingSession(legacy: [[dir.appendingPathComponent("Missing.pdf").path, ""]])
  session.groups[0].tabs[1].shelf = Shelf.local.rawValue
  let restored = try JSONDecoder().decode(ReadingSession.self, from: JSONEncoder().encode(session))
  restored.restore(in: app, store: store)
  defer { app.libraryWindows.forEach { $0.close() } }
  #expect(app.readers.isEmpty)
  #expect(app.libraryWindows.count == 1)
  #expect(app.libraryWindows.first?.libraryPage?.shelf == .local)
}

@MainActor @Test func fittedPageKeysAndToolbarTurnOneWholePage() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Page keys.pdf")
  let pdf = PDFDocument()
  for (width, height, rotation) in [(520, 840, 0), (280, 490, 90), (700, 1050, 0)] {
    let page = PDFPage()
    page.setBounds(CGRect(x: 0, y: 0, width: width, height: height), for: .mediaBox)
    page.rotation = rotation
    pdf.insert(page, at: pdf.pageCount)
  }
  try #require(pdf.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  let window = try #require(reader.window)
  window.setContentSize(NSSize(width: 900, height: 520))
  window.contentView?.layoutSubtreeIfNeeded()
  await Task.yield()
  let canvas = reader.canvas, pane = reader.readingPane
  window.makeFirstResponder(canvas)
  func press(_ key: NSEvent.SpecialKey, _ code: UInt16, repeatKey: Bool = false) throws {
    let chars = String(UnicodeScalar(key.rawValue)!)
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
      characters: chars, charactersIgnoringModifiers: chars, isARepeat: repeatKey, keyCode: code))
    window.sendEvent(event)
  }
  func verify(_ index: Int) throws {
    let page = try #require(reader.pdf.page(at: index))
    let clip = try #require(canvas.documentView?.enclosingScrollView?.contentView)
    let visible = canvas.convert(clip.bounds, from: clip)
    let bounds = canvas.convert(page.bounds(for: canvas.displayBox), from: page)
    #expect(canvas.currentPage === page)
    #expect(visible.insetBy(dx: -1, dy: -1).contains(bounds))
    #expect(reader.fitsPage)
    #expect(pane.zoom.title == "Fit Page · \(Int((canvas.scaleFactor * 100).rounded()))% ▾")
    #expect(pane.pageField.stringValue == String(index + 1))
    #expect(pane.previousPageButton.isEnabled == (index > 0))
    #expect(pane.nextPageButton.isEnabled == (index < 2))
  }
  for mode in [PDFDisplayMode.singlePageContinuous, .singlePage] {
    canvas.displayMode = mode
    reader.showPage(try #require(reader.pdf.page(at: 0)))
    reader.fit()
    try press(.pageUp, 116)
    try verify(0)
    try press(.pageDown, 121)
    try verify(1)
    try press(.pageDown, 121, repeatKey: true)
    try press(.pageDown, 121)
    try verify(2)
    try press(.pageUp, 116)
    try await Task.sleep(for: .milliseconds(80))
    try verify(1)
    try press(.leftArrow, 123)
    try verify(0)
    try press(.rightArrow, 124)
    try verify(1)
    pane.nextPageButton.performClick(nil)
    try verify(2)
    pane.previousPageButton.performClick(nil)
    try verify(1)
    if mode == .singlePage {
      try press(.downArrow, 125)
      try verify(2)
      try press(.upArrow, 126)
      try verify(1)
    } else {
      let clip = try #require(canvas.documentView?.enclosingScrollView?.contentView)
      let start = clip.bounds.midY
      try press(.downArrow, 125)
      #expect(abs(start - clip.bounds.midY) > 5)
      try press(.upArrow, 126)
      #expect(abs(start - clip.bounds.midY) < 1.5)
    }
    reader.setZoom(1.25)
    try press(.pageDown, 121)
    #expect(!reader.fitsPage)
    #expect(canvas.scaleFactor == 1.25)
  }
  reader.goPage()
  let editor = try #require(pane.pageField.currentEditor())
  reader.showPage(try #require(reader.pdf.page(at: 0)))
  #expect(editor.string == "1")
}

@MainActor @Test func pageFieldRendersThreeDigits() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Page label.pdf")
  let pdf = PDFDocument()
  for index in 0..<212 { pdf.insert(PDFPage(), at: index) }
  try #require(pdf.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  await Task.yield()
  let field = reader.readingPane.pageField
  reader.window?.appearance = NSAppearance(named: .aqua)
  reader.window?.contentView?.layoutSubtreeIfNeeded()
  func inkPixels(on index: Int) throws -> Int {
    reader.showPage(try #require(reader.pdf.page(at: index)))
    #expect(field.stringValue == String(index + 1))
    let rep = try #require(field.bitmapImageRepForCachingDisplay(in: field.bounds))
    field.cacheDisplay(in: field.bounds, to: rep)
    var ink = 0
    // Exclude the bezel. Count only dark glyph pixels in the middle of the field.
    for y in rep.pixelsHigh / 4 ..< rep.pixelsHigh * 3 / 4 {
      for x in rep.pixelsWide / 6 ..< rep.pixelsWide * 5 / 6 {
        if let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.genericGray),
           color.alphaComponent > 0.8, color.whiteComponent < 0.55 { ink += 1 }
      }
    }
    return ink
  }
  let oneDigit = try inkPixels(on: 1)
  let threeDigits = try inkPixels(on: 211)
  #expect(oneDigit > 0)
  #expect(threeDigits > oneDigit * 2)
}

@MainActor @Test func recentsWindowsRestoreTheirOwnFramesWhenADisplayIsMissing() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  let app = App()
  defer {
    app.libraryWindows.forEach { $0.close() }
    try? FileManager.default.removeItem(at: dir)
  }
  let visible = try #require(NSScreen.main).visibleFrame
  let localFrame = CGRect(x: visible.minX + 15, y: visible.minY + 13,
    width: min(897, visible.width - 30), height: min(681, visible.height - 26))
  let farRight = try #require(NSScreen.screens.map { $0.frame.maxX }.max()) + 500
  let missingFrame = CGRect(x: farRight, y: 120, width: min(759, visible.width), height: min(557, visible.height))
  var session = ReadingSession(legacy: [[""], [""]])
  session.groups[0].frame = localFrame
  session.groups[1].frame = missingFrame
  session.groups[1].tabs[0].shelf = Shelf.local.rawValue
  session.restore(in: app, store: store)
  #expect(app.libraryWindows.count == 2)
  let recents = try #require(app.libraryWindows.first { $0.libraryPage?.shelf == .recent })
  let locals = try #require(app.libraryWindows.first { $0.libraryPage?.shelf == .local })
  #expect(recents.frame == localFrame)
  #expect(locals.frame.size == missingFrame.size)
  #expect(visible.contains(locals.frame))
}
