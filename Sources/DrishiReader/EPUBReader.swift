import SwiftUI
import WebKit
import DrishiAIUI
import DrishiAI

extension URL {
  var isEPUB: Bool { pathExtension.lowercased() == "epub" }
}

struct EPUBPosition: Codable {
  let cfi, revision: String
  let chapter: Int
  let progress, readAt: Double
  var scrollOffset: Double? = nil
  var percentageLabel: String { "\(Int((progress * 100).rounded()))%" }
  var label: String { "Chapter \(chapter + 1) · \(percentageLabel)" }
}

// The bundled epub.js shell is shared with Drishi Feed. Only local bytes and reading
// preferences cross the bridge. A CFI belongs to the exact edition that produced it.
@MainActor final class EPUBReader: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler,
                                                   WKScriptMessageHandlerWithReply {
  let url: URL
  let store: Store
  weak var webView: WKWebView?
  static let shell = Bundle.module.url(forResource: "reader", withExtension: "html", subdirectory: "Resources/EPUB")
  @Published var askingAI = false
  private var aiSession: AIChat?
  var chat: AIChat {
    if let aiSession { return aiSession }
    let session = AIChat(directory: store.folder.appendingPathComponent("AI Chats"),
                         key: url.standardizedFileURL.path,
                         options: [AIContextOption("Visible Page", icon: "book") { [weak self] in
                           guard let self else { throw CancellationError() }
                           return try await self.pageSource()
                         }], automatic: { [weak self] in
                           guard let self else { throw CancellationError() }
                           return try await self.pageSource()
                         }, jump: { [weak self] locator in self?.call("showAISource", locator) })
    aiSession = session
    return session
  }

  private var pageNumber: Int?
  private func pageSource() async throws -> Source {
    guard let position else { throw AIError("Wait for the book to finish opening.") }
    let chapter = position.chapter + 1
    let page = paginated ? pageNumber : nil
    let location = "Ch. \(chapter) · " + (page.map { "p. \($0)" } ?? position.percentageLabel)
    let detail = page == nil ? "Chapter \(chapter) · Visible page" : (pageLabel ?? location)
    return try await AIPageContext.epubPage(in: webView, title: FileRow.displayTitle(entry.name), location: location, detail: detail)
  }

  @Published var appearanceTab = false
  @Published var sidebarHidden = false
  @Published var atStart = true
  @Published var atEnd = true
  @Published private(set) var pageLabel: String?
  @Published private(set) var locationLabel: String?
  @objc func nextScreen() { call("turn", 1) }
  @objc func previousScreen() { call("turn", -1) }
  @Published var showFind = false
  @Published var chapters: [String] = []
  @Published var position: EPUBPosition?
  @Published var fixedLayout = false
  @Published var error: String?
  @Published var matches = ""
  var settings: [String: Any] = [:]
  var paginated = false
  private var revision: String?
  private var entry: Entry
  private var opening: Task<Void, Never>?
  private var pendingSave: Task<Void, Never>?
  private var needsSave = false
  private var remember: Bool { defaults.object(forKey: "remember") as? Bool != false }

  init(url: URL, store: Store) {
    self.url = url
    self.store = store
    entry = store.entry(url) ?? Entry(path: url.path, name: url.lastPathComponent, opened: Date())
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    opening = Task {
      do {
        let url = self.url
        let (encoded, revision) = try await Task.detached(priority: .userInitiated) {
          let limit = 512 * 1024 * 1024
          if let length = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, length > limit {
            throw Failure("This EPUB exceeds the 512 MiB book size limit.")
          }
          let data = try Data(contentsOf: url, options: .mappedIfSafe)
          return (data.base64EncodedString(), digest(data))
        }.value
        try Task.checkCancellation()
        self.revision = revision
        let saved = remember && entry.epubPosition?.revision == revision ? entry.epubPosition : nil
        try await run("loadPublication", [encoded, saved?.cfi as Any? ?? NSNull(), settings, paginated,
                                          saved?.scrollOffset as Any? ?? NSNull()])
      } catch {
        if !Task.isCancelled { self.error = Self.message(error) }
      }
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    let url = action.request.url
    let shell = action.targetFrame?.isMainFrame == true && url == Self.shell
    let chapter = action.targetFrame?.isMainFrame == false && url?.scheme == "about"
    return shell || chapter ? .allow : .cancel
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    (webView as? EPUBWebView)?.discardPageTurn()
    error = "The EPUB reader closed unexpectedly. Reopen this tab to try again."
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame, let data = message.body as? [String: Any] else { return }
    switch data["type"] as? String {
    case "ready":
      chapters = data["chapters"] as? [String] ?? []
      fixedLayout = data["fixedLayout"] as? Bool ?? false
      entry.opened = Date()
      if entry.epubPosition?.revision != revision { entry.epubPosition = nil }
      needsSave = true
      flushPosition()
      if let view = webView as? EPUBWebView, let width = data["width"] as? CGFloat,
         let height = data["height"] as? CGFloat, view.bounds.size != NSSize(width: width, height: height) {
        view.scheduleResize()
      }
      call("setTheme", settings)
      call("setFitPage", paginated)
    case "position":
      guard let revision, let cfi = data["cfi"] as? String, let chapter = data["chapter"] as? Int,
            let progress = data["progress"] as? Double, progress.isFinite else { return }
      atStart = data["atStart"] as? Bool ?? false
      atEnd = data["atEnd"] as? Bool ?? false
      if data["chapterPages"] as? Bool == true, let page = data["displayPage"] as? Int,
         let total = data["displayTotal"] as? Int, page > 0, total >= page {
        pageNumber = page
        pageLabel = "Chapter \(chapter + 1) · Page \(page) of \(total)"
      } else { pageLabel = nil; pageNumber = nil }
      if let location = data["location"] as? Int, let total = data["total"] as? Int,
         location > 0, location <= total {
        locationLabel = "Location \(location.formatted()) of \(total.formatted())"
      } else { locationLabel = nil }
      position = EPUBPosition(cfi: cfi, revision: revision, chapter: chapter,
                              progress: min(1, max(0, progress)), readAt: Date().timeIntervalSince1970,
                              scrollOffset: data["scrollOffset"] as? Double)
      if askingAI { chat.refreshContext() }
      if remember {
        needsSave = true
        pendingSave?.cancel()
        pendingSave = Task {
          do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
          flushPosition()
        }
      }
    case "matches":
      let count = data["count"] as? Int ?? 0
      matches = count == 0 ? "No matches" : "\(data["index"] as? Int ?? 1) of \(count)"
    case "error": error = data["message"] as? String ?? "Could not open this book."
    default: break
    }
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                             replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
    guard message.frameInfo.isMainFrame, let view = webView as? EPUBWebView, message.webView === view,
          let data = message.body as? [String: Any] else {
      replyHandler(false, nil)
      return
    }
    switch data["phase"] as? String {
    case "begin":
      let left = data["left"] as? Bool ?? true
      Task { replyHandler(await view.preparePageTurn(left: left), nil) }
    case "finish":
      let changed = data["changed"] as? Bool ?? false
      Task {
        await view.finishPageTurn(changed: changed)
        replyHandler(true, nil)
      }
    default:
      replyHandler(false, nil)
    }
  }

  func flushPosition() {
    pendingSave?.cancel()
    pendingSave = nil
    guard needsSave, !chapters.isEmpty else { return }
    if remember, let position { entry.epubPosition = position }
    store.put(entry)
    needsSave = false
    App.shared.model.revision += 1
  }

  func close() {
    aiSession?.stop()
    opening?.cancel()
    flushPosition()
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pageTurn", contentWorld: .page)
    webView?.navigationDelegate = nil
    (webView as? EPUBWebView)?.discardPageTurn()
    (webView as? EPUBWebView)?.cancelResize()
    webView?.stopLoading()
    webView = nil
  }

  private static func message(_ error: Error) -> String {
    (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
  }

  private func run(_ function: String, _ arguments: [Any]) async throws {
    guard let webView else { throw CancellationError() }
    _ = try await webView.callAsyncJavaScript("await window[name](...args); return null",
      arguments: ["name": function, "args": arguments], in: nil, contentWorld: .page)
  }

  func call(_ function: String, _ arguments: Any...) {
    guard !chapters.isEmpty else { return }
    Task {
      do { try await run(function, arguments) }
      catch { if webView != nil { self.error = Self.message(error) } }
    }
  }
}

private final class EPUBWebView: WKWebView {
  weak var reader: EPUBReader?
  private var requestedSize: NSSize?
  private var resizeTask: Task<Void, Never>?
  private var pageTurnView: EPUBPageTurnView?

  func preparePageTurn(left: Bool) async -> Bool {
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
          window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor,
          resizeTask == nil, pageTurnView == nil, !bounds.isEmpty,
          let surface = superview as? EPUBPageSurface, let reader, reader.paginated else { return false }

    let pageFrame = surface.bounds
    let contentFrame = frame
    let configuration = WKSnapshotConfiguration()
    configuration.afterScreenUpdates = false
    let image: NSImage? = await withCheckedContinuation { continuation in
      var completed = false
      func finish(_ image: NSImage?) {
        guard !completed else { return }
        completed = true
        continuation.resume(returning: image)
      }
      let deadline = Task {
        do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
        finish(nil)
      }
      takeSnapshot(with: configuration) { image, _ in
        deadline.cancel()
        finish(image)
      }
    }
    guard let image, reader.webView === self, reader.paginated,
          window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor,
          resizeTask == nil, superview === surface,
          surface.bounds == pageFrame, frame == contentFrame else { return false }

    let paper = color(reader.settings["background"] as? String ?? "#fffefa")
    let overlay = EPUBPageTurnView(frame: pageFrame, image: image, contentFrame: contentFrame,
                                   paper: paper, left: left)
    pageTurnView = overlay
    surface.addSubview(overlay, positioned: .above, relativeTo: self)
    return true
  }

  func finishPageTurn(changed: Bool) async {
    guard let overlay = pageTurnView else { return }
    defer { discardPageTurn() }
    guard changed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

    let started = ProcessInfo.processInfo.systemUptime
    let duration = 0.32
    while pageTurnView === overlay, window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor {
      let fraction = (ProcessInfo.processInfo.systemUptime - started) / duration
      guard fraction < 1 else { return }
      overlay.progress = CGFloat(fraction * fraction * (3 - 2 * fraction))
      do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
    }
  }

  func discardPageTurn() {
    pageTurnView?.removeFromSuperview()
    pageTurnView = nil
  }

  override func setFrameSize(_ newSize: NSSize) {
    let previous = bounds.size
    super.setFrameSize(newSize)
    if previous != bounds.size {
      discardPageTurn()
      scheduleResize()
    }
  }

  func cancelResize() {
    resizeTask?.cancel()
    requestedSize = nil
  }

  func scheduleResize() {
    guard let reader, !reader.chapters.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
    requestedSize = bounds.size
    guard resizeTask == nil else { return }
    resizeTask = Task {
      defer { resizeTask = nil }
      // Coalesce layout passes before touching the chapter frames.
      do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
      let config = WKSnapshotConfiguration()
      config.afterScreenUpdates = false
      let image = try? await takeSnapshot(configuration: config)
      guard !Task.isCancelled else { return }
      let cover = NSImageView(frame: bounds)
      if let image {
        cover.image = image
        cover.imageScaling = .scaleNone
        cover.imageAlignment = .alignTopLeft
        cover.autoresizingMask = [.width, .height]
        cover.wantsLayer = true
        let paper = reader.settings["background"] as? String ?? "#fffefa"
        cover.layer?.backgroundColor = color(paper).cgColor
        cover.identifier = .init("EPUBReflowSnapshot")
        addSubview(cover, positioned: .above, relativeTo: nil)
      }
      defer { cover.removeFromSuperview() }
      // Keep the original passage on screen through consecutive live-resize events.
      while let size = requestedSize, !Task.isCancelled {
        requestedSize = nil
        do {
          _ = try await callAsyncJavaScript("await resizeToViewport(width, height); return null",
            arguments: ["width": size.width, "height": size.height], in: nil, contentWorld: .page)
        } catch {
          if !Task.isCancelled { reader.error = error.localizedDescription }
          return
        }
      }
    }
  }
}

// The snapshot covers the entire sheet, including the margins around WebKit.
private final class EPUBPageSurface: NSView {
  let webView: EPUBWebView
  var insets: NSEdgeInsets = .init() { didSet { needsLayout = true } }
  override var isFlipped: Bool { true }

  init(webView: EPUBWebView) {
    self.webView = webView
    super.init(frame: .zero)
    addSubview(webView)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    let contentFrame = NSRect(x: insets.left, y: insets.top,
                              width: max(0, bounds.width - insets.left - insets.right),
                              height: max(0, bounds.height - insets.top - insets.bottom))
    if webView.frame != contentFrame {
      webView.discardPageTurn()
      webView.frame = contentFrame
    }
  }
}

struct EPUBCanvas: NSViewRepresentable {
  let reader: EPUBReader
  let insets: NSEdgeInsets

  func makeNSView(context: Context) -> NSView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(reader, name: "reader")
    config.userContentController.addScriptMessageHandler(reader, contentWorld: .page, name: "pageTurn")
    let view = EPUBWebView(frame: .zero, configuration: config)
    view.reader = reader
    reader.webView = view
    view.navigationDelegate = reader
    let surface = EPUBPageSurface(webView: view)
    surface.insets = insets
    if let shell = EPUBReader.shell {
      view.loadFileURL(shell, allowingReadAccessTo: shell.deletingLastPathComponent())
    } else {
      DispatchQueue.main.async { reader.error = "The bundled EPUB reader is missing." }
    }
    return surface
  }

  func updateNSView(_ view: NSView, context: Context) {
    (view as? EPUBPageSurface)?.insets = insets
  }
}
