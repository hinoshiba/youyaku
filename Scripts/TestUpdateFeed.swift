import Foundation
import Sparkle

// Test only. Probe an isolated fixture bundle without downloading or installing the update.
@MainActor
private final class FeedProbe: NSObject, SPUUpdaterDelegate {
    var found: SUAppcastItem?
    var finished = false
    var failure: Error?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found = item
        finished = true
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        finished = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        // Sparkle also reports "up to date" after updaterDidNotFindUpdate.
        if !finished { failure = error }
        finished = true
    }
}

@main struct TestUpdateFeed {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        let host = Bundle(path: args[1])!
        let identifier = host.bundleIdentifier!
        precondition(identifier.hasPrefix("test.youyaku.feed."))
        precondition((host.infoDictionary?["SUFeedURL"] as? String)?.hasPrefix("http://127.0.0.1:") == true)
        defer { UserDefaults.standard.removePersistentDomain(forName: identifier) }

        let probe = FeedProbe()
        let driver = SPUStandardUserDriver(hostBundle: host, delegate: nil)
        let updater = SPUUpdater(hostBundle: host, applicationBundle: host, userDriver: driver, delegate: probe)
        try updater.start()
        updater.checkForUpdateInformation()
        let deadline = Date(timeIntervalSinceNow: 15)
        while !probe.finished && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        withExtendedLifetime(updater) {}
        if let failure = probe.failure { throw failure }
        precondition(probe.finished, "Sparkle probe timed out")
        if args[2] == "current" {
            precondition(probe.found == nil, "Offered a duplicate update")
        } else {
            guard let item = probe.found else { fatalError("Expected an available update") }
            precondition(item.versionString == args[2] && item.displayVersionString == args[3])
            precondition(item.fileURL?.absoluteString == args[4] && String(item.contentLength) == args[5])
        }
    }
}
