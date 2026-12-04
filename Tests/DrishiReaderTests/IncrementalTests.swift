import Foundation
import PDFKit
import Testing

@testable import DrishiReader

// A four-MiB page content stream with known xref offsets.
private func fixture(mebibytes: Int = 4) -> Data {
  var data = Data("%PDF-1.4\n".utf8)
  let content = String(repeating: "% padding abcde\n", count: 65536 * mebibytes)
  let objects = [
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents 4 0 R /Resources << >> >>",
    "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream",
  ]
  var offsets = [Int]()
  for (i, object) in objects.enumerated() {
    offsets.append(data.count)
    data.append(Data("\(i+1) 0 obj\n\(object)\nendobj\n".utf8))
  }
  let xref = data.count
  data.append(Data("xref\n0 5\n0000000000 65535 f \n".utf8))
  for offset in offsets { data.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
  data.append(Data("trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
  return data
}

enum TransferCase: CaseIterable { case direct, delta, largeDelta, largeDirect, unsafeFinal }
@Test(arguments: TransferCase.allCases) @MainActor func measuredDriveSaves(mode: TransferCase)
  async throws
{
  let large = [TransferCase.largeDelta, .largeDirect, .unsafeFinal].contains(mode)
  let delta = mode != .direct && mode != .largeDirect
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let base = fixture(mebibytes: large ? 48 : 4)
  let url = dir.appendingPathComponent("work.pdf")
  let remote = dir.appendingPathComponent("remote.pdf")
  try base.write(to: url)
  try base.write(to: remote)
  let pipe = Pipe()
  let server = Process()
  server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Fixtures/drive_http.py")
  server.arguments = ["python3", script.path, dir.path]
  server.standardOutput = pipe
  try server.run()
  defer {
    server.terminate()
    server.waitUntilExit()
  }
  let port = try #require(
    Int(
      String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)))
  let origin = URL(string: "http://127.0.0.1:\(port)/")!
  let creds = Credentials(
    client: Client(
      client_id: "fixture", client_secret: nil, drishi_reader_delta_deployment: delta ? "fixture" : nil),
    refresh: "fixture", account: "fixture"
  )
  let session = URLSession(configuration: .ephemeral)
  let drive = Drive(
    store: store, session: session, credentials: creds, serviceURL: origin,
    scriptURL: origin, tokenURL: origin.appendingPathComponent("token"))
  let entry = Entry(
    path: url.path, name: "Fixture.pdf", driveID: "trip", account: "fixture", opened: Date())
  store.put(entry)
  try base.write(to: drive.baseURL(url))
  try drive.writeState(.init(base: checksum(base)), url)
  var previous = base
  for op in [
    [
      "kind": "mark", "page": 0, "id": "h", "subtype": "Highlight", "rect": [5, 20, 80, 40],
      "color": [1, 1, 0],
    ] as [String: Any],
    [
      "kind": "bookmark", "action": "add", "path": [], "title": "Chapter", "page": 0,
      "point": [5, 40],
    ],
  ] {
    let tail = try CoreRevision.tail(base: previous, edits: [op])
    let updated = previous + tail
    try CoreRevision.commit(updated, baseLength: previous.count, to: url)
    let before = drive.metrics.snapshot
    if mode == .unsafeFinal { try Data().write(to: dir.appendingPathComponent("unsafe-final")) }
    do { try await drive.sync(entry) } catch { if mode != .unsafeFinal { throw error } }
    if mode == .largeDirect || mode == .unsafeFinal {
      #expect(try Data(contentsOf: remote) == previous)
      #expect(try Data(contentsOf: url) == updated)
      #expect(drive.metrics.snapshot.sentBody - before.sentBody < 8192)
      let held = try #require(drive.heldUploads[url.path])
      // Background retries must not publish a full copy without the user's choice.
      try await drive.sync(entry)
      #expect(try Data(contentsOf: remote) == previous)
      drive.allowFullUpload(held)
      while drive.running { try await Task.sleep(nanoseconds: 20_000_000) }
      #expect(try Data(contentsOf: remote) == updated)
      #expect(drive.heldUploads.isEmpty)
      break
    }
    #expect(try Data(contentsOf: remote) == updated)
    let records = try String(
      contentsOf: dir.appendingPathComponent("requests.jsonl"), encoding: .utf8
    ).split(separator: "\n").map {
      try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [Any]
    }
    let media = records.last {
      ($0[1] as? String)?.hasPrefix("/upload/drive/v2/files/trip?uploadType=media") == true
    }
    if large && delta {
      #expect(media == nil)
      #expect(records.contains { ($0[1] as? String) == "/upload/session/trip" })
    } else {
      #expect(media?[2] as? Int == updated.count)
    }
    let after = drive.metrics.snapshot
    if delta {
      let received = try #require(
        records.last { ($0[1] as? String) == "/v1/scripts/fixture:run" }?[2] as? Int)
      #expect(received >= tail.count && received < 4096)
      #expect(after.sentBody - before.sentBody < 4096)
    } else {
      #expect(after.sentBody - before.sentBody >= updated.count)
    }
    #expect(after.sentHeaders > before.sentHeaders)
    print(
      "HTTP fixture delta=\(delta) \(op["kind"]!): base=\(previous.count) suffix=\(tail.count) receiverPDF=\(updated.count) sentBodies=\(after.sentBody-before.sentBody) sentHeaders=\(after.sentHeaders-before.sentHeaders) transactions=\(after.transactions-before.transactions)"
    )
    previous = updated
    if large { break }
  }
  if delta && mode != .unsafeFinal {
    let anotherEdit = try CoreRevision.tail(
      base: previous,
      edits: [
        [
          "kind": "bookmark", "action": "add", "path": [], "title": "Offline bookmark", "page": 0,
          "point": [10, 20],
        ]
      ])
    let pending = previous + anotherEdit
    try CoreRevision.commit(pending, baseLength: previous.count, to: url)
    try base.write(to: dir.appendingPathComponent("concurrent.pdf"))
    do {
      try await drive.sync(entry)
      Issue.record("The stale conditional update was accepted.")
    } catch {
      #expect(try Data(contentsOf: remote) == base)
      #expect(try Data(contentsOf: url) == pending)
    }
  }
}

@Test @MainActor func nativeReaderRoundTrip() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(directory: dir)
  let url = dir.appendingPathComponent("Chapter.pdf")
  let initial = try #require(
    Data(base64Encoded: try textAppearance("A selection", size: CGSize(width: 300, height: 400))))
  try initial.write(to: url)
  let reader = try Reader(url: url, store: store)
  defer { reader.refreshTimer?.invalidate() }
  let selection = try #require(reader.pdf.findString("selection", withOptions: []).first)
  reader.canvas.currentSelection = selection
  reader.highlight()
  #expect(reader.dirty)
  let bookmark: [String: Any] = [
    "kind": "bookmark", "action": "add", "path": [], "title": "Chapter", "page": 0,
    "point": [30, 100],
  ]
  try reader.applyCore([
    bookmark,
    [
      "kind": "bookmark", "action": "child", "path": [0], "title": "Notes", "page": 0,
      "point": [30, 80],
    ],
  ])
  #expect(try Data(contentsOf: url) == initial)
  #expect(reader.save())
  let first = try Data(contentsOf: url)
  #expect(first.starts(with: initial) && first.count > initial.count)
  let apple = try #require(PDFDocument(data: first))
  let highlight = try #require(apple.page(at: 0)?.annotations.first)
  #expect(highlight.type == "Highlight" && highlight.quadrilateralPoints?.count == 4)
  let pageDictionary = try #require(apple.page(at: 0)?.pageRef?.dictionary)
  var entries: CGPDFArrayRef?
  var firstMark: CGPDFDictionaryRef?
  var appearances: CGPDFDictionaryRef?
  var normal: CGPDFStreamRef?
  #expect(CGPDFDictionaryGetArray(pageDictionary, "Annots", &entries))
  #expect(CGPDFArrayGetDictionary(try #require(entries), 0, &firstMark))
  #expect(CGPDFDictionaryGetDictionary(try #require(firstMark), "AP", &appearances))
  #expect(CGPDFDictionaryGetStream(try #require(appearances), "N", &normal))
  #expect(apple.outlineRoot?.child(at: 0)?.child(at: 0)?.label == "Notes")
  highlight.contents = "Edited by Apple PDFKit"
  let appleSave = try #require(apple.dataRepresentation())
  let tail = try CoreRevision.tail(
    base: appleSave,
    edits: [["kind": "bookmark", "action": "rename", "path": [0, 0], "title": "手記"]])
  let final = try #require(PDFDocument(data: appleSave + tail))
  #expect(final.page(at: 0)?.annotations.first?.contents == "Edited by Apple PDFKit")
  #expect(final.outlineRoot?.child(at: 0)?.child(at: 0)?.label == "手記")
  try reader.applyCore([
    [
      "kind": "place", "page": 0, "rect": coordinates(CGRect(x: 20, y: 25, width: 100, height: 30)),
      "text": "नमस्ते", "id": "simplepdf-object-test",
    ]
  ])
  let note = try #require(reader.pdf.page(at: 0)?.annotations.last)
  #expect(note.hasAppearanceStream && note.contents == "नमस्ते")
  #expect(reader.save())
  #expect(try Data(contentsOf: url).starts(with: first))
}
