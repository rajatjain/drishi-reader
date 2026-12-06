import AppKit
import ImageIO
import PDFKit
import SwiftUI
import QuartzCore
import UniformTypeIdentifiers

final class Reader: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
  let store: Store
  let url: URL, identity = UUID().uuidString
  var pdf: PDFDocument
  let canvas = Canvas()
  let sidebar = Sidebar()
  lazy var modeControl = WorkspaceModeControl(["Pages", "Bookmarks"], label: "PDF sidebar", accessory: sidebar.searchField)
  var switcher: NSSegmentedControl { modeControl.segments }
  lazy var readingPane = ReadingPane(self)
  private(set) var fitsPage = false
  private var pendingFit: DispatchWorkItem?
  let cloudLabel = NSTextField(labelWithString: "")
  lazy var split = WorkspaceSplitView(sidebar: sidebar.pane(modeControl: modeControl), detail: readingPane)
  var rustDraft: Data?
  var rustBaseLength: Int?
  let documentUndo: UndoManager = {
    let manager = UndoManager()
    manager.groupsByEvent = false
    return manager
  }()
  var historyBase: Data?
  var draftRevision: DraftRevision?
  private(set) var dirty = false
  func updateDirty(_ edited: Bool) {
    guard edited != dirty else { return }
    dirty = edited
    if let window { window.tab.attributedTitle = edited ? NSAttributedString(string: "● " + window.tab.title) : nil }
    window?.isDocumentEdited = edited
    App.shared.model.revision += 1
  }
  let vision: VisionOCR
  var recognitionArea: RecognitionArea?
  var recognitionHost: NSHostingView<RecognitionResult>?
  var recognitionTask: Task<Void, Never>?
  let markupColors: MarkupColors
  lazy var markupPalette = MarkupPalette(self)
  var entry: Entry { store.entry(url) ?? openingEntry }
  private let openingEntry: Entry
  var readingMoved = false
  var canResumeRemote = true
  var restoring = true, readingWork: DispatchWorkItem?
  var refreshTimer: Timer?
  var positionKeyCache: (PDFPage, String)?
  init(url: URL, store: Store = .shared, in existing: WorkspaceWindow? = nil, document: PDFDocument? = nil, sessionTab: ReadingSession.Tab? = nil, prepared: [PDFPage]? = nil, markupColors: MarkupColors = MarkupColors(), vision: VisionOCR? = nil) throws {
    self.vision = vision ?? .shared
    self.markupColors = markupColors
    self.store = store
    self.url = url.standardizedFileURL
    openingEntry =
      store.entry(url)
      ?? Entry(path: url.standardizedFileURL.path, name: url.lastPathComponent, opened: Date())
    guard let doc = document ?? PDFDocument(url: url) else {
      throw Failure("This file could not be opened as a PDF.")
    }
    if doc.isLocked {
      let a = NSAlert()
      a.messageText = "Enter the PDF password"
      let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
      a.accessoryView = field
      a.addButton(withTitle: "Unlock")
      a.addButton(withTitle: "Cancel")
      a.window.initialFirstResponder = field
      guard a.runModal() == .alertFirstButtonReturn, doc.unlock(withPassword: field.stringValue)
      else { throw Failure("The PDF is locked.") }
    }
    guard doc.pageCount > 0 else { throw Failure("This PDF has no pages.") }
    pdf = doc
    let w = existing ?? WorkspaceWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1030, height: 750),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    if existing != nil {
      w.libraryPage = nil
      w.contentViewController = nil
      w.toolbar = nil
      w.styleMask.remove(.fullSizeContentView)
      w.titleVisibility = .visible
      w.contentMinSize = .zero
    }
    super.init(window: w)
    var record = openingEntry
    record.opened = Date()
    store.put(record)
    w.title = record.name
    w.setDocumentTabTitle(url: self.url, store: store, fallback: record.name)
    w.representedURL = self.url
    w.tabbingIdentifier = "DrishiReader.Documents"
    w.tabbingMode = .automatic
    w.minSize = NSSize(width: 560, height: 380)
    w.delegate = self
    w.isReleasedWhenClosed = false
    if existing == nil { w.center() }
    canvas.reader = self
    canvas.display(doc, prepared: prepared)
    canvas.autoScales = false
    canvas.minScaleFactor = 0.001
    canvas.maxScaleFactor = 64
    canvas.displaysPageBreaks = true
    canvas.displayMode =
      defaults.string(forKey: "layout") == "Single page" ? .singlePage : .singlePageContinuous
    sidebar.configure(self, bookmarks: sessionTab?.bookmarks == true)
    switcher.target = self
    switcher.action = #selector(toggleMode)
    switcher.selectedSegment = sidebar.bookmarks ? 1 : 0
    w.contentView = split
    w.initialFirstResponder = canvas
    w.makeFirstResponder(canvas)
    split.sidebarHidden = sessionTab?.sidebarHidden == true
    _ = WorkspaceToolbar(in: w, status: openingEntry.driveID == nil ? nil : cloudLabel)
    applyAppearance()
    NotificationCenter.default.addObserver(
      self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: canvas)
    NotificationCenter.default.addObserver(
      self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: canvas)
    if let clip = canvas.documentView?.enclosingScrollView?.contentView {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(viewChanged), name: NSView.boundsDidChangeNotification,
        object: clip)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(visionAvailabilityChanged),
      name: VisionOCR.availabilityChanged, object: self.vision)
    _ = markupPalette
    sidebar.reload()
    pageChanged()
    DispatchQueue.main.async { [weak self] in self?.finishOpening(sessionTab, position: record.position) }
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
      self?.checkUpdates()
    }
    captureDiskStamp()
  }
  func finishOpening(_ tab: ReadingSession.Tab?, position: Position?) {
    guard restoring else { return }
    window?.contentView?.layoutSubtreeIfNeeded()
    if tab?.fitsPage == true { fit() }
    else if let zoom = tab?.zoom, zoom.isFinite, zoom > 0 { setZoom(zoom) }
    else { applyDefaultZoom() }
    if let tab, tab.revision == renderRevision, let page = tab.centerPage, let center = tab.centerPoint,
       tab.readAt == position?.readAt, defaults.object(forKey: "remember") as? Bool != false {
      if fitsPage, let target = pdf.page(at: page) { showPage(target) }
      else { returnTo(ReadingStop(page: page, center: center)) }
    } else { restore(position) }
    restoring = false
    schedulePreview()
    sidebar.scheduleThumbnails()
  }
  required init?(coder: NSCoder) { fatalError() }
  private(set) var renderRevision: RenderRevision?
  var stamp: Date?
  func captureDiskStamp() {
    renderRevision = RenderRevision(url)
    stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
  }
  func checkUpdates() {
    if entry.driveID != nil {
      if let issue = store.persistenceIssue { cloudLabel.stringValue = issue }
      Drive.shared.schedule()
    }
    let current = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate
    if let current, current != stamp, !dirty, let d = PDFDocument(url: url), !d.isLocked {
      replace(d)
      captureDiskStamp()
    }
  }
  func replace(_ doc: PDFDocument, changedPages: IndexSet? = nil, external: Bool = true) {
    if external { clearEditHistory() }
    if changedPages == nil { previousStops.removeAll(); nextStops.removeAll() }
    markupPalette.dismiss()
    let position = entry.position
    restoring = true
    readingWork?.cancel()
    canvas.chosen = nil
    readingPane.closeFind()
    pdf = doc
    sidebar.collapsed.removeAll()
    canvas.display(doc)
    sidebar.documentChanged(on: changedPages)
    restore(position)
    restoring = false
  }
  func restore(_ p: Position?) {
    guard let p, defaults.object(forKey: "remember") as? Bool != false else { return }
    var index = max(0, min(pdf.pageCount - 1, p.page))
    if let key = p.pageKey, let guess = pdf.page(at: index), pageKey(guess) != key,
      let found = (0..<pdf.pageCount).first(where: { pdf.page(at: $0).map(pageKey) == key })
    {
      index = found
    }
    guard let page = pdf.page(at: index) else { return }
    if fitsPage { showPage(page); return }
    let r = page.bounds(for: .cropBox)
    canvas.go(
      to: PDFDestination(
        page: page, at: NSPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)))
  }
  private var readingDestination: PDFDestination? {
    if fitsPage, let page = canvas.currentPage {
      // A fitted landscape page can leave the viewport's top edge on another page.
      let box = page.bounds(for: .cropBox)
      return PDFDestination(page: page, at: CGPoint(x: box.minX, y: box.maxY))
    }
    return canvas.currentDestination
  }

  func remember() {
    guard readingMoved, !restoring, defaults.object(forKey: "remember") as? Bool != false,
      let d = readingDestination, let page = d.page
    else { return }
    let box = page.bounds(for: .cropBox)
    guard box.width > 0, box.height > 0 else { return }
    if positionKeyCache?.0 !== page { positionKeyCache = (page, pageKey(page)) }
    let x = (d.point.x - box.minX) / box.width
    let y = (d.point.y - box.minY) / box.height
    guard x.isFinite, y.isFinite else { return }
    var e = entry
    let pos = Position(
      page: pdf.index(for: page), x: min(1, max(0, x)), y: min(1, max(0, y)),
      readAt: Date().timeIntervalSince1970, pageKey: positionKeyCache?.1)
    if let prev = e.position, prev.page == pos.page, abs(prev.y - pos.y) < 0.001,
      abs(prev.x - pos.x) < 0.001
    {
      return
    }
    e.position = pos
    store.put(e)
    readingMoved = false
    canResumeRemote = false
  }
  private var previewTask: Task<Void, Never>?
  private var lastPreview: PreviewState?
  func schedulePreview() {
    previewTask?.cancel()
    guard !dirty, !restoring, !pdf.isEncrypted else { return }
    previewTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(750))
      guard !Task.isCancelled, let self, let w = window, w.isVisible, !dirty, !restoring,
            canvas.currentSelection == nil, canvas.chosen == nil, let revision = renderRevision,
            RenderRevision(url) == revision,
            defaults.object(forKey: "remember") as? Bool != false else { return }
      let position = entry.position
      guard let visiblePage = canvas.currentPage, let destination = readingDestination?.page,
            pdf.index(for: destination) == (position?.page ?? 0) else { return }
      let pageRect = canvas.convert(visiblePage.bounds(for: canvas.displayBox), from: visiblePage)
      let visible = pageRect.intersection(canvas.visibleRect)
      guard !visible.isEmpty, pageRect.width > 0, pageRect.height > 0 else { return }
      let crop = CGRect(x: (visible.minX-pageRect.minX)/pageRect.width,
                        y: (visible.minY-pageRect.minY)/pageRect.height,
                        width: visible.width/pageRect.width, height: visible.height/pageRect.height)
      let rect = canvas.convert(visible, to: nil)
      var state = PreviewState(revision: revision, page: position?.page ?? 0, x: position?.x ?? 0, y: position?.y ?? 1,
        zoom: canvas.scaleFactor, fit: fitsPage, hiddenSidebar: split.arrangedSubviews[0].isHidden,
        dark: w.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
        layout: defaults.string(forKey: "layout") ?? "Continuous scroll", sidebarWidth: split.arrangedSubviews[0].frame.width, windowSize: w.frame.size,
        backingScale: w.backingScaleFactor)
      let stop = currentStop
      state.setCenter(page: stop?.page, point: stop?.center)
      guard lastPreview != state, window?.tabGroup?.selectedWindow == nil || window?.tabGroup?.selectedWindow === window else { return }
      await store.renderCache.savePreview(for: url, state: state, visiblePage: pdf.index(for: visiblePage),
                                         pageSize: pageRect.size, crop: crop, rect: rect)
      if !Task.isCancelled { lastPreview = state }
    }
  }
  private var refreshControlsPending = false
  @objc func viewChanged() {
    if !refreshControlsPending {
      refreshControlsPending = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        refreshControlsPending = false
        readingPane.refresh()
        if sidebar.bookmarks, let page = canvas.currentPage {
          sidebar.selectPage(pdf.index(for: page))
        }
      }
    }
    canvas.refreshHandle()
    guard !restoring, window?.isKeyWindow == true else { return }
    schedulePreview()
    readingMoved = true
    readingWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.remember() }
    readingWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
  }
  func saveCurrentPagePNG() {
    guard let window, let page = canvas.currentPage else { return }
    let box = canvas.displayBox
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.nameFieldStringValue = "\(url.deletingPathExtension().lastPathComponent) - Page \(pdf.index(for: page) + 1).png"
    panel.beginSheetModal(for: window) { response in
      guard response == .OK, let destination = panel.url else { return }
      do {
        try Self.pagePNG(page, box: box).write(to: destination, options: .atomic)
      } catch { alert(error) }
    }
  }

  static func pagePNG(_ page: PDFPage, box: PDFDisplayBox) throws -> Data {
    let bounds = page.bounds(for: box)
    let rotated = page.rotation % 180 != 0
    let width = rotated ? bounds.height : bounds.width
    let height = rotated ? bounds.width : bounds.height
    guard width.isFinite, height.isFinite, width > 0, height > 0 else {
      throw Failure("This page has invalid dimensions.")
    }
    // Render at 144 dpi, with a memory bound for oversized sheets.
    let scale = min(2, 4096 / max(width, height))
    let pixelsWide = max(1, Int(ceil(width * scale)))
    let pixelsHigh = max(1, Int(ceil(height * scale)))
    guard let context = CGContext(data: nil, width: pixelsWide, height: pixelsHigh,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
      throw Failure("Could not create an image for this page.")
    }
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
    context.scaleBy(x: scale, y: scale)
    page.draw(with: box, to: context)
    let data = NSMutableData()
    guard let image = context.makeImage(),
          let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
      throw Failure("Could not create the PNG.")
    }
    CGImageDestinationAddImage(writer, image, nil)
    guard CGImageDestinationFinalize(writer) else { throw Failure("Could not encode this page as a PNG.") }
    return data as Data
  }

  @objc func pageChanged() {
    let i = canvas.currentPage.map { pdf.index(for: $0) } ?? 0
    readingPane.refresh()
    scheduleFit()
    sidebar.selectPage(i)
    viewChanged()
  }
  func applyAppearance() {
    readingPane.controls.applyAppearance()
    sidebar.headerSurface?.applyAppearance()
    sidebar.footerSurface?.applyAppearance()
    markupPalette.surface?.applyAppearance()
    (window?.toolbar as? WorkspaceToolbar)?.applyStyle()
    let dark = window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    sidebar.backgroundColor = .clear
    split.applyAppearance(palette: defaults.string(forKey: "palette") ?? "system",
                          material: defaults.string(forKey: "material") ?? "Follow macOS")
    canvas.documentView?.wantsLayer = true
    let filter = CIFilter(name: "CIColorInvert")
    let filters: [CIFilter] = dark ? [filter].compactMap { $0 } : []
    canvas.documentView?.contentFilters = filters
    if sidebar.darkPages != dark {
      sidebar.darkPages = dark
      if !sidebar.bookmarks {
        sidebar.reloadData()
        if let page = canvas.currentPage { sidebar.selectPage(pdf.index(for: page)) }
      }
    }
    canvas.backgroundColor = dark ? .black : .windowBackgroundColor
  }
  func perform(_ edits: [[String: Any]]) {
    do { try applyCore(edits) } catch { alert(error) }
  }
  func currentBytes() throws -> Data {
    if let rustDraft { return rustDraft }
    guard
      try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        == stamp
    else {
      throw Failure("The PDF changed on disk. Refresh the document before editing.")
    }
    return try Data(contentsOf: url)
  }
  func applyCore(_ edits: [[String: Any]]) throws {
    guard !edits.isEmpty else { return }
    let base = try currentBytes()
    let previous = draftRevision
    let prepared: [[String: Any]] = try edits.map { op in
      guard op["kind"] as? String == "place", let text = op["text"] as? String,
        let rect = op["rect"] as? [CGFloat], rect.count == 4
      else { return op }
      var prepared = op
      prepared["appearance"] = try textAppearance(
        text, size: CGSize(width: rect[2] - rect[0], height: rect[3] - rect[1]))
      return prepared
    }
    var bytes = base
    let tail = try CoreRevision.tail(base: base, edits: prepared)
    bytes.append(tail)
    var pages: IndexSet?
    if let damaged = try updateLiveMarkup(edits, revision: bytes) {
      pages = IndexSet(damaged.keys.map(pdf.index(for:)))
      markupPalette.dismiss()
      for (page, area) in damaged { canvas.didEditAnnotations(on: page, in: area) }
      if let pages { sidebar.annotationsChanged(on: pages) }
    } else {
      guard let document = PDFDocument(data: bytes), document.pageCount > 0 else {
        throw Failure("The edited PDF could not be reopened.")
      }
      replaceAfterEdit(document, edits: edits)
    }
    if previous == nil { historyBase = base }
    var changes = previous?.changes ?? DraftChanges()
    changes.record(edits)
    let next = changes.isEmpty ? nil : DraftRevision(parent: previous, tail: tail, changes: changes)
    setDraft(next, bytes: bytes)
    registerEdit(from: previous, to: next, pages: pages)
  }

  func replaceAfterEdit(_ document: PDFDocument, edits: [[String: Any]]) {
    let destination = canvas.currentDestination
    let number = destination?.page.map { pdf.index(for: $0) }
    var changedPages: IndexSet? = edits.isEmpty ? nil : IndexSet()
    for edit in edits {
      if edit["kind"] as? String == "bookmark" { continue }
      guard let kind = edit["kind"] as? String, ["mark", "editMarkup", "place", "resize", "remove"].contains(kind),
            let page = edit["page"] as? Int else { changedPages = nil; break }
      changedPages?.insert(page)
    }
    replace(document, changedPages: changedPages, external: false)
    if let number, let page = document.page(at: min(number, document.pageCount - 1)),
      let destination
    {
      canvas.go(to: PDFDestination(page: page, at: destination.point))
    }
    pageChanged()
  }
  @discardableResult func save() -> Bool {
    guard dirty else { return true }
    do {
      guard let data = rustDraft, let prefix = rustBaseLength else {
        throw Failure("Could not serialize the PDF.")
      }
      var coordError: NSError?
      var writeError: Error?
      NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordError)
      { target in
        do {
          let date = try target.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate
          guard date == stamp else {
            throw Failure(
              "The file changed on disk. Use File → Save a Copy to preserve your edits before reopening it."
            )
          }
          if entry.driveID != nil, let changes = draftRevision?.changes, changes.onlyMarkAdditions, !changes.addedMarks.isEmpty {
            let old = try Data(contentsOf: target)
            let oldHash = checksum(old)
            let prior = MarkJournal.read(url)
            let extend = prior?.saved == oldHash
            let journal = MarkJournal(
              base: extend ? prior!.base : oldHash, saved: checksum(data),
              ids: (extend ? prior!.ids : []) + changes.addedMarks.sorted())
            try JSONEncoder().encode(journal).write(to: MarkJournal.url(url), options: .atomic)
          }
          try CoreRevision.commit(data, baseLength: prefix, to: target)
        } catch { writeError = error }
      }
      if let e = writeError ?? coordError { throw e }
      captureDiskStamp()
      setDraft(nil, bytes: data)
      clearEditHistory()
      sidebar.cancelThumbnails()
      sidebar.scheduleThumbnails()
      remember()
      schedulePreview()
      if entry.driveID != nil {
        cloudLabel.stringValue = "Waiting to sync"
        Drive.shared.schedule()
      }
      return true
    } catch {
      alert(error)
      return false
    }
  }
  @objc func saveAction() { save() }
  @objc func saveCopy() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.pdf]
    panel.nameFieldStringValue = "Copy of " + entry.name
    guard panel.runModal() == .OK, let target = panel.url else { return }
    do {
      let data = try currentBytes()
      guard target.standardizedFileURL != url else {
        throw Failure("Choose a different filename.")
      }
      try data.write(to: target, options: .atomic)
    } catch { alert(error) }
  }
  func permitClose() -> Bool {
    guard dirty else { return true }
    let a = NSAlert()
    a.messageText = "Save changes to “\(entry.name)”?"
    a.addButton(withTitle: "Save")
    a.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
    a.addButton(withTitle: "Discard")
    switch a.runModal() {
    case .alertFirstButtonReturn: return save()
    case .alertThirdButtonReturn: return true
    default: return false
    }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool { permitClose() }
  func windowWillClose(_ notification: Notification) {
    previewTask?.cancel()
    sidebar.cancelThumbnails()
    endRecognitionArea()
    closeRecognitionResult()
    markupPalette.stop()
    remember()
    readingWork?.cancel()
    refreshTimer?.invalidate()
    App.shared.closingLastWorkspace(window)
    App.shared.release(self)
  }
  func windowDidBecomeKey(_ notification: Notification) { checkUpdates(); sidebar.scheduleThumbnails(); schedulePreview() }
  @objc func toggleMode() {
    sidebar.showBookmarks(switcher.selectedSegment == 1)
    pageChanged()
  }
  @objc func toggleSidebar() {
    split.sidebarHidden.toggle()
    if split.sidebarHidden { window?.makeFirstResponder(canvas) }
    sidebar.scheduleThumbnails()
  }
  struct ReadingStop: Equatable {
    let page: Int
    let center: CGPoint
  }
  private var previousStops: [ReadingStop] = []
  private var nextStops: [ReadingStop] = []
  var canGoBack: Bool { !previousStops.isEmpty }
  var canGoForward: Bool { !nextStops.isEmpty }
  var currentStop: ReadingStop? {
    guard let page = canvas.currentPage, let clip = canvas.documentView?.enclosingScrollView?.contentView else { return nil }
    let midpoint = NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
    return ReadingStop(page: pdf.index(for: page), center: canvas.convert(canvas.convert(midpoint, from: clip), to: page))
  }
  func visit(_ action: () -> Void) {
    let before = currentStop
    action()
    if let before, let after = currentStop, before != after {
      previousStops.append(before)
      nextStops.removeAll()
      readingPane.refresh()
    }
  }
  private func returnTo(_ stop: ReadingStop) {
    guard let page = pdf.page(at: stop.page), let scroll = canvas.documentView?.enclosingScrollView else { return }
    canvas.go(to: page)
    if fitsPage { fitCurrentPage(reveal: false) }
    let clip = scroll.contentView
    let point = clip.convert(canvas.convert(stop.center, from: page), from: canvas)
    var rect = clip.bounds
    rect.origin = NSPoint(x: point.x - rect.width / 2, y: point.y - rect.height / 2)
    clip.scroll(to: clip.constrainBoundsRect(rect).origin)
    scroll.reflectScrolledClipView(clip)
    readingPane.refresh()
  }
  @objc func previousPage() { turnPage(by: -1) }
  @objc func nextPage() { turnPage(by: 1) }
  private func turnPage(by step: Int) {
    guard let current = canvas.currentPage else { return }
    let index = pdf.index(for: current)
    guard (0..<pdf.pageCount).contains(index), (0..<pdf.pageCount).contains(index + step),
          let page = pdf.page(at: index + step) else { return }
    showPage(page)
  }
  func showPage(_ page: PDFPage) {
    canvas.go(to: page)
    if fitsPage { fitCurrentPage(page, reveal: true) }
    readingPane.refresh()
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(undoDocument(_:)): return documentUndo.canUndo
    case #selector(redoDocument(_:)): return documentUndo.canRedo
    case #selector(historyBack): return canGoBack
    case #selector(historyForward): return canGoForward
    default: return true
    }
  }
  @objc func historyBack() {
    guard let here = currentStop, let stop = previousStops.popLast() else { return }
    nextStops.append(here)
    returnTo(stop)
  }
  @objc func historyForward() {
    guard let here = currentStop, let stop = nextStops.popLast() else { return }
    previousStops.append(here)
    returnTo(stop)
  }
  @objc private func scaleChanged() { readingPane.refresh(); viewChanged() }
  @objc func goPage() { readingPane.focusPage() }

  func leaveFit() {
    guard fitsPage else { return }
    fitsPage = false
    pendingFit?.cancel()
    readingPane.refresh()
  }
  func setZoom(_ scale: CGFloat) {
    leaveFit()
    canvas.scaleFactor = scale
    readingPane.refresh()
  }
  @objc func zoomInAction() {
    if let next = ReadingPane.zoomSteps.first(where: { CGFloat($0) > canvas.scaleFactor * 100 + 0.01 }) {
      setZoom(CGFloat(next) / 100)
    } else { leaveFit(); canvas.zoomIn(nil) }
  }
  @objc func zoomOutAction() {
    if let next = ReadingPane.zoomSteps.last(where: { CGFloat($0) < canvas.scaleFactor * 100 - 0.01 }) {
      setZoom(CGFloat(next) / 100)
    } else { leaveFit(); canvas.zoomOut(nil) }
  }
  func applyDefaultZoom() {
    if defaults.string(forKey: "zoom") == "Actual size" { actualSize() } else { fit() }
  }
  @objc func actualSize() { setZoom(1) }
  func applyLayout() {
    canvas.displayMode = defaults.string(forKey: "layout") == "Single page" ? .singlePage : .singlePageContinuous
    scheduleFit()
  }
  func refitAfterResize(_ page: PDFPage) {
    guard !restoring, page.document === pdf else { return }
    fitCurrentPage(page, reveal: true)
  }
  private func scheduleFit() {
    guard fitsPage else { return }
    pendingFit?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.fitCurrentPage(reveal: false) }
    pendingFit = work
    DispatchQueue.main.async(execute: work)
  }
  @objc func fit() {
    fitsPage = true
    fitCurrentPage(reveal: true)
  }
  private func fitCurrentPage(_ targetPage: PDFPage? = nil, reveal: Bool) {
    guard fitsPage, let page = targetPage ?? canvas.currentPage, let docView = canvas.documentView,
      let scroll = docView.enclosingScrollView, canvas.scaleFactor > 0 else { return }
    let box = page.bounds(for: canvas.displayBox)
    let rendered = canvas.convert(box, from: page)
    let viewport = scroll.contentSize
    guard rendered.width > 0, rendered.height > 0, viewport.width > 12, viewport.height > 12 else { return }
    let scale = canvas.scaleFactor * min((viewport.width - 12) / rendered.width, (viewport.height - 12) / rendered.height)
    if abs(scale - canvas.scaleFactor) > 0.0005 { canvas.scaleFactor = scale }
    if reveal {
      let clip = scroll.contentView
      let target = clip.convert(canvas.convert(box, from: page), from: canvas)
      var visible = clip.bounds
      visible.origin = NSPoint(x: target.midX - visible.width / 2, y: target.midY - visible.height / 2)
      clip.scroll(to: clip.constrainBoundsRect(visible).origin)
      scroll.reflectScrolledClipView(clip)
    }
    readingPane.refresh()
  }
  @objc func findText() {
    readingPane.openFind()
  }
  @objc func highlight() { mark(.highlight) }
  @objc func underline() { mark(.underline) }
  @objc func strike() { mark(.strikeOut) }
  func mark(_ type: PDFAnnotationSubtype, selection: PDFSelection? = nil) {
    guard let selection = selection ?? canvas.currentSelection else { NSSound.beep(); return }
    let components = rgb(markupColors.color(for: type))
    let lines = selection.selectionsByLine()
    var edits: [[String: Any]] = []
    for page in selection.pages where page.document === pdf {
      let rects = lines.filter { $0.pages.contains(page) }.map { $0.bounds(for: page) }.filter { !$0.isEmpty }
      guard !rects.isEmpty else { continue }
      let id = UUID().uuidString
      let quads = rects.flatMap { r -> [CGFloat] in
        [r.minX,r.maxY,r.maxX,r.maxY,r.minX,r.minY,r.maxX,r.minY]
      }
      edits.append(["kind": "mark", "subtype": subtypeName(type), "id": id, "page": pdf.index(for: page),
        "rect": coordinates(rects.reduce(CGRect.null) { $0.union($1) }), "quads": quads, "color": components])
    }
    guard !edits.isEmpty else { return }
    do {
      try applyCore(edits)
      canvas.clearSelection()
    } catch { alert(error) }
  }

  private func subtypeName(_ type: PDFAnnotationSubtype) -> String {
    type.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }
  private func rgb(_ color: NSColor) -> [CGFloat] {
    let c = color.usingColorSpace(.sRGB) ?? .yellow
    return [c.redComponent,c.greenComponent,c.blueComponent]
  }

  @discardableResult func editMarkup(_ annotation: PDFAnnotation, subtype: PDFAnnotationSubtype?, color: NSColor?, comment: String? = nil) -> Bool {
    guard let page = annotation.page, page.document === pdf, let type = annotation.type,
      let index = page.annotations.filter(\.isTextMarkup).firstIndex(where: { $0 === annotation })
    else { markupPalette.dismiss(); return false }
    var target: [String: Any] = ["ordinal": index, "subtype": type, "rect": coordinates(annotation.bounds)]
    target["name"] = annotation.readerObjectID
      ?? (annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String)
    let change: [String: Any]
    if let comment { change = ["kind": "comment", "text": comment] }
    else if let subtype, let color { change = ["kind": "style", "subtype": subtypeName(subtype), "color": rgb(color)] }
    else { change = ["kind": "delete"] }
    do {
      try applyCore([["kind": "editMarkup", "page": pdf.index(for: page), "target": target, "change": change]])
      return true
    } catch { alert(error); return false }
  }
  @objc func addText() {
    guard let page = canvas.currentPage, let text = ask("Add text") else { return }
    let box = page.bounds(for: .cropBox)
    let rect = CGRect(x: box.midX - 85, y: box.midY - 18, width: 170, height: 36)
    place(page: page, bounds: rect, properties: ["text": text])
  }
  func place(page: PDFPage, bounds: CGRect, properties: [String: Any]) {
    let id = "drishi-reader-object-" + UUID().uuidString
    var op = properties
    let index = pdf.index(for: page)
    op.merge(["kind": "place", "id": id, "rect": coordinates(bounds), "page": index]) { _, new in
      new
    }
    perform([op])
    canvas.chosen = pdf.page(at: index)?.annotations.first {
      $0.readerObjectID == id
    }
  }
  @objc func addImage() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    guard let page = canvas.currentPage, panel.runModal() == .OK, let url = panel.url,
      let image = NSImage(contentsOf: url)
    else { return }
    let box = page.bounds(for: .cropBox)
    do {
      place(
        page: page,
        bounds: fitted(image.size, in: box.insetBy(dx: box.width / 4, dy: box.height / 4)),
        properties: try imageProperties(image))
    } catch { alert(error) }
  }
  @objc func deleteObject() {
    guard let a = canvas.chosen, let page = a.page,
      let id = a.readerObjectID
    else { return }
    perform([["kind": "remove", "page": pdf.index(for: page), "id": id]])
  }
}
