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

/// All recording deadlines use elapsed time. A clock correction must not
/// end an active dictation or extend an automatic silence timeout.
enum RecordingTiming {
    enum Action { case keepListening, restart, rotate }
    typealias Instant = ContinuousClock.Instant

    static func shouldStop(
        hasText: Bool, after seconds: Double, lastVoice: Instant, now: Instant = .now
    ) -> Bool {
        hasText && seconds > 0 && lastVoice.duration(to: now) / .seconds(1) > seconds
    }

    static func action(
        hasLiveSegment: Bool,
        lastVoice: Instant,
        lastChange: Instant,
        taskStart: Instant,
        now: Instant = .now
    ) -> Action {
        let quiet = lastVoice.duration(to: now)
        let unchanged = lastChange.duration(to: now)
        // Commit only when both voice and provisional text have gone quiet.
        if hasLiveSegment, quiet > .milliseconds(1600), unchanged > .milliseconds(1600) {
            return .restart
        }
        // Voice without recognition progress can indicate a stalled task.
        let voiceActive = quiet < .seconds(1)
        if voiceActive, unchanged > .seconds(6) { return .restart }

        // Rotate before the task limit. Prefer a gap between words and
        // avoid repeatedly starting empty tasks in prolonged silence.
        let age = taskStart.duration(to: now)
        if hasLiveSegment || voiceActive,
           age > .seconds(55) || (age > .seconds(45) && quiet > .milliseconds(800)) {
            return .rotate
        }
        return .keepListening
    }
}
