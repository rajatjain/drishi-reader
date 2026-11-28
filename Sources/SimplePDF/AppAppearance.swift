import AppKit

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
  private let runningID = Bundle.main.object(forInfoDictionaryKey: "SimplePDFBuildID") as? String
  private var timer: Timer?

  static func isReplacement(_ plist: Data, runningID: String, identifier: String) -> Bool {
    guard let info = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          let id = info["SimplePDFBuildID"] as? String, !id.isEmpty else { return false }
    return id != runningID
  }
  func check() {
    let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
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
    timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in Task { @MainActor in self.check() } }
    timer?.tolerance = 1
  }
}
