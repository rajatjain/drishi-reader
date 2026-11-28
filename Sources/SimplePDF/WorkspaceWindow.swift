import AppKit
import PDFKit

final class WorkspaceWindow: NSWindow {
  var libraryPage: LibraryPage?

  override func newWindowForTab(_ sender: Any?) {
    App.shared.showLibraryTab(in: self)
  }
}

@MainActor final class LibraryPage: ObservableObject {
  let store: Store
  weak var window: WorkspaceWindow?
  @Published var shelf: Shelf?
  @Published private(set) var opening: URL?

  init(window: WorkspaceWindow, shelf: Shelf, store: Store) {
    self.store = store
    self.window = window
    self.shelf = shelf
  }

  func open(_ url: URL) {
    guard opening == nil, let window, window.libraryPage === self else { return }
    opening = url
    Task {
      defer { opening = nil }
      let pdf = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
      guard window.libraryPage === self else { return }
      guard let pdf else { alert(Failure("This file could not be opened as a PDF.")); return }
      App.shared.open(url, from: window, document: pdf)
    }
  }
}
