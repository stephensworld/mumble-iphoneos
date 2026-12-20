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
        let limiter = try #require(VoiceAudioEngine.makePeakLimiter())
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
            samples[index] = 0.9 * sin(2 * .pi * 440 * Float(index) / 48_000)
        }
        var players: [AVAudioPlayerNode] = []
        for _ in 0..<3 {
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
        #expect(peak > 0.5)
        #expect(peak <= 1.0)
    }
}
#endif
