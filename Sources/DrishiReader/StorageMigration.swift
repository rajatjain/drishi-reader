import Foundation

enum StorageMigration {
  static let libraryName = "Drishi Reader"
  static let preferencesID = "app.drishi.reader"
  static let previousID = "app.simplepdf.reader"

  static func renderDirectory(in caches: URL) -> URL {
    let files = FileManager.default
    let root = caches.appendingPathComponent(libraryName, isDirectory: true)
    let current = root.appendingPathComponent("Renders-v1", isDirectory: true)
    let previous = caches.appendingPathComponent("SimplePDF/Renders-v1", isDirectory: true)
    if files.fileExists(atPath: previous.path), !files.fileExists(atPath: current.path) {
      // Render images can be regenerated if the old cache cannot be moved.
      try? files.createDirectory(at: root, withIntermediateDirectories: true)
      try? files.moveItem(at: previous, to: current)
    }
    return current
  }

  static func migrateLibrary(in support: URL) throws {
    let files = FileManager.default
    let old = support.appendingPathComponent("SimplePDF", isDirectory: true)
    let new = support.appendingPathComponent(libraryName, isDirectory: true)
    if let target = try? files.destinationOfSymbolicLink(atPath: old.path),
       URL(fileURLWithPath: target, relativeTo: support).standardizedFileURL.path == new.path {
      return
    }
    if files.fileExists(atPath: old.path) {
      guard !files.fileExists(atPath: new.path) else {
        throw Failure("Both SimplePDF and Drishi Reader libraries exist. Both have been preserved. Resolve the two folders before opening Reader.")
      }
      let names = try files.contentsOfDirectory(atPath: old.path)
      let metadata = ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "library.sqlite-journal",
                      "Reading session.json", "Pending library writes", ".DS_Store"]
      if names.contains(where: { !metadata.contains($0) && !$0.hasPrefix("restart-") }) {
        try Data().write(to: old.appendingPathComponent(".preserve-simplepdf-path"), options: .atomic)
      }
      try files.moveItem(at: old, to: new)
    }
    // Saved Drive entries and session tabs may contain absolute working-copy paths.
    if files.fileExists(atPath: new.appendingPathComponent(".preserve-simplepdf-path").path) {
      try files.createSymbolicLink(at: old, withDestinationURL: new)
    }
  }

  static func migratePreferences(_ preferences: UserDefaults, from old: String, to new: String) throws {
    guard let previous = preferences.persistentDomain(forName: old), !previous.isEmpty else { return }
    let current = preferences.persistentDomain(forName: new) ?? [:]
    let merged = previous.merging(current) { _, current in current }
    preferences.setPersistentDomain(merged, forName: new)
    guard preferences.synchronize(),
          let stored = preferences.persistentDomain(forName: new),
          NSDictionary(dictionary: stored).isEqual(to: merged) else {
      throw Failure("Could not verify the migrated Drishi Reader preferences. The original settings were preserved.")
    }
    preferences.removePersistentDomain(forName: old)
    _ = preferences.synchronize()
  }
}
