import AppKit
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

final class Reader: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
  let store: Store
  let url: URL, identity = UUID().uuidString
  var pdf: PDFDocument
  let canvas = Canvas()
  let sidebar = Sidebar()
  let switcher = NSSegmentedControl(
    labels: ["Pages", "Bookmarks"], trackingMode: .selectOne, target: nil, action: nil)
  let pageLabel = NSTextField(labelWithString: "")
  let cloudLabel = NSTextField(labelWithString: "")
  let split = NSSplitView()
  var rustDraft: Data?
  var rustBaseLength: Int?
  private(set) var dirty = false {
    didSet {
      guard dirty != oldValue else { return }
      let name = entry.name
      window?.title = dirty ? "● Unsaved — " + name : name
      window?.tab.title = dirty ? "● " + name : name
      window?.isDocumentEdited = dirty
      App.shared.model.revision += 1
    }
  }
  var onlyNewMarks = true
  var newMarks: [String] = []
  var ink = NSColor.systemYellow
  lazy var markupPalette = MarkupPalette(self)
  var entry: Entry { store.entry(url) ?? openingEntry }
  private let openingEntry: Entry
  var readingMoved = false
  var canResumeRemote = true
  var restoring = true, readingWork: DispatchWorkItem?
  var refreshTimer: Timer?
  var positionKeyCache: (PDFPage, String)?
  init(url: URL, store: Store = .shared, in existing: WorkspaceWindow? = nil, document: PDFDocument? = nil) throws {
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
    w.tab.title = record.name
    w.representedURL = self.url
    w.tabbingIdentifier = "SimplePDF.Documents"
    w.tabbingMode = .automatic
    w.minSize = NSSize(width: 560, height: 380)
    w.delegate = self
    w.isReleasedWhenClosed = false
    if existing == nil { w.center() }
    canvas.reader = self
    canvas.display(doc)
    canvas.autoScales = true
    canvas.displaysPageBreaks = true
    canvas.displayMode =
      defaults.string(forKey: "layout") == "Single page" ? .singlePage : .singlePageContinuous
    sidebar.configure(self)
    switcher.target = self
    switcher.action = #selector(toggleMode)
    switcher.selectedSegment = 0
    let side = sidebar.pane(switcher: switcher)
    split.isVertical = true
    split.dividerStyle = .thin
    split.addArrangedSubview(side)
    split.addArrangedSubview(canvas)
    w.contentView = split
    split.setPosition(228, ofDividerAt: 0)
    split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
    let bar = NSToolbar(identifier: "Reader")
    bar.delegate = self
    bar.displayMode = .iconOnly
    w.toolbar = bar
    applyAppearance()
    NotificationCenter.default.addObserver(
      self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: canvas)
    NotificationCenter.default.addObserver(
      self, selector: #selector(viewChanged), name: .PDFViewScaleChanged, object: canvas)
    if let clip = canvas.documentView?.enclosingScrollView?.contentView {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(viewChanged), name: NSView.boundsDidChangeNotification,
        object: clip)
    }
    _ = markupPalette
    sidebar.reload()
    pageChanged()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if defaults.string(forKey: "zoom") == "Actual size" {
        self.canvas.autoScales = false
        self.canvas.scaleFactor = 1
      }
      self.restore(record.position)
      self.restoring = false
    }
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
      self?.checkUpdates()
    }
    captureDiskStamp()
  }
  required init?(coder: NSCoder) { fatalError() }
  var stamp: Date?
  func captureDiskStamp() {
    stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
  }
  func checkUpdates() {
    if let issue = store.persistenceIssue {
      cloudLabel.stringValue = issue
    } else if entry.driveID == nil {
      cloudLabel.stringValue = "On this Mac"
    }
    if entry.driveID != nil { Drive.shared.schedule() }
    let current = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate
    if let current, current != stamp, !dirty, let d = PDFDocument(url: url), !d.isLocked {
      replace(d)
      captureDiskStamp()
    }
  }
  func replace(_ doc: PDFDocument) {
    markupPalette.dismiss()
    let position = entry.position
    restoring = true
    readingWork?.cancel()
    canvas.chosen = nil
    pdf = doc
    sidebar.collapsed.removeAll()
    canvas.display(doc)
    sidebar.reload()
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
    let r = page.bounds(for: .cropBox)
    canvas.go(
      to: PDFDestination(
        page: page, at: NSPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)))
  }
  func remember() {
    guard readingMoved, !restoring, defaults.object(forKey: "remember") as? Bool != false,
      let d = canvas.currentDestination, let page = d.page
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
  @objc func viewChanged() {
    canvas.refreshHandle()
    guard !restoring, window?.isKeyWindow == true else { return }
    readingMoved = true
    readingWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.remember() }
    readingWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
  }
  @objc func pageChanged() {
    let i = canvas.currentPage.map { pdf.index(for: $0) } ?? 0
    pageLabel.stringValue = "\(i+1) of \(pdf.pageCount)"
    sidebar.selectPage(i)
    viewChanged()
  }
  func applyAppearance() {
    let regular = defaults.string(forKey: "material") == "Regular"
    window?.toolbarStyle = regular ? .expanded : .unified
    for item in window?.toolbar?.items ?? [] {
      if #available(macOS 26, *) { item.isBordered = !regular && item.view == nil }
    }
    let dark = window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let p = palettes[defaults.string(forKey: "palette") ?? "system"]
    sidebar.backgroundColor = p.map { color($0.sidebar[dark ? 1 : 0]) } ?? .windowBackgroundColor
    switcher.selectedSegmentBezelColor = p.map { color($0.accent[dark ? 1 : 0]) }
    canvas.documentView?.wantsLayer = true
    let filter = CIFilter(name: "CIColorInvert")
    let filters: [CIFilter] = dark ? [filter].compactMap { $0 } : []
    canvas.documentView?.contentFilters = filters
    sidebar.darkPages = dark
    sidebar.reloadData()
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
  func applyCore(_ edits: [[String: Any]], markIDs: [String] = []) throws {
    guard !edits.isEmpty else { return }
    let base = try currentBytes()
    let prefix = rustBaseLength ?? base.count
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
    bytes.append(try CoreRevision.tail(base: base, edits: prepared))
    guard let document = PDFDocument(data: bytes), document.pageCount > 0 else {
      throw Failure("The edited PDF could not be reopened.")
    }
    let wasOnlyMarks = onlyNewMarks
    let destination = canvas.currentDestination
    let number = destination?.page.map { pdf.index(for: $0) }
    replace(document)
    if let number, let page = document.page(at: min(number, document.pageCount - 1)),
      let destination
    {
      canvas.go(to: PDFDestination(page: page, at: destination.point))
    }
    dirty = true
    sidebar.reload()
    pageChanged()
    rustDraft = bytes
    rustBaseLength = prefix
    onlyNewMarks = wasOnlyMarks && !markIDs.isEmpty
    newMarks += markIDs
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
          if entry.driveID != nil, onlyNewMarks, !newMarks.isEmpty {
            let old = try Data(contentsOf: target)
            let oldHash = checksum(old)
            let prior = MarkJournal.read(url)
            let extend = prior?.saved == oldHash
            let journal = MarkJournal(
              base: extend ? prior!.base : oldHash, saved: checksum(data),
              ids: (extend ? prior!.ids : []) + newMarks)
            try JSONEncoder().encode(journal).write(to: MarkJournal.url(url), options: .atomic)
          }
          try CoreRevision.commit(data, baseLength: prefix, to: target)
        } catch { writeError = error }
      }
      if let e = writeError ?? coordError { throw e }
      captureDiskStamp()
      newMarks = []
      onlyNewMarks = true
      rustDraft = nil
      rustBaseLength = nil
      dirty = false
      remember()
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
    markupPalette.stop()
    remember()
    readingWork?.cancel()
    refreshTimer?.invalidate()
    App.shared.release(self)
  }
  func windowDidBecomeKey(_ notification: Notification) { checkUpdates() }
  @objc func toggleMode() {
    sidebar.showBookmarks(switcher.selectedSegment == 1)
    pageChanged()
  }
  @objc func toggleSidebar() {
    let v = split.arrangedSubviews[0]
    v.isHidden.toggle()
    split.adjustSubviews()
  }
  @objc func zoomInAction() { canvas.zoomIn(nil) }
  @objc func zoomOutAction() { canvas.zoomOut(nil) }
  @objc func fit() { canvas.autoScales = true }
  @objc func goPage() {
    guard let s = ask("Go to page (1–\(pdf.pageCount))"), let n = Int(s), n > 0, n <= pdf.pageCount,
      let page = pdf.page(at: n - 1)
    else { return }
    canvas.go(to: page)
  }
  @objc func findText() {
    guard let text = ask("Find in PDF") else { return }
    if let match = pdf.findString(
      text, fromSelection: canvas.currentSelection, withOptions: .caseInsensitive)
      ?? pdf.findString(text, fromSelection: nil, withOptions: .caseInsensitive)
    {
      canvas.setCurrentSelection(match, animate: true)
      canvas.go(to: match)
    } else {
      NSSound.beep()
    }
  }
  @objc func highlight() { mark(.highlight) }
  @objc func underline() { mark(.underline) }
  @objc func strike() { mark(.strikeOut) }
  func mark(_ type: PDFAnnotationSubtype, selection: PDFSelection? = nil) {
    guard let selection = selection ?? canvas.currentSelection else { NSSound.beep(); return }
    let lines = selection.selectionsByLine()
    var edits: [[String: Any]] = []
    var ids: [String] = []
    for page in selection.pages where page.document === pdf {
      let rects = lines.filter { $0.pages.contains(page) }.map { $0.bounds(for: page) }.filter { !$0.isEmpty }
      guard !rects.isEmpty else { continue }
      let id = UUID().uuidString
      ids.append(id)
      let quads = rects.flatMap { r -> [CGFloat] in
        [r.minX,r.maxY,r.maxX,r.maxY,r.minX,r.minY,r.maxX,r.minY]
      }
      edits.append(["kind": "mark", "subtype": subtypeName(type), "id": id, "page": pdf.index(for: page),
        "rect": coordinates(rects.reduce(CGRect.null) { $0.union($1) }), "quads": quads, "color": rgb(ink)])
    }
    guard !edits.isEmpty else { return }
    do {
      try applyCore(edits, markIDs: ids)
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

  func editMarkup(_ annotation: PDFAnnotation, subtype: PDFAnnotationSubtype?, color: NSColor?, comment: String? = nil) {
    guard let page = annotation.page, page.document === pdf, let type = annotation.type,
      let index = page.annotations.filter(\.isTextMarkup).firstIndex(where: { $0 === annotation })
    else { markupPalette.dismiss(); return }
    var target: [String: Any] = ["ordinal": index, "subtype": type, "rect": coordinates(annotation.bounds)]
    target["name"] = (annotation.value(forAnnotationKey: objectID) as? String)
      ?? (annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String)
    let change: [String: Any]
    if let comment { change = ["kind": "comment", "text": comment] }
    else if let subtype, let color { change = ["kind": "style", "subtype": subtypeName(subtype), "color": rgb(color)] }
    else { change = ["kind": "delete"] }
    perform([["kind": "editMarkup", "page": pdf.index(for: page), "target": target, "change": change]])
  }
  @objc func addText() {
    guard let page = canvas.currentPage, let text = ask("Add text") else { return }
    let box = page.bounds(for: .cropBox)
    let rect = CGRect(x: box.midX - 85, y: box.midY - 18, width: 170, height: 36)
    place(page: page, bounds: rect, properties: ["text": text])
  }
  func place(page: PDFPage, bounds: CGRect, properties: [String: Any]) {
    let id = "simplepdf-object-" + UUID().uuidString
    var op = properties
    let index = pdf.index(for: page)
    op.merge(["kind": "place", "id": id, "rect": coordinates(bounds), "page": index]) { _, new in
      new
    }
    perform([op])
    canvas.chosen = pdf.page(at: index)?.annotations.first {
      $0.value(forAnnotationKey: objectID) as? String == id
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
      let id = a.value(forAnnotationKey: objectID) as? String
    else { return }
    perform([["kind": "remove", "page": pdf.index(for: page), "id": id]])
  }
  func updateRestartItem() {
    guard let bar = window?.toolbar else { return }
    let id = NSToolbarItem.Identifier("restart")
    if let index = bar.items.firstIndex(where: { $0.itemIdentifier == id }) {
      if !App.shared.update.ready { bar.removeItem(at: index) }
    } else if App.shared.update.ready {
      bar.insertItem(withItemIdentifier: id, at: bar.items.count)
    }
  }
  let items = ["sidebar", "page", "zoomOut", "zoomIn", "fit", "find", "status"]
  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    items.map { .init($0) } + [.flexibleSpace, .init("restart")]
  }
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.init("sidebar"), .flexibleSpace] + items.dropFirst().map { .init($0) }
      + (App.shared.update.ready ? [.init("restart")] : [])
  }
  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    let t = NSToolbarItem(itemIdentifier: id)
    t.target = self
    if id.rawValue == "restart" {
      t.target = App.shared
      t.action = #selector(App.reviewUpdate)
      t.label = "Update ready"
      t.toolTip = "Restart to use the installed update"
      t.image = NSImage(
        systemSymbolName: "arrow.up.circle", accessibilityDescription: "Update ready")
      return t
    }
    if id.rawValue == "page" {
      let b = NSButton(title: pageLabel.stringValue, target: self, action: #selector(goPage))
      b.bezelStyle = .inline
      b.bind(.title, to: pageLabel, withKeyPath: "stringValue")
      t.view = b
      t.label = "Go to Page"
      return t
    }
    if id.rawValue == "status" {
      t.view = cloudLabel
      t.label = "Sync Status"
      cloudLabel.font = .preferredFont(forTextStyle: .caption1)
      return t
    }
    let actions: [String: (String, String, Selector)] = [
      "sidebar": ("Sidebar", "sidebar.left", #selector(toggleSidebar)),
      "zoomOut": ("Zoom Out", "minus.magnifyingglass", #selector(zoomOutAction)),
      "zoomIn": ("Zoom In", "plus.magnifyingglass", #selector(zoomInAction)),
      "fit": ("Fit Page", "arrow.up.left.and.arrow.down.right", #selector(fit)),
      "find": ("Find", "magnifyingglass", #selector(findText)),
    ]
    guard let (label, symbol, sel) = actions[id.rawValue] else { return nil }
    t.label = label
    t.toolTip = label
    t.action = sel
    t.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    return t
  }
}
