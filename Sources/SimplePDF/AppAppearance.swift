import AppKit
import SwiftUI

enum DockArtwork {
  static func name(matchPalette: Bool, palette: String, material: String, supportsGlass: Bool) -> String {
    guard matchPalette, ["blue", "ink", "eucalyptus", "apricot"].contains(palette) else { return "burgundy" }
    return palette + (supportsGlass && material != "Regular" ? "-glass" : "-regular")
  }
  static func image(_ name: String) -> NSImage? {
    Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources/OpenSpread")
      .flatMap(NSImage.init(contentsOf:))
  }
}

@MainActor final class InstalledUpdate: ObservableObject {
  @Published private(set) var ready = false
  let bundleURL = Bundle.main.bundleURL
  private let runningID = Bundle.main.object(forInfoDictionaryKey: "SimplePDFBuildID") as? String
  private var timer: Timer?

  static func isReplacement(_ plist: Data, runningID: String, identifier: String) -> Bool {
    guard let info = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          let id = info["SimplePDFBuildID"] as? String, !id.isEmpty else { return false }
    return id != runningID
  }
  func check() {
    let url = bundleURL.appendingPathComponent("Contents/Info.plist")
    let changed = runningID.flatMap { current in
      (try? Data(contentsOf: url)).map { Self.isReplacement($0, runningID: current, identifier: Bundle.main.bundleIdentifier ?? "") }
    } ?? false
    if ready != changed {
      ready = changed
      for reader in App.shared.readers { reader.updateRestartItem() }
    }
  }
  func start() {
    guard runningID != nil else { return }
    check()
    timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in Task { @MainActor in self.check() } }
    timer?.tolerance = 1
  }
}

struct UpdateChip: View {
  @ViewState private var showing = false
  var body: some View {
    Button { showing = true } label: {
      Image(systemName: "arrow.up.circle")
        .foregroundStyle(Color.accentColor)
        .frame(width: 25, height: 23)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Update ready")
    .help("Restart to use the installed update")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 10) {
        Text("Update ready").font(.headline)
        Text("Restart SimplePDF to use the new build. Your documents will reopen.")
        HStack {
          Spacer()
          Button("Later") { showing = false }.keyboardShortcut(.cancelAction)
          Button("Restart") { showing = false; App.shared.restartForUpdate() }.keyboardShortcut(.defaultAction)
        }
      }.padding().frame(width: 265)
    }
  }
}
