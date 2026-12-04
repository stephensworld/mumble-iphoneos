// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Foundation
import os

/// Wiedergabe und Aufnahme über eine gemeinsame `AVAudioEngine`.
///
/// **Wiedergabe:** Jeder Sprecher bekommt einen eigenen `AVAudioPlayerNode`,
/// die Mischung übernimmt der `mainMixerNode`. Die Frames kommen bereits im
/// richtigen Takt aus dem `VoiceReceiver`; hier werden sie nur eingereiht.
///
/// **Aufnahme:** Mit Voice Processing des Systems (Echounterdrückung,
/// Rauschminderung, AGC). Damit die Echounterdrückung die eigene Wiedergabe
/// kennt, laufen Aufnahme und Wiedergabe über dieselbe Engine. Im
/// Echtzeit-Thread wird nur in einen Ringpuffer kopiert (ohne Warten und
/// ohne Allokation); eine serielle Queue holt alle 5 ms ab, wandelt auf
/// 48 kHz mono und übergibt an den Empfänger, z. B.
/// `MumbleClient.processMicrophone(_:)`.
///
/// Audio-Session (iOS): nur Wiedergabe `.playback`; mit Aufnahme
/// `.playAndRecord` im Modus `.voiceChat` mit Bluetooth (HFP über
/// `.allowBluetoothHFP` bzw. vor iOS 18 `.allowBluetooth`, dazu A2DP) und
/// Lautsprecher als Standard. Unterbrechungen (Anruf, Siri) beenden die
/// Aufnahme und melden das über `events`; danach startet die Engine neu,
/// wenn das System es erlaubt. Routen- und Formatwechsel bauen die Engine
/// neu auf.
public actor VoiceAudioEngine {
    public struct Options: Sendable, Equatable {
        /// Voice Processing (Echounterdrückung, Rauschminderung) bei Aufnahme.
        public var voiceProcessing: Bool
        /// Automatische Pegelregelung des Voice Processing.
        public var automaticGainControl: Bool
        /// Aufnahme über einen `AVAudioSinkNode` (kleine Puffer, geringe
        /// Latenz). `false` nimmt einen Tap, der Puffer von etwa 100 ms
        /// liefert, als Ausweg, falls der Sink auf einem Gerät nichts liefert.
        public var lowLatencyCapture: Bool
        /// Ohne Kopfhörer über den Lautsprecher statt über die Hörmuschel.
        public var preferSpeaker: Bool

        public init(voiceProcessing: Bool = true, automaticGainControl: Bool = true,
                    lowLatencyCapture: Bool = true, preferSpeaker: Bool = true) {
            self.voiceProcessing = voiceProcessing
            self.automaticGainControl = automaticGainControl
            self.lowLatencyCapture = lowLatencyCapture
            self.preferSpeaker = preferSpeaker
        }
    }

    /// Meldungen für Anzeige und Protokoll.
    public enum Event: Sendable, Equatable {
        case interruptionBegan
        case interruptionEnded(resumed: Bool)
        /// Audioweg gewechselt (Grund, neuer Ausgang).
        case routeChanged(reason: String, output: String)
        /// Engine nach Format- oder Dienstwechsel neu aufgebaut.
        case rebuilt
        /// Aufnahmeformat der Hardware.
        case captureFormat(sampleRate: Double, channels: Int)
        case error(String)
    }

    /// Wartezeit nach einer Konfigurationsänderung, bevor neu aufgebaut
    /// wird; weitere Änderungen in dieser Zeit fassen sich zusammen.
    public static let configurationChangeDelay: Duration = .milliseconds(300)
    /// Mindestabstand zwischen zwei automatischen Neuaufbauten.
    public static let minimumRebuildInterval: Duration = .seconds(1)
    /// Höchstens so viele automatische Neuaufbauten in `rebuildBurstWindow`;
    /// danach nur noch über `restart()`, damit keine Schleife entsteht.
    public static let maximumRebuildBurst = 3
    public static let rebuildBurstWindow: Duration = .seconds(10)
    /// So lange nach der eigenen Einrichtung (Voice Processing, Start)
    /// gelten Konfigurationsänderungen als selbst ausgelöst.
    static let ownChangeGrace: Duration = .milliseconds(500)

    /// Höchstzahl eingereihter, noch nicht gespielter Puffer pro Sprecher.
    /// Wächst die Warteschlange darüber (Taktdrift), werden Frames verworfen.
    public static let maximumQueuedBuffers = 15

    public nonisolated let events: AsyncStream<Event>
    public let options: Options
    public private(set) var isRunning = false
    public private(set) var isCapturing = false
    /// Letzter Fehler beim Starten, für die Anzeige.
    public private(set) var lastError: String?

    private var engine = AVAudioEngine()
    private let playbackFormat: AVAudioFormat
    private var players: [UInt32: Player] = [:]
    private var consumeTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private let eventContinuation: AsyncStream<Event>.Continuation
    private var capture: CapturePipeline?
    private var captureHandler: (@Sendable ([Float]) -> Void)?
    private var captureStopped: (@Sendable () -> Void)?
    private var sinkNode: AVAudioSinkNode?
    private var volume: Float = 1
    private var interrupted = false
    /// Läuft während der eigenen Einrichtung; der Beobachter prüft ihn
    /// synchron auf dem meldenden Thread.
    private let setupGuard = SetupGuard()
    /// Entprellter Neuaufbau nach einer Konfigurationsänderung.
    private var pendingRebuild: Task<Void, Never>?
    /// Zeitpunkte der automatischen Neuaufbauten (für Mindestabstand und
    /// Begrenzung).
    private var automaticRebuilds: [ContinuousClock.Instant] = []

    /// Markiert die eigene Einrichtung der Engine. Konfigurationsänderungen,
    /// die währenddessen oder kurz danach gemeldet werden (etwa durch
    /// `setVoiceProcessingEnabled`), lösen keinen Neuaufbau aus.
    private final class SetupGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var depth = 0
        private var quietUntil: ContinuousClock.Instant?

        func begin() { lock.lock(); depth += 1; lock.unlock() }

        func end(grace: Duration) {
            lock.lock()
            depth = max(0, depth - 1)
            quietUntil = .now + grace
            lock.unlock()
        }

        var isQuiet: Bool {
            lock.lock()
            defer { lock.unlock() }
            if depth > 0 { return true }
            if let quietUntil, ContinuousClock.now < quietUntil { return true }
            return false
        }
    }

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

    public init(options: Options = Options()) {
        self.options = options
        // Mumble arbeitet durchgehend mit 48 kHz mono.
        playbackFormat = AVAudioFormat(standardFormatWithSampleRate: Double(MumbleAudioFormat.sampleRate),
                                       channels: 1)!
        (events, eventContinuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(32))
    }

    deinit {
        eventContinuation.finish()
    }

    /// Fragt die Mikrofon-Berechtigung ab (beim ersten Mal mit Dialog).
    public static func requestRecordPermission() async -> Bool {
#if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
#else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
#endif
    }

    // MARK: Wiedergabe

    /// Startet die Engine und spielt alle Frames aus `frames` ab, bis
    /// `stop()` aufgerufen wird.
    public func start(playing frames: AsyncStream<DecodedVoiceFrame>) throws {
        observeNotifications()
        try startEngine()
        consumeTask?.cancel()
        consumeTask = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.schedule(frame)
            }
        }
    }

    /// Wechselt die Quelle der Wiedergabe, etwa nach einem Neuaufbau der
    /// Verbindung. Engine, Aufnahme und Audio-Session laufen weiter; das
    /// hält die App im Hintergrund am Leben, während neu verbunden wird.
    /// Die Player der bisherigen Sprecher werden entfernt (die Sitzungs-
    /// nummern gelten nur für eine Verbindung).
    public func replacePlayback(with frames: AsyncStream<DecodedVoiceFrame>) {
        consumeTask?.cancel()
        for session in Array(players.keys) { removeSpeaker(session) }
        consumeTask = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.schedule(frame)
            }
        }
    }

    /// Hält Wiedergabe und Aufnahme an und gibt die Audio-Session frei.
    public func stop() {
        consumeTask?.cancel()
        consumeTask = nil
        stopCaptureInternal(notify: true)
        captureHandler = nil
        captureStopped = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        pendingRebuild?.cancel()
        pendingRebuild = nil
        tearDownGraph()
        engine.stop()
        isRunning = false
        // Sonst bliebe startCapture() nach erneutem start(playing:) am
        // Guard hängen und die Aufnahme liefe nie wieder an.
        isCapturing = false
        interrupted = false
#if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
    }

    /// Gesamtlautstärke der Wiedergabe (0…1).
    public func setVolume(_ volume: Float) {
        self.volume = max(0, min(1, volume))
        engine.mainMixerNode.outputVolume = self.volume
    }

    /// Entfernt den Player eines Sprechers, etwa wenn er den Server verlässt.
    public func removeSpeaker(_ session: UInt32) {
        guard let player = players.removeValue(forKey: session) else { return }
        player.node.stop()
        engine.detach(player.node)
    }

    // MARK: Aufnahme

    /// Startet die Aufnahme. `handler` bekommt 48-kHz-Mono-Samples in
    /// Stücken von einigen Millisekunden, immer von derselben seriellen
    /// Queue. `stopped` wird gerufen, wenn die Aufnahme endet (auch durch
    /// eine Unterbrechung), damit eine laufende Übertragung sauber endet.
    public func startCapture(_ handler: @escaping @Sendable ([Float]) -> Void,
                             stopped: @escaping @Sendable () -> Void = {}) throws {
        observeNotifications()
        captureHandler = handler
        captureStopped = stopped
        guard !isCapturing else { return }
        isCapturing = true
        do {
            try rebuildEngine()
        } catch {
            isCapturing = false
            throw error
        }
    }

    /// Beendet die Aufnahme; die Wiedergabe läuft weiter.
    public func stopCapture() {
        guard isCapturing else { return }
        stopCaptureInternal(notify: true)
        isCapturing = false
        captureHandler = nil
        captureStopped = nil
        try? rebuildEngine()
    }

    // MARK: Intern: Engine

    private func configureSession() throws {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if isCapturing {
            // HFP für Headsets mit Mikrofon, A2DP für reine Wiedergabe.
            var options: AVAudioSession.CategoryOptions = [Self.bluetoothHFP, .allowBluetoothA2DP]
            if self.options.preferSpeaker { options.insert(.defaultToSpeaker) }
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        } else {
            try session.setCategory(.playback, mode: .default, options: [])
        }
        try? session.setPreferredSampleRate(Double(MumbleAudioFormat.sampleRate))
        try? session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
#endif
    }

#if os(iOS)
    /// Bluetooth-Headsets mit Mikrofon (HFP). Ab iOS 18 unter dem neuen
    /// Namen `.allowBluetoothHFP`; `.allowBluetooth` ist abgekündigt.
    private static var bluetoothHFP: AVAudioSession.CategoryOptions {
#if compiler(>=6.2)
        // Den neuen Namen kennt erst das SDK von Xcode 26.
        if #available(iOS 18.0, *) { return .allowBluetoothHFP }
#endif
        // iOS 17: derselbe Wert wie `.allowBluetooth` (0x4), ohne Warnung
        // wegen der Abkündigung.
        return AVAudioSession.CategoryOptions(rawValue: 0x4)
    }
#endif

    private func startEngine() throws {
        setupGuard.begin()
        defer { setupGuard.end(grace: Self.ownChangeGrace) }
        do {
            try configureSession()
            if isCapturing { try setUpCapture() }
            // Zugriff auf den Mixer verbindet ihn mit dem Ausgang.
            engine.mainMixerNode.outputVolume = volume
            engine.prepare()
            try engine.start()
            isRunning = true
            lastError = nil
        } catch {
            isRunning = false
            lastError = error.localizedDescription
            eventContinuation.yield(.error(error.localizedDescription))
            throw error
        }
    }

    /// Baut die Engine neu auf (neues Objekt): nötig, um Voice Processing
    /// ein- oder auszuschalten und nach Format- oder Dienstwechseln.
    private func rebuildEngine() throws {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        stopCaptureInternal(notify: false)
        tearDownGraph()
        engine.stop()
        engine = AVAudioEngine()
        isRunning = false
        // Beobachter hängen am Engine-Objekt; neu anmelden.
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        observeNotifications()
        guard consumeTask != nil || isCapturing else { return }
        try startEngine()
    }

    private func tearDownGraph() {
        for player in players.values {
            player.node.stop()
            engine.detach(player.node)
        }
        players.removeAll()
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
    }

    private func setUpCapture() throws {
        guard let handler = captureHandler else { return }
        // Nie zwei Abnehmer gleichzeitig: Reste einer früheren Einrichtung
        // entfernen.
        stopCaptureInternal(notify: false)
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
        let input = engine.inputNode
        if options.voiceProcessing {
            // Muss vor dem Start geschehen; schaltet auch den Ausgang auf
            // Voice Processing, damit das eigene Echo bekannt ist.
            try input.setVoiceProcessingEnabled(true)
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = options.automaticGainControl
            // Andere Audioquellen nur minimal absenken.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError.noInput
        }
        eventContinuation.yield(.captureFormat(sampleRate: format.sampleRate, channels: Int(format.channelCount)))

        let pipeline = try CapturePipeline(inputSampleRate: format.sampleRate, handler: handler)
        if options.lowLatencyCapture {
            let sink = AVAudioSinkNode(receiverBlock: pipeline.makeSinkBlock())
            engine.attach(sink)
            engine.connect(input, to: sink, format: format)
            sinkNode = sink
        } else {
            input.installTap(onBus: 0, bufferSize: 480, format: format, block: pipeline.makeTapBlock())
        }
        pipeline.start()
        capture = pipeline
    }

    private func stopCaptureInternal(notify: Bool) {
        guard let pipeline = capture else { return }
        capture = nil
        pipeline.stop()
        if !options.lowLatencyCapture { engine.inputNode.removeTap(onBus: 0) }
        if notify { captureStopped?() }
    }

    // MARK: Intern: Wiedergabe

    private func schedule(_ frame: DecodedVoiceFrame) {
        guard !frame.samples.isEmpty, !interrupted else { return }
        if !engine.isRunning {
            // Angehalten (etwa nach einer Unterbrechung ohne Fortsetzung):
            // Frame verwerfen. Steht kein Neuaufbau an, die Engine sauber
            // neu aufbauen – nie nur startEngine(), das bei laufender
            // Aufnahme einen zweiten Sink anhängen würde. Mindestabstand
            // und Höchstzahl wie bei Konfigurationsänderungen.
            guard pendingRebuild == nil, allowAutomaticRebuild() else { return }
            if isCapturing { captureStopped?() }
            guard (try? rebuildEngine()) != nil, engine.isRunning else { return }
            eventContinuation.yield(.rebuilt)
        }
        let player = player(for: frame.session)
        guard player.pending.count < Self.maximumQueuedBuffers else { return }

        let frameCount = AVAudioFrameCount(frame.samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = frameCount
        frame.samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: source.count)
        }

        let pending = player.pending
        pending.increment()
        player.node.scheduleBuffer(buffer, completionHandler: Self.completion(for: pending))
        if !player.node.isPlaying {
            player.node.play()
        }
    }

    /// Außerhalb des Actors erzeugt, damit der Block nicht als
    /// actor-gebunden gilt (er läuft auf einem Thread von AVFoundation).
    private nonisolated static func completion(for pending: PendingCounter) -> @Sendable () -> Void {
        { pending.decrement() }
    }

    private func player(for session: UInt32) -> Player {
        if let existing = players[session] { return existing }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: playbackFormat)
        let player = Player(node: node, pending: PendingCounter())
        players[session] = player
        return player
    }

    // MARK: Intern: Benachrichtigungen

    private func observeNotifications() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // Geräte- oder Formatwechsel hält die Engine an.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: nil, using: Self.configurationHandler(self, guard: setupGuard)))
#if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: nil, using: Self.interruptionHandler(self)))
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: nil, using: Self.routeHandler(self)))
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: nil, using: Self.handler(self) { await $0.mediaServicesReset() }))
#endif
    }

    /// Beobachter-Blöcke entstehen außerhalb des Actors, damit sie nicht
    /// als actor-gebunden gelten; sie laufen auf beliebigen Threads.
    private nonisolated static func handler(
        _ engine: VoiceAudioEngine,
        _ action: @escaping @Sendable (VoiceAudioEngine) async -> Void
    ) -> @Sendable (Notification) -> Void {
        { [weak engine] _ in
            guard let engine else { return }
            Task { await action(engine) }
        }
    }

    /// Verwirft Meldungen aus der eigenen Einrichtung sofort (synchron auf
    /// dem meldenden Thread) und merkt sich, zu welcher Engine die Meldung
    /// gehört, damit verspätete Meldungen einer ersetzten Engine nichts
    /// auslösen.
    private nonisolated static func configurationHandler(
        _ engine: VoiceAudioEngine, guard setupGuard: SetupGuard
    ) -> @Sendable (Notification) -> Void {
        { [weak engine] notification in
            guard !setupGuard.isQuiet, let object = notification.object else { return }
            let id = ObjectIdentifier(object as AnyObject)
            Task { await engine?.configurationChanged(engineID: id) }
        }
    }

#if os(iOS)
    private nonisolated static func interruptionHandler(_ engine: VoiceAudioEngine) -> @Sendable (Notification) -> Void {
        { [weak engine] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            Task { await engine?.interruption(began: type == .began, shouldResume: shouldResume) }
        }
    }

    private nonisolated static func routeHandler(_ engine: VoiceAudioEngine) -> @Sendable (Notification) -> Void {
        { [weak engine] notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
            let output = AVAudioSession.sharedInstance().currentRoute.outputs
                .map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
            Task { await engine?.routeChanged(reason: Self.describe(reason), output: output) }
        }
    }

    private nonisolated static func describe(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .newDeviceAvailable: "neues Gerät"
        case .oldDeviceUnavailable: "Gerät entfernt"
        case .categoryChange: "Kategorie"
        case .override: "Umschaltung"
        case .wakeFromSleep: "Aufwachen"
        case .noSuitableRouteForCategory: "kein passender Weg"
        case .routeConfigurationChange: "Konfiguration"
        default: "unbekannt"
        }
    }

    private func interruption(began: Bool, shouldResume: Bool) {
        if began {
            interrupted = true
            // Die Engine ist bereits angehalten; laufende Übertragung beenden.
            stopCaptureInternal(notify: true)
            for player in players.values { player.node.stop() }
            isRunning = false
            eventContinuation.yield(.interruptionBegan)
        } else {
            interrupted = false
            let resume = shouldResume && (consumeTask != nil || isCapturing)
            if resume { try? rebuildEngine() }
            eventContinuation.yield(.interruptionEnded(resumed: resume && isRunning))
        }
    }

    private func routeChanged(reason: String, output: String) {
        eventContinuation.yield(.routeChanged(reason: reason, output: output))
    }
#endif

    /// Neues Format nach Routenwechsel: Graph mit passendem Aufnahmeformat
    /// neu aufbauen. Entprellt: Mehrere Meldungen kurz hintereinander
    /// führen zu einem Neuaufbau, frühestens `minimumRebuildInterval` nach
    /// dem letzten.
    private func configurationChanged(engineID: ObjectIdentifier) {
        guard engineID == ObjectIdentifier(engine), !setupGuard.isQuiet,
              !interrupted, consumeTask != nil || isCapturing else { return }
        var delay = Self.configurationChangeDelay
        if let last = automaticRebuilds.last {
            let earliest = last + Self.minimumRebuildInterval
            let wait = earliest - ContinuousClock.now
            if wait > delay { delay = wait }
        }
        pendingRebuild?.cancel()
        pendingRebuild = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.rebuildAfterConfigurationChange()
        }
    }

    private func rebuildAfterConfigurationChange() {
        guard !Task.isCancelled else { return }
        pendingRebuild = nil
        guard !interrupted, consumeTask != nil || isCapturing else { return }
        // Läuft die Engine noch, war es keine Änderung, die sie angehalten
        // hat (etwa die eigene Voice-Processing-Aktivierung): nichts tun.
        guard !engine.isRunning else { return }
        guard allowAutomaticRebuild() else { return }
        if isCapturing { captureStopped?() }
        if (try? rebuildEngine()) != nil { eventContinuation.yield(.rebuilt) }
    }

    /// Mindestabstand und Höchstzahl automatischer Neuaufbauten; vermerkt
    /// den Neuaufbau, wenn er erlaubt ist.
    private func allowAutomaticRebuild() -> Bool {
        let now = ContinuousClock.now
        automaticRebuilds.removeAll { now - $0 > Self.rebuildBurstWindow }
        if let last = automaticRebuilds.last, now - last < Self.minimumRebuildInterval { return false }
        guard automaticRebuilds.count < Self.maximumRebuildBurst else {
            if automaticRebuilds.count == Self.maximumRebuildBurst {
                automaticRebuilds.append(now)   // nur einmal melden
                eventContinuation.yield(.error("Audio-Engine wiederholt neu aufgebaut; bitte neu starten"))
            }
            return false
        }
        automaticRebuilds.append(now)
        return true
    }

    private func mediaServicesReset() {
        guard consumeTask != nil || isCapturing else { return }
        if isCapturing { captureStopped?() }
        if (try? rebuildEngine()) != nil { eventContinuation.yield(.rebuilt) }
    }

    /// Mögliche Lösung, nachdem die Aufnahme nicht startete oder nach einer
    /// Unterbrechung ohne automatische Fortsetzung.
    public func restart() throws {
        interrupted = false
        automaticRebuilds.removeAll()
        try rebuildEngine()
    }
}

/// Fehler der Aufnahme.
public enum CaptureError: Error, Sendable, Equatable {
    /// Kein Mikrofon verfügbar (Format ohne Kanäle).
    case noInput
    /// Wandlung auf 48 kHz nicht möglich.
    case converterUnavailable
}

/// Weg der Aufnahme vom Echtzeit-Thread zur Kodierung.
///
/// Der Echtzeit-Thread kopiert Kanal 0 in einen Ringpuffer. Ist die Sperre
/// gerade belegt, wird der Block verworfen statt zu warten. Eine serielle
/// Queue liest alle 5 ms aus, wandelt mit `AVAudioConverter` auf 48 kHz und
/// ruft den Empfänger.
final class CapturePipeline: @unchecked Sendable {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Durch `lock` geschützt.
    private var readIndex = 0
    private var count = 0
    private var dropped = 0

    private let queue = DispatchQueue(label: "MumbleAudio.capture", qos: .userInteractive)
    private var timer: (any DispatchSourceTimer)?
    private let handler: @Sendable ([Float]) -> Void
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(inputSampleRate: Double, handler: @escaping @Sendable ([Float]) -> Void) throws {
        capacity = max(4_096, Int(inputSampleRate))   // 1 s
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        self.handler = handler
        guard let input = AVAudioFormat(standardFormatWithSampleRate: inputSampleRate, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: Double(MumbleAudioFormat.sampleRate), channels: 1)
        else {
            storage.deallocate()
            lock.deallocate()
            throw CaptureError.converterUnavailable
        }
        inputFormat = input
        outputFormat = output
        if inputSampleRate == Double(MumbleAudioFormat.sampleRate) {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: output) else {
                storage.deallocate()
                lock.deallocate()
                throw CaptureError.converterUnavailable
            }
            converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
            self.converter = converter
        }
    }

    deinit {
        storage.deallocate()
        lock.deallocate()
    }

    func start() {
        queue.sync {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            drain()
        }
    }

    // MARK: Echtzeit-Seite

    /// Kopiert Samples in den Ringpuffer; wartet nie.
    private func write(_ source: UnsafePointer<Float>, frames: Int) {
        guard os_unfair_lock_trylock(lock) else {
            dropped &+= 1
            return
        }
        let n = min(frames, capacity - count)
        var writeIndex = (readIndex + count) % capacity
        for i in 0..<n {
            storage[writeIndex] = source[i]
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
        }
        count += n
        if n < frames { dropped &+= 1 }
        os_unfair_lock_unlock(lock)
    }

    /// Block für `AVAudioSinkNode` (läuft im Echtzeit-Thread).
    func makeSinkBlock() -> AVAudioSinkNodeReceiverBlock {
        // Hält die Pipeline, solange der Sink-Knoten besteht.
        { [self] _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            let channels = max(1, Int(first.mNumberChannels))
            let samples = data.assumingMemoryBound(to: Float.self)
            if channels == 1 {
                self.write(samples, frames: Int(frameCount))
            } else {
                // Verschränkt: nur Kanal 0, ohne Zwischenpuffer.
                for frame in 0..<Int(frameCount) {
                    self.write(samples + frame * channels, frames: 1)
                }
            }
            return noErr
        }
    }

    /// Block für `installTap` (läuft auf einem Thread von AVFoundation).
    func makeTapBlock() -> AVAudioNodeTapBlock {
        { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            let stride = buffer.stride
            if stride == 1 {
                self.write(channel, frames: Int(buffer.frameLength))
            } else {
                for frame in 0..<Int(buffer.frameLength) { self.write(channel + frame * stride, frames: 1) }
            }
        }
    }

    // MARK: Queue-Seite

    private func drain() {
        os_unfair_lock_lock(lock)
        let available = count
        var samples = [Float](repeating: 0, count: available)
        for i in 0..<available { samples[i] = storage[(readIndex + i) % capacity] }
        readIndex = (readIndex + available) % capacity
        count = 0
        os_unfair_lock_unlock(lock)
        guard !samples.isEmpty else { return }

        guard let converter else {
            handler(samples)
            return
        }
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let inChannel = inBuffer.floatChannelData?[0]
        else { return }
        inBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { inChannel.update(from: $0.baseAddress!, count: $0.count) }

        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        // Der Block wird nur synchron innerhalb von convert gerufen.
        nonisolated(unsafe) let input = inBuffer
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let outChannel = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 else { return }
        handler(Array(UnsafeBufferPointer(start: outChannel, count: Int(outBuffer.frameLength))))
    }
}
#endif
