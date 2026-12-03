// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol

/// Dekodierte Audiodaten eines Sprechers.
public struct DecodedVoiceFrame: Sendable, Equatable {
    /// Sitzung des Sprechers.
    public var session: UInt32
    /// Mono-Samples (Float, -1…1) mit `sampleRate`.
    public var samples: [Float]
    public var sampleRate: Int
    /// Kontext laut Server (normal, Rufen, Flüstern, Zuhören).
    public var context: UInt32
    /// `true` bei verschleierten (erfundenen) Samples für ein verlorenes Paket.
    public var isConcealed: Bool
    /// Letzter Frame der Übertragung.
    public var isLastFrame: Bool
}

/// Beginn oder Ende einer Übertragung.
public struct TalkStateChange: Sendable, Equatable {
    public var session: UInt32
    public var isTalking: Bool
    /// Kontext der Übertragung (siehe `AudioContext`).
    public var context: UInt32

    public init(session: UInt32, isTalking: Bool, context: UInt32 = AudioContext.normal) {
        self.session = session
        self.isTalking = isTalking
        self.context = context
    }
}

/// Empfang pro Sprecher: Jitterpuffer, Opus-Decoder, Takt.
///
/// Audiopakete kommen mit `receive(_:)` herein (aus UDP oder Tunnel). Ein
/// Takt von 10 ms (`tick()`, im Betrieb über `start()`) holt aus jedem
/// Jitterpuffer, was fällig ist, und gibt die PCM-Daten über `frames` aus.
/// Beginn und Ende von Übertragungen erscheinen in `talkStateChanges`.
public actor VoiceReceiver {
    public nonisolated let frames: AsyncStream<DecodedVoiceFrame>
    public nonisolated let talkStateChanges: AsyncStream<TalkStateChange>

    private let framesContinuation: AsyncStream<DecodedVoiceFrame>.Continuation
    private let talkContinuation: AsyncStream<TalkStateChange>.Continuation
    private let configuration: JitterBuffer.Configuration
    private var speakers: [UInt32: Speaker] = [:]
    private var clockTask: Task<Void, Never>?
    /// Einheiten ohne Pakete, nach denen ein Sprecher entfernt wird (60 s).
    private let idleUnitsBeforeRemoval = 6_000

    /// Pro Sprecher.
    private final class Speaker {
        let decoder: OpusDecoder
        var jitter: JitterBuffer
        /// Bereits ausgegebene, aber laut Takt noch nicht abgespielte Einheiten.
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

    /// - Parameter frameBufferLimit: so viele Frames hält `frames` vor, wenn
    ///   niemand liest; ältere werden verworfen.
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

    /// Sitzungen, für die gerade ein Decoder besteht.
    public var activeSessions: Set<UInt32> { Set(speakers.keys) }

    /// Statistik des Jitterpuffers eines Sprechers.
    public func statistics(for session: UInt32) -> JitterBuffer.Statistics? {
        speakers[session]?.jitter.statistics
    }

    /// Nimmt ein Audiopaket vom Server auf. Nur Opus wird verarbeitet.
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

    /// Endmarke ohne Audiodaten: Ist nichts mehr gepuffert, endet die
    /// Übertragung sofort, sonst nach dem letzten gepufferten Paket.
    private func endOfTransmission(session: UInt32) {
        guard let speaker = speakers[session] else { return }
        speaker.idleUnits = 0
        if speaker.jitter.endTransmission() {
            endTalking(session: session, speaker: speaker)
        }
    }

    /// Ein Takt von 10 ms.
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

    /// Entfernt einen Sprecher (z. B. wenn er den Server verlässt).
    public func removeSpeaker(_ session: UInt32) {
        guard let speaker = speakers.removeValue(forKey: session) else { return }
        endTalking(session: session, speaker: speaker)
    }

    /// Entfernt alle Sprecher.
    public func reset() {
        for session in Array(speakers.keys) { removeSpeaker(session) }
    }

    // MARK: Takt

    /// Startet den 10-ms-Takt. Hinkt der Takt mehr als 200 ms hinterher,
    /// wird er neu ausgerichtet statt nachzuholen.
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

    /// Hält den Takt an.
    public func stop() {
        clockTask?.cancel()
        clockTask = nil
    }

    /// Beendet die Ausgabeströme endgültig.
    public func finish() {
        stop()
        reset()
        framesContinuation.finish()
        talkContinuation.finish()
    }
}
