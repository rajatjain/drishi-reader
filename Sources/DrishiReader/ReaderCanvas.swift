import AppKit
import PDFKit

let objectID = PDFAnnotationKey(rawValue: "/DrishiReaderID")
private let legacyObjectID = PDFAnnotationKey(rawValue: "/SimplePDFID")

extension PDFAnnotation {
  var readerObjectID: String? {
    value(forAnnotationKey: objectID) as? String ?? value(forAnnotationKey: legacyObjectID) as? String
  }
  var isPlacedReaderObject: Bool {
    guard let id = readerObjectID else { return false }
    return id.hasPrefix("drishi-reader-object-") || id.hasPrefix("simplepdf-object-")
  }
}
func pageKey(_ page: PDFPage) -> String {
  let box = page.bounds(for: .mediaBox)
  let text = page.string ?? ""
  return digest(Data("\(box.width)|\(box.height)|\(text)".utf8))
}
func fitted(_ size: CGSize, in box: CGRect) -> CGRect {
  let scale = min(box.width / max(size.width, 1), box.height / max(size.height, 1))
  let width = size.width * scale
  let height = size.height * scale
  return CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
}
func coordinates(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.maxX, rect.maxY] }
func imageProperties(_ image: NSImage) throws -> [String: Any] {
  guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
    let ctx = CGContext(
      data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  else { throw Failure("Cannot decode the image.") }
  let rect = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
  ctx.setFillColor(NSColor.white.cgColor)
  ctx.fill(rect)
  ctx.draw(cg, in: rect)
  guard let rgb = ctx.makeImage(),
    let jpg = NSBitmapImageRep(cgImage: rgb).representation(
      using: .jpeg, properties: [.compressionFactor: 0.95])
  else { throw Failure("Cannot encode the image.") }
  return ["jpeg": jpg.base64EncodedString(), "pixels": [cg.width, cg.height]]
}
// The native text system shapes Unicode glyphs. Rust embeds the resulting appearance.
func textAppearance(_ text: String, size: CGSize) throws -> String {
  var box = CGRect(origin: .zero, size: size)
  let data = NSMutableData()
  guard let consumer = CGDataConsumer(data: data),
    let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)
  else { throw Failure("Could not lay out this text.") }
  ctx.beginPDFPage(nil)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
  let string = NSAttributedString(
    string: text,
    attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black])
  string.draw(
    with: box.insetBy(dx: 2, dy: 2), options: [.usesLineFragmentOrigin, .usesFontLeading])
  NSGraphicsContext.restoreGraphicsState()
  ctx.endPDFPage()
  ctx.closePDF()
  return (data as Data).base64EncodedString()
}
final class Canvas: PDFView {
  weak var reader: Reader?
  override func keyDown(with event: NSEvent) {
    guard let reader, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
      super.keyDown(with: event)
      return
    }
    switch event.specialKey {
    case .leftArrow: reader.previousPage()
    case .rightArrow: reader.nextPage()
    case .pageUp where reader.fitsPage || displayMode == .singlePage: reader.previousPage()
    case .pageDown where reader.fitsPage || displayMode == .singlePage: reader.nextPage()
    case .upArrow where displayMode == .singlePage: reader.previousPage()
    case .downArrow where displayMode == .singlePage: reader.nextPage()
    case .upArrow, .downArrow:
      guard let scroll = documentView?.enclosingScrollView else { super.keyDown(with: event); return }
      let clip = scroll.contentView
      var visible = clip.bounds
      let down = event.specialKey == .downArrow
      visible.origin.y += (down == clip.isFlipped ? 1 : -1) * visible.height * 0.10
      clip.scroll(to: clip.constrainBoundsRect(visible).origin)
      scroll.reflectScrolledClipView(clip)
    default: super.keyDown(with: event)
    }
  }
  override func magnify(with event: NSEvent) { reader?.leaveFit(); super.magnify(with: event) }
  override func smartMagnify(with event: NSEvent) { reader?.leaveFit(); super.smartMagnify(with: event) }
  override func perform(_ action: PDFAction) {
    if action is PDFActionGoTo, let reader { reader.visit { super.perform(action) } }
    else { super.perform(action) }
  }
  // PDFKit can release materialized pages and reconstruct their annotations from disk.
  // Retain just the pages whose display annotations differ from the source.
  private var adjustedPages: [PDFPage] = []

  override func setFrameSize(_ newSize: NSSize) {
    // PDFKit may move currentPage to an adjacent page while laying out mixed page sizes.
    let anchor = newSize != frame.size && reader?.fitsPage == true ? currentPage : nil
    super.setFrameSize(newSize)
    if let anchor { reader?.refitAfterResize(anchor) }
  }

  nonisolated static func prepare(_ pdf: PDFDocument) -> [PDFPage] {
    var adjusted: [PDFPage] = []
    let source = pdf.documentRef
    for index in 0..<pdf.pageCount {
      if Task.isCancelled { break }
      if let source, !Self.hasPopupReference(source.page(at: index + 1)) { continue }
      if let page = pdf.page(at: index), Self.hideEmptyMarkupPopups(on: page) {
        adjusted.append(page)
      }
    }
    // Prepare before assignment. In continuous mode PDFKit creates clickable note
    // controls while laying out neighboring pages, before visibility notifications.
    return adjusted
  }

  func display(_ pdf: PDFDocument, prepared: [PDFPage]? = nil) {
    adjustedPages = prepared ?? Self.prepare(pdf)
    document = pdf
  }

  func didEditAnnotations(on page: PDFPage, in bounds: CGRect) {
    if !adjustedPages.contains(where: { $0 === page }) { adjustedPages.append(page) }
    annotationsChanged(on: page)
    if let documentView {
      let rect = convert(bounds, from: page).insetBy(dx: -2, dy: -2)
      documentView.setNeedsDisplay(documentView.convert(rect, from: self))
    }
  }

  // Inspect only the page dictionary so unannotated pages need no PDFKit objects.
  nonisolated private static func hasPopupReference(_ page: CGPDFPage?) -> Bool {
    var array: CGPDFArrayRef?
    guard let dictionary = page?.dictionary,
      CGPDFDictionaryGetArray(dictionary, "Annots", &array), let array else { return false }
    for index in 0..<CGPDFArrayGetCount(array) {
      var mark: CGPDFDictionaryRef?
      var popup: CGPDFDictionaryRef?
      if CGPDFArrayGetDictionary(array, index, &mark), let mark,
        CGPDFDictionaryGetDictionary(mark, "Popup", &popup) { return true }
    }
    return false
  }

  // PDFKit draws a comment badge even for a closed popup with no comment.
  // Only the reader's display objects change. Saves start from the original PDF bytes.
  @discardableResult nonisolated static func hideEmptyMarkupPopups(on page: PDFPage) -> Bool {
    let annotations = page.annotations
    let reply = PDFAnnotationKey(rawValue: "/IRT")
    guard !annotations.contains(where: { $0.value(forAnnotationKey: reply) != nil }) else { return false }
    var changed = false
    for mark in annotations {
      guard ["Underline", "Highlight", "StrikeOut", "Squiggly"].contains(mark.type ?? ""),
        let popup = mark.popup, popup.type == "Popup",
        (popup.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/Open")) as? NSNumber)?.boolValue != true,
        [mark, popup].allSatisfy({
          ($0.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
          $0.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/RC")) == nil
        })
      else { continue }
      page.removeAnnotation(popup)
      mark.popup = nil
      mark.removeValue(forAnnotationKey: .popup)
      changed = true
    }
    return changed
  }

  var chosen: PDFAnnotation? {
    didSet {
      proposedBounds = nil
      needsDisplay = true
      refreshHandle()
    }
  }
  private let outline = CAShapeLayer()
  private var dragStart = CGPoint.zero, oldBounds = CGRect.zero
  private var proposedBounds: CGRect?
  private var resizing = false
  func refreshHandle() {
    outline.removeFromSuperlayer()
    guard let a = chosen, let page = a.page else { return }
    wantsLayer = true
    let r = convert(proposedBounds ?? a.bounds, from: page)
    let path = CGMutablePath()
    path.addRect(r)
    path.addRect(CGRect(x: r.maxX - 4, y: r.minY - 4, width: 8, height: 8))
    outline.path = path
    outline.fillColor = nil
    outline.strokeColor = NSColor.controlAccentColor.cgColor
    outline.lineWidth = 1.5
    layer?.addSublayer(outline)
  }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    guard let page = page(for: p, nearest: false) else {
      chosen = nil
      super.mouseDown(with: event)
      return
    }
    let point = convert(p, to: page)
    if let a = page.annotations.reversed().first(where: {
      $0.isPlacedReaderObject
        && $0.bounds.insetBy(dx: -4 / scaleFactor, dy: -4 / scaleFactor).contains(point)
    }) {
      chosen = a
      dragStart = point
      oldBounds = a.bounds
      resizing = hypot(point.x - a.bounds.maxX, point.y - a.bounds.minY) < 14 / scaleFactor
      if event.clickCount == 2, a.type == "FreeText",
        let text = ask("Edit text", value: a.contents ?? "")
      {
        if let reader, let id = a.readerObjectID {
          let index = reader.pdf.index(for: page)
          reader.perform([
            ["kind": "remove", "page": index, "id": id],
            [
              "kind": "place", "page": index, "id": id, "rect": coordinates(a.bounds), "text": text,
            ],
          ])
        }
      }
      return
    }
    chosen = nil
    super.mouseDown(with: event)
  }
  override func mouseDragged(with event: NSEvent) {
    guard let a = chosen, let page = a.page else {
      super.mouseDragged(with: event)
      return
    }
    let pt = convert(convert(event.locationInWindow, from: nil), to: page)
    let dx = pt.x - dragStart.x
    let dy = pt.y - dragStart.y
    if resizing {
      let w = max(20, oldBounds.width + dx)
      let h =
        a.type == "Stamp"
        ? w * oldBounds.height / max(1, oldBounds.width) : max(12, oldBounds.height - dy)
      proposedBounds = CGRect(x: oldBounds.minX, y: oldBounds.maxY - h, width: w, height: h)
    } else {
      proposedBounds = oldBounds.offsetBy(dx: dx, dy: dy)
    }
    refreshHandle()
  }
  override func mouseUp(with event: NSEvent) {
    if let a = chosen {
      if let rect = proposedBounds, rect != oldBounds, let reader, let page = a.page,
        let id = a.readerObjectID
      {
        proposedBounds = nil
        reader.perform([
          [
            "kind": "resize", "page": reader.pdf.index(for: page), "id": id,
            "rect": coordinates(rect),
          ]
        ])
      }
      return
    }
    super.mouseUp(with: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    let m = super.menu(for: event) ?? NSMenu()
    if currentSelection != nil {
      m.addItem(.separator())
      for (name, sel) in [
        ("Highlight", #selector(Reader.highlight)), ("Underline", #selector(Reader.underline)),
        ("Strikethrough", #selector(Reader.strike)),
      ] {
        m.addItem(menuItem(name, sel, target: reader))
      }
    }
    return m
  }
}
