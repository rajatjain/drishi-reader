import AppKit
import PDFKit

struct ReadingSession: Codable {
  struct Tab: Codable {
    var path: String?
    var shelf: String?
    var epubAppearance: Bool?
    var zoom: CGFloat?
    var fitsPage: Bool?
    var bookmarks: Bool?
    var sidebarHidden: Bool?
    var sidebarWidth: CGFloat?
    var centerPage: Int?
    var centerPoint: CGPoint?
    var revision: RenderRevision?
    var readAt: Double?
  }
  struct Group: Codable {
    var tabs: [Tab]
    var selected: Int
    var frame: CGRect?
  }
  var groups: [Group]

  @MainActor init(readers: [Reader], libraries: [WorkspaceWindow], frontToBack: [NSWindow]) {
    let readerWindows = Dictionary(uniqueKeysWithValues: readers.compactMap { reader in
      reader.window.map { (ObjectIdentifier($0), reader) }
    })
    let windows = readers.compactMap(\.window) + libraries
    let known = Set(windows.map(ObjectIdentifier.init))
    var seen = Set<ObjectIdentifier>()
    groups = []
    for window in frontToBack + windows {
      let key = ObjectIdentifier(window)
      guard known.contains(key), !seen.contains(key) else { continue }
      let tabs = (window.tabbedWindows ?? [window]).filter { known.contains(ObjectIdentifier($0)) }
      let selected = window.tabGroup?.selectedWindow ?? window
      let states = tabs.map { tab -> Tab in
        if let reader = readerWindows[ObjectIdentifier(tab)] {
          let stop = reader.currentStop
          return Tab(path: reader.url.path, zoom: reader.canvas.scaleFactor, fitsPage: reader.fitsPage,
                     bookmarks: reader.switcher.selectedSegment == 1, sidebarHidden: reader.split.arrangedSubviews.first?.isHidden == true,
                     centerPage: stop?.page, centerPoint: stop?.center,
                     revision: reader.renderRevision, readAt: reader.entry.position?.readAt)
        }
        if let epub = (tab as? WorkspaceWindow)?.epub {
          return Tab(path: epub.url.path, epubAppearance: epub.appearanceTab, sidebarHidden: epub.sidebarHidden)
        }
        if let pending = (tab as? WorkspaceWindow)?.pendingTab { return pending }
        return Tab(shelf: (tab as? WorkspaceWindow)?.libraryPage?.shelf?.rawValue)
      }
      groups.append(Group(tabs: states, selected: tabs.firstIndex(of: selected) ?? 0, frame: selected.frame))
      seen.formUnion(tabs.map(ObjectIdentifier.init))
    }
  }

  init(legacy: [[String]]) {
    groups = legacy.map { paths in
      Group(tabs: paths.map { Tab(path: $0.isEmpty ? nil : $0) }, selected: 0)
    }
  }

  @MainActor func restore(in app: App, store: Store) {
    let selected = groups.compactMap { $0.tabs.indices.contains($0.selected) ? $0.tabs[$0.selected] : nil }
    WorkspaceSplitView.migrateLegacyWidth(from: selected + groups.flatMap(\.tabs))
    app.assemblingSession = true
    var front: WorkspaceWindow?
    for group in groups.reversed() {
      var parent: WorkspaceWindow?
      var selected: WorkspaceWindow?
      for (index, tab) in group.tabs.enumerated() {
        if let path = tab.path, !FileManager.default.isReadableFile(atPath: path) || store.isRemoved(URL(fileURLWithPath: path)) { continue }
        let shelf = tab.shelf.flatMap(Shelf.init(rawValue:)) ?? .recent
        let window = app.showLibraryTab(in: parent, shelf: shelf, store: store, pending: tab.path == nil ? nil : tab)
        if index == group.selected { selected = window }
        parent = window
      }
      if let window = selected ?? parent {
        // AppKit copies the visible sibling’s frame into the tab as it becomes selected.
        window.makeKeyAndOrderFront(nil)
        if let frame = group.frame { window.restoreWorkspaceFrame(frame) }
        front = window
      }
    }
    app.assemblingSession = false
    if let front { app.loadPending(front) }
  }
}
