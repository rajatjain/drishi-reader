import AppKit
import PDFKit

/// The saved file is shared by all revisions. Each undo step retains only its incremental PDF tail.
final class DraftRevision {
  let parent: DraftRevision?
  let tail: Data
  let changes: DraftChanges

  init(parent: DraftRevision?, tail: Data, changes: DraftChanges) {
    self.parent = parent
    self.tail = tail
    self.changes = changes
  }

  func bytes(from base: Data) -> Data {
    var tails: [Data] = []
    var revision: DraftRevision? = self
    while let step = revision {
      tails.append(step.tail)
      revision = step.parent
    }
    var data = base
    for tail in tails.reversed() { data.append(tail) }
    return data
  }
}

struct DraftChanges {
  var addedMarks = Set<String>()
  var otherChanges = false
  var onlyMarkAdditions = true
  var isEmpty: Bool { addedMarks.isEmpty && !otherChanges }

  mutating func record(_ edits: [[String: Any]]) {
    for edit in edits {
      let kind = edit["kind"] as? String
      if kind != "mark" { onlyMarkAdditions = false }
      switch kind {
      case "mark":
        if let id = edit["id"] as? String { addedMarks.insert(id) }
        else { otherChanges = true }
      case "editMarkup":
        if let target = edit["target"] as? [String: Any], let id = target["name"] as? String,
           addedMarks.contains(id), let change = edit["change"] as? [String: Any] {
          if change["kind"] as? String == "delete" { addedMarks.remove(id) }
        } else { otherChanges = true }
      default: otherChanges = true
      }
    }
  }
}

extension Reader {
  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { documentUndo }

  @objc(undo:) func undoDocument(_ sender: Any?) { documentUndo.undo() }
  @objc(redo:) func redoDocument(_ sender: Any?) { documentUndo.redo() }

  func registerEdit(from previous: DraftRevision?, to next: DraftRevision?, pages: IndexSet?) {
    let grouping = !documentUndo.isUndoing && !documentUndo.isRedoing
    if grouping { documentUndo.beginUndoGrouping() }
    documentUndo.registerUndo(withTarget: self) { reader in
      guard let base = reader.historyBase else { return }
      let data = previous?.bytes(from: base) ?? base
      guard let document = PDFDocument(data: data) else { return }
      reader.markupPalette.dismiss()
      reader.setDraft(previous, bytes: data)
      if let pages {
        for index in pages {
          guard let page = reader.pdf.page(at: index), let source = document.page(at: index) else { continue }
          reader.restoreMarkup(on: page, from: source)
          reader.canvas.didEditAnnotations(on: page, in: page.bounds(for: reader.canvas.displayBox))
        }
        reader.sidebar.annotationsChanged(on: pages)
      } else {
        reader.replaceAfterEdit(document, edits: [])
      }
      reader.registerEdit(from: next, to: previous, pages: pages)
    }
    if grouping { documentUndo.endUndoGrouping() }
  }

  func setDraft(_ revision: DraftRevision?, bytes: Data) {
    draftRevision = revision
    rustDraft = revision == nil ? nil : bytes
    rustBaseLength = revision == nil ? nil : historyBase?.count
    updateDirty(revision != nil)
  }

  func clearEditHistory() {
    documentUndo.removeAllActions()
    historyBase = nil
    draftRevision = nil
  }
}
