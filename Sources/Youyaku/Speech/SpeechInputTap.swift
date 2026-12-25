import Accelerate
import AVFoundation
import Speech

protocol SpeechBufferReceiver: AnyObject {
    func append(_ buffer: AVAudioPCMBuffer)
}

extension SFSpeechAudioBufferRecognitionRequest: SpeechBufferReceiver {}

/// One installed input tap. Recognition tasks may rotate within this tap,
/// but a removed tap can never access a later recording or input device.
final class SpeechInputTap: @unchecked Sendable {
    private let lock = NSLock()
    private var request: (any SpeechBufferReceiver)?

    // Audio delivery can outpace the main actor. Keep the filter and voice
    // time here so a delayed meter repaint cannot extend a recording.
    private var level: CGFloat
    private var lastVoice: ContinuousClock.Instant
    private var levelPending = false

    init(
        _ request: any SpeechBufferReceiver,
        level: CGFloat = 0,
        lastVoiceAt: ContinuousClock.Instant = .now
    ) {
        self.request = request
        self.level = level
        lastVoice = lastVoiceAt
    }

    var lastVoiceAt: ContinuousClock.Instant { lock.withLock { lastVoice } }

    func rotate(to next: any SpeechBufferReceiver) {
        lock.withLock {
            if request != nil { request = next }
        }
    }

    @discardableResult
    func invalidate() -> ContinuousClock.Instant {
        lock.withLock {
            request = nil
            levelPending = false
            return lastVoice
        }
    }

    /// Always feed an active request. Return true only for the callback
    /// responsible for scheduling the next meter update.
    func append(_ buffer: AVAudioPCMBuffer, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let current = lock.withLock({ request }) else { return false }
        current.append(buffer)
        let normalized = Self.normalizedLevel(Self.rms(buffer))
        // Never hold the lock across Speech, the RMS reduction or UI work.
        return lock.withLock {
            guard request != nil else { return false }
            if normalized > Self.voiceThreshold { lastVoice = max(lastVoice, now) }
            let next = level * 0.6 + normalized * 0.4
            guard level != next else { return false }
            level = next
            guard !levelPending else { return false }
            levelPending = true
            return true
        }
    }

    func takeLevel() -> CGFloat? {
        lock.withLock {
            guard levelPending else { return nil }
            levelPending = false
            return level
        }
    }

    static let voiceThreshold: CGFloat = 0.3
    private static let decibelRange: Float = 55
    private static let voiceRMS = powf(10, (Float(voiceThreshold) - 1) * decibelRange / 20)

    static func normalizedLevel(_ rms: Float) -> CGFloat {
        let db = 20 * log10(max(rms, 0.000_01))
        return CGFloat(min(max((db + decibelRange) / decibelRange, 0), 1))
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = buffer.frameLength
        let stride = buffer.stride
        guard frames > 0, stride > 0, let samples = buffer.floatChannelData?[0] else { return 0 }
        var level: Float = 0
        vDSP_rmsqv(samples, vDSP_Stride(stride), &level, vDSP_Length(frames))
        // Vector reduction can round differently near the voice/silence
        // boundary. Allow for accumulating Float error as the buffer grows.
        // Preserve the original summation order there for auto-stop.
        let margin = voiceRMS * Float.ulpOfOne * Float(frames) * 2
        if abs(level - voiceRMS) <= margin {
            var sum: Float = 0
            for index in 0..<Int(frames) {
                let sample = samples[index * stride]
                sum += sample * sample
            }
            level = sqrt(sum / Float(frames))
        }
        return level.isFinite ? level : 0
    }
}
