import DrishiAIUI
import DrishiAI
import PDFKit
import SwiftUI

extension Reader {
  func toggleAI() {
    if let area = activeArea, area.palette != nil { area.askAI(); return }
    if let selection = canvas.currentSelection, selection.string?.isEmpty == false {
      canvas.clearSelection()
      askAboutSelection(selection)
      return
    }
    if aiHost != nil { closeAI(); return }
    showAI()
  }

  func showAI(preferences: UserDefaults = .standard) {
    endArea()
    guard aiHost == nil else { return }
    let chat = aiChat ?? ReaderChat(reader: self, connections: .shared)
    aiChat = chat
    chat.refreshContext()
    let host = NSHostingView(rootView: ReaderAISidebar(chat: chat) { [weak self] in self?.closeAI() })
    host.sizingOptions = []
    host.translatesAutoresizingMaskIntoConstraints = false
    readingPane.addSubview(host)
    aiHost = host
    updateAIFitLayout()
    readingPane.canvasTrailing.isActive = false
    let divider = AISidebarDivider(frame: .zero)
    divider.translatesAutoresizingMaskIntoConstraints = false
    readingPane.addSubview(divider)
    aiDivider = divider

    // Keep the preferred width intact while a smaller window temporarily limits it.
    let automatic = host.widthAnchor.constraint(equalTo: readingPane.widthAnchor, multiplier: 0.37)
    automatic.priority = .defaultHigh
    let defaultCap = host.widthAnchor.constraint(lessThanOrEqualToConstant: 460)
    defaultCap.priority = .init(760)
    let preferred = host.widthAnchor.constraint(equalToConstant: 0)
    preferred.priority = .init(800)
    let spaceForPDF = canvas.widthAnchor.constraint(greaterThanOrEqualToConstant: AISidebarDivider.documentMinimum)
    spaceForPDF.priority = .init(850)
    let minimum = host.widthAnchor.constraint(greaterThanOrEqualToConstant: AISidebarDivider.minimum)
    minimum.priority = .init(900)
    preferred.constant = preferences.double(forKey: AISidebarDivider.preferenceKey)
    preferred.isActive = preferred.constant > 0
    NSLayoutConstraint.activate([
      canvas.trailingAnchor.constraint(equalTo: host.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: readingPane.trailingAnchor),
      host.topAnchor.constraint(equalTo: canvas.topAnchor),
      host.bottomAnchor.constraint(equalTo: readingPane.bottomAnchor),
      host.widthAnchor.constraint(lessThanOrEqualTo: readingPane.widthAnchor,
                                  multiplier: AISidebarDivider.maximumFraction),
      automatic, defaultCap, spaceForPDF, minimum,
      divider.centerXAnchor.constraint(equalTo: host.leadingAnchor),
      divider.widthAnchor.constraint(equalToConstant: AISidebarDivider.hitWidth),
      divider.topAnchor.constraint(equalTo: host.topAnchor),
      divider.bottomAnchor.constraint(equalTo: host.bottomAnchor)
    ])
    divider.dimensions = { [weak host] in
      (host?.frame.width ?? 0, host?.superview?.bounds.width ?? 0)
    }
    divider.resize = { [weak host] width in
      preferred.constant = width
      preferred.isActive = width > 0
      preferences.set(width, forKey: AISidebarDivider.preferenceKey)
      host?.superview?.layoutSubtreeIfNeeded()
    }
    (window as? WorkspaceWindow)?.workspaceTabs.refresh()
  }

  func closeAI() {
    guard let host = aiHost else { return }
    aiDivider?.removeFromSuperview()
    host.removeFromSuperview()
    aiHost = nil
    readingPane.canvasTrailing.isActive = true
    updateAIFitLayout()
    window?.makeFirstResponder(canvas)
    (window as? WorkspaceWindow)?.workspaceTabs.refresh()
  }

  func askAboutSelection(_ selection: PDFSelection) {
    do {
      let source = try AIPageContext.selectionSource(selection, in: pdf)
      showAI()
      aiChat?.attach(source)
    } catch { alert(error) }
  }

  func attachArea(_ page: PDFPage, region: CGRect, action: ReaderChat.Action?) {
    do {
      let image = try Self.pagePNG(page, box: canvas.displayBox, region: region)
      let number = pdf.index(for: page) + 1
      let source = Source(label: "Area · p. \(number)", locator: String(number), images: [image])
      showAI()
      aiChat?.attach(source, action: action)
    } catch { alert(error) }
  }
}

typealias ReaderChat = AIChat

extension AIChat {
  convenience init(reader: Reader, connections: AIConnections) {
    let pages = AIPageContext(current: { [weak reader] in
      guard let reader, let page = reader.canvas.currentPage else { return 1 }
      return reader.pdf.index(for: page) + 1
    }, count: { [weak reader] in reader?.pdf.pageCount ?? 0 },
    selectArea: { [weak reader] in reader?.startArea() },
    load: { [weak reader] first, last in
      guard let doc = reader?.pdf, let box = reader?.canvas.displayBox else { throw CancellationError() }
      let source = try await AIPageContext.pageSource(doc, box: box, first: first, last: last)
      guard reader?.pdf === doc else { throw AIError("The document changed. Reselect your pages.") }
      return source
    })
    self.init(connections: connections, directory: reader.store.folder.appendingPathComponent("AI Chats"),
              key: reader.url.standardizedFileURL.path,
              canSave: { [weak reader] in reader?.pdf.isEncrypted == false },
              pages: pages, automatic: { [weak reader] in
                guard let reader else { throw CancellationError() }
                return try await pages.currentSource(title: FileRow.displayTitle(reader.entry.name))
              },
              jump: { [weak reader] locator in
                guard let reader, let number = Int(locator), let page = reader.pdf.page(at: number - 1) else { return }
                reader.visit { reader.showPage(page) }
              })
  }
}

struct ReaderAISidebar: View {
  let chat: AIChat
  let close: () -> Void

  var body: some View {
    AISidebar(chat: chat, close: close).modifier(ReaderAIStyle(sidebar: true))
  }
}

struct ReaderAIStyle: ViewModifier {
  var sidebar = false
  @AppStorage("material") private var material = "Follow macOS"
  @AppStorage("palette") private var palette = "system"
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceTransparency) private var reduced
  @Environment(\.colorSchemeContrast) private var contrast

  func body(content: Content) -> some View {
    let selected = palettes[palette]
    let index = scheme == .dark ? 1 : 0
    let glass = material != "Regular" && !reduced && contrast != .increased
    content.aiTheme(accent: selected.map { Color(nsColor: color($0.accent[index])) } ?? .accentColor,
                    surface: selected.map { Color(nsColor: color($0.surface[index])) } ?? Color(nsColor: .windowBackgroundColor),
                    glass: glass)
      .background {
        if sidebar {
          ReaderAIBackdrop(palette: palette, material: glass ? material : "Regular").allowsHitTesting(false)
        }
      }
  }
}

private struct ReaderAIBackdrop: NSViewRepresentable {
  let palette: String
  let material: String

  func makeNSView(context: Context) -> SidebarBackground { SidebarBackground(content: NSView()) }

  func updateNSView(_ view: SidebarBackground, context: Context) {
    view.applyAppearance(palette: palette, material: material)
  }
}
