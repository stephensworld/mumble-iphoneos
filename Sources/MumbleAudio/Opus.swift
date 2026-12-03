// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import COpus

/// Fehler aus libopus.
public struct OpusError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int32

    public var description: String {
        String(cString: opus_strerror(code))
    }
}

/// Feste Audioparameter des Mumble-Sprachkanals.
public enum MumbleAudioFormat {
    /// Abtastrate aller Opus-Streams in Mumble.
    public static let sampleRate = 48_000
    /// 10 ms bei 48 kHz: Zeiteinheit der Frame-Nummern.
    public static let samplesPerFrame = 480
    /// Längstes Opus-Paket: 120 ms.
    public static let maxSamplesPerPacket = 5_760
}

/// Opus-Decoder für einen Sprecher (48 kHz, mono, Float-Ausgabe).
///
/// Nicht threadsicher; jeder Sprecher hat seinen eigenen Decoder.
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

    /// Dekodiert ein Paket zu Samples (bei mehreren Kanälen verschränkt).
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

    /// Verschleiert ein verlorenes Paket (Packet Loss Concealment).
    /// - Parameter samples: Länge der Lücke pro Kanal, Vielfaches von 2,5 ms.
    public func decodeLoss(samples: Int = MumbleAudioFormat.samplesPerFrame) throws -> [Float] {
        let frames = Int32(min(samples, MumbleAudioFormat.maxSamplesPerPacket))
        let count = buffer.withUnsafeMutableBufferPointer { output in
            opus_decode_float(decoder, nil, 0, output.baseAddress!, frames, 0)
        }
        guard count >= 0 else { throw OpusError(code: count) }
        return Array(buffer[0..<(Int(count) * channels)])
    }

    /// Setzt den Zustand zurück, etwa zu Beginn einer neuen Übertragung.
    public func reset() {
        _ = copus_decoder_reset_state(decoder)
    }

    /// Anzahl Samples pro Kanal in einem Paket, ohne es zu dekodieren.
    public static func sampleCount(of packet: [UInt8], sampleRate: Int = MumbleAudioFormat.sampleRate) -> Int? {
        guard !packet.isEmpty else { return nil }
        let count = packet.withUnsafeBufferPointer { input in
            opus_packet_get_nb_samples(input.baseAddress!, Int32(input.count), Int32(sampleRate))
        }
        return count > 0 ? Int(count) : nil
    }
}

/// Opus-Encoder (48 kHz, Float-Eingabe).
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

    /// Bitrate in Bit/s.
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

    /// Kodiert einen Frame. Erlaubte Längen pro Kanal bei 48 kHz: 120, 240,
    /// 480, 960, 1920, 2880 Samples (2,5 bis 60 ms).
    /// - Parameter maxBytes: Obergrenze für die Paketgröße.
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
