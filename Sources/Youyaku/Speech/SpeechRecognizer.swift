import AVFoundation
import Speech
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

struct YouyakuError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class SpeechRecognizer: ObservableObject {
    @Published private(set) var level: CGFloat = 0
    @Published private(set) var partial: String = ""
    private(set) var isRunning = false

    enum AutoStopReason {
        case silence              // ユーザー設定の「無音で自動停止」
        case recognitionFailure   // 認識エラーが続き継続できなかった(再開可能)
    }

    var onAutoStop: ((AutoStopReason) -> Void)?

    // 認識が構成上そもそも利用できない(例: システムのディクテーションがオフ)時に、
    // リトライせず利用者向けの明確な案内メッセージを渡して停止するための通知。
    var onUnavailable: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var finishContinuation: CheckedContinuation<String, Never>?
    private var stopFallbackWork: DispatchWorkItem?
    private var bestTranscript = ""
    private var lastVoiceAt = Date()
    private var autoStopTimer: Timer?

    private var inputTap: SpeechInputTap?
    #if os(iOS)
    private var sessionActive = false
    #endif

    // 長文ディクテーション対応:
    // SFSpeechRecognizer は発話の区切りで文字起こしを確定し、以降の formattedString は
    // 新しい発話だけの内容になる。確定済みを committedText に累積して全文を保持する。
    //
    // 発話の区切りは次の 3 層で検出する(暫定文の内容比較はしない。認識途中の
    // 書き換え(かな→漢字等)を区切りと誤検知すると、同じ文が二重に累積するため):
    //   1. result.isFinal / speechRecognitionMetadata 付きの結果 = OS による発話確定
    //   2. 無音が続いたらこちらから確定して認識タスクを継ぎ直す(能動的な区切り)
    //   3. 保険: 暫定文が突然大幅に短くなったら、通知なしのリセットとみなして退避
    private var activeConfig: Config?
    private var committedText = ""            // 確定済み発話の累積
    private var liveSegment = ""              // 認識中の最新発話(未確定・毎回丸ごと置き換え)
    private var lastCommitted = ""            // 直前に確定した発話の全文(重複通知の除去用)
    private var lastCommittedAt = Date.distantPast  // 除去は確定直後の短時間のみ有効(繰り返し発話を食わないため)
    private var lastPartialChangeAt = Date()  // 暫定文が最後に変化した時刻(無音判定用)
    private var taskGeneration = 0            // 再開前の古いタスクの遅延コールバックを無視するための世代番号
    private var restartsWithoutProgress = 0   // エラー連発時の無限再開を防ぐ
    private var segmentTimer: Timer?          // 無音での能動的区切り + 監視(下記)
    private var taskStartedAt = Date()        // 現在の認識タスクの開始時刻
    private var reconfigurationWork: DispatchWorkItem?

    private static let segmentSilence: TimeInterval = 1.6
    // 声は入っているのに認識結果が止まっている(タスクの無音死)とみなすまでの時間
    private static let stallTimeout: TimeInterval = 6.0
    // macOS の音声認識はタスクあたり約 1 分の連続認識制限がある(Apple 公式ガイダンス)。
    // 上限に当たって切断される前に、発話の切れ目でタスクを予防的に継ぎ直す
    private static let taskRotateAfter: TimeInterval = 45
    private static let taskHardRotateAfter: TimeInterval = 55
    // 予防交代を語の途中で行わないための最小の無音幅(0.4 秒だと単語を割ることがある)
    private static let softRotateGap: TimeInterval = 0.8

    init() {
        // 入出力デバイスの変更(AirPods 接続等)でオーディオエンジンが停止すると
        // 録音が無言で死ぬため、通知を受けて音声チェーンを組み直して継続する
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleAudioConfigChange() }
        }
        #if os(iOS)
        // 電話・Siri・アラーム等のオーディオ割り込み。中断されたエンジンは
        // そのままでは復帰しないため、ここまでの文字起こしを保全してセッションを
        // 正常終了ルートに乗せる(UI が「録音中」のまま固まるのを防ぐ)
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.commitLiveSegment()
                self.onAutoStop?(.recognitionFailure)
            }
        }
        #endif
    }

    struct Config {
        var locale: Locale
        var preferOnDevice: Bool
        var punctuation: Bool
        var vocabulary: [String]
        var autoStopAfter: TimeInterval?
        var inputDeviceUID: String? = nil   // 使用するマイク(nil = システム標準)。macOS のみ
    }

    var supportsOnDevice: Bool {
        recognizer?.supportsOnDeviceRecognition ?? false
    }

    // スナップショット/プレビュー用
    func setPartialForPreview(_ text: String) {
        partial = text
    }

    /// 録音を開始する。resumingFrom に既存の文字起こしを渡すと、
    /// その続きとして認識を再開する(中断からの再開機能)
    func start(_ config: Config, resumingFrom: String = "") throws {
        guard !isRunning else { return }
        // Resolve any pending final result before installing another task.
        if finishContinuation != nil { cancel() }

        guard let rec = SFSpeechRecognizer(locale: config.locale), rec.isAvailable else {
            #if os(iOS)
            throw YouyakuError(tr("音声認識を利用できません。設定 > 一般 > キーボード で音声入力と言語を有効にしてください。", "Speech recognition is unavailable. Enable Dictation and the language in Settings > General > Keyboard."))
            #else
            throw YouyakuError(tr("音声認識を利用できません。システム設定 > キーボード > 音声入力 で言語を追加してください。", "Speech recognition is unavailable. Add the language in System Settings > Keyboard > Dictation."))
            #endif
        }

        // プライバシー方針: 「音声を外部に送信しない」という表明と実装を一致させる。
        // iOS: 常にオンデバイス認識のみ。非対応の言語・端末ではフォールバックせずエラーにする。
        // macOS: 「オンデバイス認識を優先」ON の場合も、非対応時にサーバー認識へ
        //        無警告でフォールバックせず、明示的なエラーにする(OFF は利用者の明示選択)。
        #if os(iOS)
        guard rec.supportsOnDeviceRecognition else {
            throw YouyakuError(tr("この言語はオンデバイス音声認識に対応していません。音声を外部に送信しないため、この言語では利用できません。", "This language does not support on-device speech recognition. To keep your voice on this device, it cannot be used."))
        }
        #else
        if config.preferOnDevice && !rec.supportsOnDeviceRecognition {
            throw YouyakuError(tr("この言語はオンデバイス音声認識に対応していません。設定の「オンデバイス認識を優先」をオフにすると、Apple のサーバー認識で利用できます(音声がネットワークに送信されます)。", "This language does not support on-device recognition. Turn off \"Prefer on-device recognition\" in Settings to use Apple's server-based recognition (audio will be sent over the network)."))
        }
        #endif

        recognizer = rec
        activeConfig = config
        // 再開時は既存の文字起こしを確定済みテキストとして引き継ぐ
        committedText = resumingFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        liveSegment = ""
        lastCommitted = ""
        lastCommittedAt = .distantPast
        bestTranscript = committedText
        partial = committedText
        lastVoiceAt = Date()
        lastPartialChangeAt = Date()
        restartsWithoutProgress = 0
        let req = makeRequest(config, recognizer: rec)
        request = req

        do {
            try startAudio(with: req)
        } catch {
            // This includes failures after the iOS recording session activated.
            cancel()
            throw error
        }

        isRunning = true
        startTask()
        startAutoStopTimer(config.autoStopAfter)
        startSegmentTimer()
    }

    // マイク入力のタップを張り、オーディオエンジンを開始する
    private func startAudio(with request: SFSpeechAudioBufferRecognitionRequest) throws {
        #if os(iOS)
        // iOS では録音の前にオーディオセッションを構成する必要がある。
        let session = AVAudioSession.sharedInstance()
        #if compiler(>=6.2)
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers, .allowBluetoothHFP])
        #else
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers, .allowBluetooth])
        #endif
        try session.setActive(true)
        sessionActive = true
        #endif
        #if os(macOS)
        // 指定されたマイクを AUHAL に設定する(nil ならシステム標準のまま)。
        // フォーマット取得前に設定する必要がある
        applyInputDevice(activeConfig?.inputDeviceUID)
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            throw YouyakuError(tr("マイク入力を取得できません。入力デバイスを確認してください。", "Could not capture microphone input. Check your input device."))
        }
        let tap = SpeechInputTap(request)
        inputTap = tap
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
            guard let rms = tap.append(buffer) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.inputTap === tap else { return }
                self.updateLevel(rms)
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw YouyakuError(tr("オーディオエンジンを開始できません: \(error.localizedDescription)", "Could not start the audio engine: \(error.localizedDescription)"))
        }
    }

    // 入出力デバイスの変更でエンジンが停止した場合、音声チェーンを組み直して録音を継続する
    private func handleAudioConfigChange() {
        // engine.start() 自体がこの通知を再発行し得るため、再構築中は無視して連鎖を防ぐ
        guard isRunning, reconfigurationWork == nil, let config = activeConfig, let rec = recognizer else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconfigurationWork = nil
            // Recheck once for changes coalesced during the rebuild.
            if self.isRunning, !self.engine.isRunning {
                self.handleAudioConfigChange()
            }
        }
        reconfigurationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)

        commitLiveSegment()
        removeInputTap()
        taskGeneration += 1

        // 先に新リクエストへ切り替えてからエンジンを再開する
        // (新エンジンの音声が古いリクエストへ流れ込んで取りこぼすのを防ぐ)
        task?.cancel()
        task = nil
        let newRequest = makeRequest(config, recognizer: rec)
        request = newRequest
        liveSegment = ""
        lastCommitted = ""
        lastCommittedAt = .distantPast
        lastPartialChangeAt = Date()

        do {
            try startAudio(with: newRequest)
            startTask()
        } catch {
            // The retired task must not overwrite the preserved transcript.
            stopAudio()
            activeConfig = nil
            request = nil
            recognizer = nil
            onAutoStop?(.recognitionFailure)
        }
    }

    private func makeRequest(_ config: Config, recognizer rec: SFSpeechRecognizer) -> SFSpeechAudioBufferRecognitionRequest {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = config.punctuation
        #if os(iOS)
        // iOS は常にオンデバイス認識のみ(非対応言語は start() でエラーにしている)。
        // これにより「音声を外部に送信しない」という表明・プライバシーラベルと実装が一致する
        req.requiresOnDeviceRecognition = true
        #else
        // macOS: 「オンデバイス認識を優先」ON なら強制(非対応言語は start() でエラー)。
        // OFF は Apple サーバー認識の明示的な選択(設定画面に送信の警告を表示)
        if config.preferOnDevice {
            req.requiresOnDeviceRecognition = true
        }
        #endif
        if !config.vocabulary.isEmpty {
            req.contextualStrings = config.vocabulary
        }
        return req
    }

    private func startTask() {
        guard let rec = recognizer, let req = request else { return }
        taskGeneration += 1
        taskStartedAt = Date()
        let gen = taskGeneration
        task = rec.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in self?.handle(result, error, generation: gen) }
        }
    }

    private func removeInputTap() {
        guard let tap = inputTap else { return }
        tap.invalidate()
        inputTap = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    #if os(macOS)
    // 指定 UID のマイクを AVAudioEngine の入力(AUHAL)に設定する。
    // engine は使い回すため AUHAL のデバイス指定は stop/start をまたいで残る。
    // uid が nil(システム標準)や解決不能の場合は、前回の特定マイク指定を
    // 打ち消すために OS の既定入力デバイスへ明示的に戻す。
    private func applyInputDevice(_ uid: String?) {
        guard let unit = engine.inputNode.audioUnit else { return }
        var deviceID: AudioDeviceID
        if let uid, let resolved = AudioDevices.deviceID(forUID: uid) {
            deviceID = resolved
        } else {
            guard let def = AudioDevices.systemDefaultInputDevice() else { return }
            deviceID = def
        }
        AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }
    #endif

    // 確定済みテキストを保ったまま、新しい認識タスクで継続する
    private func restartRecognition() {
        guard isRunning, let config = activeConfig, let rec = recognizer else { return }
        // 先に新リクエストへ切り替えてから旧タスクを止める(バッファの取りこぼし防止)
        let newRequest = makeRequest(config, recognizer: rec)
        request = newRequest
        inputTap?.rotate(to: newRequest)
        task?.cancel()
        task = nil
        liveSegment = ""            // 新タスクの formattedString は最初から始まる
        lastCommitted = ""          // 新タスクの結果に古い確定文は含まれない
        lastCommittedAt = .distantPast
        lastPartialChangeAt = Date()
        startTask()
    }

    // 定期監視: ①無音での能動的区切り ②認識タスクの無音死からの自動復旧
    // ③OS の連続認識制限(約1分)に達する前の予防的な継ぎ直し
    private func startSegmentTimer() {
        segmentTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                let now = Date()

                // ① 無音での区切り(「マイクレベル」と「暫定文の変化」の両方が止まっている時)
                if !self.liveSegment.isEmpty {
                    let quietFor = now.timeIntervalSince(max(self.lastVoiceAt, self.lastPartialChangeAt))
                    if quietFor > Self.segmentSilence {
                        self.commitLiveSegment()
                        self.restartRecognition()
                        return
                    }
                }

                // ② 声は入り続けているのに認識結果が止まっている = タスクが無言で死んでいる。
                //    ここまでの内容を保持したまま自動で継ぎ直す(ユーザーには中断が見えない)
                let voiceActive = now.timeIntervalSince(self.lastVoiceAt) < 1.0
                if voiceActive, now.timeIntervalSince(self.lastPartialChangeAt) > Self.stallTimeout {
                    self.commitLiveSegment()
                    self.restartRecognition()
                    return
                }

                // ③ 連続認識の上限(約1分)に当たる前に予防交代。
                //    回すべき対象(暫定文または直近の発話)がある時だけ行う。
                //    長い無音中に空タスクを無駄に作り直さない(無用な churn とカウンタ誤累積を防ぐ)
                let taskAge = now.timeIntervalSince(self.taskStartedAt)
                let quiet = now.timeIntervalSince(self.lastVoiceAt)
                let hasContent = !self.liveSegment.isEmpty || quiet < 1.0
                if hasContent,
                   taskAge > Self.taskHardRotateAfter ||
                   (taskAge > Self.taskRotateAfter && quiet > Self.softRotateGap) {
                    // 上限まで生きた=パイプラインは正常。エラーカウンタをクリアして
                    // 無音中のタスクエラー累積による誤停止を防ぐ
                    self.restartsWithoutProgress = 0
                    self.commitLiveSegment()
                    self.restartRecognition()
                }
            }
        }
    }

    private func commitLiveSegment() {
        let text = liveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        liveSegment = ""
        guard !text.isEmpty else { return }
        committedText = Self.join(committedText, text)
        bestTranscript = committedText
        partial = committedText
    }

    /// 録音を止め、最終確定した文字起こしを返す
    func stop() async -> String {
        guard isRunning else { return bestTranscript }
        isRunning = false
        stopAudio()
        // A failed route change already committed the text and retired its task.
        guard task != nil else { return bestTranscript }
        request?.endAudio()

        return await withCheckedContinuation { continuation in
            finishContinuation = continuation
            // 最終結果が来ない場合のフォールバック。
            // finish() で必ずキャンセルする(遅れて発火すると次のセッションの
            // request/task を破壊して録音が無音になるため)
            let generation = taskGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.taskGeneration == generation, self.finishContinuation != nil else { return }
                self.task?.cancel()
                self.finish(with: self.bestTranscript)
            }
            stopFallbackWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
    }

    func cancel() {
        isRunning = false
        taskGeneration += 1   // これ以降の遅延コールバックを無視
        liveSegment = ""
        stopAudio()
        task?.cancel()
        finish(with: bestTranscript)   // stop() 待ちがあれば解決する
        task = nil
        request = nil
        activeConfig = nil
        recognizer = nil
        committedText = ""
        lastCommitted = ""
        bestTranscript = ""
        partial = ""
    }

    // MARK: - Private

    private func stopAudio() {
        autoStopTimer?.invalidate()
        autoStopTimer = nil
        segmentTimer?.invalidate()
        segmentTimer = nil
        reconfigurationWork?.cancel()
        reconfigurationWork = nil
        removeInputTap()
        level = 0
        #if os(iOS)
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
        #endif
    }

    // 認識が構成上そもそも使えない(ディクテーションがオフ等)時に、セッションを止めて
    // 利用者向けの案内を通知する。stop()/cancel() と違い、明確なエラー文言を UI へ渡す。
    private func reportUnavailable(_ message: String) {
        guard isRunning else { return }
        cancel()
        onUnavailable?(message)
    }

    // ディクテーション(音声入力)がオフのために認識できないエラーか。
    // マイク権限があっても、この機能が無効だと SFSpeechRecognitionTask が即エラーになる。
    private static func isDictationDisabled(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "kLSRErrorDomain" && ns.code == 201 { return true }
        let desc = ns.localizedDescription.lowercased()
        return desc.contains("dictation") && desc.contains("disabled")
    }

    private static var dictationDisabledMessage: String {
        #if os(iOS)
        return tr("音声入力(ディクテーション)がオフのため、音声認識を開始できません。設定 > 一般 > キーボード > 音声入力 をオンにしてください。",
                  "Speech recognition can't start because Dictation is off. Turn it on in Settings > General > Keyboard > Enable Dictation.")
        #else
        return tr("音声入力(ディクテーション)がオフのため、音声認識を開始できません。システム設定 > キーボード > 音声入力 をオンにしてください。",
                  "Speech recognition can't start because Dictation is off. Turn it on in System Settings > Keyboard > Dictation.")
        #endif
    }

    private func handle(_ result: SFSpeechRecognitionResult?, _ error: Error?, generation: Int) {
        // 再開前の古いタスクからの遅延コールバックは無視する
        guard generation == taskGeneration else { return }

        if let result {
            var segment = result.bestTranscription.formattedString

            // 直前に確定した発話がそのまま先頭に含まれて再通知される実装系への保険(重複除去)。
            // 確定直後の短時間に限定する(時間制限なしだと、ユーザーが同じ言葉を
            // 繰り返した発話まで削ってしまう)。累積型ストリームが続く間は窓を延長する。
            if !lastCommitted.isEmpty,
               Date().timeIntervalSince(lastCommittedAt) < 1.0,
               segment.hasPrefix(lastCommitted) {
                segment = String(segment.dropFirst(lastCommitted.count))
                lastCommittedAt = Date()
            }

            // OS による発話確定(タスク終端の isFinal、または発話単位の metadata 付き結果)
            let finalized = result.isFinal || result.speechRecognitionMetadata != nil

            if finalized {
                // この結果自体が確定文。同内容の二重確定は上の重複除去で空になる
                let text = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    committedText = Self.join(committedText, text)
                    lastCommitted = result.bestTranscription.formattedString
                    lastCommittedAt = Date()
                    restartsWithoutProgress = 0
                }
                liveSegment = ""
                bestTranscript = committedText
                partial = committedText
            } else {
                // 暫定文は毎回丸ごと置き換える。内容比較で区切りを推測しない
                // (認識途中の書き換えを区切りと誤検知すると同じ文が二重に累積するため)。
                // 区切りの検出は OS の確定通知と無音タイマーに任せる
                if segment != liveSegment {
                    lastPartialChangeAt = Date()
                }
                liveSegment = segment
                bestTranscript = Self.join(committedText, liveSegment)
                partial = bestTranscript
                if !segment.isEmpty { restartsWithoutProgress = 0 }
            }

            if result.isFinal {
                if isRunning {
                    // 録音は継続中なので、新しいタスクで認識を続ける(前の内容は保持)
                    restartRecognition()
                } else {
                    // stop() 後の最終結果
                    finish(with: bestTranscript)
                }
            }
        }

        if let error {
            // ディクテーション(音声入力)がオフだと、マイク権限があっても認識タスクは
            // 即エラーになる(kLSRErrorDomain 201「Siri and Dictation are disabled」)。
            // リトライしても直らないため、利用者に設定変更を促す明確なエラーにする。
            if isRunning, Self.isDictationDisabled(error) {
                reportUnavailable(Self.dictationDisabledMessage)
                return
            }
            if isRunning {
                commitLiveSegment()
                // 声が入っているのに失敗する時だけ「進展なし」として数える。
                // 無音中のタスクエラー(no speech detected 等)は正常なので数えず、
                // カウンタを戻す(長い沈黙で録音が勝手に止まるのを防ぐ)
                if Date().timeIntervalSince(lastVoiceAt) < 3.0 {
                    restartsWithoutProgress += 1
                } else {
                    restartsWithoutProgress = 0
                }
                if restartsWithoutProgress > 5 {
                    // 諦めて停止するが、セッションは正常終了ルートに乗せて
                    // ここまでの文字起こしを失わない(UI が録音中のまま固まらないように)
                    onAutoStop?(.recognitionFailure)
                } else {
                    restartRecognition()
                }
            } else {
                // endAudio 後のエラーは「これ以上結果が来ない」印
                finish(with: bestTranscript)
            }
        }
    }

    // 確定済みテキストと現在のセグメントを結合する。
    // 空白区切りにしておき、細かな整形は LLM 側(整文/AI命令化)に任せる。
    private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    private func finish(with text: String) {
        stopFallbackWork?.cancel()
        stopFallbackWork = nil
        guard let continuation = finishContinuation else {
            // 継続待ちがない finish は何もしない(遅延実行された場合に
            // 次のセッションの request/task を破壊しないこと)
            return
        }
        finishContinuation = nil
        taskGeneration += 1
        activeConfig = nil
        recognizer = nil
        task = nil
        request = nil
        continuation.resume(returning: text)
    }

    private func updateLevel(_ rms: Float) {
        guard isRunning else { return }
        let norm = SpeechInputTap.normalizedLevel(rms)
        level = level * 0.6 + norm * 0.4
        if norm > SpeechInputTap.voiceThreshold {
            lastVoiceAt = Date()
        }
    }

    private func startAutoStopTimer(_ after: TimeInterval?) {
        guard let after, after > 0 else { return }
        autoStopTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                if !self.bestTranscript.isEmpty, Date().timeIntervalSince(self.lastVoiceAt) > after {
                    self.autoStopTimer?.invalidate()
                    self.autoStopTimer = nil
                    self.onAutoStop?(.silence)
                }
            }
        }
    }
}
