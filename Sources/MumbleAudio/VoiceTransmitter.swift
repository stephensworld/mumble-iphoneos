// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProtocol

/// Wann gesendet wird.
public enum TransmitMode: String, Sendable, Equatable, CaseIterable {
    /// Nur solange die Sprechtaste gedrückt ist.
    case pushToTalk
    /// Sobald die Sprachaktivierung Sprache erkennt.
    case voiceActivation
    /// Ununterbrochen.
    case continuous
}

/// Einstellungen für das Senden.
public struct TransmitSettings: Sendable, Equatable {
    /// Erlaubte Paketlängen in 10-ms-Frames (10, 20, 40, 60 ms).
    public static let allowedFramesPerPacket = [1, 2, 4, 6]

    public var mode: TransmitMode
    /// Opus-Bitrate in Bit/s (6.000 bis 510.000).
    public var bitrate: Int
    /// 10-ms-Frames pro Paket; siehe `allowedFramesPerPacket`.
    public var framesPerPacket: Int
    public var voiceActivation: VoiceActivityDetector.Configuration
    /// Ziel der Pakete: 0 = eigener Kanal, 1…30 = Flüsterziel
    /// (`VoiceTarget`), 31 = Server-Schleife.
    public var target: UInt32

    public init(mode: TransmitMode = .pushToTalk, bitrate: Int = 40_000, framesPerPacket: Int = 2,
                voiceActivation: VoiceActivityDetector.Configuration = .init(),
                target: UInt32 = AudioContext.normal) {
        self.mode = mode
        self.bitrate = bitrate
        self.framesPerPacket = framesPerPacket
        self.voiceActivation = voiceActivation
        self.target = target
    }

    /// Größte Opus-Nutzlast pro Paket; mit Kopf bleibt das Paket unter
    /// der Grenze von 1024 Byte, die Server und Clients annehmen.
    public static let maxPayloadBytes = 1_000

    /// Auf zulässige Werte begrenzt. Die Bitrate wird zudem so begrenzt,
    /// dass ein Paket `maxPayloadBytes` nicht überschreitet.
    public var normalized: TransmitSettings {
        var copy = self
        copy.framesPerPacket = Self.allowedFramesPerPacket.min { abs($0 - framesPerPacket) < abs($1 - framesPerPacket) } ?? 2
        let packetLimit = Self.maxPayloadBytes * 8 * 100 / copy.framesPerPacket
        copy.bitrate = min(510_000, packetLimit, max(6_000, bitrate))
        copy.target = min(31, target)
        return copy
    }

    /// Unterhalb davon wird die Bitrate wegen einer Bandbreitengrenze nicht
    /// weiter gesenkt (wie im Desktop-Client).
    public static let minimumLimitedBitrate = 8_000

    /// Bandbreite im Netz in Bit/s wie im Desktop-Client
    /// (`AudioInput::getNetworkBandwidth`): Opus-Bitrate plus Kopf jedes
    /// Pakets (IPv4 20, UDP 8, Verschlüsselung 4, Typ und Ziel 1,
    /// Frame-Nummer 2, je Frame 1 Byte) mal Pakete pro Sekunde. Über den
    /// Tunnel kommen 12 Byte hinzu (TCP- statt UDP-Kopf).
    public static func networkBandwidth(bitrate: Int, framesPerPacket: Int, tunnel: Bool) -> Int {
        let overhead = 20 + 8 + 4 + 1 + 2 + (tunnel ? 12 : 0) + framesPerPacket
        return overhead * (800 / framesPerPacket) + bitrate
    }

    /// Normalisiert und an die Bandbreitengrenze des Servers
    /// (`ServerSync.max_bandwidth`, Bit/s) angepasst wie
    /// `AudioInput::adjustBandwidth` im Desktop-Client: Passt das Senden
    /// nicht unter die Grenze, werden zuerst die Pakete länger (weniger
    /// Kopf-Overhead), dann sinkt die Bitrate in 1-kbit/s-Schritten bis
    /// höchstens auf `minimumLimitedBitrate`. `nil` oder 0 heißt ohne Grenze.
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

/// Kodiert Mikrofon-Samples zu Audiopaketen.
///
/// Eingang sind 48-kHz-Mono-Samples in beliebig großen Stücken; intern wird
/// in 10-ms-Frames geschnitten. Pro Frame entscheidet der Modus, ob
/// gesendet wird. Wie im Desktop-Client werden `framesPerPacket` Frames zu
/// einem Opus-Paket zusammengefasst, die Frame-Nummer zählt jeden 10-ms-
/// Frame (auch in Pausen) und beginnt nach 5 s Stille wieder bei 0. Endet
/// eine Übertragung, wird der laufende Frame noch kodiert, mit Stille auf
/// die volle Paketlänge aufgefüllt und als Endmarke gesendet; die
/// Auffüllung wird mitgezählt.
///
/// Nicht threadsicher; `VoiceTransmitter` ist die threadsichere Hülle.
public final class VoiceEncoder {
    public enum Event: Sendable, Equatable {
        case packet(AudioPacket)
        /// Beginn (`true`) oder Ende einer eigenen Übertragung.
        case transmitting(Bool)
    }

    /// Frames ohne Senden, nach denen die Frame-Nummer neu beginnt.
    static let counterResetFrames = 500

    /// Eingestellte Werte (normalisiert).
    public private(set) var settings: TransmitSettings
    /// Tatsächlich verwendete Werte: `settings`, angepasst an
    /// `bandwidthLimit` und den Weg (`usesTunnel`).
    public private(set) var effectiveSettings: TransmitSettings
    /// Bandbreitengrenze des Servers in Bit/s (`nil`: keine).
    public private(set) var bandwidthLimit: Int?
    /// Pakete gehen über den TCP-Tunnel (mehr Overhead).
    public private(set) var usesTunnel = false
    /// Sprechtaste (nur im Modus `pushToTalk` wirksam).
    public var pushToTalk = false
    /// Selbst stumm oder vom Server stummgeschaltet: nichts senden.
    public var isMuted = false
    public private(set) var isTransmitting = false
    /// Pegel des letzten Frames in dBFS.
    public var level: Float { vad.level }
    /// Ergebnis der Sprachaktivierung für den letzten Frame.
    public var voiceDetected: Bool { vad.isSpeech }
    public private(set) var frameCounter: UInt64 = 0

    private let encoder: OpusEncoder
    private var vad: VoiceActivityDetector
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
        framesPerPacket = settings.framesPerPacket
        self.settings = settings
        effectiveSettings = settings
        pending.reserveCapacity(MumbleAudioFormat.samplesPerFrame * 2)
        packetBuffer.reserveCapacity(MumbleAudioFormat.samplesPerFrame * 6)
    }

    /// Übernimmt neue Einstellungen. Eine geänderte Paketlänge gilt ab dem
    /// nächsten Paket.
    public func update(_ newSettings: TransmitSettings) {
        let newSettings = newSettings.normalized
        if newSettings.voiceActivation != settings.voiceActivation {
            vad.configuration = newSettings.voiceActivation
        }
        settings = newSettings
        applyLimits()
    }

    /// Setzt die Bandbreitengrenze des Servers (Bit/s; `nil` oder 0: keine).
    public func setBandwidthLimit(_ limit: Int?) {
        let limit = limit.flatMap { $0 > 0 ? $0 : nil }
        guard limit != bandwidthLimit else { return }
        bandwidthLimit = limit
        applyLimits()
    }

    /// Meldet, ob die Pakete über den TCP-Tunnel gehen.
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

    /// Verarbeitet Samples (48 kHz mono) und liefert die entstandenen Pakete
    /// und Zustandswechsel in zeitlicher Reihenfolge.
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

    /// Beendet eine laufende Übertragung sofort (etwa wenn die Aufnahme
    /// stoppt): Gepuffertes wird mit Stille aufgefüllt und als Endmarke
    /// gesendet.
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
            // Letztes Paket auf die übliche Länge auffüllen; die Auffüllung
            // zählt mit, damit die Frame-Nummern lückenlos bleiben.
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

/// Threadsichere Hülle um `VoiceEncoder` für den Aufnahmepfad.
///
/// Die Aufnahme ruft `process(_:)` von ihrer eigenen (seriellen) Queue auf;
/// Einstellungen, Sprechtaste und Stummschaltung dürfen von jedem Thread aus
/// gesetzt werden. Pakete erscheinen in `packets`, Beginn und Ende eigener
/// Übertragungen in `transmitStates`.
public final class VoiceTransmitter: @unchecked Sendable {
    /// Je Strom nur ein Leser; in `MumbleClient` liest der Client beide.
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

    /// Sprechtaste gedrückt (`true`) oder losgelassen.
    public func setPushToTalk(_ pressed: Bool) {
        withLock { encoder.pushToTalk = pressed }
    }

    /// Tatsächlich verwendete Werte nach Bandbreitengrenze und Weg.
    public var effectiveSettings: TransmitSettings { withLock { encoder.effectiveSettings } }

    /// Tatsächlich verwendete Opus-Bitrate in Bit/s.
    public var effectiveBitrate: Int { effectiveSettings.bitrate }

    /// Bandbreitengrenze des Servers in Bit/s (`nil`: keine).
    public var bandwidthLimit: Int? { withLock { encoder.bandwidthLimit } }

    /// Setzt die Bandbreitengrenze des Servers (`ServerSync.max_bandwidth`).
    public func setBandwidthLimit(_ limit: Int?) {
        withLock { encoder.setBandwidthLimit(limit) }
    }

    /// Meldet, ob die Pakete über den TCP-Tunnel gehen.
    public func setUsesTunnel(_ tunnel: Bool) {
        withLock { encoder.setUsesTunnel(tunnel) }
    }

    public var isPushToTalkPressed: Bool { withLock { encoder.pushToTalk } }

    public func setMuted(_ muted: Bool) {
        withLock { encoder.isMuted = muted }
    }

    public var isMuted: Bool { withLock { encoder.isMuted } }

    public var isTransmitting: Bool { withLock { encoder.isTransmitting } }

    /// Pegel des letzten Frames in dBFS, für eine Anzeige.
    public var level: Float { withLock { currentLevel } }

    /// Ergebnis der Sprachaktivierung für den letzten Frame.
    public var voiceDetected: Bool { withLock { encoder.voiceDetected } }

    /// Verarbeitet aufgenommene Samples (48 kHz mono).
    public func process(_ samples: [Float]) {
        let events = withLock {
            let events = encoder.process(samples)
            currentLevel = encoder.level
            return events
        }
        deliver(events)
    }

    /// Beendet eine laufende Übertragung mit Endmarke.
    public func finish() {
        let events = withLock {
            let events = encoder.finish()
            currentLevel = AudioLevel.floor
            return events
        }
        deliver(events)
    }

    /// Beendet die Ausgabeströme endgültig.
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
