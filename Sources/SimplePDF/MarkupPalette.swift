import AppKit
import PDFKit
import SwiftUI

private let markTools: [(String, String, PDFAnnotationSubtype)] = [
  ("Highlight", "highlighter", .highlight), ("Underline", "underline", .underline),
  ("Strikethrough", "strikethrough", .strikeOut),
]
private let swatches: [(String, NSColor)] = [
  ("Yellow", .systemYellow), ("Orange", .systemOrange), ("Green", .systemGreen),
  ("Blue", .systemBlue), ("Red", .systemRed), ("Purple", .systemPurple),
]

extension PDFAnnotation {
  var isTextMarkup: Bool {
    ["Highlight", "Underline", "StrikeOut", "Squiggly"].contains(type ?? "")
  }

  // PDFKit reports QuadPoints relative to the annotation origin, including on cropped pages.
  var markupOutlines: [NSBezierPath] {
    let points = (quadrilateralPoints ?? []).map { value in
      CGPoint(x: bounds.minX + value.pointValue.x, y: bounds.minY + value.pointValue.y)
    }
    guard !points.isEmpty, points.count.isMultiple(of: 4) else { return [NSBezierPath(rect: bounds)] }
    return stride(from: 0, to: points.count, by: 4).map { start in
      let run = points[start..<(start + 4)]
      let center = CGPoint(x: run.reduce(0) { $0 + $1.x } / 4, y: run.reduce(0) { $0 + $1.y } / 4)
      let ordered = run.sorted { atan2($0.y-center.y, $0.x-center.x) < atan2($1.y-center.y, $1.x-center.x) }
      let path = NSBezierPath()
      path.move(to: ordered[0])
      for point in ordered.dropFirst() { path.line(to: point) }
      path.close()
      return path
    }
  }
}

private final class MarkHoverView: NSView {
  var paths: [NSBezierPath] = []
  var color = NSColor.controlAccentColor
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) {
    color.setStroke()
    for path in paths {
      path.lineWidth = 1
      path.setLineDash([3, 2], count: 2, phase: 0)
      path.stroke()
    }
  }
}

private struct PaletteControls: View {
  let current: NSColor
  let existingType: String?
  let setTool: (PDFAnnotationSubtype) -> Void
  let pickColor: (NSColor) -> Void
  let custom: () -> Void
  let editComment: () -> Void
  let remove: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 5) {
        ForEach(markTools, id: \.0) { name, symbol, tool in
          Button { setTool(tool) } label: { Label(name, systemImage: symbol) }
            .help(name).tint(existingType == tool.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ? Color.accentColor : nil)
        }
        if existingType != nil {
          Button(action: editComment) { Image(systemName: "text.bubble") }
            .help("Edit comment").accessibilityLabel("Edit comment")
          Button(role: .destructive, action: remove) { Image(systemName: "trash") }
            .help("Delete annotation").accessibilityLabel("Delete annotation")
        }
      }.controlSize(.small)
      Divider()
      HStack(spacing: 8) {
        ForEach(swatches, id: \.0) { name, color in
          Button { pickColor(color) } label: {
            VStack(spacing: 2) {
              ZStack {
                Circle().fill(Color(nsColor: color))
                if matches(color) { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.black) }
              }.frame(width: 19, height: 19)
              Text(name).font(.caption2)
            }
          }.buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(matches(color) ? "Selected" : "")
        }
        let customSelected = !swatches.contains { matches($0.1) }
        Button(action: custom) {
          VStack(spacing: 2) {
            ZStack {
              if customSelected {
                Circle().fill(Color(nsColor: current))
                Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                  .foregroundStyle(.black, .white).font(.system(size: 11))
              } else {
                Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
              }
            }.frame(width: 19, height: 19)
            Text("Custom…").font(.caption2)
          }
        }.buttonStyle(.plain).accessibilityLabel("Custom color").accessibilityValue(customSelected ? "Selected" : "")
      }
    }.padding(10).fixedSize()
  }
  private func matches(_ color: NSColor) -> Bool {
    guard let a = current.usingColorSpace(.sRGB), let b = color.usingColorSpace(.sRGB) else { return false }
    return abs(a.redComponent-b.redComponent) + abs(a.greenComponent-b.greenComponent) + abs(a.blueComponent-b.blueComponent) < 0.015
  }
}

@MainActor final class MarkupPalette: NSObject, NSPopoverDelegate {
  unowned let reader: Reader
  private let popover = NSPopover()
  private let hover = MarkHoverView()
  private var monitor: Any?
  private var pending: DispatchWorkItem?
  private var down: CGPoint?
  private var heldSelection: PDFSelection?
  private(set) var target: PDFAnnotation?
  private var customButton: NSButton?
  var isShown: Bool { popover.isShown }
  private var canvas: Canvas { reader.canvas }

  init(_ reader: Reader) {
    self.reader = reader
    super.init()
    popover.behavior = .transient
    popover.animates = false
    popover.delegate = self
    reader.window?.acceptsMouseMovedEvents = true
    NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: .PDFViewSelectionChanged, object: canvas)
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .mouseMoved, .keyDown, .scrollWheel]) { [weak self] event in
      let consumed = MainActor.assumeIsolated {
        guard let self else { return false }
        return self.handle(event) == nil
      }
      return consumed ? nil : event
    }
  }

  func stop() {
    dismiss()
    if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    NotificationCenter.default.removeObserver(self)
  }
  deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

  func dismiss() {
    pending?.cancel()
    closeCustom()
    popover.close()
    heldSelection = nil
    target = nil
    hover.removeFromSuperview()
  }
  func popoverDidClose(_ notification: Notification) {
    if customButton == nil { heldSelection = nil; target = nil }
  }
  private func mark(at p: CGPoint) -> PDFAnnotation? {
    guard canvas.visibleRect.contains(p), let page = canvas.page(for: p, nearest: false) else { return nil }
    let point = canvas.convert(p, to: page)
    return page.annotations.reversed().first {
      $0.isTextMarkup && $0.shouldDisplay && $0.bounds.contains(point) && $0.markupOutlines.contains { $0.contains(point) }
    }
  }
  private func handle(_ event: NSEvent) -> NSEvent? {
    guard event.window === reader.window else { return event }
    let controls = reader.readingPane.controls
    if event.type == .keyDown, reader.readingPane.pageField.currentEditor() != nil { return event }
    if event.type != .keyDown, !controls.isHidden,
      controls.bounds.contains(controls.convert(event.locationInWindow, from: nil)) {
      down = nil
      dismiss()
      return event
    }
    let p = canvas.convert(event.locationInWindow, from: nil)
    switch event.type {
    case .leftMouseDown:
      dismiss()
      down = canvas.visibleRect.contains(p) ? p : nil
    case .leftMouseUp:
      guard let start = down else { return event }
      down = nil
      let clicked = hypot(start.x-p.x, start.y-p.y) < 4 && event.clickCount == 1 ? mark(at: p) : nil
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if let clicked { self.show(mark: clicked, at: CGRect(origin: p, size: CGSize(width: 1,height: 1))) }
        else { self.showSelection() }
      }
    case .mouseMoved: drawHover(mark(at: p))
    case .scrollWheel: dismiss()
    case .keyDown:
      if event.keyCode == 53 { dismiss() }
      if (event.keyCode == 51 || event.keyCode == 117), let target {
        reader.editMarkup(target, subtype: nil, color: nil)
        return nil
      }
    default: break
    }
    return event
  }
  private func drawHover(_ mark: PDFAnnotation?) {
    guard let mark, let page = mark.page else { hover.removeFromSuperview(); return }
    hover.frame = canvas.bounds
    if hover.superview == nil { canvas.addSubview(hover, positioned: .above, relativeTo: nil) }
    let paths = mark.markupOutlines
    for path in paths {
      for index in 0..<path.elementCount {
        var point = NSPoint.zero
        let element = path.element(at: index, associatedPoints: &point)
        if element == .moveTo || element == .lineTo {
          point = hover.convert(canvas.convert(point, from: page), from: canvas)
          path.setAssociatedPoints(&point, at: index)
        }
      }
    }
    hover.paths = paths
    hover.color = mark.color
    hover.needsDisplay = true
  }
  @objc private func selectionChanged() {
    pending?.cancel()
    guard canvas.currentSelection != nil else {
      if heldSelection != nil && customButton == nil { dismiss() }
      return
    }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.reader.window?.isKeyWindow == true, self.target == nil, self.customButton == nil else { return }
      if NSEvent.pressedMouseButtons & 1 != 0 { self.selectionChanged() } else { self.showSelection() }
    }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now()+0.12, execute: work)
  }

  func showSelection() {
    guard target == nil, let selection = canvas.currentSelection, !(selection.string ?? "").isEmpty,
      let line = selection.selectionsByLine().last(where: { line in
        guard let page = line.pages.first else { return false }
        return canvas.convert(line.bounds(for: page), from: page).intersects(canvas.visibleRect)
      }), let page = line.pages.first else { return }
    heldSelection = selection
    present(at: canvas.convert(line.bounds(for: page), from: page))
  }
  func show(mark: PDFAnnotation, at anchor: CGRect) {
    guard mark.page?.document === reader.pdf else { return }
    pending?.cancel()
    target = mark
    heldSelection = nil
    present(at: anchor)
  }
  private func present(at anchor: CGRect) {
    refreshControls()
    if popover.isShown { popover.positioningRect = anchor }
    else { popover.show(relativeTo: anchor, of: canvas, preferredEdge: canvas.isFlipped ? .minY : .maxY) }
  }
  private func refreshControls() {
    let controls = PaletteControls(current: target?.color ?? reader.ink, existingType: target?.type,
      setTool: { [weak self] type in self?.applyTool(type) },
      pickColor: { [weak self] color in self?.use(color) },
      custom: { [weak self] in self?.showCustom() },
      editComment: { [weak self] in
        guard let self, let target = self.target else { return }
        self.dismiss()
        if let text = ask("Edit annotation comment", value: target.contents ?? "") {
          self.reader.editMarkup(target, subtype: nil, color: nil, comment: text)
        }
      },
      remove: { [weak self] in
        guard let self, let target = self.target else { return }
        self.reader.editMarkup(target, subtype: nil, color: nil)
      })
    let host: NSHostingController<PaletteControls>
    if let existing = popover.contentViewController as? NSHostingController<PaletteControls> {
      host = existing
      host.rootView = controls
    } else {
      host = NSHostingController(rootView: controls)
      popover.contentViewController = host
    }
    popover.contentSize = host.view.fittingSize
  }
  func applyTool(_ type: PDFAnnotationSubtype) {
    if let target { reader.editMarkup(target, subtype: type, color: target.color) }
    else if let selection = heldSelection { reader.mark(type, selection: selection) }
  }
  func use(_ color: NSColor) {
    if let target, let type = target.type {
      reader.editMarkup(target, subtype: PDFAnnotationSubtype(rawValue: "/"+type), color: color)
    } else {
      reader.ink = color
      if popover.isShown { refreshControls() } else if heldSelection != nil { showSelection() }
    }
  }
  private func showCustom() {
    let panel = NSColorPanel.shared
    panel.color = target?.color ?? reader.ink
    panel.showsAlpha = false
    let button = NSButton(title: "Use Color", target: self, action: #selector(commitCustom))
    customButton = button
    panel.accessoryView = button
    panel.makeKeyAndOrderFront(nil)
    NotificationCenter.default.addObserver(self, selector: #selector(customClosed), name: NSWindow.willCloseNotification, object: panel)
  }
  @objc private func commitCustom() {
    let color = NSColorPanel.shared.color
    closeCustom()
    use(color)
  }
  @objc private func customClosed() {
    closeCustom(orderOut: false)
    if !popover.isShown { target = nil; heldSelection = nil }
  }
  private func closeCustom(orderOut: Bool = true) {
    guard let button = customButton else { return }
    customButton = nil
    let panel = NSColorPanel.shared
    NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: panel)
    if panel.accessoryView === button {
      panel.accessoryView = nil
      if orderOut { panel.orderOut(nil) }
    }
  }
}
