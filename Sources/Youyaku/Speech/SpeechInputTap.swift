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

    init(_ request: any SpeechBufferReceiver) {
        self.request = request
    }

    func rotate(to next: any SpeechBufferReceiver) {
        lock.withLock {
            if request != nil { request = next }
        }
    }

    func invalidate() {
        lock.withLock { request = nil }
    }

    func append(_ buffer: AVAudioPCMBuffer) -> Float? {
        // Don't hold the lock across the Speech framework call. An in-flight
        // callback keeps only the request it acquired from this tap.
        guard let current = lock.withLock({ request }) else { return nil }
        current.append(buffer)
        return Self.rms(buffer)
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
