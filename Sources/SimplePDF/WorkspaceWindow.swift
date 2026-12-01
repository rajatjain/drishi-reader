import AppKit
import PDFKit

final class WorkspaceWindow: NSWindow {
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
    // The sidebar or window can still own focus after choosing Paginate. Route
    // unmodified reading arrows here while leaving text and native controls editable.
    if event.type == .keyDown, let epub, epub.paginated, !epub.chapters.isEmpty,
       event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
       !(firstResponder is NSText), !(firstResponder is NSControl && !(firstResponder is NSTableView)),
       let key = event.specialKey, key == .leftArrow || key == .rightArrow {
      epub.call("turn", key == .leftArrow ? -1 : 1)
      return
    }
    super.sendEvent(event)
    // PDFKit also tracks the document under the floating controls. Resolve its cursor
    // updates after dispatch, and leave all positions outside the palette to AppKit.
    guard event.type == .mouseMoved || event.type == .cursorUpdate else { return }
    (delegate as? Reader)?.markupPalette.updatePointer(for: event)
  }

  override func newWindowForTab(_ sender: Any?) {
    App.shared.showLibraryTab(in: self)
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
      guard window.libraryPage === self else { return }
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
