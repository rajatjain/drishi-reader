import AppKit
import PDFKit

extension Reader {
  /// Project a successful Rust revision onto the pages already in PDFView. A nil
  /// result leaves bookmarks, structural edits and mixed transactions to the document loader.
  func updateLiveMarkup(_ edits: [[String: Any]], revision: Data) throws -> [PDFPage: CGRect]? {
    if edits.allSatisfy({ $0["kind"] as? String == "mark" && $0["subtype"] as? String != "Squiggly" }) {
      // Prepare every page of a multi-page selection before mutating the display.
      let additions: [(PDFPage, PDFAnnotation)] = try edits.map { edit in
        guard let index = edit["page"] as? Int, let page = pdf.page(at: index),
              let id = edit["id"] as? String, let type = edit["subtype"] as? String,
              let rect = edit["rect"] as? [NSNumber], rect.count == 4,
              let color = markupColor(edit["color"]) else { throw Failure("Could not display the new mark.") }
        let box = rect.map { CGFloat($0.doubleValue) }
        let bounds = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
        let annotation = PDFAnnotation(bounds: bounds, forType: PDFAnnotationSubtype(rawValue: "/" + type), withProperties: nil)
        let quads = (edit["quads"] as? [NSNumber])?.map { CGFloat($0.doubleValue) }
          ?? [bounds.minX, bounds.maxY, bounds.maxX, bounds.maxY, bounds.minX, bounds.minY, bounds.maxX, bounds.minY]
        annotation.quadrilateralPoints = stride(from: 0, to: quads.count, by: 2).map {
          NSValue(point: CGPoint(x: quads[$0] - bounds.minX, y: quads[$0 + 1] - bounds.minY))
        }
        annotation.color = color
        annotation.setValue(id, forAnnotationKey: .name)
        annotation.setValue(id, forAnnotationKey: objectID)
        return (page, annotation)
      }
      var damage: [PDFPage: CGRect] = [:]
      for (page, annotation) in additions {
        page.addAnnotation(annotation)
        damage[page] = (damage[page] ?? .null).union(annotation.bounds)
      }
      return damage
    }
    guard edits.count == 1, let edit = edits.first, edit["kind"] as? String == "editMarkup",
          let index = edit["page"] as? Int, let page = pdf.page(at: index),
          let target = edit["target"] as? [String: Any], let ordinal = target["ordinal"] as? Int,
          let change = edit["change"] as? [String: Any] else { return nil }
    let marks = page.annotations.filter(\.isTextMarkup)
    guard marks.indices.contains(ordinal) else { throw Failure("Select the annotation again.") }
    let mark = marks[ordinal]
    var damage = mark.bounds
    switch change["kind"] as? String {
    case "delete" where !page.annotations.contains(where: { $0.value(forAnnotationKey: Self.replyKey) != nil }):
      if let popup = mark.popup { damage = damage.union(popup.bounds); page.removeAnnotation(popup) }
      page.removeAnnotation(mark)
    case "comment":
      guard let text = change["text"] as? String else { throw Failure("Invalid annotation comment.") }
      if mark.popup == nil, !text.isEmpty {
        // An imported mark can have a popup suppressed only in our display.
        // Restore its PDF bounds when the user adds an actual comment.
        guard let source = PDFDocument(data: revision), let revised = source.page(at: index) else {
          throw Failure("Could not display the updated comment.")
        }
        let revisedMarks = revised.annotations.filter(\.isTextMarkup)
        guard revisedMarks.indices.contains(ordinal) else { throw Failure("Select the annotation again.") }
        if let popup = revisedMarks[ordinal].popup {
          mark.popup = popup
          if !page.annotations.contains(popup) { page.addAnnotation(popup) }
          damage = damage.union(popup.bounds)
        }
      }
      mark.contents = text
      mark.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "/RC"))
      Canvas.hideEmptyMarkupPopups(on: page)
    case "style" where mark.type != "Squiggly" && change["subtype"] as? String != "Squiggly":
      guard let color = markupColor(change["color"]) else { throw Failure("Invalid markup color.") }
      mark.removeValue(forAnnotationKey: .appearanceDictionary)
      switch change["subtype"] as? String {
      case "Highlight": mark.markupType = .highlight
      case "Underline": mark.markupType = .underline
      case "StrikeOut": mark.markupType = .strikeOut
      default: throw Failure("Unknown markup style.")
      }
      mark.color = color.withAlphaComponent(mark.color.alphaComponent)
    default:
      // Rust resolves reply-thread deletion and paints squiggles. Import the
      // resulting annotations for this page into the live document.
      guard let source = PDFDocument(data: revision), let revised = source.page(at: index) else {
        throw Failure("Could not display the updated annotations.")
      }
      restoreMarkup(on: page, from: revised)
      damage = page.bounds(for: canvas.displayBox)
    }
    return [page: damage]
  }

  func restoreMarkup(on page: PDFPage, from revised: PDFPage) {
    Canvas.hideEmptyMarkupPopups(on: revised)
    let old = page.annotations
    let new = revised.annotations
    // Links, widgets and other independent objects belong to the live document.
    func isMarkupRelated(_ a: PDFAnnotation) -> Bool {
      a.isTextMarkup || a.type == "Popup" || a.type == "Text" || a.value(forAnnotationKey: Self.replyKey) != nil
    }
    var untouched = old.filter { !isMarkupRelated($0) }.makeIterator()
    let ordered = new.map { a in isMarkupRelated(a) ? a : untouched.next() ?? a }
    for a in old { page.removeAnnotation(a) }
    for a in ordered { page.addAnnotation(a) }
  }

  private static let replyKey = PDFAnnotationKey(rawValue: "/IRT")

  private func markupColor(_ value: Any?) -> NSColor? {
    guard let rgb = value as? [NSNumber], rgb.count == 3 else { return nil }
    return NSColor(srgbRed: CGFloat(rgb[0].doubleValue), green: CGFloat(rgb[1].doubleValue),
                   blue: CGFloat(rgb[2].doubleValue), alpha: 1)
  }
}
