import DrishiAIUI
import DrishiAI
import PDFKit
import SwiftUI
import Testing

@testable import DrishiReader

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
    let bar = try #require(reader.window?.toolbar as? WorkspaceToolbar)
    let status = NSToolbarItem.Identifier("status")
    #expect(bar.toolbarAllowedItemIdentifiers(bar).contains(status) == (index == 1))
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

@MainActor @Test func viewMenuTogglesReadingControlPreference() throws {
  let app = NSApplication.shared
  let previousMenu = app.mainMenu
  let key = "alwaysShowReadingToolbar"
  let previousValue = defaults.object(forKey: key)
  defer { defaults.set(previousValue, forKey: key); app.mainMenu = previousMenu }
  App.shared.menu()
  let view = try #require(app.mainMenu?.item(withTitle: "View")?.submenu)
  let item = try #require(view.item(withTitle: "Always Show Reading Controls"))
  for enabled in [true, false] {
    App.shared.setAlwaysShowReadingControls(enabled)
    view.update()
    #expect(item.state == (enabled ? NSControl.StateValue.on : .off))
    #expect(app.sendAction(item.action!, to: item.target, from: item))
    #expect(defaults.bool(forKey: key) == !enabled)
    #expect(item.state == (enabled ? NSControl.StateValue.off : .on))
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

@MainActor @Test func floatingReaderToolbarsUseTheSameMaterialAndKeepTheirActions() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Selection.pdf")
  let bytes = try #require(Data(base64Encoded: try textAppearance("Choose this text", size: CGSize(width: 300, height: 400))))
  try bytes.write(to: url)
  let suite = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: suite))
  defer { prefs.removePersistentDomain(forName: suite) }
  let reader = try Reader(url: url, store: store, markupColors: MarkupColors(preferences: prefs))
  defer { reader.close() }
  let window = try #require(reader.window)
  reader.showWindow(nil)
  window.contentView?.layoutSubtreeIfNeeded()
  let pane = reader.readingPane
  let palette = reader.markupPalette
  let selection = try #require(reader.pdf.findString("Choose", withOptions: []).first)
  reader.canvas.setCurrentSelection(selection, animate: false)
  palette.showSelection()
  func buttons(in view: NSView) -> [MarkupButton] {
    if let button = view as? MarkupButton { return [button] }
    return view.subviews.flatMap { buttons(in: $0) }
  }
  func control(_ name: String) throws -> MarkupButton {
    let surface = try #require(palette.surface)
    return try #require(buttons(in: surface).first { $0.accessibilityLabel() == name })
  }
  let tools = try #require(palette.surface)
  let actions = buttons(in: tools)
  #expect(actions.map { $0.accessibilityLabel() } == ["Highlight", "Highlight color", "Underline", "Underline color",
                                      "Strikethrough", "Strikethrough color", "Ask AI"])
  window.contentView?.layoutSubtreeIfNeeded()
  for button in actions where !button.title.isEmpty {
    #expect(button.title == button.accessibilityLabel())
    #expect(button.font == InterfaceFont.action)
    #expect(button.frame.width >= button.intrinsicContentSize.width)
  }
  for look in [NSAppearance.Name.aqua, .darkAqua] {
    window.appearance = NSAppearance(named: look)
    for material in ["Regular", "Liquid Glass", "Follow macOS"] {
      for bar in [pane.controls, tools] {
        bar.applyAppearance(material: material)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(bar.frame.width > 80 && bar.frame.height >= 28)
        #expect(pane.bounds.contains(bar.frame))
        let surface = try #require(bar.subviews.first)
        if #available(macOS 26, *) {
          #expect((surface is NSGlassEffectView) == (material != "Regular"))
        }
        #expect(bar.content.isDescendant(of: surface))
        let button = bar === tools ? actions[2] : pane.zoom
        let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: pane)
        let hit = try #require(pane.hitTest(pane.convert(point, to: pane.superview)))
        #expect(hit === button || hit.isDescendant(of: button))
        if bar === tools {
          NSCursor.iBeam.set()
          let move = try #require(NSEvent.mouseEvent(with: .mouseMoved,
            location: pane.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
          window.sendEvent(move)
          #expect(NSCursor.current == .arrow)
        }
      }
    }
  }
  let connections = AIConnections(preferences: prefs)
  connections.preferred = .server
  reader.aiChat = ReaderChat(reader: reader, connections: connections)
  try control("Ask AI").performClick(nil)
  #expect(reader.aiHost != nil)
  #expect(!palette.isShown)
  let chat = try #require(reader.aiChat)
  #expect(chat.chat.sources.first?.text == "Choose")
  #expect(chat.chat.sources.first?.locator == "1")
  #expect(chat.chat.turns.isEmpty && !chat.busy && !reader.dirty)
  reader.closeAI()
  window.contentView?.layoutSubtreeIfNeeded()
  reader.canvas.setCurrentSelection(selection, animate: false)
  palette.showSelection()
  try control("Highlight color").performClick(nil)
  let paletteSurface = try #require(palette.surface)
  let back = try control("Back to annotation tools")
  let yellow = try control("Yellow")
  window.contentView?.layoutSubtreeIfNeeded()
  let backRect = back.convert(back.bounds, to: paletteSurface)
  let swatchRect = yellow.convert(yellow.bounds, to: paletteSurface)
  #expect(abs(backRect.midY - swatchRect.midY) <= 0.5)
  #expect(backRect.maxX < swatchRect.minX)
  back.performClick(nil)
  try control("Underline color").performClick(nil)
  try control("Custom color").performClick(nil)
  let picker = try #require(palette.customPopover?.contentViewController as? NSHostingController<CustomMarkupColorPicker>)
  let custom = NSColor(srgbRed: 0.1, green: 0.4, blue: 0.7, alpha: 1)
  picker.rootView.apply(custom)
  #expect(reader.canvas.currentSelection?.string == selection.string)
  #expect(!reader.dirty)
  #expect(reader.pdf.page(at: 0)?.annotations.isEmpty == true)
  #expect(reader.markupColors.color(for: .underline) == custom)
  for (tool, swatch) in [("Highlight", "Green"), ("Underline", "Purple"), ("Strikethrough", "Orange")] {
    try control(tool + " color").performClick(nil)
    try control(swatch).performClick(nil)
    #expect(try control(tool + " color").accessibilityValue() as? String == swatch)
  }
  let remembered = MarkupColors(preferences: try #require(UserDefaults(suiteName: suite)))
  for (type, name) in [(PDFAnnotationSubtype.highlight, "Green"), (.underline, "Purple"), (.strikeOut, "Orange")] {
    let expected = try #require(markupSwatches.first { $0.0 == name })
    #expect(remembered.color(for: type) == expected.1.usingColorSpace(.sRGB))
  }
  try control("Underline").performClick(nil)
  let page = try #require(reader.pdf.page(at: 0))
  let mark = try #require(page.annotations.first { $0.type == "Underline" })
  #expect(!palette.isShown)
  let quad = try #require(mark.markupOutlines.first).bounds
  let baseline = reader.canvas.convert(CGPoint(x: quad.midX, y: quad.minY - 1 / reader.canvas.scaleFactor), from: page)
  let onText = reader.canvas.convert(baseline, to: nil)
  let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: onText, modifierFlags: [],
    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 0, pressure: 0))
  window.sendEvent(move)
  #expect(NSCursor.current == .pointingHand)
  palette.show(mark: mark, at: reader.canvas.convert(mark.bounds, from: page))
  let editor = try #require(palette.surface)
  #expect(pane.bounds.contains(editor.frame))
  window.contentView?.layoutSubtreeIfNeeded()
  let editButtons = buttons(in: editor)
  #expect(editButtons.count == 8)
  #expect(editButtons.compactMap { $0.title.isEmpty ? nil : $0.title } == ["Highlight", "Underline", "Strikethrough"])
  let underline = try #require(editButtons.first { $0.title == "Underline" })
  #expect(underline.accessibilityValue() as? String == "Selected")
  func trackingEvent(_ type: NSEvent.EventType) throws -> NSEvent {
    try #require(NSEvent.enterExitEvent(with: type, location: onText, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 3,
      trackingNumber: 0, userData: nil))
  }
  underline.mouseEntered(with: try trackingEvent(.mouseEntered))
  #expect(underline.hovered)
  underline.mouseExited(with: try trackingEvent(.mouseExited))
  #expect(!underline.hovered)
  underline.performClick(nil)
  #expect(palette.target === mark)
  try control("Underline color").performClick(nil)
  let presets = try #require(palette.swatchPopover?.contentViewController?.view)
  let swatch = try #require(buttons(in: presets).first { $0.toolTip == "Custom color" })
  for apply in [false, true] {
    swatch.performClick(nil)
    let popover = try #require(palette.customPopover)
    #expect(popover.isShown)
    #expect(popover.positioningRect == swatch.bounds)
    let host = try #require(popover.contentViewController as? NSHostingController<CustomMarkupColorPicker>)
    let bubble = try #require(host.view.window).frame
    let dot = try #require(swatch.window).convertToScreen(swatch.convert(swatch.bounds, to: nil))
    #expect(bubble.intersects(dot.insetBy(dx: -20, dy: -20)))
    #expect(palette.target === mark)
    if apply {
      host.rootView.apply(NSColor(hue: 0.45, saturation: 0.7, brightness: 0.8, alpha: 1))
      #expect(editor.superview == nil)
      let saved = try #require(reader.pdf.page(at: 0)?.annotations.first { $0.type == "Underline" })
      let rgb = try #require(saved.color.usingColorSpace(.sRGB))
      #expect(abs(rgb.hueComponent - 0.45) < 0.01)
    } else {
      host.rootView.cancel()
      #expect(palette.customPopover == nil)
      #expect(palette.target === mark)
    }
  }
  #expect(reader.save())
}

@MainActor @Test func relaunchRestoresLandscapePageAndZoomMode() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Mixed pages.pdf")
  let pdf = PDFDocument()
  for index in 0..<40 {
    let page = PDFPage()
    let size = index == 22 ? CGSize(width: 900, height: 480) : CGSize(width: 470, height: 830)
    page.setBounds(CGRect(origin: .zero, size: size), for: .mediaBox)
    pdf.insert(page, at: index)
  }
  try #require(pdf.write(to: url))
  for (fit, zoom) in [(true, 1.0), (false, 1.0), (false, 1.5)] {
    // A refreshed position has no matching session center. The destination page is
    // wider and shorter than page one, so fitting page one and then scrolling fails.
    let position = Position(page: 22, x: 0, y: 1, readAt: 10)
    store.put(Entry(path: url.path, name: url.lastPathComponent, opened: Date(), position: position))
    var session = ReadingSession(legacy: [[url.path]])
    session.groups[0].frame = CGRect(x: 100, y: 90, width: 860, height: 690)
    session.groups[0].tabs[0].fitsPage = fit
    session.groups[0].tabs[0].zoom = zoom
    for _ in 0..<2 {
      let app = App()
      session.restore(in: app, store: store)
      for _ in 0..<100 where app.readers.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
      let reader = try #require(app.readers.first)
      defer { reader.close() }
      let page = try #require(reader.pdf.page(at: 22))
      try await Task.sleep(for: .milliseconds(100))
      #expect(reader.canvas.currentPage === page)
      #expect(reader.readingPane.pageField.stringValue == "23")
      #expect(reader.fitsPage == fit)
      if fit {
        let rendered = reader.canvas.convert(page.bounds(for: reader.canvas.displayBox), from: page)
        #expect(reader.canvas.visibleRect.insetBy(dx: -1, dy: -1).contains(rendered))
      } else { #expect(abs(reader.canvas.scaleFactor - zoom) < 0.001) }
      reader.remember()
      #expect(reader.entry.position?.page == 22)
      let snapshot = ReadingSession(readers: [reader], libraries: [], frontToBack: [])
      session = try JSONDecoder().decode(ReadingSession.self, from: JSONEncoder().encode(snapshot))
    }
  }
}

@MainActor @Test func updateStaysAtTrailingEdgeAcrossWorkspaceTabs() throws {
  _ = NSApplication.shared
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let store = Store(directory: folder)
  let library = App.shared.showLibraryTab(in: nil, store: store)
  defer { library.close() }
  let epub = App.shared.showLibraryTab(in: library, store: store)
  defer { epub.close() }
  let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/river-guide.epub")
  epub.libraryPage?.open(fixture)
  let pdfURL = folder.appendingPathComponent("Test.pdf")
  let pdf = PDFDocument()
  pdf.insert(PDFPage(), at: 0)
  try #require(pdf.write(to: pdfURL))
  let reader = try Reader(url: pdfURL, store: store)
  defer { reader.close() }
  var trailingInsets: [CGFloat] = []
  for window in [library, epub, try #require(reader.window)] {
    window.makeKeyAndOrderFront(nil)
    let bar = try #require(window.toolbar as? WorkspaceToolbar)
    #expect(window.titleVisibility == .hidden)
    #expect(bar.items.first?.itemIdentifier.rawValue == "tabs")
    #expect(bar.items.last?.itemIdentifier.rawValue == "tabActions")
    bar.showUpdate(true)
    bar.showUpdate(true)
    window.displayIfNeeded()
    let chip = try #require(bar.items.last?.view)
    let tabs = try #require(bar.items.first?.view)
    let close = try #require(window.standardWindowButton(.closeButton))
    let tabsFrame = tabs.convert(tabs.bounds, to: nil)
    #expect(tabsFrame.width > 200)
    #expect(abs(tabsFrame.midY - close.convert(close.bounds, to: nil).midY) <= 3)
    try #require(chip.window === window)
    let chipFrame = chip.convert(chip.bounds, to: nil)
    let inset = window.frame.width - chipFrame.maxX
    #expect((0...32).contains(inset))
    trailingInsets.append(inset)
    #expect(bar.items.dropLast().last?.itemIdentifier.rawValue == "restart")
    #expect(bar.items.filter { $0.itemIdentifier.rawValue == "restart" }.count == 1)
    bar.showUpdate(false)
    #expect(!bar.items.contains { $0.itemIdentifier.rawValue == "restart" })
  }
  #expect((trailingInsets.max() ?? 0) - (trailingInsets.min() ?? 0) <= 2)
}

@MainActor @Test func pdfFindBarNavigatesMatchesAndCloses() throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: directory)
  defer { try? FileManager.default.removeItem(at: directory) }
  let file = directory.appendingPathComponent("Find.pdf")
  let encoded = try textAppearance("River meets river", size: CGSize(width: 300, height: 400))
  try #require(Data(base64Encoded: encoded)).write(to: file)
  let reader = try Reader(url: file, store: store)
  defer { reader.close() }
  reader.findText()
  let host = try #require(reader.readingPane.subviews.compactMap { $0 as? NSHostingView<DocumentFindBar> }.first)
  host.rootView.search("river")
  #expect(host.rootView.result == "1 of 2")
  host.rootView.step(1)
  #expect(host.rootView.result == "2 of 2")
  host.rootView.step(1)
  #expect(host.rootView.result == "1 of 2")
  host.rootView.search("ocean")
  #expect(host.rootView.result == "No matches")
  host.rootView.close()
  #expect(host.superview == nil)
}

@MainActor @Test func pdfToolbarHidesAfterTrackingAreaReplacementWithoutAnExit() async throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: directory)
  defer { try? FileManager.default.removeItem(at: directory) }
  let file = directory.appendingPathComponent("Toolbar.pdf")
  let pdf = PDFDocument()
  pdf.insert(PDFPage(), at: 0)
  try #require(pdf.write(to: file))
  let reader = try Reader(url: file, store: store)
  defer { reader.close() }
  let window = try #require(reader.window)
  let pane = reader.readingPane
  // Put the toolbar away from the real pointer without moving it.
  let pointer = NSEvent.mouseLocation
  window.setFrameOrigin(NSPoint(x: pointer.x + 200, y: pointer.y + 200))
  window.contentView?.layoutSubtreeIfNeeded()
  pane.updateToolbarHover(inside: true)
  #expect(!pane.controls.isHidden)
  pane.updateTrackingAreas()  // No mouseExited event from the removed area.
  try await Task.sleep(for: .seconds(3))
  #expect(!pane.controls.isHidden)
  pane.updateTrackingAreas()  // Must keep the first deadline.
  try await Task.sleep(for: .seconds(3))
  #expect(pane.controls.isHidden)
}

@MainActor @Test func cameraCopiesPageAndResizedArea() async throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Capture.pdf")
  var media = CGRect(x: 0, y: 0, width: 500, height: 700)
  let ctx = try #require(CGContext(url as CFURL, mediaBox: &media, nil))
  let mark = CGRect(x: 85, y: 150, width: 80, height: 40)
  for i in 0...1 {
    ctx.beginPDFPage(nil)
    if i == 1 {
      ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
      ctx.fill(mark)
      ctx.fill(CGRect(x: 31, y: 51, width: 10, height: 10))
    }
    ctx.endPDFPage()
  }
  ctx.closePDF()

  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  var clipboard: Data?
  reader.copyPNG = { clipboard = $0; return true }
  reader.finishOpening(nil, position: nil)
  let window = try #require(reader.window)
  let page = try #require(reader.pdf.page(at: 1))
  let canvas = reader.canvas
  page.setBounds(CGRect(x: 30, y: 50, width: 400, height: 600), for: .cropBox)
  canvas.displayBox = .cropBox
  canvas.displayMode = .singlePage
  canvas.go(to: page)
  reader.setZoom(2)
  let deadline = ContinuousClock.now + .seconds(2)
  while canvas.currentPage !== page && ContinuousClock.now < deadline { await Task.yield() }
  #expect(canvas.currentPage === page)
  func copied() throws -> NSBitmapImageRep {
    let data = try #require(clipboard)
    return try #require(NSBitmapImageRep(data: data))
  }
  reader.capturePage()
  let full = try copied()
  #expect(full.pixelsWide == 800 && full.pixelsHigh == 1200)
  #expect((full.colorAt(x: 10, y: 1190)?.greenComponent ?? 1) < 0.1)
  #expect(reader.captureNotice != nil)
  #expect(window.attachedSheet == nil)

  for angle in [0, 90, 180, 270] {
    page.rotation = angle
    let destination = dir.appendingPathComponent("selection-\(angle).png")
    try Reader.savePNG(page, box: .cropBox, region: mark, to: destination)
    let data = try Data(contentsOf: destination)
    let image = try #require(NSBitmapImageRep(data: data))
    #expect(image.pixelsWide == (angle % 180 == 0 ? 160 : 80))
    #expect(image.pixelsHigh == (angle % 180 == 0 ? 80 : 160))
    #expect((image.colorAt(x: 10, y: 10)?.greenComponent ?? 1) < 0.1)
  }
  page.rotation = 0
  reader.fit()
  window.contentView?.layoutSubtreeIfNeeded()
  reader.startArea()
  let area = try #require(reader.activeArea)
  let box = area.convert(canvas.convert(mark, from: page), from: canvas)
  func drag(_ start: CGPoint, _ end: CGPoint) throws {
    func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
      try #require(NSEvent.mouseEvent(with: type, location: area.convert(point, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 1, clickCount: 1, pressure: 1))
    }
    area.mouseDown(with: try event(.leftMouseDown, start))
    area.mouseDragged(with: try event(.leftMouseDragged, end))
    area.mouseUp(with: try event(.leftMouseUp, end))
  }
  let mid = CGPoint(x: box.midX, y: box.midY)
  try drag(box.origin, mid)
  try drag(mid, CGPoint(x: box.maxX, y: box.maxY))
  let stack = try #require(area.palette?.content as? NSStackView)
  let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
  #expect(buttons.contains { $0.title == "Save as PNG…" })
  let button = try #require(buttons.first { $0.title == "Copy Image" })
  button.performClick(nil)
  #expect(reader.activeArea == nil)
  let crop = try copied()
  #expect(abs(crop.pixelsWide - 160) <= 1 && abs(crop.pixelsHigh - 80) <= 1)
  #expect((crop.colorAt(x: 70, y: 35)?.greenComponent ?? 1) < 0.1)
  // Use a private settings suite and a missing executable so the UI test is offline.
  let suite = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: suite))
  defer { prefs.removePersistentDomain(forName: suite) }
  let connections = AIConnections(preferences: prefs)
  connections.preferred = .server
  prefs.set(dir.appendingPathComponent("missing-codex").path, forKey: connections.key(.server))
  prefs.set(dir.appendingPathComponent("missing-claude").path, forKey: connections.key(.claude))
  let chat = ReaderChat(reader: reader, connections: connections)
  reader.aiChat = chat
  for title in ["Ask AI", "Summarise", "Extract Text"] {
    reader.startArea()
    let overlay = try #require(reader.activeArea)
    let frame = overlay.convert(canvas.convert(mark, from: page), from: canvas)
    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
      try #require(NSEvent.mouseEvent(with: type, location: overlay.convert(point, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 1, clickCount: 1, pressure: 1))
    }
    overlay.mouseDown(with: try mouse(.leftMouseDown, frame.origin))
    overlay.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: frame.maxX, y: frame.maxY)))
    let palette = try #require(overlay.palette?.content as? NSStackView)
    let action = try #require(palette.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == title })
    action.performClick(nil)
    #expect(reader.activeArea == nil)
    #expect(reader.aiHost != nil)
    let source = try #require(chat.chat.sources.last)
    #expect(source.locator == "2")
    let png = try #require(source.images.first)
    let bitmap = try #require(NSBitmapImageRep(data: png))
    #expect(abs(bitmap.pixelsWide - 160) <= 1 && abs(bitmap.pixelsHigh - 80) <= 1)
    #expect((bitmap.colorAt(x: 70, y: 35)?.greenComponent ?? 1) < 0.1)
    #expect(chat.error.isEmpty == (title == "Ask AI"))
    reader.closeAI()
    window.contentView?.layoutSubtreeIfNeeded()
    reader.fit()
  }
}

@MainActor @Test func readerChatPinsAndRestoresSources() async throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: directory)
  let suite = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: suite))
  defer {
    prefs.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: directory)
  }
  let connections = AIConnections(preferences: prefs)
  connections.preferred = .cli
  #expect(AIConnections(preferences: prefs).preferred == .cli)
  let doc = PDFDocument()
  for _ in 0..<3 { doc.insert(PDFPage(), at: doc.pageCount) }
  let url = directory.appendingPathComponent("Book.pdf")
  try #require(doc.write(to: url))
  let input = try #require(PDFDocument(url: url))
  let source = try await AIPageContext.pageSource(input, box: .cropBox, first: 2, last: 3)
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  reader.finishOpening(nil, position: nil)
  let chat = ReaderChat(reader: reader, connections: connections)
  chat.addPages(0, 2)
  #expect(!chat.error.isEmpty)
  chat.attach(source)
  let range = try #require(chat.chat.sources.first)
  #expect(range.label == "Pages 2–3")
  #expect(range.images.count == 2)
  reader.showPage(try #require(reader.pdf.page(at: 0)))
  #expect(chat.chat.sources.first?.id == range.id)
  let reopened = ReaderChat(reader: reader, connections: connections)
  #expect(reopened.chat.sources.isEmpty)
  reopened.refreshContext()
  while reopened.busy { await Task.yield() }
  #expect(reopened.chat.sources.first?.preview?.location == "p. 1")
  #expect(reopened.saved.count == 1)
  let previous = try #require(reopened.saved.first)
  reopened.open(previous)
  reopened.refreshContext()
  #expect(reopened.chat.sources.first?.id == range.id)
  reopened.deleteCurrent()
  #expect(ReaderChat(reader: reader, connections: connections).saved.isEmpty)
}

@MainActor @Test func aiDividerResizesRestoresAndResets() throws {
  _ = NSApplication.shared
  let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let store = Store(directory: directory)
  let suite = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: suite))
  defer {
    prefs.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: directory)
  }
  let connections = AIConnections(preferences: prefs)
  connections.preferred = .cli
  for tool in [Connection.cli, .claude] {
    prefs.set(directory.appending(path: "missing").path, forKey: connections.key(tool))
  }
  let doc = PDFDocument()
  for index in 0..<3 {
    let page = PDFPage()
    page.setBounds(CGRect(x: 0, y: 0, width: index == 1 ? 6000 : 9500, height: 8000), for: .mediaBox)
    doc.insert(page, at: doc.pageCount)
  }
  let url = directory.appending(path: "Resize.pdf")
  try #require(doc.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  reader.finishOpening(nil, position: nil)
  reader.aiChat = ReaderChat(reader: reader, connections: connections)
  let window = try #require(reader.window)
  func layout(_ width: CGFloat) {
    window.setContentSize(NSSize(width: width, height: 700))
    window.contentView?.layoutSubtreeIfNeeded()
  }
  reader.showAI(preferences: prefs)
  layout(1400)
  let host = try #require(reader.aiHost)
  let divider = try #require(reader.aiDivider)
  let initial = host.frame.width
  let x = divider.convert(NSPoint(x: divider.bounds.midX, y: 100), to: nil).x
  func event(_ type: NSEvent.EventType, _ delta: CGFloat, clicks: Int = 1) throws -> NSEvent {
    try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x + delta, y: 100),
      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
      eventNumber: 1, clickCount: clicks, pressure: 1))
  }
  #expect(abs(divider.frame.midX - host.frame.minX) <= 1)
  #expect(divider.frame.height == host.frame.height)
  let parent = try #require(reader.readingPane.superview)
  let center = divider.convert(NSPoint(x: divider.bounds.midX, y: 100), to: parent)
  #expect(reader.readingPane.hitTest(center) === divider)
  let canvas = reader.canvas
  let page = try #require(reader.pdf.page(at: 1))
  canvas.displayMode = .singlePageContinuous
  reader.fit()
  reader.showPage(page)
  func checkFit() {
    let rect = canvas.convert(page.bounds(for: canvas.displayBox), from: page)
    #expect(reader.fitsPage)
    #expect(canvas.currentPage === page)
    if canvas.displayMode == .singlePageContinuous {
      for other in [0, 2].compactMap({ reader.pdf.page(at: $0) }) {
        let adjacent = canvas.convert(other.bounds(for: canvas.displayBox), from: other)
        #expect(!canvas.bounds.intersects(adjacent))
      }
    }
    #expect(canvas.visiblePages.count == 1)
    #expect(abs(min(canvas.bounds.width - rect.width, canvas.bounds.height - rect.height) - 12) < 2)
    #expect(canvas.bounds.insetBy(dx: -1, dy: -1).contains(rect))
  }
  checkFit()
  divider.mouseDown(with: try event(.leftMouseDown, 0))
  for delta in stride(from: -240, through: -270, by: -1) {
    divider.mouseDragged(with: try event(.leftMouseDragged, CGFloat(delta)))
    checkFit()
  }
  divider.mouseDragged(with: try event(.leftMouseDragged, -140))
  checkFit()
  #expect(abs(host.frame.width - initial - 140) <= 1)
  divider.mouseDragged(with: try event(.leftMouseDragged, 500))
  checkFit()
  #expect(host.frame.width == 310)
  divider.mouseDragged(with: try event(.leftMouseDragged, -100))
  checkFit()
  divider.mouseUp(with: try event(.leftMouseUp, -100))
  reader.actualSize()
  #expect(canvas.displayMode == .singlePageContinuous)
  #expect(canvas.currentPage === page)
  let saved = host.frame.width
  #expect(abs(saved - initial - 100) <= 1)
  layout(850)
  #expect(host.frame.width < saved)
  layout(1400)
  #expect(host.frame.width == saved)
  reader.closeAI()
  #expect(divider.superview == nil)
  reader.showAI(preferences: prefs)
  layout(1400)
  let reopened = try #require(reader.aiHost)
  #expect(reopened.frame.width == saved)
  let reset = try #require(reader.aiDivider)
  reset.mouseDown(with: try event(.leftMouseDown, 0, clicks: 2))
  #expect(reopened.frame.width == initial)
  #expect(!reader.fitsPage && canvas.scaleFactor == 1)
  #expect(prefs.double(forKey: AISidebarDivider.preferenceKey) == 0)
  reader.fit()
  reader.showPage(page)
  reader.closeAI()
  layout(1400)
  #expect(canvas.displayMode == .singlePageContinuous)
  reader.showAI(preferences: prefs)
  layout(1400)
  checkFit()
  reader.nextPage()
  #expect(canvas.currentPage === reader.pdf.page(at: 2))
  reader.previousPage()
  checkFit()
  reader.closeAI()
  #expect(canvas.displayMode == .singlePageContinuous)
  #expect(canvas.currentPage === page)
}
