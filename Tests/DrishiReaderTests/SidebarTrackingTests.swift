import PDFKit
import Testing

@testable import DrishiReader

@Test @MainActor func sidebarFollowsNestedDestinationsAndRespectsManualScrolling() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Outline.pdf")
  let doc = PDFDocument()
  for i in 0..<36 {
    let page = PDFPage()
    page.setBounds(CGRect(x: 0, y: 0, width: 400, height: 900), for: .mediaBox)
    doc.insert(page, at: i)
  }
  let root = PDFOutline()
  doc.outlineRoot = root
  func outline(_ name: String, _ index: Int, _ y: CGFloat, under parent: PDFOutline) -> PDFOutline {
    let child = PDFOutline()
    child.label = name
    child.destination = PDFDestination(page: doc.page(at: index)!, at: CGPoint(x: 0, y: y))
    parent.insertChild(child, at: parent.numberOfChildren)
    return child
  }
  let chapter = outline("Chapter", 9, 900, under: root)
  let section = outline("Section", 11, 900, under: chapter)
  _ = outline("First passage", 11, 900, under: section)
  _ = outline("Second passage", 11, 600, under: section)
  _ = outline("Next chapter", 18, 900, under: root)
  try #require(doc.write(to: url))
  let reader = try Reader(url: url, store: store)
  defer { reader.close() }
  reader.showWindow(nil)
  reader.finishOpening(nil, position: nil)
  let sidebar = reader.sidebar
  let window = try #require(reader.window)
  let scroll = try #require(sidebar.enclosingScrollView)
  let clip = scroll.contentView
  func turn(_ index: Int) {
    reader.showPage(reader.pdf.page(at: index)!)
    reader.pageChanged()
    window.contentView?.layoutSubtreeIfNeeded()
  }
  func visibleCenter() -> CGFloat {
    sidebar.convert(clip.bounds, from: clip).midY + (scroll.contentInsets.top - scroll.contentInsets.bottom) / 2
  }
  turn(15)
  #expect(abs(sidebar.rect(ofRow: 15).midY - visibleCenter()) < 2)
  var nearCenter = clip.bounds
  nearCenter.origin.y += sidebar.rect(ofRow: 16).midY - visibleCenter() - 45
  clip.scroll(to: nearCenter.origin)
  let insideBand = clip.bounds.origin
  turn(16)
  #expect(clip.bounds.origin == insideBand)
  sidebar.scrollRowToVisible(30)
  let manual = clip.bounds.origin
  reader.pageChanged()
  #expect(clip.bounds.origin == manual)
  turn(17)
  #expect(abs(sidebar.rect(ofRow: 17).midY - visibleCenter()) < 2)

  reader.switcher.selectedSegment = 1
  reader.toggleMode()
  reader.setZoom(2)
  turn(11)
  let page = try #require(reader.pdf.page(at: 11))
  func read(at y: CGFloat) {
    reader.canvas.go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: y)))
    sidebar.selectPage(11)
  }
  read(at: 880)
  #expect(sidebar.node?.label == "First passage")
  read(at: 480)
  #expect(sidebar.node?.label == "Second passage")
  let parent = try #require(sidebar.nodes.first?.node)
  sidebar.collapsed.insert(ObjectIdentifier(parent))
  sidebar.reload(invalidate: false)
  #expect(sidebar.node?.label == "Chapter")
  sidebar.collapsed.removeAll()
  sidebar.reload(invalidate: false)
  #expect(sidebar.node?.label == "Second passage")
  sidebar.searchField.stringValue = "First"
  sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
  turn(17)
  #expect(sidebar.pageLabel.stringValue == "Page 18 of 36")
  #expect(sidebar.nodes.map { $0.node.label } == ["Chapter", "Section", "First passage"])
  #expect(sidebar.footerSurface?.isHidden == false)
  reader.switcher.selectedSegment = 0
  reader.toggleMode()
  #expect(sidebar.footerSurface?.isHidden == true)
}
