import AppKit
import PDFKit
import UniformTypeIdentifiers

final class Sidebar: NSTableView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
  weak var reader: Reader?
  var darkPages = false
  private(set) var bookmarks = false
  var nodes: [(node: PDFOutline, depth: Int)] = []
  var collapsed = Set<ObjectIdentifier>()
  weak var headerSurface: ReaderToolbarSurface?
  weak var footerSurface: ReaderToolbarSurface?
  let pageLabel = NSTextField(labelWithString: "")
  private var lastThumbnailPage: Int?
  private struct Anchor {
    let page: Int, offset: CGFloat, depth: Int, visibleRow: Int
  }
  private var anchors: [Anchor] = []
  let searchField = NSSearchField()
  let emptyMessage = NSTextField(labelWithString: "")
  let addButton = NSButton(title: "Add Bookmark…", target: nil, action: nil)
  private var query: String { searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
  var pageSelection = false
  private let thumbnails = NSCache<NSNumber, NSImage>()
  private var staleThumbnails = IndexSet()
  private var loads: [Int: Task<Void, Never>] = [:]
  private var generation = UUID().uuidString
  private var updatePending = false
  let dragType = NSPasteboard.PasteboardType("app.drishi.reader.page")
  let legacyDragType = NSPasteboard.PasteboardType("app.simplepdf.page")
  struct Drag: Codable {
    let window: String
    let index: Int
  }
  func configure(_ owner: Reader, bookmarks: Bool = false) {
    self.bookmarks = bookmarks
    reader = owner
    headerView = nil
    let col = NSTableColumn(identifier: .init("item"))
    addTableColumn(col)
    columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    delegate = self
    allowsEmptySelection = true
    style = .plain
    draggingDestinationFeedbackStyle = .regular
    thumbnails.countLimit = 48
    registerForDraggedTypes([dragType, legacyDragType, .fileURL, .tiff, .png])
    setDraggingSourceOperationMask([.copy, .move], forLocal: true)
    target = self
    doubleAction = #selector(doubleClickRow)
  }
  func showBookmarks(_ show: Bool) {
    guard show != bookmarks else { return }
    pageSelection = true
    deselectAll(nil)
    bookmarks = show
    searchField.isHidden = !show
    footerSurface?.isHidden = !show
    lastThumbnailPage = nil
    reload(invalidate: false)
  }
  func reload(invalidate: Bool = true) {
    pageSelection = true
    cancelThumbnails()
    if invalidate {
      thumbnails.removeAllObjects()
      staleThumbnails.removeAll()
      generation = UUID().uuidString
    }
    if dataSource == nil { dataSource = self }
    let selected = bookmarks ? node : nil
    let filter = query
    nodes.removeAll(keepingCapacity: true)
    anchors.removeAll(keepingCapacity: true)
    func walk(_ parent: PDFOutline, _ depth: Int, hiddenBy ancestor: Int? = nil) {
      for i in 0..<parent.numberOfChildren {
        guard let child = parent.child(at: i) else { continue }
        let index = nodes.count
        if ancestor == nil { nodes.append((child, depth)) }
        if filter.isEmpty, let dest = destination(child), let page = dest.page,
           let pageIndex = reader?.pdf.index(for: page), pageIndex != NSNotFound {
          anchors.append(Anchor(page: pageIndex, offset: Self.offset(dest.point, on: page),
                                depth: depth, visibleRow: ancestor ?? index))
        }
        let hiddenBy = ancestor ?? (filter.isEmpty && collapsed.contains(ObjectIdentifier(child)) ? index : nil)
        walk(child, depth + 1, hiddenBy: hiddenBy)
        if !filter.isEmpty, nodes.count == index + 1,
          !(child.label ?? "Untitled").localizedCaseInsensitiveContains(filter) {
          nodes.removeLast()
        }
      }
    }
    if bookmarks, let root = reader?.pdf.outlineRoot { walk(root, 0) }
    anchors.sort { ($0.page, $0.offset, $0.depth) < ($1.page, $1.offset, $1.depth) }
    emptyMessage.stringValue = filter.isEmpty ? "No bookmarks yet" : "No matching bookmarks"
    emptyMessage.isHidden = !bookmarks || !nodes.isEmpty
    // Setting rowHeight can synchronously request cells. Publish the new count first.
    reloadData()
    rowHeight = bookmarks ? 28 : 210
    if bookmarks {
      if let selected, let index = nodes.firstIndex(where: { $0.node === selected }) {
        selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      } else { deselectAll(nil) }
    }
    pageSelection = false
    if bookmarks, let reader, let page = reader.canvas.currentPage {
      selectPage(reader.pdf.index(for: page))
    }
  }
  func controlTextDidChange(_ notification: Notification) {
    guard bookmarks else { return }
    reload(invalidate: false)
    if !query.isEmpty && !nodes.isEmpty { scrollRowToVisible(0) }
  }

  private func destination(_ outline: PDFOutline) -> PDFDestination? {
    outline.destination ?? (outline.action as? PDFActionGoTo)?.destination
  }

  // Distance down the displayed page, in PDF points. Unspecified destinations
  // start at the top, including on rotated and cropped pages.
  private static func offset(_ point: CGPoint, on page: PDFPage) -> CGFloat {
    let box = page.bounds(for: .cropBox)
    switch (page.rotation % 360 + 360) % 360 {
    case 90: return point.x == kPDFDestinationUnspecifiedValue ? 0 : max(0, point.x - box.minX)
    case 180: return point.y == kPDFDestinationUnspecifiedValue ? 0 : max(0, point.y - box.minY)
    case 270: return point.x == kPDFDestinationUnspecifiedValue ? 0 : max(0, box.maxX - point.x)
    default: return point.y == kPDFDestinationUnspecifiedValue ? 0 : max(0, box.maxY - point.y)
    }
  }

  func selectPage(_ i: Int) {
    guard let reader, (0..<reader.pdf.pageCount).contains(i) else { return }
    if bookmarks {
      pageLabel.stringValue = "Page " + String(i + 1) + " of " + String(reader.pdf.pageCount)
      guard query.isEmpty, let page = reader.pdf.page(at: i) else { return }
      let viewport = reader.canvas.visibleRect
      let top = CGPoint(x: viewport.minX, y: reader.canvas.isFlipped ? viewport.minY : viewport.maxY)
      let offset = Self.offset(reader.canvas.convert(top, to: page), on: page)
      // Upper bound for the current reading position. Depth breaks same-position ties.
      var low = 0, high = anchors.count
      while low < high {
        let mid = (low + high) / 2
        let anchor = anchors[mid]
        if anchor.page < i || (anchor.page == i && anchor.offset <= offset + 1) {
          low = mid + 1
        } else { high = mid }
      }
      var row = low > 0 ? anchors[low - 1].visibleRow : nil
      // A bookmark on this page is useful even above its first heading.
      if low < anchors.count, anchors[low].page == i, low == 0 || anchors[low - 1].page < i {
        let firstOffset = anchors[low].offset
        while low < anchors.count, anchors[low].page == i, anchors[low].offset == firstOffset {
          row = anchors[low].visibleRow
          low += 1
        }
      }
      guard row != (selectedRow >= 0 ? selectedRow : nil) else { return }
      pageSelection = true
      defer { pageSelection = false }
      if let row {
        selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        reveal(row)
      } else { deselectAll(nil) }
      return
    }
    guard i < numberOfRows, let scroll = enclosingScrollView, scroll.contentSize.height > 0 else { return }
    guard lastThumbnailPage != i || selectedRow != i else { return }
    lastThumbnailPage = i
    pageSelection = true
    selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
    pageSelection = false
    let clip = scroll.contentView
    let visible = unobscuredBounds(in: scroll)
    let midpoint = rect(ofRow: i).midY
    if midpoint < visible.minY + visible.height / 4 || midpoint > visible.maxY - visible.height / 4 {
      var bounds = clip.bounds
      bounds.origin.y += midpoint - visible.midY
      clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
      scroll.reflectScrolledClipView(clip)
    }
  }
  private func unobscuredBounds(in scroll: NSScrollView) -> NSRect {
    var rect = convert(scroll.contentView.bounds, from: scroll.contentView)
    rect.origin.y += scroll.contentInsets.top
    rect.size.height = max(0, rect.height - scroll.contentInsets.top - scroll.contentInsets.bottom)
    return rect
  }
  private func reveal(_ row: Int) {
    let rect = rect(ofRow: row)
    guard let scroll = enclosingScrollView else { return }
    let visible = unobscuredBounds(in: scroll)
    guard !visible.contains(rect) else { return }
    let clip = scroll.contentView
    var bounds = clip.bounds
    bounds.origin.y += rect.midY - visible.midY
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scroll.reflectScrolledClipView(clip)
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    bookmarks ? nodes.count : reader?.pdf.pageCount ?? 0
  }
  func tableView(_ table: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    guard bookmarks, nodes.indices.contains(row) else { return ThumbnailRow() }
    let view = BookmarkRow()
    let item = nodes[row]
    if item.depth > 0 { view.guideX = indent(item.depth) - 2 }
    view.startsGroup = row > 0 && item.depth == 0 &&
      (item.node.numberOfChildren > 0 || nodes[row - 1].depth > 0)
    return view
  }

  private func indent(_ depth: Int) -> CGFloat { CGFloat(6 + min(depth, 5) * 10) }

  func tableView(_ table: NSTableView, heightOfRow row: Int) -> CGFloat {
    guard bookmarks else { return 210 }
    guard nodes.indices.contains(row) else { return 28 }
    let item = nodes[row]
    let width = max(48, (tableColumns.first?.width ?? 200) - indent(item.depth) - 64)
    // Reserve the selected weight so selecting a row never clips a wrapped title.
    let font = InterfaceFont.action
    let name = (item.node.label ?? "Untitled") as NSString
    let height = name.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
    return max(28, ceil(height) + 9)
  }
  func tableViewColumnDidResize(_ notification: Notification) {
    if bookmarks && numberOfRows > 0 {
      noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<numberOfRows))
    }
  }
  func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
    guard let bookmark = rowView as? BookmarkRow,
          let cell = rowView.view(atColumn: 0) as? NSStackView else { return }
    bookmark.bookmarkTitle = cell.arrangedSubviews.compactMap { $0 as? NSTextField }.first
  }
  func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    if bookmarks {
      guard nodes.indices.contains(row) else { return nil }
      let n = nodes[row]
      let name = n.node.label ?? "Untitled"
      let title = NSTextField(wrappingLabelWithString: name)
      title.maximumNumberOfLines = 0
      title.lineBreakMode = .byWordWrapping
      title.toolTip = name
      title.font = isRowSelected(row) ? InterfaceFont.action : InterfaceFont.body
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
      title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      let v = NSStackView()
      v.spacing = 4
      v.alignment = .centerY
      v.edgeInsets = .init(top: 0, left: indent(n.depth), bottom: 0, right: 8)
      let disclosure: NSView
      if n.node.numberOfChildren > 0 {
        let closed = query.isEmpty && collapsed.contains(ObjectIdentifier(n.node))
        let b = NSButton(image: NSImage(systemSymbolName: closed ? "chevron.right" : "chevron.down",
          accessibilityDescription: closed ? "Expand bookmark" : "Collapse bookmark")!, target: self,
          action: #selector(disclose(_:)))
        b.isBordered = false
        b.controlSize = .small
        b.isEnabled = query.isEmpty
        disclosure = b
      } else { disclosure = NSView() }
      disclosure.widthAnchor.constraint(equalToConstant: 12).isActive = true
      v.addArrangedSubview(disclosure)
      v.addArrangedSubview(title)
      v.addArrangedSubview(NSView())
      if let page = destination(n.node)?.page, let index = reader?.pdf.index(for: page), index != NSNotFound {
        let number = NSTextField(labelWithString: String(index + 1))
        number.font = InterfaceFont.secondaryDigits
        number.textColor = .secondaryLabelColor
        number.setContentCompressionResistancePriority(.required, for: .horizontal)
        v.addArrangedSubview(number)
      }
      return v
    }
    let cell = ThumbnailCell(image: thumbnails.object(forKey: NSNumber(value: row)), pageNumber: row + 1,
                             inverted: darkPages, current: isRowSelected(row))
    scheduleThumbnails()
    return cell
  }
  func documentChanged(on pages: IndexSet?) {
    guard let pages else { reload(); scheduleThumbnails(); return }
    annotationsChanged(on: pages)
    if bookmarks { reload(invalidate: false) }
  }
  func annotationsChanged(on pages: IndexSet) {
    cancelThumbnails()
    generation = UUID().uuidString
    // Keep the old image on screen until the new draft has rendered.
    staleThumbnails.formUnion(pages)
    scheduleThumbnails()
  }
  func cancelThumbnails() {
    loads.values.forEach { $0.cancel() }
    loads.removeAll()
  }
  @objc func scheduleThumbnails() {
    guard !bookmarks, !updatePending else { return }
    updatePending = true
    DispatchQueue.main.async { [weak self] in
      self?.updatePending = false
      self?.loadVisibleThumbnails()
    }
  }
  private func loadVisibleThumbnails() {
    guard !bookmarks, let reader, !reader.restoring, window?.isVisible == true, !isHiddenOrHasHiddenAncestor,
          let clip = enclosingScrollView?.contentView else {
      cancelThumbnails(); return
    }
    let revision = reader.renderRevision
    let rows = rows(in: convert(clip.bounds, from: clip).intersection(bounds))
    let visible = rows.location == NSNotFound ? 0..<0 : rows.location..<NSMaxRange(rows)
    for row in Array(loads.keys) where !visible.contains(row) { loads.removeValue(forKey: row)?.cancel() }
    for row in visible where loads[row] == nil {
      let key = NSNumber(value: row)
      if !staleThumbnails.contains(row), let image = thumbnails.object(forKey: key) {
        if let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? ThumbnailCell,
           cell.paper.image !== image { cell.setImage(image) }
        continue
      }
      let draft = reader.rustDraft, generation = self.generation, url = reader.url, cache = reader.store.renderCache
      loads[row] = Task { [weak self, weak reader] in
        guard !Task.isCancelled, let reader else { return }
        var image: NSImage?
        if !reader.pdf.isEncrypted {
          let cg: CGImage?
          if let draft, let revision {
            cg = await cache.thumbnail(url: url, revision: revision, page: row, draft: draft, generation: generation)
          } else if draft == nil {
            cg = await cache.savedThumbnail(url: url, openRevision: revision, page: row)
          } else { cg = nil }
          image = cg.map { NSImage(cgImage: $0, size: .zero) }
        }
        guard !Task.isCancelled, let self, generation == self.generation else { return }
        if image == nil, let page = reader.pdf.page(at: row) {
          let fresh = RenderCache.renderThumbnail(page)
          image = fresh
          if draft == nil, !reader.pdf.isEncrypted, let revision,
             let cg = fresh.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            await cache.cacheSavedThumbnail(cg, url: url, revision: revision, page: row)
          }
        }
        guard !Task.isCancelled, generation == self.generation else { return }
        self.loads[row] = nil
        if let image {
          self.thumbnails.setObject(image, forKey: key)
          self.staleThumbnails.remove(row)
          let currentCell = self.view(atColumn: 0, row: row, makeIfNecessary: false) as? ThumbnailCell
          currentCell?.setImage(image)
        }
      }
    }
  }
  @objc func disclose(_ sender: NSButton) {
    let index = row(for: sender)
    guard bookmarks, nodes.indices.contains(index) else { return }
    let node = ObjectIdentifier(nodes[index].node)
    if collapsed.contains(node) { collapsed.remove(node) } else { collapsed.insert(node) }
    reload(invalidate: false)
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    guard !pageSelection, let r = reader, selectedRow >= 0 else { return }
    if bookmarks {
      if selectedRow < nodes.count, let dest = destination(nodes[selectedRow].node) {
        r.visit { r.canvas.go(to: dest) }
      }
    } else if let page = r.pdf.page(at: selectedRow), r.canvas.currentPage !== page {
      r.visit { r.canvas.go(to: page) }
    }
  }
  func tableView(_ table: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    guard !bookmarks, let reader else { return nil }
    let p = NSPasteboardItem()
    let data = try! JSONEncoder().encode(Drag(window: reader.identity, index: row))
    p.setData(data, forType: dragType)
    p.setData(data, forType: legacyDragType)
    return p
  }
  func tableView(
    _ table: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
    proposedDropOperation op: NSTableView.DropOperation
  ) -> NSDragOperation {
    guard !bookmarks else { return [] }
    let point = convert(info.draggingLocation, from: nil)
    let index = insertionRow(proposed: row, operation: op, pointer: point)
    table.setDropRow(index, dropOperation: .above)
    return (info.draggingSource as? Sidebar) === self ? .move : .copy
  }
  func insertionRow(proposed row: Int, operation: NSTableView.DropOperation, pointer: NSPoint) -> Int {
    guard operation == .on, (0..<numberOfRows).contains(row) else { return min(max(row, 0), numberOfRows) }
    return pointer.y < rect(ofRow: row).midY ? row : row + 1
  }
  func tableView(
    _ table: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
    dropOperation op: NSTableView.DropOperation
  ) -> Bool {
    guard !bookmarks, let r = reader else { return false }
    let dest = min(max(0, row), r.pdf.pageCount)
    let pb = info.draggingPasteboard
    if let data = pb.data(forType: dragType) ?? pb.data(forType: legacyDragType),
      let d = try? JSONDecoder().decode(Drag.self, from: data),
      let source = App.shared.readers.first(where: { $0.identity == d.window }),
      let page = source.pdf.page(at: d.index)
    {
      do {
        if source === r {
          if dest == d.index || dest == d.index + 1 { return true }
          let index = dest > d.index ? dest - 1 : dest
          try r.applyCore([["kind": "movePage", "page": d.index, "at": index]])
          if let page = r.pdf.page(at: index) { r.visit { r.canvas.go(to: page) } }
        } else {
          try r.applyCore([
            [
              "kind": "importPages", "at": dest, "pages": [source.pdf.index(for: page)],
              "data": try source.currentBytes().base64EncodedString(),
            ]
          ])
          if let page = r.pdf.page(at: dest) { r.visit { r.canvas.go(to: page) } }
        }
        return true
      } catch {
        alert(error)
        return false
      }
    }
    do {
      let files =
        pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        ?? []
      let size = r.pdf.page(at: min(max(0, dest - 1), r.pdf.pageCount - 1))!.bounds(for: .cropBox)
        .size
      var edits: [[String: Any]] = []
      var offset = dest
      func appendImage(_ image: NSImage) throws {
        var op = try imageProperties(image)
        op["kind"] = "photoPage"
        op["size"] = [size.width, size.height]
        op["at"] = offset
        op["rect"] = coordinates(fitted(image.size, in: CGRect(origin: .zero, size: size)))
        edits.append(op)
        offset += 1
      }
      for url in files {
        if url.pathExtension.lowercased() == "pdf" {
          let data = try Data(contentsOf: url)
          guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
            throw Failure("Cannot read the source PDF.")
          }
          edits.append([
            "kind": "importPages", "at": offset, "pages": Array(0..<doc.pageCount),
            "data": data.base64EncodedString(),
          ])
          offset += doc.pageCount
        } else if let image = NSImage(contentsOf: url) {
          try appendImage(image)
        } else {
          throw Failure("Could not insert " + url.lastPathComponent)
        }
      }
      if files.isEmpty, let image = NSImage(pasteboard: pb) { try appendImage(image) }
      guard !edits.isEmpty else { return false }
      try r.applyCore(edits)
      if let page = r.pdf.page(at: dest) { r.visit { r.canvas.go(to: page) } }
      return true
    } catch {
      alert(error)
      return false
    }
  }
  var node: PDFOutline? { nodes.indices.contains(selectedRow) ? nodes[selectedRow].node : nil }
  override func menu(for event: NSEvent) -> NSMenu? {
    let i = row(at: convert(event.locationInWindow, from: nil))
    if i >= 0 {
      pageSelection = true
      selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
      pageSelection = false
    }
    let m = NSMenu()
    if bookmarks {
      for (s, sel) in [
        ("Add Bookmark…", #selector(addBookmark)), ("Add Child…", #selector(addChild)),
        ("Rename…", #selector(rename)), ("Set Destination to Current View", #selector(retarget)),
        ("Move Up", #selector(up)), ("Move Down", #selector(down)),
        ("Indent", #selector(indentNode)), ("Outdent", #selector(outdent)),
        ("Delete Bookmark", #selector(removeNode)),
      ] { m.addItem(menuItem(s, sel, target: self)) }
    } else {
      m.addItem(menuItem("Delete Page", #selector(deletePage), target: self))
    }
    return m
  }
  @objc func doubleClickRow() { if bookmarks { rename() } }
  @objc func deletePage() {
    guard let r = reader, r.pdf.pageCount > 1, selectedRow >= 0 else {
      NSSound.beep()
      return
    }
    let i = selectedRow
    r.perform([["kind": "deletePage", "page": i]])
  }
  private func bookmark(_ action: String, title: String? = nil) {
    guard let r = reader else { return }
    var path: [Int] = []
    var current = node
    while let item = current, item.parent != nil {
      path.insert(item.index, at: 0)
      current = item.parent
    }
    var op: [String: Any] = ["kind": "bookmark", "action": action, "path": path]
    op["title"] = title
    if ["add", "child", "retarget"].contains(action) {
      guard let d = r.canvas.currentDestination, let page = d.page else { return }
      op["page"] = r.pdf.index(for: page)
      op["point"] = [d.point.x, d.point.y]
    }
    do { try r.applyCore([op]) } catch { alert(error) }
  }
  @objc func addBookmark() { if let s = ask("Bookmark name") { bookmark("add", title: s) } }
  @objc func addChild() { if let s = ask("Child bookmark name") { bookmark("child", title: s) } }
  @objc func rename() {
    if let n = node, let s = ask("Bookmark name", value: n.label ?? "") {
      bookmark("rename", title: s)
    }
  }
  @objc func retarget() { bookmark("retarget") }
  @objc func up() { bookmark("up") }
  @objc func down() { bookmark("down") }
  @objc func indentNode() { bookmark("indent") }
  @objc func outdent() { bookmark("outdent") }
  @objc func removeNode() { bookmark("delete") }
}
