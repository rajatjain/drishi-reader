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
      call("theme", settings)
      call("setFitPage", paginated)
    case "position":
      guard let revision, let cfi = data["cfi"] as? String, let chapter = data["chapter"] as? Int,
            let progress = data["progress"] as? Double, progress.isFinite else { return }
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

struct EPUBCanvas: NSViewRepresentable {
  let reader: EPUBReader
  func makeNSView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(reader, name: "reader")
    let view = WKWebView(frame: .zero, configuration: config)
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
