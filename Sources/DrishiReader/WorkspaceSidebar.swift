import SwiftUI

private final class SidebarBackground: NSVisualEffectView {
  private var paletteName = defaults.string(forKey: "palette") ?? "system"
  private var materialName = defaults.string(forKey: "material") ?? "Follow macOS"

  func applyAppearance(palette: String, material: String) {
    guard paletteName != palette || materialName != material else { return }
    paletteName = palette
    materialName = material
    needsDisplay = true
  }

  init(content: NSView) {
    super.init(frame: .zero)
    material = .sidebar
    blendingMode = .behindWindow
    content.frame = bounds
    content.autoresizingMask = [.width, .height]
    addSubview(content)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let palette = palettes[paletteName]
    if #available(macOS 26, *), materialName != "Regular" {
      guard let palette else { return }
      color(palette.sidebar[dark ? 1 : 0]).withAlphaComponent(0.32).setFill()
    } else {
      (palette.map { color($0.sidebar[dark ? 1 : 0]) } ?? .windowBackgroundColor).setFill()
    }
    dirtyRect.fill()
  }
}

/// All workspace windows use one divider preference. Only an explicit resize saves it.
final class WorkspaceSplitView: NSSplitView, NSSplitViewDelegate {
  static let widthKey = "workspaceSidebarWidth"
  private static let widthChanged = Notification.Name("WorkspaceSidebarWidthChanged")
  private static let widths: ClosedRange<CGFloat> = 180...340
  static var preferredWidth: CGFloat {
    for key in [widthKey, "epubSidebarWidth"] {
      if let width = defaults.object(forKey: key) as? Double, widths.contains(width) { return width }
    }
    return 216
  }

  static func migrateLegacyWidth(from tabs: [ReadingSession.Tab]) {
    guard defaults.object(forKey: widthKey) == nil, defaults.object(forKey: "epubSidebarWidth") == nil,
          let width = tabs.compactMap(\.sidebarWidth).first(where: widths.contains) else { return }
    defaults.set(width, forKey: widthKey)
  }

  let sidebarContent: NSView

  init(sidebar: NSView, detail: NSView) {
    sidebarContent = sidebar
    super.init(frame: .zero)
    isVertical = true
    dividerStyle = .thin
    delegate = self
    addArrangedSubview(SidebarBackground(content: sidebar))
    addArrangedSubview(detail)
    NotificationCenter.default.addObserver(self, selector: #selector(applyWidth),
      name: Self.widthChanged, object: nil)
  }
  required init?(coder: NSCoder) { fatalError() }

  func applyAppearance(palette: String, material: String) {
    (arrangedSubviews[0] as? SidebarBackground)?.applyAppearance(palette: palette, material: material)
  }

  var sidebarHidden: Bool {
    get { arrangedSubviews[0].isHidden }
    set {
      guard sidebarHidden != newValue else { return }
      arrangedSubviews[0].isHidden = newValue
      applyWidth()
    }
  }

  func resizeSidebar(to width: CGFloat) {
    let value = min(max(width.rounded(), Self.widths.lowerBound), Self.widths.upperBound)
    defaults.set(value, forKey: Self.widthKey)
    NotificationCenter.default.post(name: Self.widthChanged, object: nil)
  }

  override func mouseDown(with event: NSEvent) {
    let before = arrangedSubviews[0].frame.width
    super.mouseDown(with: event)
    let after = arrangedSubviews[0].frame.width
    if !sidebarHidden, after != before { resizeSidebar(to: after) }
  }

  func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                 ofSubviewAt dividerIndex: Int) -> CGFloat { Self.widths.lowerBound }
  func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                 ofSubviewAt dividerIndex: Int) -> CGFloat { min(Self.widths.upperBound, proposedMaximumPosition) }

  func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) { applyWidth() }

  @objc private func applyWidth() {
    guard arrangedSubviews.count == 2 else { return }
    let width = min(Self.preferredWidth, max(0, bounds.width - dividerThickness))
    let detailStart = sidebarHidden ? 0 : width + dividerThickness
    arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
    arrangedSubviews[1].frame = NSRect(x: detailStart, y: 0, width: max(0, bounds.width - detailStart),
                                        height: bounds.height)
  }
}

/// Bridge the same native split view used by PDFKit without remounting document content on resize.
struct WorkspaceSidebar<SidebarContent: View, Detail: View>: NSViewRepresentable {
  let hidden: Bool
  @AppStorage("palette") var palette = "system"
  @AppStorage("material") var material = "Follow macOS"
  @ViewBuilder var sidebar: () -> SidebarContent
  @ViewBuilder var detail: () -> Detail

  func makeNSView(context: Context) -> WorkspaceSplitView {
    let side = NSHostingView(rootView: sidebar())
    let main = NSHostingView(rootView: detail())
    side.sizingOptions = []
    main.sizingOptions = []
    return WorkspaceSplitView(sidebar: side, detail: main)
  }

  func updateNSView(_ split: WorkspaceSplitView, context: Context) {
    (split.sidebarContent as? NSHostingView<SidebarContent>)?.rootView = sidebar()
    (split.arrangedSubviews[1] as? NSHostingView<Detail>)?.rootView = detail()
    split.applyAppearance(palette: palette, material: material)
    split.sidebarHidden = hidden
  }
}

/// The same native segments, typography, spacing and material on every screen.
final class WorkspaceModeControl: ReaderToolbarSurface {
  let segments: NSSegmentedControl
  init(_ labels: [String], label: String, accessory: NSView? = nil) {
    segments = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
    segments.setAccessibilityLabel(label)
    segments.font = InterfaceFont.action
    segments.segmentDistribution = .fillEqually
    segments.segmentStyle = .rounded
    let stack = NSStackView(views: [segments] + (accessory.map { [$0] } ?? []))
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 5
    super.init(content: stack, inset: 5, fillsWidth: true)
    for view in stack.arrangedSubviews {
      view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
  }
  required init?(coder: NSCoder) { fatalError() }
}

struct WorkspaceModePicker: NSViewRepresentable {
  let labels: [String]
  let label: String
  @Binding var secondSelected: Bool
  @AppStorage("material") private var material = "Follow macOS"

  init(labels: [String], label: String, secondSelected: Binding<Bool>) {
    self.labels = labels
    self.label = label
    _secondSelected = secondSelected
  }

  final class Coordinator: NSObject {
    var selection: Binding<Bool>
    init(_ selection: Binding<Bool>) { self.selection = selection }
    @objc func select(_ sender: NSSegmentedControl) { selection.wrappedValue = sender.selectedSegment == 1 }
  }
  func makeCoordinator() -> Coordinator { Coordinator($secondSelected) }
  func makeNSView(context: Context) -> WorkspaceModeControl {
    let view = WorkspaceModeControl(labels, label: label)
    view.segments.target = context.coordinator
    view.segments.action = #selector(Coordinator.select(_:))
    return view
  }
  func updateNSView(_ view: WorkspaceModeControl, context: Context) {
    context.coordinator.selection = $secondSelected
    view.segments.selectedSegment = secondSelected ? 1 : 0
    view.applyAppearance(material: material)
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: WorkspaceModeControl, context: Context) -> CGSize? {
    let size = nsView.fittingSize
    return CGSize(width: proposal.width ?? size.width, height: size.height)
  }
}
