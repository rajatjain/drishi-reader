import AppKit
import PDFKit
import SwiftUI

private let markTools: [(name: String, type: PDFAnnotationSubtype, symbol: String)] = [
  ("Highlight", .highlight, "highlighter"), ("Underline", .underline, "underline"),
  ("Strikethrough", .strikeOut, "strikethrough"),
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

@MainActor final class MarkupPalette: NSObject {
  unowned let reader: Reader
  private(set) var surface: ReaderToolbarSurface?
  private let hover = MarkHoverView()
  private var monitor: Any?
  private var pending: DispatchWorkItem?
  private var presentedClipBounds: CGRect?
  private var down: CGPoint?
  private var heldSelection: PDFSelection?
  private var choosingColorFor: PDFAnnotationSubtype?
  private let pointer = AnnotationPointer()
  private(set) var target: PDFAnnotation?
  private(set) var swatchPopover: NSPopover?
  private(set) var customPopover: NSPopover?
  var isShown: Bool { surface != nil }
  private var canvas: Canvas { reader.canvas }

  init(_ reader: Reader) {
    self.reader = reader
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(windowResigned),
      name: NSWindow.didResignKeyNotification, object: reader.window)
    for name in [NSView.frameDidChangeNotification, .PDFViewScaleChanged, .PDFViewPageChanged] {
      NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: name, object: canvas)
    }
    if let clip = canvas.documentView?.enclosingScrollView?.contentView {
      NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
        name: NSView.boundsDidChangeNotification, object: clip)
    }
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
    closeSwatches()
    surface?.removeFromSuperview()
    surface = nil
    presentedClipBounds = nil
    pointer.removeFromSuperview()
    choosingColorFor = nil
    heldSelection = nil
    target = nil
    hover.removeFromSuperview()
  }
  @objc private func windowResigned() {
    if customPopover?.isShown != true && swatchPopover?.isShown != true { dismiss() }
  }
  @objc private func viewportChanged(_ notification: Notification) {
    guard surface != nil else { return }
    if let clip = notification.object as? NSClipView, let original = presentedClipBounds,
       clip.bounds.size == original.size {
      // Rebuilding a material's layer can snap the clip origin to the pixel grid.
      let pixel = 1 / (clip.window?.backingScaleFactor ?? 1)
      if abs(clip.bounds.minX - original.minX) <= pixel,
         abs(clip.bounds.minY - original.minY) <= pixel { return }
    }
    dismiss()
  }
  private func mark(at p: CGPoint) -> PDFAnnotation? {
    guard canvas.visibleRect.contains(p), let page = canvas.page(for: p, nearest: false) else { return nil }
    let point = canvas.convert(p, to: page)
    let edge = 2 / canvas.scaleFactor
    return page.annotations.reversed().first { mark in
      guard mark.isTextMarkup, mark.shouldDisplay,
            mark.bounds.insetBy(dx: -edge, dy: -edge).contains(point) else { return false }
      return mark.markupOutlines.contains { path in
        if path.contains(point) { return true }
        // Include the painted baseline at the edge of an underline's text quad.
        return mark.type == "Underline" && path.cgPath.copy(strokingWithWidth: 2 * edge,
          lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
      }
    }
  }
  private func handle(_ event: NSEvent) -> NSEvent? {
    guard reader.activeArea == nil, event.window === reader.window else { return event }
    if event.type != .keyDown, let panel = reader.recognitionHost,
       panel.bounds.contains(panel.convert(event.locationInWindow, from: nil)) { down = nil; return event }
    if event.type != .keyDown, let surface,
       surface.bounds.contains(surface.convert(event.locationInWindow, from: nil)) {
      down = nil
      return event
    }
    if event.type == .keyDown, reader.readingPane.pageField.currentEditor() != nil { return event }
    if event.type != .keyDown, reader.readingPane.containsControl(at: event.locationInWindow) {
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
  func updatePointer(for event: NSEvent) {
    if let area = reader.activeArea {
      let point = area.convert(event.locationInWindow, from: nil)
      if area.bounds.contains(point) {
        (area.palette?.frame.contains(point) == true ? NSCursor.arrow : NSCursor.crosshair).set()
        return
      }
    }
    let location = event.locationInWindow
    if let surface, surface.visibleRect.contains(surface.convert(location, from: nil)) {
      NSCursor.arrow.set()
      return
    }
    let point = canvas.convert(location, from: nil)
    let overReadingControls = reader.readingPane.containsControl(at: location)
    let mark = overReadingControls ? nil : mark(at: point)
    let wasOverMarkup = hover.superview != nil
    drawHover(mark)
    if overReadingControls { NSCursor.arrow.set() }
    else if mark != nil { NSCursor.pointingHand.set() }
    else if wasOverMarkup && !overReadingControls && canvas.visibleRect.contains(point) {
      canvas.setCursorFor(canvas.areaOfInterest(for: point))
    }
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
      if heldSelection != nil && customPopover?.isShown != true { dismiss() }
      return
    }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.reader.window?.isKeyWindow == true, self.target == nil, self.customPopover?.isShown != true else { return }
      if NSEvent.pressedMouseButtons & 1 != 0 { self.selectionChanged() } else { self.showSelection() }
    }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now()+0.12, execute: work)
  }

  func showSelection() {
    guard target == nil, let selection = canvas.currentSelection, !(selection.string ?? "").isEmpty else { return }
    let visible = selection.selectionsByLine().reduce(CGRect.null) { bounds, line in
      guard let page = line.pages.first else { return bounds }
      let rect = canvas.convert(line.bounds(for: page), from: page).intersection(canvas.visibleRect)
      return rect.isEmpty ? bounds : bounds.union(rect)
    }
    guard !visible.isNull else { return }
    heldSelection = selection
    present(at: visible)
  }
  func show(mark: PDFAnnotation, at anchor: CGRect) {
    guard mark.page?.document === reader.pdf else { return }
    pending?.cancel()
    target = mark
    heldSelection = nil
    choosingColorFor = nil
    present(at: anchor)
  }
  private func present(at anchor: CGRect) {
    pending?.cancel()
    let pane = reader.readingPane
    let area = pane.bounds.insetBy(dx: 4, dy: 4)
    let rect = pane.convert(anchor, from: canvas)
    guard rect.intersects(area) else { dismiss(); return }
    surface?.removeFromSuperview()
    let toolbar: ReaderToolbarSurface
    if target == nil, let type = choosingColorFor, let name = markTools.first(where: { $0.type == type })?.name {
      let back = MarkupButton(name, image: toolSymbol("chevron.left"),
                              width: nil, height: 30, showsTitle: true) { [weak self] _ in
        self?.choosingColorFor = nil
        self?.showSelection()
      }
      back.setAccessibilityLabel("Back to annotation tools")
      back.toolTip = "Back to annotation tools"
      let colors = swatches(color: reader.markupColors.color(for: type))
      let stack = NSStackView(views: [back, colors])
      stack.spacing = 4
      stack.alignment = .centerY
      if stack.fittingSize.width + 8 > area.width {
        stack.orientation = .vertical
        stack.alignment = .centerX
      }
      toolbar = AnnotationToolbarSurface(content: stack, inset: 4)
      toolbar.setAccessibilityLabel(name + " color")
    } else {
      toolbar = AnnotationToolbarSurface(content: markupTools(availableWidth: area.width - 8), inset: 4)
      toolbar.setAccessibilityLabel(target == nil ? "Annotate selection" : "Edit annotation")
    }
    let size = toolbar.intrinsicContentSize
    let x = min(max(area.minX, rect.midX - size.width / 2), area.maxX - size.width)
    // ReadingPane uses AppKit's upward y-axis. Flip below the text near the top edge.
    let above = rect.maxY + 8
    let showAbove = above + size.height <= area.maxY
    let y = showAbove ? above : rect.minY - size.height - 8
    toolbar.frame = CGRect(origin: CGPoint(x: max(area.minX, x), y: max(area.minY, y)), size: size)
    pane.addSubview(toolbar)
    pointer.pointsDown = showAbove
    let tipX = min(max(rect.midX, toolbar.frame.minX + 12), toolbar.frame.maxX - 12)
    pointer.frame = CGRect(x: tipX - 5, y: showAbove ? toolbar.frame.minY - 5 : toolbar.frame.maxY - 1,
                           width: 10, height: 6)
    pane.addSubview(pointer, positioned: .above, relativeTo: toolbar)
    presentedClipBounds = canvas.documentView?.enclosingScrollView?.contentView.bounds
    surface = toolbar
  }
  private func toolSymbol(_ name: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 13, weight: .regular).applying(.init(paletteColors: [.labelColor])))
  }
  private func markupTools(availableWidth: CGFloat) -> NSStackView {
    let rows = NSStackView()
    rows.orientation = .vertical
    rows.spacing = 1
    var row = NSStackView()
    row.spacing = 3
    rows.addArrangedSubview(row)
    func append(_ item: NSView) {
      if !row.arrangedSubviews.isEmpty {
        if row.fittingSize.width + item.fittingSize.width + 2 * row.spacing + 1 > availableWidth {
          row = NSStackView()
          row.spacing = 3
          rows.addArrangedSubview(row)
        } else {
          let rule = NSBox()
          rule.boxType = .separator
          rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
          rule.heightAnchor.constraint(equalToConstant: 15).isActive = true
          row.addArrangedSubview(rule)
        }
      }
      row.addArrangedSubview(item)
    }
    for (name, type, symbol) in markTools {
      let icon = toolSymbol(symbol)
      let activeMark = target.flatMap { $0.type == String(type.rawValue.dropFirst()) ? $0 : nil }
      let action = MarkupButton(name, image: icon, selected: activeMark != nil, width: nil, height: 30, showsTitle: true) { [weak self] _ in
        self?.applyTool(type)
      }
      let ink = activeMark?.color ?? reader.markupColors.color(for: type)
      let dot = MarkupButton(name + " color", image: swatchImage(preset: ink, current: ink, selected: false, diameter: 10),
                             width: 22, height: 30) { [weak self] button in
        guard let self else { return }
        if target != nil { showSwatches(for: type, ink: ink, at: button) }
        else {
          choosingColorFor = type
          showSelection()
        }
      }
      dot.setAccessibilityValue(markupSwatches.first(where: { matches(ink, $0.1) })?.0 ?? ink.accessibilityName)
      let group = NSStackView(views: [action, dot])
      group.spacing = 0
      append(group)
    }
    if target != nil {
      append(editorActions())
    } else if reader.vision.enabled {
      append(MarkupButton("Recognize text", image: toolSymbol("text.viewfinder"), width: nil, height: 30, showsTitle: true) { [weak self] _ in
        guard let self, let selection = heldSelection else { return }
        let lines = selection.selectionsByLine()
        let regions = selection.pages.map { page in
          RecognitionRegion(page: page, lines: lines.filter { $0.pages.contains(page) }.map { $0.bounds(for: page) })
        }
        reader.recognize(regions)
      })
    }
    return rows
  }
  private func editorActions() -> NSStackView {
    let tools = NSStackView()
    tools.spacing = 3
    func action(_ name: String, symbol: String, perform: @escaping () -> Void) {
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 16, weight: .regular).applying(.init(paletteColors: [.labelColor])))
      tools.addArrangedSubview(MarkupButton(name, image: image, width: 30) { _ in perform() })
    }
    action("Edit comment", symbol: "text.bubble") { [weak self] in
      guard let self, let mark = target else { return }
      dismiss()
      if let text = ask("Edit annotation comment", value: mark.contents ?? "") {
        reader.editMarkup(mark, subtype: nil, color: nil, comment: text)
      }
    }
    action("Delete annotation", symbol: "trash") { [weak self] in
      guard let self, let mark = target else { return }
      reader.editMarkup(mark, subtype: nil, color: nil)
    }
    return tools
  }
  private func showSwatches(for type: PDFAnnotationSubtype, ink: NSColor, at button: NSButton) {
    let toggling = swatchPopover?.isShown == true && choosingColorFor == type
    closeSwatches()
    guard !toggling else { return }
    choosingColorFor = type
    let popover = NSPopover()
    let controller = NSViewController()
    let colors = swatches(color: ink)
    colors.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
    controller.view = colors
    popover.contentViewController = controller
    popover.contentSize = colors.fittingSize
    popover.behavior = .semitransient
    swatchPopover = popover
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
  }
  private func closeSwatches() {
    closeCustom()
    let popover = swatchPopover
    swatchPopover = nil
    popover?.close()
    choosingColorFor = nil
  }
  private func swatches(color: NSColor) -> NSStackView {
    let colors = NSStackView()
    colors.spacing = 2
    let selectedName = markupSwatches.first { matches(color, $0.1) }?.0
    for (name, ink) in markupSwatches {
      let selected = name == selectedName
      let image = swatchImage(preset: ink, current: color, selected: selected)
      colors.addArrangedSubview(MarkupButton(name, image: image, selected: selected, width: 29, height: 30) { [weak self] _ in
        self?.use(ink)
      })
    }
    let custom = swatchImage(preset: nil, current: color, selected: selectedName == nil)
    colors.addArrangedSubview(MarkupButton("Custom color", image: custom, selected: selectedName == nil,
      width: 29, height: 30) { [weak self] button in self?.showCustom(at: button) })
    return colors
  }

  private func matches(_ current: NSColor, _ color: NSColor) -> Bool {
    guard let a = current.usingColorSpace(.sRGB), let b = color.usingColorSpace(.sRGB) else { return false }
    return abs(a.redComponent-b.redComponent) + abs(a.greenComponent-b.greenComponent) + abs(a.blueComponent-b.blueComponent) < 0.015
  }

  func applyTool(_ type: PDFAnnotationSubtype) {
    if let target {
      guard type.rawValue != target.type.map({ "/" + $0 }) else { return }
      reader.editMarkup(target, subtype: type, color: target.color)
    }
    else if let selection = heldSelection { reader.mark(type, selection: selection) }
  }
  func use(_ color: NSColor) {
    if let type = choosingColorFor, heldSelection != nil {
      reader.markupColors.remember(color, for: type)
      choosingColorFor = nil
      showSelection()
      return
    }
    guard let target, let name = target.type else { return }
    let type = choosingColorFor ?? PDFAnnotationSubtype(rawValue: "/" + name)
    if reader.editMarkup(target, subtype: type, color: color) {
      reader.markupColors.remember(color, for: type)
    }
  }
  private func showCustom(at button: NSButton) {
    guard let type = choosingColorFor, button.window != nil else { return }
    let color = target.flatMap { mark in
      mark.type.map { "/" + $0 } == type.rawValue ? mark.color : nil
    } ?? reader.markupColors.color(for: type)
    closeCustom()
    let popover = NSPopover()
    let picker = CustomMarkupColorPicker(color: color,
      cancel: { [weak self] in self?.closeCustom() },
      apply: { [weak self, weak popover] color in
        guard let self, let popover, self.customPopover === popover else { return }
        self.closeCustom()
        self.use(color)
      })
    let host = NSHostingController(rootView: picker)
    popover.contentViewController = host
    popover.contentSize = host.view.fittingSize
    popover.behavior = .transient
    customPopover = popover
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: target == nil ? .maxY : .maxX)
  }

  private func closeCustom() {
    let popover = customPopover
    customPopover = nil
    popover?.close()
  }
}
