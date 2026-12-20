// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Testing
@testable import MumbleAudio

@Suite("Playback after an engine restart")
struct PlaybackRestartTests {
    /// Players → playback mixer → limiter → main mixer, stopped and started
    /// again like after a configuration change: players do not resume by
    /// themselves, after `play()` the chain sounds again.
    @Test func playersMustBePlayedAgain() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_800)
        let mixer = AVAudioMixerNode()
        let limiter = try #require(VoiceAudioEngine.makePeakLimiter())
        let player = AVAudioPlayerNode()
        for node in [mixer, limiter, player] { engine.attach(node) }
        engine.connect(mixer, to: limiter, fromBus: 0, toBus: 0, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, fromBus: 0, toBus: 0, format: format)
        engine.connect(player, to: mixer, fromBus: 0, toBus: 0, format: format)

        try engine.start()
        player.scheduleBuffer(try tone(format))
        player.play()
        #expect(try renderedPeak(engine) > 0.2)

        engine.stop()
        player.stop()
        try engine.start()
        player.scheduleBuffer(try tone(format))
        #expect(try renderedPeak(engine) == 0)

        player.play()
        #expect(try renderedPeak(engine) > 0.2)
        engine.stop()
    }

    private func tone(_ format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<4_800 { samples[index] = 0.5 * sin(2 * .pi * 440 * Float(index) / 48_000) }
        return buffer
    }

    private func renderedPeak(_ engine: AVAudioEngine) throws -> Float {
        let output = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                                   frameCapacity: engine.manualRenderingMaximumFrameCount))
        _ = try engine.renderOffline(4_800, to: output)
        let channel = try #require(output.floatChannelData?[0])
        return (0..<Int(output.frameLength)).reduce(Float(0)) { max($0, abs(channel[$1])) }
    }
}
#endif
