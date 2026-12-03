import AppKit
import PDFKit

final class AnnotationPointer: NSView {
  var pointsDown = true { didSet { needsDisplay = true } }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) {
    let base = pointsDown ? bounds.maxY : bounds.minY
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 0.5, y: base))
    path.line(to: NSPoint(x: bounds.midX, y: pointsDown ? 0.5 : bounds.maxY - 0.5))
    path.line(to: NSPoint(x: bounds.maxX - 0.5, y: base))
    NSColor.windowBackgroundColor.setFill()
    path.fill()
    NSColor.separatorColor.setStroke()
    path.stroke()
  }
}

func markImage(_ type: PDFAnnotationSubtype, ink: NSColor) -> NSImage {
  let image = NSImage(size: NSSize(width: 30, height: 30), flipped: false) { bounds in
    let highlight = type == .highlight
    if highlight {
      ink.setFill()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 4, yRadius: 4).fill()
    }
    let letter: NSString = highlight ? "H" : (type == .underline ? "U" : "S")
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 22, weight: .medium),
      .foregroundColor: highlight ? contrastingInk(ink) : NSColor.labelColor,
    ]
    let size = letter.size(withAttributes: attributes)
    letter.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                withAttributes: attributes)
    if !highlight {
      ink.setFill()
      NSBezierPath(roundedRect: CGRect(x: 3, y: type == .underline ? 1 : 14, width: 24, height: 2.5),
                   xRadius: 2, yRadius: 2).fill()
    }
    return true
  }
  image.cacheMode = .never
  return image
}

private func contrastingInk(_ color: NSColor) -> NSColor {
  guard let c = color.usingColorSpace(.sRGB) else { return .labelColor }
  func linear(_ value: CGFloat) -> CGFloat {
    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
  }
  let luminance = 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
  return luminance > 0.18 ? .black : .white
}

final class MarkupButton: NSButton {
  private static let iconBox: CGFloat = 15
  private static let iconGap: CGFloat = 5
  private static let horizontalPadding: CGFloat = 7
  private let choose: (NSButton) -> Void
  private let selectedItem: Bool
  private var hoverArea: NSTrackingArea?
  private(set) var hovered = false { didSet { needsDisplay = true } }

  init(_ name: String, image: NSImage?, selected: Bool = false, width: CGFloat? = 40, height: CGFloat = 38,
       showsTitle: Bool = false,
       choose: @escaping (NSButton) -> Void) {
    self.choose = choose
    selectedItem = selected
    super.init(frame: .zero)
    self.image = image
    imagePosition = showsTitle ? .imageLeading : .imageOnly
    imageScaling = .scaleNone
    font = InterfaceFont.action
    title = showsTitle ? name : ""
    target = self
    action = #selector(performChoice)
    toolTip = showsTitle ? nil : name
    setAccessibilityLabel(name)
    setAccessibilityValue(selected ? "Selected" : "")
    if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
    setContentCompressionResistancePriority(.required, for: .horizontal)
    heightAnchor.constraint(equalToConstant: height).isActive = true
    isBordered = false
  }
  required init?(coder: NSCoder) { fatalError() }
  @objc private func performChoice() { choose(self) }
  private var labelText: NSAttributedString {
    NSAttributedString(string: title, attributes: [.font: InterfaceFont.action, .foregroundColor: NSColor.labelColor])
  }
  override var intrinsicContentSize: NSSize {
    var size = super.intrinsicContentSize
    if !title.isEmpty {
      size.width = ceil(labelText.size().width) + Self.iconBox + Self.iconGap + 2 * Self.horizontalPadding
    }
    return size
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    addTrackingArea(area)
    hoverArea = area
    hovered = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
  }
  override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); hovered = true }
  override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); hovered = false }

  override func draw(_ dirtyRect: NSRect) {
    if selectedItem || hovered || isHighlighted {
      let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
      let tint = selectedItem ? NSColor.controlAccentColor : .labelColor
      tint.withAlphaComponent(isHighlighted ? 0.20 : (hovered ? 0.10 : 0.12)).setFill()
      path.fill()
      tint.withAlphaComponent(selectedItem ? 0.65 : 0.20).setStroke()
      path.lineWidth = 1
      path.stroke()
    }
    if !title.isEmpty {
      let text = labelText
      let size = text.size()
      let start = bounds.midX - (Self.iconBox + Self.iconGap + ceil(size.width)) / 2
      if let image {
        let box = NSRect(x: start, y: bounds.midY - Self.iconBox / 2, width: Self.iconBox, height: Self.iconBox)
        image.draw(in: fitted(image.size, in: box), from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: nil)
      }
      text.draw(at: NSPoint(x: start + Self.iconBox + Self.iconGap, y: bounds.midY - size.height / 2))
      return
    }
    guard let image else { return }
    let rect = CGRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                      width: image.size.width, height: image.size.height)
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
  }

  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
  }
}

func swatchImage(preset: NSColor?, current: NSColor, selected: Bool, diameter: CGFloat = 22) -> NSImage {
  return NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
    guard let cg = NSGraphicsContext.current?.cgContext else { return false }
    cg.saveGState()
    cg.addEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))
    cg.clip()
    if let preset {
      preset.setFill()
      cg.fill(rect)
    } else {
      let colors = (0...6).map { NSColor(hue: CGFloat($0) / 6, saturation: 0.82, brightness: 1, alpha: 1).cgColor }
      if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                   colors: colors as CFArray, locations: nil) {
        cg.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.midY),
                              end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
      }
    }
    cg.restoreGState()
    let rim = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
    NSColor.labelColor.withAlphaComponent(0.18).setStroke()
    rim.stroke()
    if selected, let preset {
      let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .bold),
                                                        .foregroundColor: contrastingInk(preset)]
      let check: NSString = "✓"
      let size = check.size(withAttributes: attributes)
      check.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }
    if selected && preset == nil {
      let inner = NSBezierPath(ovalIn: rect.insetBy(dx: diameter * 0.24, dy: diameter * 0.24))
      current.setFill()
      inner.fill()
      NSColor.white.setStroke()
      inner.lineWidth = 2
      inner.stroke()
    }
    return true
  }
}
