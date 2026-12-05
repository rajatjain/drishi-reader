import AppKit
import SwiftUI

/// All workspace tabs use the same title, flexible space, and trailing update item.
final class WorkspaceToolbar: NSToolbar, NSToolbarDelegate, NSSearchFieldDelegate {
  private weak var workspace: WorkspaceWindow?
  private let titleField: NSTextField
  private let status: NSTextField?
  private let searchField = NSSearchField()
  private var actions: [NSToolbarItem.Identifier] {
    if let page = workspace?.libraryPage {
      var items = ["open", "search"]
      if page.shelf == .drive { items.append("refresh") }
      return (items + ["sidebar"]).map { .init($0) }
    }
    if workspace?.epub != nil { return ["home", "find", "appearance", "sidebar"].map { .init($0) } }
    return (status == nil ? [] : [.init("status")]) + [.init("home"), .init("find"), .init("sidebar")]
  }

  init(in window: WorkspaceWindow, title: NSTextField? = nil, status: NSTextField? = nil) {
    workspace = window
    titleField = title ?? NSTextField(labelWithString: window.title)
    self.status = status
    super.init(identifier: NSToolbar.Identifier(window.libraryPage != nil ? "Library" :
      window.epub != nil ? "EPUBReader" : status == nil ? "LocalReader" : "DriveReader"))
    titleField.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
    titleField.lineBreakMode = .byTruncatingTail
    searchField.placeholderString = "Search"
    searchField.setAccessibilityLabel("Search documents")
    searchField.stringValue = window.libraryPage?.search ?? ""
    searchField.delegate = self
    delegate = self
    displayMode = .iconOnly
    window.titleVisibility = .hidden
    window.toolbar = self
    applyStyle()
  }

  func applyStyle() {
    let regular = defaults.string(forKey: "material") == "Regular"
    workspace?.toolbarStyle = regular ? .expanded : .unified
    if #available(macOS 26, *) {
      for item in items { item.isBordered = !regular && item.view == nil }
    }
  }

  func showUpdate(_ ready: Bool) {
    let id = NSToolbarItem.Identifier("restart")
    if let index = items.firstIndex(where: { $0.itemIdentifier == id }) {
      if !ready { removeItem(at: index) }
    } else if ready { insertItem(withItemIdentifier: id, at: items.count) }
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.init("documentTitle"), .flexibleSpace] + actions + [.init("restart")]
  }
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.init("documentTitle"), .flexibleSpace] + actions + (App.shared.update.ready ? [.init("restart")] : [])
  }
  func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
               willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    let item = NSToolbarItem(itemIdentifier: id)
    switch id.rawValue {
    case "documentTitle": item.view = titleField; item.label = "Title"; item.visibilityPriority = .high
    case "restart":
      let chip = NSHostingView(rootView: UpdateChip())
      chip.frame.size = chip.fittingSize
      item.view = chip; item.label = "Update ready"; item.visibilityPriority = .user
    case "status": item.view = status; item.label = "Sync Status"; status?.font = InterfaceFont.secondary
    case "search":
      searchField.frame.size = NSSize(width: 180, height: searchField.intrinsicContentSize.height)
      item.view = searchField; item.label = "Search documents"
    default:
      let symbol: String
      switch id.rawValue {
      case "home": symbol = "house"; item.label = "Home"; item.visibilityPriority = .high
      case "open": symbol = "folder"; item.label = "Open File…"
      case "sidebar": symbol = "sidebar.left"; item.label = "Toggle sidebar"
      case "find": symbol = "magnifyingglass"; item.label = "Find in document"
      case "appearance": symbol = "textformat"; item.label = "Reading appearance"
      case "refresh": symbol = "arrow.clockwise"; item.label = "Refresh"
      default: return nil
      }
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.label)
      item.toolTip = item.label; item.target = self; item.action = #selector(performAction(_:))
    }
    return item
  }

  @objc private func performAction(_ item: NSToolbarItem) {
    switch item.itemIdentifier.rawValue {
    case "home": App.shared.library(from: workspace)
    case "open": App.shared.pick()
    case "sidebar":
      (workspace?.delegate as? Reader)?.toggleSidebar()
      workspace?.libraryPage?.sidebarHidden.toggle()
      workspace?.epub?.sidebarHidden.toggle()
    case "find":
      (workspace?.delegate as? Reader)?.findText()
      workspace?.epub?.showFind = true
    case "appearance": workspace?.epub?.sidebarHidden = false; workspace?.epub?.appearanceTab = true
    case "refresh": Drive.shared.loadFiles(); Drive.shared.manual()
    default: break
    }
  }

  func controlTextDidChange(_ notification: Notification) { workspace?.libraryPage?.search = searchField.stringValue }
  func syncSearch(_ value: String) {
    if searchField.stringValue != value { searchField.stringValue = value }
  }
}
