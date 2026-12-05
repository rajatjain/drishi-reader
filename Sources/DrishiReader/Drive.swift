import AppKit
import PDFKit
import Security

struct DriveHTTPError: LocalizedError {
  let status: Int
  var errorDescription: String? {
    status == 412
      ? "Drive changed during upload. Retrying on the next sync."
      : "Google Drive returned HTTP " + String(status) + "."
  }
}
struct DriveFile: Codable, Identifiable {
  let id: String
  let name: String
}
struct Metadata: Decodable {
  let etag: String
  let title: String
  let md5Checksum: String
}
struct SyncState: Codable {
  var base: String
  var conflict: String?
}
@MainActor final class Drive: ObservableObject {
  static let shared = Drive()
  @Published var credentials: Credentials?
  let store: Store
  let metrics = TransferMetrics()
  @Published private(set) var transfer = TransferMetrics.Counts()
  let serviceURL: URL
  let scriptURL: URL
  let tokenURL: URL
  let session: URLSession
  private var checkedWritesFor: String?
  init(
    store: Store = .shared, session: URLSession = .shared, credentials: Credentials? = Vault.load(),
    serviceURL: URL = URL(string: "https://www.googleapis.com/")!,
    scriptURL: URL = URL(string: "https://script.googleapis.com/")!,
    tokenURL: URL = URL(string: "https://oauth2.googleapis.com/token")!
  ) {
    self.serviceURL = serviceURL
    self.scriptURL = scriptURL
    self.tokenURL = tokenURL
    self.store = store
    self.session = session
    self.credentials = credentials
  }
  @Published var files: [DriveFile] = []
  @Published var status = ""
  @Published var listing = false
  var running = false, again = false
  private var token = "", expires = Date.distantPast
  let device: String = {
    if let id = defaults.string(forKey: "device") { return id }
    let id = UUID().uuidString
    defaults.set(id, forKey: "device")
    return id
  }()
  func signIn() {
    Task {
      do {
        let c = try await Login.shared.signIn()
        try Vault.put(c)
        token = ""
        credentials = c
        files = []
        loadFiles()
        schedule()
      } catch is CancellationError {} catch { alert(error) }
    }
  }
  func signOut() {
    heldUploads.removeAll()
    approvedUploads.removeAll()
    Vault.remove()
    credentials = nil
    token = ""
    files = []
    status = "Signed out"
  }
  func request(
    _ path: String, method: String = "GET", body: Data? = nil, type: String = "application/json",
    etag: String? = nil, script: Bool = false
  ) async throws -> Data {
    defer { transfer = metrics.snapshot }
    guard let c = credentials else { throw Failure("Sign in to Google Drive.") }
    if token.isEmpty || expires < Date() {
      let result = try await Login.shared.token(
        c.client, ["refresh_token": c.refresh, "grant_type": "refresh_token"], session: session,
        endpoint: tokenURL, metrics: metrics)
      guard credentials?.account == c.account, let access = result["access_token"] else {
        throw Failure("Sign in again.")
      }
      token = access
      expires = Date().addingTimeInterval(3300)
    }
    guard let url = URL(string: path, relativeTo: script ? scriptURL : serviceURL)?.absoluteURL
    else {
      throw Failure("Invalid Drive request.")
    }
    var req = URLRequest(url: url)
    if script { req.timeoutInterval = 360 }
    req.httpMethod = method
    req.httpBody = body
    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    req.setValue(type, forHTTPHeaderField: "Content-Type")
    if let etag { req.setValue(etag, forHTTPHeaderField: "If-Match") }
    let (data, res) = try await session.data(for: req, delegate: metrics)
    guard credentials?.account == c.account else { throw CancellationError() }
    let code = (res as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
      if code == 401 { token = "" }
      throw DriveHTTPError(status: code)
    }
    return data
  }
  // Probe the exact media-upload operation on our own disposable app-data file.
  // An API that ignores the precondition must never overwrite a user's PDF.
  func verifyConditionalUploads() async throws {
    guard let account = credentials?.account else { throw Failure("Sign in to sync.") }
    if checkedWritesFor == account { return }
    let metadata = try JSONSerialization.data(withJSONObject: [
      "name": "write-check-" + UUID().uuidString, "parents": ["appDataFolder"],
      "mimeType": "application/pdf",
    ])
    let created = try await request("drive/v3/files?fields=id", method: "POST", body: metadata)
    struct Created: Decodable { let id: String }
    let id = try JSONDecoder().decode(Created.self, from: created).id
    let path = "upload/drive/v2/files/" + id + "?uploadType=media"
    do {
      _ = try await request(
        path, method: "PUT", body: Data("%PDF-write-check".utf8), type: "application/pdf",
        etag: "\"never-current-conditional-write-check\"")
    } catch let error as DriveHTTPError where error.status == 412 {
      _ = try await request("drive/v3/files/" + id, method: "DELETE")
      checkedWritesFor = account
      return
    } catch {
      _ = try? await request("drive/v3/files/" + id, method: "DELETE")
      throw error
    }
    _ = try? await request("drive/v3/files/" + id, method: "DELETE")
    throw Failure(
      "Drive did not enforce version checks. Your edits are saved on this Mac. Use Save a Copy to export them."
    )
  }
  func list(query: String, space: String) async throws -> [DriveFile] {
    struct Page: Decodable {
      let files: [DriveFile]
      let nextPageToken: String?
    }
    var result: [DriveFile] = []
    var next: String?
    repeat {
      var parts = URLComponents()
      parts.queryItems = [
        "q": query, "spaces": space, "fields": "nextPageToken,files(id,name)", "pageSize": "100",
        "pageToken": next,
      ].compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
      let page = try JSONDecoder().decode(
        Page.self, from: try await request("drive/v3/files?" + parts.percentEncodedQuery!))
      result += page.files
      next = page.nextPageToken
    } while next != nil
    return result
  }
  func loadFiles() {
    guard !listing, credentials != nil else { return }
    listing = true
    Task {
      defer { listing = false }
      do {
        files = try await list(
          query: "trashed = false and mimeType = 'application/pdf'", space: "drive")
        status = ""
      } catch { status = error.localizedDescription }
    }
  }
  func localURL(_ id: String, _ account: String) -> URL {
    let copy = store.folder.appendingPathComponent("Drive").appendingPathComponent(digest(Data(account.utf8)))
      .appendingPathComponent(digest(Data(id.utf8))).appendingPathComponent("document.pdf")
    // Keep the original record key for Drive files indexed before the library moved.
    let legacy = store.folder.deletingLastPathComponent().appendingPathComponent("SimplePDF")
      .appendingPathComponent(String(copy.path.dropFirst(store.folder.path.count + 1)))
    if store.entry(legacy) != nil, legacy.resolvingSymlinksInPath() == copy.resolvingSymlinksInPath() {
      return legacy
    }
    return copy
  }
  func baseURL(_ url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent("baseline.pdf")
  }
  func stateURL(_ url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent("sync.json")
  }
  func writeState(_ state: SyncState, _ url: URL) throws {
    try JSONEncoder().encode(state).write(to: stateURL(url), options: .atomic)
  }
  func meta(_ id: String) async throws -> Metadata {
    try JSONDecoder().decode(
      Metadata.self, from: try await request("drive/v2/files/\(id)?fields=etag,title,md5Checksum"))
  }
  func download(_ id: String, _ m: Metadata) async throws -> Data {
    let bytes = try await request("drive/v3/files/\(id)?alt=media")
    guard checksum(bytes) == m.md5Checksum, PDFDocument(data: bytes) != nil else {
      throw Failure("The Drive file changed while downloading. Try again.")
    }
    return bytes
  }
  @Published private(set) var opening = Set<String>()
  func open(_ f: DriveFile, from page: LibraryPage? = nil) {
    func show(_ url: URL) {
      if let page { page.open(url) } else { App.shared.open(url) }
    }
    guard let account = credentials?.account else { return }
    let url = localURL(f.id, account)
    if FileManager.default.fileExists(atPath: url.path), store.entry(url) != nil {
      show(url)
      schedule()
      return
    }
    guard opening.insert(f.id).inserted else { return }
    Task {
      defer { opening.remove(f.id) }
      do {
        let m = try await meta(f.id)
        let data = try await download(f.id, m)
        guard !store.isRemoved(url) else { return }
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: baseURL(url), options: .atomic)
        try writeState(.init(base: m.md5Checksum), url)
        try data.write(to: url, options: .atomic)
        store.put(
          Entry(path: url.path, name: m.title, driveID: f.id, account: account, opened: Date()))
        show(url)
        schedule()
      } catch { alert(error) }
    }
  }
  struct FullUpload: Equatable, Identifiable {
    let path: String, name: String, account: String, revision: String, etag: String
    let bytes: Int
    var id: String { path }
    var size: String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
  }
  @Published private(set) var heldUploads: [String: FullUpload] = [:]
  private var approvedUploads: [String: FullUpload] = [:]
  func allowFullUpload(_ upload: FullUpload) {
    guard heldUploads[upload.path] == upload, credentials?.account == upload.account else { return }
    approvedUploads[upload.path] = upload
    schedule()
  }
  private func appendInDrive(
    id: String, metadata: Metadata, resultHash: String, baseLength: Int,
    result: Data, deployment: String
  ) async throws -> Metadata {
    guard !deployment.isEmpty,
      deployment.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    else { throw Failure("Invalid Apps Script deployment ID.") }
    var edit: [String: Any] = [
      "id": id, "base": metadata.md5Checksum, "result": resultHash, "etag": metadata.etag,
      "length": baseLength, "tail": result.suffix(from: baseLength).base64EncodedString(),
    ]
    var function = "appendRevision"
    if baseLength > 32 * 1024 * 1024 {
      function = "appendLargeRevision"
      let size = 4 * 1024 * 1024
      edit["chunks"] = stride(from: 0, to: baseLength, by: size).map { start in
        let end = start + size >= baseLength ? result.count : start + size
        return digest(result[start..<end])
      }
    }
    let body = try JSONSerialization.data(withJSONObject: [
      "function": function, "parameters": [edit],
    ])
    let bytes = try await request(
      "v1/scripts/" + deployment + ":run", method: "POST", body: body, script: true)
    struct Execution: Decodable {
      struct Response: Decodable { let result: Metadata }
      struct ScriptError: Decodable { let message: String }
      let response: Response?
      let error: ScriptError?
    }
    let execution = try JSONDecoder().decode(Execution.self, from: bytes)
    guard let result = execution.response?.result else {
      throw Failure(execution.error?.message ?? "Drive revision was not confirmed.")
    }
    return result
  }
  func schedule() {
    guard credentials != nil else { return }
    if running {
      again = true
      return
    }
    running = true
    Task {
      defer {
        running = false
        if again {
          again = false
          schedule()
        }
      }
      let account = credentials?.account
      for e in store.entries(includeRemoved: true) where e.driveID != nil && e.account == account {
        guard credentials?.account == account else { break }
        do { try await sync(e) } catch {
          App.shared.readers.first { $0.url.path == e.path }?.cloudLabel.stringValue =
            error is URLError ? "Offline" : "Sync needs attention"
          status = error.localizedDescription
        }
      }
    }
  }
  func sync(_ e: Entry) async throws {
    guard let id = e.driveID else { return }
    let url = URL(fileURLWithPath: e.path)
    var state = try JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL(url)))
    let r = App.shared.readers.first { $0.url == url }
    let attrs = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
    let signature =
      "\(attrs.contentModificationDate?.timeIntervalSince1970 ?? 0):\(attrs.fileSize ?? 0)"
    let localHash: String
    if let cached = hashes[url], cached.0 == signature {
      localHash = cached.1
    } else {
      localHash = checksum(try Data(contentsOf: url, options: .mappedIfSafe))
      hashes[url] = (signature, localHash)
    }
    guard r != nil || state.base != localHash || pendingPosition(e) else { return }
    let m = try await meta(id)
    if m.md5Checksum == localHash {
      if state.base != localHash || !FileManager.default.fileExists(atPath: baseURL(url).path) {
        try Data(contentsOf: url).write(to: baseURL(url), options: .atomic)
        state.base = localHash
        state.conflict = nil
        try writeState(state, url)
      }
    } else if r?.dirty != true {
      let local = try Data(contentsOf: url)
      guard checksum(local) == localHash else { return }
      var result: Data
      var downloadedBase: Data?
      if m.md5Checksum == state.base {
        result = local
      } else {
        let remote = try await download(id, m)
        downloadedBase = remote
        if localHash == state.base {
          result = remote
        } else if let j = MarkJournal.read(url), j.base == state.base,
          let merged = Merge.replay(j, local: local, remote: remote)
        {
          result = merged
        } else if let base = try? Data(contentsOf: baseURL(url)), checksum(base) == state.base,
          let merged = Merge.reconcile(base: base, local: local, remote: remote)
        {
          result = merged
        } else {
          guard let r else {
            status = "Open \(e.name) to resolve its conflict."
            return
          }
          let key = localHash + m.md5Checksum
          guard state.conflict != key else {
            r.cloudLabel.stringValue = "Conflict · Sync to review"
            return
          }
          switch resolveConflict(e.name, local: local, remote: remote, page: e.position?.page ?? 0)
          {
          case .both:
            let copy = store.folder.appendingPathComponent(
              "Local edits " + UUID().uuidString.prefix(8) + " "
                + URL(fileURLWithPath: e.name).lastPathComponent)
            try local.write(to: copy, options: .withoutOverwriting)
            App.shared.open(copy)
            result = remote
          case .drive: result = remote
          case .local: result = local
          case .later:
            state.conflict = key
            try writeState(state, url)
            return
          }
        }
      }
      guard r?.dirty != true, checksum(try Data(contentsOf: url)) == localHash else { return }
      let newHash = checksum(result)
      if newHash != m.md5Checksum {
        let upload = FullUpload(
          path: e.path, name: e.name, account: e.account ?? "", revision: newHash, etag: m.etag,
          bytes: result.count)
        let approved = approvedUploads[e.path] == upload
        if heldUploads[e.path] == upload && !approved {
          r?.cloudLabel.stringValue = "Full upload paused"
          try await syncPosition(e, url: url, reader: r)
          return
        }
        try await verifyConditionalUploads()
        let after: Metadata
        if !approved, let deployment = credentials?.client.drishi_reader_delta_deployment,
          let original = downloadedBase
            ?? (try? Data(contentsOf: baseURL(url), options: .mappedIfSafe)),
          result.count > original.count, result.count - original.count <= 1024 * 1024,
          result.starts(with: original),
          checksum(original) == m.md5Checksum
        {
          do {
            after = try await appendInDrive(
              id: id, metadata: m, resultHash: newHash, baseLength: original.count, result: result,
              deployment: deployment)
          } catch {
            if result.count > 32 * 1024 * 1024, !(error is URLError), !(error is CancellationError)
            {
              heldUploads[e.path] = upload
              status = "Delta upload pending for " + e.name + ". " + error.localizedDescription
            }
            throw error
          }
        } else {
          if !approved
            && (result.count > 32 * 1024 * 1024
              || credentials?.client.drishi_reader_delta_deployment != nil)
          {
            heldUploads[e.path] = upload
            status = "Saved locally. Upload " + upload.size + " to publish " + e.name + "."
            r?.cloudLabel.stringValue = "Full upload paused"
            try await syncPosition(e, url: url, reader: r)
            return
          }
          let response = try await request(
            "upload/drive/v2/files/\(id)?uploadType=media&fields=etag,title,md5Checksum",
            method: "PUT", body: result, type: "application/pdf", etag: m.etag)
          after = try JSONDecoder().decode(Metadata.self, from: response)
        }
        guard after.md5Checksum == newHash else {
          throw Failure("Drive did not confirm the saved PDF.")
        }
      }
      if result != local {
        guard r?.dirty != true, checksum(try Data(contentsOf: url)) == localHash else { return }
        try result.write(to: url, options: .atomic)
        if let doc = PDFDocument(data: result) {
          r?.replace(doc)
          r?.captureDiskStamp()
        }
      }
      try result.write(to: baseURL(url), options: .atomic)
      state = .init(base: newHash)
      try writeState(state, url)
    }
    if heldUploads.removeValue(forKey: e.path) != nil { status = "" }
    approvedUploads.removeValue(forKey: e.path)
    r?.cloudLabel.stringValue = r?.dirty == true ? "Unsaved edits" : "Synced"
    try await syncPosition(e, url: url, reader: r)
  }
  var hashes: [URL: (String, String)] = [:]
  var lastPositionCheck: [String: Date] = [:]
  func pendingPosition(_ e: Entry) -> Bool {
    (e.position?.readAt ?? 0) > defaults.double(forKey: "position.sent." + e.path)
  }
  struct Location: Codable {
    let version: Int
    let document: String
    let device: String
    let position: Position
  }
  func syncPosition(_ e: Entry, url: URL, reader: Reader?) async throws {
    guard let id = e.driveID, defaults.object(forKey: "remember") as? Bool != false else { return }
    if !pendingPosition(e), let last = lastPositionCheck[e.path],
      Date().timeIntervalSince(last) < 60
    {
      return
    }
    let prefix = "position-v1-" + digest(Data(id.utf8)) + "-"
    let records = try await list(
      query: "trashed = false and name contains '\(prefix)'", space: "appDataFolder")
    var newest = store.entry(url)?.position
    for f in records where f.name != prefix + device {
      let data = try await request("drive/v3/files/\(f.id)?alt=media")
      if let loc = try? JSONDecoder().decode(Location.self, from: data), loc.version == 1,
        loc.document == id, loc.position.readAt > (newest?.readAt ?? 0)
      {
        newest = loc.position
      }
    }
    reader?.remember()
    guard var current = store.entry(url) else {
      throw Failure("Document library is temporarily unavailable.")
    }
    if let newest, newest.readAt > (current.position?.readAt ?? 0) {
      current.position = newest
      store.put(current)
      if reader?.canResumeRemote == true {
        reader?.restoring = true
        reader?.restore(newest)
        reader?.restoring = false
      }
      defaults.set(newest.readAt, forKey: "position.sent." + e.path)
    } else if let p = current.position, pendingPosition(current) {
      let data = try JSONEncoder().encode(
        Location(version: 1, document: id, device: device, position: p))
      if let existing = records.first(where: { $0.name == prefix + device }) {
        _ = try await request(
          "upload/drive/v3/files/\(existing.id)?uploadType=media", method: "PATCH", body: data)
      } else {
        let boundary = UUID().uuidString
        let meta = try JSONSerialization.data(withJSONObject: [
          "name": prefix + device, "parents": ["appDataFolder"],
        ])
        var body = Data("--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8)
        body.append(meta)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        _ = try await request(
          "upload/drive/v3/files?uploadType=multipart", method: "POST", body: body,
          type: "multipart/related; boundary=" + boundary)
      }
      defaults.set(p.readAt, forKey: "position.sent." + e.path)
    }
    lastPositionCheck[e.path] = Date()
  }
  func manual() {
    heldUploads.removeAll()  // Retry delta transfer after a deployment or connectivity change.
    for e in store.entries(includeRemoved: true) where e.account == credentials?.account && e.driveID != nil {
      let url = URL(fileURLWithPath: e.path)
      if var s = try? JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL(url))),
        s.conflict != nil
      {
        s.conflict = nil
        try? writeState(s, url)
      }
    }
    schedule()
  }
}
