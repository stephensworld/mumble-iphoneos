// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import COpus

/// Error from libopus.
public struct OpusError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int32

    public var description: String {
        String(cString: opus_strerror(code))
    }
}

/// Fixed audio parameters of the Mumble voice channel.
public enum MumbleAudioFormat {
    /// Sample rate of all Opus streams in Mumble.
    public static let sampleRate = 48_000
    /// 10 ms at 48 kHz: time unit of the frame numbers.
    public static let samplesPerFrame = 480
    /// Longest Opus packet: 120 ms.
    public static let maxSamplesPerPacket = 5_760
}

/// Opus decoder for one speaker (48 kHz, mono, float output).
///
/// Not thread-safe; every speaker has its own decoder.
public final class OpusDecoder {
    public let sampleRate: Int
    public let channels: Int
    private let decoder: OpaquePointer
    private var buffer: [Float]

    public init(sampleRate: Int = MumbleAudioFormat.sampleRate, channels: Int = 1) throws {
        var error: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(sampleRate), Int32(channels), &error), error == OPUS_OK else {
            throw OpusError(code: error == OPUS_OK ? OPUS_ALLOC_FAIL : error)
        }
        self.decoder = decoder
        self.sampleRate = sampleRate
        self.channels = channels
        buffer = [Float](repeating: 0, count: MumbleAudioFormat.maxSamplesPerPacket * channels)
    }

    deinit {
        opus_decoder_destroy(decoder)
    }

    /// Decodes a packet into samples (interleaved for multiple channels).
    public func decode(_ packet: [UInt8]) throws -> [Float] {
        let maxFrames = Int32(MumbleAudioFormat.maxSamplesPerPacket)
        let count = packet.withUnsafeBufferPointer { input in
            buffer.withUnsafeMutableBufferPointer { output in
                opus_decode_float(decoder, input.baseAddress, Int32(input.count), output.baseAddress!, maxFrames, 0)
            }
        }
        guard count >= 0 else { throw OpusError(code: count) }
        return Array(buffer[0..<(Int(count) * channels)])
    }

    /// Conceals a lost packet (packet loss concealment).
    /// - Parameter samples: length of the gap per channel, a multiple of 2.5 ms.
    public func decodeLoss(samples: Int = MumbleAudioFormat.samplesPerFrame) throws -> [Float] {
        let frames = Int32(min(samples, MumbleAudioFormat.maxSamplesPerPacket))
        let count = buffer.withUnsafeMutableBufferPointer { output in
            opus_decode_float(decoder, nil, 0, output.baseAddress!, frames, 0)
        }
        guard count >= 0 else { throw OpusError(code: count) }
        return Array(buffer[0..<(Int(count) * channels)])
    }

    /// Resets the state, e.g. at the start of a new transmission.
    public func reset() {
        _ = copus_decoder_reset_state(decoder)
    }

    /// Number of samples per channel in a packet, without decoding it.
    public static func sampleCount(of packet: [UInt8], sampleRate: Int = MumbleAudioFormat.sampleRate) -> Int? {
        guard !packet.isEmpty else { return nil }
        let count = packet.withUnsafeBufferPointer { input in
            opus_packet_get_nb_samples(input.baseAddress!, Int32(input.count), Int32(sampleRate))
        }
        return count > 0 ? Int(count) : nil
    }
}

/// Opus encoder (48 kHz, float input).
public final class OpusEncoder {
    public enum Application: Sendable {
        case voip
        case audio
        case restrictedLowDelay

        var rawValue: Int32 {
            switch self {
            case .voip: OPUS_APPLICATION_VOIP
            case .audio: OPUS_APPLICATION_AUDIO
            case .restrictedLowDelay: OPUS_APPLICATION_RESTRICTED_LOWDELAY
            }
        }
    }

    public let sampleRate: Int
    public let channels: Int
    private let encoder: OpaquePointer
    private var buffer = [UInt8](repeating: 0, count: 4_000)

    public init(sampleRate: Int = MumbleAudioFormat.sampleRate, channels: Int = 1,
                application: Application = .voip) throws {
        var error: Int32 = 0
        guard let encoder = opus_encoder_create(Int32(sampleRate), Int32(channels), application.rawValue, &error),
              error == OPUS_OK
        else {
            throw OpusError(code: error == OPUS_OK ? OPUS_ALLOC_FAIL : error)
        }
        self.encoder = encoder
        self.sampleRate = sampleRate
        self.channels = channels
    }

    deinit {
        opus_encoder_destroy(encoder)
    }

    /// Bitrate in bit/s.
    public var bitrate: Int {
        get {
            var value: Int32 = 0
            _ = copus_encoder_get_bitrate(encoder, &value)
            return Int(value)
        }
        set { _ = copus_encoder_set_bitrate(encoder, Int32(newValue)) }
    }

    public func setVBR(_ enabled: Bool) throws {
        try check(copus_encoder_set_vbr(encoder, enabled ? 1 : 0))
    }

    public func setComplexity(_ complexity: Int) throws {
        try check(copus_encoder_set_complexity(encoder, Int32(complexity)))
    }

    public func setSignalVoice() throws {
        try check(copus_encoder_set_signal(encoder, OPUS_SIGNAL_VOICE))
    }

    public func setInbandFEC(_ enabled: Bool, expectedLossPercent: Int = 0) throws {
        try check(copus_encoder_set_inband_fec(encoder, enabled ? 1 : 0))
        try check(copus_encoder_set_packet_loss_perc(encoder, Int32(expectedLossPercent)))
    }

    public func setDTX(_ enabled: Bool) throws {
        try check(copus_encoder_set_dtx(encoder, enabled ? 1 : 0))
    }

    public func reset() {
        _ = copus_encoder_reset_state(encoder)
    }

    /// Encodes one frame. Allowed lengths per channel at 48 kHz: 120, 240,
    /// 480, 960, 1920, 2880 samples (2.5 to 60 ms).
    /// - Parameter maxBytes: upper limit for the packet size.
    public func encode(_ pcm: [Float], maxBytes limit: Int? = nil) throws -> [UInt8] {
        guard !pcm.isEmpty else { throw OpusError(code: OPUS_BAD_ARG) }
        let frameSize = Int32(pcm.count / channels)
        let maxBytes = Int32(min(buffer.count, max(1, limit ?? buffer.count)))
        let count = pcm.withUnsafeBufferPointer { input in
            buffer.withUnsafeMutableBufferPointer { output in
                opus_encode_float(encoder, input.baseAddress!, frameSize, output.baseAddress!, maxBytes)
            }
        }
        guard count >= 0 else { throw OpusError(code: count) }
        return Array(buffer[0..<Int(count)])
    }

    private func check(_ result: Int32) throws {
        guard result == OPUS_OK else { throw OpusError(code: result) }
    }
}
