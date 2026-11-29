import AppKit

/// A single floating surface, shared by the reader's page controls and annotation tools.
class ReaderToolbarSurface: NSView {
  static let spacing: CGFloat = 4
  static let buttonWidth: CGFloat = 30
  static let buttonHeight: CGFloat = 28

  let content: NSView
  private let inset: CGFloat
  private var background: NSView?
  private var glassEnabled: Bool?
  private var measuredSize = NSSize.zero

  init(content: NSView, inset: CGFloat = 4) {
    self.content = content
    self.inset = inset
    super.init(frame: .zero)
    applyAppearance()
    measure()
  }
  required init?(coder: NSCoder) { fatalError() }

  func applyAppearance(material: String? = defaults.string(forKey: "material")) {
    let glass: Bool
    if #available(macOS 26, *) { glass = material != "Regular" } else { glass = false }
    guard glassEnabled != glass else { return }
    glassEnabled = glass
    let container = NSView()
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
    container.addSubview(content)
    content.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      content.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
    ])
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

  override var intrinsicContentSize: NSSize { measuredSize }
  func measure() {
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
  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(visibleRect, cursor: .arrow)
  }

}
