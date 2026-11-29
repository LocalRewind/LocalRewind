import Foundation
import XCTest
@testable import LocalRecorder

final class TemporaryNotesExportsTests: XCTestCase {
    func testCleanupPreservesRecentFilesAndUnrelatedContent() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let now = Date()
        let cutoff = now.addingTimeInterval(-7 * 86400)
        func file(_ folder: String, _ name: String, modified: Date) throws -> URL {
            let directory = root.appendingPathComponent(folder)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(name)
            try Data("test".utf8).write(to: url)
            try manager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let old = try file(UUID().uuidString, "old.pdf", modified: cutoff.addingTimeInterval(-60))
        let recent = try file(UUID().uuidString, "recent.pdf", modified: now)
        let boundary = try file(UUID().uuidString, "boundary.pdf", modified: cutoff.addingTimeInterval(1))
        let unrelated = try file(UUID().uuidString, "other.txt", modified: .distantPast)
        let saved = try file("Saved PDFs", "saved.pdf", modified: .distantPast)
        let symlinkFolder = root.appendingPathComponent(UUID().uuidString)
        try manager.createSymbolicLink(at: symlinkFolder, withDestinationURL: saved.deletingLastPathComponent())
        let link = recent.deletingLastPathComponent().appendingPathComponent("linked.pdf")
        try manager.createSymbolicLink(at: link, withDestinationURL: saved)

        TemporaryNotesExports.cleanup(in: root, now: now)
        XCTAssertFalse(manager.fileExists(atPath: old.path))
        XCTAssertFalse(manager.fileExists(atPath: old.deletingLastPathComponent().path))
        for url in [recent, boundary, unrelated, saved, link, symlinkFolder] {
            XCTAssertTrue(manager.fileExists(atPath: url.path), "Removed protected file: \(url)")
        }
        TemporaryNotesExports.cleanup(in: root, now: now)
        XCTAssertTrue(manager.fileExists(atPath: recent.path))
        TemporaryNotesExports.cleanup(in: root.appendingPathComponent("missing"), now: now)
    }
}
