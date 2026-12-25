import CryptoKit
import Darwin
import Foundation
import os
#if os(macOS)
import AppKit
#endif

struct LocalModel: Identifiable, Hashable {
    var fileName: String
    var size: Int64
    var fileURL: URL

    var id: String { fileName }

    var displayName: String {
        fileName.hasSuffix(".gguf") ? String(fileName.dropLast(5)) : fileName
    }
}

struct ModelDownload {
    var totalBytes: Int64
    var receivedBytes: Int64
    var isVerifying = false

    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return Double(receivedBytes) / Double(totalBytes)
    }
}

// 転送中に書き込んだ分は空き容量に既に反映される。未受信の分だけ見込む。
struct ModelDiskBudget {
    static let headroom: Int64 = 1_000_000_000
    static let minimumDownload: Int64 = 1_000_000_000

    static func availableSpace(at directory: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attrs?[.systemFreeSize] as? Int64) ?? 0
    }

    static func canStart(free: Int64, required: Int64, active: some Sequence<ModelDownload>) -> Bool {
        guard required >= 0, free >= headroom, free - headroom >= required else { return false }
        var remaining = free - headroom - required
        for transfer in active where !transfer.isVerifying {
            let total = transfer.totalBytes > 0 ? transfer.totalBytes : minimumDownload
            let pending = max(0, total - max(0, transfer.receivedBytes))
            guard remaining >= pending else { return false }
            remaining -= pending
        }
        return true
    }

    // 長さが分からない転送も、最初と約16 MBごとに空きを確認する。
    private var lastCheck: Int64?

    mutating func shouldCheck(at written: Int64) -> Bool {
        guard written >= 0 else { return false }
        if let lastCheck, written - lastCheck < 16_000_000 { return false }
        lastCheck = written
        return true
    }

    static func canContinue(free: Int64, transfer: ModelDownload) -> Bool {
        let pending = max(0, transfer.totalBytes) - max(0, transfer.receivedBytes)
        return free >= headroom && free - headroom >= max(0, pending)
    }
}

// GGUF モデルを Hugging Face 等から直接ダウンロード・管理する
@MainActor
final class ModelStore: ObservableObject {
    @Published private(set) var installed: [LocalModel] = []
    @Published private(set) var downloads: [String: ModelDownload] = [:]
    @Published var lastError: String?

    /// カタログDL完了時などに呼ばれる(未選択ならそのモデルを既定にする用途)
    var onInstalled: ((String) -> Void)?

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var verifications: [String: Task<Bool, Error>] = [:]
    private var pendingCancellations: [String: Int] = [:]
    private let directory: URL
    private let availableSpace: @Sendable (URL) -> Int64

    private var partialsDirectory: URL {
        directory.appendingPathComponent(".partials", isDirectory: true)
    }

    private let session: URLSession

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: config)
    }

    init(directory: URL = SettingsStore.directory.appendingPathComponent("Models", isDirectory: true),
         session: URLSession? = nil,
         availableSpace: @escaping @Sendable (URL) -> Int64 = { ModelDiskBudget.availableSpace(at: $0) }) {
        self.availableSpace = availableSpace
        self.directory = directory
        self.session = session ?? Self.makeSession()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // モデルは再ダウンロードできるためバックアップの対象外にする。
        Self.excludeFromBackup(directory)
        #if os(macOS)
        // 旧バージョンから引き継いだ一時ファイルもディレクトリ単位で保護する。
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: partialsDirectory.path)
        #endif
        refresh()
    }

    func refresh() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]
        )) ?? []
        installed = files
            .filter { $0.pathExtension.lowercased() == "gguf" }
            .compactMap { url in
                let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                guard info?.isDirectory != true else { return nil }
                return LocalModel(fileName: url.lastPathComponent, size: Int64(info?.fileSize ?? 0), fileURL: url)
            }
            .sorted { $0.fileName < $1.fileName }
    }

    var freeDiskSpace: Int64 {
        availableSpace(directory)
    }

    // MARK: - ダウンロード

    /// 保存に使ってよいファイル名だけを通す(パス区切りや相対参照で
    /// Models/ の外へ書き出されるのを防ぐ)。不正なら nil
    nonisolated static func sanitizedFileName(_ raw: String) -> String? {
        let name = (raw.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
        guard !name.isEmpty,
              !name.hasPrefix("."),
              !name.contains("/"), !name.contains("\\"), !name.contains("\0")
        else { return nil }
        return name
    }

    func download(_ model: BuiltinModel) {
        download(from: model.url, fileName: model.fileName,
                 expectedBytes: model.sizeBytes, expectedSHA256: model.sha256)
    }

    func download(from url: URL, fileName rawFileName: String,
                  expectedBytes: Int64? = nil, expectedSHA256: String? = nil) {
        guard let fileName = Self.sanitizedFileName(rawFileName) else {
            lastError = tr("ファイル名に使用できない文字が含まれています", "The file name contains characters that cannot be used")
            return
        }
        guard tasks[fileName] == nil else { return }
        guard fileName.lowercased().hasSuffix(".gguf") else {
            lastError = tr("GGUF ファイル(.gguf)の URL を指定してください", "Please provide a URL to a GGUF (.gguf) file")
            return
        }
        // サイズ不明(任意URL)の場合も最低 2GB の余裕を要求する
        let required = max(expectedBytes ?? 0, ModelDiskBudget.minimumDownload)
        if !ModelDiskBudget.canStart(free: freeDiskSpace, required: required, active: downloads.values) {
            lastError = tr("ディスクの空き容量が不足しています(必要: 約 \(Format.bytes(required)) + 余裕)", "Not enough free disk space (about \(Format.bytes(required)) needed, plus headroom)")
            return
        }

        lastError = nil
        downloads[fileName] = ModelDownload(totalBytes: expectedBytes ?? 0, receivedBytes: 0)
        pendingCancellations[fileName] = nil
        let task = makeTask(url: url, fileName: fileName)
        // 再開時もタスクごとに保存先と予定サイズを固定する。
        task.delegate = ModelTransfer(destination: directory.appendingPathComponent(fileName),
                                      expectedBytes: expectedBytes ?? 0,
                                      availableSpace: availableSpace) { [weak self] task, event in
            await self?.receive(event, from: task, fileName: fileName, expectedSHA256: expectedSHA256)
        }
        tasks[fileName] = task
        task.resume()
    }

    private func makeTask(url: URL, fileName: String) -> URLSessionDownloadTask {
        // 同じファイル名でも別の配布元やリビジョンを指定できる。
        // 既存の再開ファイルも URLSession が復元したリクエストを照合して使う。
        if let data = takeResumeData(for: fileName) {
            let candidate = session.downloadTask(withResumeData: data)
            if candidate.originalRequest?.url?.absoluteString == url.absoluteString,
               candidate.currentRequest?.url.map({ current in
                   current == url || ModelDownloadResponse.allowsRedirect(from: url, to: current)
               }) ?? true {
                return candidate
            }
            candidate.cancel()
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return session.downloadTask(with: request)
    }

    func cancel(_ fileName: String) {
        guard let task = tasks.removeValue(forKey: fileName) else { return }
        downloads[fileName] = nil
        if let check = verifications.removeValue(forKey: fileName) {
            // 転送は完了済み。検証中のファイルは再開情報に残さない。
            check.cancel()
            return
        }
        let id = task.taskIdentifier
        pendingCancellations[fileName] = id
        task.cancel { [weak self] data in
            Task { @MainActor in
                // 再ダウンロードが既に終了した場合も、古い再開情報を戻さない。
                guard let self, self.pendingCancellations[fileName] == id else { return }
                self.pendingCancellations[fileName] = nil
                if let data { self.storeResumeData(data, for: fileName) }
            }
        }
    }

    func delete(_ model: LocalModel) {
        // モデルを入れ替え中でも、削除後に古いコールバックで復活させない。
        cancel(model.fileName)
        // ディレクトリに置き換わっていても再帰削除しない。
        if unlink(model.fileURL.path) != 0 && errno != ENOENT {
            lastError = tr("モデルを削除できませんでした", "Could not delete the model")
        }
        pendingCancellations[model.fileName] = nil
        removeResumeData(for: model.fileName)
        refresh()
    }

    var canRevealInFinder: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    func revealInFinder() {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
        #endif
    }

    // MARK: - 完了処理(デリゲートから)

    private func receive(_ event: ModelTransfer.Event, from task: URLSessionTask,
                         fileName: String, expectedSHA256: String?) async {
        // ファイル名が再利用されても、前のタスクは新しい状態やモデルを書き換えない。
        guard tasks[fileName] === task, verifications[fileName] == nil else { return }
        switch event {
        case let .progress(value):
            if value.receivedBytes >= (downloads[fileName]?.receivedBytes ?? 0) {
                downloads[fileName] = value
            }
        case .complete(var outcome):
            if case let .ready(staged) = outcome, let expectedSHA256 {
                let check = Task.detached(priority: .utility) {
                    try ModelTransfer.matchesSHA256(of: staged, expected: expectedSHA256)
                }
                verifications[fileName] = check
                downloads[fileName]?.isVerifying = true
                let result = await check.result
                // 検証中にキャンセル、削除、同名ファイルの再取得ができる。
                guard tasks[fileName] === task else { return }
                verifications[fileName] = nil
                switch result {
                case .success(true): break
                case .success(false): outcome = .wrongDigest
                case let .failure(error): outcome = .saveFailed(error)
                }
            }
            tasks[fileName] = nil
            downloads[fileName] = nil
            finish(outcome, fileName: fileName)
        }
    }

    private func finish(_ outcome: ModelTransfer.Outcome, fileName: String) {
        switch outcome {
        case let .ready(staged):
            do {
                // 同じボリューム内の rename で切り替え、失敗時は元のモデルを残す。
                let dest = directory.appendingPathComponent(fileName)
                guard rename(staged.path, dest.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                Self.excludeFromBackup(dest)
                removeResumeData(for: fileName)
                refresh()
                onInstalled?(fileName)
            } catch {
                lastError = Self.saveError(error)
            }
        case let .failed(error):
            var suffix = ""
            if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
               storeResumeData(data, for: fileName) {
                suffix = tr(" もう一度ダウンロードすると途中から再開します。", " Download again to resume from where it left off.")
            }
            lastError = tr("ダウンロードに失敗しました: \(error.localizedDescription)", "Download failed: \(error.localizedDescription)") + suffix
        case let .invalidStatus(status):
            lastError = Self.httpErrorMessage(status)
        case let .wrongSize(expected, actual):
            let identicalLabel = Format.bytes(expected) == Format.bytes(actual)
            let expectedLabel = identicalLabel ? "\(expected) B" : Format.bytes(expected)
            let actualLabel = identicalLabel ? "\(actual) B" : Format.bytes(actual)
            lastError = tr(
                "ダウンロードしたファイルのサイズが想定と一致しません(想定 \(expectedLabel) / 実際 \(actualLabel))。配布元でファイルが変更された可能性があります。",
                "The downloaded file size does not match the expected size (expected \(expectedLabel), got \(actualLabel)). The file may have changed at the source."
            )
        case .insufficientSpace:
            lastError = tr(
                "ダウンロード中に空き容量が不足しました。容量を確保してからやり直してください。既存のモデルは変更していません。",
                "Not enough disk space to finish the download. Free up space and try again. Existing models were left unchanged."
            )
        case .incomplete:
            lastError = tr(
                "モデル全体の受信を確認できませんでした。既存のモデルは変更していません。",
                "Could not confirm a complete download. Existing models were left unchanged."
            )
        case .wrongDigest:
            lastError = tr(
                "モデルの検証に失敗しました。ダウンロードしたファイルは保存されませんでした。もう一度お試しください。",
                "Model verification failed. The downloaded file was not installed. Please try again."
            )
        case .invalidFormat:
            lastError = tr("ダウンロードしたファイルが GGUF 形式ではありません(URL を確認してください)", "The downloaded file is not in GGUF format (please check the URL)")
        case let .saveFailed(error):
            lastError = Self.saveError(error)
        }
    }

    private static func saveError(_ error: Error) -> String {
        tr("ファイルの保存に失敗しました: \(error.localizedDescription)", "Failed to save the file: \(error.localizedDescription)")
    }

    // MARK: - ユーティリティ

    private nonisolated static var userAgent: String {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
        #if os(iOS)
        return "Youyaku/\(version) (iOS)"
        #else
        return "Youyaku/\(version) (macOS)"
        #endif
    }

    private nonisolated static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: - 再開情報(resumeData)の保存

    private func resumeDataURL(for fileName: String) -> URL {
        partialsDirectory.appendingPathComponent(fileName + ".resume")
    }

    @discardableResult
    private func storeResumeData(_ data: Data, for fileName: String) -> Bool {
        let url = resumeDataURL(for: fileName)
        do {
            // 再開情報にリクエストの URL などが含まれるため設定ファイル同様に保護する。
            try FileManager.default.createDirectory(at: partialsDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: SettingsStore.writeOptions)
            SettingsStore.restrictPermissions(url)
            Self.excludeFromBackup(partialsDirectory)
            return true
        } catch {
            return false
        }
    }

    private func takeResumeData(for fileName: String) -> Data? {
        let url = resumeDataURL(for: fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return data
    }

    private func removeResumeData(for fileName: String) {
        try? FileManager.default.removeItem(at: resumeDataURL(for: fileName))
    }

    private static func httpErrorMessage(_ status: Int) -> String {
        switch status {
        case 401, 403:
            return tr("配布元がダウンロードを制限しています (HTTP \(status))。モデルの配布条件が変更された可能性があります。アプリの更新や配布元の情報を確認してください。",
                      "The source has restricted this download (HTTP \(status)). The model's distribution terms may have changed. Check for app updates or the source page.")
        case 404:
            return tr("配布元にファイルが見つかりません (HTTP 404)。ファイルが移動または削除された可能性があります。",
                      "The file was not found at the source (HTTP 404). It may have been moved or deleted.")
        case 429:
            return tr("配布元へのアクセスが混み合っています (HTTP 429)。しばらく時間をおいてから再試行してください。",
                      "The source is rate-limiting downloads (HTTP 429). Please wait a while and try again.")
        case 500...599:
            return tr("配布元サーバーでエラーが発生しました (HTTP \(status))。しばらくしてから再試行してください。",
                      "The source server returned an error (HTTP \(status)). Please try again later.")
        default:
            return tr("サーバーがエラーを返しました (HTTP \(status))", "The server returned an error (HTTP \(status))")
        }
    }
}

// 大きなモデルでも必要な進捗だけを MainActor に送る。タスクごとに独立した状態を持つ。
struct ModelProgressGate {
    private var last = ModelDownload(totalBytes: 0, receivedBytes: 0)

    mutating func shouldPublish(_ next: ModelDownload) -> Bool {
        guard next.receivedBytes > last.receivedBytes else { return false }
        if let fraction = next.fraction {
            if fraction < 1, fraction - (last.fraction ?? 0) < 0.005 { return false }
        } else if next.receivedBytes - last.receivedBytes < 16_000_000 {
            return false
        }
        last = next
        return true
    }
}

enum ModelDownloadResponse {
    // 配布元から CDN への HTTPS リダイレクトは維持する。
    static func allowsRedirect(from origin: URL, to destination: URL) -> Bool {
        guard let host = destination.host, !host.isEmpty,
              destination.user == nil, destination.password == nil else { return false }
        if destination.scheme?.lowercased() == "https" { return true }
        return origin.scheme?.lowercased() == "http" && destination.scheme?.lowercased() == "http"
            && origin.host?.lowercased() == host.lowercased() && origin.port == destination.port
    }

    // 再開時の Content-Length は残りのバイト数。Content-Range の終端と
    // URLSession が結合したファイルの長さで、全体を取得できたことを確認する。
    static func isCompleteRange(
        _ header: String?, payloadLength: String?, requestedRange: String?,
        fileSize: UInt64, expectedBytes: Int64
    ) -> Bool {
        guard let header else { return false }
        let fields = header.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return false }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        func decimal(_ text: Substring) -> UInt64? {
            guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return UInt64(text)
        }
        guard bounds.count == 2, let start = decimal(bounds[0]), let end = decimal(bounds[1]),
              start <= end, fileSize > 0, end == fileSize - 1 else { return false }
        if let payloadLength, decimal(payloadLength[...]) != fileSize - start { return false }
        if let requestedRange {
            guard requestedRange.lowercased() == "bytes=\(start)-" else { return false }
        } else if start > 0 && payloadLength == nil {
            return false
        }
        if parts[1] == "*" { return expectedBytes > 0 && fileSize == expectedBytes }
        return decimal(parts[1]) == fileSize
    }
}

private final class ModelTransfer: NSObject, URLSessionDownloadDelegate {
    enum Event: Sendable {
        case progress(ModelDownload)
        case complete(Outcome)
    }

    enum Outcome: Sendable {
        case failed(Error)
        case invalidStatus(Int)
        case wrongSize(Int64, Int64)
        case insufficientSpace
        case wrongDigest
        case incomplete
        case invalidFormat
        case saveFailed(Error)
        case ready(URL)
    }

    private let destination: URL
    private let expectedBytes: Int64
    private struct State {
        var progress = ModelProgressGate()
        var budget = ModelDiskBudget()
        var stopped: Outcome?
    }

    private let availableSpace: @Sendable (URL) -> Int64
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let receive: @MainActor @Sendable (URLSessionTask, Event) async -> Void

    init(destination: URL, expectedBytes: Int64, availableSpace: @escaping @Sendable (URL) -> Int64,
         receive: @escaping @MainActor @Sendable (URLSessionTask, Event) async -> Void) {
        self.destination = destination
        self.availableSpace = availableSpace
        self.expectedBytes = expectedBytes
        self.receive = receive
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin = response.url, let next = request.url,
              ModelDownloadResponse.allowsRedirect(from: origin, to: next) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        // カタログ記載のサイズは、再開時や Content-Length のない応答でも保持する。
        let total = expectedBytes > 0 ? expectedBytes : totalBytesExpectedToWrite
        let value = ModelDownload(totalBytes: total, receivedBytes: totalBytesWritten)
        enum Action { case skip, publish, stop }
        let action = state.withLock { state -> Action in
            guard state.stopped == nil else { return .skip }
            if expectedBytes > 0, totalBytesWritten > expectedBytes {
                state.stopped = .wrongSize(expectedBytes, totalBytesWritten)
                return .stop
            }
            if state.budget.shouldCheck(at: totalBytesWritten),
               !ModelDiskBudget.canContinue(free: availableSpace(destination.deletingLastPathComponent()),
                                            transfer: value) {
                state.stopped = .insufficientSpace
                return .stop
            }
            return state.progress.shouldPublish(value) ? .publish : .skip
        }
        switch action {
        case .skip: break
        case .stop: downloadTask.cancel()
        case .publish:
            Task { @MainActor [receive] in await receive(downloadTask, .progress(value)) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let outcome = state.withLock { $0.stopped } ?? .failed(error)
        Task { @MainActor [receive] in await receive(task, .complete(outcome)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // 最後の書き込みで停止しても、完了通知からファイルを差し替えない。
        let event = state.withLock { $0.stopped } ?? validateAndStage(
            location, response: downloadTask.response as? HTTPURLResponse,
            requestedRange: downloadTask.currentRequest?.value(forHTTPHeaderField: "Range")
        )
        Task { @MainActor [receive] in
            await receive(downloadTask, .complete(event))
            // キャンセル済みのタスクや保存失敗時の一時ファイルも回収する。
            if case let .ready(file) = event {
                try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            }
        }
    }

    // 数 GB のモデルを一括で読み込まず、メインスレッドや別の転送も止めない。
    static func matchesSHA256(of file: URL, expected: String) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let block = try autoreleasepool(invoking: { try handle.read(upToCount: 1_048_576) }),
                  !block.isEmpty else { break }
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }

    private func validateAndStage(
        _ location: URL, response: HTTPURLResponse?, requestedRange: String?
    ) -> Outcome {
        let status = response?.statusCode ?? 0
        guard status == 200 || status == 206 else { return .invalidStatus(status) }
        // 最後の確認後の短い転送でも、空きが足りなければ保存前に止める。
        guard availableSpace(destination.deletingLastPathComponent()) >= ModelDiskBudget.headroom else {
            return .insufficientSpace
        }
        let fm = FileManager.default
        do {
            let handle = try FileHandle(forReadingFrom: location)
            defer { try? handle.close() }
            if expectedBytes > 0 || status == 206 {
                let size = try handle.seekToEnd()
                if expectedBytes > 0, size != expectedBytes {
                    return .wrongSize(expectedBytes, Int64(clamping: size))
                }
                if status == 206, !ModelDownloadResponse.isCompleteRange(
                    response?.value(forHTTPHeaderField: "Content-Range"),
                    payloadLength: response?.value(forHTTPHeaderField: "Content-Length"),
                    requestedRange: requestedRange, fileSize: size, expectedBytes: expectedBytes
                ) {
                    return .incomplete
                }
                try handle.seek(toOffset: 0)
            }
            guard try handle.read(upToCount: 4) == Data("GGUF".utf8) else { return .invalidFormat }

            // URLSession の一時ファイルはコールバック中のみ有効。保存先と同じ
            // ボリュームに退避し、最終的な差し替えは現行タスクを確認してから行う。
            let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: destination, create: true)
            do {
                let staged = scratch.appendingPathComponent("model")
                try fm.moveItem(at: location, to: staged)
                return .ready(staged)
            } catch {
                try? fm.removeItem(at: scratch)
                throw error
            }
        } catch {
            return .saveFailed(error)
        }
    }
}
