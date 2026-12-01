import AppKit
import Testing
import WebKit
@testable import SimplePDF

@Suite(.serialized) struct EPUBReaderTests {}

extension EPUBReaderTests {
@Test @MainActor func localEPUBSidebarRenderingAndResume() async throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let book = directory.appendingPathComponent("River.EPUB")
  let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/river-guide.epub")
  try FileManager.default.copyItem(at: fixture, to: book)

  func open() throws -> (WorkspaceWindow, EPUBReader) {
    let window = App.shared.showLibraryTab(in: nil, store: store)
    window.libraryPage?.open(book)
    let reader = try #require(window.epub)
    window.contentView?.layoutSubtreeIfNeeded()
    let view = try #require(reader.webView)
    // A locked or headless macOS session suspends WebKit animation frames.
    // Supply layout ticks for this test, as in FeedBasket’s WebKit workflow.
    view.configuration.userContentController.addUserScript(WKUserScript(source: """
      window.requestAnimationFrame = fn => setTimeout(() => fn(performance.now()), 16);
      window.cancelAnimationFrame = clearTimeout;
      """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let shell = try #require(EPUBReader.shell)
    view.loadFileURL(shell, allowingReadAccessTo: shell.deletingLastPathComponent())
    return (window, reader)
  }
  func wait(_ reader: EPUBReader, line: Int = #line, until condition: () -> Bool) async throws {
    for _ in 0..<150 {
      if let error = reader.error { throw Failure(error) }
      if condition() { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    let details = try await reader.webView?.evaluateJavaScript("""
      JSON.stringify({state:document.readyState,hidden:document.hidden,book:typeof book,
        rendering:typeof rendition, chapter:typeof toc, width:innerWidth,height:innerHeight})
      """)
    throw Failure("Timed out at line \(line). WebKit: \(String(describing: details)).")
  }
  let (window, reader) = try open()
  defer { if window.epub != nil { window.close() } }
  try await wait(reader) { reader.chapters.count == 2 }
  #expect(reader.chapters == ["Headwaters", "The riverbed"])
  func descendant<T: NSView>(_ type: T.Type, in view: NSView?, matching: (T) -> Bool) -> T? {
    guard let view else { return nil }
    if let match = view as? T, matching(match) { return match }
    for child in view.subviews {
      if let match = descendant(type, in: child, matching: matching) { return match }
    }
    return nil
  }
  let chapters = try #require(descendant(NSTableView.self, in: window.contentView) { $0.numberOfRows == 2 })
  chapters.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
  try await wait(reader) { reader.position?.chapter == 1 }
  let view = try #require(reader.webView)
  let originalWidth = defaults.object(forKey: "epubSidebarWidth")
  let originalMargins = defaults.object(forKey: "epubMargins")
  let originalPagination = defaults.object(forKey: "epubPaginated")
  defer {
    defaults.set(originalWidth, forKey: "epubSidebarWidth")
    defaults.set(originalMargins, forKey: "epubMargins")
    defaults.set(originalPagination, forKey: "epubPaginated")
  }
  reader.resizeSidebar(to: 200)
  reader.restoreSidebarWidth(500)
  #expect(reader.sidebarWidth == 200)
  reader.appearanceTab = true
  func marginPicker() -> NSSegmentedControl? {
    descendant(NSSegmentedControl.self, in: window.contentView) { $0.accessibilityLabel() == "Reading margins" }
  }
  try await wait(reader) { marginPicker() != nil }
  let margins = try #require(marginPicker())
  #expect(margins.segmentCount == 3)
  func selectMargin(_ index: Int) {
    margins.selectedSegment = index
    margins.sendAction(margins.action, to: margins.target)
  }
  for paginate in [false, true] {
    defaults.set(paginate, forKey: "epubPaginated")
    selectMargin(0)
    try await wait(reader) { reader.paginated == paginate && abs(view.bounds.width - ((window.contentView?.bounds.width ?? 0) - 201)) < 2 }
    try await Task.sleep(for: .milliseconds(450))
    _ = try await view.callAsyncJavaScript("""
      const c = rendition.getContents().find(c => c.sectionIndex === 1);
      await rendition.display(c.cfiFromNode(c.document.querySelectorAll("p")[40]));
      """, arguments: [:], in: nil, contentWorld: .page)
    try await Task.sleep(for: .milliseconds(450))
    // Measure actual visible text, independently of epub.js's reported location.
    let visibleWords = """
      (() => {
        const words = [];
        for (const c of rendition.getContents()) {
          const frame = c.window.frameElement.getBoundingClientRect();
          const paragraphs = Array.from(c.document.querySelectorAll("p"));
          paragraphs.forEach((p, i) => {
            const text = p.firstChild;
            for (const match of text.textContent.matchAll(/\\S+/g)) {
              const r = c.document.createRange();
              r.setStart(text, match.index); r.setEnd(text, match.index + match[0].length);
              const b = r.getBoundingClientRect();
              if (b.width && b.left + frame.left >= 0 && b.right + frame.left <= innerWidth + 1 &&
                  b.top + frame.top >= 0 && b.bottom + frame.top <= innerHeight + 1)
                words.push(c.sectionIndex + "/" + i + "/" + match.index);
            }
          });
        }
        return words;
      })()
      """
    func visible() async throws -> [String] {
      let fitsViewport = try await view.evaluateJavaScript("""
        [rendition.manager.container.getBoundingClientRect().width, innerWidth, rendition.manager.container.getBoundingClientRect().height, innerHeight]
        """) as? [Double]
      let dims = try #require(fitsViewport)
      #expect(abs(dims[0] - dims[1]) < 2 && abs(dims[2] - dims[3]) < 2, "Viewport dimensions \(dims)")
      return try #require(try await view.evaluateJavaScript(visibleWords) as? [String])
    }
    let anchor = try #require(try await visible().first)
    let trace = ReflowTrace()
    view.configuration.userContentController.add(trace, name: "traceReflow")
    _ = try await view.evaluateJavaScript("""
      window.traceResize = () => webkit.messageHandlers.traceReflow.postMessage(rendition.getContents().length);
      rendition.on("resized", traceResize);
      rendition.on("displayed", traceResize); null;
      """)
    let narrow = view.bounds.width
    selectMargin(1)
    try await wait(reader) { abs(view.bounds.width - (narrow - 40)) < 2 }
    try await Task.sleep(for: .milliseconds(850))
    let after = try await visible()
    #expect(after.contains(anchor), "Margin change (paginated=\(paginate)): lost \(anchor), first visible \(String(describing: after.first))")
    selectMargin(2)
    try await wait(reader) { abs(view.bounds.width - (narrow - 104)) < 2 }
    try await Task.sleep(for: .milliseconds(800))
    let wide = try await visible()
    let regularAnchor = try #require(after.first)
    #expect(wide.contains(regularAnchor), "Wide margins lost the reading position")
    let beforeRotation = try #require(wide.first)
    let originalFrame = window.frame
    window.setContentSize(NSSize(width: 700, height: 860))
    try await Task.sleep(for: .milliseconds(900))
    let rotated = try await visible()
    #expect(rotated.contains(beforeRotation), "Window orientation change lost the reading position")
    _ = try await view.evaluateJavaScript("""
      rendition.off("resized", traceResize); rendition.off("displayed", traceResize); null;
      """)
    view.configuration.userContentController.removeScriptMessageHandler(forName: "traceReflow")
    #expect(trace.chapterCounts.contains(0))
    #expect(trace.alwaysCovered)
    #expect(view.subviews.allSatisfy { $0.identifier?.rawValue != "EPUBReflowSnapshot" })
    window.setFrame(originalFrame, display: true)
    try await Task.sleep(for: .milliseconds(800))
  }
  let originalAlignment = defaults.string(forKey: "epubAlignment")
  defer { defaults.set(originalAlignment, forKey: "epubAlignment") }
  func alignmentControl() -> NSSegmentedControl? {
    descendant(NSSegmentedControl.self, in: window.contentView) { $0.segmentCount == 4 }
  }
  try await wait(reader) { alignmentControl() != nil }
  let control = try #require(alignmentControl())
  control.selectedSegment = 3
  control.sendAction(control.action, to: control.target)
  try await wait(reader) { reader.settings["alignment"] as? String == "justify" }
  var alignment: String?
  for _ in 0..<50 {
    alignment = try await view.evaluateJavaScript("""
      (() => { const c = rendition.getContents().find(c => c.sectionIndex === 1);
        return c && c.window.getComputedStyle(c.document.querySelector("p")).textAlign })()
      """) as? String
    if alignment == "justify" { break }
    try await Task.sleep(for: .milliseconds(50))
  }
  #expect(alignment == "justify")
  let session = ReadingSession(readers: [], libraries: [window], frontToBack: [window])
  #expect(session.groups.first?.tabs.first?.epubAppearance == true)
  window.close()
  #expect(store.entry(book)?.epubPosition?.chapter == 1)
  let (resumed, second) = try open()
  defer { resumed.close() }
  #expect(second.sidebarWidth == 200)
  try await wait(second) { !second.chapters.isEmpty && second.position?.chapter == 1 }
}

}

// Observe the renderer at the instant it clears and rebuilds its chapter frames.
@MainActor private final class ReflowTrace: NSObject, WKScriptMessageHandler {
  var chapterCounts: [Int] = []
  var alwaysCovered = true
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let count = message.body as? Int else { return }
    chapterCounts.append(count)
    let snapshot = message.webView?.subviews.last { $0.identifier?.rawValue == "EPUBReflowSnapshot" } as? NSImageView
    alwaysCovered = alwaysCovered && snapshot?.image != nil && snapshot?.isHidden == false
  }
}

extension EPUBReaderTests {
@MainActor @Test func paginatedEPUBRestartsAndTurnsPages() async throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: directory)
  defer { try? FileManager.default.removeItem(at: directory) }
  let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/river-guide.epub")
  let source = ProcessInfo.processInfo.environment["SIMPLEPDF_TEST_EPUB"].map(URL.init(fileURLWithPath:)) ?? fixture
  let saved = source == fixture ? EPUBPosition(cfi: "epubcfi(/6/4!/4/4/1:0)", revision: digest(try Data(contentsOf: fixture)),
    chapter: 1, progress: 0.5, readAt: 1) : try #require(Store.shared.entry(source)?.epubPosition)
  let file = directory.appendingPathComponent("Resume.epub")
  try FileManager.default.copyItem(at: source, to: file)
  store.put(Entry(path: file.path, name: file.lastPathComponent, opened: Date(), epubPosition: saved))
  let oldMode = defaults.object(forKey: "epubPaginated")
  defaults.set(true, forKey: "epubPaginated")
  defer { defaults.set(oldMode, forKey: "epubPaginated") }
  func restart(_ session: ReadingSession) async throws -> (App, WorkspaceWindow, EPUBReader, WKWebView) {
    let app = App()
    session.restore(in: app, store: Store(directory: directory))
    let window = try #require(app.libraryWindows.first)
    let reader = try #require(window.epub)
    window.contentView?.layoutSubtreeIfNeeded()
    let view = try #require(reader.webView)
    view.configuration.userContentController.addUserScript(WKUserScript(source: """
      window.requestAnimationFrame = fn => setTimeout(() => fn(performance.now()), 16);
      window.cancelAnimationFrame = clearTimeout;
      """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let shell = try #require(EPUBReader.shell)
    view.loadFileURL(shell, allowingReadAccessTo: shell.deletingLastPathComponent())
    for _ in 0..<150 where reader.chapters.isEmpty && reader.error == nil { try await Task.sleep(for: .milliseconds(100)) }
    #expect(reader.error == nil)
    try await Task.sleep(for: .milliseconds(800))
    return (app, window, reader, view)
  }
  let (app, window, reader, view) = try await restart(ReadingSession(legacy: [[file.path]]))
  defer { if window.epub != nil { window.close() } }
  let first = try #require(reader.position)
  #expect(first.chapter == saved.chapter)
  #expect(!reader.atEnd)
  func screen() async throws -> String {
    return try #require(try await view.evaluateJavaScript("visibleTextAnchor() || rendition.currentLocation().start.cfi") as? String)
  }
  func pressChevron(_ label: String) throws {
    func find(_ view: NSView) -> NSButton? {
      if let button = view as? NSButton, button.accessibilityLabel() == label { return button }
      for child in view.subviews { if let match = find(child) { return match } }
      return nil
    }
    let content = try #require(window.contentView)
    let button = try #require(find(content))
    #expect(button.isEnabled)
    #expect(button.sendAction(button.action, to: button.target))
  }
  let original = try await screen()
  try pressChevron("Next screen")
  try await Task.sleep(for: .milliseconds(500))
  let next = try await screen()
  #expect(next != original)
  try pressChevron("Previous screen")
  try await Task.sleep(for: .milliseconds(500))
  #expect(try await screen() == original)
  window.makeFirstResponder(view)
  func press(_ key: NSEvent.SpecialKey, _ code: UInt16) async throws {
    let character = String(try #require(UnicodeScalar(key.rawValue)))
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
      isARepeat: false, keyCode: code))
    window.sendEvent(event)
    try await Task.sleep(for: .milliseconds(350))
  }
  let pairs: [(NSEvent.SpecialKey, UInt16, NSEvent.SpecialKey, UInt16)] = [
    (.rightArrow, 124, .leftArrow, 123), (.downArrow, 125, .upArrow, 126), (.pageDown, 121, .pageUp, 116)
  ]
  for (forward, forwardCode, backward, backwardCode) in pairs {
    try await press(forward, forwardCode)
    #expect(try await screen() == next)
    try await press(backward, backwardCode)
    #expect(try await screen() == original)
  }
  // Find keeps its text-editing keys.
  reader.showFind = true
  try await Task.sleep(for: .milliseconds(600))
  let editor = try #require(window.firstResponder as? NSTextView)
  editor.insertText("river", replacementRange: editor.selectedRange())
  let finding = try await screen()
  try await press(.leftArrow, 123)
  #expect(editor.selectedRange().location == 4)
  #expect(try await screen() == finding)
  reader.showFind = false
  try await Task.sleep(for: .milliseconds(600))

  // Up and Down navigate chapter rows while Contents has keyboard focus.
  func chapterList(in view: NSView) -> NSTableView? {
    if let table = view as? NSTableView { return table }
    for child in view.subviews { if let table = chapterList(in: child) { return table } }
    return nil
  }
  let content = try #require(window.contentView)
  let table = try #require(chapterList(in: content))
  window.makeFirstResponder(table)
  try await press(.upArrow, 126)
  #expect(table.selectedRow == saved.chapter - 1)
  try await press(.downArrow, 125)
  #expect(table.selectedRow == saved.chapter)
  window.makeFirstResponder(view)

  // From the first screen in a chapter, paging back crosses the spine boundary.
  reader.call("goChapter", saved.chapter)
  try await Task.sleep(for: .milliseconds(400))
  try await press(.pageUp, 116)
  #expect((reader.position?.chapter ?? saved.chapter) < saved.chapter)
  try await press(.pageDown, 121)
  #expect(reader.position?.chapter == saved.chapter)
  defaults.set(false, forKey: "epubPaginated")
  try await Task.sleep(for: .milliseconds(700))
  // Center the viewport within the current chapter to avoid loading or trimming
  // adjacent chapters while measuring the single-screen scroll distance.
  _ = try await view.callAsyncJavaScript("""
    const c = rendition.getContents().find(c => c.sectionIndex === rendition.location.start.index);
    const paragraphs = c.document.querySelectorAll("p");
    await rendition.display(c.cfiFromNode(paragraphs[Math.floor(paragraphs.length / 2)]));
    """, arguments: [:], in: nil, contentWorld: .page)
  try await Task.sleep(for: .milliseconds(500))
  func scrollMetrics() async throws -> [Double] {
    try #require(try await view.evaluateJavaScript("""
      [rendition.manager.container.scrollTop, rendition.manager.container.clientHeight,
       parseFloat(getComputedStyle(rendition.manager.visible()[0].contents.document.body).lineHeight)]
      """) as? [Double])
  }
  for (forward, forwardCode, backward, backwardCode) in pairs {
    let before = try await scrollMetrics()
    try await press(forward, forwardCode)
    let after = try await scrollMetrics()
    #expect(abs(after[0] - before[0] - before[1] + before[2]) < 3)
    try await press(backward, backwardCode)
    let returned = try await scrollMetrics()
    #expect(abs(returned[0] - before[0]) < 2)
  }
  defaults.set(true, forKey: "epubPaginated")
  try await Task.sleep(for: .milliseconds(700))
  try await press(.rightArrow, 124)
  let ahead = try #require(reader.position)
  let session = ReadingSession(readers: [], libraries: app.libraryWindows, frontToBack: [window])
  reader.flushPosition()
  window.close()
  let (reopenedApp, reopened, resumed, restoredView) = try await restart(session)
  defer { reopened.close(); withExtendedLifetime(reopenedApp) {} }
  #expect(resumed.position?.chapter == ahead.chapter)
  let restored = try await restoredView.evaluateJavaScript("rendition.currentLocation().start.cfi") as? String
  #expect(restored == ahead.cfi)
}
}
