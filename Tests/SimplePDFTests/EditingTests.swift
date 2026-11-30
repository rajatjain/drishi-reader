import PDFKit
import Testing

@testable import SimplePDF

private func document(_ colors: [NSColor]) throws -> PDFDocument {
  let doc = PDFDocument()
  for c in colors {
    let image = NSImage(size: NSSize(width: 40, height: 20), flipped: false) { rect in
      c.setFill()
      rect.fill()
      return true
    }
    doc.insert(try photoPage(image, size: .init(width: 300, height: 400)), at: doc.pageCount)
  }
  return doc
}
@Test func fitPhoto() {
  #expect(
    fitted(.init(width: 400, height: 200), in: .init(x: 0, y: 0, width: 300, height: 400))
      == .init(x: 0, y: 125, width: 300, height: 150))
}
@Test func mergeAfterPageInsertion() throws {
  let doc = try document([.red])
  let bytes = try #require(doc.dataRepresentation())
  let p = try #require(doc.page(at: 0))
  let a = PDFAnnotation(
    bounds: .init(x: 30, y: 40, width: 50, height: 10), forType: .highlight, withProperties: nil)
  a.setValue("first", forAnnotationKey: objectID)
  p.addAnnotation(a)
  let local = try #require(doc.dataRepresentation())
  let remote = try document([.blue, .red])
  let journal = MarkJournal(base: checksum(bytes), saved: checksum(local), ids: ["first"])
  let remoteBytes = try #require(remote.dataRepresentation())
  let lp = PDFDocument(data: local)!.page(at: 0)!
  let rp = PDFDocument(data: remoteBytes)!.page(at: 1)!
  #expect(lp.annotations.first?.value(forAnnotationKey: objectID) as? String == "first")
  #expect(Merge.visualKey(lp) == Merge.visualKey(rp))
  let merged = try #require(Merge.replay(journal, local: local, remote: remoteBytes))
  #expect(PDFDocument(data: merged)?.page(at: 1)?.annotations.count == 1)
  let retry = try #require(Merge.replay(journal, local: local, remote: merged))
  #expect(PDFDocument(data: retry)?.page(at: 1)?.annotations.count == 1)
  let duplicates = try document([.red, .red])
  #expect(
    Merge.replay(journal, local: local, remote: try #require(duplicates.dataRepresentation()))
      == nil)
}
@Test func savedStampAndOutline() throws {
  let doc = try document([.white])
  let base = try #require(doc.dataRepresentation())
  let image = NSImage(size: .init(width: 20, height: 20), flipped: false) { r in
    NSColor.red.setFill()
    r.fill()
    return true
  }
  var stamp = try imageProperties(image)
  stamp.merge(["kind": "place", "page": 0, "id": "first-stamp", "rect": [20, 20, 80, 60]]) {
    _, new in new
  }
  let tail = try CoreRevision.tail(
    base: base,
    edits: [
      stamp,
      [
        "kind": "bookmark", "action": "add", "path": [], "title": "Chapter", "page": 0,
        "point": [0, 0],
      ],
      [
        "kind": "bookmark", "action": "child", "path": [0], "title": "Section", "page": 0,
        "point": [0, 0],
      ],
    ])
  let bytes = base + tail
  let reopened = try #require(PDFDocument(data: bytes))
  #expect(reopened.outlineRoot?.child(at: 0)?.child(at: 0)?.label == "Section")
  #expect(reopened.page(at: 0)?.annotations.first?.hasAppearanceStream == true)
}
@Test func structuralAndBookmarkMerge() throws {
  let original = try document([.red, .blue])
  let base = try #require(original.dataRepresentation())
  let local = try #require(PDFDocument(data: base))
  let remote = try #require(PDFDocument(data: base))
  let extra = try document([.green])
  local.insert(extra.page(at: 0)!, at: 1)
  let outline = PDFOutline()
  let entry = PDFOutline()
  entry.label = "Inserted"
  entry.destination = PDFDestination(page: local.page(at: 1)!, at: .zero)
  outline.insertChild(entry, at: 0)
  local.outlineRoot = outline
  let a = PDFAnnotation(
    bounds: .init(x: 20, y: 50, width: 30, height: 10), forType: .underline, withProperties: nil)
  a.setValue("remote", forAnnotationKey: objectID)
  remote.page(at: 1)!.addAnnotation(a)
  let l = try #require(local.dataRepresentation())
  let r = try #require(remote.dataRepresentation())
  let result = try #require(Merge.reconcile(base: base, local: l, remote: r))
  let merged = try #require(PDFDocument(data: result))
  #expect(merged.pageCount == 3)
  #expect(merged.page(at: 2)?.annotations.count == 1)
  #expect(merged.outlineRoot?.child(at: 0)?.destination?.page === merged.page(at: 1))
  let deleted = try #require(PDFDocument(data: base))
  deleted.removePage(at: 1)
  let d = try #require(deleted.dataRepresentation())
  #expect(Merge.reconcile(base: base, local: d, remote: r) == nil)
}
@Test @MainActor func localWindowExplicitSave() throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let url = directory.appendingPathComponent("Example.pdf")
  let original = try document([.red, .blue])
  let data = try #require(original.dataRepresentation())
  try data.write(to: url)
  let reader = try Reader(url: url, store: store)
  let window = try #require(reader.window)
  #expect(window.title == "Example.pdf")
  try reader.applyCore([["kind": "deletePage", "page": 1]])
  #expect(reader.dirty)
  reader.checkUpdates()
  #expect(window.title == "Example.pdf")
  #expect(window.tab.attributedTitle?.string == "● Example.pdf")
  #expect(window.isDocumentEdited)
  #expect(try Data(contentsOf: url) == data)
  #expect(reader.save())
  #expect(PDFDocument(url: url)?.pageCount == 1)
  #expect(!reader.dirty)
  #expect(window.title == "Example.pdf")
  #expect(window.tab.title == "Example.pdf")
  #expect(!window.isDocumentEdited)
  #expect(store.entry(url)?.driveID == nil)
  reader.refreshTimer?.invalidate()
}

@Test @MainActor func bookmarksAfterScrollingPastLastOutlineRow() throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let url = directory.appendingPathComponent("Chapters.pdf")
  let doc = try document(Array(repeating: .white, count: 45))
  try #require(doc.dataRepresentation()).write(to: url)
  let reader = try Reader(url: url, store: store)
  let window = try #require(reader.window)
  defer { window.close() }
  window.displayIfNeeded()
  let table = reader.sidebar
  func switchMode(_ segment: Int) {
    reader.switcher.selectedSegment = segment
    reader.toggleMode()
    window.contentView?.layoutSubtreeIfNeeded()
  }
  let last = try #require(reader.pdf.page(at: 44))
  reader.canvas.go(to: last)
  table.selectPage(44)
  switchMode(1)
  #expect(table.numberOfRows == 0)
  #expect(table.tableView(table, viewFor: table.tableColumns.first, row: 44) == nil)
  #expect(!reader.dirty)
  try reader.applyCore([
    ["kind": "bookmark", "action": "add", "path": [], "title": "Chapter", "page": 0, "point": [0, 0]],
    ["kind": "bookmark", "action": "child", "path": [0], "title": "Section", "page": 44, "point": [0, 0]],
  ])
  for _ in 0..<3 {
    switchMode(0)
    #expect(table.numberOfRows == 45)
    table.selectPage(44)
    switchMode(1)
    #expect(table.nodes.map { $0.node.label } == ["Chapter", "Section"])
    #expect(table.numberOfRows == 2)
    let current = reader.canvas.currentPage.map(reader.pdf.index(for:)) ?? 0
    #expect(table.node?.label == (current == 44 ? "Section" : "Chapter"))
    #expect(table.tableView(table, viewFor: table.tableColumns.first, row: 44) == nil)
  }
  let parent = try #require(table.nodes.first?.node)
  table.collapsed.insert(ObjectIdentifier(parent))
  table.reload(invalidate: false)
  #expect(table.nodes.count == 1)
  func search(_ query: String) {
    table.searchField.stringValue = query
    table.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: table.searchField))
  }
  search("sEcTiOn")
  #expect(table.nodes.map { $0.node.label } == ["Chapter", "Section"])
  #expect(table.nodes.map { $0.depth } == [0, 1])
  table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
  #expect(table.node?.destination?.page === reader.pdf.page(at: 44))
  search("missing")
  #expect(table.numberOfRows == 0)
  #expect(!table.emptyMessage.isHidden)
  search("")
  #expect(table.nodes.map { $0.node.label } == ["Chapter"])
  switchMode(0)
  #expect(table.searchField.isHidden)
  #expect(table.numberOfColumns == 1)
  let row = table.rect(ofRow: 20)
  #expect(table.insertionRow(proposed: 20, operation: .on, pointer: NSPoint(x: 1, y: row.minY + 2)) == 20)
  #expect(table.insertionRow(proposed: 20, operation: .on, pointer: NSPoint(x: 1, y: row.maxY - 2)) == 21)
  #expect(table.insertionRow(proposed: 45, operation: .above, pointer: .zero) == 45)
  #expect(window.tab.attributedTitle?.string == "● Chapters.pdf")
  #expect(reader.save())
  #expect(window.title == "Chapters.pdf")
}

private final class FakeDrive: URLProtocol {
  static var remote = Data(), networkAvailable = true, ignoreCondition = false, uploads = 0
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard Self.networkAvailable else {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      return
    }
    let url = request.url!
    var code = 200
    var bytes = Data()
    let metadata = {
      try! JSONSerialization.data(withJSONObject: [
        "etag": "revision-one", "title": "Trip.pdf", "md5Checksum": checksum(Self.remote),
      ])
    }
    switch (url.path, request.httpMethod) {
    case ("/token", "POST"): bytes = Data(#"{"access_token":"fake"}"#.utf8)
    case ("/drive/v2/files/trip", "GET"): bytes = metadata()
    case ("/drive/v3/files", "POST"): bytes = Data(#"{"id":"probe"}"#.utf8)
    case ("/upload/drive/v2/files/probe", "PUT"): code = Self.ignoreCondition ? 200 : 412
    case ("/drive/v3/files/probe", "DELETE"): code = 204
    case ("/upload/drive/v2/files/trip", "PUT"):
      guard request.value(forHTTPHeaderField: "If-Match") == "revision-one" else {
        fatalError("Missing write precondition")
      }
      Self.uploads += 1
      if let data = request.httpBody {
        Self.remote = data
      } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
          let n = stream.read(&buffer, maxLength: buffer.count)
          if n <= 0 { break }
          data.append(contentsOf: buffer.prefix(n))
        }
        Self.remote = data
      }
      bytes = metadata()
    case ("/drive/v3/files", "GET"): bytes = Data(#"{"files":[]}"#.utf8)
    default: code = 404
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: bytes)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
@Test @MainActor func offlineSaveAndConditionalUpload() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let url = dir.appendingPathComponent("Trip.pdf")
  let entry = Entry(
    path: url.path, name: "Trip.pdf", driveID: "trip", account: "test", opened: Date())
  store.put(entry)
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [FakeDrive.self]
  let drive = Drive(
    store: store, session: URLSession(configuration: config),
    credentials: Credentials(
      client: Client(client_id: "test", client_secret: nil), refresh: "test", account: "test"))
  let base = try #require(try document([.red]).dataRepresentation())
  let local = try #require(try document([.red, .blue]).dataRepresentation())
  FakeDrive.remote = base
  FakeDrive.uploads = 0
  try local.write(to: url)
  try drive.writeState(SyncState(base: checksum(base)), url)
  FakeDrive.networkAvailable = false
  do {
    try await drive.sync(entry)
    Issue.record("Unexpected offline success")
  } catch {}
  #expect(try Data(contentsOf: url) == local)
  FakeDrive.networkAvailable = true
  FakeDrive.ignoreCondition = true
  do {
    try await drive.sync(entry)
    Issue.record("An unguarded upload was allowed")
  } catch {}
  #expect(FakeDrive.uploads == 0)
  #expect(FakeDrive.remote == base)
  FakeDrive.ignoreCondition = false
  try await drive.sync(entry)
  #expect(FakeDrive.remote == local)
  #expect(FakeDrive.uploads == 1)
  try await drive.sync(entry)
  #expect(FakeDrive.uploads == 1)
}

@Test @MainActor func themedDockAssetsAndUpdateDetection() throws {
  let original = try #require(DockArtwork.original)
  for palette in ["system", "blue"] {
    #expect(DockArtwork.image(palette: palette) === original)
  }
  for palette in ["ink", "eucalyptus", "apricot"] {
    let variant = try #require(DockArtwork.image(palette: palette))
    #expect(variant !== original)
    #expect(variant.size == original.size)
  }
  let plist = try PropertyListSerialization.data(
    fromPropertyList: ["CFBundleIdentifier": "test", "SimplePDFBuildID": "two"], format: .xml,
    options: 0)
  #expect(InstalledUpdate.isReplacement(plist, runningID: "one", identifier: "test"))
  #expect(!InstalledUpdate.isReplacement(plist, runningID: "two", identifier: "test"))
  #expect(!InstalledUpdate.isReplacement(plist, runningID: "one", identifier: "other"))
}

func photoPage(_ image: NSImage, size: CGSize) throws -> PDFPage {
  let bytes = NSMutableData()
  var box = CGRect(origin: .zero, size: size)
  guard let consumer = CGDataConsumer(data: bytes),
    let ctx = CGContext(consumer: consumer, mediaBox: &box, nil),
    let photo = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
  else { throw Failure("Cannot read this image.") }
  ctx.beginPDFPage(nil)
  ctx.setFillColor(NSColor.white.cgColor)
  ctx.fill(box)
  ctx.draw(photo, in: fitted(image.size, in: box))
  ctx.endPDFPage()
  ctx.closePDF()
  guard let page = PDFDocument(data: bytes as Data)?.page(at: 0) else {
    throw Failure("Cannot insert this image.")
  }
  return page
}

@Test @MainActor func emptyMarkupPopupsArePresentationOnly() throws {
  let document = try document([.white])
  let page = try #require(document.page(at: 0))
  let box = CGRect(x: 20, y: 30, width: 80, height: 12)
  func add(_ kind: PDFAnnotationSubtype, note: String? = nil, open: Bool = false) -> PDFAnnotation {
    let mark = PDFAnnotation(bounds: box, forType: kind, withProperties: nil)
    let popup = PDFAnnotation(bounds: box, forType: .popup, withProperties: nil)
    popup.setValue(open, forAnnotationKey: PDFAnnotationKey(rawValue: "/Open"))
    mark.contents = note
    mark.popup = popup
    page.addAnnotation(mark)
    page.addAnnotation(popup)
    return mark
  }
  let blank = add(.underline)
  let comment = add(.highlight, note: "Read again")
  let open = add(.strikeOut, open: true)
  let sticky = add(.text)
  #expect(Canvas.hideEmptyMarkupPopups(on: page))
  #expect(blank.popup == nil)
  #expect(page.annotations.contains(blank))
  #expect(comment.popup != nil && comment.contents == "Read again")
  #expect(open.popup != nil && sticky.popup != nil)
  #expect(!Canvas.hideEmptyMarkupPopups(on: page))
}

@Test @MainActor func sidebarToggleStaysInPlaceAndPreservesBookmarks() throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = Store(directory: directory)
  let url = directory.appendingPathComponent("Outline.pdf")
  let doc = try document([.white])
  let page = try #require(doc.page(at: 0))
  let root = PDFOutline()
  doc.outlineRoot = root
  for index in 0..<48 {
    let item = PDFOutline()
    item.label = "Chapter \(index + 1)"
    item.destination = PDFDestination(page: page, at: .zero)
    root.insertChild(item, at: index)
    let child = PDFOutline()
    child.label = "Section \(index + 1)"
    child.destination = item.destination
    item.insertChild(child, at: 0)
  }
  try #require(doc.write(to: url))
  let tab = ReadingSession.Tab(path: url.path, bookmarks: true, sidebarHidden: true, sidebarWidth: 256)
  let reader = try Reader(url: url, store: store, sessionTab: tab)
  defer { reader.close() }
  let window = try #require(reader.window)
  reader.showWindow(nil)
  reader.finishOpening(tab, position: nil)
  let side = reader.split.arrangedSubviews[0]
  let show = try #require(reader.readingPane.showSidebarControl.content as? NSButton)
  let header = try #require(reader.sidebar.headerSurface)
  let stack = try #require(header.content as? NSStackView)
  let modes = try #require(stack.arrangedSubviews.first as? NSStackView)
  let hide = try #require(modes.arrangedSubviews.first as? NSButton)
  func center(_ button: NSButton) -> CGPoint {
    window.contentView?.layoutSubtreeIfNeeded()
    return button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
  }
  #expect(side.isHidden && !show.isHiddenOrHasHiddenAncestor)
  #expect(show.toolTip == "Show Sidebar" && hide.toolTip == "Hide Sidebar")
  #expect(window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "sidebar" } == false)
  show.performClick(nil)
  #expect(!side.isHidden && !hide.isHiddenOrHasHiddenAncestor)
  let clip = try #require(reader.sidebar.enclosingScrollView?.contentView)
  reader.sidebar.searchField.stringValue = "Chapter"
  reader.sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
  reader.sidebar.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
  reader.sidebar.scrollRowToVisible(40)
  let scroll = clip.bounds.origin
  let selected = try #require(reader.sidebar.node)
  reader.applyAppearance()
  #expect(reader.sidebar.node === selected)
  let anchor = center(hide)
  hide.performClick(nil)
  let hiddenAnchor = center(show)
  #expect(abs(anchor.x - hiddenAnchor.x) <= 2 && abs(anchor.y - hiddenAnchor.y) <= 2)
  show.performClick(nil)
  window.contentView?.layoutSubtreeIfNeeded()
  #expect(reader.sidebar.searchField.stringValue == "Chapter")
  #expect(reader.sidebar.node === selected)
  #expect(clip.bounds.origin == scroll)
  reader.switcher.selectedSegment = 0
  reader.toggleMode()
  #expect(reader.sidebar.searchField.isHidden)
  #expect(!hide.isHiddenOrHasHiddenAncestor)
  hide.performClick(nil)
  #expect(!show.isHiddenOrHasHiddenAncestor)
}

@Test @MainActor func undoAndCancelUnsavedHighlights() throws {
  _ = NSApplication.shared
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: directory)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("Undo.pdf")
  let original = try #require(Data(base64Encoded: textAppearance("Some text", size: CGSize(width: 250, height: 300))))
  try original.write(to: url)
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  let window = try #require(reader.window)
  let manager = reader.documentUndo
  let page = try #require(reader.pdf.page(at: 0))
  func addHighlight() throws {
    let selection = try #require(reader.pdf.findString("text", withOptions: []).first)
    reader.mark(.highlight, selection: selection)
  }
  func deleteHighlight() throws {
    let first = reader.pdf.page(at: 0)?.annotations.first(where: \.isTextMarkup)
    let mark = try #require(first)
    try #require(reader.editMarkup(mark, subtype: nil, color: nil))
  }
  window.makeKeyAndOrderFront(nil)
  window.makeFirstResponder(reader.canvas)
  try addHighlight()
  let titleItem = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "documentTitle" }?.view as? NSTextField)
  #expect(titleItem.stringValue == "● Undo.pdf")
  #expect(window.firstResponder?.tryToPerform(NSSelectorFromString("undo:"), with: nil) == true)
  #expect(!reader.dirty && page.annotations.isEmpty && titleItem.stringValue == "Undo.pdf")
  #expect(window.firstResponder?.tryToPerform(NSSelectorFromString("redo:"), with: nil) == true)
  #expect(reader.dirty && page.annotations.count == 1)
  try deleteHighlight()
  #expect(!reader.dirty && !window.isDocumentEdited && window.tab.attributedTitle == nil)
  #expect(reader.rustDraft == nil)
  #expect(reader.save())
  #expect(try Data(contentsOf: url) == original)
  manager.undo()
  #expect(reader.dirty && page.annotations.count == 1)
  manager.redo()
  #expect(!reader.dirty && page.annotations.isEmpty)
  try addHighlight()
  try addHighlight()
  try deleteHighlight()
  #expect(reader.dirty && page.annotations.count == 1)
  #expect(reader.save())
  let saved = try Data(contentsOf: url)
  #expect(saved.starts(with: original) && saved.count > original.count)
  try deleteHighlight()
  #expect(reader.dirty)
  manager.undo()
  #expect(!reader.dirty && page.annotations.count == 1)
  #expect(try reader.currentBytes() == saved)

  try reader.applyCore([["kind": "bookmark", "action": "add", "title": "Chapter", "path": [], "page": 0, "point": [0, 0]]])
  #expect(!manager.canRedo)
  try addHighlight()
  let marks = reader.pdf.page(at: 0)?.annotations.filter(\.isTextMarkup)
  let newest = try #require(marks?.last)
  try #require(reader.editMarkup(newest, subtype: nil, color: nil))
  #expect(reader.dirty && reader.pdf.outlineRoot?.child(at: 0)?.label == "Chapter")
  manager.undo()
  manager.undo()
  manager.undo()
  #expect(!reader.dirty && (reader.pdf.outlineRoot?.numberOfChildren ?? 0) == 0)
  #expect(try reader.currentBytes() == saved)
}
