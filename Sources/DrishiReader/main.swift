import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
  static let shared = App()
  let update = InstalledUpdate()
  var iconName: String?
  var restartRequested = false
  private var terminating = false
  let model = LibraryModel()
  var readers: [Reader] = []
  private(set) var libraryWindows: [WorkspaceWindow] = []
  var settingsWindow: NSWindow?
  var assemblingSession = false
  private var activeWorkspace: WorkspaceWindow? {
    (NSApp.keyWindow as? WorkspaceWindow) ?? (NSApp.mainWindow as? WorkspaceWindow)
  }
  var syncTimer: Timer?, appearanceObserver: NSKeyValueObservation?
  func applicationDidFinishLaunching(_ n: Notification) {
    menu()
    update.start()
    appearance()
    if readers.isEmpty && libraryWindows.isEmpty { restoreLastWorkspace() }
    appearanceObserver = NSApp.observe(\.effectiveAppearance) { _, _ in
      DispatchQueue.main.async { App.shared.readers.forEach { $0.applyAppearance() } }
    }
    if readers.isEmpty && libraryWindows.isEmpty { library() }
    syncTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
      Task { @MainActor in Drive.shared.schedule() }
    }
    Drive.shared.schedule()
    NSApp.activate(ignoringOtherApps: true)
  }
  func appearance() {
    switch defaults.string(forKey: "mode") {
    case "Light": NSApp.appearance = NSAppearance(named: .aqua)
    case "Dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil
    }
    readers.forEach { $0.applyAppearance() }
    libraryWindows.forEach { ($0.toolbar as? WorkspaceToolbar)?.applyStyle() }
    let name = defaults.bool(forKey: "matchDockPalette") ? defaults.string(forKey: "palette") ?? "system" : "system"
    let tint = ["ink", "eucalyptus", "apricot"].contains(name) ? name : nil
    if tint != iconName {
      NSApp.applicationIconImage = tint.flatMap { DockArtwork.image(palette: $0) }
      iconName = tint
    }
  }
  func application(_ sender: NSApplication, open urls: [URL]) { urls.forEach { open($0) } }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if !flag && readers.isEmpty && libraryWindows.isEmpty {
      restoreLastWorkspace()
      if readers.isEmpty && libraryWindows.isEmpty { library() }
    } else if !flag { activeWorkspace?.makeKeyAndOrderFront(nil) }
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    for r in readers {
      if !r.permitClose() { restartRequested = false; return .terminateCancel }
      r.remember()
    }
    libraryWindows.forEach { $0.epub?.flushPosition() }
    if restartRequested {
      do { try scheduleRestart() } catch { restartRequested = false; alert(error); return .terminateCancel }
    }
    saveWorkspace()
    terminating = true
    return .terminateNow
  }
  func restartForUpdate() {
    update.check()
    guard update.ready else { return }
    restartRequested = true
    NSApp.terminate(nil)
  }
  private func scheduleRestart() throws {
    let token = UUID().uuidString
    let file = Store.shared.folder.appendingPathComponent("restart-" + token + ".json")
    try JSONEncoder().encode(workspaceSnapshot()).write(to: file, options: .atomic)
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    helper.arguments = ["-c", """
      while kill -0 "$1" 2>/dev/null; do sleep 0.3; done
      exec /usr/bin/open -n -a "$2" --args --resume-update "$3"
      """, "drishi-reader-restart", String(ProcessInfo.processInfo.processIdentifier), update.bundleURL.path, token]
    do { try helper.run() } catch { try? FileManager.default.removeItem(at: file); throw error }
  }
  private var sessionFile: URL { Store.shared.folder.appendingPathComponent("Reading session.json") }
  private func workspaceSnapshot() -> ReadingSession {
    ReadingSession(readers: readers, libraries: libraryWindows, frontToBack: NSApp.orderedWindows)
  }
  private func saveWorkspace() {
    guard NSApp.delegate === self, !terminating, !readers.isEmpty || !libraryWindows.isEmpty else { return }
    do { try JSONEncoder().encode(workspaceSnapshot()).write(to: sessionFile, options: .atomic) }
    catch { NSLog("Could not save the Drishi Reader session: %@", error.localizedDescription) }
  }
  func closingLastWorkspace(_ window: NSWindow?) {
    guard let window, readers.count + libraryWindows.count == 1,
      readers.first?.window === window || libraryWindows.first === window else { return }
    saveWorkspace()
  }
  private func restoreLastWorkspace() {
    let args = ProcessInfo.processInfo.arguments
    var handoff: URL?
    if let i = args.firstIndex(of: "--resume-update"), i + 1 < args.count,
       let token = UUID(uuidString: args[i+1]) {
      handoff = Store.shared.folder.appendingPathComponent("restart-" + token.uuidString + ".json")
    }
    for file in [handoff, sessionFile].compactMap({ $0 }) {
      guard let data = try? Data(contentsOf: file) else { continue }
      let decoder = JSONDecoder()
      let session = (try? decoder.decode(ReadingSession.self, from: data))
        ?? (try? decoder.decode([[String]].self, from: data)).map(ReadingSession.init(legacy:))
      guard let session else { continue }
      session.restore(in: self, store: .shared)
      if file == handoff {
        try? FileManager.default.removeItem(at: file)
      }
      return
    }
    // Older builds only recorded recently opened documents.
    if let last = Store.shared.entries().first(where: { FileManager.default.isReadableFile(atPath: $0.path) }) {
      ReadingSession(legacy: [[last.path]]).restore(in: self, store: .shared)
    }
  }
  func release(_ reader: Reader) {
    readers.removeAll { $0 === reader }
    model.revision += 1
  }
  func removeFromLibrary(_ url: URL, store: Store) throws {
    let target = url.standardizedFileURL
    let matching = readers.filter { $0.store === store && $0.url.standardizedFileURL == target }
    guard matching.allSatisfy({ $0.permitClose() }) else { return }
    try store.removeFromLibrary(target)
    for reader in matching { reader.close() }
    for window in libraryWindows {
      let openBook = window.epub?.store === store && window.epub?.url.standardizedFileURL == target
      let pending = window.pendingStore === store && window.representedURL?.standardizedFileURL == target
      if openBook || pending { window.close() }
    }
    model.revision += 1
    saveWorkspace()
  }

  func open(_ url: URL) { open(url, from: activeWorkspace) }

  func open(_ url: URL, from parent: WorkspaceWindow?, document: PDFDocument? = nil, sessionTab: ReadingSession.Tab? = nil, prepared: [PDFPage]? = nil) {
    if let existing = readers.first(where: { $0.url == url.standardizedFileURL }) {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    if let window = libraryWindows.first(where: { $0.epub?.url == url.standardizedFileURL }) {
      window.makeKeyAndOrderFront(nil)
      return
    }
    if sessionTab == nil, let pending = libraryWindows.first(where: { $0.representedURL?.standardizedFileURL == url.standardizedFileURL && $0.pendingTab != nil }) {
      pending.makeKeyAndOrderFront(nil)
      loadPending(pending)
      return
    }
    do {
      let reusable = parent?.libraryPage != nil || (sessionTab != nil && parent?.pendingTab != nil) ? parent : nil
      if url.isEPUB {
        let window = reusable ?? showLibraryTab(in: parent)
        let store = window.pendingStore ?? window.libraryPage?.store ?? .shared
        if sessionTab == nil { try store.addBackToLibrary(url) }
        let epub = EPUBReader(url: url.standardizedFileURL, store: store)
        epub.appearanceTab = sessionTab?.epubAppearance ?? false
        epub.sidebarHidden = sessionTab?.sidebarHidden ?? false
        window.cancelPendingLoad()
        window.pendingTab = nil
        window.pendingStore = nil
        window.libraryPage = nil
        window.epub = epub
        window.title = url.lastPathComponent
        window.setDocumentTabTitle(url: url, store: store, fallback: store.entry(url)?.name ?? url.lastPathComponent)
        window.representedURL = url
        let frame = window.frame
        let host = EPUBHostingController(rootView: EPUBReadingView(reader: epub))
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        _ = WorkspaceToolbar(in: window)
        window.setFrame(frame, display: true)
        window.makeKeyAndOrderFront(nil)
        return
      }
      let previousFrame = reusable?.frame
      let reader = try Reader(url: url, store: reusable?.pendingStore ?? reusable?.libraryPage?.store ?? .shared, in: reusable, document: document, sessionTab: sessionTab, prepared: prepared)
      guard let window = reader.window else { return }
      readers.append(reader)
      if let reusable {
        reusable.cancelPendingLoad(); reusable.pendingTab = nil; reusable.pendingStore = nil
        libraryWindows.removeAll { $0 === reusable }
      }
      else if let parent { parent.addTabbedWindow(window, ordered: .above) }
      reader.showWindow(nil)
      window.makeKeyAndOrderFront(nil)
      if let previousFrame, !window.styleMask.contains(.fullScreen) { window.setFrame(previousFrame, display: true) }
      if let sessionTab { reader.finishOpening(sessionTab, position: reader.entry.position) }
      if sessionTab == nil { try reader.store.addBackToLibrary(url) }
      model.revision += 1
    } catch {
      if parent?.pendingTab != nil { parent?.close() }
      alert(error)
    }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    if let w = notification.object as? WorkspaceWindow { loadPending(w) }
  }
  func windowDidResignKey(_ notification: Notification) {
    guard let w = notification.object as? WorkspaceWindow, w.pendingTab != nil else { return }
    DispatchQueue.main.async {
      if let selected = w.tabGroup?.selectedWindow, selected !== w { w.cancelPendingLoad() }
    }
  }
  func loadPending(_ w: WorkspaceWindow) {
    guard !assemblingSession, w.loadTask == nil, let tab = w.pendingTab, let path = tab.path,
          let store = w.pendingStore, let surface = w.contentView as? PendingDocumentView else { return }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    guard !store.isRemoved(url) else { return }
    if url.isEPUB { open(url, from: w, sessionTab: tab); return }
    let revision = RenderRevision(url)
    let position = store.entry(url)?.position
    if let revision, let zoom = tab.zoom,
       defaults.object(forKey: "remember") as? Bool != false {
      var state = PreviewState(revision: revision, page: position?.page ?? 0, x: position?.x ?? 0, y: position?.y ?? 1,
        zoom: zoom, fit: tab.fitsPage == true, hiddenSidebar: tab.sidebarHidden == true,
        dark: w.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
        layout: defaults.string(forKey: "layout") ?? "Continuous scroll", sidebarWidth: WorkspaceSplitView.preferredWidth, windowSize: w.frame.size,
        backingScale: w.backingScaleFactor)
      state.setCenter(page: tab.centerPage, point: tab.centerPoint)
      w.previewLoad = Task {
        if let (image, rect) = await store.renderCache.preview(for: url, state: state),
           !Task.isCancelled, w.contentView === surface, w.frame.size == state.windowSize,
           w.backingScaleFactor == state.backingScale, RenderRevision(url) == revision {
          surface.show(image, rect: rect, dark: state.dark)
        }
      }
    }
    w.loadTask = Task {
      let worker = Task.detached(priority: .userInitiated) { () -> (PDFDocument, [PDFPage]?)? in
        guard let pdf = PDFDocument(url: url) else { return nil }
        return (pdf, pdf.isLocked ? nil : Canvas.prepare(pdf))
      }
      let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled, w.pendingTab != nil, w.contentView === surface else { return }
      w.loadTask = nil
      if let selected = w.tabGroup?.selectedWindow, selected !== w { return }
      guard let result else { w.close(); alert(Failure("Could not open “" + url.lastPathComponent + "”.")); return }
      if RenderRevision(url) != revision { w.cancelPendingLoad(); loadPending(w); return }
      open(url, from: w, document: result.0, sessionTab: tab, prepared: result.1)
    }
  }

  @objc func pick() { pickFiles(from: activeWorkspace) }

  func pickFiles(from parent: WorkspaceWindow?) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.pdf, .epub]
    panel.allowsMultipleSelection = true
    if let parent {
      panel.beginSheetModal(for: parent) { result in
        guard result == .OK else { return }
        for url in panel.urls { self.open(url, from: parent) }
      }
    } else if panel.runModal() == .OK {
      for url in panel.urls { open(url) }
    }
  }

  @objc func newTab() { library(from: activeWorkspace) }
  @objc func newWindow() { showLibraryTab(in: nil) }

  @discardableResult func showLibraryTab(in parent: WorkspaceWindow?, shelf: Shelf = .recent, store: Store = .shared, pending: ReadingSession.Tab? = nil) -> WorkspaceWindow {
    let w = WorkspaceWindow(
      contentRect: NSRect(x: 0, y: 0, width: 940, height: 630),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.tabbingIdentifier = "DrishiReader.Documents"
    w.title = shelf.rawValue
    w.tab.title = shelf.rawValue
    if let pending, let path = pending.path {
      let url = URL(fileURLWithPath: path)
      w.pendingTab = pending; w.pendingStore = store
      w.title = url.lastPathComponent
      w.setDocumentTabTitle(url: url, store: store, fallback: store.entry(url)?.name ?? url.lastPathComponent)
      w.representedURL = url
      w.contentView = PendingDocumentView(frame: .zero)
      _ = WorkspaceToolbar(in: w)
    } else {
      let page = LibraryPage(window: w, shelf: shelf, store: store)
      w.libraryPage = page
      let host = NSHostingController(rootView: LibraryView(page: page).frame(minWidth: 680, minHeight: 420))
      host.sizingOptions = [.minSize]
      w.contentViewController = host
      _ = WorkspaceToolbar(in: w)
    }
    w.setContentSize(NSSize(width: 940, height: 630))
    w.delegate = self
    libraryWindows.append(w)
    if let parent {
      parent.addTabbedWindow(w, ordered: .above)
    } else {
      w.tabbingMode = .disallowed
      if let activeWorkspace { w.cascadeTopLeft(from: NSPoint(x: activeWorkspace.frame.minX + 18, y: activeWorkspace.frame.maxY - 18)) }
      else { w.center() }
    }
    w.makeKeyAndOrderFront(nil)
    w.tabbingMode = .automatic
    w.installWorkspaceTabs()
    return w
  }

  func windowWillClose(_ notification: Notification) {
    guard let w = notification.object as? WorkspaceWindow else { return }
    w.epub?.close()
    closingLastWorkspace(w)
    if w.epub != nil { w.epub = nil; model.revision += 1 }
    w.cancelPendingLoad(); w.pendingTab = nil; w.pendingStore = nil
    w.libraryPage = nil
    libraryWindows.removeAll { $0 === w }
  }

  func library(_ shelf: Shelf = .recent, from source: WorkspaceWindow? = nil) {
    let workspace = source ?? activeWorkspace
    let tabs = workspace?.tabbedWindows?.compactMap { $0 as? WorkspaceWindow } ?? []
    let destination = workspace?.libraryPage != nil ? workspace : tabs.first { $0.libraryPage?.shelf == shelf } ?? tabs.first { $0.libraryPage != nil }
    if let window = destination, let page = window.libraryPage {
      page.shelf = shelf
      page.search = ""
      window.makeKeyAndOrderFront(nil)
    } else {
      let store = (workspace?.delegate as? Reader)?.store ?? workspace?.epub?.store ?? .shared
      showLibraryTab(in: workspace, shelf: shelf, store: store)
    }
  }
  @objc func documents() { library() }
  @objc func driveLibrary() { library(.drive) }
  @objc func settings() {
    if settingsWindow == nil {
      let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
      w.styleMask = [.titled, .closable]
      w.title = "Settings"
      w.isReleasedWhenClosed = false
      w.center()
      settingsWindow = w
    }
    settingsWindow?.makeKeyAndOrderFront(nil)
  }
  @objc func sync() { Drive.shared.manual() }
  func setAlwaysShowReadingControls(_ value: Bool) {
    defaults.set(value, forKey: "alwaysShowReadingToolbar")
    readers.forEach { $0.readingPane.reveal() }
  }

  @objc func toggleReadingControls(_ sender: NSMenuItem) {
    let enabled = !defaults.bool(forKey: "alwaysShowReadingToolbar")
    setAlwaysShowReadingControls(enabled)
    sender.state = enabled ? .on : .off
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(toggleReadingControls(_:)) {
      item.state = defaults.bool(forKey: "alwaysShowReadingToolbar") ? .on : .off
    }
    return true
  }

  func menu() {
    let bar = NSMenu()
    func group(_ name: String) -> NSMenu {
      let m = NSMenu(title: name)
      let it = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
      it.submenu = m
      return m
    }
    let app = group("Drishi Reader")
    app.addItem(
      menuItem("About Drishi Reader", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
    app.addItem(menuItem("Settings…", #selector(settings), ",", target: self))
    app.addItem(.separator())
    app.addItem(menuItem("Hide Drishi Reader", #selector(NSApplication.hide(_:)), "h"))
    app.addItem(menuItem("Quit Drishi Reader", #selector(NSApplication.terminate(_:)), "q"))
    let file = group("File")
    for (s, sel, k) in [
      ("Open File…", #selector(pick), "o"), ("New Window", #selector(newWindow), "n"),
      ("New Tab", #selector(newTab), "t"), ("Home", #selector(documents), "l"),
      ("Google Drive…", #selector(driveLibrary), ""), ("Sync Now", #selector(sync), ""),
    ] { file.addItem(menuItem(s, sel, k, target: self)) }
    file.addItem(.separator())
    file.addItem(menuItem("Save", #selector(Reader.saveAction), "s"))
    file.addItem(menuItem("Save a Copy…", #selector(Reader.saveCopy)))
    file.addItem(menuItem("Close", #selector(NSWindow.performClose(_:)), "w"))
    let edit = group("Edit")
    edit.addItem(menuItem("Undo", NSSelectorFromString("undo:"), "z"))
    let redo = menuItem("Redo", NSSelectorFromString("redo:"), "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(redo)
    edit.addItem(.separator())
    for (s, sel, k) in [
      ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
      ("Select All", "selectAll:", "a"),
    ] { edit.addItem(menuItem(s, NSSelectorFromString(sel), k)) }
    edit.addItem(menuItem("Find…", #selector(Reader.findText), "f"))
    let view = group("View")
    for (s, sel, k) in [
      ("Toggle Sidebar", #selector(Reader.toggleSidebar), ""),
      ("Zoom In", #selector(Reader.zoomInAction), "+"),
      ("Zoom Out", #selector(Reader.zoomOutAction), "-"),
      ("Fit Page", #selector(Reader.fit), "1"),
      ("Actual Size", #selector(Reader.actualSize), "2"),
      ("Back in Reading History", #selector(Reader.historyBack), ""),
      ("Forward in Reading History", #selector(Reader.historyForward), ""),
      ("Go to Page…", #selector(Reader.goPage), "g"),
    ] { view.addItem(menuItem(s, sel, k)) }
    view.insertItem(menuItem("Always Show Reading Controls", #selector(toggleReadingControls(_:)), target: self), at: 1)
    let tools = group("Tools")
    for (s, sel) in [
      ("Highlight Selection", #selector(Reader.highlight)),
      ("Underline Selection", #selector(Reader.underline)),
      ("Strikethrough Selection", #selector(Reader.strike)),
      ("Add Text…", #selector(Reader.addText)), ("Add Image…", #selector(Reader.addImage)),
      ("Delete Selected Object", #selector(Reader.deleteObject)),
    ] { tools.addItem(menuItem(s, sel)) }
    let window = group("Window")
    window.addItem(menuItem("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
    window.addItem(menuItem("Merge All Windows", NSSelectorFromString("mergeAllWindows:")))
    NSApp.windowsMenu = window
    NSApp.mainMenu = bar
  }
}
MainActor.assumeIsolated {
  let app = NSApplication.shared
  app.setActivationPolicy(.regular)
  do {
    guard NSRunningApplication.runningApplications(withBundleIdentifier: StorageMigration.previousID).isEmpty else {
      throw Failure("Quit the earlier SimplePDF or Drishi Reader app before opening this version.")
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try StorageMigration.migrateLibrary(in: support)
    if Bundle.main.bundleIdentifier == StorageMigration.preferencesID {
      try StorageMigration.migratePreferences(defaults, from: StorageMigration.previousID, to: StorageMigration.preferencesID)
    }
  } catch {
    alert(error)
    exit(EXIT_FAILURE)
  }
  app.delegate = App.shared
  app.run()
}
