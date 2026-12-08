import XCTest
@testable import Poki

@MainActor
final class SettingsVaultTests: XCTestCase {
    func testLaunchOnlyRewritesTheBackupWhenSettingsDiffer() throws {
        let suite = "SettingsVaultTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "chat.vaultTest"
        var backup: Data?
        var writes = 0
        let write: (Data) -> Void = { data in
            writes += 1
            backup = data
        }

        defaults.set("kept", forKey: key)
        SettingsVault.save(defaults: defaults, read: { backup }, write: write)
        let saved = try XCTUnwrap(backup)
        let values = try PropertyListSerialization.propertyList(from: saved, format: nil)
        let xml = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        backup = xml

        defaults.removeObject(forKey: key)
        SettingsVault.restore(defaults: defaults, read: { backup }, write: write)
        XCTAssertEqual(defaults.string(forKey: key), "kept")
        XCTAssertEqual(backup, xml)
        XCTAssertEqual(writes, 1, "Restoring the same values must not rewrite their backup")

        defaults.set("changed", forKey: key)
        SettingsVault.restore(defaults: defaults, read: { backup }, write: write)
        XCTAssertEqual(writes, 2)
        let changed = try XCTUnwrap(backup)
        let updated = try PropertyListSerialization.propertyList(from: changed, format: nil) as? [String: Any]
        XCTAssertEqual(updated?[key] as? String, "changed")
    }
}
