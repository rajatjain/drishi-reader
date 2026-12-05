import AppKit
import Testing
@testable import DrishiReader

@Test @MainActor func libraryTitlesSurviveProgressWritesAndReopen() throws {
  _ = NSApplication.shared
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let store = Store(directory: root)
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")
  let reopened = Store(directory: root)
  let window = App.shared.showLibraryTab(in: nil, store: reopened)
  defer { window.close() }
  let page = try #require(window.libraryPage)
  let view = LibraryView(page: page)

  for file in ["preservation/base.pdf", "river-guide.epub"] {
    let source = fixtures.appendingPathComponent(file)
    let bytes = try Data(contentsOf: source)
    let url = root.appendingPathComponent(source.lastPathComponent)
    try bytes.write(to: url)
    var entry = Entry(path: url.path, name: url.lastPathComponent, opened: Date())
    #expect(store.put(entry))
    let title = "My " + url.pathExtension + " title"
    try store.setLibraryDetails(title, authors: nil, for: url)
    if url.isEPUB {
      entry.epubPosition = EPUBPosition(cfi: "epubcfi(/6/2)", revision: digest(bytes), chapter: 1, progress: 0.5, readAt: 2)
    } else {
      entry.position = Position(page: 2, x: 0, y: 1, readAt: 2)
    }
    #expect(store.put(entry))
    for search in [title, url.lastPathComponent] {
      page.search = search
      let row = try #require(view.rows.first)
      #expect(row.id == url.path && row.name == title)
      #expect(row.position == entry.position && row.epubPosition?.cfi == entry.epubPosition?.cfi)
    }
    let coldStore = Store(directory: root)
    #expect(coldStore.libraryTitles()[url.path] == title)
    #expect(coldStore.entry(url)?.name == url.lastPathComponent)
    #expect(try Data(contentsOf: url) == bytes)
  }
}

@Test func authorMetadataAndLibraryOverrides() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  try fm.createDirectory(at: root.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
  let names = ["Gaiman, Neil", "José Silva"]
  let container = "<container><rootfiles><rootfile full-path='book.opf'/></rootfiles></container>"
  try Data(container.utf8).write(to: root.appendingPathComponent("META-INF/container.xml"))
  let opf = """
    <package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata>
    <dc:creator>Gaiman, Neil</dc:creator><dc:creator>José Silva</dc:creator>
    <dc:creator id="translator">Translator</dc:creator><meta property="role" refines="#translator">trl</meta>
    </metadata></package>
    """
  try Data(opf.utf8).write(to: root.appendingPathComponent("book.opf"))
  let zip = Process()
  zip.currentDirectoryURL = root
  zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
  zip.arguments = ["-q", "sample.epub", "META-INF/container.xml", "book.opf"]
  try zip.run()
  zip.waitUntilExit()
  #expect(zip.terminationStatus == 0)
  let epub = root.appendingPathComponent("sample.epub")
  let pdf = root.appendingPathComponent("sample.pdf")
  var bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
  let context = try #require(CGContext(pdf as CFURL, mediaBox: &bounds, [kCGPDFContextAuthor: "Fallback"] as CFDictionary))
  let xmp = """
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <rdf:Description><dc:creator><rdf:Seq><rdf:li>Gaiman, Neil</rdf:li><rdf:li>José Silva</rdf:li></rdf:Seq></dc:creator></rdf:Description></rdf:RDF>
    """
  context.addDocumentMetadata(Data(xmp.utf8) as CFData)
  context.beginPDFPage(nil)
  context.endPDFPage()
  context.closePDF()
  let store = Store(directory: root)
  for url in [epub, pdf] {
    let bytes = try Data(contentsOf: url)
    #expect(store.refreshMetadata(for: url))
    #expect(!store.refreshMetadata(for: url))
    let details = try #require(store.authorDetails()[url.path])
    #expect(details.authors == names)
    #expect(details.metadata.pages == (url.isEPUB ? nil : 1))
    try store.setLibraryDetails("My book", authors: ["New Name", "Gaiman, Neil"], for: url)
    #expect(Store(directory: root).authorDetails()[url.path]?.authors == ["New Name", "Gaiman, Neil"])
    try store.setLibraryDetails("My book", authors: [], for: url)
    #expect(store.authorDetails()[url.path]?.authors == names)
    #expect(try Data(contentsOf: url) == bytes)
  }
  #expect(store.knownAuthors().contains("New Name"))
  #expect(AuthorNames.suggestions(store.knownAuthors(), selected: [], query: "jose") == ["José Silva"])
  #expect(AuthorNames.suggestions(names, selected: ["  jose   silva "], query: "sil").isEmpty)
}
