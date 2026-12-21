// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Testing
@testable import MumbleAudio

@Suite("Capture format after a hardware change")
struct CaptureFormatTests {
    /// The node still reports the format of the last connection (48 kHz),
    /// the hardware switched to 24 kHz: the hardware rate wins.
    @Test func staleNodeRateFollowsHardware() throws {
        let node = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let hardware = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let format = try #require(VoiceAudioEngine.captureFormat(node: node, hardware: hardware))
        #expect(format.sampleRate == 24_000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatFloat32)
    }

    /// Voice processing: hardware with several channels, node mono.
    @Test func keepsNodeChannelLayout() throws {
        let node = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let hardware = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let format = try #require(VoiceAudioEngine.captureFormat(node: node, hardware: hardware))
        #expect(format.sampleRate == 48_000)
        #expect(format.channelCount == 1)
    }

    @Test func unchangedFormatIsReused() throws {
        let node = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let hardware = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        #expect(VoiceAudioEngine.captureFormat(node: node, hardware: hardware) === node)
    }

    @Test func noHardwareMeansNoInput() throws {
        let node = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let hardware = AVAudioFormat()
        #expect(VoiceAudioEngine.captureFormat(node: node, hardware: hardware) == nil)
    }
}
#endif
