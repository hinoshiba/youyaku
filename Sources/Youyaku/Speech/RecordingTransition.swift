/// One outstanding permission request or final transcript per recorder.
/// A system prompt or recognition callback can finish after cancellation.
/// Only the task that still owns the transition may publish a result.
@MainActor
final class RecordingTransition {
    private var pending: Task<Void, Never>?

    var isPending: Bool { pending != nil }

    func perform<Value: Sendable>(
        _ operation: @escaping @MainActor () async -> Value,
        then receive: @escaping @MainActor (Value) -> Void
    ) {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let value = await operation()
            // A replacement may already be waiting. Never clear its task.
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            receive(value)
        }
    }

    func cancel() {
        let old = pending
        pending = nil
        old?.cancel()
    }
}
