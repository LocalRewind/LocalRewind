import Foundation

/// Keeps Stop's saves alive so normal application termination can await them.
@MainActor
final class PendingRecordingSaves {
    private var tasks: [UUID: Task<Void, Never>] = [:]

    func add(_ save: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task {
            await save()
            tasks[id] = nil
        }
    }

    func waitForAll() async {
        while let task = tasks.values.first {
            await task.value
        }
    }
}
