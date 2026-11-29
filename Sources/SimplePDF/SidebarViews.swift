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
    NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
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

extension Sidebar {
  func pane(switcher: NSSegmentedControl, toggle: NSButton) -> NSView {
    let pane = NSView()
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.documentView = self
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(scheduleThumbnails), name: NSView.boundsDidChangeNotification, object: scroll.contentView)

    searchField.placeholderString = "Search Bookmarks"
    searchField.setAccessibilityLabel("Search bookmarks")
    searchField.delegate = self
    emptyMessage.textColor = .secondaryLabelColor
    emptyMessage.alignment = .center
    emptyMessage.font = .systemFont(ofSize: 12)
    addButton.target = self
    addButton.action = #selector(addBookmark)
    addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
    addButton.imagePosition = .imageLeading
    addButton.bezelStyle = .accessoryBarAction
    addButton.isBordered = false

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
    addButton.isHidden = !bookmarks
    let footer = NSStackView()
    footer.addView(addButton, in: .leading)
    footer.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 0)
    let column = NSStackView(views: [surface, emptyMessage, scroll, footer])
    column.orientation = .vertical
    column.alignment = .centerX
    column.spacing = 0
    column.translatesAutoresizingMaskIntoConstraints = false
    pane.addSubview(column)
    NSLayoutConstraint.activate([
      pane.widthAnchor.constraint(greaterThanOrEqualToConstant: 170),
      column.topAnchor.constraint(equalTo: pane.safeAreaLayoutGuide.topAnchor, constant: 6),
      column.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
      column.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
      column.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
      surface.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -12),
      modes.widthAnchor.constraint(equalTo: header.widthAnchor),
      searchField.widthAnchor.constraint(equalTo: header.widthAnchor),
      scroll.widthAnchor.constraint(equalTo: column.widthAnchor),
      footer.widthAnchor.constraint(equalTo: column.widthAnchor),
      addButton.heightAnchor.constraint(equalToConstant: 33),
    ])
    column.setCustomSpacing(6, after: surface)
    return pane
  }
}
