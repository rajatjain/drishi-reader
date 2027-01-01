import SwiftUI
import DrishiAIUI

final class EPUBHostingController: NSHostingController<EPUBReadingView> {
  @objc func findText() { rootView.reader.showFind = true }
  @objc func toggleSidebar() { rootView.reader.sidebarHidden.toggle() }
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
  @AppStorage("epubPaginated") private var paginated = false
  @AppStorage("alwaysShowReadingToolbar") private var alwaysShow = false
  @ViewState private var controlsVisible = true
  @ViewState private var hovering = false
  @ViewState private var visibilityGeneration = 0

  var body: some View {
    WorkspaceSidebar(hidden: reader.sidebarHidden) {
      VStack(spacing: 0) {
        WorkspaceModePicker(labels: ["Contents", "Appearance"], label: "EPUB sidebar",
                            secondSelected: $reader.appearanceTab).padding(6)
        if reader.appearanceTab {
          appearance
        } else {
          EPUBChapterList(reader: reader)
        }
      }
    } detail: {
      AISidebarSplit(presented: reader.askingAI) {
        bookPane
      } sidebar: {
        ReaderAISidebar(chat: reader.chat) { reader.askingAI = false }
      }
      .onChange(of: reader.askingAI) {
        if reader.askingAI { reader.chat.refreshContext(checkSelection: true) }
      }
    }.frame(minWidth: 680, minHeight: 420)
  }

  private var bookPane: some View {
      VStack(spacing: 0) {
        if reader.showFind {
          DocumentFindBar(result: reader.matches, search: { reader.call("findText", $0) },
            step: { reader.call("stepMatch", $0) }, close: { reader.showFind = false })
            .onDisappear { reader.call("clearFind"); reader.matches = "" }
        }
        ZStack {
          GeometryReader { pane in
            let textInset = reader.fixedLayout ? 0 : marginInset(for: pane.size.width)
            let gutter = paginated ? min(48, pane.size.width * 0.045, reader.fixedLayout ? 16 : textInset) : 0
            let paperInset = paginated && !reader.fixedLayout ? min(36, pane.size.height * 0.05) : 0
            let paper = Color(nsColor: color(pageColor))
            let edge = RoundedRectangle(cornerRadius: paginated ? 3 : 0)
            EPUBCanvas(reader: reader, insets: NSEdgeInsets(top: paperInset, left: max(0, textInset - gutter),
                                                           bottom: paperInset, right: max(0, textInset - gutter)))
              .background(paper, in: edge)
              .clipShape(edge)
              .overlay {
                if paginated {
                  edge.strokeBorder(Color(nsColor: color(pageColor).blended(withFraction: 0.16,
                    of: scheme == .dark ? .white : .black) ?? color(pageColor)))
                    .allowsHitTesting(false)
                }
              }
              .shadow(color: .black.opacity(paginated ? 0.09 : 0), radius: 3, y: 1)
              .padding(.horizontal, gutter)
              .padding(.top, paginated ? 14 : 0)
              .padding(.bottom, paginated ? 54 : 0)
          }.background(Color(nsColor: color(pageColor).blended(withFraction: paginated ? 0.06 : 0,
            of: .black) ?? color(pageColor)))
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
            readingStatus.monospacedDigit()
            EPUBPageButton(reader: reader, forward: true).frame(width: ReaderToolbarSurface.buttonWidth, height: ReaderToolbarSurface.buttonHeight)
          }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
            .background(ReaderControlBackground(material: material))
            .opacity(controlsVisible || paginated ? 1 : 0)
            .accessibilityHidden(!controlsVisible && !paginated)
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
    .onChange(of: [font, String(size), alignment, palette, scheme == .dark ? "dark" : "light"], initial: true) {
      reader.settings = ["font": font, "size": size, "alignment": alignment,
                         "text": scheme == .dark ? "#edf1e9" : "#252924",
                         "background": pageColor]
      reader.call("setTheme", reader.settings)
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

  @ViewBuilder private var readingStatus: some View {
    if let position = reader.position {
      let chapter = (paginated ? reader.pageLabel : nil) ?? "Chapter \(position.chapter + 1)"
      let progress = [reader.locationLabel, position.percentageLabel].compactMap { $0 }.joined(separator: " · ")
      let status = "\(chapter) · \(progress)"
      ViewThatFits(in: .horizontal) {
        Text(status).fixedSize()
        VStack(spacing: 2) {
          Text(chapter)
          Text(progress)
        }.multilineTextAlignment(.center)
      }.accessibilityElement(children: .ignore).accessibilityLabel(status)
    } else {
      Text("Opening…")
    }
  }

  private func marginInset(for width: CGFloat) -> CGFloat {
    let fraction: CGFloat
    let maxColumnInEms: CGFloat
    switch margins {
    case "Narrow": (fraction, maxColumnInEms) = (0.05, 52)
    case "Wide": (fraction, maxColumnInEms) = (0.20, 33)
    default: (fraction, maxColumnInEms) = (0.125, 42)
    }
    // Ease all three presets together on compact panes, keeping them distinct.
    let compactScale = 0.45 + 0.55 * min(1, max(0, (width - 360) / 320))
    let inset = max(width * fraction * compactScale, (width - maxColumnInEms * CGFloat(size)) / 2)
    return inset.rounded()
  }

  private var pageColor: String {
    palettes[palette]?.surface[scheme == .dark ? 1 : 0] ?? (scheme == .dark ? "#20231f" : "#fffefa")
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
