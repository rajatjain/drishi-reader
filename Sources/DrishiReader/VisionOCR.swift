import AppKit
import Security
import SwiftUI

private enum VisionKeychain {
  static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "app.drishi.reader.vision",
    kSecAttrAccount as String: "validated-api-key",
  ]

  static func load() -> String? {
    var lookup = query
    lookup[kSecReturnData as String] = true
    var result: CFTypeRef?
    guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func save(_ key: String?) throws {
    var status: OSStatus
    if let key {
      let data = Data(key.utf8)
      status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
      if status == errSecItemNotFound {
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        status = SecItemAdd(item as CFDictionary, nil)
      }
    } else {
      status = SecItemDelete(query as CFDictionary)
      if status == errSecItemNotFound { return }
    }
    guard status == errSecSuccess else { throw Failure("Could not update the Vision API key in Keychain.") }
  }
}

private struct VisionResponse: Decodable {
  struct Problem: Decodable {
    var code: Int?
    var status: String?
    struct Detail: Decodable { var reason: String? }
    var details: [Detail]?
  }
  struct Page: Decodable {
    struct Text: Decodable { var text: String }
    var fullTextAnnotation: Text?
    var error: Problem?
  }
  var responses: [Page]?
  var error: Problem?
}

private struct VisionRejection: LocalizedError {
  var errorDescription: String? { "Google rejected this key or its access to Cloud Vision. Check the key, API restrictions, and project billing." }
}

@MainActor final class VisionOCR: NSObject, ObservableObject {
  static let shared = VisionOCR(savedKey: VisionKeychain.load(), persist: VisionKeychain.save)
  static let availabilityChanged = Notification.Name("VisionOCRAvailabilityChanged")
  private let session: URLSession
  private let preferences: UserDefaults
  private let persist: (String?) throws -> Void
  private var key: String? {
    didSet {
      enabled = key != nil
      NotificationCenter.default.post(name: Self.availabilityChanged, object: self)
    }
  }
  @Published private(set) var enabled: Bool
  @Published private(set) var testing = false
  @Published private(set) var status = ""
  init(savedKey: String?, persist: @escaping (String?) throws -> Void,
       session: URLSession = URLSession(configuration: .ephemeral), preferences: UserDefaults = .standard) {
    self.key = savedKey
    enabled = savedKey != nil
    self.persist = persist
    self.preferences = preferences
    self.session = session
  }

  private func countKey(_ date: Date) -> String {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
    return "visionSelections.\(parts.year!).\(parts.month!)"
  }
  func count(at date: Date) -> Int { preferences.integer(forKey: countKey(date)) }

  func validate(_ candidate: String) async {
    let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !testing, !candidate.isEmpty else { return }
    testing = true
    defer { testing = false }
    status = "Testing with a sample image…"
    do {
      let image = NSImage(size: NSSize(width: 240, height: 70), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        ("DRISHI" as NSString).draw(at: NSPoint(x: 15, y: 10), withAttributes:
          [.font: NSFont.systemFont(ofSize: 38), .foregroundColor: NSColor.black])
        return true
      }
      guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
      else { throw Failure("Could not create the test image.") }
      let text = try await request(png, key: candidate)
      guard text.localizedCaseInsensitiveContains("DRISHI") else { throw Failure("Google did not recognize the test image. Try again.") }
      try persist(candidate)
      key = candidate
      status = "Key verified and saved."
    } catch {
      if error is VisionRejection, key == candidate { invalidate() }
      status = error.localizedDescription + (key != nil && key != candidate ? " Your previously verified key is still active." : "")
    }
  }

  func remove() {
    guard !testing else { return }
    do {
      try persist(nil)
      key = nil
      status = "Key removed."
    } catch { status = error.localizedDescription }
  }
  private func invalidate() {
    key = nil
    try? persist(nil)
    status = "The saved key was rejected. Verify a key to enable recognition."
  }
  func recognize(_ png: Data) async throws -> String {
    guard let key else { throw Failure("Verify a Cloud Vision API key in Settings.") }
    let date = Date()
    do {
      let text = try await request(png, key: key)
      preferences.set(count(at: date) + 1, forKey: countKey(date))
      objectWillChange.send()
      return text
    } catch {
      if error is VisionRejection, self.key == key { invalidate() }
      throw error
    }
  }
  private func request(_ png: Data, key: String) async throws -> String {
    var request = URLRequest(url: URL(string: "https://vision.googleapis.com/v1/images:annotate")!)
    request.httpMethod = "POST"
    request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["requests": [[
      "image": ["content": png.base64EncodedString()],
      "features": [["type": "DOCUMENT_TEXT_DETECTION"]]
    ]]])
    let (data, response) = try await session.data(for: request)
    let http = (response as? HTTPURLResponse)?.statusCode ?? 0
    let result = try? JSONDecoder().decode(VisionResponse.self, from: data)
    let problem = result?.error ?? result?.responses?.first?.error
    let quota = http == 429 || problem?.status == "RESOURCE_EXHAUSTED" || problem?.code == 8
      || problem?.details?.contains { ($0.reason ?? "").contains("RATE_LIMIT") || ($0.reason ?? "").contains("QUOTA") } == true
    if quota { throw Failure("Google’s OCR quota has been reached. Try again later.") }
    if http == 401 || http == 403 || problem?.code == 7 || problem?.code == 16 ||
        problem?.details?.contains(where: { ($0.reason ?? "").hasPrefix("API_KEY_") }) == true {
      throw VisionRejection()
    }
    guard http == 200, problem == nil, let page = result?.responses?.first else {
      throw Failure("Google Vision could not process the image (HTTP \(http)).")
    }
    return page.fullTextAnnotation?.text ?? ""
  }
}

struct VisionSettings: View {
  @ObservedObject var vision = VisionOCR.shared
  @ViewState private var candidate = ""
  var body: some View {
    Form {
      Section("Google Cloud Vision") {
        SecureField("API key", text: $candidate)
        HStack {
          Button("Save & Test") {
            let entered = candidate
            Task { await vision.validate(entered); candidate = "" }
          }.disabled(candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vision.testing)
          if vision.enabled { Button("Remove key") { candidate = ""; vision.remove() } }
          Link("Get an API key", destination: URL(string: "https://console.cloud.google.com/apis/credentials")!)
        }
        Text(vision.status.isEmpty ? (vision.enabled ? "Verified key in Keychain." : "Test with a sample image to enable recognition.") : vision.status)
          .font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
      }.disabled(vision.testing)
      TimelineView(.periodic(from: .now, by: 60)) { tick in
        LabeledContent("Selections this month on this Mac", value: String(vision.count(at: tick.date)))
      }
      Link("View costs in Google Cloud", destination: URL(string: "https://console.cloud.google.com/billing")!)
    }
  }
}
