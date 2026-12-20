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

    private func renderedPeak(amplitude: Float, speakers: Int, preGainDecibels: Double) throws -> Float {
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

        let frames: AVAudioFrameCount = 48_000
        let tone = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        tone.frameLength = frames
        let samples = try #require(tone.floatChannelData?[0])
        for index in 0..<Int(frames) {
            samples[index] = amplitude * sin(2 * .pi * 440 * Float(index) / 48_000)
        }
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
        var rendered: AVAudioFrameCount = 0
        while rendered < frames {
            let status = try engine.renderOffline(engine.manualRenderingMaximumFrameCount, to: output)
            #expect(status == .success)
            let channel = try #require(output.floatChannelData?[0])
            // Skip the attack of the limiter at the very beginning.
            if rendered >= 4_800 {
                for index in 0..<Int(output.frameLength) { peak = max(peak, abs(channel[index])) }
            }
            rendered += output.frameLength
        }
        engine.stop()
        return peak
    }
}
#endif
