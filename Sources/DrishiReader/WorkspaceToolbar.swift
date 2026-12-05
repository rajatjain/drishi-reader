import AppKit
import SwiftUI

/// The tab strip shares the native title bar with window controls and document actions.
final class WorkspaceToolbar: NSToolbar, NSToolbarDelegate {
  private weak var workspace: WorkspaceWindow?
  private let status: NSTextField?
  private var actions: [NSToolbarItem.Identifier] {
    if let page = workspace?.libraryPage { return page.shelf == .drive ? [.init("refresh")] : [] }
    return workspace?.epub != nil ? [.init("appearance")] : status == nil ? [] : [.init("status")]
  }

  init(in window: WorkspaceWindow, status: NSTextField? = nil) {
    workspace = window
    self.status = status
    super.init(identifier: NSToolbar.Identifier(window.libraryPage != nil ? "Library" :
      window.epub != nil ? "EPUBReader" : status == nil ? "LocalReader" : "DriveReader"))
    delegate = self
    displayMode = .iconOnly
    window.titleVisibility = .hidden
    window.toolbar = self
    window.installWorkspaceTabs()
    applyStyle()
  }

  func applyStyle() {
    let regular = defaults.string(forKey: "material") == "Regular"
    workspace?.toolbarStyle = .unifiedCompact
    if #available(macOS 26, *) {
      for item in items { item.isBordered = !regular && item.view == nil }
    }
  }

  func showUpdate(_ ready: Bool) {
    let id = NSToolbarItem.Identifier("restart")
    if let index = items.firstIndex(where: { $0.itemIdentifier == id }) {
      if !ready { removeItem(at: index) }
    } else if ready { insertItem(withItemIdentifier: id, at: items.firstIndex { $0.itemIdentifier.rawValue == "tabActions" } ?? items.count) }
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.init("tabs")] + actions + [.init("restart"), .init("tabActions")]
  }
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.init("tabs")] + actions + (App.shared.update.ready ? [.init("restart")] : []) + [.init("tabActions")]
  }
  func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
               willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    let item = NSToolbarItem(itemIdentifier: id)
    switch id.rawValue {
    case "tabs":
      guard let workspace else { return nil }
      item.view = workspace.workspaceTabs.makeTabsView()
      item.minSize = NSSize(width: 62, height: 28)
      item.maxSize = NSSize(width: 10000, height: 28)
      item.label = "Document tabs"
      item.visibilityPriority = .user
      item.isBordered = false
    case "tabActions":
      guard let workspace else { return nil }
      let controls = NSHostingView(rootView: WorkspaceTabActions(strip: workspace.workspaceTabs))
      controls.frame.size = controls.fittingSize
      item.view = controls
      item.label = "Search, sidebar, and add file"
      item.visibilityPriority = .user
      item.isBordered = false
    case "restart":
      let chip = NSHostingView(rootView: UpdateChip())
      chip.frame.size = chip.fittingSize
      item.view = chip; item.label = "Update ready"; item.visibilityPriority = .user
    case "status": item.view = status; item.label = "Sync Status"; status?.font = InterfaceFont.secondary
    default:
      let symbol: String
      switch id.rawValue {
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
    case "appearance": workspace?.epub?.sidebarHidden = false; workspace?.epub?.appearanceTab = true
    case "refresh": Drive.shared.loadFiles(); Drive.shared.manual()
    default: break
    }
  }

}
