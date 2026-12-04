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

@Test func renderCacheMovesOnceAndPreservesCurrentCache() throws {
  let files = FileManager.default
  let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? files.removeItem(at: root) }
  let old = root.appendingPathComponent("SimplePDF/Renders-v1")
  let current = root.appendingPathComponent("Drishi Reader/Renders-v1")
  try files.createDirectory(at: old, withIntermediateDirectories: true)
  try Data([1]).write(to: old.appendingPathComponent("page"))
  #expect(StorageMigration.renderDirectory(in: root).path == current.path)
  try files.createDirectory(at: old, withIntermediateDirectories: true)
  try Data([2]).write(to: old.appendingPathComponent("page"))
  #expect(StorageMigration.renderDirectory(in: root).path == current.path)
  #expect(try Data(contentsOf: current.appendingPathComponent("page")) == Data([1]))
  #expect(try Data(contentsOf: old.appendingPathComponent("page")) == Data([2]))
}

@Test func legacyDriveDeploymentDecodesAndEncodesUnderCurrentName() throws {
  let saved = Data(#"{"client_id":"fixture","simplepdf_delta_deployment":"deployment"}"#.utf8)
  let client = try JSONDecoder().decode(Client.self, from: saved)
  let fields = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(client))
  #expect(fields["drishi_reader_delta_deployment"] == "deployment")
  #expect(fields["simplepdf_delta_deployment"] == nil)
}
