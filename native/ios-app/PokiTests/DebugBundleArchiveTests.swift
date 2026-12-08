import XCTest
@testable import Poki

final class DebugBundleArchiveTests: XCTestCase {
    func testExportKeepsTheSharedZipAndRemovesTheIntermediate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = folder.appendingPathComponent("contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("diagnostic sample".utf8).write(to: contents.appendingPathComponent("sample.txt"))
        let zip = try DebugBundle.zipped(contents)
        defer { try? FileManager.default.removeItem(at: zip) }
        let expected = try Data(contentsOf: zip)
        let target = folder.appendingPathComponent("shared.zip")
        try Data("previous export".utf8).write(to: target)

        XCTAssertEqual(try DebugBundle.exportArchive(zip, to: target), target)

        XCTAssertEqual(try Data(contentsOf: target), expected)
        XCTAssertEqual(expected.prefix(2), Data([0x50, 0x4B]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: zip.path), "Only the shareable export should remain")
    }

    func testFailedExportAlsoRemovesTheIntermediate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent("intermediate.zip")
        try Data([0x50, 0x4B]).write(to: zip)
        let target = folder.appendingPathComponent("missing/shared.zip")

        XCTAssertThrowsError(try DebugBundle.exportArchive(zip, to: target))

        XCTAssertFalse(FileManager.default.fileExists(atPath: zip.path), "A failed export must not orphan its intermediate")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
