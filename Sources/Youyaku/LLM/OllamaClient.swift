import Foundation
import AppKit
import Combine
import os

// The host may be local or a server the user configured explicitly. API
// requests, including a transcript or a model deletion, stay on that origin.
struct OllamaOrigin: Equatable {
    private let scheme: String
    private let host: String
    private let port: Int

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }
}

private final class OllamaTransport: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: OllamaTransport(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let original = task.originalRequest, let source = original.url,
              let origin = OllamaOrigin(source), let target = request.url,
              OllamaOrigin(target) == origin,
              request.httpMethod == original.httpMethod,
              target.user == source.user, target.password == source.password else { return nil }
        return request
    }

    // Deletion is acknowledged by the HTTP status. No response entity is
    // needed, and buffering a proxy's error page cannot help the caller.
    static func confirmDeletion(for request: URLRequest) async throws {
        let (bytes, response) = try await session.bytes(for: request)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    // Each read owns one task and publishes only a complete, bounded body.
    // Redirect decisions still belong to the shared session delegate.
    final class MetadataRequest: NSObject, URLSessionDataDelegate {
        private let limit: Int
        private let pipe = AsyncThrowingStream<Data, Error>.makeStream()
        private let body = OSAllocatedUnfairLock(initialState: Data())
        @MainActor private weak var task: URLSessionDataTask?

        init(limit: Int) { self.limit = limit }

        @MainActor func cancel() { task?.cancel() }

        @MainActor func data(for request: URLRequest) async throws -> Data {
            try Task.checkCancellation()
            let task = session.dataTask(with: request)
            self.task = task
            task.delegate = self
            task.resume()
            defer { task.cancel() }
            for try await data in pipe.stream {
                try Task.checkCancellation()
                return data
            }
            throw CancellationError()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                pipe.continuation.finish(throwing: URLError(.badServerResponse))
                return .cancel
            }
            guard response.expectedContentLength <= limit else {
                pipe.continuation.finish(throwing: URLError(.dataLengthExceedsMaximum))
                return .cancel
            }
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            // Content-Length may be absent or describe compressed bytes.
            let appended = body.withLock { buffer in
                guard data.count <= limit - buffer.count else { return false }
                buffer.append(data)
                return true
            }
            if !appended {
                pipe.continuation.finish(throwing: URLError(.dataLengthExceedsMaximum))
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                pipe.continuation.finish(throwing: error)
            } else {
                pipe.continuation.yield(body.withLock { $0 })
                pipe.continuation.finish()
            }
        }
    }
}

struct InstalledModel: Identifiable, Hashable {
    // The opaque generation identifies the server that supplied this row.
    // Avoid carrying an endpoint or its credentials into the view.
    fileprivate let hostGeneration: UUID
    var name: String
    var size: Int64
    var parameterSize: String?
    var quantization: String?

    var id: String { name }
}

struct PullProgress: Equatable {
    var status: String = tr("接続中…", "Connecting…")
    var total: Int64?
    var completed: Int64?

    var fraction: Double? {
        guard let total, let completed, total > 0, (0...total).contains(completed) else { return nil }
        return Double(completed) / Double(total)
    }
}

@MainActor
final class OllamaClient: ObservableObject {
    enum Status: Equatable {
        case unknown
        case notInstalled
        case installedNotRunning
        case running(version: String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    @Published private(set) var status: Status = .unknown
    @Published private(set) var installed: [InstalledModel] = []
    @Published private(set) var pulls: [String: PullProgress] = [:]
    @Published private(set) var lastError: String?

    private let settings: SettingsStore
    private var hostObservation: AnyCancellable?
    private var hostGeneration = UUID()
    private var versionRequest: OllamaTransport.MetadataRequest? {
        willSet { versionRequest?.cancel() }
    }
    private var listRequest: OllamaTransport.MetadataRequest? {
        willSet { listRequest?.cancel() }
    }
    private var pullTasks: [String: Task<Void, Never>] = [:]
    // キャンセル直後に同名モデルを再ダウンロードした際、旧タスクの後始末が
    // 新タスクの進捗・追跡を消してしまわないよう、世代トークンで区別する
    private var pullGenerations: [String: UUID] = [:]

    init(settings: SettingsStore) {
        self.settings = settings
        // @Published supplies the incoming value before SettingsStore installs it.
        // Never start requests from this observer while the user is editing the field.
        hostObservation = settings.$value
            .map { Self.host(in: $0) }
            .removeDuplicates { $0.utf8.elementsEqual($1.utf8) }
            .dropFirst()
            .sink { [weak self] _ in self?.invalidateHost() }
    }

    private static func host(in settings: AppSettings) -> String {
        settings.ollamaHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func invalidateHost() {
        hostGeneration = UUID()
        versionRequest = nil
        listRequest = nil
        for task in pullTasks.values { task.cancel() }
        pullTasks.removeAll()
        pullGenerations.removeAll()
        if !pulls.isEmpty { pulls = [:] }
        if !installed.isEmpty { installed = [] }
        if status != .unknown { status = .unknown }
        if lastError != nil { lastError = nil }
    }

    private func endpoint(_ action: String) throws -> URL {
        let configured = Self.host(in: settings.value)
        guard let url = URL(string: configured), OllamaOrigin(url) != nil else {
            throw YouyakuError(tr("Ollama ホストの URL を確認してください", "Check the Ollama host URL"))
        }
        return url.appendingPathComponent("api").appendingPathComponent(action)
    }

    // MARK: - 状態検出

    func refresh() async {
        guard !Task.isCancelled else { return }
        let request = OllamaTransport.MetadataRequest(limit: 64 * 1024)
        versionRequest = request
        defer { if versionRequest === request { versionRequest = nil } }
        do {
            var req = URLRequest(url: try endpoint("version"))
            req.timeoutInterval = 3
            let data = try await request.data(for: req)
            guard versionRequest === request, !Task.isCancelled else { return }
            let version = (try? JSONDecoder().decode(VersionResponse.self, from: data))?.version ?? "?"
            let running = Status.running(version: version)
            if status != running { status = running }
            if lastError != nil { lastError = nil }
            await refreshModels()
        } catch {
            guard versionRequest === request, !Task.isCancelled else { return }
            listRequest = nil
            if !installed.isEmpty { installed = [] }
            let unavailable: Status = Self.findInstallation() != nil ? .installedNotRunning : .notInstalled
            if status != unavailable { status = unavailable }
        }
    }

    // Decode and sort large model libraries away from the UI. Check request
    // ownership again on the main actor before publishing the result.
    private nonisolated static func decodeModels(_ data: Data, generation: UUID) async throws -> [InstalledModel] {
        try Task.checkCancellation()
        let tags = try JSONDecoder().decode(TagsResponse.self, from: data)
        return tags.models.map {
            InstalledModel(
                hostGeneration: generation,
                name: $0.name,
                size: $0.size,
                parameterSize: $0.details?.parameter_size,
                quantization: $0.details?.quantization_level
            )
        }
        .sorted { $0.name < $1.name }
    }

    func refreshModels() async {
        guard !Task.isCancelled else { return }
        let request = OllamaTransport.MetadataRequest(limit: 16 * 1024 * 1024)
        listRequest = request
        defer { if listRequest === request { listRequest = nil } }
        do {
            var req = URLRequest(url: try endpoint("tags"))
            req.timeoutInterval = 5
            let data = try await request.data(for: req)
            guard listRequest === request else { return }
            let models = try await Self.decodeModels(data, generation: hostGeneration)
            guard listRequest === request, !Task.isCancelled else { return }
            if installed != models { installed = models }
        } catch {
            guard listRequest === request, !Task.isCancelled else { return }
            // A list refresh may follow a successful pull. Retire stale rows
            // without overwriting the result of the operation that triggered it.
            if !installed.isEmpty { installed = [] }
        }
    }

    enum Installation {
        case app(URL)
        case binary(String)
    }

    nonisolated static func findInstallation() -> Installation? {
        let appURL = URL(fileURLWithPath: "/Applications/Ollama.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            return .app(appURL)
        }
        for path in ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/usr/bin/ollama"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return .binary(path)
            }
        }
        return nil
    }

    /// Ollama サーバーの起動を試み、起動を待つ
    func startServer() async -> Bool {
        guard !Task.isCancelled, let installation = Self.findInstallation() else { return false }
        let startingHost = hostGeneration
        switch installation {
        case .app(let url):
            NSWorkspace.shared.open(url)
        case .binary(let path):
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", "nohup \(path) serve >/dev/null 2>&1 &"]
            try? process.run()
        }
        // 最大 15 秒ポーリング
        for _ in 0..<30 {
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return false }
            guard startingHost == hostGeneration else { return false }
            await refresh()
            guard startingHost == hostGeneration, !Task.isCancelled else { return false }
            if status.isRunning { return true }
        }
        return status.isRunning
    }

    // MARK: - モデル管理

    var isPulling: Bool { !pulls.isEmpty }

    func pull(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, pullTasks[name] == nil else { return }
        pulls[name] = PullProgress()
        let generation = UUID()
        pullGenerations[name] = generation

        let url = Result { try endpoint("pull") }
        pullTasks[name] = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                var req = URLRequest(url: try url.get())
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.timeoutInterval = 3600
                req.httpBody = try JSONEncoder().encode(PullRequest(model: name, stream: true))

                let (bytes, response) = try await OllamaTransport.session.bytes(for: req)
                defer { bytes.task.cancel() }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw YouyakuError(tr("モデルの取得を開始できませんでした", "Could not start downloading the model"))
                }
                try await Self.readStream(PullChunk.self, from: bytes) { @MainActor chunk in
                    guard self.pullGenerations[name] == generation else { throw CancellationError() }
                    if let error = chunk.error, !error.isEmpty { throw YouyakuError(error) }
                    guard let status = chunk.status, !status.isEmpty else { throw StreamError.invalid }
                    let previous = self.pulls[name]
                    let progress = PullProgress(
                        status: Self.localizedPullStatus(status),
                        total: chunk.total ?? previous?.total,
                        completed: chunk.completed ?? previous?.completed
                    )
                    if progress != previous { self.pulls[name] = progress }
                    return status == "success"
                }
                try Task.checkCancellation()
                guard self.pullGenerations[name] == generation else { return }
                await self.refreshModels()
            } catch is CancellationError {
                // ユーザーによるキャンセル
            } catch {
                if self.pullGenerations[name] == generation {
                    self.lastError = tr("\(name) のダウンロードに失敗: \(error.localizedDescription)", "Failed to download \(name): \(error.localizedDescription)")
                }
            }
            // 自分の世代のときだけ後始末する(再ダウンロード済みなら触らない)
            if self.pullGenerations[name] == generation {
                self.pulls[name] = nil
                self.pullTasks[name] = nil
                self.pullGenerations[name] = nil
            }
        }
    }

    func cancelPull(_ name: String) {
        pullTasks[name]?.cancel()
        pullTasks[name] = nil
        pulls[name] = nil
        pullGenerations[name] = nil
    }

    func delete(_ model: InstalledModel) async {
        // A button callback can outlive its row, even after switching back to
        // the original endpoint. Never resolve an old selection by name alone.
        guard !Task.isCancelled, model.hostGeneration == hostGeneration,
              installed.contains(model) else { return }
        let name = model.name
        do {
            var req = URLRequest(url: try endpoint("delete"))
            req.httpMethod = "DELETE"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // 旧 API は "name"、新 API は "model" を受け取るため両方送る
            req.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "model": name])
            try await OllamaTransport.confirmDeletion(for: req)
            guard model.hostGeneration == hostGeneration else { return }
            await refreshModels()
        } catch {
            guard model.hostGeneration == hostGeneration, !Task.isCancelled else { return }
            lastError = tr("\(name) の削除に失敗: \(error.localizedDescription)", "Failed to delete \(name): \(error.localizedDescription)")
        }
    }

    // MARK: - チャット(ストリーミング)

    func chatStream(model: String, system: String, prompt: String, temperature: Double) -> AsyncThrowingStream<String, Error> {
        let url = Result { try endpoint("chat") }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    var req = URLRequest(url: try url.get())
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.timeoutInterval = 600
                    var messages: [ChatRequest.Message] = []
                    if !system.isEmpty {
                        messages.append(.init(role: "system", content: system))
                    }
                    messages.append(.init(role: "user", content: prompt))
                    req.httpBody = try JSONEncoder().encode(ChatRequest(
                        model: model,
                        messages: messages,
                        stream: true,
                        options: .init(temperature: temperature),
                        keep_alive: "10m"
                    ))

                    let (bytes, response) = try await OllamaTransport.session.bytes(for: req)
                    defer { bytes.task.cancel() }
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if code != 200 {
                        // A proxy may send a large HTML error page. Keep short JSON diagnostics only.
                        var body = Data()
                        let limit = 16 * 1024
                        if response.expectedContentLength <= limit {
                            for try await byte in bytes.prefix(limit + 1) { body.append(byte) }
                        }
                        if body.count <= limit,
                           let err = try? JSONDecoder().decode(ErrorResponse.self, from: body), !err.error.isEmpty {
                            throw YouyakuError(err.error)
                        }
                        throw YouyakuError(tr("LLM サーバーがエラーを返しました (HTTP \(code))", "The LLM server returned an error (HTTP \(code))"))
                    }

                    try await Self.readStream(ChatChunk.self, from: bytes) { chunk in
                        if let error = chunk.error, !error.isEmpty { throw YouyakuError(error) }
                        guard chunk.message != nil || chunk.done != nil else { throw StreamError.invalid }
                        if let content = chunk.message?.content, !content.isEmpty {
                            continuation.yield(content)
                        }
                        return chunk.done == true
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// NDJSON uses ASCII line breaks. A Unicode newline inside a JSON string
    /// is content, so AsyncBytes.lines would split a valid message in two.
    private nonisolated static func readStream<Chunk: Decodable & Sendable>(
        _ type: Chunk.Type, from bytes: URLSession.AsyncBytes,
        receive: @Sendable (Chunk) async throws -> Bool
    ) async throws {
        let decoder = JSONDecoder()
        var line: [UInt8] = []
        line.reserveCapacity(512)
        func consume(_ data: Data) async throws -> Bool {
            try Task.checkCancellation()
            guard let chunk = try? decoder.decode(type, from: data) else {
                throw StreamError.invalid
            }
            return try await receive(chunk)
        }

        for try await byte in bytes {
            if byte == 10 || byte == 13 {
                if line.isEmpty { continue }
                if try await consume(Data(line)) { return }
                line.removeAll(keepingCapacity: true)
            } else if !line.isEmpty || (byte != 32 && byte != 9) {
                // Bound individual records, not the length of the conversation.
                guard line.count < 16 * 1024 * 1024 else { throw StreamError.invalid }
                line.append(byte)
            }
        }
        try Task.checkCancellation()
        if !line.isEmpty, try await consume(Data(line)) { return }
        throw StreamError.incomplete
    }

    private enum StreamError: LocalizedError {
        case invalid, incomplete

        var errorDescription: String? {
            switch self {
            case .invalid: return tr("Ollama の応答を読み取れませんでした", "Invalid Ollama response")
            case .incomplete: return tr("Ollama の応答が途中で終了しました", "The Ollama response ended early")
            }
        }
    }

    // MARK: - JSON 型

    private struct VersionResponse: Decodable { let version: String }

    private struct TagsResponse: Decodable {
        struct Model: Decodable {
            let name: String
            let size: Int64
            let details: Details?
            struct Details: Decodable {
                let parameter_size: String?
                let quantization_level: String?
            }
        }
        let models: [Model]
    }

    private struct PullRequest: Encodable {
        let model: String
        let stream: Bool
    }

    private struct PullChunk: Decodable {
        let error: String?
        let status: String?
        let total: Int64?
        let completed: Int64?
    }

    private struct ErrorResponse: Decodable { let error: String }

    private struct ChatRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct Options: Encodable {
            let temperature: Double
        }
        let model: String
        let messages: [Message]
        let stream: Bool
        let options: Options
        let keep_alive: String
    }

    private struct ChatChunk: Decodable {
        struct Message: Decodable { let content: String? }
        let error: String?
        let message: Message?
        let done: Bool?
    }

    private static func localizedPullStatus(_ status: String) -> String {
        switch status {
        case "success": return tr("完了", "Done")
        case let s where s.hasPrefix("pulling manifest"): return tr("マニフェスト取得中…", "Fetching manifest…")
        case let s where s.hasPrefix("pulling"): return tr("ダウンロード中…", "Downloading…")
        case let s where s.hasPrefix("verifying"): return tr("検証中…", "Verifying…")
        case let s where s.hasPrefix("writing"): return tr("書き込み中…", "Writing…")
        case let s where s.hasPrefix("removing"): return tr("後処理中…", "Cleaning up…")
        default: return status
        }
    }
}
