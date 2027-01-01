import AppKit
import SwiftUI

/// AppKit owns window grouping, keyboard navigation and session order. The strip
/// supplies a fixed Home destination even for groups containing only documents.
@MainActor final class WorkspaceTabStrip: ObservableObject {
  weak var workspace: WorkspaceWindow?
  private weak var observedGroup: NSWindowTabGroup?
  private var membership: NSKeyValueObservation?

  init(workspace: WorkspaceWindow) { self.workspace = workspace }

  func makeTabsView() -> NSView {
    let host = NSHostingView(rootView: WorkspaceTabRow(strip: self))
    host.sizingOptions = []
    host.frame.size = NSSize(width: 240, height: 28)
    host.heightAnchor.constraint(equalToConstant: 28).isActive = true
    return host
  }

  func refresh() {
    guard let workspace else { return }
    for other in workspace.titlebarAccessoryViewControllers where other.layoutAttribute == .bottom && !other.isHidden {
      other.isHidden = true
    }
    if observedGroup !== workspace.tabGroup {
      observedGroup = workspace.tabGroup
      membership = observedGroup?.observe(\.windows) { [weak self] _, _ in
        DispatchQueue.main.async { self?.refresh() }
      }
    }
    objectWillChange.send()
  }

  var windows: [WorkspaceWindow] {
    guard let workspace else { return [] }
    return (workspace.tabbedWindows ?? [workspace]).compactMap { $0 as? WorkspaceWindow }
  }
}

private struct WorkspaceTabRow: View {
  @ObservedObject var strip: WorkspaceTabStrip
  @ObservedObject private var model = App.shared.model
  @Environment(\.colorScheme) private var colorScheme
  @ViewState private var hovered: ObjectIdentifier?
  var body: some View {
    let windows = strip.windows
    let home = windows.first { $0.libraryPage != nil }
    HStack(spacing: 5) {
      Button { App.shared.library(from: home ?? strip.workspace) } label: {
        Image(nsImage: DockArtwork.original ?? NSApp.applicationIconImage).resizable().scaledToFit()
          .frame(width: 24, height: 24).frame(width: 38, height: 24)
          .background(background(home != nil && home === strip.workspace), in: RoundedRectangle(cornerRadius: 6))
      }.accessibilityLabel("Home").help("Drishi Reader Home")
      GeometryReader { geometry in
        ScrollViewReader { scroll in
          ScrollView(.horizontal) {
            HStack(spacing: 5) {
              ForEach(windows.filter { $0 !== home }, id: \.self) { window in
                documentTab(window)
              }
              WindowDragArea().frame(minWidth: 4, maxWidth: .infinity, maxHeight: .infinity)
            }.frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
          }.scrollIndicators(.hidden)
            .onAppear { if let current = strip.workspace { scroll.scrollTo(ObjectIdentifier(current)) } }
        }
      }
    }.buttonStyle(.plain).font(.system(size: 12))
      .frame(maxWidth: .infinity).frame(height: 28)
  }

  private func documentTab(_ window: WorkspaceWindow) -> some View {
    let epub = window.representedURL?.isEPUB == true
    let library = window.libraryPage != nil
    let selected = window === strip.workspace
    let label = window.tab.title ?? window.title
    return Button { window.makeKeyAndOrderFront(nil) } label: {
      Text(label).fontWeight(selected ? .medium : .regular)
        .foregroundStyle(selected ? Color.primary : inactiveTitle)
        .lineLimit(1).truncationMode(.middle)
        .padding(.horizontal, 34)
        .frame(minWidth: 144, maxWidth: 210)
        .frame(height: 24)
        .overlay(alignment: .leading) {
          Image(systemName: library ? "house" : epub ? "book" : "doc.text")
            .foregroundStyle(library ? Color.blue : epub ? Color.green : Color.red)
            .saturation(selected ? 1 : 0.30)
            .opacity(selected ? 1 : 0.82)
            .frame(width: 26)
        }.overlay(alignment: .trailing) {
          if window.isDocumentEdited {
            Circle().fill(.blue).frame(width: 6, height: 6).padding(.trailing, 26)
          }
        }.contentShape(Rectangle())
    }.accessibilityLabel(label + (window.isDocumentEdited ? ", unsaved changes" : ""))
      .help(label)
      .overlay(alignment: .trailing) {
        Button { window.performClose(nil) } label: {
          Image(systemName: "xmark").font(.system(size: 9))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(width: 24, height: 24).contentShape(Rectangle())
        }.help("Close " + label).accessibilityLabel("Close " + label)
      }
      .background(background(selected), in: RoundedRectangle(cornerRadius: 6))
      .id(ObjectIdentifier(window))
  }

  private var inactiveTitle: Color {
    colorScheme == .dark ? Color(white: 0.75) : Color(.sRGB, white: 79 / 255, opacity: 1)
  }

  private func background(_ selected: Bool) -> Color {
    if colorScheme == .dark { return Color(white: selected ? 0.29 : 0.19) }
    return selected ? .white : Color(.sRGB, white: 232 / 255, opacity: 1)
  }
}

struct WorkspaceTabActions: View {
  @ObservedObject var strip: WorkspaceTabStrip
  @Environment(\.colorScheme) private var colorScheme
  @ViewState private var searchingLibrary = false
  var body: some View {
    HStack(spacing: 5) {
      Divider().frame(height: 18)
      if let reader = strip.workspace?.delegate as? Reader {
        HStack(spacing: 0) {
          control("camera", label: "Copy page as image") { reader.capturePage() }
          Menu {
            Button("Copy Page as Image", systemImage: "doc.on.doc") { reader.capturePage() }
            Button("Save Page as PNG…", systemImage: "square.and.arrow.down") { reader.capturePage(save: true) }
          } label: {
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
              .frame(width: 18, height: 28).contentShape(Rectangle())
          }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Screenshot options").accessibilityLabel("Screenshot options")
        }
        control("rectangle.dashed", label: reader.activeArea == nil ? "Select Area" : "Cancel Area Selection") {
          if reader.activeArea == nil { reader.startArea() }
          else { reader.endArea() }
        }.foregroundStyle(reader.activeArea != nil ? Color.accentColor : Color.primary)
        control("sparkles", label: "Ask AI") { reader.toggleAI() }
          .foregroundStyle(reader.aiHost == nil ? Color.primary : Color.accentColor)
      } else if let epub = strip.workspace?.epub {
        EPUBAskButton(reader: epub)
      }
      control(colorScheme == .dark ? "sun.max" : "moon",
              label: colorScheme == .dark ? "Switch to light mode" : "Switch to dark mode") {
        defaults.set(colorScheme == .dark ? "Light" : "Dark", forKey: "mode")
        App.shared.appearance()
      }
      control("magnifyingglass", label: strip.workspace?.libraryPage == nil ? "Find in document" : "Search library") {
        if strip.workspace?.libraryPage != nil { searchingLibrary.toggle() }
        else {
          (strip.workspace?.delegate as? Reader)?.findText()
          strip.workspace?.epub?.showFind = true
        }
      }.popover(isPresented: $searchingLibrary) {
        if let page = strip.workspace?.libraryPage { LibrarySearchField(page: page) }
      }
      control("sidebar.left", label: "Toggle sidebar") { strip.workspace?.toggleWorkspaceSidebar() }
      control("plus", label: "Add PDF or EPUB…") { App.shared.pickFiles(from: strip.workspace) }
    }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 8)
      .frame(height: 28).fixedSize(horizontal: true, vertical: false)
  }

  private func control(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).frame(width: 28, height: 28).contentShape(Rectangle())
    }.help(label).accessibilityLabel(label)
  }

}

private struct LibrarySearchField: View {
  @ObservedObject var page: LibraryPage
  @FocusState private var focused: Bool
  var body: some View {
    TextField("Search library", text: $page.search)
      .focused($focused).frame(width: 200).padding(10)
      .onAppear { focused = true }
  }
}

private struct WindowDragArea: NSViewRepresentable {
  final class DragView: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
  }
  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) {}
}

private struct EPUBAskButton: View {
  @ObservedObject var reader: EPUBReader

  var body: some View {
    Button { reader.askingAI.toggle() } label: {
      Image(systemName: "sparkles").frame(width: 28, height: 28).contentShape(Rectangle())
    }.help("Ask AI").accessibilityLabel("Ask AI")
      .foregroundStyle(reader.askingAI ? Color.accentColor : Color.primary)
  }
}
