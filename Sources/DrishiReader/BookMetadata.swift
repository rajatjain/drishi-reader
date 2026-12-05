import Foundation
import PDFKit

enum AuthorNames {
  static func clean(_ name: String) -> String {
    name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  static func key(_ name: String) -> String {
    clean(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }

  static func unique(_ input: [String]) -> [String] {
    var seen = Set<String>()
    return input.map(clean).filter { !$0.isEmpty && seen.insert(key($0)).inserted }
  }

  static func suggestions(_ names: [String], selected: [String], query: String) -> [String] {
    let excluded = Set(selected.map(key)), term = key(query)
    return unique(names).filter { !excluded.contains(key($0)) && (term.isEmpty || key($0).contains(term)) }
      .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }
}

struct BookMetadata: Codable, Equatable {
  var authors: [String] = []
  var pages: Int?
  private static let dc = "http://purl.org/dc/elements/1.1/"

  static func read(_ url: URL) -> BookMetadata? {
    if url.isEPUB { return epub(url) }
    guard let document = PDFDocument(url: url), !document.isLocked else { return nil }
    var authors: [String] = []
    if let catalog = document.documentRef?.catalog {
      var stream: CGPDFStreamRef?
      var format = CGPDFDataFormat.raw
      if CGPDFDictionaryGetStream(catalog, "Metadata", &stream), let stream,
         let bytes = CGPDFStreamCopyData(stream, &format), CFDataGetLength(bytes) <= 4_000_000,
         let xml = try? XMLDocument(data: bytes as Data, options: .nodeLoadExternalEntitiesNever) {
        let creators = (try? xml.nodes(forXPath: "//*[local-name()='creator']")) ?? []
        var values: [String] = []
        for case let creator as XMLElement in creators where creator.uri == dc {
          let items = (try? creator.nodes(forXPath: ".//*[local-name()='li']")) ?? []
          values += items.isEmpty ? [creator.stringValue ?? ""] : items.compactMap(\.stringValue)
        }
        authors = AuthorNames.unique(values)
      }
    }
    if authors.isEmpty, let value = document.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String {
      authors = AuthorNames.unique(value.components(separatedBy: CharacterSet(charactersIn: ";\n")))
    }
    return BookMetadata(authors: authors, pages: document.pageCount)
  }

  private static func epub(_ url: URL) -> BookMetadata? {
    guard let container = member("META-INF/container.xml", in: url),
          let roots = try? container.nodes(forXPath: "//*[local-name()='rootfile']/@full-path"),
          let path = roots.first?.stringValue, let package = member(path, in: url),
          let metadata = package.rootElement()?.children?.compactMap({ $0 as? XMLElement }).first(where: { $0.localName == "metadata" })
    else { return nil }
    let elements = metadata.children?.compactMap { $0 as? XMLElement } ?? []
    let refinements = elements.filter { $0.localName == "meta" && $0.attribute(forName: "property")?.stringValue == "role" }
    let authors = metadata.elements(forLocalName: "creator", uri: dc).compactMap { creator -> String? in
      var roles = creator.attributes?.filter { $0.localName == "role" }.compactMap(\.stringValue) ?? []
      if let id = creator.attribute(forName: "id")?.stringValue {
        roles += refinements.filter { $0.attribute(forName: "refines")?.stringValue == "#" + id }.compactMap(\.stringValue)
      }
      return roles.isEmpty || roles.contains("aut") || roles.contains("author") ? creator.stringValue : nil
    }
    let pageCount = elements.first {
      $0.localName == "meta" && $0.attribute(forName: "property")?.stringValue == "schema:numberOfPages"
    }?.stringValue.flatMap { Int(AuthorNames.clean($0)) }
    return BookMetadata(authors: AuthorNames.unique(authors), pages: pageCount.flatMap { $0 > 0 ? $0 : nil })
  }

  // Read only the two package metadata members. Nothing is extracted to disk.
  private static func member(_ path: String, in url: URL) -> XMLDocument? {
    guard !path.isEmpty, !path.hasPrefix("-"), !path.contains("\0") else { return nil }
    let literal = path.reduce(into: "") { result, character in
      if "\\[]*?".contains(character) { result.append("\\") }
      result.append(character)
    }
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = ["-p", url.path, literal]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    var data = Data()
    while let chunk = try? pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
      data.append(chunk)
      if data.count > 4_000_000 { break }
    }
    try? pipe.fileHandleForReading.close()
    process.waitUntilExit()
    guard process.terminationStatus == 0, data.count <= 4_000_000 else { return nil }
    return try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
  }
}
