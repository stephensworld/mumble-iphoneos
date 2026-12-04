// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AudioToolbox
import Foundation
import MumbleKit
import Observation
import UserNotifications

/// Zustand der App: Verbindung, Client, Server-Zustand, Audio, Chat.
@MainActor
@Observable
final class AppModel {
    // MARK: Senden

    private(set) var isPushToTalkPressed = false
    /// Eigene Übertragung läuft.
    private(set) var isTransmitting = false
    /// Mikrofonpegel in dBFS.
    private(set) var inputLevel: Float = -96
    private(set) var microphoneAvailable = false
    /// Tatsächlich verwendete Bitrate und Paketlänge nach der
    /// Bandbreitengrenze des Servers (`nil`: nicht verbunden).
    private(set) var effectiveBitrate: Int?
    private(set) var effectivePacketMilliseconds: Int?
    /// Bandbreitengrenze des Servers in Bit/s.
    private(set) var bandwidthLimit: Int?

    var isSelfMuted: Bool { server.ownUser?.isSelfMuted ?? false }
    var isSelfDeafened: Bool { server.ownUser?.isSelfDeafened ?? false }

    // MARK: Anzeige

    private(set) var connectionState: ConnectionState = .idle
    private(set) var server = ServerState()
    private(set) var voiceStatus: VoiceStatus?
    private(set) var certificateFingerprint: String?
    /// Name des verbundenen Servers für Titel und Meldungen.
    private(set) var serverName: String?
    /// Verwendetes Client-Zertifikat (Anzeigename), falls eins gewählt ist.
    private(set) var clientCertificateName: String?
    /// Offene Rückfrage zu einem unbekannten oder geänderten Serverzertifikat.
    private(set) var trustRequest: TrustRequest?
    private(set) var audioError: String?
    /// Geöffneter `mumble://`-Link, den die Serverliste als neuen Eintrag anbietet.
    var incomingLink: MumbleURL?
    /// Fehler beim Lesen eines geöffneten Links, zur Anzeige.
    var linkError: String?
    let log = AppLog()

    // MARK: Chat

    private(set) var messages: [ChatMessage] = []
    /// Ungelesene Nachrichten anderer seit dem letzten Öffnen des Chats.
    private(set) var unreadCount = 0
    /// Chat wird gerade angezeigt (dann zählt nichts als ungelesen).
    var isChatVisible = false {
        didSet { if isChatVisible { unreadCount = 0 } }
    }
    private let maximumMessages = 500

    /// Sitzung aktiv: verbunden, im Aufbau oder beim Wiederverbinden.
    var isSessionActive: Bool { supervisor.isActive }

    var lastDisconnectReason: String? {
        if case .disconnected(let reason) = connectionState { return reason }
        return nil
    }

    /// Wiederverbinden läuft (für die Statuszeile).
    private(set) var reconnectStatus: ReconnectStatus?
    /// Audio nach einer Unterbrechung nicht von selbst fortgesetzt.
    private(set) var isAudioSuspended = false
    /// Aktueller Netzweg (für die Statuszeile).
    private(set) var networkPath: NetworkPathSnapshot?

    struct ReconnectStatus: Equatable {
        /// Laufende Nummer des Versuchs (ab 1).
        let attempt: Int
        /// Zeitpunkt des nächsten Versuchs; `nil` während des Aufbaus oder
        /// beim Warten auf Netz.
        let retryDate: Date?
        let isWaitingForNetwork: Bool
        let reason: String?
    }

    // MARK: Verbindung

    static let reconnectPolicy = ReconnectPolicy(initialDelay: .seconds(1), multiplier: 2, maximumDelay: .seconds(60),
                                                 jitter: 0.2, maximumAttempts: nil,
                                                 stableConnection: .seconds(30), connectTimeout: .seconds(20))

    /// Im Vordergrund wird unbegrenzt neu verbunden. Im Hintergrund endet
    /// das Wiederverbinden nach dieser Zeit: Die Sitzung wird beendet und
    /// die Audio-Session freigegeben, damit die App nicht dauerhaft im
    /// Hintergrund läuft.
    static let backgroundReconnectLimit: Duration = .seconds(10 * 60)

    /// Gemeinsames Modell für App, Kurzbefehle und Systemtasten.
    static let shared = AppModel()

    private var supervisor = ReconnectSupervisor(policy: AppModel.reconnectPolicy)
    private var client: MumbleClient?
    private var output: VoiceAudioEngine?
    /// Aufgaben der aktuellen Verbindung (enden mit jedem Neuaufbau).
    private var tasks: [Task<Void, Never>] = []
    /// Aufgaben der ganzen Sitzung (Audio-Ereignisse, Netzweg).
    private var sessionTasks: [Task<Void, Never>] = []
    /// Start der Audio-Engine; Quellenwechsel warten darauf.
    private var audioStart: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    /// App im Vordergrund (nach `scenePhaseChanged`).
    private var isInForeground = true
    /// Läuft ab, wenn das Wiederverbinden im Hintergrund zu lange dauert.
    private var backgroundReconnectTask: Task<Void, Never>?
    /// Zeitlimit angehalten, solange die Zertifikatsrückfrage offen ist.
    private var isConnectTimeoutPaused = false
    private var pathMonitor: NetworkPathMonitor?
    /// Netzweg beim Aufbau der aktuellen Verbindung.
    private var connectionPath: NetworkPathSnapshot?
    private var trustContinuation: CheckedContinuation<Bool, Never>?
    let trustStore = UserDefaultsCertificateStore()
    /// Die Aufnahme liefert hierhin; zeigt auf den jeweils aktuellen Client.
    private let microphone = MicrophoneTarget()

    /// Daten des verbundenen Eintrags für einen Neuaufbau.
    private var sessionFavorite: ServerFavorite?
    private var sessionPassword: String?
    private var sessionIdentity: StoredIdentity?
    /// Kanal und Stumm/Taub vor dem Verbindungsverlust, nach dem
    /// Wiederverbinden wiederhergestellt.
    private var restoreState: (channelID: UInt32, muted: Bool, deafened: Bool)?

    /// Einmal beim Start der App: Headset-Taste verdrahten,
    /// Systemsprechtaste vorbereiten.
    func appLaunched() {
        hardwareButtons.onPress = { [weak self] in
            _ = self?.togglePushToTalk(source: .headset)
        }
        systemPushToTalk.start()
    }

    /// Verbindet mit einem Eintrag der Serverliste.
    func connect(to favorite: ServerFavorite, password: String?) {
        guard !isSessionActive else { return }
        let favorite = favorite.normalized()
        guard favorite.isValid else {
            log.add("Eintrag unvollständig: \(favorite.validationError ?? "?")")
            return
        }
        // Reste einer vom Server beendeten Verbindung abräumen.
        closeConnection()
        server = ServerState()
        voiceStatus = nil
        certificateFingerprint = nil
        audioError = nil
        messages = []
        unreadCount = 0
        restoreState = nil
        isAudioSuspended = false
        serverName = favorite.displayName
        sessionFavorite = favorite
        sessionPassword = (password?.isEmpty ?? true) ? nil : password
        sessionIdentity = resolveIdentity(hash: favorite.certificateHash ?? AppSettings.defaultCertificateHash)
        clientCertificateName = sessionIdentity?.info.displayName
        log.add("Verbinde mit \(favorite.address) als \(favorite.username)")
        startSessionServices()
        perform(supervisor.handle(.start))
    }

    /// Trennt und beendet die Sitzung (kein Wiederverbinden).
    func disconnect() {
        log.add("Trenne")
        perform(supervisor.handle(.stop))
    }

    /// Wartezeit abkürzen und sofort neu verbinden.
    func reconnectNow() {
        guard case .waitingToRetry = supervisor.phase else { return }
        log.add("Neuer Versuch auf Wunsch")
        perform(supervisor.handle(.retryTimerFired))
    }

    // MARK: Sitzung: Zustandsautomat ausführen

    private func perform(_ actions: [ReconnectSupervisor.Action]) {
        for action in actions {
            switch action {
            case .connect(let attempt):
                openConnection(attempt: attempt)
            case .closeConnection:
                closeConnection()
            case .scheduleRetry(let delay):
                retryTask?.cancel()
                log.add(String(format: "Neuer Versuch in %.1f s", Double(delay.components.seconds)
                               + Double(delay.components.attoseconds) / 1e18))
                retryTask = Task {
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled else { return }
                    self.retryTask = nil
                    self.perform(self.supervisor.handle(.retryTimerFired))
                }
            case .cancelRetry:
                retryTask?.cancel()
                retryTask = nil
            case .scheduleConnectTimeout(let timeout):
                startConnectTimeout(timeout)
            case .cancelConnectTimeout:
                connectTimeoutTask?.cancel()
                connectTimeoutTask = nil
                isConnectTimeoutPaused = false
            case .finish(let cause):
                endSession(cause)
            }
        }
        updateReconnectStatus()
        updateBackgroundReconnectLimit()
    }

    /// Stellt oder löscht die Frist für das Wiederverbinden im Hintergrund.
    private func updateBackgroundReconnectLimit() {
        guard !isInForeground, supervisor.isReconnecting else {
            backgroundReconnectTask?.cancel()
            backgroundReconnectTask = nil
            return
        }
        guard backgroundReconnectTask == nil else { return }
        backgroundReconnectTask = Task {
            do { try await Task.sleep(for: Self.backgroundReconnectLimit) } catch { return }
            guard !Task.isCancelled else { return }
            self.backgroundReconnectTask = nil
            self.giveUpReconnectingInBackground()
        }
    }

    /// Frist im Hintergrund abgelaufen: Sitzung beenden (gibt die
    /// Audio-Session frei), als getrennt anzeigen und benachrichtigen.
    private func giveUpReconnectingInBackground() {
        guard !isInForeground, supervisor.isReconnecting else { return }
        let minutes = Int(Self.backgroundReconnectLimit.components.seconds / 60)
        let reason = "Getrennt: im Hintergrund nach \(minutes) Minuten keine Verbindung"
        log.add("Wiederverbinden im Hintergrund aufgegeben")
        perform(supervisor.handle(.stop))
        connectionState = .disconnected(reason: reason)
        notifyDisconnected(reason)
    }

    /// Mitteilung, dass die Sitzung im Hintergrund beendet wurde. Vorläufige
    /// Erlaubnis (ohne Rückfrage): erscheint still in der Mitteilungszentrale.
    private func notifyDisconnected(_ reason: String) {
        let title = serverName ?? "Mumble"
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) == true else {
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = reason
            let request = UNNotificationRequest(identifier: "disconnected", content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    /// Stellt das Zeitlimit für den Verbindungsaufbau. Während einer
    /// Rückfrage zum Serverzertifikat ruht es (siehe `requestTrust`).
    private func startConnectTimeout(_ timeout: Duration) {
        connectTimeoutTask?.cancel()
        isConnectTimeoutPaused = false
        connectTimeoutTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled else { return }
            self.connectTimeoutTask = nil
            self.log.add("Zeitüberschreitung beim Verbinden")
            self.perform(self.supervisor.handle(.connectTimedOut))
        }
    }

    private func updateReconnectStatus() {
        let reason = supervisor.lastCause.map(Self.describe)
        switch supervisor.phase {
        case .waitingToRetry(let attempt, let delay):
            let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
            reconnectStatus = ReconnectStatus(attempt: attempt, retryDate: Date(timeIntervalSinceNow: seconds),
                                              isWaitingForNetwork: false, reason: reason)
        case .waitingForNetwork(let attempt):
            reconnectStatus = ReconnectStatus(attempt: attempt, retryDate: nil, isWaitingForNetwork: true, reason: reason)
        case .connecting(let attempt) where attempt > 0:
            reconnectStatus = ReconnectStatus(attempt: attempt, retryDate: nil, isWaitingForNetwork: false, reason: reason)
        default:
            reconnectStatus = nil
        }
    }

    /// Netzbeobachtung und Audio-Ereignisse für die ganze Sitzung.
    private func startSessionServices() {
        guard pathMonitor == nil else { return }
        let monitor = NetworkPathMonitor()
        pathMonitor = monitor
        sessionTasks.append(Task {
            for await path in monitor.updates {
                self.networkPathChanged(path)
            }
        })
        let output = VoiceAudioEngine(options: AppSettings.audioOptions)
        self.output = output
        sessionTasks.append(Task {
            for await event in output.events {
                self.logAudioEvent(event)
            }
        })
        let microphone = self.microphone
        let start = Task {
            do {
                await output.setVolume(AppSettings.playbackVolume)
                // Zunächst ohne Quelle; replacePlayback hängt die Wiedergabe
                // an den jeweiligen Client.
                try await output.start(playing: AsyncStream<DecodedVoiceFrame> { $0.finish() })
                self.log.add("Audioausgabe gestartet")
            } catch {
                self.audioError = error.localizedDescription
                self.log.add("Audioausgabe fehlgeschlagen: \(error.localizedDescription)")
            }
        }
        audioStart = start
        sessionTasks.append(Task {
            await start.value
            await self.startMicrophone(engine: output, microphone: microphone)
        })
        hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk, title: serverName ?? "Mumble",
                               subtitle: nil)
        systemPushToTalk.sessionStarted(name: serverName ?? "Mumble")
    }

    /// Beendet die Sitzung: Client, Netzbeobachtung, Audio.
    private func endSession(_ cause: DisconnectCause) {
        closeConnection()
        for task in sessionTasks { task.cancel() }
        sessionTasks.removeAll()
        pathMonitor?.cancel()
        pathMonitor = nil
        networkPath = nil
        connectionPath = nil
        retryTask?.cancel()
        retryTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isConnectTimeoutPaused = false
        backgroundReconnectTask?.cancel()
        backgroundReconnectTask = nil
        restoreState = nil
        isAudioSuspended = false
        hardwareButtons.update(enabled: false, title: "", subtitle: nil)
        systemPushToTalk.sessionEnded()
        audioStart = nil
        if let output {
            self.output = nil
            Task { await output.stop() }
        }
        if cause == .requested {
            connectionState = .disconnected(reason: nil)
        } else {
            let reason = Self.describe(cause)
            log.add("Sitzung beendet: \(reason)")
            if case .disconnected(let existing) = connectionState, existing != nil {
                // Text des Clients behalten (etwa die Ablehnung des Servers).
            } else {
                connectionState = .disconnected(reason: reason)
            }
        }
    }

    /// Legt einen neuen Client an und verbindet. Die Audio-Engine läuft
    /// weiter; Wiedergabe und Aufnahme wechseln auf den neuen Client.
    private func openConnection(attempt: Int) {
        closeConnection()
        guard let favorite = sessionFavorite else { return }
        connectionPath = networkPath
        connectionState = .connecting
        if attempt > 0 { log.add("Verbinde neu (Versuch \(attempt))") }

        var configuration = ClientConfiguration(
            username: favorite.username,
            password: sessionPassword,
            tokens: favorite.accessTokens,
            release: "Mumble für iOS (MumbleKit-Swift)",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        configuration.pingInterval = .seconds(5)
        // Tote Verbindung nach einem Netzwechsel früh erkennen (der Server
        // selbst wartet 30 s).
        configuration.pingTimeout = .seconds(20)

        // Wie Desktop-Mumble: vom System bestätigte Zertifikate sofort,
        // sonst einmal nachfragen und die Entscheidung pro Host:Port merken.
        let trust = ServerTrustPolicy.trustOnFirstUse(store: trustStore) { [weak self] chain, previous in
            await self?.requestTrust(for: chain, previousFingerprint: previous) ?? false
        }
        let client = MumbleClient.network(host: favorite.host, port: favorite.port, configuration: configuration,
                                          identity: sessionIdentity?.identity, trustPolicy: trust)
        self.client = client
        client.transmitSettings = AppSettings.transmitSettings
        microphone.client = client
        latch.releaseAll()
        applyLatch()
        isTransmitting = false
        if let output {
            // Erst nach dem Start der Engine, sonst überschriebe start()
            // die neue Quelle.
            let started = audioStart
            Task {
                await started?.value
                await output.replacePlayback(with: client.voiceFrames)
            }
        }

        tasks.append(Task {
            for await state in client.connectionStates {
                if case .disconnected = state {
                    let cause = await client.disconnectCause ?? .connectionLost(nil)
                    self.connectionEnded(client, state: state, cause: cause)
                } else {
                    self.connectionStateChanged(client, state: state)
                }
            }
        })
        tasks.append(Task {
            for await snapshot in await client.session.snapshots() {
                guard self.client === client else { return }
                self.server = snapshot
            }
        })
        tasks.append(Task {
            for await event in await client.session.events() {
                guard self.client === client else { return }
                self.handle(event)
            }
        })
        tasks.append(Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, self.client === client else { return }
                let status = await client.voiceStatus()
                if status.path != self.voiceStatus?.path {
                    self.log.add("Sprachweg: \(Self.describe(status.path))")
                }
                self.voiceStatus = status
            }
        })
        tasks.append(Task {
            // Pegel und Sendezustand etwa 20-mal pro Sekunde. (Die Ströme des
            // Transmitters liest der Client selbst.)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                self.inputLevel = client.transmitter.level
                let active = client.transmitter.isTransmitting
                if active != self.isTransmitting {
                    self.isTransmitting = active
                    self.systemPushToTalk.transmittingChanged(active)
                }
                let effective = client.effectiveTransmitSettings
                if effective.bitrate != self.effectiveBitrate { self.effectiveBitrate = effective.bitrate }
                let packetMs = effective.framesPerPacket * 10
                if packetMs != self.effectivePacketMilliseconds { self.effectivePacketMilliseconds = packetMs }
                let limit = client.transmitter.bandwidthLimit
                if limit != self.bandwidthLimit { self.bandwidthLimit = limit }
            }
        })
        tasks.append(Task {
            do {
                try await client.connect()
            } catch {
                self.log.add("Verbindung fehlgeschlagen: \(error)")
            }
        })
    }

    /// Client-Identität aus dem Schlüsselbund.
    private func resolveIdentity(hash: String?) -> StoredIdentity? {
        guard let hash else { return nil }
        do {
            if let identity = try IdentityKeychain.identity(hash: hash) {
                log.add("Client-Zertifikat: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                return identity
            }
            log.add("Client-Zertifikat \(hash) nicht gefunden, verbinde ohne")
        } catch {
            log.add("Schlüsselbund nicht lesbar: \(error)")
        }
        return nil
    }

    // MARK: Einstellungen

    /// Nach einer Änderung in den Einstellungen: Sendewerte, Lautstärke,
    /// Headset-Taste und Zeitgrenze auf die laufende Sitzung anwenden.
    /// Audiooptionen wirken beim nächsten Verbinden.
    func settingsChanged() {
        let settings = AppSettings.transmitSettings
        if settings.mode != .pushToTalk, latch.releaseAll() { applyLatch() }
        latch.timeLimit = AppSettings.transmitTimeLimit
        scheduleLatchExpiry()
        client?.transmitSettings = settings
        if let output {
            let volume = AppSettings.playbackVolume
            Task { await output.setVolume(volume) }
        }
        if isSessionActive {
            hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk, title: currentChannelTitle,
                                   subtitle: serverName)
        }
    }

    // MARK: Senden

    /// Sprechtaste aus allen Quellen (Bildschirm, Headset, Kurzbefehl,
    /// Systemknopf).
    private var latch = PushToTalkLatch(timeLimit: AppSettings.transmitTimeLimit)
    private var latchExpiryTask: Task<Void, Never>?
    let hardwareButtons = HardwareButtonPushToTalk()
    let systemPushToTalk = SystemPushToTalk()

    /// Sprechtaste gedrückt halten (`true`) oder loslassen.
    func setPushToTalk(_ pressed: Bool, source: PushToTalkLatch.Source = .screen) {
        if pressed {
            guard canTransmitWithButton(source: source) else { return }
            latch.press(source)
        } else {
            latch.release(source)
        }
        applyLatch()
    }

    /// Senden ein- oder ausschalten (Headset-Taste, Kurzbefehl). Liefert
    /// eine kurze Rückmeldung für Kurzbefehl und Protokoll.
    @discardableResult
    func togglePushToTalk(source: PushToTalkLatch.Source) -> String {
        guard connectionState == .connected else { return "Nicht verbunden" }
        guard AppSettings.transmitMode == .pushToTalk else {
            return "Sendemodus ist nicht „Sprechtaste“"
        }
        if !latch.isActive {
            guard canTransmitWithButton(source: source) else {
                return microphoneAvailable ? "Stumm geschaltet" : "Mikrofon nicht verfügbar"
            }
        }
        latch.toggle(source)
        applyLatch()
        let text = latch.isActive ? "Senden ein" : "Senden aus"
        log.add("\(text) (\(Self.describe(source)))")
        return text
    }

    /// Beendet jede Übertragung über die Sprechtaste.
    func stopPushToTalk() {
        if latch.releaseAll() { applyLatch() }
    }

    private func canTransmitWithButton(source: PushToTalkLatch.Source) -> Bool {
        connectionState == .connected && microphoneAvailable && !isSelfMuted
            && AppSettings.transmitMode == .pushToTalk
    }

    private func applyLatch() {
        let active = latch.isActive
        if active != isPushToTalkPressed { isPushToTalkPressed = active }
        client?.setTransmitting(active)
        scheduleLatchExpiry()
    }

    /// Zeitgrenze für umschaltende Quellen überwachen.
    private func scheduleLatchExpiry() {
        latchExpiryTask?.cancel()
        latchExpiryTask = nil
        guard let deadline = latch.deadline else { return }
        latchExpiryTask = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            guard self.latch.expire() else { return }
            self.log.add("Senden nach Zeitgrenze beendet")
            self.applyLatch()
        }
    }

    func toggleSelfMute() {
        guard let client else { return }
        let muted = !isSelfMuted
        Task {
            do { try await client.setSelfMute(muted) } catch { self.log.add("Stumm fehlgeschlagen: \(error)") }
        }
    }

    func toggleSelfDeaf() {
        guard let client else { return }
        let deafened = !isSelfDeafened
        Task {
            do { try await client.setSelfDeaf(deafened) } catch { self.log.add("Taub fehlgeschlagen: \(error)") }
        }
    }

    private func startMicrophone(engine: VoiceAudioEngine, microphone: MicrophoneTarget) async {
        guard await VoiceAudioEngine.requestRecordPermission() else {
            log.add("Keine Mikrofon-Berechtigung: nur Empfang (Einstellungen > Datenschutz > Mikrofon)")
            audioError = "Keine Mikrofon-Berechtigung"
            return
        }
        do {
            try await engine.startCapture({ samples in
                microphone.process(samples)
            }, stopped: {
                microphone.endTransmission()
            })
            microphoneAvailable = true
            let options = AppSettings.audioOptions
            log.add("Aufnahme gestartet (Voice Processing \(options.voiceProcessing ? "an" : "aus"), "
                    + "\(options.lowLatencyCapture ? "Sink" : "Tap"))")
        } catch {
            audioError = error.localizedDescription
            log.add("Aufnahme fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func logAudioEvent(_ event: VoiceAudioEngine.Event) {
        switch event {
        case .interruptionBegan:
            log.add("Audio unterbrochen")
            stopPushToTalk()
        case .interruptionEnded(let resumed):
            isAudioSuspended = !resumed
            log.add(resumed ? "Audio nach Unterbrechung fortgesetzt"
                    : "Unterbrechung beendet, Audio angehalten (wird im Vordergrund fortgesetzt)")
        case .routeChanged(let reason, let output):
            log.add("Audioweg: \(reason) → \(output)")
        case .rebuilt:
            isAudioSuspended = false
            log.add("Audio-Engine neu aufgebaut")
        case .captureFormat(let rate, let channels):
            log.add("Mikrofon: \(Int(rate)) Hz, \(channels) Kanal/Kanäle")
        case .error(let message):
            audioError = message
            log.add("Audiofehler: \(message)")
        }
    }

    /// Audio nach einer Unterbrechung ohne automatische Fortsetzung
    /// wieder starten (Knopf oder Rückkehr in den Vordergrund).
    func resumeAudio() {
        guard let output else { return }
        Task {
            do {
                try await output.restart()
                self.isAudioSuspended = false
                self.audioError = nil
                self.log.add("Audio fortgesetzt")
            } catch {
                self.audioError = error.localizedDescription
                self.log.add("Audio nicht fortsetzbar: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Vordergrund und Hintergrund

    /// Die App kommt in den Vordergrund oder geht in den Hintergrund.
    func scenePhaseChanged(isActive: Bool) {
        isInForeground = isActive
        updateBackgroundReconnectLimit()
        guard isSessionActive else { return }
        log.add(isActive ? "Vordergrund" : "Hintergrund")
        guard isActive, let output else { return }
        let started = audioStart
        Task {
            // Steht die Engine (Unterbrechung ohne Fortsetzung), jetzt
            // wieder starten; im Vordergrund darf die App das immer.
            await started?.value
            let running = await output.isRunning
            if self.isAudioSuspended || !running {
                self.resumeAudio()
            }
        }
        // Wartet ein Versuch, nicht bis zum Ablauf warten.
        reconnectNow()
    }

    // MARK: Netzweg

    private func networkPathChanged(_ path: NetworkPathSnapshot) {
        let previous = networkPath
        networkPath = path
        if previous?.summary != path.summary { log.add("Netz: \(path.summary)") }
        let reference = connectionPath ?? previous
        let requiresReconnect = reference.map { path.requiresReconnect(from: $0) } ?? false
        if requiresReconnect, supervisor.phase == .connected {
            log.add("Netzwechsel, verbinde neu")
            rememberRestoreState()
        }
        perform(supervisor.handle(.network(available: path.isSatisfied, requiresReconnect: requiresReconnect)))
    }

    // MARK: Chat und Aktionen

    /// Sendet eine Textnachricht und nimmt sie in den Verlauf auf.
    func sendText(_ text: String, to target: TextMessageTarget) {
        guard let client else { return }
        Task {
            do {
                let message = try await client.sendTextMessage(text, to: target)
                self.append(message)
            } catch ClientError.messageTooLong(let limit) {
                self.log.add("Nachricht zu lang (höchstens \(limit) Zeichen)")
                self.append(self.notice("Nachricht nicht gesendet: länger als \(limit) Zeichen"))
            } catch {
                self.log.add("Nachricht nicht gesendet: \(error)")
                self.append(self.notice("Nachricht nicht gesendet: \(error)"))
            }
        }
    }

    /// Fordert die Beschreibung eines Kanals an, wenn sie nur als Hash bekannt ist.
    func loadDescription(of channel: Channel) {
        guard let client, channel.description == nil, channel.descriptionHash != nil else { return }
        Task { try? await client.requestChannelDescription(channel.id) }
    }

    /// Registriert den eigenen Benutzer mit dem aktuellen Zertifikat.
    func registerSelf() {
        guard let client else { return }
        log.add("Registriere \(server.ownUser?.name ?? "")")
        Task {
            do { try await client.registerSelf() } catch { self.log.add("Registrieren fehlgeschlagen: \(error)") }
        }
    }

    func join(_ channel: Channel) {
        guard let client, channel.id != server.ownUser?.channelID else { return }
        log.add("Wechsle in Kanal \(channel.name) (\(channel.id))")
        Task {
            do {
                try await client.joinChannel(channel.id)
            } catch {
                self.log.add("Kanalwechsel fehlgeschlagen: \(error)")
            }
        }
    }

    private func append(_ message: ChatMessage) {
        messages.append(message)
        if messages.count > maximumMessages { messages.removeFirst(messages.count - maximumMessages) }
        if !message.isOwn && !isChatVisible { unreadCount += 1 }
    }

    /// Hinweis im Chat (vom Programm, nicht vom Server).
    private func notice(_ text: String) -> ChatMessage {
        ChatMessage(senderSession: nil, senderName: serverName ?? "Server", text: text, html: text,
                    kind: .server, isOwn: false)
    }

    // MARK: Serverzertifikat

    struct TrustRequest: Identifiable {
        let id = UUID()
        let chain: ServerCertificateChain
        /// Bisher für Host:Port gespeicherter Fingerabdruck, wenn das
        /// Zertifikat sich geändert hat.
        let previousFingerprint: String?
    }

    /// Zeigt den Dialog und wartet auf „Vertrauen“ oder „Abbrechen“.
    private func requestTrust(for chain: ServerCertificateChain, previousFingerprint: String?) async -> Bool {
        log.add("Serverzertifikat nicht vom System bestätigt (\(chain.systemTrustError ?? "?")), SHA-256 \(chain.sha256Fingerprint ?? "?")")
        answerTrust(false)
        // Die Zeit bis zur Entscheidung zählt nicht zum Verbindungsaufbau.
        if connectTimeoutTask != nil {
            connectTimeoutTask?.cancel()
            connectTimeoutTask = nil
            isConnectTimeoutPaused = true
        }
        return await withCheckedContinuation { continuation in
            trustContinuation = continuation
            trustRequest = TrustRequest(chain: chain, previousFingerprint: previousFingerprint)
        }
    }

    func answerTrust(_ trusted: Bool) {
        let continuation = trustContinuation
        trustContinuation = nil
        if trustRequest != nil {
            log.add(trusted ? "Zertifikat vertraut" : "Zertifikat abgelehnt")
        }
        trustRequest = nil
        continuation?.resume(returning: trusted)
        // Nach der Entscheidung beginnt das Zeitlimit von vorn.
        if isConnectTimeoutPaused {
            isConnectTimeoutPaused = false
            if case .connecting = supervisor.phase {
                startConnectTimeout(supervisor.policy.connectTimeout)
            }
        }
    }

    /// Beendet die Aufgaben der aktuellen Verbindung und trennt den Client.
    /// Audio-Engine und Netzbeobachtung laufen weiter.
    private func closeConnection() {
        answerTrust(false)
        let client = self.client
        for task in tasks { task.cancel() }
        tasks.removeAll()
        self.client = nil
        microphone.client = nil
        if latch.releaseAll() { latchExpiryTask?.cancel() }
        isPushToTalkPressed = false
        isTransmitting = false
        inputLevel = -96
        effectiveBitrate = nil
        effectivePacketMilliseconds = nil
        bandwidthLimit = nil
        guard let client else { return }
        Task {
            client.setTransmitting(false)
            client.endTransmission()
            await client.disconnect()
        }
    }

    // MARK: Intern

    private func connectionStateChanged(_ client: MumbleClient, state: ConnectionState) {
        guard self.client === client else { return }
        switch state {
        case .synchronizing:
            certificateFingerprint = client.serverCertificate?.sha256Fingerprint
            if let chain = client.serverCertificate {
                log.add("Serverzertifikat \(chain.isTrustedBySystem ? "vom System bestätigt" : "vertraut"): \(chain.sha256Fingerprint ?? "?")")
            }
        case .connected:
            let reconnected = supervisor.hasConnected
            perform(supervisor.handle(.connected))
            log.add((reconnected ? "Wieder verbunden" : "Verbunden") + ", Server \(server.serverVersion?.description ?? "?")")
            if reconnected {
                append(notice("Verbindung wiederhergestellt"))
                restoreAfterReconnect(client)
            } else if let welcome = server.configuration.welcomeText, !welcome.isEmpty {
                append(ChatMessage(senderSession: nil, senderName: serverName ?? "Server",
                                   text: TextMessageFormatter.plainText(fromHTML: welcome), html: welcome,
                                   kind: .server, isOwn: false))
            }
            hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk, title: currentChannelTitle,
                                   subtitle: serverName)
        default:
            break
        }
        connectionState = state
    }

    /// Verbindung beendet (Fehler, Server, Zeitlimit). Der Zustandsautomat
    /// entscheidet über einen neuen Versuch.
    private func connectionEnded(_ client: MumbleClient, state: ConnectionState, cause: DisconnectCause) {
        guard self.client === client else { return }
        log.add("Getrennt: \(Self.describe(cause))")
        if supervisor.phase == .connected { rememberRestoreState() }
        connectionState = state
        closeConnection()
        perform(supervisor.handle(.disconnected(cause)))
    }

    /// Kanal und Stumm/Taub merken, um sie nach dem Wiederverbinden
    /// herzustellen.
    private func rememberRestoreState() {
        guard let own = server.ownUser else { return }
        restoreState = (own.channelID, own.isSelfMuted, own.isSelfDeafened)
    }

    private func restoreAfterReconnect(_ client: MumbleClient) {
        guard let restore = restoreState else { return }
        restoreState = nil
        Task {
            let state = await client.session.state
            do {
                if restore.deafened {
                    try await client.setSelfDeaf(true)
                } else if restore.muted {
                    try await client.setSelfMute(true)
                }
                if let own = state.ownUser, own.channelID != restore.channelID,
                   state.channels[restore.channelID] != nil {
                    try await client.joinChannel(restore.channelID)
                    self.log.add("Zurück in Kanal \(state.channels[restore.channelID]?.name ?? "\(restore.channelID)")")
                }
            } catch {
                self.log.add("Zustand nach Wiederverbinden nicht hergestellt: \(error)")
            }
        }
    }

    /// Anzeige für Sperrbildschirm und Systemknöpfe: eigener Kanal.
    var currentChannelTitle: String {
        if let own = server.ownUser, let channel = server.channels[own.channelID] { return channel.name }
        return serverName ?? "Mumble"
    }

    private func handle(_ event: ServerEvent) {
        switch event {
        case .rejected(let type, let reason):
            log.add("Abgelehnt: \(reason ?? "") \(type.map { "\($0)" } ?? "")")
        case .userMoved(let session, let from, let to, _):
            if session == server.ownSession {
                log.add("Eigener Kanal jetzt \(server.channels[to]?.name ?? "\(to)")")
                hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk,
                                       title: server.channels[to]?.name ?? currentChannelTitle, subtitle: serverName)
            } else if let own = server.ownUser?.channelID, to == own || from == own {
                playSound(to == own ? .userJoined : .userLeft)
            }
        case .userJoined(let session):
            if session != server.ownSession, server.users[session]?.channelID == server.ownUser?.channelID {
                playSound(.userJoined)
            }
        case .permissionDenied(let denied):
            let reason = denied.hasReason ? denied.reason : "\(denied.type)"
            log.add("Nicht erlaubt: \(reason)")
            append(notice("Nicht erlaubt: \(reason)"))
        case .textMessage(let received):
            let message = ChatMessage(received: received, state: server)
            log.add("Nachricht von \(message.senderName)")
            append(message)
            playSound(.message)
        default:
            break
        }
    }

    // MARK: Hinweistöne

    private enum Sound {
        case message, userJoined, userLeft

        /// Kurze Systemklänge von iOS.
        var systemSoundID: SystemSoundID {
            switch self {
            case .message: 1007
            case .userJoined: 1113
            case .userLeft: 1114
            }
        }
    }

    private func playSound(_ sound: Sound) {
        guard AppSettings.notificationSounds, connectionState == .connected else { return }
        AudioServicesPlaySystemSound(sound.systemSoundID)
    }

    static func describe(_ cause: DisconnectCause) -> String {
        switch cause {
        case .requested: "selbst getrennt"
        case .connectFailed(let reason): reason
        case .connectionLost(let reason): reason.map { "Verbindung abgebrochen (\($0))" } ?? "Verbindung abgebrochen"
        case .pingTimeout: "keine Antwort vom Server"
        case .certificateRejected: "Serverzertifikat nicht vertraut"
        case .rejected(_, let reason): "abgelehnt" + (reason.map { ": \($0)" } ?? "")
        case .removed(let reason, let banned): (banned ? "gebannt" : "vom Server entfernt") + (reason.map { ": \($0)" } ?? "")
        }
    }

    static func describe(_ source: PushToTalkLatch.Source) -> String {
        switch source {
        case .screen: "Bildschirm"
        case .headset: "Headset-Taste"
        case .shortcut: "Kurzbefehl"
        case .system: "Systemknopf"
        }
    }

    static func describe(_ path: VoicePath) -> String {
        switch path {
        case .none: "noch kein Schlüssel"
        case .udp: "UDP"
        case .tunnel: "TCP-Tunnel"
        }
    }
}

/// Ziel der Aufnahme: der jeweils aktuelle Client. Die Aufnahme läuft über
/// Neuverbindungen hinweg weiter; nur das Ziel wechselt.
final class MicrophoneTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var current: MumbleClient?

    var client: MumbleClient? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// Von der seriellen Queue der Aufnahme gerufen.
    func process(_ samples: [Float]) {
        client?.processMicrophone(samples)
    }

    func endTransmission() {
        client?.endTransmission()
    }
}
