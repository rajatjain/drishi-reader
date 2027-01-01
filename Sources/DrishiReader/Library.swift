import DrishiAIUI
import PDFKit
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

enum Shelf: String, CaseIterable, Identifiable {
  case recent = "Home"
  case local = "Locals"
  case drive = "Google Drive"
  var id: Self { self }
  var symbol: String {
    switch self {
    case .recent: return "house"
    case .local: return "laptopcomputer"
    case .drive: return "externaldrive"
    }
  }
}
@MainActor final class LibraryModel: ObservableObject {
  @Published var revision = 0
}
struct FileRow: Identifiable {
  let id, name, detail: String
  var displayTitle: String {
    Self.displayTitle(name)
  }
  static func displayTitle(_ name: String) -> String {
    let suffix = (name as NSString).pathExtension
    guard ["pdf", "epub"].contains(suffix.lowercased()), name.count > suffix.count + 1 else { return name }
    return String(name.dropLast(suffix.count + 1))
  }
  var position: Position? = nil
  var epubPosition: EPUBPosition? = nil
  var cachedPath: String? = nil
  var metadata = BookMetadata()
  var authors: [String] = []
  let action: () -> Void
}
private struct DriveSignIn: View {
  var inLibrary = false
  let configured = Login.bundledClientURL != nil
  var body: some View {
    VStack(spacing: 10) {
      Text(configured ? "Connect Google Drive" : "Google Drive is unavailable in this build").font(.headline)
      Text(configured
        ? "Sign in to read Drive PDFs and sync your place across devices."
        : "You can still open PDFs and EPUBs from your Mac and keep your place offline.")
        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 350)
      if configured {
        Button("Sign in with Google…") { Drive.shared.signIn() }.font(Font(InterfaceFont.action)).buttonStyle(.borderedProminent)
      } else if !inLibrary {
        Button("Open File…") { App.shared.pick() }.font(Font(InterfaceFont.action))
      }
    }.font(Font(InterfaceFont.body)).padding()
  }
}

private struct MetadataSource: Equatable { let path: String; let opened: Date }

struct LibraryView: View {
  @ObservedObject var page: LibraryPage
  @ObservedObject private var model = App.shared.model
  @ObservedObject var drive = Drive.shared
  @AppStorage("recentsShowsThumbnails") private var showsThumbnails = true
  @ViewState private var editing: FileRow?
  private var search: String { page.search }

  var rows: [FileRow] {
    let entries = page.store.entries()
    let shelf = page.shelf ?? .recent
    if shelf == .drive {
      let cache = entries.filter { $0.driveID != nil && $0.account == drive.credentials?.account }
      let removed = drive.credentials.map { page.store.removedDriveIDs(account: $0.account) } ?? []
      let files =
        drive.files.filter { !removed.contains($0.id) }
        + cache.compactMap { e in
          e.driveID.flatMap { id in
            drive.files.contains(where: { $0.id == id }) ? nil : DriveFile(id: id, name: e.name)
          }
        }
      return files.map { f in
        let entry = cache.first { $0.driveID == f.id }
        return FileRow(
          id: f.id, name: f.name,
          detail: entry == nil ? "Online only" : "Available offline",
          position: entry?.position, cachedPath: entry?.path,
          action: { drive.open(f, from: page) })
      }.filter { matches($0.name) }
    }
    let ordered = shelf == .recent ? entries.sorted { $0.lastUsed > $1.lastUsed } : entries
    let titles = page.store.libraryTitles()
    let details = page.store.authorDetails()
    return ordered.compactMap { e in
      let title = titles[e.path] ?? e.name
      let detail = details[e.path] ?? Store.AuthorDetails()
      guard matches(title) || matches(e.name) || detail.authors.contains(where: matches), shelf != .local || e.driveID == nil else { return nil }
      return FileRow(
        id: e.path, name: title,
        detail: e.opened.formatted(date: .abbreviated, time: .omitted),
        position: e.position, epubPosition: e.epubPosition,
        metadata: detail.metadata, authors: detail.authors,
        action: { page.open(URL(fileURLWithPath: e.path)) })
    }
  }
  private func remove(_ row: FileRow) {
    let path = row.cachedPath ?? row.id
    do { try App.shared.removeFromLibrary(URL(fileURLWithPath: path), store: page.store) }
    catch { NSAlert(error: error).runModal() }
  }

  private func editDetails(_ row: FileRow) {
    let store = page.store
    Task {
      let changed = await Task.detached(priority: .userInitiated) {
        store.refreshMetadata(for: URL(fileURLWithPath: row.id))
      }.value
      if changed { model.revision += 1 }
      editing = rows.first { $0.id == row.id }
    }
  }

  func matches(_ s: String) -> Bool { search.isEmpty || s.localizedCaseInsensitiveContains(search) }
  var body: some View {
    WorkspaceSidebar(hidden: page.sidebarHidden) {
      navigationList.scrollContentBackground(.hidden)
    } detail: {
      fileList
    }
    .sheet(item: $editing) { row in LibraryDetailsEditor(row: row, store: page.store) }
    .task(id: page.store.entries().map { MetadataSource(path: $0.path, opened: $0.opened) }) {
      let store = page.store
      for entry in store.entries() {
        if Task.isCancelled { return }
        let changed = await Task.detached(priority: .utility) {
          store.refreshMetadata(for: URL(fileURLWithPath: entry.path))
        }.value
        if changed { model.revision += 1 }
      }
    }
    .font(Font(InterfaceFont.body))
    .onChange(of: page.shelf) { _, s in
      page.search = ""
      if let window = page.window, window.libraryPage === page {
        window.title = s?.rawValue ?? Shelf.recent.rawValue
        window.tab.title = window.title
        _ = WorkspaceToolbar(in: window)
      }
      if s == .drive { drive.loadFiles() }
    }
  }

  private var navigationList: some View {
    List(selection: $page.shelf) {
      shelf(.recent)
      Section("Locations") {
        shelf(.local)
        shelf(.drive)
      }
    }.listStyle(.sidebar)
  }

  private var emptyTitle: String {
    if !search.isEmpty { return "No matching documents" }
    return page.shelf == .recent ? "Open your first document" : "No documents here yet"
  }

  private var fileList: some View {
    let rows = self.rows
    return VStack(alignment: .leading, spacing: 0) {
      if page.shelf == .recent {
        WorkspaceModePicker(labels: ["Thumbnails", "List"], label: "Home view",
                            secondSelected: Binding(get: { !showsThumbnails }, set: { showsThumbnails = !$0 }))
          .fixedSize().padding(6)
      }
      if page.shelf == .drive && drive.credentials == nil {
        DriveSignIn(inLibrary: true).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if rows.isEmpty {
        ContentUnavailableView {
          if page.shelf == .recent, search.isEmpty, let icon = DockArtwork.original {
            Label {
              Text(emptyTitle)
            } icon: {
              Image(nsImage: icon).renderingMode(.original).resizable()
                .frame(width: 64, height: 64).accessibilityHidden(true)
            }
          } else {
            Label(emptyTitle, systemImage: "doc.text")
          }
        } description: {
          if search.isEmpty && page.shelf == .recent {
            Text("PDFs and EPUBs you open will appear here so you can pick up where you left off.")
          }
        } actions: {
          if !search.isEmpty {
            Button("Clear Search") { page.search = "" }.font(Font(InterfaceFont.action))
          } else if page.shelf == .drive {
            Button("Refresh") { drive.loadFiles() }.font(Font(InterfaceFont.action))
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        RecentDocumentsView(rows: rows, shelf: page.shelf ?? .recent,
          showsThumbnails: page.shelf == .recent && showsThumbnails, edit: editDetails, remove: remove,
          openingPath: page.opening?.path, downloading: drive.opening)
      }
      if page.shelf == .drive {
        Divider()
        HStack {
          Text(drive.status.isEmpty ? (drive.credentials?.account ?? "Signed out") : drive.status)
            .lineLimit(2)
          if let upload = drive.heldUploads.values.filter({
            $0.account == drive.credentials?.account
          }).sorted(by: { $0.name < $1.name }).first {
            Button("Upload " + upload.name + " (" + upload.size + ")") {
              drive.allowFullUpload(upload)
            }.font(Font(InterfaceFont.action))
          }
          Spacer()
          if drive.listing { ProgressView().controlSize(.small) }
        }.font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary).padding(8)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  func shelf(_ s: Shelf) -> some View { Label(s.rawValue, systemImage: s.symbol).tag(s) }
}
struct SettingsView: View {
  @ObservedObject var drive = Drive.shared
  @AppStorage("mode") var mode = "Follow macOS"
  @AppStorage("material") var material = "Follow macOS"
  @AppStorage("palette") var palette = "system"
  @AppStorage("matchDockPalette") var matchDockPalette = false
  @AppStorage("zoom") var zoom = "Fit page"
  @AppStorage("layout") var layout = "Continuous scroll"
  @AppStorage("alwaysShowReadingToolbar") var alwaysShowToolbar = false
  @AppStorage("remember") var remember = true
  var body: some View {
    TabView {
      Form {
        Picker("Window appearance", selection: $material) {
          Text("Follow macOS").tag("Follow macOS")
          Text("Regular").tag("Regular")
          if #available(macOS 26, *) { Text("Liquid Glass").tag("Liquid Glass") }
        }
        Picker("Color mode", selection: $mode) {
          ForEach(["Follow macOS", "Light", "Dark"], id: \.self) { Text($0) }
        }
        Picker("Palette", selection: $palette) {
          Text("System accent").tag("system")
          ForEach(["blue", "ink", "eucalyptus", "apricot"], id: \.self) { key in
            Text(palettes[key]?.label ?? key).tag(key)
          }
        }
        Toggle("Match Dock icon to app palette", isOn: $matchDockPalette)
        Text("Dark mode also changes the PDF reading surface.").font(Font(InterfaceFont.secondary)).foregroundStyle(
          .secondary)
      }.tabItem { Label("Appearance", systemImage: "circle.lefthalf.filled") }
      Form {
        Picker("Default PDF zoom", selection: $zoom) {
          ForEach(["Fit page", "Actual size"], id: \.self) { Text($0) }
        }
        Picker("PDF page layout", selection: $layout) {
          ForEach(["Continuous scroll", "Single page"], id: \.self) { Text($0) }
        }
        Picker("PDF and EPUB reading controls", selection: Binding(get: { alwaysShowToolbar }, set: App.shared.setAlwaysShowReadingControls)) {
          Text("Automatically hide after 5 seconds").tag(false)
          Text("Always show").tag(true)
        }
        Toggle("Remember reading position", isOn: $remember)
        Text(
          "Local PDFs and EPUBs remember your place on this Mac. Opened Drive PDFs remain available offline."
        ).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
      }.tabItem { Label("View", systemImage: "book") }
      AISettings(connections: .shared).modifier(ReaderAIStyle()).tabItem { Label("AI", systemImage: "sparkles") }
      Form {
        if let c = drive.credentials {
          LabeledContent("Google Drive", value: c.account)
          Button("Open from Google Drive…") { App.shared.library(.drive) }.font(Font(InterfaceFont.action))
          Button("Sync Now") { drive.manual() }.font(Font(InterfaceFont.action))
          ForEach(
            drive.heldUploads.values.filter { $0.account == c.account }.sorted { $0.name < $1.name }
          ) { upload in
            Button("Upload full PDF · " + upload.name + " (" + upload.size + ")") {
              drive.allowFullUpload(upload)
            }.font(Font(InterfaceFont.action))
          }
          Button("Sign Out") { drive.signOut() }.font(Font(InterfaceFont.action))
        } else {
          DriveSignIn()
        }
        if drive.transfer.transactions > 0 {
          LabeledContent(
            "HTTP sent this session",
            value: "\(drive.transfer.sentBody) B body + \(drive.transfer.sentHeaders) B headers")
        }
        if !drive.status.isEmpty { Text(drive.status).font(Font(InterfaceFont.secondary)) }
      }.tabItem { Label("Google Drive", systemImage: "externaldrive") }
    }.font(Font(InterfaceFont.body)).formStyle(.grouped).padding(12).frame(width: 550, height: 430)
      .onChange(of: zoom) { _, _ in App.shared.readers.forEach { $0.applyDefaultZoom() } }
      .onChange(of: layout) { _, _ in App.shared.readers.forEach { $0.applyLayout() } }
      .onChange(of: matchDockPalette) { _, _ in App.shared.appearance() }
      .onChange(of: mode) { _, _ in App.shared.appearance() }.onChange(of: palette) { _, _ in
        App.shared.appearance()
      }.onChange(of: material) { _, _ in App.shared.appearance() }
  }
}
