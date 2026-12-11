import XCTest
@testable import Ping_Island

final class ClaudeDesktopWatcherTests: XCTestCase {
    func testMetadataRevisionDetectsAtomicReplacementOfEqualLengthContents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadata = directory.appendingPathComponent("metadata.json")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("old".utf8).write(to: metadata)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: metadata.path)
        let first = try XCTUnwrap(ClaudeDesktopWatcher.MetadataRevision(url: metadata))
        XCTAssertEqual(first, ClaudeDesktopWatcher.MetadataRevision(url: metadata))

        try Data("new".utf8).write(to: metadata, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: metadata.path)
        let second = try XCTUnwrap(ClaudeDesktopWatcher.MetadataRevision(url: metadata))
        XCTAssertEqual(first.modifiedAt, second.modifiedAt)
        XCTAssertEqual(first.size, second.size)
        XCTAssertNotEqual(first, second)
    }

    func testDiscoveryIntervalBacksOffWhenNoNewSessionsAreFound() {
        XCTAssertEqual(
            ClaudeDesktopWatcher.discoveryInterval(for: .rootMissing),
            .seconds(60)
        )
        XCTAssertEqual(
            ClaudeDesktopWatcher.discoveryInterval(for: .scanned(registeredNewSession: false)),
            .seconds(15)
        )
        XCTAssertEqual(
            ClaudeDesktopWatcher.discoveryInterval(for: .scanned(registeredNewSession: true)),
            .seconds(2)
        )
    }
}
