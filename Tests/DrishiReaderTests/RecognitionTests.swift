import AppKit
import PDFKit
import Testing
@testable import DrishiReader

private final class VisionFixture: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 8192)
      while true {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        body.append(contentsOf: buffer.prefix(n))
      }
    }
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let item = (json?["requests"] as? [[String: Any]])?.first
    let encoded = (item?["image"] as? [String: String])?["content"] ?? ""
    let feature = (item?["features"] as? [[String: String]])?.first?["type"]
    let key = request.value(forHTTPHeaderField: "X-Goog-Api-Key")
    let valid = request.url?.host == "vision.googleapis.com" && request.httpMethod == "POST"
      && feature == "DOCUMENT_TEXT_DETECTION" && Data(base64Encoded: encoded)?.starts(with: [137,80,78,71]) == true
    let status = key == "denied" ? 403 : valid ? 200 : 400
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    let jsonText = status == 200 ? #"{"responses":[{"fullTextAnnotation":{"text":"DRISHI आत्मा"}}]}"# : #"{"error":{"code":403}}"#
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(jsonText.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@MainActor @Test func recognitionGatesThePaletteAndRecognizesBothSelections() async throws {
  _ = NSApplication.shared
  let id = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: id))
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id)
  let store = Store(directory: dir)
  defer { prefs.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: dir) }
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [VisionFixture.self]
  var saved: String?
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let vision = VisionOCR(savedKey: nil, persist: { saved = $0 }, session: session, preferences: prefs)
  let url = dir.appendingPathComponent("Passage.pdf")
  var box = CGRect(x: 0, y: 0, width: 300, height: 400)
  let ctx = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
  ctx.beginPDFPage(nil)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
  ("A passage to select" as NSString).draw(at: CGPoint(x: 35, y: 200), withAttributes: [.font: NSFont.systemFont(ofSize: 16)])
  NSGraphicsContext.restoreGraphicsState()
  ctx.endPDFPage()
  ctx.closePDF()
  let reader = try Reader(url: url, store: store, vision: vision)
  defer { reader.close() }
  reader.showWindow(nil)
  reader.finishOpening(nil, position: nil)
  let window = try #require(reader.window)
  let page = try #require(reader.pdf.page(at: 0))
  let selection = try #require(page.selection(for: NSRange(location: 0, length: 9)))
  reader.canvas.currentSelection = selection
  reader.markupPalette.showSelection()
  func recognizeButton(_ view: NSView?) -> MarkupButton? {
    if let button = view as? MarkupButton, button.title == "Recognize text" { return button }
    return view?.subviews.lazy.compactMap { recognizeButton($0) }.first
  }
  #expect(recognizeButton(reader.markupPalette.surface) == nil)
  await vision.validate("denied")
  #expect(saved == nil && !vision.enabled)
  reader.toggleRecognitionArea()
  #expect(reader.recognitionArea == nil)
  await vision.validate("  working  ")
  #expect(saved == "working" && vision.enabled)
  #expect(vision.count(at: Date()) == 0)
  reader.markupPalette.showSelection()
  let action = try #require(recognizeButton(reader.markupPalette.surface))
  action.performClick(nil)
  await reader.recognitionTask?.value
  #expect(reader.recognitionHost?.rootView.status == "")
  #expect(vision.count(at: Date()) == 1)
  reader.toggleRecognitionArea()
  let area = try #require(reader.recognitionArea)
  let center = reader.canvas.convert(selection.bounds(for: page), from: page)
  func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
    try #require(NSEvent.mouseEvent(with: type, location: reader.canvas.convert(point, to: nil),
      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
      eventNumber: 1, clickCount: 1, pressure: 1))
  }
  area.mouseDown(with: try event(.leftMouseDown, CGPoint(x: center.minX, y: center.minY)))
  area.mouseUp(with: try event(.leftMouseUp, CGPoint(x: center.maxX, y: center.maxY)))
  await reader.recognitionTask?.value
  #expect(reader.recognitionArea == nil)
  #expect(vision.count(at: Date()) == 2)
  #expect(vision.count(at: Calendar.current.date(byAdding: .month, value: 1, to: Date())!) == 0)
  reader.toggleRecognitionArea()
  vision.remove()
  #expect(saved == nil && reader.recognitionArea == nil)
  reader.canvas.currentSelection = selection
  reader.markupPalette.showSelection()
  #expect(recognizeButton(reader.markupPalette.surface) == nil)
  let revoked = VisionOCR(savedKey: "denied", persist: { saved = $0 }, session: session, preferences: prefs)
  await #expect(throws: (any Error).self) { try await revoked.recognize(Data()) }
  #expect(!revoked.enabled && revoked.count(at: Date()) == 2)
}

@MainActor @Test(arguments: [0, 90, 180, 270]) func recognitionCropKeepsSelectedInk(rotation: Int) throws {
  var box = CGRect(x: 0, y: 0, width: 250, height: 300)
  let data = NSMutableData()
  let consumer = try #require(CGDataConsumer(data: data))
  let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
  ctx.beginPDFPage(nil)
  ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
  ctx.fill(box)
  let mark = CGRect(x: 60, y: 100, width: 38, height: 12)
  ctx.setFillColor(gray: 0, alpha: 1)
  ctx.fill(mark)
  ctx.endPDFPage()
  ctx.closePDF()
  let doc = try #require(PDFDocument(data: data as Data))
  let page = try #require(doc.page(at: 0))
  page.rotation = rotation
  page.setBounds(CGRect(x: 30, y: 40, width: 150, height: 200), for: .cropBox)
  let second = mark.offsetBy(dx: 10, dy: -22)
  let png = try RecognitionRegion.png([RecognitionRegion(page: page, lines: [mark, second])], box: .cropBox)
  let bitmap = try #require(NSBitmapImageRep(data: png))
  #expect(bitmap.pixelsWide == (rotation % 180 == 0 ? 48 : 34) * 4)
  var black = 0, red = 0
  for y in stride(from: 2, to: bitmap.pixelsHigh, by: 4) {
    for x in stride(from: 2, to: bitmap.pixelsWide, by: 4) {
      let c = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
      if c.redComponent < 0.1 { black += 1 }
      if c.redComponent > c.greenComponent + 0.45 && c.redComponent > c.blueComponent + 0.45 { red += 1 }
    }
  }
  #expect(black == 38 * 12)
  #expect(red == 38 * 12)
}
