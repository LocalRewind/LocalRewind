import Foundation

/// One FIFO queue for all local model providers. The slot stays occupied across
/// suspension points and retries, unlike an actor method alone.
actor ModelRequestQueue {
    static let shared = ModelRequestQueue()
    @TaskLocal static var onStatus: (@Sendable (MeetingProcessingState) -> Void)?

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        Self.onStatus?(.queued)
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer { release() }
        Self.onStatus?(.processing)

        // One initial attempt, followed by at most three retries.
        for attempt in 0...3 {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                guard attempt < 3 else { throw error }
                Self.onStatus?(.retrying(attempt: attempt + 1, total: 3))
            }
        }
        preconditionFailure("Every attempt returns or throws")
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
