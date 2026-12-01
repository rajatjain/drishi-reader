import PDFKit
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

enum Shelf: String, CaseIterable, Identifiable {
  case recent = "Recents"
  case local = "Locals"
  case drive = "Google Drive"
  var id: Self { self }
  var symbol: String {
    switch self {
    case .recent: return "clock"
    case .local: return "laptopcomputer"
    case .drive: return "externaldrive"
    }
  }
}
@MainActor final class LibraryModel: ObservableObject {
  @Published var revision = 0
}
struct FileRow: Identifiable {
  let id, name, location, detail: String
  var position: Position? = nil
  var epubPosition: EPUBPosition? = nil
  var openStatus: String? = nil
  let action: () -> Void
}
private struct DriveSignIn: View {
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
      } else {
        Button("Open File…") { App.shared.pick() }.font(Font(InterfaceFont.action))
      }
    }.font(Font(InterfaceFont.body)).padding()
  }
}

struct LibraryView: View {
  @ObservedObject private var update = App.shared.update
  @ObservedObject var page: LibraryPage
  @ObservedObject private var model = App.shared.model
  @ObservedObject var drive = Drive.shared
  @AppStorage("material") private var material = "Follow macOS"
  @ViewState var search = ""
  @ViewState var selection: String?
  var rows: [FileRow] {
    let entries = page.store.entries()
    let shelf = page.shelf ?? .recent
    if shelf == .drive {
      let cache = entries.filter { $0.driveID != nil && $0.account == drive.credentials?.account }
      let files =
        drive.files
        + cache.compactMap { e in
          e.driveID.flatMap { id in
            drive.files.contains(where: { $0.id == id }) ? nil : DriveFile(id: id, name: e.name)
          }
        }
      return files.map { f in
        FileRow(
          id: f.id, name: f.name, location: "Google Drive",
          detail: cache.contains { $0.driveID == f.id } ? "Available offline" : "Online only",
          action: { drive.open(f, from: page) })
      }.filter { matches($0.name) }
    }
    let ordered = shelf == .recent ? entries.sorted { $0.lastUsed > $1.lastUsed } : entries
    return ordered.compactMap { e in
      guard matches(e.name), shelf != .local || e.driveID == nil else { return nil }
      let reader = App.shared.readers.first { $0.url.path == e.path }
      return FileRow(
        id: e.path, name: e.name, location: e.driveID == nil ? "Locals" : "Google Drive",
        detail: (shelf == .recent ? e.lastUsed : e.opened).formatted(date: .abbreviated, time: .shortened),
        position: e.position, epubPosition: e.epubPosition,
        openStatus: App.shared.libraryWindows.contains(where: { $0.epub?.url.path == e.path }) ? "Open" : reader.map { $0.dirty ? "Unsaved changes" : "Open" },
        action: { page.open(URL(fileURLWithPath: e.path)) })
    }
  }
  func matches(_ s: String) -> Bool { search.isEmpty || s.localizedCaseInsensitiveContains(search) }
  var body: some View {
    NavigationSplitView {
      Group {
        if #available(macOS 26, *), material != "Regular" {
          navigationList.scrollContentBackground(.hidden)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
            .padding(6)
        } else {
          navigationList
        }
      }.navigationSplitViewColumnWidth(min: 155, ideal: 180)
    } detail: {
      if page.shelf == .drive && drive.credentials == nil {
        DriveSignIn().frame(maxWidth: .infinity, maxHeight: .infinity)
          .navigationTitle(Shelf.drive.rawValue)
      } else if page.shelf == .recent && search.isEmpty && rows.isEmpty {
        fileList.navigationTitle(Shelf.recent.rawValue)
      } else {
        fileList.navigationTitle(page.shelf?.rawValue ?? "Documents")
          .searchable(text: $search, placement: .toolbar)
          .toolbar {
            Button("Open File…", systemImage: "folder") { App.shared.pick() }
            if page.shelf == .drive {
              Button("Refresh", systemImage: "arrow.clockwise") {
                drive.loadFiles()
                drive.manual()
              }
            }
          }
      }
    }
    .toolbar {
      if update.ready {
        UpdateChip()
      }
    }
    .font(Font(InterfaceFont.body))
    .onChange(of: page.shelf) { _, s in
      selection = nil
      search = ""
      page.window?.tab.title = s?.rawValue ?? Shelf.recent.rawValue
      if s == .drive { drive.loadFiles() }
    }
  }

  private var navigationList: some View {
    List(selection: $page.shelf) {
      Section("Library") {
        shelf(.recent)
      }
      Section("Locations") {
        shelf(.local)
        shelf(.drive)
      }
    }
  }

  private var emptyTitle: String {
    if !search.isEmpty { return "No matching documents" }
    return page.shelf == .recent ? "Open your first document" : "No documents here yet"
  }

  private var fileList: some View {
    let rows = self.rows
    return VStack(alignment: .leading, spacing: 0) {
      if rows.isEmpty {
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
            Button("Clear Search") { search = "" }.font(Font(InterfaceFont.action))
          } else if page.shelf == .drive {
            Button("Refresh") { drive.loadFiles() }.font(Font(InterfaceFont.action))
          } else {
            Button("Open File…") { App.shared.pick() }.font(Font(InterfaceFont.action)).buttonStyle(.borderedProminent)
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if page.shelf == .recent, let first = rows.first {
        RecentDocumentsView(first: first, others: rows.dropFirst(), searching: !search.isEmpty, openingPath: page.opening?.path)
      } else {
        Table(rows, selection: $selection) {
          TableColumn("Name") { row in
            HStack {
              Label(row.name, systemImage: "doc.richtext")
              if let status = row.openStatus {
                Text(status).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
              }
            }
          }
          TableColumn("Location", value: \.location).width(min: 92, ideal: 110)
          TableColumn(page.shelf == .drive ? "Status" : "Last opened", value: \.detail).width(
            min: 105, ideal: 150)
        }.contextMenu(forSelectionType: String.self) { ids in
          Button("Open") { ids.forEach { id in rows.first { $0.id == id }?.action() } }
        } primaryAction: { ids in
          ids.forEach { id in rows.first { $0.id == id }?.action() }
        }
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
        Picker("Default zoom", selection: $zoom) {
          ForEach(["Fit page", "Actual size"], id: \.self) { Text($0) }
        }
        Picker("Page layout", selection: $layout) {
          ForEach(["Continuous scroll", "Single page"], id: \.self) { Text($0) }
        }
        Picker("Reading toolbar", selection: $alwaysShowToolbar) {
          Text("Automatically hide after 5 seconds").tag(false)
          Text("Always show").tag(true)
        }
        Toggle("Remember reading position", isOn: $remember)
        Text(
          "Local PDFs and EPUBs remember your place on this Mac. Opened Drive PDFs remain available offline."
        ).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
      }.tabItem { Label("View", systemImage: "book") }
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
    }.font(Font(InterfaceFont.body)).formStyle(.grouped).padding(12).frame(width: 480, height: 300)
      .onChange(of: alwaysShowToolbar) { _, _ in App.shared.readers.forEach { $0.readingPane.reveal() } }
      .onChange(of: zoom) { _, _ in App.shared.readers.forEach { $0.applyDefaultZoom() } }
      .onChange(of: layout) { _, _ in App.shared.readers.forEach { $0.applyLayout() } }
      .onChange(of: matchDockPalette) { _, _ in App.shared.appearance() }
      .onChange(of: mode) { _, _ in App.shared.appearance() }.onChange(of: palette) { _, _ in
        App.shared.appearance()
      }.onChange(of: material) { _, _ in App.shared.appearance() }
  }
}
