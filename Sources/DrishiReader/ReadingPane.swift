import AppKit
import PDFKit
import SwiftUI

/// The tracking area belongs to the pane so it remains active while the controls are hidden.
final class ReadingPane: NSView, NSTextFieldDelegate {
  static let zoomSteps = [80, 90, 100, 110, 125, 150, 200]
  unowned let reader: Reader
  private let stack = NSStackView()
  lazy var controls = ReaderToolbarSurface(content: stack)
  private var findHost: NSHostingView<DocumentFindBar>?
  var canvasTrailing: NSLayoutConstraint!
  private var canvasTop: NSLayoutConstraint!
  private var results: [PDFSelection] = []
  private var resultIndex = 0
  let pageField = NSTextField()
  let total = NSTextField(labelWithString: "")
  let zoom = NSButton()
  let previousPageButton = NSButton()
  let nextPageButton = NSButton()
  let zoomMenu = NSMenu()
  private var hoverArea: NSTrackingArea?
  private var hovered = false
  private var displayedPage: Int?
  private var pageWidth: NSLayoutConstraint!
  private var editing = false
  private var menuOpen = false
  private var hideWork: DispatchWorkItem?
  private var fadeGeneration = 0
  private let delay: TimeInterval = 5

  init(_ reader: Reader) {
    self.reader = reader
    super.init(frame: .zero)
    let canvas = reader.canvas
    addSubview(canvas)
    addSubview(controls)
    controls.setAccessibilityLabel("Reading controls")

    func button(_ symbol: String, _ label: String, _ action: Selector, using b: NSButton = NSButton()) -> NSButton {
      b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
        .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
      b.imagePosition = .imageOnly
      ReaderToolbarSurface.style(b)
      b.toolTip = label
      b.setAccessibilityLabel(label)
      b.target = reader
      b.action = action
      return b
    }
    _ = button("chevron.left", "Previous Page", #selector(Reader.previousPage), using: previousPageButton)
    _ = button("chevron.right", "Next Page", #selector(Reader.nextPage), using: nextPageButton)
    pageField.alignment = .center
    pageField.font = InterfaceFont.actionDigits
    pageField.bezelStyle = .roundedBezel
    pageField.delegate = self
    pageField.setAccessibilityLabel("Page number")
    pageField.toolTip = "Go to page (⌘G)"
    pageField.usesSingleLineMode = true
    pageWidth = pageField.widthAnchor.constraint(equalToConstant: 54)
    pageWidth.isActive = true
    total.font = InterfaceFont.secondaryDigits
    total.textColor = .secondaryLabelColor
    ReaderToolbarSurface.style(zoom, fixedWidth: false)
    zoom.font = InterfaceFont.actionDigits
    zoom.target = self
    zoom.action = #selector(chooseZoom)
    zoom.setAccessibilityLabel("Zoom percentage")
    zoom.toolTip = "Choose zoom percentage"
    zoomMenu.autoenablesItems = false
    let fitItem = zoomMenu.addItem(withTitle: "Fit Page", action: #selector(Reader.fit), keyEquivalent: "")
    fitItem.target = reader
    zoomMenu.addItem(.separator())
    for value in Self.zoomSteps {
      let title = value == 100 ? "100% (Actual Size)" : "\(value)%"
      let item = zoomMenu.addItem(withTitle: title, action: #selector(pickZoom(_:)), keyEquivalent: "")
      item.target = self
      item.tag = value
    }
    let separator = NSBox()
    separator.boxType = .separator
    separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
    separator.heightAnchor.constraint(equalToConstant: 16).isActive = true
    let items: [NSView] = [previousPageButton, pageField, total, nextPageButton, separator,
      button("minus.magnifyingglass", "Zoom out", #selector(Reader.zoomOutAction)), zoom,
      button("plus.magnifyingglass", "Zoom in", #selector(Reader.zoomInAction)),
      button("arrow.up.left.and.arrow.down.right", "Fit page", #selector(Reader.fit))]
    stack.orientation = .horizontal
    stack.spacing = ReaderToolbarSurface.spacing
    items.forEach(stack.addArrangedSubview)
    controls.measure()
    for v in [canvas, controls] { v.translatesAutoresizingMaskIntoConstraints = false }
    let controlCenter = controls.centerXAnchor.constraint(equalTo: canvas.centerXAnchor)
    controlCenter.priority = .defaultHigh
    canvasTrailing = canvas.trailingAnchor.constraint(equalTo: trailingAnchor)
    canvasTop = canvas.topAnchor.constraint(equalTo: topAnchor)
    NSLayoutConstraint.activate([
      canvas.leadingAnchor.constraint(equalTo: leadingAnchor), canvasTrailing,
      canvasTop, canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
      controlCenter, controls.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
      controls.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4),
    ])
  }
  required init?(coder: NSCoder) { fatalError() }

  func containsControl(at windowPoint: CGPoint) -> Bool {
    !controls.isHidden && controls.bounds.contains(controls.convert(windowPoint, from: nil))
  }

  func openFind() {
    if findHost != nil { closeFind() }
    let host = NSHostingView(rootView: findBar(result: ""))
    findHost = host
    host.translatesAutoresizingMaskIntoConstraints = false
    addSubview(host)
    canvasTop.isActive = false
    NSLayoutConstraint.activate([
      host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
      host.topAnchor.constraint(equalTo: topAnchor), reader.canvas.topAnchor.constraint(equalTo: host.bottomAnchor)
    ])
  }
  func closeFind() {
    guard let findHost else { return }
    findHost.removeFromSuperview()
    self.findHost = nil
    results = []
    canvasTop.isActive = true
    window?.makeFirstResponder(reader.canvas)
  }
  private func findBar(result: String) -> DocumentFindBar {
    DocumentFindBar(result: result, search: { [weak self] query in
      guard let self else { return }
      results = query.isEmpty ? [] : reader.pdf.findString(query, withOptions: .caseInsensitive)
      resultIndex = 0
      if results.isEmpty { findHost?.rootView = findBar(result: query.isEmpty ? "" : "No matches") }
      else { showResult() }
    }, step: { [weak self] delta in
      guard let self, !results.isEmpty else { return }
      resultIndex = (resultIndex + delta + results.count) % results.count
      showResult()
    }, close: { [weak self] in self?.closeFind() })
  }
  private func showResult() {
    let selection = results[resultIndex]
    reader.canvas.setCurrentSelection(selection, animate: true)
    reader.visit { reader.canvas.go(to: selection) }
    findHost?.rootView = findBar(result: "\(resultIndex + 1) of \(results.count)")
  }

  func refresh() {
    let canvas = reader.canvas
    let count = reader.pdf.pageCount
    let countLabel = "of \(count)"
    let countChanged = total.stringValue != countLabel
    if countChanged {
      let digits = String(repeating: "8", count: max(3, String(count).count))
      let textWidth = (digits as NSString).size(withAttributes: [.font: pageField.font!]).width
      // The rounded bezel and field editor both inset the text.
      pageWidth.constant = ceil(textWidth) + 30
      total.stringValue = countLabel
    }
    let index = canvas.currentPage.map(reader.pdf.index(for:))
    if let index, (0..<count).contains(index) {
      let number = String(index + 1)
      if displayedPage != index || !editing {
        if pageField.stringValue != number { pageField.stringValue = number }
        if let editor = pageField.currentEditor(), editor.string != number {
          editor.string = number
          editor.selectAll(nil)
        }
      }
      displayedPage = index
    }
    let percent = Int((canvas.scaleFactor * 100).rounded())
    let label = reader.fitsPage ? "Fit Page · \(percent)%" : "\(percent)%"
    let zoomTitle = "\(label) ▾"
    if zoom.title != zoomTitle || countChanged {
      zoom.title = zoomTitle
      controls.measure()
    }
    zoom.setAccessibilityValue(label)
    for item in zoomMenu.items where !item.isSeparatorItem {
      let selected = item.action == #selector(Reader.fit) ? reader.fitsPage
        : !reader.fitsPage && abs(canvas.scaleFactor - CGFloat(item.tag) / 100) < 0.00001
      item.state = selected ? .on : .off
    }
    previousPageButton.isEnabled = index.map { $0 > 0 && $0 < count } ?? false
    nextPageButton.isEnabled = index.map { $0 >= 0 && $0 < count - 1 } ?? false
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let rect = controls.frame.insetBy(dx: -16, dy: -12).intersection(bounds)
    hoverArea = nil
    guard let window, !rect.isEmpty else {
      updateToolbarHover(inside: false)
      return
    }
    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    let inside = visibleRect.contains(point) && rect.contains(point)
    var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInActiveApp]
    if inside { options.insert(.assumeInside) }
    let area = NSTrackingArea(rect: rect, options: options, owner: self)
    addTrackingArea(area)
    hoverArea = area
    updateToolbarHover(inside: inside)
  }
  func updateToolbarHover(inside: Bool) {
    // Rebuilding an area can discard its exit event. Only a real change in
    // hover state should affect the current five-second deadline.
    guard hovered != inside else { return }
    hovered = inside
    if inside { reveal() } else { scheduleHide() }
  }
  override func mouseEntered(with event: NSEvent) {
    if event.trackingArea === hoverArea { updateToolbarHover(inside: true) }
  }
  override func mouseExited(with event: NSEvent) {
    if event.trackingArea === hoverArea { updateToolbarHover(inside: false) }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { reveal() } else { hideWork?.cancel() }
  }
  override func viewWillStartLiveResize() {
    super.viewWillStartLiveResize()
    reveal()
  }
  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    scheduleHide()
  }
  func reveal() {
    fadeGeneration += 1
    controls.isHidden = false
    controls.animator().alphaValue = 1
    scheduleHide()
  }
  private func scheduleHide() {
    hideWork?.cancel()
    guard !defaults.bool(forKey: "alwaysShowReadingToolbar"), !hovered, !editing, !menuOpen else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.inLiveResize, self.pageField.currentEditor() == nil, !self.hovered, !self.editing, !self.menuOpen else { return }
      let generation = self.fadeGeneration
      NSAnimationContext.runAnimationGroup { context in
        context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
        self.controls.animator().alphaValue = 0
      } completionHandler: { [weak self] in
        guard let self, self.fadeGeneration == generation else { return }
        self.controls.isHidden = true
      }
    }
    hideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }
  func focusPage() { reveal(); window?.makeFirstResponder(pageField); pageField.selectText(nil) }
  func controlTextDidBeginEditing(_ obj: Notification) { editing = true; reveal() }
  func controlTextDidEndEditing(_ obj: Notification) { editing = false; refresh(); scheduleHide() }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
    if command == #selector(NSResponder.insertNewline(_:)) {
      let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let n = Int(text), (1...reader.pdf.pageCount).contains(n), let page = reader.pdf.page(at: n - 1)
      else { NSSound.beep(); pageField.selectText(nil); return true }
      window?.makeFirstResponder(reader.canvas)
      reader.visit { reader.showPage(page) }
      refresh()
      return true
    }
    if command == #selector(NSResponder.cancelOperation(_:)) {
      window?.makeFirstResponder(reader.canvas)
      refresh()
      return true
    }
    return false
  }
  @objc private func chooseZoom() {
    menuOpen = true
    reveal()
    zoomMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: zoom.bounds.maxY), in: zoom)
    menuOpen = false
    scheduleHide()
  }
  @objc private func pickZoom(_ item: NSMenuItem) { reader.setZoom(CGFloat(item.tag) / 100) }
}
