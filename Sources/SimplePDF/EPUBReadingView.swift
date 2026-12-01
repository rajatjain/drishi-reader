import SwiftUI

final class EPUBHostingController: NSHostingController<EPUBReadingView> {
  @objc func findText() { rootView.reader.showFind = true }
  @objc func toggleSidebar() { rootView.reader.sidebarHidden.toggle() }
}

struct SidebarBackdrop: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let effect = NSVisualEffectView()
    effect.material = .sidebar
    effect.blendingMode = .behindWindow
    return effect
  }
  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// Place SwiftUI controls above the same glass or solid bezel used by PDF sidebar controls.
struct ReaderControlBackground: NSViewRepresentable {
  let material: String
  func makeNSView(context: Context) -> ReaderToolbarSurface {
    ReaderToolbarSurface(content: NSView(), fillsWidth: true)
  }
  func updateNSView(_ surface: ReaderToolbarSurface, context: Context) {
    surface.applyAppearance(material: material)
  }
}

struct EPUBReadingView: View {
  @ObservedObject var reader: EPUBReader
  @Environment(\.colorScheme) private var scheme
  @AppStorage("palette") private var palette = "system"
  @AppStorage("material") private var material = "Follow macOS"
  @AppStorage("epubFont") private var font = "publisher"
  @AppStorage("epubSize") private var size = 20
  @AppStorage("epubAlignment") private var alignment = "publisher"
  @AppStorage("epubMargins") private var margins = "Regular"
  @ViewState private var dragStartWidth: CGFloat?
  @AppStorage("epubPaginated") private var paginated = false
  @AppStorage("alwaysShowReadingToolbar") private var alwaysShow = false
  @ViewState private var controlsVisible = true
  @ViewState private var hovering = false
  @ViewState private var visibilityGeneration = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        if !reader.sidebarHidden {
          ZStack(alignment: .top) {
            if reader.appearanceTab {
              appearance
            } else {
              EPUBChapterList(reader: reader)
            }
            Picker("Sidebar", selection: $reader.appearanceTab) {
              Text("Contents").tag(false)
              Text("Appearance").tag(true)
            }.pickerStyle(.segmented).labelsHidden().font(Font(InterfaceFont.action))
              .padding(5).background(ReaderControlBackground(material: material)).padding(6)
          }.frame(width: reader.sidebarWidth)
            .background {
              SidebarBackdrop().overlay {
                if let colors = palettes[palette] {
                  Color(nsColor: color(colors.sidebar[scheme == .dark ? 1 : 0])).opacity(sidebarTintOpacity)
                }
              }
            }
          Divider()
            .overlay {
              Color.clear.frame(width: 9).contentShape(Rectangle())
                .onHover { inside in
                  if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                }
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                  .onChanged { drag in
                    let start = dragStartWidth ?? reader.sidebarWidth
                    dragStartWidth = start
                    reader.resizeSidebar(to: start + drag.translation.width)
                  }.onEnded { _ in dragStartWidth = nil })
            }
            .accessibilityElement().accessibilityLabel("Sidebar width")
            .accessibilityValue("\(Int(reader.sidebarWidth)) points")
            .accessibilityAdjustableAction { direction in
              reader.resizeSidebar(to: reader.sidebarWidth + (direction == .increment ? 8 : -8))
            }
            .zIndex(1)
        }
        VStack(spacing: 0) {
          if reader.showFind {
            DocumentFindBar(result: reader.matches, search: { reader.call("findText", $0) },
              step: { reader.call("stepMatch", $0) }, close: { reader.showFind = false })
              .onDisappear { reader.call("clearFind"); reader.matches = "" }
          }
          ZStack {
            EPUBCanvas(reader: reader)
              .padding(.horizontal, reader.fixedLayout ? 0 : marginInset)
              .background(Color(nsColor: color(pageColor)))
            if let error = reader.error {
              ContentUnavailableView("Couldn’t read EPUB", systemImage: "book.closed",
                                     description: Text(error)).background(.background)
            } else if reader.chapters.isEmpty {
              ProgressView("Opening EPUB…")
            }
          }.overlay(alignment: .bottom) {
            if !reader.chapters.isEmpty {
            HStack(spacing: 16) {
              EPUBPageButton(reader: reader, forward: false).frame(width: ReaderToolbarSurface.buttonWidth, height: ReaderToolbarSurface.buttonHeight)
              Text((paginated ? reader.pageLabel : nil) ?? reader.position?.label ?? "Opening…").monospacedDigit()
              EPUBPageButton(reader: reader, forward: true).frame(width: ReaderToolbarSurface.buttonWidth, height: ReaderToolbarSurface.buttonHeight)
            }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
              .background(ReaderControlBackground(material: material))
              .opacity(controlsVisible ? 1 : 0)
              .accessibilityHidden(!controlsVisible)
              .padding(12).contentShape(Rectangle())
              .onHover { inside in
                hovering = inside
                controlsVisible = true
                visibilityGeneration += 1
              }
              .task(id: visibilityGeneration) {
                guard !alwaysShow, !hovering else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                controlsVisible = false
              }
            }
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.frame(minWidth: 680, minHeight: 420)
    .onChange(of: [font, String(size), alignment, palette, scheme == .dark ? "dark" : "light"], initial: true) {
      reader.settings = ["font": font, "size": size, "alignment": alignment,
                         "text": scheme == .dark ? "#edf1e9" : "#252924",
                         "background": pageColor]
      reader.call("theme", reader.settings)
    }
    .onChange(of: alwaysShow) {
      controlsVisible = true
      visibilityGeneration += 1
    }
    .onChange(of: paginated, initial: true) { previous, paginated in
      if previous != paginated, let view = reader.webView { view.window?.makeFirstResponder(view) }
      reader.paginated = paginated
      reader.call("setFitPage", paginated)
    }
  }

  private var marginInset: CGFloat {
    switch margins {
    case "Narrow": return 0
    case "Wide": return 52
    default: return 20
    }
  }

  private var pageColor: String {
    palettes[palette]?.surface[scheme == .dark ? 1 : 0] ?? (scheme == .dark ? "#20231f" : "#fffefa")
  }

  private var sidebarTintOpacity: Double {
    if #available(macOS 26, *), material != "Regular" { return 0.32 }
    return 1
  }

  private var appearance: some View {
    Form {
      Section("Text") {
        Picker("Font", selection: $font) {
          Text("Publisher").tag("publisher")
          Text("System").tag("system")
          ForEach(["Georgia", "Palatino", "Charter"], id: \.self) { Text($0).tag($0) }
        }
        LabeledContent("Size") {
          Text("\(size)").monospacedDigit()
          Stepper("Text size", value: $size, in: 13...36).labelsHidden()
        }
      }.disabled(reader.fixedLayout)
      Section("Alignment") {
        EPUBIconPicker(selection: $alignment, label: "Text alignment", options: EPUBIconPicker.alignments).frame(height: 28)
        Button("Use publisher alignment") { alignment = "publisher" }
          .disabled(alignment == "publisher")
      }.disabled(reader.fixedLayout)
      Section("Margins") {
        EPUBIconPicker(selection: $margins, label: "Reading margins", options: EPUBIconPicker.margins)
          .frame(height: 28)
      }.disabled(reader.fixedLayout)
      Section("Layout") {
        Picker("Layout", selection: $paginated) {
          Text("Scroll").tag(false)
          Text("Paginate").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
      }
      Text("Appearance settings apply to all EPUBs.").font(.caption).foregroundStyle(.secondary)
      if reader.fixedLayout {
        Text("This book uses a fixed page layout.").font(.caption).foregroundStyle(.secondary)
      }
    }.formStyle(.grouped).scrollContentBackground(.hidden)
      .contentMargins(.top, 42, for: .scrollContent)
  }
}

private struct EPUBPageButton: NSViewRepresentable {
  @ObservedObject var reader: EPUBReader
  let forward: Bool

  func makeNSView(context: Context) -> NSButton {
    let label = forward ? "Next screen" : "Previous screen"
    let button = NSButton(image: NSImage(systemSymbolName: forward ? "chevron.right" : "chevron.left",
      accessibilityDescription: label)!, target: reader,
      action: forward ? #selector(EPUBReader.nextScreen) : #selector(EPUBReader.previousScreen))
    ReaderToolbarSurface.style(button)
    button.toolTip = label
    button.setAccessibilityLabel(label)
    return button
  }
  func updateNSView(_ button: NSButton, context: Context) {
    button.isEnabled = forward ? !reader.atEnd : !reader.atStart
  }
}

private struct EPUBIconPicker: NSViewRepresentable {
  struct Option {
    let value: String
    let title: String
    let image: NSImage
  }
  static let alignments = [
    ("left", "Align left", "text.alignleft"), ("center", "Center", "text.aligncenter"),
    ("right", "Align right", "text.alignright"), ("justify", "Justify", "text.justify")
  ].map { Option(value: $0.0, title: $0.1, image: NSImage(systemSymbolName: $0.2, accessibilityDescription: $0.1)!) }

  static let margins = [("Narrow", CGFloat(3)), ("Regular", CGFloat(5)), ("Wide", CGFloat(7))].map { title, inset in
    let image = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { bounds in
      NSColor.black.setStroke()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 2, yRadius: 2).stroke()
      let lines = NSBezierPath()
      for y: CGFloat in [5, 8, 11] {
        lines.move(to: NSPoint(x: inset, y: y))
        lines.line(to: NSPoint(x: bounds.width - inset, y: y))
      }
      lines.stroke()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = title + " margins"
    return Option(value: title, title: title + " margins", image: image)
  }

  @Binding var selection: String
  let label: String
  let options: [Option]
  final class Coordinator: NSObject {
    var picker: EPUBIconPicker
    init(_ picker: EPUBIconPicker) { self.picker = picker }
    @objc func select(_ sender: NSSegmentedControl) {
      let index = sender.selectedSegment
      if picker.options.indices.contains(index) { picker.selection = picker.options[index].value }
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeNSView(context: Context) -> NSSegmentedControl {
    let control = NSSegmentedControl(images: options.map(\.image), trackingMode: .selectOne,
      target: context.coordinator, action: #selector(Coordinator.select(_:)))
    control.segmentDistribution = .fillEqually
    control.setAccessibilityLabel(label)
    for (index, option) in options.enumerated() { control.setToolTip(option.title, forSegment: index) }
    return control
  }
  func updateNSView(_ control: NSSegmentedControl, context: Context) {
    context.coordinator.picker = self
    control.selectedSegment = options.firstIndex { $0.value == selection } ?? -1
    control.isEnabled = context.environment.isEnabled
  }
}

// Share the PDF bookmark row’s inset selection, accent edge, and typography.
private struct EPUBChapterList: NSViewRepresentable {
  @ObservedObject var reader: EPUBReader
  final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    let reader: EPUBReader
    var titles: [String] = []
    var updating = false
    init(_ reader: EPUBReader) { self.reader = reader }
    func numberOfRows(in tableView: NSTableView) -> Int { titles.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { BookmarkRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      let title = NSTextField(labelWithString: titles[row])
      title.lineBreakMode = .byTruncatingTail
      title.font = InterfaceFont.body
      title.toolTip = titles[row]
      return title
    }
    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
      (rowView as? BookmarkRow)?.bookmarkTitle = rowView.view(atColumn: 0) as? NSTextField
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
      guard !updating, let table = notification.object as? NSTableView,
            titles.indices.contains(table.selectedRow) else { return }
      reader.call("goChapter", table.selectedRow)
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator(reader) }
  func makeNSView(context: Context) -> NSScrollView {
    let table = NSTableView()
    table.headerView = nil
    table.backgroundColor = .clear
    table.style = .plain
    table.rowHeight = 26
    table.delegate = context.coordinator
    table.dataSource = context.coordinator
    table.addTableColumn(NSTableColumn(identifier: .init("chapter")))
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    table.setAccessibilityLabel("Contents")
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 42, left: 0, bottom: 0, right: 0)
    scroll.documentView = table
    return scroll
  }
  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let table = scroll.documentView as? NSTableView else { return }
    let coordinator = context.coordinator
    coordinator.updating = true
    defer { coordinator.updating = false }
    if coordinator.titles != reader.chapters {
      coordinator.titles = reader.chapters
      table.reloadData()
    }
    if let row = reader.position?.chapter, coordinator.titles.indices.contains(row), table.selectedRow != row {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      table.scrollRowToVisible(row)
    }
  }
}
