import AppKit

/// Shows the outgoing snapshot above the incoming live WebKit page. The fold
/// travels across the full sheet and the view never takes focus or clicks.
final class EPUBPageTurnView: NSView {
  private let image: NSImage
  private let contentFrame: NSRect
  private let paper: NSColor
  private let left: Bool
  var progress: CGFloat = 0 { didSet { needsDisplay = true } }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  init(frame: NSRect, image: NSImage, contentFrame: NSRect, paper: NSColor, left: Bool) {
    self.image = image
    self.contentFrame = contentFrame
    self.paper = paper
    self.left = left
    super.init(frame: frame)
    wantsLayer = true
    identifier = .init("EPUBPageTurn")
  }

  required init?(coder: NSCoder) { nil }

  override func draw(_ dirtyRect: NSRect) {
    guard progress > 0, let context = NSGraphicsContext.current?.cgContext else {
      drawOutgoing()
      return
    }
    let width = bounds.width
    let height = bounds.height
    let swell = sin(.pi * progress)
    let fold = min(104, width * 0.15) * swell
    let tilt = min(52, height * 0.12) * swell
    let bow = fold * 0.25
    let overhang = min(34, width * 0.07)
    let edge = width + overhang - (width + overhang * 2) * progress

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: left ? x : width - x, y: y)
    }

    let crease = CGMutablePath()
    crease.move(to: point(edge, 0))
    crease.addCurve(to: point(edge - tilt, height),
                    control1: point(edge + bow, height * 0.34),
                    control2: point(edge + bow * 0.3, height * 0.76))

    let outgoing = CGMutablePath()
    outgoing.addPath(crease)
    outgoing.addLine(to: point(0, height))
    outgoing.addLine(to: point(0, 0))
    outgoing.closeSubpath()
    context.saveGState()
    context.addPath(outgoing)
    context.clip()
    drawOutgoing()
    context.restoreGState()

    let shadow = CGMutablePath()
    shadow.addPath(crease)
    shadow.addLine(to: point(width + overhang, height))
    shadow.addLine(to: point(width + overhang, 0))
    shadow.closeSubpath()
    gradient(in: context, clippedTo: shadow, colors: [.black.withAlphaComponent(0.21), .clear],
             from: point(edge - tilt, 0), to: point(edge + 52, 0))

    guard fold > 0.5 else { return }
    let back = CGMutablePath()
    back.addPath(crease)
    back.addLine(to: point(edge - tilt - fold, height))
    back.addCurve(to: point(edge - fold * 0.75, 0),
                  control1: point(edge - fold * 0.5, height * 0.75),
                  control2: point(edge - fold * 0.56, height * 0.3))
    back.closeSubpath()
    let shadedPaper = paper.blended(withFraction: 0.16, of: .black) ?? paper
    let litPaper = paper.blended(withFraction: 0.15, of: .white) ?? paper
    gradient(in: context, clippedTo: back, colors: [shadedPaper, litPaper, shadedPaper],
             from: point(edge - tilt - fold, 0), to: point(edge, height * 0.16))
  }

  private func drawOutgoing() {
    paper.setFill()
    NSBezierPath(rect: bounds).fill()
    image.draw(in: contentFrame, from: .zero, operation: .sourceOver, fraction: 1,
               respectFlipped: true, hints: nil)
  }

  private func gradient(in context: CGContext, clippedTo path: CGPath, colors: [NSColor],
                        from start: CGPoint, to end: CGPoint) {
    guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                    colors: colors.map(\.cgColor) as CFArray, locations: nil) else { return }
    context.saveGState()
    context.addPath(path)
    context.clip()
    context.drawLinearGradient(gradient, start: start, end: end,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
  }
}
