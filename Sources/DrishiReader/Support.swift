import AppKit
import CryptoKit
import PDFKit
import SQLite3

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
let defaults = UserDefaults.standard
func digest(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
func alert(_ error: Error) { NSAlert(error: error).runModal() }
func ask(_ title: String, value: String = "") -> String? {
  let a = NSAlert()
  a.messageText = title
  let field = NSTextField(string: value)
  field.frame.size = NSSize(width: 320, height: 25)
  a.accessoryView = field
  a.addButton(withTitle: "OK")
  a.addButton(withTitle: "Cancel")
  a.window.initialFirstResponder = field
  return a.runModal() == .alertFirstButtonReturn && !field.stringValue.isEmpty
    ? field.stringValue : nil
}
func menuItem(_ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil)
  -> NSMenuItem
{
  let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
  item.target = target
  return item
}
struct Position: Codable, Equatable {
  var version = 1
  let page: Int
  let x, y: Double
  let readAt: Double
  var pageKey: String?
}
struct Entry: Codable {
  let path: String
  var name: String
  var driveID: String?
  var account: String?
  var opened: Date
  var position: Position?
  var epubPosition: EPUBPosition?
}
final class Store {
  static let shared = Store()
  let renderCache: RenderCache
  let folder: URL
  private let queue = DispatchQueue(label: "DrishiReader.library")
  private var db: OpaquePointer?
  private var pending: [String: Entry] = [:]
  private var lastError: String?
  private var retryScheduled = false
  private var retryDelay: Double = 0.25
  private var journal: URL {
    folder.appendingPathComponent("Pending library writes", isDirectory: true)
  }
  var persistenceIssue: String? { queue.sync { lastError } }
  init(directory: URL? = nil) {
    let renderDirectory = directory?.appendingPathComponent("Renders-v1")
      ?? StorageMigration.renderDirectory(in: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0])
    renderCache = RenderCache(directory: renderDirectory)
    folder =
      directory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(StorageMigration.libraryName)
    queue.sync {
      do { try connect() } catch { lastError = error.localizedDescription }
      let files =
        (try? FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil))
        ?? []
      for file in files where file.pathExtension == "json" {
        do {
          let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
          pending[entry.path] = entry
        } catch { lastError = error.localizedDescription }
      }
      if !pending.isEmpty { retry() }
    }
  }
  private func connect() throws {
    if db != nil { return }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var handle: OpaquePointer?
    guard sqlite3_open(folder.appendingPathComponent("library.sqlite").path, &handle) == SQLITE_OK
    else {
      sqlite3_close(handle)
      throw Failure("Cannot open the document library.")
    }
    sqlite3_busy_timeout(handle, 25)
    guard
      sqlite3_exec(
        handle, """
          CREATE TABLE IF NOT EXISTS documents(path TEXT PRIMARY KEY, record BLOB NOT NULL);
          CREATE TABLE IF NOT EXISTS removed_documents(path TEXT PRIMARY KEY, drive_id TEXT, account TEXT);
          CREATE TABLE IF NOT EXISTS library_titles(path TEXT PRIMARY KEY, title TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS book_metadata(path TEXT PRIMARY KEY, stamp TEXT, metadata TEXT, authors TEXT);
          CREATE TABLE IF NOT EXISTS author_names(id TEXT PRIMARY KEY, name TEXT NOT NULL);
          """,
        nil, nil, nil) == SQLITE_OK
    else {
      let message = String(cString: sqlite3_errmsg(handle))
      sqlite3_close(handle)
      throw Failure(message)
    }
    db = handle
  }
  deinit { sqlite3_close(db) }
  func entries(includeRemoved: Bool = false) -> [Entry] {
    queue.sync {
      var rows = Dictionary(uniqueKeysWithValues: storedEntries().map { ($0.path, $0) })
      rows.merge(pending) { _, new in new }
      if !includeRemoved {
        try? sql("SELECT path FROM removed_documents") { rows.removeValue(forKey: String(cString: sqlite3_column_text($0, 0))) }
      }
      return rows.values.sorted { $0.opened > $1.opened }
    }
  }
  func removeFromLibrary(_ url: URL) throws {
    try queue.sync {
      let path = url.standardizedFileURL.path
      let entry = pending[path] ?? storedEntry(url)
      try sql("INSERT OR REPLACE INTO removed_documents(path,drive_id,account) VALUES(?,?,?)", [path, entry?.driveID, entry?.account])
    }
  }

  func isRemoved(_ url: URL) -> Bool {
    queue.sync {
      var removed = false
      try? sql("SELECT 1 FROM removed_documents WHERE path=?", [url.standardizedFileURL.path]) { _ in removed = true }
      return removed
    }
  }

  func removedDriveIDs(account: String) -> Set<String> {
    queue.sync {
      var ids = Set<String>()
      try? sql("SELECT drive_id FROM removed_documents WHERE account=? AND drive_id IS NOT NULL", [account]) {
        ids.insert(String(cString: sqlite3_column_text($0, 0)))
      }
      return ids
    }
  }

  func addBackToLibrary(_ url: URL) throws {
    if isRemoved(url) {
      try queue.sync { try sql("DELETE FROM removed_documents WHERE path=?", [url.standardizedFileURL.path]) }
    }
  }

  // Document saves replace the record blob. Keep user-chosen library titles independent.
  func libraryTitles() -> [String: String] {
    queue.sync {
      var titles: [String: String] = [:]
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard db != nil,
            sqlite3_prepare_v2(db, "SELECT path, title FROM library_titles", -1, &statement, nil) == SQLITE_OK
      else { return titles }
      while sqlite3_step(statement) == SQLITE_ROW {
        titles[String(cString: sqlite3_column_text(statement, 0))] = String(cString: sqlite3_column_text(statement, 1))
      }
      return titles
    }
  }

  struct AuthorDetails {
    var metadata = BookMetadata()
    var override: [String]?
    var authors: [String] { override ?? metadata.authors }
  }

  private func sql(_ query: String, _ values: [String?] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
    try connect()
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    func failure() -> Failure { Failure(String(cString: sqlite3_errmsg(db))) }
    guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
    for (index, value) in values.enumerated() {
      let result = sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      guard result == SQLITE_OK else { throw failure() }
    }
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW { row?(statement); result = sqlite3_step(statement) }
    guard result == SQLITE_DONE else { throw failure() }
  }

  func authorDetails() -> [String: AuthorDetails] {
    queue.sync {
      var result: [String: AuthorDetails] = [:]
      try? sql("SELECT path, metadata, authors FROM book_metadata") { stmt in
        func decode<T: Decodable>(_ column: Int32, _ type: T.Type) -> T? {
          guard let value = sqlite3_column_text(stmt, column) else { return nil }
          return try? JSONDecoder().decode(type, from: Data(String(cString: value).utf8))
        }
        result[String(cString: sqlite3_column_text(stmt, 0))] = AuthorDetails(
          metadata: decode(1, BookMetadata.self) ?? BookMetadata(), override: decode(2, [String].self))
      }
      return result
    }
  }

  func knownAuthors() -> [String] {
    queue.sync {
      var names: [String] = []
      try? sql("SELECT name FROM author_names") { names.append(String(cString: sqlite3_column_text($0, 0))) }
      return names
    }
  }

  private func rememberAuthors(_ names: [String]) throws {
    for name in names {
      try sql("INSERT OR IGNORE INTO author_names(id,name) VALUES(?,?)", [AuthorNames.key(name), name])
    }
  }

  private func transaction(_ work: () throws -> Void) throws {
    try sql("BEGIN IMMEDIATE")
    do { try work(); try sql("COMMIT") }
    catch { try? sql("ROLLBACK"); throw error }
  }

  func refreshMetadata(for url: URL) -> Bool {
    guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
          let modified = info.contentModificationDate, let size = info.fileSize else { return false }
    let stamp = "\(size)/\(modified.timeIntervalSince1970)"
    let current = queue.sync {
      var exists = false
      try? sql("SELECT 1 FROM book_metadata WHERE path=? AND stamp=?", [url.path, stamp]) { _ in exists = true }
      return exists
    }
    guard !current, let metadata = BookMetadata.read(url), let data = try? JSONEncoder().encode(metadata) else { return false }
    do {
      try queue.sync {
        try transaction {
          try sql("""
            INSERT INTO book_metadata(path,stamp,metadata) VALUES(?,?,?) ON CONFLICT(path) DO UPDATE
            SET stamp=excluded.stamp, metadata=excluded.metadata
            """, [url.path, stamp, String(decoding: data, as: UTF8.self)])
          try rememberAuthors(metadata.authors)
        }
      }
      return true
    } catch { return false }
  }

  func setLibraryDetails(_ input: String, authors: [String]?, for url: URL) throws {
    let title = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, !title.contains("\0") else { throw Failure("Enter a library title.") }
    let names = AuthorNames.unique(authors ?? [])
    guard !names.contains(where: { $0.contains("\0") }) else { throw Failure("Enter a valid author name.") }
    let data = try JSONEncoder().encode(names)
    try queue.sync {
      try transaction {
        try sql("INSERT OR REPLACE INTO library_titles(path,title) VALUES(?,?)", [url.path, title])
        try sql("""
          INSERT INTO book_metadata(path,authors) VALUES(?,?) ON CONFLICT(path) DO UPDATE SET authors=excluded.authors
          """, [url.path, names.isEmpty ? nil : String(decoding: data, as: UTF8.self)])
        try rememberAuthors(names)
      }
    }
  }

  private func storedEntries() -> [Entry] {
    guard db != nil else { return [] }
    var s: OpaquePointer?
    defer { sqlite3_finalize(s) }
    guard sqlite3_prepare_v2(db, "SELECT record FROM documents", -1, &s, nil) == SQLITE_OK else {
      return []
    }
    var rows: [Entry] = []
    while sqlite3_step(s) == SQLITE_ROW {
      let data = Data(bytes: sqlite3_column_blob(s, 0), count: Int(sqlite3_column_bytes(s, 0)))
      if let row = try? JSONDecoder().decode(Entry.self, from: data) { rows.append(row) }
    }
    return rows.sorted { $0.opened > $1.opened }
  }
  func entry(_ url: URL) -> Entry? {
    queue.sync { pending[url.standardizedFileURL.path] ?? storedEntry(url) }
  }
  private func storedEntry(_ url: URL) -> Entry? {
    guard db != nil else { return nil }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard
      sqlite3_prepare_v2(db, "SELECT record FROM documents WHERE path = ?", -1, &statement, nil)
        == SQLITE_OK
    else { return nil }
    sqlite3_bind_text(
      statement, 1, url.standardizedFileURL.path, -1,
      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    let bytes = Data(
      bytes: sqlite3_column_blob(statement, 0), count: Int(sqlite3_column_bytes(statement, 0)))
    return try? JSONDecoder().decode(Entry.self, from: bytes)
  }
  private func file(_ path: String) -> URL {
    journal.appendingPathComponent(digest(Data(path.utf8)) + ".json")
  }
  @discardableResult func put(_ entry: Entry) -> Bool {
    queue.sync {
      do {
        try persist(entry)
        pending.removeValue(forKey: entry.path)
        if pending.isEmpty { lastError = nil }
        return true
      } catch {
        pending[entry.path] = entry
        lastError = "Library update pending: " + error.localizedDescription
        do {
          try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
          try JSONEncoder().encode(entry).write(to: file(entry.path), options: .atomic)
        } catch { lastError = "Library change is only in memory: " + error.localizedDescription }
        scheduleRetry()
        return false
      }
    }
  }
  private func scheduleRetry() {
    guard !retryScheduled else { return }
    retryScheduled = true
    queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.retry() }
  }
  private func retry() {
    retryScheduled = false
    for (path, entry) in pending {
      do {
        try persist(entry)
        pending.removeValue(forKey: path)
      } catch { lastError = "Library update pending: " + error.localizedDescription }
    }
    if pending.isEmpty {
      lastError = nil
      retryDelay = 0.25
    } else {
      retryDelay = min(10, retryDelay * 2)
      scheduleRetry()
    }
  }
  private func persist(_ input: Entry) throws {
    try connect()
    func execute(_ sql: String) throws {
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw Failure(String(cString: sqlite3_errmsg(db)))
      }
    }
    try execute("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
    var entry = input
    if let prior = storedEntry(URL(fileURLWithPath: entry.path)) {
      if (prior.position?.readAt ?? 0) > (entry.position?.readAt ?? 0) {
        entry.position = prior.position
      }
      entry.opened = max(entry.opened, prior.opened)
      if entry.driveID == nil {
        entry.driveID = prior.driveID
        entry.account = prior.account
      }
    }
    let data = try JSONEncoder().encode(entry)
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard
      sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO documents VALUES (?,?)", -1, &statement, nil)
        == SQLITE_OK,
      sqlite3_bind_text(statement, 1, entry.path, -1, transient) == SQLITE_OK,
      data.withUnsafeBytes({
        sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient)
      }) == SQLITE_OK,
      sqlite3_step(statement) == SQLITE_DONE
    else { throw Failure(String(cString: sqlite3_errmsg(db))) }
    try execute("COMMIT")
    committed = true
    if pending[entry.path] != nil {
      let path = file(entry.path)
      if FileManager.default.fileExists(atPath: path.path) {
        try FileManager.default.removeItem(at: path)
      }
    }
  }
}
func color(_ hex: String) -> NSColor {
  let v = Int(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
  return NSColor(
    srgbRed: CGFloat(v >> 16) / 255, green: CGFloat((v >> 8) & 255) / 255,
    blue: CGFloat(v & 255) / 255, alpha: 1)
}
struct Palette: Decodable {
  let label: String
  let accent, sidebar, surface: [String]
}
struct Catalog: Decodable { let palettes: [String: Palette] }
let palettes: [String: Palette] = {
  let url = Bundle.module.url(
    forResource: "palettes", withExtension: "json", subdirectory: "Resources")!
  return (try! JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))).palettes
}()
