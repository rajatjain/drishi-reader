import CryptoKit
import PDFKit

struct MarkJournal: Codable {
  var base: String
  var saved: String
  var ids: [String]
  static func url(_ url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent("marks.json")
  }
  static func read(_ url: URL) -> Self? {
    (try? Data(contentsOf: Self.url(url))).flatMap {
      try? JSONDecoder().decode(Self.self, from: $0)
    }
  }
}
func checksum(_ data: Data) -> String {
  Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
enum Merge {
  static func apply(_ edits: [[String: Any]], to remote: Data) -> Data? {
    if edits.isEmpty { return remote }
    guard let suffix = try? CoreRevision.tail(base: remote, edits: edits) else { return nil }
    return remote + suffix
  }
  static func visualKey(_ page: PDFPage) -> String? {
    guard let ref = page.pageRef else { return nil }
    let box = page.bounds(for: .cropBox)
    guard
      let ctx = CGContext(
        data: nil, width: 256, height: 320, bitsPerComponent: 8, bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0), let buffer = ctx.data
    else { return nil }
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 320))
    ctx.concatenate(
      ref.getDrawingTransform(
        .cropBox, rect: CGRect(x: 0, y: 0, width: 256, height: 320), rotate: 0,
        preserveAspectRatio: true))
    ctx.drawPDFPage(ref)
    return digest(Data(bytes: buffer, count: 256 * 320)) + pageKey(page)
      + "\(box.origin)-\(page.rotation)"
  }
  static func replay(_ journal: MarkJournal, local: Data, remote: Data) -> Data? {
    guard journal.saved == checksum(local), !journal.ids.isEmpty,
      let source = PDFDocument(data: local), let dest = PDFDocument(data: remote), !dest.isLocked
    else { return nil }
    guard let sourceState = try? CoreRevision.inspect(local),
      let remoteState = try? CoreRevision.inspect(remote)
    else { return nil }
    var edits: [[String: Any]] = []
    let encoded = local.base64EncodedString()
    var todo = Set(journal.ids)
    let remotePages = (0..<dest.pageCount).compactMap { dest.page(at: $0) }
    var keys: [String: [PDFPage]] = [:]
    for p in remotePages { if let key = visualKey(p) { keys[key, default: []].append(p) } }
    for i in 0..<source.pageCount {
      guard let p = source.page(at: i) else { return nil }
      for a in p.annotations {
        guard let id = a.value(forAnnotationKey: objectID) as? String, todo.contains(id) else {
          continue
        }
        guard let key = visualKey(p), let candidates = keys[key], candidates.count == 1,
          let target = candidates.first
        else { return nil }
        let existing = remoteState.pages.enumerated().flatMap { page, marks in
          marks.filter { $0.id == id }.map { (page, $0) }
        }
        if let match = existing.first {
          guard existing.count == 1, match.0 == dest.index(for: target),
            sourceState.pages[i].first(where: { $0.id == id }) == match.1
          else { return nil }
        } else {
          edits.append([
            "kind": "copyAnnotation", "page": dest.index(for: target), "source_page": i, "id": id,
            "data": encoded,
          ])
        }
        todo.remove(id)
      }
    }
    guard todo.isEmpty else { return nil }
    return apply(edits, to: remote)
  }
}

// Apply only identifiable local changes to a fresh copy of the remote document.
extension Merge {
  struct PageMap {
    let order: [String]
    let pages: [String: PDFPage]
    init?(_ doc: PDFDocument) {
      var keys: [String] = []
      var map: [String: PDFPage] = [:]
      for i in 0..<doc.pageCount {
        guard let page = doc.page(at: i), let key = visualKey(page), map[key] == nil else {
          return nil
        }
        keys.append(key)
        map[key] = page
      }
      self.order = keys
      self.pages = map
    }
  }
  struct Annotation: Decodable, Equatable {
    let id: String?
    let digest: String
    let dependent: Bool
  }
  struct Bookmark: Decodable, Equatable {
    let path: [Int], title: String, properties: String, style: String
  }
  struct Snapshot: Decodable {
    let catalog: String, contents: [String]
    let pages: [[Annotation]], outline: [Bookmark]
  }
  // Anonymous or inter-dependent fields require an explicit conflict decision
  // when the local changes cannot be replayed independently.
  private static func annotationEdits(
    base: [Annotation], local: [Annotation], remote: [Annotation],
    page: Int, sourcePage: Int, data: String
  ) -> [[String: Any]]? {
    if local == base || remote == local { return [] }
    let anonymous = { (items: [Annotation]) in items.filter { $0.id == nil } }
    guard anonymous(local) == anonymous(base) else { return nil }
    func index(_ items: [Annotation]) -> [String: Annotation]? {
      var result: [String: Annotation] = [:]
      for item in items {
        if let id = item.id {
          guard result.updateValue(item, forKey: id) == nil else { return nil }
        }
      }
      return result
    }
    guard let b = index(base), let l = index(local), let r = index(remote) else { return nil }
    var edits: [[String: Any]] = []
    for id in Set(b.keys).union(l.keys).sorted() {
      if l[id] == b[id] || l[id] == r[id] { continue }
      guard r[id] == b[id], l[id]?.dependent != true, b[id]?.dependent != true else { return nil }
      if r[id] != nil { edits.append(["kind": "remove", "page": page, "id": id]) }
      if l[id] != nil {
        edits.append([
          "kind": "copyAnnotation", "page": page, "source_page": sourcePage, "id": id, "data": data,
        ])
      }
    }
    return edits
  }
  private static func outlineEdits(
    base: [Bookmark], local: [Bookmark], remote: [Bookmark], copy: [String: Any]
  ) -> [[String: Any]]? {
    if local == base || local == remote { return [] }
    if remote == base { return [copy] }
    // Renaming in place keeps remote styles, actions and destinations intact.
    guard local.map(\.path) == base.map(\.path), remote.map(\.path) == base.map(\.path) else {
      return nil
    }
    var edits: [[String: Any]] = []
    for i in base.indices {
      let b = base[i]
      let l = local[i]
      let r = remote[i]
      guard l.properties == b.properties, l.style == b.style, r.properties == b.properties else {
        return nil
      }
      if l.title == b.title || r.title == l.title { continue }
      guard r.title == b.title else { return nil }
      edits.append(["kind": "bookmark", "action": "rename", "path": l.path, "title": l.title])
    }
    return edits
  }
  static func reconcile(base: Data, local: Data, remote: Data) -> Data? {
    guard let b = PDFDocument(data: base), let l = PDFDocument(data: local),
      let r = PDFDocument(data: remote),
      let bm = PageMap(b), let lm = PageMap(l), let rm = PageMap(r)
    else { return nil }
    let localStructure = bm.order != lm.order
    if localStructure && rm.order != bm.order && rm.order != lm.order { return nil }
    guard let bs = try? CoreRevision.inspect(base), let ls = try? CoreRevision.inspect(local),
      let rs = try? CoreRevision.inspect(remote),
      bs.pages.count == bm.order.count, ls.pages.count == lm.order.count,
      rs.pages.count == rm.order.count
    else { return nil }
    guard ls.catalog == bs.catalog || ls.catalog == rs.catalog else { return nil }
    var order = rm.order
    var edits: [[String: Any]] = []
    let encoded = local.base64EncodedString()
    for (i, key) in bm.order.enumerated() where !lm.order.contains(key) {
      if let remoteIndex = rm.order.firstIndex(of: key), let index = order.firstIndex(of: key) {
        guard bs.outline == rs.outline, bs.contents[i] == rs.contents[remoteIndex],
          bs.pages[i] == rs.pages[remoteIndex]
        else { return nil }
        edits.append(["kind": "deletePage", "page": index])
        order.remove(at: index)
      }
    }
    for (i, key) in lm.order.enumerated() {
      let original = bm.order.firstIndex(of: key).map { bs.pages[$0] } ?? []
      guard let remoteIndex = rm.order.firstIndex(of: key), let dest = order.firstIndex(of: key)
      else {
        if let index = bm.order.firstIndex(of: key),
          original != ls.pages[i] || bs.contents[index] != ls.contents[i]
        {
          return nil
        }
        continue
      }
      let originalContent = bm.order.firstIndex(of: key).map { bs.contents[$0] }
      if ls.contents[i] != originalContent && ls.contents[i] != rs.contents[remoteIndex] {
        guard originalContent == rs.contents[remoteIndex] else { return nil }
        edits.append(["kind": "copyPageContent", "page": dest, "source_page": i, "data": encoded])
      }
      guard
        let changes = annotationEdits(
          base: original, local: ls.pages[i], remote: rs.pages[remoteIndex], page: dest,
          sourcePage: i, data: encoded)
      else { return nil }
      edits += changes
    }
    if localStructure {
      for (i, key) in lm.order.enumerated() {
        if let index = order.firstIndex(of: key) {
          if index != i {
            edits.append(["kind": "movePage", "page": index, "at": i])
            order.remove(at: index)
            order.insert(key, at: i)
          }
        } else {
          edits.append(["kind": "importPages", "pages": [i], "at": i, "data": encoded])
          order.insert(key, at: i)
        }
      }
    }
    let mapping: [Any] = lm.order.map { key in
      order.firstIndex(of: key).map { $0 as Any } ?? NSNull()
    }
    guard
      let outlines = outlineEdits(
        base: bs.outline, local: ls.outline, remote: rs.outline,
        copy: ["kind": "copyOutline", "data": encoded, "mapping": mapping])
    else { return nil }
    edits += outlines
    return apply(edits, to: remote)
  }
}
