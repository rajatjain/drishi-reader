import AppKit
import CoreImage
import SwiftUI

enum DockArtwork {
  static let original = Bundle.module.url(forResource: "CobaltSpread", withExtension: "png", subdirectory: "Resources")
    .flatMap(NSImage.init(contentsOf:))

  // Interpolate between the red and blue channels of the cobalt artwork.
  // Neutral pixels (paper, reflections and shadows) retain their brightness.
  static func image(palette: String) -> NSImage? {
    let tint: (CGFloat, CGFloat, CGFloat)
    switch palette {
    case "ink": tint = (0.21, 0.23, 0.27)
    case "eucalyptus": tint = (0.12, 0.52, 0.42)
    case "apricot": tint = (0.97, 0.55, 0.25)
    default: return original
    }
    guard let original,
      let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { return nil }
    func channel(_ weight: CGFloat) -> CIVector {
      CIVector(x: 1 - weight, y: 0, z: weight, w: 0)
    }
    let source = CIImage(cgImage: cgImage)
    let result = source.applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": channel(tint.0), "inputGVector": channel(tint.1),
      "inputBVector": channel(tint.2)
    ])
    let context = CIContext(options: [.workingColorSpace: NSNull()])
    guard let output = context.createCGImage(result, from: source.extent) else { return original }
    return NSImage(cgImage: output, size: original.size)
  }
}

@MainActor final class InstalledUpdate: ObservableObject {
  @Published private(set) var ready = false
  let bundleURL = Bundle.main.bundleURL
  private let runningID = InstalledUpdate.buildID(Bundle.main.infoDictionary ?? [:])
  private var timer: Timer?

  private static func buildID(_ info: [String: Any]) -> String? {
    info["DrishiReaderBuildID"] as? String ?? info["SimplePDFBuildID"] as? String
  }

  static func isReplacement(_ plist: Data, runningID: String, identifier: String) -> Bool {
    guard let info = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          let id = buildID(info), !id.isEmpty else { return false }
    return id != runningID
  }
  func check() {
    let url = bundleURL.appendingPathComponent("Contents/Info.plist")
    let changed = runningID.flatMap { current in
      (try? Data(contentsOf: url)).map { Self.isReplacement($0, runningID: current, identifier: Bundle.main.bundleIdentifier ?? "") }
    } ?? false
    if ready != changed {
      ready = changed
      let windows = App.shared.readers.compactMap(\.window) + App.shared.libraryWindows
      for window in windows { (window.toolbar as? WorkspaceToolbar)?.showUpdate(changed) }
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
        Text("Restart Drishi Reader to use the new build. Your documents will reopen.")
        HStack {
          Spacer()
          Button("Later") { showing = false }.keyboardShortcut(.cancelAction)
          Button("Restart") { showing = false; App.shared.restartForUpdate() }.keyboardShortcut(.defaultAction)
        }.font(Font(InterfaceFont.action))
      }.font(Font(InterfaceFont.body)).padding().frame(width: 265)
    }
  }
}
