import AppKit
import CryptoKit
import Network
import Security

struct Client: Codable {
  let client_id: String
  let client_secret: String?
  var drishi_reader_delta_deployment: String? = nil

  enum CodingKeys: String, CodingKey {
    case client_id, client_secret, drishi_reader_delta_deployment
  }
}

extension Client {
  init(from decoder: Decoder) throws {
    enum Legacy: String, CodingKey { case simplepdf_delta_deployment }
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    client_id = try fields.decode(String.self, forKey: .client_id)
    client_secret = try fields.decodeIfPresent(String.self, forKey: .client_secret)
    drishi_reader_delta_deployment = try fields.decodeIfPresent(String.self, forKey: .drishi_reader_delta_deployment)
      ?? decoder.container(keyedBy: Legacy.self).decodeIfPresent(String.self, forKey: .simplepdf_delta_deployment)
  }
}
struct Credentials: Codable {
  let client: Client
  let refresh: String
  let account: String
}
enum Vault {
  static func load() -> Credentials? {
    var q = query
    q[kSecReturnData as String] = true
    var out: CFTypeRef?
    var status = SecItemCopyMatching(q as CFDictionary, &out)
    let useLegacy = status == errSecItemNotFound
    if useLegacy {
      q[kSecAttrService as String] = legacyService
      status = SecItemCopyMatching(q as CFDictionary, &out)
    }
    guard status == errSecSuccess, let data = out as? Data,
          let credentials = try? JSONDecoder().decode(Credentials.self, from: data) else { return nil }
    if useLegacy {
      // Copy only when absent. Keep the original usable if Keychain declines the migration.
      _ = add(data)
    }
    return credentials
  }
  static let legacyService = "app.simplepdf.drive"

  static func remove() {
    var old = query
    old[kSecAttrService as String] = legacyService
    SecItemDelete(old as CFDictionary)
    SecItemDelete(query as CFDictionary)
  }

  static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.drishi.reader.drive", kSecAttrAccount as String: "oauth",
    ]
  }
  private static func add(_ data: Data) -> OSStatus {
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    return SecItemAdd(item as CFDictionary, nil)
  }

  static func put(_ value: Credentials) throws {
    let data = try JSONEncoder().encode(value)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    if status == errSecItemNotFound {
      guard add(data) == errSecSuccess else {
        throw Failure("Could not store the Drive login in Keychain.")
      }
    } else if status != errSecSuccess {
      throw Failure("Could not update Keychain.")
    }
  }
}
@MainActor final class Login {
  static let shared = Login()
  static let bundledClientURL = Bundle.main.url(forResource: "google-desktop", withExtension: "json")
  var listener: NWListener?
  var callback: CheckedContinuation<String, Error>?
  var expected = "", redirect = ""
  func finish(_ result: Result<String, Error>) {
    let c = callback
    callback = nil
    listener?.cancel()
    listener = nil
    c?.resume(with: result)
  }
  func signIn() async throws -> Credentials {
    guard listener == nil else { throw Failure("A sign-in window is already open.") }
    struct File: Decodable { let installed: Client }
    guard let configURL = Self.bundledClientURL else {
      throw Failure("Google Drive is unavailable in this build.")
    }
    let client = try JSONDecoder().decode(File.self, from: Data(contentsOf: configURL)).installed
    let verifier = UUID().uuidString + UUID().uuidString
    let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    expected = UUID().uuidString
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let l = try NWListener(using: parameters)
    listener = l
    let code: String = try await withCheckedThrowingContinuation { continuation in
      callback = continuation
      l.stateUpdateHandler = { [weak self] state in
        Task { @MainActor in
          guard let self, self.listener === l else { return }
          if case .failed(let e) = state { self.finish(.failure(e)) }
          if case .ready = state, let port = l.port {
            self.redirect = "http://127.0.0.1:\(port.rawValue)/callback"
            var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            let fields = [
              "client_id": client.client_id, "response_type": "code", "redirect_uri": self.redirect,
              "code_challenge": challenge, "code_challenge_method": "S256", "state": self.expected,
              "scope":
                "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/drive.appdata"
                + (client.drishi_reader_delta_deployment == nil
                  ? "" : " https://www.googleapis.com/auth/script.external_request"),
              "access_type": "offline", "prompt": "consent",
            ]
            c.queryItems = fields.map(URLQueryItem.init)
            if !NSWorkspace.shared.open(c.url!) {
              self.finish(.failure(Failure("Could not open your browser.")))
            }
          }
        }
      }
      l.newConnectionHandler = { con in
        con.start(queue: .main)
        con.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
          Task { @MainActor in
            guard
              let line = data.flatMap({ String(data: $0, encoding: .utf8) })?.components(
                separatedBy: "\r\n"
              ).first,
              let target = line.split(separator: " ").dropFirst().first,
              let parts = URLComponents(string: String(target)), parts.path == "/callback",
              parts.queryItems?.first(where: { $0.name == "state" })?.value == self.expected
            else {
              con.cancel()
              return
            }
            let code = parts.queryItems?.first(where: { $0.name == "code" })?.value
            con.send(
              content: Data(
                "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\nReturn to Drishi Reader. You can close this tab."
                  .utf8), completion: .contentProcessed({ _ in con.cancel() }))
            self.finish(
              code.map { .success($0) } ?? .failure(Failure("Google sign-in was cancelled.")))
          }
        }
      }
      l.start(queue: .main)
      DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
        if self.listener === l { self.finish(.failure(Failure("Sign-in timed out."))) }
      }
    }
    let response = try await token(
      client,
      [
        "code": code, "code_verifier": verifier, "redirect_uri": redirect,
        "grant_type": "authorization_code",
      ])
    guard let refresh = response["refresh_token"], let access = response["access_token"] else {
      throw Failure("Google did not return offline access.")
    }
    var req = URLRequest(
      url: URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!)
    req.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
    let (data, _) = try await URLSession.shared.data(for: req)
    struct About: Decodable {
      struct User: Decodable { let emailAddress: String }
      let user: User
    }
    let account = try JSONDecoder().decode(About.self, from: data).user.emailAddress
    return Credentials(client: client, refresh: refresh, account: account)
  }
  func token(
    _ client: Client, _ fields: [String: String], session: URLSession = .shared,
    endpoint: URL = URL(string: "https://oauth2.googleapis.com/token")!,
    metrics: TransferMetrics? = nil
  )
    async throws -> [String: String]
  {
    var values = fields
    values["client_id"] = client.client_id
    values["client_secret"] = client.client_secret
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    let body = values.map {
      $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }.joined(separator: "&")
    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.httpBody = Data(body.utf8)
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let (data, res) = try await session.data(for: req, delegate: metrics)
    guard (res as? HTTPURLResponse)?.statusCode == 200,
      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw Failure("Google authorization expired or was declined. Sign in again.") }
    return obj.compactMapValues { $0 as? String }
  }
}
