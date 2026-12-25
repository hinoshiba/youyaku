import AVFoundation

/// Exercises the production routing and meter with generated PCM only.
/// No microphone, speech service, audio session or network access.
private final class Receiver: SpeechBufferReceiver {
    var received = 0
    func append(_ buffer: AVAudioPCMBuffer) { received += 1 }
}

@main
private enum TestSpeechInputTap {
    static func main() {
        let first = Receiver()
        let second = Receiver()
        let tap = SpeechInputTap(first)
        let mono = makeBuffer(channels: 1, interleaved: false, frames: 32)
        precondition(tap.append(mono) && first.received == 1)
        precondition(tap.takeLevel() != nil)
        tap.rotate(to: second)
        precondition(tap.append(mono) && second.received == 1 && first.received == 1)
        tap.invalidate()
        precondition(tap.takeLevel() == nil)
        let replacement = SpeechInputTap(first)
        tap.rotate(to: first)
        precondition(!tap.append(mono))
        precondition(first.received == 1 && second.received == 1)
        precondition(replacement.append(mono) && first.received == 2)
        replacement.invalidate()
        replacement.invalidate()
        precondition(!replacement.append(mono))

        var cases = 0
        for channels in [1, 2, 4] {
            for interleaved in [false, true] {
                for frames in [0, 1, 7, 31, 256, 1024, 2049] {
                    let buffer = makeBuffer(channels: channels, interleaved: interleaved, frames: frames)
                    let expected = (0..<frames).reduce(0.0) { total, index in
                        let value = Double(sample(index))
                        return total + value * value
                    }
                    let reference = frames == 0 ? 0 : sqrt(expected / Double(frames))
                    precondition(abs(Double(SpeechInputTap.rms(buffer)) - reference) < 0.00001)
                    cases += 1
                }
            }
        }
        for value in [Float.nan, .infinity, -.infinity] {
            mono.floatChannelData![0][0] = value
            precondition(SpeechInputTap.rms(mono) == 0)
        }
        checkVoiceBoundary()
        checkMeterBacklog()
        print("Verified tap rotation, invalidation, \(cases) PCM layouts, non-finite input and voice boundary")
    }

    static func checkMeterBacklog() {
        let start = ContinuousClock.now
        let first = Receiver()
        let second = Receiver()
        let tap = SpeechInputTap(first, lastVoiceAt: start)
        let buffer = makeBuffer(channels: 1, interleaved: false, frames: 1)
        var filtered: CGFloat = 0
        var scheduled = 0
        for i in 0..<512 {
            if i == 128 { tap.rotate(to: second) }
            // One meaningful voice sample surrounded by silence. Changing
            // requests must not lose voice timing or duplicate UI work.
            let value: Float = i == 129 ? 0.5 : 0
            buffer.floatChannelData![0][0] = value
            filtered = filtered * 0.6 + SpeechInputTap.normalizedLevel(value) * 0.4
            if tap.append(buffer, at: start + .milliseconds(i * 20)) { scheduled += 1 }
        }
        precondition(scheduled == 1 && first.received == 128 && second.received == 384)
        precondition(tap.lastVoiceAt == start + .milliseconds(2_580))
        precondition(tap.takeLevel() == filtered && tap.takeLevel() == nil)
        buffer.floatChannelData![0][0] = 0.5
        precondition(tap.append(buffer, at: start + .seconds(11)))
        precondition(!tap.append(buffer, at: start + .seconds(10)))
        precondition(tap.invalidate() == start + .seconds(11))
        precondition(tap.takeLevel() == nil && !tap.append(buffer))
        precondition(second.received == 386)

        // Constant sound still restarts the silence interval even after
        // the displayed value no longer changes.
        let steady = SpeechInputTap(first, lastVoiceAt: start)
        for i in 1...200 {
            _ = steady.append(buffer, at: start + .milliseconds(i))
            _ = steady.takeLevel()
        }
        precondition(!steady.append(buffer, at: start + .seconds(1)))
        precondition(steady.lastVoiceAt == start + .seconds(1))
    }

    // The original left-to-right Float sum controls the silence timer.
    static func checkVoiceBoundary() {
        let cutoff = powf(10, -38.5 / 20)
        for frames in [256, 1024, 4096] {
            let buffer = makeBuffer(channels: 1, interleaved: false, frames: frames)
            for offset in -80...80 {
                let sample = Float(bitPattern: UInt32(Int(cutoff.bitPattern) + offset))
                var sum: Float = 0
                for index in 0..<frames {
                    buffer.floatChannelData![0][index] = sample
                    sum += sample * sample
                }
                let db = 20 * log10(sqrt(sum / Float(frames)))
                let expected = CGFloat((db + 55) / 55) > 0.3
                let norm = SpeechInputTap.normalizedLevel(SpeechInputTap.rms(buffer))
                precondition((norm > SpeechInputTap.voiceThreshold) == expected)
            }
        }
    }

    static func sample(_ index: Int) -> Float { Float((index * 13) % 71 - 35) / 128 }

    static func makeBuffer(channels: Int, interleaved: Bool, frames: Int) -> AVAudioPCMBuffer {
        let tag = [1: kAudioChannelLayoutTag_Mono, 2: kAudioChannelLayoutTag_Stereo,
                   4: kAudioChannelLayoutTag_Quadraphonic][channels]!
        let layout = AVAudioChannelLayout(layoutTag: tag)!
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   interleaved: interleaved, channelLayout: layout)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, frames)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            for index in 0..<frames {
                buffer.floatChannelData![channel][index * buffer.stride] = channel == 0 ? sample(index) : 0.9
            }
        }
        return buffer
    }
}
