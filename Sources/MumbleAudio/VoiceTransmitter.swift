// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProtocol

/// When to transmit.
public enum TransmitMode: String, Sendable, Equatable, CaseIterable {
    /// Only while the push-to-talk button is pressed.
    case pushToTalk
    /// As soon as voice activation detects speech.
    case voiceActivation
    /// Continuously.
    case continuous
}

/// Settings for transmitting.
public struct TransmitSettings: Sendable, Equatable {
    /// Allowed packet lengths in 10 ms frames (10, 20, 40, 60 ms).
    public static let allowedFramesPerPacket = [1, 2, 4, 6]

    public var mode: TransmitMode
    /// Opus bitrate in bit/s (6,000 to 510,000).
    public var bitrate: Int
    /// 10 ms frames per packet; see `allowedFramesPerPacket`.
    public var framesPerPacket: Int
    public var voiceActivation: VoiceActivityDetector.Configuration
    /// Target of the packets: 0 = own channel, 1…30 = whisper target
    /// (`VoiceTarget`), 31 = server loopback.
    public var target: UInt32
    /// Linear gain for the microphone signal before voice activation and
    /// encoder (1: unchanged, 0: silence); see `TransmitVolume`.
    public var inputGain: Float
    /// Equalizer for the microphone signal, in front of `inputGain`
    /// (`TransmitEQ.flat`: unchanged).
    public var equalizer: TransmitEQ

    /// Largest permitted `inputGain` (+24 dB).
    public static let maxInputGain: Float = 16

    public init(mode: TransmitMode = .pushToTalk, bitrate: Int = 40_000, framesPerPacket: Int = 2,
                voiceActivation: VoiceActivityDetector.Configuration = .init(),
                target: UInt32 = AudioContext.normal, inputGain: Float = 1, equalizer: TransmitEQ = .flat) {
        self.mode = mode
        self.bitrate = bitrate
        self.framesPerPacket = framesPerPacket
        self.voiceActivation = voiceActivation
        self.target = target
        self.inputGain = inputGain
        self.equalizer = equalizer
    }

    /// Largest Opus payload per packet; with the header the packet stays below
    /// the limit of 1024 bytes that servers and clients accept.
    public static let maxPayloadBytes = 1_000

    /// Limited to permitted values. The bitrate is additionally limited so
    /// that a packet does not exceed `maxPayloadBytes`.
    public var normalized: TransmitSettings {
        var copy = self
        copy.framesPerPacket = Self.allowedFramesPerPacket.min { abs($0 - framesPerPacket) < abs($1 - framesPerPacket) } ?? 2
        let packetLimit = Self.maxPayloadBytes * 8 * 100 / copy.framesPerPacket
        copy.bitrate = min(510_000, packetLimit, max(6_000, bitrate))
        copy.target = min(31, target)
        copy.inputGain = inputGain.isFinite ? min(Self.maxInputGain, max(0, inputGain)) : 1
        copy.equalizer = equalizer.normalized
        return copy
    }

    /// Below this, the bitrate is not lowered further because of a bandwidth
    /// limit (as in the desktop client).
    public static let minimumLimitedBitrate = 8_000

    /// Network bandwidth in bit/s as in the desktop client
    /// (`AudioInput::getNetworkBandwidth`): Opus bitrate plus the header of
    /// each packet (IPv4 20, UDP 8, encryption 4, type and target 1,
    /// frame number 2, 1 byte per frame) times packets per second. Through
    /// the tunnel, 12 bytes are added (TCP instead of UDP header).
    public static func networkBandwidth(bitrate: Int, framesPerPacket: Int, tunnel: Bool) -> Int {
        let overhead = 20 + 8 + 4 + 1 + 2 + (tunnel ? 12 : 0) + framesPerPacket
        return overhead * (800 / framesPerPacket) + bitrate
    }

    /// Normalized and adapted to the bandwidth limit of the server
    /// (`ServerSync.max_bandwidth`, bit/s) like
    /// `AudioInput::adjustBandwidth` in the desktop client: if transmitting
    /// does not fit under the limit, packets first get longer (less header
    /// overhead), then the bitrate drops in 1 kbit/s steps down to at most
    /// `minimumLimitedBitrate`. `nil` or 0 means no limit.
    public func limited(toBandwidth maxBandwidth: Int?, tunnel: Bool) -> TransmitSettings {
        var copy = normalized
        guard let maxBandwidth, maxBandwidth > 0 else { return copy }
        func bandwidth(_ bitrate: Int, _ frames: Int) -> Int {
            Self.networkBandwidth(bitrate: bitrate, framesPerPacket: frames, tunnel: tunnel)
        }
        guard bandwidth(copy.bitrate, copy.framesPerPacket) > maxBandwidth else { return copy }

        var frames = copy.framesPerPacket
        if frames <= 4 && maxBandwidth <= 32_000 {
            frames = 4
        } else if frames == 1 && maxBandwidth <= 64_000 {
            frames = 2
        } else if frames == 2 && maxBandwidth <= 48_000 {
            frames = 4
        }
        var bitrate = copy.bitrate
        while bitrate > Self.minimumLimitedBitrate && bandwidth(bitrate, frames) > maxBandwidth {
            bitrate -= 1_000
        }
        copy.framesPerPacket = frames
        copy.bitrate = max(bitrate, min(Self.minimumLimitedBitrate, copy.bitrate))
        return copy
    }
}

/// Encodes microphone samples into audio packets.
///
/// Input is 48 kHz mono samples in chunks of any size; internally they are
/// cut into 10 ms frames. For each frame the mode decides whether to
/// transmit. As in the desktop client, `framesPerPacket` frames are combined
/// into one Opus packet, the frame number counts every 10 ms frame (also
/// during pauses) and starts again at 0 after 5 s of silence. When a
/// transmission ends, the current frame is still encoded, padded with
/// silence to the full packet length and sent as an end marker; the
/// padding is counted.
///
/// Not thread-safe; `VoiceTransmitter` is the thread-safe wrapper.
public final class VoiceEncoder {
    public enum Event: Sendable, Equatable {
        case packet(AudioPacket)
        /// Start (`true`) or end of an own transmission.
        case transmitting(Bool)
    }

    /// Frames without transmitting after which the frame number starts anew.
    static let counterResetFrames = 500

    /// Configured values (normalized).
    public private(set) var settings: TransmitSettings
    /// Values actually used: `settings`, adapted to `bandwidthLimit` and
    /// the path (`usesTunnel`).
    public private(set) var effectiveSettings: TransmitSettings
    /// Bandwidth limit of the server in bit/s (`nil`: none).
    public private(set) var bandwidthLimit: Int?
    /// Packets go through the TCP tunnel (more overhead).
    public private(set) var usesTunnel = false
    /// Push-to-talk button (only effective in `pushToTalk` mode).
    public var pushToTalk = false
    /// Self-muted or muted by the server: transmit nothing.
    public var isMuted = false
    public private(set) var isTransmitting = false
    /// Level of the last frame in dBFS.
    public var level: Float { vad.level }
    /// Result of voice activation for the last frame.
    public var voiceDetected: Bool { vad.isSpeech }
    public private(set) var frameCounter: UInt64 = 0

    private let encoder: OpusEncoder
    private var vad: VoiceActivityDetector
    private var equalizer: TransmitEQProcessor
    private var pending: [Float] = []
    private var packetBuffer: [Float] = []
    private var bufferedFrames = 0
    private var silentFrames = 0
    private var framesPerPacket: Int

    public init(settings: TransmitSettings = TransmitSettings()) throws {
        let settings = settings.normalized
        encoder = try OpusEncoder(application: .voip)
        encoder.bitrate = settings.bitrate
        try encoder.setVBR(true)
        vad = VoiceActivityDetector(configuration: settings.voiceActivation)
        equalizer = TransmitEQProcessor(equalizer: settings.equalizer)
        framesPerPacket = settings.framesPerPacket
        self.settings = settings
        effectiveSettings = settings
        pending.reserveCapacity(MumbleAudioFormat.samplesPerFrame * 2)
        packetBuffer.reserveCapacity(MumbleAudioFormat.samplesPerFrame * 6)
    }

    /// Takes over new settings. A changed packet length applies from the
    /// next packet on.
    public func update(_ newSettings: TransmitSettings) {
        let newSettings = newSettings.normalized
        if newSettings.voiceActivation != settings.voiceActivation {
            vad.configuration = newSettings.voiceActivation
        }
        if newSettings.equalizer != settings.equalizer {
            equalizer.setEqualizer(newSettings.equalizer)
        }
        settings = newSettings
        applyLimits()
    }

    /// Sets the bandwidth limit of the server (bit/s; `nil` or 0: none).
    public func setBandwidthLimit(_ limit: Int?) {
        let limit = limit.flatMap { $0 > 0 ? $0 : nil }
        guard limit != bandwidthLimit else { return }
        bandwidthLimit = limit
        applyLimits()
    }

    /// Reports whether the packets go through the TCP tunnel.
    public func setUsesTunnel(_ tunnel: Bool) {
        guard tunnel != usesTunnel else { return }
        usesTunnel = tunnel
        applyLimits()
    }

    private func applyLimits() {
        let effective = settings.limited(toBandwidth: bandwidthLimit, tunnel: usesTunnel)
        if effective.bitrate != effectiveSettings.bitrate { encoder.bitrate = effective.bitrate }
        effectiveSettings = effective
        if bufferedFrames == 0 { framesPerPacket = effective.framesPerPacket }
    }

    /// Processes samples (48 kHz mono) and returns the resulting packets and
    /// state changes in chronological order.
    public func process<C: Collection>(_ samples: C) -> [Event] where C.Element == Float {
        var events: [Event] = []
        let frameSize = MumbleAudioFormat.samplesPerFrame
        if pending.isEmpty && samples.count == frameSize {
            processFrame(Array(samples), into: &events)
            return events
        }
        pending.append(contentsOf: samples)
        var start = 0
        while pending.count - start >= frameSize {
            processFrame(Array(pending[start..<start + frameSize]), into: &events)
            start += frameSize
        }
        pending.removeFirst(start)
        return events
    }

    /// Ends an ongoing transmission immediately (e.g. when recording
    /// stops): buffered data is padded with silence and sent as an end
    /// marker.
    public func finish() -> [Event] {
        pending.removeAll()
        guard isTransmitting else { return [] }
        var events: [Event] = []
        let wasPTT = pushToTalk
        let wasMuted = isMuted
        isMuted = true
        processFrame([Float](repeating: 0, count: MumbleAudioFormat.samplesPerFrame), into: &events)
        isMuted = wasMuted
        pushToTalk = wasPTT
        return events
    }

    private func wantsToTransmit(voice: Bool) -> Bool {
        if isMuted { return false }
        switch settings.mode {
        case .pushToTalk: return pushToTalk
        case .voiceActivation: return voice
        case .continuous: return true
        }
    }

    private func processFrame(_ frame: [Float], into events: inout [Event]) {
        var frame = frame
        equalizer.process(&frame)
        // Before voice activation, so that its threshold sees the level
        // that is actually sent.
        TransmitVolume.apply(gain: settings.inputGain, to: &frame)
        frameCounter += 1
        let voice = vad.process(frame)
        let transmit = wantsToTransmit(voice: voice)

        if transmit {
            silentFrames = 0
        } else {
            silentFrames += 1
            if silentFrames > Self.counterResetFrames && !isTransmitting { frameCounter = 0 }
        }
        guard transmit || isTransmitting else { return }

        if transmit && !isTransmitting {
            isTransmitting = true
            encoder.reset()
            framesPerPacket = effectiveSettings.framesPerPacket
            events.append(.transmitting(true))
        }

        packetBuffer.append(contentsOf: frame)
        bufferedFrames += 1
        guard !transmit || bufferedFrames >= framesPerPacket else { return }

        if bufferedFrames < framesPerPacket {
            // Pad the last packet to the usual length; the padding counts, so
            // that the frame numbers stay without gaps.
            let missing = framesPerPacket - bufferedFrames
            packetBuffer.append(contentsOf: repeatElement(0, count: missing * MumbleAudioFormat.samplesPerFrame))
            bufferedFrames += missing
            frameCounter += UInt64(missing)
        }
        let sequence = frameCounter - UInt64(bufferedFrames)
        let payload = try? encoder.encode(packetBuffer, maxBytes: TransmitSettings.maxPayloadBytes)
        packetBuffer.removeAll(keepingCapacity: true)
        bufferedFrames = 0
        framesPerPacket = effectiveSettings.framesPerPacket

        if let payload {
            events.append(.packet(AudioPacket(
                codec: .opus,
                targetOrContext: settings.target,
                frameNumber: sequence,
                payload: payload,
                isTerminator: !transmit
            )))
        }
        if !transmit {
            isTransmitting = false
            events.append(.transmitting(false))
        }
    }
}

/// Thread-safe wrapper around `VoiceEncoder` for the recording path.
///
/// Recording calls `process(_:)` from its own (serial) queue; settings,
/// push-to-talk and muting may be set from any thread. Packets appear in
/// `packets`, start and end of own transmissions in
/// `transmitStates`.
public final class VoiceTransmitter: @unchecked Sendable {
    /// Only one reader per stream; in `MumbleClient` the client reads both.
    public let packets: AsyncStream<AudioPacket>
    public let transmitStates: AsyncStream<Bool>

    private let lock = NSLock()
    private let encoder: VoiceEncoder
    private let packetContinuation: AsyncStream<AudioPacket>.Continuation
    private let stateContinuation: AsyncStream<Bool>.Continuation
    private var currentLevel: Float = AudioLevel.floor

    public init(settings: TransmitSettings = TransmitSettings()) throws {
        encoder = try VoiceEncoder(settings: settings)
        (packets, packetContinuation) = AsyncStream.makeStream(of: AudioPacket.self,
                                                              bufferingPolicy: .bufferingNewest(200))
        (transmitStates, stateContinuation) = AsyncStream.makeStream(of: Bool.self,
                                                                    bufferingPolicy: .bufferingNewest(16))
    }

    deinit {
        packetContinuation.finish()
        stateContinuation.finish()
    }

    public var settings: TransmitSettings {
        get { withLock { encoder.settings } }
        set { withLock { encoder.update(newValue) } }
    }

    /// Push-to-talk button pressed (`true`) or released.
    public func setPushToTalk(_ pressed: Bool) {
        withLock { encoder.pushToTalk = pressed }
    }

    /// Values actually used after bandwidth limit and path.
    public var effectiveSettings: TransmitSettings { withLock { encoder.effectiveSettings } }

    /// Opus bitrate actually used in bit/s.
    public var effectiveBitrate: Int { effectiveSettings.bitrate }

    /// Bandwidth limit of the server in bit/s (`nil`: none).
    public var bandwidthLimit: Int? { withLock { encoder.bandwidthLimit } }

    /// Sets the bandwidth limit of the server (`ServerSync.max_bandwidth`).
    public func setBandwidthLimit(_ limit: Int?) {
        withLock { encoder.setBandwidthLimit(limit) }
    }

    /// Reports whether the packets go through the TCP tunnel.
    public func setUsesTunnel(_ tunnel: Bool) {
        withLock { encoder.setUsesTunnel(tunnel) }
    }

    public var isPushToTalkPressed: Bool { withLock { encoder.pushToTalk } }

    public func setMuted(_ muted: Bool) {
        withLock { encoder.isMuted = muted }
    }

    public var isMuted: Bool { withLock { encoder.isMuted } }

    public var isTransmitting: Bool { withLock { encoder.isTransmitting } }

    /// Level of the last frame in dBFS, for a display.
    public var level: Float { withLock { currentLevel } }

    /// Result of voice activation for the last frame.
    public var voiceDetected: Bool { withLock { encoder.voiceDetected } }

    /// Processes recorded samples (48 kHz mono).
    public func process(_ samples: [Float]) {
        let events = withLock {
            let events = encoder.process(samples)
            currentLevel = encoder.level
            return events
        }
        deliver(events)
    }

    /// Ends an ongoing transmission with an end marker.
    public func finish() {
        let events = withLock {
            let events = encoder.finish()
            currentLevel = AudioLevel.floor
            return events
        }
        deliver(events)
    }

    /// Finishes the output streams for good.
    public func close() {
        finish()
        packetContinuation.finish()
        stateContinuation.finish()
    }

    private func deliver(_ events: [VoiceEncoder.Event]) {
        for event in events {
            switch event {
            case .packet(let packet): packetContinuation.yield(packet)
            case .transmitting(let active): stateContinuation.yield(active)
            }
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
