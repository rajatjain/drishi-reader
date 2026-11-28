import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static let shared = App()
  let update = InstalledUpdate()
  var iconName: String?
  var restartRequested = false
  let model = LibraryModel()
  var readers: [Reader] = []
  private(set) var libraryWindows: [WorkspaceWindow] = []
  var settingsWindow: NSWindow?
  private var activeWorkspace: WorkspaceWindow? {
    (NSApp.keyWindow as? WorkspaceWindow) ?? (NSApp.mainWindow as? WorkspaceWindow)
  }
  var syncTimer: Timer?, appearanceObserver: NSKeyValueObservation?
  func applicationDidFinishLaunching(_ n: Notification) {
    menu()
    update.start()
    restoreRestart()
    appearance()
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
    let supportsGlass: Bool
    if #available(macOS 26, *) { supportsGlass = true } else { supportsGlass = false }
    let name = DockArtwork.name(matchPalette: defaults.bool(forKey: "matchDockPalette"), palette: defaults.string(forKey: "palette") ?? "system", material: defaults.string(forKey: "material") ?? "Follow macOS", supportsGlass: supportsGlass)
    if name != iconName, let image = DockArtwork.image(name) {
      NSApp.applicationIconImage = image
      iconName = name
    }
  }
  func application(_ sender: NSApplication, open urls: [URL]) { urls.forEach { open($0) } }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if !flag { library() }
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    for r in readers {
      if !r.permitClose() { restartRequested = false; return .terminateCancel }
      r.remember()
    }
    if restartRequested {
      do { try scheduleRestart() } catch { restartRequested = false; alert(error); return .terminateCancel }
    }
    return .terminateNow
  }
  @objc func reviewUpdate() {
    update.check()
    guard update.ready else { return }
    let prompt = NSAlert()
    prompt.messageText = "Update ready"
    prompt.informativeText = "Restart SimplePDF to use the installed build. Your open documents will reopen."
    prompt.addButton(withTitle: "Restart")
    prompt.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
    if prompt.runModal() == .alertFirstButtonReturn { restartRequested = true; NSApp.terminate(nil) }
  }
  private func scheduleRestart() throws {
    let token = UUID().uuidString
    let file = Store.shared.folder.appendingPathComponent("restart-" + token + ".json")
    var groups: [[String]] = []
    var seen = Set<ObjectIdentifier>()
    let windows = readers.compactMap { $0.window } + libraryWindows
    for window in windows where !seen.contains(ObjectIdentifier(window)) {
      let tabs = window.tabbedWindows ?? [window]
      let paths = tabs.map { tab in readers.first { $0.window === tab }?.url.path ?? "" }
      groups.append(paths)
      seen.formUnion(tabs.map(ObjectIdentifier.init))
    }
    try JSONEncoder().encode(groups).write(to: file, options: .atomic)
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    helper.arguments = ["-c", """
      while kill -0 "$1" 2>/dev/null; do sleep 0.3; done
      exec /usr/bin/open -n -a "$2" --args --resume-update "$3"
      """, "simplepdf-restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath, token]
    do { try helper.run() } catch { try? FileManager.default.removeItem(at: file); throw error }
  }
  private func restoreRestart() {
    let args = ProcessInfo.processInfo.arguments
    guard let i = args.firstIndex(of: "--resume-update"), i + 1 < args.count,
      let id = UUID(uuidString: args[i+1]) else { return }
    let file = Store.shared.folder.appendingPathComponent("restart-" + id.uuidString + ".json")
    guard let data = try? Data(contentsOf: file), let groups = try? JSONDecoder().decode([[String]].self, from: data) else { return }
    try? FileManager.default.removeItem(at: file)
    for paths in groups {
      var parent: WorkspaceWindow?
      for path in paths {
        let next = showLibraryTab(in: parent)
        if !path.isEmpty { open(URL(fileURLWithPath: path), from: next) }
        parent = next
      }
    }
  }
  func release(_ reader: Reader) {
    readers.removeAll { $0 === reader }
    model.revision += 1
  }
  func open(_ url: URL) { open(url, from: activeWorkspace) }

  func open(_ url: URL, from parent: WorkspaceWindow?, document: PDFDocument? = nil) {
    if let existing = readers.first(where: { $0.url == url.standardizedFileURL }) {
      existing.window?.makeKeyAndOrderFront(nil)
      return
    }
    do {
      let reusable = parent?.libraryPage != nil ? parent : nil
      let previousFrame = reusable?.frame
      let reader = try Reader(url: url, store: reusable?.libraryPage?.store ?? .shared, in: reusable, document: document)
      guard let window = reader.window else { return }
      readers.append(reader)
      if let reusable { libraryWindows.removeAll { $0 === reusable } }
      else if let parent { parent.addTabbedWindow(window, ordered: .above) }
      reader.showWindow(nil)
      window.makeKeyAndOrderFront(nil)
      if let previousFrame, !window.styleMask.contains(.fullScreen) { window.setFrame(previousFrame, display: true) }
      model.revision += 1
    } catch { alert(error) }
  }

  @objc func pick() {
    let parent = activeWorkspace
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.pdf]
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

  @objc func newTab() { showLibraryTab(in: activeWorkspace) }
  @objc func newWindow() { showLibraryTab(in: nil) }

  @discardableResult func showLibraryTab(in parent: WorkspaceWindow?, shelf: Shelf = .recent, store: Store = .shared) -> WorkspaceWindow {
    let w = WorkspaceWindow(
      contentRect: NSRect(x: 0, y: 0, width: 940, height: 630),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.tabbingIdentifier = "SimplePDF.Documents"
    w.title = shelf.rawValue
    w.tab.title = shelf.rawValue
    let page = LibraryPage(window: w, shelf: shelf, store: store)
    w.libraryPage = page
    let host = NSHostingController(rootView: LibraryView(page: page).frame(minWidth: 680, minHeight: 420))
    host.sizingOptions = [.minSize]
    w.contentViewController = host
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
    if w.tabGroup?.isTabBarVisible == false { w.toggleTabBar(nil) }
    return w
  }

  func windowWillClose(_ notification: Notification) {
    guard let w = notification.object as? WorkspaceWindow else { return }
    w.libraryPage = nil
    libraryWindows.removeAll { $0 === w }
  }

  func library(_ shelf: Shelf = .recent) {
    if let w = activeWorkspace, let page = w.libraryPage {
      page.shelf = shelf
      w.makeKeyAndOrderFront(nil)
    } else {
      showLibraryTab(in: activeWorkspace, shelf: shelf)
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
  func menu() {
    let bar = NSMenu()
    func group(_ name: String) -> NSMenu {
      let m = NSMenu(title: name)
      let it = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
      it.submenu = m
      return m
    }
    let app = group("SimplePDF")
    app.addItem(
      menuItem("About SimplePDF", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
    app.addItem(menuItem("Settings…", #selector(settings), ",", target: self))
    app.addItem(.separator())
    app.addItem(menuItem("Hide SimplePDF", #selector(NSApplication.hide(_:)), "h"))
    app.addItem(menuItem("Quit SimplePDF", #selector(NSApplication.terminate(_:)), "q"))
    let file = group("File")
    for (s, sel, k) in [
      ("Open PDF…", #selector(pick), "o"), ("New Window", #selector(newWindow), "n"),
      ("New Tab", #selector(newTab), "t"), ("Documents", #selector(documents), "l"),
      ("Google Drive…", #selector(driveLibrary), ""), ("Sync Now", #selector(sync), ""),
    ] { file.addItem(menuItem(s, sel, k, target: self)) }
    file.addItem(.separator())
    file.addItem(menuItem("Save", #selector(Reader.saveAction), "s"))
    file.addItem(menuItem("Save a Copy…", #selector(Reader.saveCopy)))
    file.addItem(menuItem("Close", #selector(NSWindow.performClose(_:)), "w"))
    let edit = group("Edit")
    for (s, sel, k) in [
      ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
      ("Select All", "selectAll:", "a"),
    ] { edit.addItem(menuItem(s, NSSelectorFromString(sel), k)) }
    edit.addItem(menuItem("Find…", #selector(Reader.findText), "f"))
    let view = group("View")
    for (s, sel, k) in [
      ("Toggle Sidebar", #selector(Reader.toggleSidebar), ""),
      ("Zoom In", #selector(Reader.zoomInAction), "+"),
      ("Zoom Out", #selector(Reader.zoomOutAction), "-"), ("Fit Page", #selector(Reader.fit), "0"),
      ("Go to Page…", #selector(Reader.goPage), "g"),
    ] { view.addItem(menuItem(s, sel, k)) }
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
  app.delegate = App.shared
  app.run()
}
