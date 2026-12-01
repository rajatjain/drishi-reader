import AppKit
import PDFKit

/// The selected paper and its caption carry the selection, leaving the gutter clear for drops.
final class ThumbnailRow: NSTableRowView {
  override func drawSelection(in dirtyRect: NSRect) {}
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
  override var isSelected: Bool {
    didSet {
      if numberOfColumns > 0 { (view(atColumn: 0) as? ThumbnailCell)?.setCurrent(isSelected) }
    }
  }
}

final class BookmarkRow: NSTableRowView {
  weak var bookmarkTitle: NSTextField? {
    didSet { updateTitleFont() }
  }
  override var isSelected: Bool { didSet { updateTitleFont() } }
  private func updateTitleFont() { bookmarkTitle?.font = isSelected ? InterfaceFont.action : InterfaceFont.body }
  var guideX: CGFloat?
  var startsGroup = false
  override func drawBackground(in dirtyRect: NSRect) {
    super.drawBackground(in: dirtyRect)
    NSColor.separatorColor.setFill()
    if let guideX { NSRect(x: guideX, y: 0, width: 1, height: bounds.height).fill() }
    if startsGroup {
      NSRect(x: 10, y: isFlipped ? bounds.minY : bounds.maxY - 1,
             width: max(0, bounds.width - 20), height: 1).fill()
    }
  }

  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
  override func drawSelection(in dirtyRect: NSRect) {
    NSColor.controlAccentColor.withAlphaComponent(0.17).setFill()
    let rect = bounds.insetBy(dx: 4, dy: 1)
    NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
    NSColor.controlAccentColor.setFill()
    let edge = NSRect(x: rect.minX, y: rect.minY + 4, width: 2, height: max(0, rect.height - 8))
    NSBezierPath(roundedRect: edge, xRadius: 1, yRadius: 1).fill()
  }
}

final class ThumbnailCell: NSView {
  let paper: NSImageView
  let caption: NSTextField
  private let border = NSView()

  init(image: NSImage?, pageNumber: Int, inverted: Bool, current: Bool) {
    paper = NSImageView()
    paper.image = image
    caption = NSTextField(labelWithString: String(pageNumber))
    super.init(frame: .zero)
    paper.imageScaling = .scaleProportionallyUpOrDown
    paper.wantsLayer = true
    if inverted { paper.contentFilters = [CIFilter(name: "CIColorInvert")].compactMap { $0 } }
    border.wantsLayer = true
    border.layer?.cornerRadius = 2
    addSubview(paper)
    addSubview(border)
    addSubview(caption)
    caption.alignment = .center
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel("Page \(pageNumber)")
    setCurrent(current)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let box = NSRect(x: 12, y: 26, width: max(1, bounds.width - 24), height: max(1, bounds.height - 38))
    border.isHidden = paper.image == nil
    if let image = paper.image { paper.frame = fitted(image.size, in: box).integral }
    border.frame = paper.frame.insetBy(dx: -1, dy: -1)
    caption.frame = NSRect(x: 0, y: 5, width: bounds.width, height: 16)
  }
  func setImage(_ image: NSImage) { paper.image = image; needsLayout = true }
  func setCurrent(_ current: Bool) {
    border.layer?.borderWidth = current ? 2 : 0.5
    border.layer?.borderColor = (current ? NSColor.controlAccentColor : .separatorColor).cgColor
    caption.textColor = current ? .controlAccentColor : .secondaryLabelColor
    caption.font = .monospacedDigitSystemFont(ofSize: 12, weight: current ? .semibold : .regular)
    setAccessibilitySelected(current)
  }
}

private final class SidebarPane: NSVisualEffectView {
  let scroll = NSScrollView()
  weak var header: NSView?
  weak var footer: NSView?

  override func layout() {
    super.layout()
    guard let header else { return }
    let top = max(0, scroll.frame.maxY - header.frame.minY + 5)
    let bottom = footer.flatMap { $0.isHidden ? nil : $0.frame.maxY - scroll.frame.minY + 5 } ?? 0
    let old = scroll.contentInsets
    if old.top != top || old.bottom != bottom {
      scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }
  }
}

extension Sidebar {
  func pane(switcher: NSSegmentedControl, toggle: NSButton) -> NSView {
    let pane = SidebarPane()
    pane.material = .sidebar
    pane.blendingMode = .behindWindow
    let scroll = pane.scroll
    scroll.automaticallyAdjustsContentInsets = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.documentView = self
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(scheduleThumbnails), name: NSView.boundsDidChangeNotification, object: scroll.contentView)

    searchField.font = InterfaceFont.body
    searchField.placeholderString = "Search Bookmarks"
    searchField.setAccessibilityLabel("Search bookmarks")
    searchField.delegate = self
    emptyMessage.textColor = .secondaryLabelColor
    emptyMessage.alignment = .center
    emptyMessage.font = InterfaceFont.secondary
    addButton.target = self
    addButton.action = #selector(addBookmark)
    addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
    addButton.imagePosition = .imageLeading
    addButton.bezelStyle = .accessoryBarAction
    addButton.isBordered = false

    switcher.font = InterfaceFont.action
    switcher.segmentDistribution = .fillEqually
    let modes = NSStackView(views: [toggle, switcher])
    modes.spacing = 4
    switcher.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let header = NSStackView(views: [modes, searchField])
    header.orientation = .vertical
    header.alignment = .centerX
    header.spacing = 5
    let surface = ReaderToolbarSurface(content: header, inset: 5, fillsWidth: true)
    headerSurface = surface
    searchField.isHidden = !bookmarks
    emptyMessage.isHidden = true
    pageLabel.font = InterfaceFont.secondaryDigits
    pageLabel.textColor = .secondaryLabelColor
    pageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    addButton.controlSize = .small
    addButton.font = InterfaceFont.secondary
    addButton.lineBreakMode = .byTruncatingTail
    addButton.toolTip = "Add Bookmark…"
    let actions = NSStackView(views: [addButton, NSView(), pageLabel])
    actions.spacing = 3
    let footer = ReaderToolbarSurface(content: actions, inset: 6, fillsWidth: true)
    footer.isHidden = !bookmarks
    footerSurface = footer
    pane.header = surface
    pane.footer = footer
    for view in [scroll, emptyMessage, surface, footer] {
      view.translatesAutoresizingMaskIntoConstraints = false
      pane.addSubview(view)
    }
    NSLayoutConstraint.activate([
      pane.widthAnchor.constraint(greaterThanOrEqualToConstant: 170),
      scroll.topAnchor.constraint(equalTo: pane.safeAreaLayoutGuide.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
      surface.topAnchor.constraint(equalTo: pane.safeAreaLayoutGuide.topAnchor, constant: 6),
      surface.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 6),
      surface.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -6),
      modes.widthAnchor.constraint(equalTo: header.widthAnchor),
      searchField.widthAnchor.constraint(equalTo: header.widthAnchor),
      emptyMessage.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
      emptyMessage.centerYAnchor.constraint(equalTo: pane.centerYAnchor),
      footer.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
      footer.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
      footer.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -6)
    ])
    return pane
  }
}
