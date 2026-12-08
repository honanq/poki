import XCTest
@testable import Poki

@MainActor
final class InstalledAppFreshnessTests: XCTestCase {
    func testAgedInventoryCannotProveAnAppIsMissing() {
        let apps = InstalledApps(cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let readAt = Date(timeIntervalSince1970: 1_000)
        var now = readAt.addingTimeInterval(299)
        apps.now = { now }
        apps.hasIcon = { _ in nil }
        let inventory = InstalledApps.Inventory(apps: [], fresh: true, readAt: readAt)
        XCTAssertEqual(apps.installed("com.example.missing", in: inventory), false)
        now = readAt.addingTimeInterval(300)
        XCTAssertNil(apps.installed("com.example.missing", in: inventory))
        now = readAt.addingTimeInterval(600)
        XCTAssertNil(apps.installed("com.example.missing", in: inventory))
        let positive = InstalledApps.Inventory(apps: [.init(id: "com.example.present", name: "Present", bundleName: nil)],
                                               fresh: true, readAt: readAt)
        XCTAssertEqual(apps.installed("com.example.present", in: positive), true)
    }

    func testInventoryExpiringDuringStoreSearchCannotReportNamedAppMissing() async throws {
        try await withSearch { apps in
            let result = await apps.findResult(name: "Unlisted Fixture", purpose: nil)
            XCTAssertTrue(result.text.contains("could not tell whether"), result.text)
            XCTAssertTrue(result.text.contains("5 min ago"), result.text)
        }
    }

    func testInventoryExpiringDuringPurposeSearchLeavesStatusUnknown() async throws {
        try await withSearch { apps in
            let result = await apps.findResult(name: nil, purpose: "synthetic purpose")
            XCTAssertTrue(result.text.contains("installed: unknown"), result.text)
            XCTAssertTrue(result.text.contains("5 min ago"), result.text)
        }
    }

    func testStillFreshSearchCanConfirmAbsence() async throws {
        try await withSearch(delay: 1) { apps in
            let result = await apps.findResult(name: "Unlisted Fixture", purpose: nil)
            XCTAssertTrue(result.text.contains("no app named"), result.text)
            XCTAssertTrue(result.text.contains("NOT installed"), result.text)
        }
    }

    private func withSearch(delay: TimeInterval = 301, _ body: (InstalledApps) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let apps = InstalledApps(cacheFile: folder.appendingPathComponent("apps.json"))
        let readAt = Date(timeIntervalSince1970: 1_000)
        var now = readAt
        apps.now = { now }
        apps.phone = { [:] }
        apps.call = { _ in Data(#"{"v":{"apps":[]}}"#.utf8) }
        apps.hasIcon = { _ in nil }
        apps.search = { _ in
            now = readAt.addingTimeInterval(delay)
            return [.init(id: "com.example.unlisted", name: "Unlisted Fixture", url: nil)]
        }
        try await body(apps)
    }
}
