import Foundation

// Exercise the production URLSession delegate with a private loopback server and a temporary model directory.
@main
enum TestModelDownloads {
    @MainActor
    private static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.timedOut)
    }

    private static func checkProgress() {
        var gate = ModelProgressGate()
        func accept(_ bytes: Int64, _ total: Int64) -> Bool {
            gate.shouldPublish(ModelDownload(totalBytes: total, receivedBytes: bytes))
        }
        precondition(!accept(15_999_999, -1))
        precondition(accept(16_000_000, -1))
        precondition(!accept(16_400_000, -1))
        precondition(accept(20_000_000, 100_000_000))
        precondition(!accept(19_000_000, 100_000_000))
        precondition(!accept(20_499_999, 100_000_000))
        precondition(accept(21_000_000, 100_000_000))
        precondition(accept(99_999_999, 100_000_000))
        precondition(accept(100_000_000, 100_000_000))
        precondition(!accept(100_000_000, 100_000_000))
    }

    @MainActor
    static func main() async throws {
        checkProgress()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let endpoint = URL(string: CommandLine.arguments[1])!
        precondition(endpoint.host == "127.0.0.1")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let store = ModelStore(directory: root, session: session)
        let name = "sample.gguf"
        let destination = root.appendingPathComponent(name)
        let partial = root.appendingPathComponent(".partials/" + name + ".resume")
        var installs = [String]()
        store.onInstalled = { installs.append($0) }

        func start(_ path: String, expected: Int64? = nil) {
            store.download(from: endpoint.appendingPathComponent(path), fileName: name, expectedBytes: expected)
        }

        // Wait for real progress before cancelling. Keep the old delegate to replay delayed callbacks.
        start("first")
        try await waitFor { (store.downloads[name]?.receivedBytes ?? 0) > 65_536 }
        let tasks = await session.allTasks
        let old = tasks.first as! URLSessionDownloadTask
        let delegate = old.delegate as! URLSessionDownloadDelegate
        store.cancel(name)
        try await waitFor { fm.fileExists(atPath: partial.path) }
        let attributes = try fm.attributesOfItem(atPath: partial.path)
        precondition(attributes[.posixPermissions] as? Int == 0o600)

        start("second")
        let staged = root.appendingPathComponent("late")
        try Data("GGUFlate".utf8).write(to: staged)
        delegate.urlSession?(session, downloadTask: old, didWriteData: 1,
                             totalBytesWritten: 100_000_000, totalBytesExpectedToWrite: 100_000_000)
        delegate.urlSession(session, downloadTask: old, didFinishDownloadingTo: staged)
        delegate.urlSession?(session, task: old, didCompleteWithError: URLError(.networkConnectionLost))
        try await waitFor { (store.downloads[name]?.receivedBytes ?? 0) > 65_536 }
        precondition(store.downloads[name]!.receivedBytes < 100_000_000)
        precondition(store.lastError == nil && installs.isEmpty && !fm.fileExists(atPath: destination.path))
        store.cancel(name)
        try await waitFor { fm.fileExists(atPath: partial.path) }

        start("second", expected: 4_194_304)
        try await waitFor { store.downloads.isEmpty }
        let received = try Data(contentsOf: destination)
        precondition(received.count == 4_194_304 && received.last == 66)
        precondition(store.lastError == nil && installs == [name])
        precondition(!fm.fileExists(atPath: partial.path))

        for path in ["bad-format", "wrong-size", "missing"] {
            start(path, expected: path == "wrong-size" ? 123 : nil)
            try await waitFor { store.downloads.isEmpty }
            let current = try Data(contentsOf: destination)
            precondition(store.lastError != nil && installs == [name] && current == received)
        }

        start("replacement")
        try await waitFor { store.downloads.isEmpty }
        let replacement = try Data(contentsOf: destination)
        precondition(replacement.last == 65 && store.lastError == nil && installs == [name, name])
        let oldModel = store.installed.first!
        start("first")
        try await waitFor { (store.downloads[name]?.receivedBytes ?? 0) > 65_536 }
        store.delete(oldModel)
        precondition(store.installed.isEmpty && store.downloads.isEmpty)

        // A directory in the way must survive a failed replacement.
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let marker = destination.appendingPathComponent("marker")
        try Data().write(to: marker)
        store.refresh()
        precondition(store.installed.isEmpty)
        store.delete(oldModel)
        precondition(fm.fileExists(atPath: marker.path))
        start("replacement")
        try await waitFor { store.downloads.isEmpty }
        precondition(store.lastError != nil && installs.count == 2 && fm.fileExists(atPath: marker.path))
        print("Download lifecycle, resume, validation, progress and replacement passed")
    }
}
