import SwiftUI

final class EPUBHostingController: NSHostingController<EPUBReadingView> {
  @objc func findText() { rootView.reader.showFind = true }
  @objc func toggleSidebar() { rootView.reader.sidebarHidden.toggle() }
}

struct EPUBReadingView: View {
  @ObservedObject var reader: EPUBReader
  @Environment(\.colorScheme) private var scheme
  @AppStorage("palette") private var palette = "system"
  @AppStorage("epubFont") private var font = "publisher"
  @AppStorage("epubSize") private var size = 20
  @AppStorage("epubAlignment") private var alignment = "publisher"
  @AppStorage("epubPaginated") private var paginated = false
  @ViewState private var query = ""
  @FocusState private var searchFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button { reader.sidebarHidden.toggle() } label: { Image(systemName: "sidebar.left") }
          .help("Toggle sidebar").accessibilityLabel("Toggle sidebar")
        Spacer()
        Button { reader.showFind.toggle() } label: { Image(systemName: "magnifyingglass") }
          .help("Find in book (⌘F)").accessibilityLabel("Find in book")
        Button("Aa") { reader.sidebarHidden = false; reader.appearanceTab = true }
          .help("Reading appearance").accessibilityLabel("Reading appearance")
      }.padding(.horizontal, 12).padding(.vertical, 5)
      Divider()
      HStack(spacing: 0) {
        if !reader.sidebarHidden {
          VStack(alignment: .leading, spacing: 12) {
            Picker("Sidebar", selection: $reader.appearanceTab) {
              Text("Contents").tag(false)
              Text("Appearance").tag(true)
            }.pickerStyle(.segmented).labelsHidden().padding([.top, .horizontal], 10)
            if reader.appearanceTab {
              appearance.padding(.horizontal, 12)
              Spacer()
            } else {
              ScrollViewReader { proxy in
                List(selection: Binding<Int?>(get: { reader.position?.chapter }, set: { index in
                  if let index { reader.call("goChapter", index) }
                })) {
                  ForEach(reader.chapters.indices, id: \.self) { i in
                    Text(reader.chapters[i]).tag(i)
                  }
                }.listStyle(.sidebar)
                .onChange(of: reader.position?.chapter, initial: true) { _, i in
                  if let i { proxy.scrollTo(i) }
                }
              }
            }
          }.frame(width: 238)
            .background(palettes[palette].map { Color(nsColor: color($0.sidebar[scheme == .dark ? 1 : 0])) } ?? Color(nsColor: .windowBackgroundColor))
          Divider()
        }
        VStack(spacing: 0) {
          if reader.showFind {
            HStack {
              TextField("Find in book", text: $query).focused($searchFocused)
                .onSubmit { reader.call("findText", query) }
              Text(reader.matches).foregroundStyle(.secondary)
              Button("Previous") { reader.call("stepMatch", -1) }
              Button("Next") { reader.call("stepMatch", 1) }
              Button("Done") { reader.showFind = false }
            }.padding(8).onAppear { searchFocused = true }
            .onDisappear { reader.call("clearFind"); reader.matches = "" }
          }
          ZStack {
            EPUBCanvas(reader: reader)
            if let error = reader.error {
              ContentUnavailableView("Couldn’t read EPUB", systemImage: "book.closed",
                                     description: Text(error)).background(.background)
            } else if reader.chapters.isEmpty {
              ProgressView("Opening EPUB…")
            }
          }
          if !reader.chapters.isEmpty {
            HStack(spacing: 16) {
              Button { reader.call("turn", -1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous screen")
              Text(reader.position?.label ?? "Opening…").monospacedDigit()
              Button { reader.call("turn", 1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next screen")
            }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
              .background(.regularMaterial, in: Capsule()).padding(.vertical, 6)
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.frame(minWidth: 680, minHeight: 420)
    .onChange(of: [font, String(size), alignment, palette, scheme == .dark ? "dark" : "light"], initial: true) {
      reader.settings = ["font": font, "size": size, "alignment": alignment,
                         "text": scheme == .dark ? "#edf1e9" : "#252924",
                         "background": palettes[palette]?.surface[scheme == .dark ? 1 : 0] ?? (scheme == .dark ? "#20231f" : "#fffefa")]
      reader.call("theme", reader.settings)
    }
    .onChange(of: paginated, initial: true) {
      reader.paginated = paginated
      reader.call("setFitPage", paginated)
    }
  }

  private var appearance: some View {
    VStack(spacing: 14) {
      Group {
        Picker("Font", selection: $font) {
          Text("Publisher").tag("publisher")
          Text("System").tag("system")
          ForEach(["Georgia", "Palatino", "Charter"], id: \.self) { Text($0).tag($0) }
        }
        Stepper("Text size   \(size)", value: $size, in: 13...36)
        Picker("Alignment", selection: $alignment) {
          Text("Publisher default").tag("publisher")
          Text("Left").tag("left")
          Text("Center").tag("center")
          Text("Right").tag("right")
          Text("Justified").tag("justify")
        }
      }.disabled(reader.fixedLayout)
      if reader.fixedLayout {
        Text("This book uses a fixed page layout.").font(.caption).foregroundStyle(.secondary)
      }
      Picker("Layout", selection: $paginated) {
        Text("Scroll").tag(false)
        Text("Paginate").tag(true)
      }.pickerStyle(.segmented)
    }
  }
}
