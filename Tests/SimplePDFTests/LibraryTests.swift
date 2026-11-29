import AppKit
import Testing

@testable import SimplePDF

@Test @MainActor func libraryOpensAtReadableSize() throws {
  _ = NSApplication.shared
  let app = App.shared
  let window = app.showLibraryTab(in: nil)
  defer { window.close() }
  window.displayIfNeeded()
  let view = try #require(window.contentView)
  view.layoutSubtreeIfNeeded()
  #expect(view.bounds.width >= 680)
  #expect(view.bounds.height >= 420)
  #expect(max(window.minSize.width, window.contentMinSize.width) >= 680)
  #expect(max(window.minSize.height, window.contentMinSize.height) >= 420)
  #expect(abs(view.convert(view.bounds, to: nil).maxY - window.contentLayoutRect.maxY) < 1)
}

@Test func recentlyReadDocumentPrecedesAnEarlierOpen() {
  let first = Entry(path: "/a.pdf", name: "A", opened: Date(timeIntervalSince1970: 100),
    position: Position(page: 176, x: 0, y: 0, readAt: 300))
  let second = Entry(path: "/b.pdf", name: "B", opened: Date(timeIntervalSince1970: 200))
  #expect(first.lastUsed > second.lastUsed)
  #expect(second.lastUsed == second.opened)
}

@Test @MainActor func resumeReusesTheRecentsTab() async throws {
  _ = NSApplication.shared
  let app = App.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let url = directory.appendingPathComponent("Sample.pdf")
  let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/preservation/base.pdf")
  try FileManager.default.copyItem(at: fixture, to: url)
  let first = app.showLibraryTab(in: nil, shelf: .local, store: store)
  defer { first.close() }
  let tab = app.showLibraryTab(in: first, store: store)
  defer { tab.close() }
  let page = try #require(tab.libraryPage)
  #expect(page.shelf == .recent)
  #expect(first.libraryPage?.shelf == .local)
  #expect(first.tabbedWindows?.contains(tab) == true)
  let frame = tab.frame
  page.open(url)
  #expect(page.opening == url)
  for _ in 0..<100 where page.opening != nil { try await Task.sleep(for: .milliseconds(20)) }
  #expect(page.opening == nil)
  #expect(tab.libraryPage == nil)
  #expect(app.readers.first(where: { $0.url == url })?.window === tab)
  #expect(tab.tabbedWindows?.contains(first) == true)
  let libraryContent = try #require(tab.contentView)
  libraryContent.layoutSubtreeIfNeeded()
  #expect(abs(libraryContent.convert(libraryContent.bounds, to: nil).maxY - tab.contentLayoutRect.maxY) < 1)
  #expect(tab.frame == frame)
  let independent = app.showLibraryTab(in: nil, store: store)
  defer { independent.close() }
  #expect(independent.libraryPage?.shelf == .recent)
  #expect(independent.tabbedWindows?.contains(tab) != true)
}
