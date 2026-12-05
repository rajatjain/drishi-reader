import SwiftUI

private struct AuthorFieldLayout: Layout {
  private func layout(_ width: CGFloat, _ views: Subviews) -> ([CGRect], CGFloat) {
    var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
    var frames: [CGRect] = []
    for view in views {
      let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
      if x > 0 && x + size.width > width { x = 0; y += line + 5; line = 0 }
      frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
      x += size.width + 5
      line = max(line, size.height)
    }
    return (frames, y + line)
  }
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 380
    return CGSize(width: width, height: layout(width, subviews).1)
  }
  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (view, frame) in zip(subviews, layout(bounds.width, subviews).0) {
      view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                 proposal: ProposedViewSize(frame.size))
    }
  }
}

struct LibraryDetailsEditor: View {
  let row: FileRow
  let store: Store
  @Environment(\.dismiss) private var dismiss
  @ViewState private var title: String
  @ViewState private var authors: [String]
  @ViewState private var query = ""
  @ViewState private var replacing: String?
  @ViewState private var highlighted = 0
  @ViewState private var error: String?
  @FocusState private var picking: Bool
  let known: [String]

  init(row: FileRow, store: Store) {
    self.row = row
    self.store = store
    known = store.knownAuthors()
    _title = ViewState(initialValue: row.displayTitle)
    _authors = ViewState(initialValue: row.authors)
  }

  private var matches: [String] { AuthorNames.suggestions(known, selected: authors, query: query) }
  private var newName: String? {
    let name = AuthorNames.clean(query)
    if let replacing, name != replacing, AuthorNames.key(name) == AuthorNames.key(replacing) { return name }
    guard !name.isEmpty, !(known + authors).contains(where: { AuthorNames.key($0) == AuthorNames.key(name) }) else { return nil }
    return name
  }
  private var choices: [String] { matches + [newName].compactMap { $0 } }

  private func add(_ name: String) {
    if let replacing, let index = authors.firstIndex(of: replacing) {
      authors[index] = name
    } else {
      authors.append(name)
    }
    authors = AuthorNames.unique(authors)
    replacing = nil
    query = ""
    highlighted = 0
    picking = true
  }

  private func save() {
    do {
      let names = authors == row.metadata.authors ? nil : authors
      try store.setLibraryDetails(title, authors: names, for: URL(fileURLWithPath: row.id))
      let url = URL(fileURLWithPath: row.id).standardizedFileURL
      for case let window as WorkspaceWindow in NSApp.windows where window.representedURL?.standardizedFileURL == url {
        window.setDocumentTabTitle(url: url, store: store, fallback: store.entry(url)?.name ?? url.lastPathComponent)
      }
      App.shared.model.revision += 1
      dismiss()
    } catch { self.error = error.localizedDescription }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Edit Library Details").font(.headline)
      TextField("Library title", text: $title)
      Text("Authors").font(.subheadline)
      AuthorFieldLayout {
        ForEach(authors, id: \.self) { name in
          HStack(spacing: 4) {
            Text(name)
            Button { authors.removeAll { $0 == name } } label: { Image(systemName: "xmark") }
              .buttonStyle(.plain).accessibilityLabel("Remove " + name)
          }.padding(.horizontal, 6).padding(.vertical, 3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            .contextMenu {
              if let i = authors.firstIndex(of: name) {
                Button("Edit Name…") {
                  replacing = name
                  query = name
                  picking = true
                }
                Button("Move Earlier") { authors.swapAt(i, i - 1) }.disabled(i == 0)
                Button("Move Later") { authors.swapAt(i, i + 1) }.disabled(i + 1 == authors.count)
              }
            }
        }
        TextField("Add author…", text: $query).textFieldStyle(.plain).frame(width: 145)
          .focused($picking)
          .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(0, choices.count - 1)); return .handled }
          .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
          .onKeyPress(.return) {
            if choices.indices.contains(highlighted) { add(choices[highlighted]) }
            else { picking = false }
            return .handled
          }
      }.padding(7).background(.background, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(picking ? Color.accentColor : .secondary.opacity(0.45)))
        .onChange(of: query) { _, _ in highlighted = 0 }
      if picking && !choices.isEmpty {
        ScrollViewReader { scroll in
          ScrollView {
            VStack(alignment: .leading, spacing: 1) {
              ForEach(Array(choices.enumerated()), id: \.element) { index, name in
                Button { add(name) } label: {
                  Text(name == newName ? "＋ Add “" + name + "” as a new author" : name)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(5).contentShape(Rectangle())
                }.buttonStyle(.plain).id(index)
                  .background(index == highlighted ? Color.accentColor.opacity(0.2) : .clear)
              }
            }
          }.frame(height: CGFloat(min(5, choices.count)) * 29)
            .onChange(of: highlighted) { _, index in scroll.scrollTo(index) }
        }
      }
      if authors != row.metadata.authors && !row.metadata.authors.isEmpty {
        Button("Use Authors from File") { authors = row.metadata.authors; query = "" }
      }
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save", action: save).keyboardShortcut(.defaultAction)
          .disabled(AuthorNames.clean(title).isEmpty || !AuthorNames.clean(query).isEmpty)
      }
    }.padding(20).frame(width: 440)
  }
}
