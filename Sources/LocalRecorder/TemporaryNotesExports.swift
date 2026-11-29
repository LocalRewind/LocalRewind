import Foundation

enum TemporaryNotesExports {
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LocalRewind-Exports", isDirectory: true)
    }

    /// Only removes expired PDFs in the UUID folders created by email export.
    /// Failures are harmless and retried on the next launch or export.
    static func cleanup(in root: URL = directory, now: Date = Date()) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .contentModificationDateKey]
        guard let rootValues = try? root.resourceValues(forKeys: keys),
              rootValues.isDirectory == true, rootValues.isSymbolicLink != true,
              let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        for folder in folders {
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  let values = try? folder.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) else { continue }
            for file in files where file.pathExtension.lowercased() == "pdf" {
                guard let values = try? file.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      let modified = values.contentModificationDate, modified < cutoff else { continue }
                try? manager.removeItem(at: file)
            }
            if let remaining = try? manager.contentsOfDirectory(atPath: folder.path), remaining.isEmpty {
                try? manager.removeItem(at: folder)
            }
        }
    }
}
