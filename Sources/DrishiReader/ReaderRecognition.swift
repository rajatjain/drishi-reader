import AppKit
import PDFKit
import SwiftUI

struct RecognitionRegion {
  let page: PDFPage
  let lines: [CGRect]

  // Keep unselected words on the first and last lines out of the uploaded image.
  static func png(_ regions: [Self], box: PDFDisplayBox) throws -> Data {
    struct Fragment {
      let page: CGPDFPage
      let transform: CGAffineTransform
      let lines: [CGRect]
      let bounds: CGRect
    }
    let fragments = regions.compactMap { region -> Fragment? in
      guard let page = region.page.pageRef else { return nil }
      let bounds = region.page.bounds(for: box)
      let lines = region.lines.map { $0.standardized.intersection(bounds) }.filter { !$0.isEmpty }
      guard !lines.isEmpty else { return nil }
      let transform = region.page.transform(for: box)
      let crop = lines.reduce(CGRect.null) { $0.union($1.applying(transform)) }
      return Fragment(page: page, transform: transform, lines: lines, bounds: crop)
    }
    let width = fragments.map { $0.bounds.width }.max() ?? 0
    let height = fragments.reduce(CGFloat.zero) { $0 + $1.bounds.height + 4 }
    guard width > 0, height > 0, width.isFinite, height.isFinite else { throw Failure("Select a passage on the page.") }
    let scale = min(4, 4096 / max(width, height))
    let w = max(1, Int(ceil(width * scale))), h = max(1, Int(ceil(height * scale)))
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure("Could not render the selection.") }
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: scale, y: scale)
    var top = height
    for fragment in fragments {
      ctx.saveGState()
      ctx.translateBy(x: -fragment.bounds.minX, y: top - fragment.bounds.maxY)
      ctx.concatenate(fragment.transform)
      ctx.clip(to: fragment.lines)
      ctx.drawPDFPage(fragment.page)
      ctx.restoreGState()
      top -= fragment.bounds.height + 4
    }
    guard let image = ctx.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw Failure("Could not encode the selection.") }
    return data
  }
}

struct RecognitionResult: View {
  var status: String
  @ViewState var text: String
  var close: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Recognized text").font(.headline)
        Spacer()
        Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain)
          .help("Close recognized text").accessibilityLabel("Close recognized text")
      }
      Text("Google Cloud Vision").font(.caption).foregroundStyle(.secondary)
      if status.isEmpty {
        TextEditor(text: $text).font(.body)
        Button("Copy text") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(text, forType: .string)
        }.disabled(text.isEmpty)
      } else { Text(status).fixedSize(horizontal: false, vertical: true); Spacer() }
    }.padding(12).background(.regularMaterial)
  }
}

extension Reader {
  func toggleRecognitionArea() {
    if recognitionArea != nil { endArea(); return }
    guard vision.enabled else { return }
    startArea(capture: false)
  }
  @objc func visionAvailabilityChanged() {
    (window as? WorkspaceWindow)?.workspaceTabs.refresh()
    if !vision.enabled, recognitionArea != nil { endArea() }
    if markupPalette.isShown, markupPalette.target == nil { markupPalette.showSelection() }
  }
  func recognize(_ regions: [RecognitionRegion]) {
    guard vision.enabled else { return }
    markupPalette.dismiss()
    closeRecognitionResult()
    do {
      let png = try RecognitionRegion.png(regions, box: canvas.displayBox)
      showRecognitionResult(status: "Recognizing…")
      recognitionTask = Task { [weak self, vision] in
        do {
          let text = try await vision.recognize(png)
          guard !Task.isCancelled else { return }
          self?.showRecognitionResult(status: text.isEmpty ? "No text found in this selection." : "", text: text)
        } catch {
          guard !Task.isCancelled else { return }
          self?.showRecognitionResult(status: error.localizedDescription)
        }
      }
    } catch { showRecognitionResult(status: error.localizedDescription) }
  }
  func closeRecognitionResult() {
    recognitionTask?.cancel()
    recognitionTask = nil
    recognitionHost?.removeFromSuperview()
    recognitionHost = nil
    readingPane.canvasTrailing.isActive = true
  }
  private func showRecognitionResult(status: String, text: String = "") {
    recognitionHost?.removeFromSuperview()
    let host = NSHostingView(rootView: RecognitionResult(status: status, text: text) { [weak self] in
      self?.closeRecognitionResult()
    })
    host.translatesAutoresizingMaskIntoConstraints = false
    readingPane.addSubview(host)
    readingPane.canvasTrailing.isActive = false
    NSLayoutConstraint.activate([
      canvas.trailingAnchor.constraint(equalTo: host.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: readingPane.trailingAnchor),
      host.topAnchor.constraint(equalTo: canvas.topAnchor),
      host.bottomAnchor.constraint(equalTo: readingPane.bottomAnchor),
      host.widthAnchor.constraint(equalTo: readingPane.widthAnchor, multiplier: 0.36)
    ])
    recognitionHost = host
  }
}
