import PDFKit
import SQLite3
import Testing

@testable import DrishiReader

private func fixture(_ name: String) throws -> Data {
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/preservation")
  return try Data(contentsOf: dir.appendingPathComponent(name + ".pdf"))
}
private func revised(_ base: Data, _ edits: [[String: Any]]) throws -> Data {
  try base + CoreRevision.tail(base: base, edits: edits)
}
private func mark(_ id: String, _ page: Int, _ type: String) -> [String: Any] {
  [
    "kind": "mark", "subtype": type, "page": page, "id": id, "rect": [28, 70, 108, 84],
    "color": [1, 0, 0],
  ]
}
@Test func independentMarksOnSameInsertedPage() throws {
  let base = try fixture("base")
  let insert: [String: Any] = [
    "kind": "importPages", "at": 1, "data": try fixture("insert").base64EncodedString(),
    "pages": [0],
  ]
  let left = try revised(base, [insert, mark("left", 1, "StrikeOut")])
  let right = try revised(base, [insert, mark("right", 1, "Underline")])
  let result = try #require(Merge.reconcile(base: base, local: left, remote: right))
  let pdf = try #require(PDFDocument(data: result))
  #expect(pdf.pageCount == 3)
  #expect(Set(pdf.page(at: 1)!.annotations.compactMap(\.type)) == ["Underline", "StrikeOut"])
  #expect(Merge.reconcile(base: base, local: left, remote: result) == result)
}
@Test func thirdPartyNoteAndPopupSurviveConcurrentHighlight() throws {
  let base = try fixture("base")
  let local = try fixture("external-local")
  let remote = try revised(base, [mark("remote", 1, "Highlight")])
  let result = try #require(Merge.reconcile(base: base, local: local, remote: remote))
  let pdf = try #require(PDFDocument(data: result))
  let note = try #require(pdf.page(at: 0)?.annotations.first(where: { $0.type == "Text" }))
  #expect(note.contents == "Local margin note")
  #expect(note.popup != nil)
  #expect(pdf.page(at: 1)?.annotations.first?.type == "Highlight")
}
@Test func externalBookmarkStyleSurvivesRename() throws {
  let base = try fixture("base")
  let remote = try fixture("remote")
  func rename(_ title: String) -> [String: Any] {
    ["kind": "bookmark", "action": "rename", "path": [0], "title": title]
  }
  let local = try revised(base, [rename("New title")])
  let result = try #require(Merge.reconcile(base: base, local: local, remote: remote))
  let source = try CoreRevision.inspect(remote).outline[0]
  let merged = try CoreRevision.inspect(result).outline[0]
  #expect(source.style != (try CoreRevision.inspect(base)).outline[0].style)
  #expect(source.style == merged.style && merged.title == "New title")
  let other = try revised(remote, [rename("Different title")])
  #expect(Merge.reconcile(base: base, local: local, remote: other) == nil)
}
@Test @MainActor func libraryRetainsAndRetriesLockedWrites() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  var store: Store? = Store(directory: dir)
  let url = dir.appendingPathComponent("one.pdf")
  let newURL = dir.appendingPathComponent("two.pdf")
  try fixture("base").write(to: newURL)
  var entry = Entry(path: url.path, name: "one", opened: Date())
  entry.position = Position(page: 0, x: 0, y: 0, readAt: 100)
  #expect(store!.put(entry))
  var db: OpaquePointer?
  #expect(sqlite3_open(dir.appendingPathComponent("library.sqlite").path, &db) == SQLITE_OK)
  defer { sqlite3_close(db) }
  #expect(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
  entry.position = Position(page: 4, x: 0, y: 0, readAt: 200)
  #expect(!store!.put(entry))
  do {
    let reader = try Reader(url: newURL, store: store!)
    defer { reader.refreshTimer?.invalidate() }
    #expect(reader.entry.path == newURL.path)
    #expect(store!.entry(url)?.position?.page == 4)
    #expect(store!.entries().count == 2)
  }
  store = nil
  let restarted = Store(directory: dir)
  #expect(restarted.entry(newURL) != nil && restarted.entry(url)?.position?.page == 4)
  #expect(sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK)
  for _ in 0..<100 where restarted.persistenceIssue != nil {
    try await Task.sleep(nanoseconds: 30_000_000)
  }
  #expect(restarted.persistenceIssue == nil)
  let reopened = Store(directory: dir)
  #expect(reopened.entries().count == 2 && reopened.entry(url)?.position?.page == 4)
}
private final class LocationFixture: URLProtocol {
  static var timestamp = 10000
  static var returnLocation = false
  static var prefix = ""
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let data: Data
    switch request.url!.path {
    case "/token": data = Data(#"{"access_token":"fixture"}"#.utf8)
    case "/drive/v3/files":
      data = try! JSONSerialization.data(withJSONObject: [
        "files": Self.returnLocation ? [["name": Self.prefix + "elsewhere", "id": "loc"]] : []
      ])
    default:
      data = try! JSONSerialization.data(withJSONObject: [
        "version": 1, "document": "doc", "device": "elsewhere",
        "position": ["version": 1, "page": 1, "x": 0.2, "y": 0.5, "readAt": Self.timestamp],
      ])
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
@Test @MainActor func idleReaderAppliesLaterRemotePosition() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let url = dir.appendingPathComponent("idle.pdf")
  try fixture("base").write(to: url)
  let e = Entry(
    path: url.path, name: "idle.pdf", driveID: "doc", account: "fixture", opened: Date())
  store.put(e)
  let original = defaults.object(forKey: "remember")
  defer {
    if let original {
      defaults.set(original, forKey: "remember")
    } else {
      defaults.removeObject(forKey: "remember")
    }
    defaults.removeObject(forKey: "position.sent." + url.path)
  }
  defaults.set(true, forKey: "remember")
  let r = try Reader(url: url, store: store)
  defer { r.refreshTimer?.invalidate() }
  let cfg = URLSessionConfiguration.ephemeral
  cfg.protocolClasses = [LocationFixture.self]
  let drive = Drive(
    store: store, session: URLSession(configuration: cfg),
    credentials: .init(
      client: .init(client_id: "fixture", client_secret: nil), refresh: "fixture",
      account: "fixture"))
  r.canvas.displayMode = .singlePage
  r.canvas.go(to: r.pdf.page(at: 0)!)
  LocationFixture.returnLocation = false
  LocationFixture.prefix = "position-v1-" + digest(Data("doc".utf8)) + "-"
  try await drive.syncPosition(e, url: url, reader: r)
  LocationFixture.returnLocation = true
  drive.lastPositionCheck.removeAll()
  try await drive.syncPosition(e, url: url, reader: r)
  #expect(store.entry(url)?.position?.page == 1)
  #expect(r.canvas.currentPage.map { r.pdf.index(for: $0) } == 1)
  // A reader who has navigated locally keeps their current view.
  r.canvas.go(to: r.pdf.page(at: 0)!)
  r.canResumeRemote = false
  LocationFixture.timestamp += 100
  drive.lastPositionCheck.removeAll()
  try await drive.syncPosition(e, url: url, reader: r)
  #expect(r.canvas.currentPage.map { r.pdf.index(for: $0) } == 0)
}

@Test func deletingBookmarkedPageRetargetsNestedOutline() throws {
  let result = try revised(fixture("full"), [["kind": "deletePage", "page": 1]])
  let pdf = try #require(PDFDocument(data: result))
  let chapter = try #require(pdf.outlineRoot?.child(at: 0))
  #expect(pdf.pageCount == 2)
  #expect(chapter.child(at: 0)?.destination?.page === pdf.page(at: 1))
  #expect(pdf.page(at: 1)?.string?.contains("Page 3") == true)
  let again = try revised(result, [["kind": "deletePage", "page": 1]])
  let last = try #require(PDFDocument(data: again))
  #expect(last.outlineRoot?.child(at: 0)?.child(at: 0)?.destination?.page === last.page(at: 0))
}
@Test(arguments: [[1], [0, 1, 2]]) func copiedPageRegistersFormFields(pages: [Int]) throws {
  let original = try fixture("full")
  let result = try revised(
    fixture("base"),
    [["kind": "importPages", "data": original.base64EncodedString(), "pages": pages, "at": 0]])
  let provider = try #require(CGDataProvider(data: result as CFData))
  let doc = try #require(CGPDFDocument(provider))
  var form: CGPDFDictionaryRef?
  var fields: CGPDFArrayRef?
  var field: CGPDFDictionaryRef?
  #expect(CGPDFDictionaryGetDictionary(try #require(doc.catalog), "AcroForm", &form))
  #expect(CGPDFDictionaryGetArray(try #require(form), "Fields", &fields))
  #expect(CGPDFArrayGetCount(try #require(fields)) == 1)
  #expect(CGPDFArrayGetDictionary(try #require(fields), 0, &field))
  func value(_ key: String) throws -> String? {
    var str: CGPDFStringRef?
    guard CGPDFDictionaryGetString(try #require(field), key, &str), let str else { return nil }
    return CGPDFStringCopyTextString(str) as String?
  }
  #expect(try value("T") == "Passenger")
  #expect(try value("V") == "Ada")
}
@Test func unidentifiedLocalNoteRequiresConflict() throws {
  var local = try fixture("external-local")
  // Rename the optional /NM key without changing any PDF object offsets.
  let name = Data("/NM(fitz-A0)".utf8)
  let range = try #require(local.range(of: name))
  local.replaceSubrange(range, with: Data("/ZZ(fitz-A0)".utf8))
  let base = try fixture("base")
  let remote = try revised(base, [mark("remote", 1, "Highlight")])
  #expect(Merge.reconcile(base: base, local: local, remote: remote) == nil)
}

@Test @MainActor func savingAfterHidingPopupPreservesOriginalMarkup() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Existing underline.pdf")
  let source = try fixture("empty-markup-popup")
  try source.write(to: url)
  let reader = try Reader(url: url, store: store)
  defer { reader.refreshTimer?.invalidate() }
  let page = try #require(reader.pdf.page(at: 0))
  #expect(page.annotations.compactMap(\.type) == ["Underline"])
  #expect(page.annotations.first(where: { $0.type == "Underline" })?.popup == nil)
  try reader.applyCore([mark("new", 0, "Highlight")])
  #expect(reader.save())
  let saved = try Data(contentsOf: url)
  #expect(saved.starts(with: source))
  let reopened = try #require(PDFDocument(data: saved))
  let marks = try #require(reopened.page(at: 0)).annotations
  #expect(marks.first(where: { $0.type == "Underline" })?.popup != nil)
  #expect(marks.contains(where: { $0.type == "Highlight" }))
}

@Test @MainActor func continuousReaderPreparesOffscreenPopupsBeforeResumeAndReload() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let url = dir.appendingPathComponent("Reading copy.pdf")
  let popupPDF = try fixture("empty-markup-popup")
  let source = try revised(fixture("base"), [
    ["kind": "importPages", "data": popupPDF.base64EncodedString(), "pages": [0], "at": 2]
  ])
  try source.write(to: url)
  let position = Position(page: 2, x: 0, y: 1, readAt: Date().timeIntervalSince1970)
  store.put(Entry(path: url.path, name: "Reading copy", opened: Date(), position: position))
  let reader = try Reader(url: url, store: store)
  defer { reader.refreshTimer?.invalidate() }
  reader.canvas.displayMode = .singlePageContinuous

  func verifyDisplay() throws {
    let page = try #require(reader.canvas.document?.page(at: 2))
    #expect(page.annotations.compactMap(\.type) == ["Underline"])
    #expect(page.annotations.first?.popup == nil)
    reader.restore(position)
    reader.canvas.go(to: try #require(reader.pdf.page(at: 0)))
    reader.restore(position)
    #expect(reader.pdf.page(at: 2)?.annotations.first?.popup == nil)
  }
  try verifyDisplay()
  let fresh = try #require(PDFDocument(data: source))
  #expect(fresh.page(at: 2)?.annotations.first(where: { $0.type == "Underline" })?.popup != nil)
  reader.replace(fresh)
  try verifyDisplay()
  #expect(try reader.currentBytes() == source)
}

@Test @MainActor func paletteEditsForeignMarkupAndPreservesItsPopup() throws {
  _ = NSApplication.shared
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let url = dir.appendingPathComponent("Imported underline.pdf")
  let original = try fixture("empty-markup-popup")
  try original.write(to: url)
  let reader = try Reader(url: url, store: store)
  defer { reader.refreshTimer?.invalidate(); reader.markupPalette.stop() }
  func markup() throws -> PDFAnnotation {
    let a = reader.pdf.page(at: 0)?.annotations.first(where: \.isTextMarkup)
    return try #require(a)
  }
  let live = try markup()
  reader.editMarkup(live, subtype: nil, color: nil, comment: "पढ़ें")
  #expect(try markup() === live)
  #expect(live.popup != nil)
  reader.editMarkup(live, subtype: .highlight, color: .blue)
  #expect(try markup() === live)
  #expect(live.type == "Highlight")
  #expect(reader.dirty)
  #expect(try Data(contentsOf: url) == original)
  #expect(reader.save())
  let saved = try Data(contentsOf: url)
  #expect(saved.starts(with: original))
  let reopened = try #require(PDFDocument(data: saved))
  let a = reopened.page(at: 0)?.annotations.first(where: \.isTextMarkup)
  let changed = try #require(a)
  #expect(changed.type == "Highlight")
  #expect(changed.contents == "पढ़ें")
  #expect(changed.color.usingColorSpace(.sRGB)!.blueComponent > 0.98)
  #expect(changed.popup != nil)
  reader.replace(reopened)
  let page = try #require(changed.page)
  func sampleInk() throws -> NSColor {
    let thumb = page.thumbnail(of: CGSize(width: 200, height: 200), for: .mediaBox)
    let cg = try #require(thumb.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let rep = NSBitmapImageRep(cgImage: cg)
    return try #require(rep.colorAt(x: cg.width * 60 / 200, y: cg.height * 164 / 200)?.usingColorSpace(.sRGB))
  }
  #expect(changed.hasAppearanceStream)
  #expect(try sampleInk().blueComponent > sampleInk().redComponent)
  try #require(reader.editMarkup(changed, subtype: .highlight, color: .red))
  #expect(try sampleInk().redComponent > sampleInk().blueComponent)
  reader.editMarkup(try markup(), subtype: nil, color: nil)
  #expect(reader.save())
  let final = try Data(contentsOf: url)
  #expect(final.starts(with: saved))
  #expect(PDFDocument(data: final)?.page(at: 0)?.annotations.isEmpty == true)
}

@Test func multiLineMarkupChangesPreserveQuadsAndRejectStaleTargets() throws {
  let quads = [60, 82, 90, 82, 60, 70, 90, 70, 20, 62, 65, 62, 20, 50, 65, 50]
  let rect = [20,50,90,82]
  let data = try revised(fixture("empty-markup-popup"), [[
    "kind":"mark", "page":0, "subtype":"Highlight", "id":"multi", "color":[1,1,0], "rect":rect, "quads":quads
  ]])
  var target: [String:Any] = ["ordinal":1,"rect":rect,"name":"multi","subtype":"Highlight"]
  func edit(_ t: [String:Any]) throws -> Data {
    try revised(data, [["kind":"editMarkup","page":0,"target":t,
      "change":["kind":"style","color":[0,0,1],"subtype":"StrikeOut"] as [String:Any]]])
  }
  let edited = try edit(target)
  let doc = try #require(PDFDocument(data: edited))
  let marks = try #require(doc.page(at: 0)).annotations.filter(\.isTextMarkup)
  #expect(marks.compactMap(\.type) == ["Underline","StrikeOut"])
  #expect(marks[1].markupOutlines.count == 2)
  #expect(!marks[1].markupOutlines.contains { $0.contains(CGPoint(x:25,y:75)) })
  target["ordinal"] = 0
  #expect(throws: (any Error).self) { try edit(target) }
}

@Test @MainActor func annotationColorsFollowEachToolAcrossReaders() throws {
  _ = NSApplication.shared
  let suite = UUID().uuidString
  let preferences = try #require(UserDefaults(suiteName: suite))
  defer { preferences.removePersistentDomain(forName: suite) }
  let colors = MarkupColors(preferences: preferences)
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(directory: dir)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("Imported underline.pdf")
  let original = try fixture("empty-markup-popup")
  try original.write(to: url)
  let reader = try Reader(url: url, store: store, markupColors: colors)
  defer { reader.close() }
  let firstMark = reader.pdf.page(at: 0)?.annotations.first(where: \.isTextMarkup)
  let imported = try #require(firstMark)
  let palette = reader.markupPalette
  let anchor = CGRect(x: 20, y: 20, width: 1, height: 1)
  reader.showWindow(nil)
  palette.show(mark: imported, at: anchor)
  #expect(colors.color(for: .underline) == color("#FF3B30"))
  #expect(preferences.persistentDomain(forName: suite)?.isEmpty != false)

  let teal = color("#127E72")
  palette.use(teal)
  #expect(reader.dirty)
  #expect(try Data(contentsOf: url) == original)
  #expect(reader.save())

  func expectColor(_ actual: NSColor, _ expected: NSColor) throws {
    let a = try #require(actual.usingColorSpace(.sRGB))
    let b = try #require(expected.usingColorSpace(.sRGB))
    #expect(abs(a.redComponent - b.redComponent) < 0.005)
    #expect(abs(a.greenComponent - b.greenComponent) < 0.005)
    #expect(abs(a.blueComponent - b.blueComponent) < 0.005)
  }
  let reopened = try #require(PDFDocument(url: url))
  let savedMark = reopened.page(at: 0)?.annotations.first(where: \.isTextMarkup)
  let saved = try #require(savedMark)
  try expectColor(saved.color, teal)

  let next = dir.appendingPathComponent("Next.pdf")
  let data = try #require(Data(base64Encoded: try textAppearance("A selection", size: CGSize(width: 300, height: 400))))
  try data.write(to: next)
  let reloaded = MarkupColors(preferences: try #require(UserDefaults(suiteName: suite)))
  let second = try Reader(url: next, store: store, markupColors: reloaded)
  defer { second.close() }
  for (tool, expected) in [(PDFAnnotationSubtype.highlight, color("#FFE45C")), (.underline, teal), (.strikeOut, color("#007AFF"))] {
    let selection = try #require(second.pdf.findString("selection", withOptions: []).first)
    second.mark(tool, selection: selection)
    let name = tool.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let annotation = try #require(second.pdf.page(at: 0)?.annotations.first { $0.type == name })
    try expectColor(annotation.color, expected)
  }
  #expect(second.save())
}
