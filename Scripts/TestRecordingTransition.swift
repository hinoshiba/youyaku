#if os(macOS)
import Foundation
#endif

/// No microphone, speech service or platform frameworks. Each reply can be
/// delivered independently of task cancellation, as with a system prompt.
@MainActor
private final class Reply {
    private var waiting: CheckedContinuation<String, Never>?
    private(set) var returned = false

    func read() async -> String {
        let value = await withCheckedContinuation { waiting = $0 }
        returned = true
        return value
    }

    func send(_ value: String) async {
        await waitUntil { self.waiting != nil }
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: value)
        await waitUntil { self.returned }
    }

    var isWaiting: Bool { waiting != nil }
}

@MainActor
private func waitUntil(_ done: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
        precondition(ContinuousClock.now < deadline, "Transition did not settle")
        await Task.yield()
    }
}

@main @MainActor
enum TestRecordingTransition {
    #if os(macOS)
    // Exercise the same main-thread run loop as the AppKit app, including
    // when driving this executable under Thread Sanitizer.
    static func main() {
        var completed = false
        Task {
            await runChecks()
            completed = true
        }
        while !completed { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    }
    #else
    static func main() async { await runChecks() }
    #endif

    private static func checkTiming() {
        let now = ContinuousClock.now
        for milliseconds in [1500, 2000, 3000] {
            let after = Double(milliseconds) / 1000
            let voice = now - .milliseconds(milliseconds)
            precondition(!RecordingTiming.shouldStop(hasText: true, after: after, lastVoice: voice, now: now))
            let later = now + .milliseconds(1)
            precondition(RecordingTiming.shouldStop(hasText: true, after: after, lastVoice: voice, now: later))
            precondition(!RecordingTiming.shouldStop(hasText: false, after: after, lastVoice: voice, now: later))
        }

        func action(_ live: Bool, quiet: Int, unchanged: Int, age: Int) -> RecordingTiming.Action {
            RecordingTiming.action(
                hasLiveSegment: live, lastVoice: now - .milliseconds(quiet),
                lastChange: now - .milliseconds(unchanged), taskStart: now - .milliseconds(age), now: now
            )
        }
        precondition(action(true, quiet: 1600, unchanged: 2000, age: 5000) == .keepListening)
        precondition(action(true, quiet: 2000, unchanged: 1600, age: 5000) == .keepListening)
        precondition(action(true, quiet: 1601, unchanged: 1601, age: 5000) == .restart)
        precondition(action(false, quiet: 999, unchanged: 6001, age: 7000) == .restart)
        precondition(action(false, quiet: 1000, unchanged: 7000, age: 60000) == .keepListening)
        precondition(action(true, quiet: 800, unchanged: 10, age: 45001) == .keepListening)
        precondition(action(true, quiet: 801, unchanged: 10, age: 45001) == .rotate)
        precondition(action(true, quiet: 10, unchanged: 10, age: 55001) == .rotate)
    }

    private static func runChecks() async {
        checkTiming()
        let transition = RecordingTransition()
        var values: [String] = []
        func start(_ reply: Reply) {
            transition.perform(reply.read) { values.append($0) }
        }

        // Cancel before the actor starts work, then accept a new request.
        transition.perform({ () -> String in fatalError("Canceled work started") }) { values.append($0) }
        transition.cancel()
        precondition(!transition.isPending)
        let first = Reply()
        start(first)
        transition.perform({ () -> String in fatalError("Duplicate request ran") }) { values.append($0) }
        await first.send("denied")
        await waitUntil { !transition.isPending }
        precondition(values == ["denied"])

        for stale in ["late grant", "late denial", "old transcript"] {
            for staleFirst in [true, false] {
                let prior = Reply()
                let current = Reply()
                start(prior)
                await waitUntil { prior.isWaiting }
                transition.cancel()
                transition.cancel()
                start(current)
                await waitUntil { current.isWaiting }
                let expected = values + ["current"]
                if staleFirst {
                    await prior.send(stale)
                    precondition(transition.isPending)
                }
                await current.send("current")
                await waitUntil { !transition.isPending }
                if !staleFirst { await prior.send(stale) }
                precondition(values == expected)
            }
        }

        // A completion may immediately request the next operation.
        transition.perform({ "ready" }) { value in
            values.append(value)
            transition.perform({ "stopped" }) { values.append($0) }
        }
        await waitUntil { !transition.isPending }
        precondition(values.suffix(2) == ["ready", "stopped"])
        print("Recording transition checks passed")
    }
}
