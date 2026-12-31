import AppKit
import PDFKit

extension Reader {
  func startArea() {
    endArea()
    captureNotice?.removeFromSuperview()
    canvas.clearSelection()
    markupPalette.dismiss()
    let overlay = PageArea()
    overlay.reader = self
    overlay.translatesAutoresizingMaskIntoConstraints = false
    readingPane.addSubview(overlay)
    NSLayoutConstraint.activate([
      overlay.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
      overlay.topAnchor.constraint(equalTo: canvas.topAnchor),
      overlay.bottomAnchor.constraint(equalTo: canvas.bottomAnchor)
    ])
    readingPane.layoutSubtreeIfNeeded()
    activeArea = overlay
    window?.makeFirstResponder(overlay)
    (window as? WorkspaceWindow)?.workspaceTabs.refresh()
  }
  func endArea() {
    guard let area = activeArea else { return }
    area.removeFromSuperview()
    activeArea = nil
    window?.makeFirstResponder(canvas)
    (window as? WorkspaceWindow)?.workspaceTabs.refresh()
  }

  func capturePage(save: Bool = false) {
    guard let page = canvas.currentPage else { return }
    capture(page, region: nil, save: save)
  }

  func capture(_ page: PDFPage, region: CGRect?, save: Bool) {
    guard let window else { return }
    let box = canvas.displayBox
    endArea()
    if save {
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.png]
      let suffix = region == nil ? "" : " - Selection"
      panel.nameFieldStringValue = "\(url.deletingPathExtension().lastPathComponent) - Page \(pdf.index(for: page) + 1)\(suffix).png"
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let destination = panel.url else { return }
        do {
          try Self.savePNG(page, box: box, region: region, to: destination)
        } catch { alert(error) }
      }
    } else {
      do {
        let data = try Self.pagePNG(page, box: box, region: region)
        guard copyPNG(data) else { throw Failure("Could not copy the image.") }
        showCopyNotice(region == nil ? "Page copied to clipboard" : "Selection copied to clipboard")
      } catch { alert(error) }
    }
  }

  static func savePNG(_ page: PDFPage, box: PDFDisplayBox, region: CGRect?, to destination: URL) throws {
    try pagePNG(page, box: box, region: region).write(to: destination, options: .atomic)
  }

  private func showCopyNotice(_ message: String) {
    captureNotice?.removeFromSuperview()
    let label = NSTextField(labelWithString: "✓  " + message)
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.textColor = .white
    let notice = NSView()
    notice.wantsLayer = true
    notice.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.92).cgColor
    notice.layer?.cornerRadius = 10
    notice.addSubview(label)
    readingPane.addSubview(notice)
    notice.translatesAutoresizingMaskIntoConstraints = false
    label.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
      notice.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
      label.centerXAnchor.constraint(equalTo: notice.centerXAnchor),
      label.centerYAnchor.constraint(equalTo: notice.centerYAnchor),
      notice.widthAnchor.constraint(equalTo: label.widthAnchor, constant: 30),
      notice.heightAnchor.constraint(equalTo: label.heightAnchor, constant: 18)
    ])
    captureNotice = notice
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak notice] in notice?.removeFromSuperview() }
  }
}

final class PageArea: NSView {
  weak var reader: Reader?
  private(set) var palette: ReaderToolbarSurface?
  private var page: PDFPage?
  private var start: CGPoint = .zero
  private var selection = CGRect.zero
  private var corners: [CGPoint] {
    [CGPoint(x: selection.minX, y: selection.minY), CGPoint(x: selection.maxX, y: selection.minY),
     CGPoint(x: selection.minX, y: selection.maxY), CGPoint(x: selection.maxX, y: selection.maxY)]
  }

  override var acceptsFirstResponder: Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { cancelArea() } else { super.keyDown(with: event) }
  }

  override func mouseDown(with event: NSEvent) {
    guard let canvas = reader?.canvas else { return }
    let point = convert(event.locationInWindow, from: nil)
    if let palette, !palette.isHidden, let index = corners.firstIndex(where: { hypot($0.x-point.x, $0.y-point.y) <= 8 }) {
      start = corners[3-index]
      palette.isHidden = true
    } else {
      palette?.isHidden = true
      start = point
      page = canvas.page(for: canvas.convert(start, from: self), nearest: false)
      selection = .zero
    }
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard let page, let canvas = reader?.canvas else { return }
    let p = convert(event.locationInWindow, from: nil)
    let pageRect = convert(canvas.convert(page.bounds(for: canvas.displayBox), from: page), from: canvas)
    selection = CGRect(x: start.x, y: start.y, width: p.x-start.x, height: p.y-start.y)
      .standardized.intersection(pageRect).intersection(bounds)
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    mouseDragged(with: event)
    guard reader != nil, page != nil, selection.width >= 3, selection.height >= 3 else {
      cancelArea()
      return
    }
    showPalette()
  }

  private func showPalette() {
    if palette == nil {
      let copy = NSButton(title: "Copy Image", target: self, action: #selector(copyImage))
      copy.bezelColor = .controlAccentColor
      let save = NSButton(title: "Save as PNG…", target: self, action: #selector(saveImage))
      copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
      save.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
      copy.imagePosition = .imageLeading
      save.imagePosition = .imageLeading
      let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)!,
                           target: self, action: #selector(cancelArea))
      close.toolTip = "Cancel selection"
      close.setAccessibilityLabel("Cancel selection")
      ReaderToolbarSurface.style(close)
      let extract = NSButton(title: "Extract Text", target: self, action: #selector(extractText))
      let summary = NSButton(title: "Summarise", target: self, action: #selector(summarise))
      let ask = NSButton(title: "Ask AI", target: self, action: #selector(askAI))
      for (button, symbol) in [(extract, "text.viewfinder"), (summary, "text.alignleft"), (ask, "sparkles")] {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.isEnabled = reader?.aiChat?.busy != true
      }
      let buttons = [copy, save, extract, summary, ask]
      for button in buttons {
        button.toolTip = button.title
        button.setAccessibilityLabel(button.title)
      }
      let stack = NSStackView(views: buttons + [close])
      stack.spacing = ReaderToolbarSurface.spacing
      let surface = AnnotationToolbarSurface(content: stack)
      surface.setFrameSize(surface.intrinsicContentSize)
      addSubview(surface)
      palette = surface
    }
    palette?.isHidden = false
    positionPalette()
  }

  override func layout() {
    super.layout()
    positionPalette()
  }

  private func positionPalette() {
    guard let palette, !palette.isHidden else { return }
    if let stack = palette.content as? NSStackView {
      let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }.dropLast()
      let compact = bounds.width < 650
      for button in buttons {
        button.imagePosition = compact ? .imageOnly : .imageLeading
      }
      palette.measure()
      palette.setFrameSize(palette.intrinsicContentSize)
    }
    let size = palette.frame.size
    let below = selection.minY - size.height - 10
    let y = below >= 0 ? below : min(bounds.height - size.height, selection.maxY + 10)
    let x = min(bounds.width - size.width, selection.midX - size.width / 2)
    palette.setFrameOrigin(CGPoint(x: max(0, x.rounded()), y: max(0, y.rounded())))
  }

  @objc private func cancelArea() { reader?.endArea() }
  @objc private func extractText() { useAI(.extract) }
  @objc private func summarise() { useAI(.summarize) }
  @objc private func askAI() { useAI(nil) }

  private func useAI(_ action: ReaderChat.Action?) {
    guard let reader, let page, page.document === reader.pdf else { cancelArea(); return }
    let rect = reader.canvas.convert(selection, from: self)
    let region = reader.canvas.convert(rect, to: page).standardized.intersection(page.bounds(for: reader.canvas.displayBox))
    guard !region.isEmpty else { cancelArea(); return }
    reader.attachArea(page, region: region, action: action)
  }

  @objc private func copyImage() { finish(save: false) }
  @objc private func saveImage() { finish(save: true) }

  private func finish(save: Bool) {
    guard let reader, let page else { return }
    let canvas = reader.canvas
    let rect = canvas.convert(selection, from: self)
    let region = canvas.convert(rect, to: page)
    guard page.document === reader.pdf, page.bounds(for: canvas.displayBox).insetBy(dx: -0.01, dy: -0.01).contains(region)
    else { cancelArea(); return }
    reader.capture(page, region: region, save: save)
  }

  override func draw(_ dirtyRect: NSRect) {
    guard !selection.isEmpty else { return }
    let border = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5))
    NSColor.controlAccentColor.setStroke()
    let shade = NSBezierPath(rect: bounds)
    shade.append(NSBezierPath(rect: selection))
    shade.windingRule = .evenOdd
    NSColor.black.withAlphaComponent(0.16).setFill()
    shade.fill()
    NSColor.white.setFill()
    for point in corners {
      let handle = NSBezierPath(rect: CGRect(x: point.x-3, y: point.y-3, width: 6, height: 6))
      handle.fill()
      handle.stroke()
    }
    border.stroke()
  }
}
