import SwiftUI
import WebKit

extension URL {
  var isEPUB: Bool { pathExtension.lowercased() == "epub" }
}

struct EPUBPosition: Codable {
  let cfi, revision: String
  let chapter: Int
  let progress, readAt: Double
  var label: String { "Chapter \(chapter + 1) · \(Int((progress * 100).rounded()))%" }
}

// The bundled epub.js shell is shared with FeedBasket. Only local bytes and reading
// preferences cross the bridge. A CFI belongs to the exact edition that produced it.
@MainActor final class EPUBReader: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
  let url: URL
  private let store: Store
  weak var webView: WKWebView?
  static let shell = Bundle.module.url(forResource: "reader", withExtension: "html", subdirectory: "Resources/EPUB")
  @Published var appearanceTab = false
  @Published var sidebarHidden = false
  static let sidebarWidths: ClosedRange<CGFloat> = 180...340
  @Published private(set) var sidebarWidth: CGFloat = 216

  func restoreSidebarWidth(_ sessionWidth: CGFloat?) {
    // Older sessions recorded the split view's automatic expansion, up to 500 points.
    let saved = defaults.object(forKey: "epubSidebarWidth") as? Double
    let width = sessionWidth.flatMap { Self.sidebarWidths.contains($0) ? $0 : nil } ?? saved ?? 216
    sidebarWidth = min(max(width, Self.sidebarWidths.lowerBound), Self.sidebarWidths.upperBound)
  }
  func resizeSidebar(to width: CGFloat) {
    sidebarWidth = min(max(width, Self.sidebarWidths.lowerBound), Self.sidebarWidths.upperBound)
    defaults.set(sidebarWidth, forKey: "epubSidebarWidth")
  }
  @Published var atStart = true
  @Published var atEnd = true
  @Published var pageLabel: String?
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
        let saved = entry.epubPosition
        let start = remember && saved?.revision == revision ? saved?.cfi : nil
        try await run("loadPublication", [encoded, start as Any? ?? NSNull(), settings, paginated])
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
      call("theme", settings)
      call("setFitPage", paginated)
    case "position":
      guard let revision, let cfi = data["cfi"] as? String, let chapter = data["chapter"] as? Int,
            let progress = data["progress"] as? Double, progress.isFinite else { return }
      atStart = data["atStart"] as? Bool ?? false
      atEnd = data["atEnd"] as? Bool ?? false
      if data["chapterPages"] as? Bool == true, let page = data["displayPage"] as? Int,
         let total = data["displayTotal"] as? Int, page > 0, total >= page {
        pageLabel = "Chapter \(chapter + 1) · Page \(page) of \(total)"
      } else { pageLabel = nil }
      position = EPUBPosition(cfi: cfi, revision: revision, chapter: chapter,
                              progress: min(1, max(0, progress)), readAt: Date().timeIntervalSince1970)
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
    opening?.cancel()
    flushPosition()
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
    webView?.navigationDelegate = nil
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

  override func setFrameSize(_ newSize: NSSize) {
    let previous = bounds.size
    super.setFrameSize(newSize)
    if previous != bounds.size { scheduleResize() }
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

struct EPUBCanvas: NSViewRepresentable {
  let reader: EPUBReader
  func makeNSView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(reader, name: "reader")
    let view = EPUBWebView(frame: .zero, configuration: config)
    view.reader = reader
    reader.webView = view
    view.navigationDelegate = reader
    if let shell = EPUBReader.shell {
      view.loadFileURL(shell, allowingReadAccessTo: shell.deletingLastPathComponent())
    } else {
      DispatchQueue.main.async { reader.error = "The bundled EPUB reader is missing." }
    }
    return view
  }
  func updateNSView(_ view: WKWebView, context: Context) {}
}
