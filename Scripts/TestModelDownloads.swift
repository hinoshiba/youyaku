import Foundation
import os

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

    private static func checkDiskBudget() {
        let gb: Int64 = 1_000_000_000
        func fits(_ free: Int64, _ active: ModelDownload...) -> Bool {
            ModelDiskBudget.canStart(free: free, required: gb, active: active)
        }
        let partial = ModelDownload(totalBytes: 2 * gb, receivedBytes: gb / 2)
        let unknown = ModelDownload(totalBytes: -1, receivedBytes: gb / 2)
        let checking = ModelDownload(totalBytes: 2 * gb, receivedBytes: 0, isVerifying: true)
        let huge = ModelDownload(totalBytes: .max, receivedBytes: 1)
        precondition(!fits(2 * gb - 1))
        precondition(fits(2 * gb, checking))
        precondition(!fits(4 * gb - 1, partial, unknown))
        precondition(fits(4 * gb, partial, checking, unknown))
        precondition(!fits(.max, huge, huge))
        precondition(!fits(.min, unknown))
        precondition(ModelDiskBudget.canContinue(free: gb, transfer: unknown))
        precondition(!ModelDiskBudget.canContinue(free: gb - 1, transfer: unknown))
        precondition(ModelDiskBudget.canContinue(free: 5 * gb / 2, transfer: partial))
        precondition(!ModelDiskBudget.canContinue(free: 5 * gb / 2 - 1, transfer: partial))
        precondition(!ModelDiskBudget.canContinue(free: .max, transfer: huge))

        var budget = ModelDiskBudget()
        precondition(budget.shouldCheck(at: 1))
        precondition(!budget.shouldCheck(at: 1))
        precondition(!budget.shouldCheck(at: 16_000_000))
        precondition(budget.shouldCheck(at: 16_000_001))
        precondition(!budget.shouldCheck(at: 2))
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

    private static func checkResponses() {
        let source = URL(string: "https://models.example/catalog")!
        func allows(_ destination: String) -> Bool {
            ModelDownloadResponse.allowsRedirect(from: source, to: URL(string: destination)!)
        }
        precondition(allows("https://cdn.example/artifact?version=2"))
        precondition(!allows("http://models.example/artifact"))
        precondition(!allows("file:///artifact"))
        precondition(!allows("https://name@cdn.example/artifact"))

        func complete(_ header: String?, payload: String? = nil, range: String? = nil,
                      expected: Int64 = 0) -> Bool {
            ModelDownloadResponse.isCompleteRange(
                header, payloadLength: payload, requestedRange: range,
                fileSize: 12, expectedBytes: expected
            )
        }
        precondition(complete("bytes 0-11/12", payload: "12"))
        precondition(complete("BYTES 4-11/12", payload: "8", range: "bytes=4-"))
        precondition(complete("bytes 4-11/*", range: "bytes=4-", expected: 12))
        precondition(!complete("bytes 4-11/12", payload: "12", range: "bytes=4-"))
        precondition(!complete("bytes 4-11/12", payload: "8", range: "bytes=5-"))
        precondition(!complete("bytes 4-11/12"))
        precondition(!complete(nil))
        for invalid in ["bytes 0-11/13", "bytes 0-10/12", "bytes 12-11/12", "bytes 0-11/*",
                        "bytes +0-11/12", "bytes 0-11/12,13", "items 0-11/12", "bytes */12",
                        "bytes 0-11/18446744073709551616", "bytes 0-18446744073709551615/12"] {
            precondition(!complete(invalid))
        }
    }

    private static func checkCatalog() throws {
        struct Entry: Decodable {
            let name: String
            let url: URL
            let bytes: Int64
            let sha256: String
        }
        let manifest = URL(fileURLWithPath: CommandLine.arguments[2])
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: manifest))
        let catalog = BuiltinCatalog.all
        precondition(!entries.isEmpty && entries.count == catalog.count)
        precondition(Set(entries.map(\.name)).count == entries.count)
        for entry in entries {
            let model = catalog.first { $0.fileName == entry.name }!
            precondition(model.url == entry.url && model.sizeBytes == entry.bytes)
            precondition(model.sha256 == entry.sha256 && model.sha256.utf8.count == 64)
            precondition(model.sha256.allSatisfy { "0123456789abcdef".contains($0) })
        }
    }

    @MainActor
    static func main() async throws {
        checkDiskBudget()
        checkProgress()
        checkResponses()
        try checkCatalog()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let endpoint = URL(string: CommandLine.arguments[1])!
        precondition(endpoint.host == "127.0.0.1")
        let session = ModelStore.makeSession()
        let config = session.configuration
        precondition(!config.httpShouldSetCookies && config.httpCookieStorage == nil)
        precondition(config.urlCredentialStorage == nil && config.urlCache == nil)
        defer { session.invalidateAndCancel() }
        struct Space {
            var free: Int64 = 1_999_999_999
            var afterAdmission: Int64?
        }
        let space = OSAllocatedUnfairLock(initialState: Space())
        let store = ModelStore(directory: root, session: session, availableSpace: { url in
            precondition(url.standardizedFileURL.path == root.standardizedFileURL.path)
            return space.withLock { sample in
                let free = sample.free
                if let next = sample.afterAdmission {
                    sample.free = next
                    sample.afterAdmission = nil
                }
                return free
            }
        })
        let name = "sample.gguf"
        let destination = root.appendingPathComponent(name)
        let partial = root.appendingPathComponent(".partials/" + name + ".resume")
        var installs = [String]()
        store.onInstalled = { installs.append($0) }

        func start(_ path: String, expected: Int64? = nil, digest: String? = nil) {
            store.download(from: endpoint.appendingPathComponent(path), fileName: name,
                           expectedBytes: expected, expectedSHA256: digest)
        }

        start("must-not-start")
        precondition(store.downloads.isEmpty && store.lastError != nil)
        space.withLock { $0.free = 2_400_000_000 }

        // Wait for real progress before cancelling. Keep the old delegate to replay delayed callbacks.
        start("first")
        precondition(store.lastError == nil)
        store.download(from: endpoint.appendingPathComponent("must-not-start"),
                       fileName: "parallel.gguf", expectedBytes: 1_200_000_000)
        precondition(store.downloads.count == 1 && store.downloads[name] != nil && store.lastError != nil)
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

        // Check the whole file, including bytes received before a resume.
        start("second", expected: 4_194_304,
              digest: "47870c2b370a28bbcb71632e789eeb7d0c7a511d119eb37237ac326139078faa")
        try await waitFor { store.downloads.isEmpty }
        let received = try Data(contentsOf: destination)
        precondition(received.count == 4_194_304 && received.last == 66)
        precondition(store.lastError == nil && installs == [name])
        precondition(!fm.fileExists(atPath: partial.path))

        for path in ["bad-format", "wrong-size", "missing", "prefix", "unknown-size",
                     "wrong-offset", "missing-range", "oversize"] {
            let expected: Int64? = path == "wrong-size" ? 123 : path == "oversize" ? 65_536 : nil
            start(path, expected: expected)
            try await waitFor { store.downloads.isEmpty }
            let current = try Data(contentsOf: destination)
            precondition(store.lastError != nil && installs == [name] && current == received)
            precondition(!fm.fileExists(atPath: partial.path))
        }

        // Drop below the reserve after admission. No Content-Length is available for this transfer.
        space.withLock { $0.afterAdmission = 999_999_999 }
        start("low-space")
        precondition(store.downloads[name] != nil)
        try await waitFor { store.downloads.isEmpty }
        let unchanged = try Data(contentsOf: destination)
        precondition(unchanged == received && installs == [name] && store.lastError != nil)
        precondition(!fm.fileExists(atPath: partial.path))
        space.withLock { $0.free = 2_400_000_000 }

        // Correct length and header, wrong contents. Keep the working model.
        start("replacement", expected: 16_384, digest: String(repeating: "0", count: 64))
        try await waitFor { store.downloads.isEmpty }
        let preserved = try Data(contentsOf: destination)
        precondition(store.lastError != nil && installs == [name] && preserved == received)

        // A redirect to a complete range is a valid custom model download.
        start("redirect")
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
