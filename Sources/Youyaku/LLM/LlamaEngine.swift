import Foundation
import llama

// llama.cpp(公式xcframework)による内蔵推論エンジン。
// モデルは読み込んだままキャッシュし、コンテキストは生成ごとに作り直す。
final class LlamaEngine: @unchecked Sendable {
    static let shared = LlamaEngine()

    // リクエストごとのキャンセルフラグ(共有フラグだと連続リクエスト間で競合する)
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    private let queue = DispatchQueue(label: "youyaku.llama.engine", qos: .userInitiated)
    private var model: OpaquePointer?
    private var loadedPath: String?
    private var loadedFile: URLResourceValues?
    private var idleDeadline: ContinuousClock.Instant?
    private var idleTask: Task<Void, Never>?

    // アプリ終了時に立てる全体フラグ。生成ループはトークンごとにこれも確認するため、
    // unloadSync() の queue.sync が生成完了まで(数十秒)ブロックすることがない
    private let terminating = CancelFlag()

    private init() {
        // ログを抑制(モデル読み込み失敗などは戻り値で検知する)
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }

    // MARK: - Public

    func chatStream(
        modelPath: String,
        system: String,
        user: String,
        temperature: Double,
        maxTokens: Int = 1536
    ) -> AsyncThrowingStream<String, Error> {
        let cancel = CancelFlag()
        return AsyncThrowingStream { continuation in
            self.queue.async {
                do {
                    try self.generate(
                        modelPath: modelPath,
                        system: system,
                        user: user,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        isCancelled: { cancel.isSet || self.terminating.isSet }
                    ) { piece in
                        continuation.yield(piece)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // 正常終了時にも呼ばれるが、その時点で generate は完了済みなので無害
            continuation.onTermination = { _ in cancel.set() }
        }
    }

    func unload() {
        queue.async { self.releaseModel() }
    }

    // プロセス終了前に必ず呼ぶ。モデルを載せたまま exit すると
    // ggml-metal の残留リソースアサーションでクラッシュする
    func unloadSync() {
        terminating.set()
        queue.sync { releaseModel() }
    }

    // MARK: - Core(すべて queue 上で実行)

    private func releaseModel() {
        idleTask?.cancel()
        idleTask = nil
        idleDeadline = nil
        if let model { llama_model_free(model) }
        model = nil
        loadedPath = nil
        loadedFile = nil
    }

    /// 最後の生成が終わってから15分間だけ待つ。前の待機処理がすでに
    /// queue に入っていても、期限が更新されていれば新しいモデルを解放しない。
    private func scheduleIdleRelease() {
        idleTask?.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(900))
        idleDeadline = deadline
        idleTask = Task.detached(priority: .utility) { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            self?.queue.async { [weak self] in
                guard let self, self.idleDeadline == deadline else { return }
                self.releaseModel()
            }
        }
    }

    private func fileInfo(at path: String) -> URLResourceValues? {
        // URL のキャッシュを持ち越さず、リンク先の現在のファイルを調べる。
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let values = try? file.resourceValues(forKeys: [
            .isRegularFileKey, .fileResourceIdentifierKey, .generationIdentifierKey, .fileSizeKey
        ])
        return values?.isRegularFile == true ? values : nil
    }

    private func ensureModel(at path: String) throws -> OpaquePointer {
        let current = fileInfo(at: path)
        if let model, loadedPath == path, let loadedFile, let current,
           let id = loadedFile.fileResourceIdentifier, id.isEqual(current.fileResourceIdentifier),
           let generation = loadedFile.generationIdentifier, generation.isEqual(current.generationIdentifier),
           loadedFile.fileSize == current.fileSize {
            return model
        }
        releaseModel()
        guard let current else {
            throw YouyakuError(tr("モデルファイルが見つかりません: \(path)", "Model file not found: \(path)"))
        }
        var params = llama_model_default_params()
        // 既定は全レイヤーを GPU(Metal)へ。GPU 非搭載環境(CI ランナー等)や
        // 切り分け用に YOUYAKU_GPU_LAYERS で上書きできる(0 = CPU のみ)。
        // アプリの通常動作では未設定なので従来どおり -1。
        var gpuLayers: Int32 = -1
        if let ov = ProcessInfo.processInfo.environment["YOUYAKU_GPU_LAYERS"], let n = Int32(ov) {
            gpuLayers = n
        }
        params.n_gpu_layers = gpuLayers

        let loaded: OpaquePointer?
        if gpuLayers == 0 {
            // CPU のみ指定時は GPU デバイスの列挙自体を止める(NULL 終端のみ = 空リスト)。
            // n_gpu_layers=0 でもコンテキスト作成はモデルの全デバイスにバックエンドを
            // 作ろうとするため、Metal が初期化できない環境(CI ランナー等)では
            // これが無いと llama_init_from_model が失敗する。
            var noDevices: [OpaquePointer?] = [nil]
            loaded = noDevices.withUnsafeMutableBufferPointer { buf -> OpaquePointer? in
                params.devices = buf.baseAddress
                return llama_model_load_from_file(path, params)
            }
        } else {
            loaded = llama_model_load_from_file(path, params)
        }
        guard let loaded else {
            throw YouyakuError(tr("モデルの読み込みに失敗しました。ファイルが壊れている可能性があります。", "Failed to load the model. The file may be corrupted."))
        }
        // 読み込み中にファイルが交換された場合も古い内容を使わない。
        // 識別情報のないボリュームでは今回だけ使い、次回は再度読み込む。
        guard let after = fileInfo(at: path),
              current.fileSize == after.fileSize,
              current.fileResourceIdentifier?.isEqual(after.fileResourceIdentifier) != false,
              current.generationIdentifier?.isEqual(after.generationIdentifier) != false else {
            llama_model_free(loaded)
            throw YouyakuError(tr("読み込み中にモデルが変更されました。もう一度お試しください。",
                                  "The model changed while loading. Try again."))
        }
        model = loaded
        loadedPath = path
        loadedFile = after
        return loaded
    }

    private func generate(
        modelPath: String,
        system: String,
        user: String,
        temperature: Double,
        maxTokens: Int,
        isCancelled: () -> Bool,
        emit: (String) -> Void
    ) throws {
        // キュー待ちの間に中止された入力で使用中のモデルを入れ替えない。
        guard !isCancelled() else { throw CancellationError() }
        let model = try ensureModel(at: modelPath)
        defer { scheduleIdleRelease() }
        guard !isCancelled() else { throw CancellationError() }
        guard let vocab = llama_model_get_vocab(model) else {
            throw YouyakuError(tr("モデルの語彙を取得できません", "Could not read the model vocabulary"))
        }

        let prompt = try buildPrompt(model: model, system: system, user: user)

        // バイト数は C API に渡す長さ。トークンの確保量はコンテキストの
        // 上限までに抑える。領域不足を表す負の必要数も、長すぎる入力として扱う。
        guard !isCancelled() else { throw CancellationError() }
        let nCtx: UInt32 = 4096
        let limit = Int(nCtx) - 256
        guard let bytes = Int32(exactly: prompt.utf8.count) else { throw Self.promptTooLong }
        var tokens = [llama_token](repeating: 0, count: min(Int(bytes) + 16, limit))
        let nTokens = prompt.withCString { cstr in
            llama_tokenize(vocab, cstr, bytes, &tokens, Int32(tokens.count), true, true)
        }
        guard nTokens > -limit, nTokens < limit else { throw Self.promptTooLong }
        guard nTokens > 0, nTokens <= tokens.count else {
            throw YouyakuError(tr("プロンプトのトークナイズに失敗しました", "Failed to tokenize the prompt"))
        }
        tokens.removeLast(tokens.count - Int(nTokens))

        // コンテキスト(生成ごとに作成・破棄)
        guard !isCancelled() else { throw CancellationError() }
        var cparams = llama_context_default_params()
        cparams.n_ctx = nCtx
        cparams.n_batch = UInt32(max(1024, Int(nTokens) + 16))
        let cores = ProcessInfo.processInfo.activeProcessorCount
        cparams.n_threads = Int32(max(4, cores - 2))
        cparams.n_threads_batch = Int32(cores)
        guard let ctx = llama_init_from_model(model, cparams) else {
            throw YouyakuError(tr("推論コンテキストの作成に失敗しました(メモリ不足の可能性)", "Failed to create the inference context (possibly out of memory)"))
        }
        defer { llama_free(ctx) }

        // サンプラー
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(chain) }
        if temperature <= 0.01 {
            llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(chain, llama_sampler_init_min_p(0.05, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(temperature)))
            llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 0..<UInt32.max)))
        }

        // プロンプト評価
        guard !isCancelled() else { throw CancellationError() }
        let promptOK = tokens.withUnsafeMutableBufferPointer { buf -> Bool in
            let batch = llama_batch_get_one(buf.baseAddress, Int32(buf.count))
            return llama_decode(ctx, batch) == 0
        }
        guard promptOK else {
            throw YouyakuError(tr("プロンプトの評価に失敗しました", "Failed to evaluate the prompt"))
        }

        // 生成ループ(KV キャッシュの残り容量を超えないよう上限をクランプ)
        var pendingBytes: [UInt8] = []
        var pieceBuf = [CChar](repeating: 0, count: 512)
        var current = [llama_token](repeating: 0, count: 1)
        var generated = 0
        let tokenBudget = min(maxTokens, Int(nCtx) - Int(nTokens) - 1)

        while generated < tokenBudget {
            guard !isCancelled() else { throw CancellationError() }

            let token = llama_sampler_sample(chain, ctx, -1)
            if llama_vocab_is_eog(vocab, token) { break }

            var len = llama_token_to_piece(vocab, token, &pieceBuf, Int32(pieceBuf.count), 0, true)
            // llama.cpp は領域不足なら必要なバイト数の負値を返す。
            // 同じトークンを取り直し、以後は広げた領域を再利用する。
            // モデルの指定値で際限なく確保せず、欠落した文章も確定しない。
            if len < 0, len >= -65_536, -Int(len) > pieceBuf.count {
                pieceBuf = [CChar](repeating: 0, count: -Int(len))
                len = llama_token_to_piece(vocab, token, &pieceBuf, Int32(pieceBuf.count), 0, true)
            }
            guard len >= 0, Int(len) <= pieceBuf.count else {
                throw YouyakuError(tr("生成したトークンをテキストに変換できませんでした", "Failed to convert a generated token to text."))
            }
            if len > 0 {
                pieceBuf.withUnsafeBytes { pendingBytes.append(contentsOf: $0.prefix(Int(len))) }
                let end = Self.completePrefixLength(pendingBytes)
                if end > 0 {
                    emit(String(decoding: pendingBytes[..<end], as: UTF8.self))
                    pendingBytes.removeFirst(end)
                }
            }

            guard !isCancelled() else { throw CancellationError() }
            generated += 1
            // デコード結果は次のサンプリング専用。最後のトークンでは不要。
            guard generated < tokenBudget else { break }
            let decodeOK = current.withUnsafeMutableBufferPointer { buf -> Bool in
                buf[0] = token
                let batch = llama_batch_get_one(buf.baseAddress, 1)
                return llama_decode(ctx, batch) == 0
            }
            guard decodeOK else {
                throw YouyakuError(tr("生成中にデコードエラーが発生しました", "A decoding error occurred during generation"))
            }
        }

        if !pendingBytes.isEmpty {
            emit(String(decoding: pendingBytes, as: UTF8.self))
        }
    }

    private static var promptTooLong: YouyakuError {
        YouyakuError(tr("前提や入力が長すぎます。前提プリセットを短くしてください。",
                       "The context or input is too long. Try shortening your context preset."))
    }

    // モデル内蔵のチャットテンプレートを適用。失敗時は段階的にフォールバック
    private func buildPrompt(model: OpaquePointer, system: String, user: String) throws -> String {
        guard system.utf8.count + user.utf8.count <= Int(Int32.max) else { throw Self.promptTooLong }
        let tmpl = llama_model_chat_template(model, nil)

        if let tmpl {
            // テンプレート API は NUL 終端。途中で切れた文章を整形結果として
            // 確定せず、呼び出し側の原文表示に戻す。
            guard Self.fitsCString(system), Self.fitsCString(user) else {
                throw YouyakuError(tr("前提または入力に NUL 文字が含まれています。",
                                      "The context or input contains a NUL character."))
            }
            // 1) system + user
            if !system.isEmpty,
               let p = applyTemplate(tmpl, system: system, user: user) {
                return p
            }
            // 2) テンプレートが system 非対応(Gemma 等)→ user に統合
            let merged = system.isEmpty ? user : "\(system)\n\n---\n\n\(user)"
            if let p = applyTemplate(tmpl, user: merged) {
                return p
            }
        }
        // 3) ChatML 形式にフォールバック
        var out = ""
        if !system.isEmpty {
            out += "<|im_start|>system\n\(system)<|im_end|>\n"
        }
        out += "<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n"
        return out
    }

    private static func fitsCString(_ text: String) -> Bool {
        text.withCString { strlen($0) == text.utf8.count }
    }

    /// メッセージのポインタは llama_chat_apply_template の呼び出し中だけ有効。
    /// String の領域を借り、メッセージごとの strdup と手動解放を避ける。
    private func applyTemplate(_ tmpl: UnsafePointer<CChar>, system: String = "", user: String) -> String? {
        func render(_ messages: [llama_chat_message]) -> String? {
            let bytes = system.utf8.count + user.utf8.count
            var buf = [CChar](repeating: 0, count: min(16_384, max(2048, bytes + 1024)))
            var n = llama_chat_apply_template(tmpl, messages, messages.count, true, &buf, Int32(buf.count))
            if n >= buf.count {
                guard n < Int32.max else { return nil }
                buf = [CChar](repeating: 0, count: Int(n) + 1)
                n = llama_chat_apply_template(tmpl, messages, messages.count, true, &buf, Int32(buf.count))
            }
            guard n > 0, n < buf.count else { return nil }
            return buf.withUnsafeBytes { String(decoding: $0.prefix(Int(n)), as: UTF8.self) }
        }

        return "user".withCString { role in
            user.withCString { content in
                let message = llama_chat_message(role: role, content: content)
                guard !system.isEmpty else { return render([message]) }
                return "system".withCString { systemRole in
                    system.withCString { systemContent in
                        render([llama_chat_message(role: systemRole, content: systemContent), message])
                    }
                }
            }
        }
    }

    // トークンの末尾で分割されうるのは最大3バイト。次の先頭バイトに
    // 達したら、その手前の不正な並びは String(decoding:as:) に任せる。
    private static func completePrefixLength(_ bytes: [UInt8]) -> Int {
        if let last = bytes.last, last < 0x80 { return bytes.count }
        for index in bytes.indices.suffix(3).reversed() {
            let length: Int
            switch bytes[index] {
            case 0x80...0xBF: continue
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: return bytes.count
            }
            return bytes.count - index < length ? index : bytes.count
        }
        return bytes.count
    }
}
