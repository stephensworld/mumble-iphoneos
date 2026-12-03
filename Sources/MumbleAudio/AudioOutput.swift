// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// Wiedergabe der dekodierten Sprecher über `AVAudioEngine`.
///
/// Jeder Sprecher bekommt einen eigenen `AVAudioPlayerNode`, die Mischung
/// übernimmt der `mainMixerNode`. Die Frames kommen bereits im richtigen
/// Takt aus dem `VoiceReceiver`; hier werden sie nur als Puffer eingereiht.
/// Im Echtzeit-Thread läuft kein eigener Code.
///
/// Auf iOS wird die Audio-Session auf Wiedergabe gestellt (Kategorie
/// `.playback`); für das Senden ab Meilenstein 3 folgt `.playAndRecord`.
public actor AudioOutput {
    /// Höchstzahl eingereihter, noch nicht gespielter Puffer pro Sprecher.
    /// Wächst die Warteschlange darüber (Taktdrift), werden Frames verworfen.
    public static let maximumQueuedBuffers = 15

    private let engine = AVAudioEngine()
    private let format: AVAudioFormat
    private var players: [UInt32: Player] = [:]
    private var consumeTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    public private(set) var isRunning = false
    /// Letzter Fehler beim Starten der Wiedergabe, für die Anzeige.
    public private(set) var lastError: String?

    private struct Player {
        let node: AVAudioPlayerNode
        let pending: PendingCounter
    }

    /// Zähler für eingereihte Puffer; der Abschluss-Callback läuft auf einem
    /// Thread von AVFoundation.
    private final class PendingCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() { lock.lock(); value += 1; lock.unlock() }
        func decrement() { lock.lock(); value = max(0, value - 1); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    public init() {
        // Mumble arbeitet durchgehend mit 48 kHz mono.
        format = AVAudioFormat(standardFormatWithSampleRate: Double(MumbleAudioFormat.sampleRate), channels: 1)!
    }

    /// Richtet die Audio-Session ein, startet die Engine und spielt alle
    /// Frames aus `frames` ab, bis `stop()` aufgerufen wird.
    public func start(playing frames: AsyncStream<DecodedVoiceFrame>) throws {
        try startEngine()
        observeNotifications()
        consumeTask?.cancel()
        consumeTask = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.schedule(frame)
            }
        }
    }

    /// Hält die Wiedergabe an und gibt die Audio-Session frei.
    public func stop() {
        consumeTask?.cancel()
        consumeTask = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for player in players.values {
            player.node.stop()
            engine.detach(player.node)
        }
        players.removeAll()
        engine.stop()
        isRunning = false
#if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
    }

    /// Gesamtlautstärke (0…1).
    public func setVolume(_ volume: Float) {
        engine.mainMixerNode.outputVolume = max(0, min(1, volume))
    }

    /// Entfernt den Player eines Sprechers, etwa wenn er den Server verlässt.
    public func removeSpeaker(_ session: UInt32) {
        guard let player = players.removeValue(forKey: session) else { return }
        player.node.stop()
        engine.detach(player.node)
    }

    // MARK: Intern

    private func startEngine() throws {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try? session.setPreferredSampleRate(Double(MumbleAudioFormat.sampleRate))
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
#endif
        // Zugriff auf den Mixer verbindet ihn mit dem Ausgang.
        _ = engine.mainMixerNode
        engine.prepare()
        do {
            try engine.start()
            isRunning = true
            lastError = nil
        } catch {
            isRunning = false
            lastError = error.localizedDescription
            throw error
        }
    }

    private func schedule(_ frame: DecodedVoiceFrame) {
        guard !frame.samples.isEmpty else { return }
        if !engine.isRunning {
            // Etwa nach einer Unterbrechung: einmal neu starten versuchen.
            guard (try? startEngine()) != nil else { return }
        }
        let player = player(for: frame.session)
        guard player.pending.count < Self.maximumQueuedBuffers else { return }

        let frameCount = AVAudioFrameCount(frame.samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = frameCount
        frame.samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: source.count)
        }

        let pending = player.pending
        pending.increment()
        player.node.scheduleBuffer(buffer) {
            pending.decrement()
        }
        if !player.node.isPlaying {
            player.node.play()
        }
    }

    private func player(for session: UInt32) -> Player {
        if let existing = players[session] { return existing }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        let player = Player(node: node, pending: PendingCounter())
        players[session] = player
        return player
    }

    private func observeNotifications() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // Geräte- oder Formatwechsel hält die Engine an.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: nil) { [weak self] _ in
            Task { await self?.restartAfterInterruption() }
        })
#if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: nil) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let raw, AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            Task { await self?.restartAfterInterruption() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: nil) { [weak self] _ in
            Task { await self?.restartAfterInterruption() }
        })
#endif
    }

    private func restartAfterInterruption() {
        guard consumeTask != nil else { return }
        // Nach einem Konfigurationswechsel sind die Player angehalten; die
        // Verbindungen bleiben bestehen.
        for player in players.values { player.node.stop() }
        if !engine.isRunning {
            try? startEngine()
        }
    }
}
#endif
