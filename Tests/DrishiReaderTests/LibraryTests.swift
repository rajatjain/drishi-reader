import AppKit
import Testing

@testable import DrishiReader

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

@Test @MainActor func sharedSidebarTracksDividerAcrossWindows() throws {
  _ = NSApplication.shared
  let previous = defaults.object(forKey: WorkspaceSplitView.widthKey)
  defer { defaults.set(previous, forKey: WorkspaceSplitView.widthKey) }
  defaults.set(210, forKey: WorkspaceSplitView.widthKey)
  func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
    if let match = view as? T { return match }
    for child in view.subviews {
      if let match = descendant(type, in: child) { return match }
    }
    return nil
  }
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")
  let reader = try Reader(url: fixtures.appendingPathComponent("preservation/base.pdf"), store: store)
  defer { reader.close() }
  let book = App.shared.showLibraryTab(in: nil, store: store)
  defer { book.close() }
  book.libraryPage?.open(fixtures.appendingPathComponent("river-guide.epub"))
  let bookContent = try #require(book.contentView)
  bookContent.layoutSubtreeIfNeeded()
  let epub = try #require(descendant(WorkspaceSplitView.self, in: bookContent))
  let library = App.shared.showLibraryTab(in: nil, store: store)
  defer { library.close() }
  let root = try #require(library.contentView)
  root.layoutSubtreeIfNeeded()
  let split = try #require(descendant(WorkspaceSplitView.self, in: root))
  let mode = try #require(descendant(WorkspaceModeControl.self, in: root))
  #expect(mode.segments.label(forSegment: 0) == "Thumbnails")
  #expect(mode.segments.frame.width > 100)
  #expect(mode.segments.frame.height > 12)
  #expect(library.toolbar?.items.contains { $0.label == "Open File…" } == true)
  #expect(split.arrangedSubviews[0].frame.width == 210)

  reader.split.sidebarHidden = true
  split.resizeSidebar(to: 242)
  let width = split.arrangedSubviews[0].frame.width
  #expect(width == 242)
  #expect(defaults.double(forKey: WorkspaceSplitView.widthKey) == 242)
  #expect(epub.arrangedSubviews[0].frame.width == width)
  reader.split.sidebarHidden = false
  #expect(abs(reader.split.arrangedSubviews[0].frame.width - width) < 0.5)
  reader.window?.setContentSize(CGSize(width: 720, height: 420))
  reader.split.layoutSubtreeIfNeeded()
  #expect(abs(reader.split.arrangedSubviews[0].frame.width - width) < 0.5)
}

@Test @MainActor func homeToolbarReusesTabAlongsidePDFAndEPUB() throws {
  _ = NSApplication.shared
  let app = App.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")
  let reader = try Reader(url: fixtures.appendingPathComponent("preservation/base.pdf"), store: store)
  defer { reader.close() }
  let pdf = try #require(reader.window as? WorkspaceWindow)
  func pressHome(_ window: WorkspaceWindow) throws {
    let item = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "home" })
    let action = try #require(item.action)
    #expect(NSApp.sendAction(action, to: item.target, from: item))
  }
  try pressHome(pdf)
  let home = try #require(pdf.tabbedWindows?.compactMap { $0 as? WorkspaceWindow }.first { $0.libraryPage?.shelf == .recent })
  defer { home.close() }
  #expect(home.title == "Home")
  #expect(home.libraryPage?.store === store)
  let epub = app.showLibraryTab(in: pdf, store: store)
  defer { epub.close() }
  epub.libraryPage?.open(fixtures.appendingPathComponent("river-guide.epub"))
  try #require(epub.epub != nil)
  try pressHome(epub)
  let homes = epub.tabbedWindows?.compactMap { $0 as? WorkspaceWindow }.filter { $0.libraryPage?.shelf == .recent } ?? []
  #expect(homes.count == 1 && homes.first === home)
  #expect(epub.epub != nil && reader.window === pdf)
}
