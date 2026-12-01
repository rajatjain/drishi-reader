import AppKit
import Testing
import WebKit
@testable import SimplePDF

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
  reader.call("goChapter", 1)
  try await wait(reader) { reader.position?.chapter == 1 }
  let view = try #require(reader.webView)
  var settings = reader.settings
  settings["alignment"] = "justify"
  settings["font"] = "Georgia"
  let alignment = try await view.callAsyncJavaScript("""
    await theme(settings);
    const c = rendition.getContents().find(c => c.sectionIndex === 1);
    return c.window.getComputedStyle(c.document.querySelector("p")).textAlign;
    """, arguments: ["settings": settings], in: nil, contentWorld: .page)
  #expect(alignment as? String == "justify")
  reader.appearanceTab = true
  let session = ReadingSession(readers: [], libraries: [window], frontToBack: [window])
  #expect(session.groups.first?.tabs.first?.epubAppearance == true)
  window.close()
  #expect(store.entry(book)?.epubPosition?.chapter == 1)
  let (resumed, second) = try open()
  defer { resumed.close() }
  try await wait(second) { !second.chapters.isEmpty && second.position?.chapter == 1 }
}
