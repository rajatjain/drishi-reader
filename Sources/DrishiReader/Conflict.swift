import AppKit
import PDFKit

enum ConflictChoice { case local, drive, both, later }
@MainActor func resolveConflict(_ name: String, local: Data, remote: Data, page: Int)
  -> ConflictChoice
{
  let a = NSAlert()
  a.messageText = "Review changes to “\(name)”"
  a.informativeText =
    "Both copies changed. Choose which PDF to continue editing. Keep Both opens your saved edits as a separate local PDF."
  let stack = NSStackView()
  stack.orientation = .horizontal
  stack.spacing = 8
  for (title, bytes) in [("On this Mac", local), ("Google Drive", remote)] {
    let pdf = PDFView(frame: NSRect(x: 0, y: 0, width: 210, height: 245))
    pdf.document = PDFDocument(data: bytes)
    pdf.displayMode = .singlePage
    pdf.autoScales = true
    if let d = pdf.document, let p = d.page(at: min(page, max(0, d.pageCount - 1))) {
      pdf.go(to: p)
    }
    pdf.widthAnchor.constraint(equalToConstant: 210).isActive = true
    pdf.heightAnchor.constraint(equalToConstant: 245).isActive = true
    let group = NSStackView(views: [NSTextField(labelWithString: title), pdf])
    group.orientation = .vertical
    stack.addArrangedSubview(group)
  }
  stack.frame.size = stack.fittingSize
  a.accessoryView = stack
  for title in ["Keep Both Copies", "Use Drive Version", "Use Mac Version", "Review Later"] {
    a.addButton(withTitle: title)
  }
  a.buttons.last?.keyEquivalent = "\u{1b}"
  switch a.runModal() {
  case .alertFirstButtonReturn: return .both
  case .alertSecondButtonReturn: return .drive
  case .alertThirdButtonReturn: return .local
  default: return .later
  }
}
