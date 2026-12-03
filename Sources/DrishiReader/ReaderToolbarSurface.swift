import AppKit

/// A single floating surface, shared by the reader's page controls and annotation tools.
class ReaderToolbarSurface: NSView {
  static let spacing: CGFloat = 4
  static let buttonWidth: CGFloat = 30
  static let buttonHeight: CGFloat = 28

  let content: NSView
  private let inset: CGFloat
  private let fillsWidth: Bool
  private var background: NSView?
  private var glassEnabled: Bool?
  private var measuredSize = NSSize.zero

  init(content: NSView, inset: CGFloat = 4, fillsWidth: Bool = false) {
    self.content = content
    self.inset = inset
    self.fillsWidth = fillsWidth
    super.init(frame: .zero)
    applyAppearance()
    measure()
  }
  required init?(coder: NSCoder) { fatalError() }

  func makeGlassContentView() -> NSView { NSView() }

  func applyAppearance(material: String? = defaults.string(forKey: "material")) {
    let glass: Bool
    if #available(macOS 26, *) { glass = material != "Regular" } else { glass = false }
    guard glassEnabled != glass else { return }
    glassEnabled = glass
    let container = glass ? makeGlassContentView() : NSView()
    let surface: NSView
    if glass, #available(macOS 26, *) {
      let effect = NSGlassEffectView()
      effect.style = .regular
      effect.cornerRadius = 14
      effect.contentView = container
      surface = effect
    } else {
      surface = container
    }
    content.removeFromSuperview()
    background?.removeFromSuperview()
    background = surface
    surface.frame = bounds
    surface.autoresizingMask = [.width, .height]
    addSubview(surface)
    // Keep native search and segmented controls above the glass. Compositing
    // their own vibrant bezels inside glass reduces their contrast in dark mode.
    content.translatesAutoresizingMaskIntoConstraints = false
    if fillsWidth {
      addSubview(content, positioned: .above, relativeTo: surface)
      NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
        content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
        content.topAnchor.constraint(equalTo: topAnchor, constant: inset),
        content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
      ])
    } else {
      container.addSubview(content)
      NSLayoutConstraint.activate([
        content.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      ])
    }
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard glassEnabled == false else { return }
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
    NSColor.windowBackgroundColor.withAlphaComponent(1).setFill()
    path.fill()
    NSColor.separatorColor.setStroke()
    path.lineWidth = 1
    path.stroke()
  }

  override var intrinsicContentSize: NSSize { fillsWidth ? super.intrinsicContentSize : measuredSize }
  func measure() {
    guard !fillsWidth else { return }
    let fit = content.fittingSize
    let size = NSSize(width: ceil(fit.width + inset * 2), height: ceil(fit.height + inset * 2))
    if size != measuredSize {
      measuredSize = size
      invalidateIntrinsicContentSize()
    }
  }

  static func style(_ button: NSButton, fixedWidth: Bool = true) {
    button.bezelStyle = .accessoryBarAction
    button.isBordered = true
    button.showsBorderOnlyWhileMouseInside = true
    button.heightAnchor.constraint(equalToConstant: buttonHeight).isActive = true
    if fixedWidth { button.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true }
  }
}

/// Claim the pointer above PDFKit's overlapping text and link tracking areas.
final class AnnotationToolbarSurface: ReaderToolbarSurface {
  // PDF glyphs immediately behind these controls need stronger occlusion than window chrome.
  private final class Backdrop: NSView {
    override func draw(_ dirtyRect: NSRect) {
      NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 13, yRadius: 13).fill()
    }
  }
  override func makeGlassContentView() -> NSView { Backdrop() }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(visibleRect, cursor: .arrow)
  }

}
