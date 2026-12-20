// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Testing
@testable import MumbleAudio

@Suite("Peak limiter")
struct PeakLimiterTests {
    /// Three loud speakers at once (sum about 2.7) through playback mixer
    /// and limiter, rendered offline in 48 kHz mono.
    @Test func sumOfSpeakersStaysBelowFullScale() throws {
        let peak = try renderedPeak(amplitude: 0.9, speakers: 3, preGainDecibels: 0)
        #expect(peak > 0.5)
        #expect(peak <= 1.0)
    }

    /// A quiet speaker gets louder with make-up gain as pre-gain.
    @Test func preGainBoostsQuietSpeech() throws {
        let plain = try renderedPeak(amplitude: 0.05, speakers: 1, preGainDecibels: 0)
        let boosted = try renderedPeak(amplitude: 0.05, speakers: 1, preGainDecibels: 18)
        #expect(abs(plain - 0.05) < 0.01)
        #expect(boosted > 0.3)
        #expect(boosted <= 1.0)
    }

    /// A loud speaker with full boost is still limited.
    @Test func boostedPeaksStayBelowFullScale() throws {
        let peak = try renderedPeak(amplitude: 0.9, speakers: 1, preGainDecibels: 18)
        #expect(peak > 0.5)
        #expect(peak <= 1.0)
    }

    /// Full speaker boost: loud speech, also three speakers at once, never
    /// exceeds full scale, onsets included.
    @Test func speakerTopStaysBelowFullScale() throws {
        let top = PlaybackRoute.speaker.topDecibels
        for (amplitude, speakers) in [(Float(0.9), 1), (0.9, 3), (0.5, 1), (0.05, 1)] {
            let result = try renderedSpeech(amplitude: amplitude, speakers: speakers, preGainDecibels: top)
            #expect(result.peak <= 1.0)
        }
    }

    /// The speaker top makes quiet and medium speech clearly louder than
    /// +18 dB and costs loud speech at most 2 dB (pumping of the limiter).
    @Test func speakerTopIsLouderThanEighteen() throws {
        let top = PlaybackRoute.speaker.topDecibels
        func gainOverEighteen(_ amplitude: Float) throws -> Float {
            let high = try renderedSpeech(amplitude: amplitude, speakers: 1, preGainDecibels: top).rms
            let low = try renderedSpeech(amplitude: amplitude, speakers: 1, preGainDecibels: 18).rms
            return 20 * log10(high / low)
        }
        #expect(try gainOverEighteen(0.05) > 8)
        #expect(try gainOverEighteen(0.1) > 4)
        #expect(try gainOverEighteen(0.2) > 1)
        #expect(try gainOverEighteen(0.9) > -2)
    }

    private func renderedPeak(amplitude: Float, speakers: Int, preGainDecibels: Double) throws -> Float {
        try render(speakers: speakers, preGainDecibels: preGainDecibels, frames: 48_000, skip: 4_800) { index in
            amplitude * sin(2 * .pi * 440 * Float(index) / 48_000)
        }.peak
    }

    /// Speech-like test signal: harmonics of 140 Hz with some noise in
    /// syllables of 4 Hz and pauses, 3 s; peak and RMS over all of it.
    private func renderedSpeech(amplitude: Float, speakers: Int,
                                preGainDecibels: Double) throws -> (peak: Float, rms: Float) {
        var seed: UInt32 = 1
        return try render(speakers: speakers, preGainDecibels: preGainDecibels, frames: 144_000, skip: 0) { index in
            let time = Float(index) / 48_000
            let envelope = max(0, sin(2 * .pi * 4 * time)) * (0.6 + 0.4 * sin(2 * .pi * 0.7 * time))
            var voiced: Float = 0
            for harmonic in 1...8 {
                voiced += sin(2 * .pi * 140 * Float(harmonic) * time + Float(harmonic)) / Float(harmonic)
            }
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.3
            return amplitude * envelope * (voiced / 2.2 + noise)
        }
    }

    /// Renders the signal through playback mixer and limiter offline in
    /// 48 kHz mono; peak and RMS from frame `skip` on.
    private func render(speakers: Int, preGainDecibels: Double, frames: AVAudioFrameCount, skip: AVAudioFrameCount,
                        signal: (Int) -> Float) throws -> (peak: Float, rms: Float) {
        let limiter = try #require(VoiceAudioEngine.makePeakLimiter())
        VoiceAudioEngine.configure(limiter, preGainDecibels: preGainDecibels)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_800)

        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.attach(limiter)
        engine.connect(mixer, to: limiter, fromBus: 0, toBus: 0, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, fromBus: 0, toBus: 0, format: format)

        let tone = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        tone.frameLength = frames
        let samples = try #require(tone.floatChannelData?[0])
        for index in 0..<Int(frames) { samples[index] = signal(index) }
        var players: [AVAudioPlayerNode] = []
        for _ in 0..<speakers {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: mixer, format: format)
            player.scheduleBuffer(tone)
            players.append(player)
        }
        try engine.start()
        for player in players { player.play() }

        let output = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                                   frameCapacity: engine.manualRenderingMaximumFrameCount))
        var peak: Float = 0
        var sum: Double = 0
        var counted = 0
        var rendered: AVAudioFrameCount = 0
        while rendered < frames {
            let status = try engine.renderOffline(engine.manualRenderingMaximumFrameCount, to: output)
            #expect(status == .success)
            let channel = try #require(output.floatChannelData?[0])
            // The sine skips the attack of the limiter at the very beginning.
            if rendered >= skip {
                for index in 0..<Int(output.frameLength) {
                    peak = max(peak, abs(channel[index]))
                    sum += Double(channel[index] * channel[index])
                    counted += 1
                }
            }
            rendered += output.frameLength
        }
        engine.stop()
        return (peak, Float((sum / Double(max(1, counted))).squareRoot()))
    }
}
#endif
