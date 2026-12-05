import AppKit
import PDFKit

final class WorkspaceWindow: NSWindow {
  lazy var workspaceTabs = WorkspaceTabStrip(workspace: self)
  func toggleWorkspaceSidebar() {
    (delegate as? Reader)?.toggleSidebar()
    libraryPage?.sidebarHidden.toggle()
    epub?.sidebarHidden.toggle()
  }

  func installWorkspaceTabs() {
    workspaceTabs.refresh()
  }

  override func becomeKey() {
    super.becomeKey()
    workspaceTabs.refresh()
    DispatchQueue.main.async { [weak self] in self?.workspaceTabs.refresh() }
  }

  func setDocumentTabTitle(url: URL, store: Store, fallback: String) {
    tab.title = FileRow.displayTitle(store.libraryTitles()[url.standardizedFileURL.path] ?? fallback)
    tab.toolTip = tab.title
    tab.attributedTitle = isDocumentEdited ? NSAttributedString(string: "● " + tab.title) : nil
  }

  var libraryPage: LibraryPage?
  var epub: EPUBReader?
  var pendingTab: ReadingSession.Tab?
  var pendingStore: Store?
  var loadTask: Task<Void, Never>?
  var previewLoad: Task<Void, Never>?
  func cancelPendingLoad() {
    loadTask?.cancel(); loadTask = nil
    previewLoad?.cancel(); previewLoad = nil
    (contentView as? PendingDocumentView)?.clear()
  }

  func restoreWorkspaceFrame(_ saved: NSRect) {
    guard saved.width.isFinite, saved.height.isFinite, saved.width > 0, saved.height > 0,
          saved.origin.x.isFinite, saved.origin.y.isFinite else { return }
    let screens = NSScreen.screens
    func overlap(_ screen: NSScreen) -> CGFloat {
      let rect = saved.intersection(screen.visibleFrame)
      return rect.isNull ? 0 : rect.width * rect.height
    }
    let matching = screens.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) }
    guard let target = matching ?? NSScreen.main ?? screens.first else { return }
    let available = target.visibleFrame
    var frame = saved
    frame.size.width = min(saved.width, available.width)
    frame.size.height = min(saved.height, available.height)
    if matching == nil {
      frame.origin = NSPoint(x: floor(available.midX - frame.width / 2),
                             y: floor(available.midY - frame.height / 2))
    }
    setFrame(constrainFrameRect(frame, to: target), display: true)
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, let epub, let book = epub.webView, !epub.chapters.isEmpty,
       firstResponder === self || (firstResponder as? NSView)?.isDescendant(of: book) == true || firstResponder === book,
       event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
      switch event.specialKey {
      case .leftArrow, .upArrow, .pageUp: epub.previousScreen(); return
      case .rightArrow, .downArrow, .pageDown: epub.nextScreen(); return
      default: break
      }
    }
    super.sendEvent(event)
    // PDFKit also tracks the document under the floating controls. Resolve its cursor
    // updates after dispatch, and leave all positions outside the palette to AppKit.
    guard event.type == .mouseMoved || event.type == .cursorUpdate else { return }
    (delegate as? Reader)?.markupPalette.updatePointer(for: event)
  }

  override func newWindowForTab(_ sender: Any?) {
    App.shared.library(from: self)
  }
}

@MainActor final class LibraryPage: ObservableObject {
  let store: Store
  weak var window: WorkspaceWindow?
  @Published var sidebarHidden = false
  @Published var search = ""
  @Published var shelf: Shelf?
  @Published private(set) var opening: URL?

  init(window: WorkspaceWindow, shelf: Shelf, store: Store) {
    self.store = store
    self.window = window
    self.shelf = shelf
  }

  func open(_ url: URL) {
    guard opening == nil, let window, window.libraryPage === self else { return }
    if url.isEPUB { App.shared.open(url, from: window); return }
    opening = url
    Task {
      defer { opening = nil }
      let pdf = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
      guard window.libraryPage === self, !store.isRemoved(url) else { return }
      guard let pdf else { alert(Failure("This file could not be opened as a PDF.")); return }
      App.shared.open(url, from: window, document: pdf)
    }
  }
}

final class PendingDocumentView: NSView {
  let preview = NSImageView()
  private var interacted = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    addSubview(preview)
    preview.imageScaling = .scaleAxesIndependently
  }
  required init?(coder: NSCoder) { fatalError() }
  func show(_ image: CGImage, rect: CGRect, dark: Bool) {
    guard !interacted else { return }
    wantsLayer = true
    layer?.backgroundColor = (dark ? NSColor.black : NSColor.windowBackgroundColor).cgColor
    preview.wantsLayer = true
    preview.contentFilters = dark ? [CIFilter(name: "CIColorInvert")].compactMap { $0 } : []
    preview.frame = convert(rect, from: nil)
    preview.image = NSImage(cgImage: image, size: rect.size)
    displayIfNeeded()
  }
  func clear() { preview.image = nil }
  override func scrollWheel(with event: NSEvent) { interacted = true; clear(); super.scrollWheel(with: event) }
  override func setFrameSize(_ newSize: NSSize) {
    if newSize != frame.size { clear() }
    super.setFrameSize(newSize)
  }
}
