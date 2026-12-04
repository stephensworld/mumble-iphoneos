// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol

/// Decoded audio data of one speaker.
public struct DecodedVoiceFrame: Sendable, Equatable {
    /// Session of the speaker.
    public var session: UInt32
    /// Mono samples (float, -1…1) at `sampleRate`.
    public var samples: [Float]
    public var sampleRate: Int
    /// Context according to the server (normal, shout, whisper, listen).
    public var context: UInt32
    /// `true` for concealed (synthesized) samples for a lost packet.
    public var isConcealed: Bool
    /// Last frame of the transmission.
    public var isLastFrame: Bool
}

/// Start or end of a transmission.
public struct TalkStateChange: Sendable, Equatable {
    public var session: UInt32
    public var isTalking: Bool
    /// Context of the transmission (see `AudioContext`).
    public var context: UInt32

    public init(session: UInt32, isTalking: Bool, context: UInt32 = AudioContext.normal) {
        self.session = session
        self.isTalking = isTalking
        self.context = context
    }
}

/// Per-speaker receiving: jitter buffer, Opus decoder, clock.
///
/// Audio packets come in via `receive(_:)` (from UDP or the tunnel). A
/// 10 ms clock (`tick()`, in operation via `start()`) takes from each
/// jitter buffer what is due and outputs the PCM data via `frames`.
/// Start and end of transmissions appear in `talkStateChanges`.
public actor VoiceReceiver {
    public nonisolated let frames: AsyncStream<DecodedVoiceFrame>
    public nonisolated let talkStateChanges: AsyncStream<TalkStateChange>

    private let framesContinuation: AsyncStream<DecodedVoiceFrame>.Continuation
    private let talkContinuation: AsyncStream<TalkStateChange>.Continuation
    private let configuration: JitterBuffer.Configuration
    private var speakers: [UInt32: Speaker] = [:]
    private var clockTask: Task<Void, Never>?
    /// Units without packets after which a speaker is removed (60 s).
    private let idleUnitsBeforeRemoval = 6_000

    /// Per speaker.
    private final class Speaker {
        let decoder: OpusDecoder
        var jitter: JitterBuffer
        /// Units already output but, according to the clock, not yet played.
        var aheadUnits = 0
        var isTalking = false
        var context: UInt32 = AudioContext.normal
        var volume: Float = 1
        var idleUnits = 0

        init(configuration: JitterBuffer.Configuration) throws {
            decoder = try OpusDecoder()
            jitter = JitterBuffer(configuration: configuration)
        }
    }

    /// - Parameter frameBufferLimit: this many frames are kept by `frames` when
    ///   nobody is reading; older ones are discarded.
    public init(configuration: JitterBuffer.Configuration = .init(), frameBufferLimit: Int = 500) {
        self.configuration = configuration
        (frames, framesContinuation) = AsyncStream.makeStream(
            of: DecodedVoiceFrame.self, bufferingPolicy: .bufferingNewest(frameBufferLimit))
        (talkStateChanges, talkContinuation) = AsyncStream.makeStream(
            of: TalkStateChange.self, bufferingPolicy: .bufferingNewest(frameBufferLimit))
    }

    deinit {
        clockTask?.cancel()
        framesContinuation.finish()
        talkContinuation.finish()
    }

    /// Sessions for which a decoder currently exists.
    public var activeSessions: Set<UInt32> { Set(speakers.keys) }

    /// Statistics of a speaker's jitter buffer.
    public func statistics(for session: UInt32) -> JitterBuffer.Statistics? {
        speakers[session]?.jitter.statistics
    }

    /// Takes in an audio packet from the server. Only Opus is processed.
    public func receive(_ packet: AudioPacket) {
        guard packet.codec == .opus else { return }
        if packet.payload.isEmpty {
            if packet.isTerminator { endOfTransmission(session: packet.senderSession) }
            return
        }
        guard let samples = OpusDecoder.sampleCount(of: packet.payload) else { return }
        let speaker: Speaker
        if let existing = speakers[packet.senderSession] {
            speaker = existing
        } else {
            guard let created = try? Speaker(configuration: configuration) else { return }
            speakers[packet.senderSession] = created
            speaker = created
        }
        speaker.idleUnits = 0
        speaker.context = packet.targetOrContext
        speaker.volume = packet.volumeAdjustment ?? 1
        let units = (samples + MumbleAudioFormat.samplesPerFrame - 1) / MumbleAudioFormat.samplesPerFrame
        let ended = speaker.jitter.insert(JitterBuffer.Entry(
            frameNumber: packet.frameNumber,
            payload: packet.payload,
            units: units,
            isTerminator: packet.isTerminator
        ))
        if ended { endTalking(session: packet.senderSession, speaker: speaker) }
    }

    /// End marker without audio data: if nothing is buffered any more, the
    /// transmission ends immediately, otherwise after the last buffered packet.
    private func endOfTransmission(session: UInt32) {
        guard let speaker = speakers[session] else { return }
        speaker.idleUnits = 0
        if speaker.jitter.endTransmission() {
            endTalking(session: session, speaker: speaker)
        }
    }

    /// One clock tick of 10 ms.
    public func tick() {
        for (session, speaker) in speakers {
            speaker.aheadUnits = max(0, speaker.aheadUnits - 1)
            pump(session: session, speaker: speaker)
            if !speaker.isTalking && speaker.jitter.isEmpty {
                speaker.idleUnits += 1
                if speaker.idleUnits >= idleUnitsBeforeRemoval { speakers[session] = nil }
            }
        }
    }

    private func pump(session: UInt32, speaker: Speaker) {
        while speaker.aheadUnits < 1 {
            switch speaker.jitter.pull() {
            case .packet(let entry):
                if !speaker.isTalking {
                    speaker.isTalking = true
                    talkContinuation.yield(TalkStateChange(session: session, isTalking: true, context: speaker.context))
                }
                var samples: [Float]
                var concealed = false
                do {
                    samples = try speaker.decoder.decode(entry.payload)
                } catch {
                    samples = (try? speaker.decoder.decodeLoss(samples: entry.units * MumbleAudioFormat.samplesPerFrame)) ?? []
                    concealed = true
                }
                if speaker.volume != 1 {
                    for i in samples.indices { samples[i] *= speaker.volume }
                }
                emit(session: session, speaker: speaker, samples: samples, concealed: concealed,
                     last: entry.isTerminator)
                speaker.aheadUnits += max(1, samples.count / MumbleAudioFormat.samplesPerFrame)
                if entry.isTerminator {
                    endTalking(session: session, speaker: speaker)
                }
            case .lost:
                let samples = (try? speaker.decoder.decodeLoss()) ?? []
                emit(session: session, speaker: speaker, samples: samples, concealed: true, last: false)
                speaker.aheadUnits += 1
            case .ended:
                endTalking(session: session, speaker: speaker)
                return
            case .silence:
                return
            }
        }
    }

    private func emit(session: UInt32, speaker: Speaker, samples: [Float], concealed: Bool, last: Bool) {
        guard !samples.isEmpty else { return }
        framesContinuation.yield(DecodedVoiceFrame(
            session: session,
            samples: samples,
            sampleRate: MumbleAudioFormat.sampleRate,
            context: speaker.context,
            isConcealed: concealed,
            isLastFrame: last
        ))
    }

    private func endTalking(session: UInt32, speaker: Speaker) {
        guard speaker.isTalking else { return }
        speaker.isTalking = false
        speaker.aheadUnits = 0
        talkContinuation.yield(TalkStateChange(session: session, isTalking: false, context: speaker.context))
    }

    /// Removes a speaker (e.g. when they leave the server).
    public func removeSpeaker(_ session: UInt32) {
        guard let speaker = speakers.removeValue(forKey: session) else { return }
        endTalking(session: session, speaker: speaker)
    }

    /// Removes all speakers.
    public func reset() {
        for session in Array(speakers.keys) { removeSpeaker(session) }
    }

    // MARK: Clock

    /// Starts the 10 ms clock. If the clock lags behind by more than 200 ms,
    /// it is realigned instead of catching up.
    public func start() {
        guard clockTask == nil else { return }
        clockTask = Task { [weak self] in
            let clock = ContinuousClock()
            let period = Duration.milliseconds(10)
            var deadline = clock.now
            while !Task.isCancelled {
                deadline += period
                do { try await clock.sleep(until: deadline, tolerance: .milliseconds(1)) } catch { return }
                if clock.now - deadline > .milliseconds(200) { deadline = clock.now }
                guard let self else { return }
                await self.tick()
            }
        }
    }

    /// Stops the clock.
    public func stop() {
        clockTask?.cancel()
        clockTask = nil
    }

    /// Finishes the output streams for good.
    public func finish() {
        stop()
        reset()
        framesContinuation.finish()
        talkContinuation.finish()
    }
}
