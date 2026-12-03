import Foundation
import Testing

@testable import DrishiReader

@Test func migratesLibraryAndPreservesWorkingCopyPaths() throws {
  let files = FileManager.default
  let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? files.removeItem(at: root) }
  let old = root.appendingPathComponent("SimplePDF", isDirectory: true)
  let new = root.appendingPathComponent("Drishi Reader", isDirectory: true)
  try files.createDirectory(at: old.appendingPathComponent("Drive"), withIntermediateDirectories: true)
  let contents = Data("saved".utf8)
  try contents.write(to: old.appendingPathComponent("Drive/document.pdf"))
  try StorageMigration.migrateLibrary(in: root)
  try StorageMigration.migrateLibrary(in: root)
  for folder in [old, new] {
    #expect(try Data(contentsOf: folder.appendingPathComponent("Drive/document.pdf")) == contents)
  }
}

@Test func preferenceMigrationKeepsExistingValuesAcrossRetries() throws {
  let prefs = UserDefaults.standard
  let old = "test.reader.old." + UUID().uuidString
  let new = "test.reader.new." + UUID().uuidString
  defer { prefs.removePersistentDomain(forName: old); prefs.removePersistentDomain(forName: new) }
  prefs.setPersistentDomain(["mode": "Light", "remember": true], forName: old)
  prefs.setPersistentDomain(["mode": "Dark"], forName: new)
  try StorageMigration.migratePreferences(prefs, from: old, to: new)
  try StorageMigration.migratePreferences(prefs, from: old, to: new)
  let saved = prefs.persistentDomain(forName: new)
  #expect(saved?["mode"] as? String == "Dark")
  #expect(saved?["remember"] as? Bool == true)
  #expect(prefs.persistentDomain(forName: old)?.isEmpty != false)
}
