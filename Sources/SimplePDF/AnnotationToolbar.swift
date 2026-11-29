import AppKit
import PDFKit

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
  private let choose: (NSButton) -> Void
  private let selectedItem: Bool
  private var hoverArea: NSTrackingArea?
  private(set) var hovered = false { didSet { needsDisplay = true } }

  init(_ name: String, image: NSImage?, selected: Bool = false, width: CGFloat = 40, height: CGFloat = 38,
       choose: @escaping (NSButton) -> Void) {
    self.choose = choose
    selectedItem = selected
    super.init(frame: .zero)
    self.image = image
    imagePosition = .imageOnly
    imageScaling = .scaleNone
    title = ""
    target = self
    action = #selector(performChoice)
    toolTip = name
    setAccessibilityLabel(name)
    setAccessibilityValue(selected ? "Selected" : "")
    widthAnchor.constraint(equalToConstant: width).isActive = true
    heightAnchor.constraint(equalToConstant: height).isActive = true
    isBordered = false
  }
  required init?(coder: NSCoder) { fatalError() }
  @objc private func performChoice() { choose(self) }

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
      tint.withAlphaComponent(isHighlighted ? 0.32 : (hovered ? 0.22 : 0.12)).setFill()
      path.fill()
      tint.withAlphaComponent(selectedItem ? 0.75 : 0.38).setStroke()
      path.lineWidth = 1
      path.stroke()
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

func swatchImage(preset: NSColor?, current: NSColor, selected: Bool) -> NSImage {
  let diameter: CGFloat = 22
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
