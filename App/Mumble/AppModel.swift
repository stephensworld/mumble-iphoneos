// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AudioToolbox
import Foundation
import MumbleKit
import Observation
import UIKit
import UserNotifications

/// State of the app: connection, client, server state, audio, chat.
@MainActor
@Observable
final class AppModel {
    // MARK: Transmitting

    private(set) var isPushToTalkPressed = false
    /// Own transmission in progress.
    private(set) var isTransmitting = false
    /// Microphone level in dBFS.
    private(set) var inputLevel: Float = -96
    private(set) var microphoneAvailable = false
    /// Kind of microphone input; selects the equalizer profile.
    private(set) var inputRoute = VoiceAudioEngine.currentInputRoute().route
    /// Sample rate of the recording hardware (last reported).
    private(set) var captureSampleRate: Double?
    /// Bitrate and packet length actually used after the server's
    /// bandwidth limit (`nil`: not connected).
    private(set) var effectiveBitrate: Int?
    private(set) var effectivePacketMilliseconds: Int?
    /// Bandwidth limit of the server in bit/s.
    private(set) var bandwidthLimit: Int?

    var isSelfMuted: Bool { server.ownUser?.isSelfMuted ?? false }
    var isSelfDeafened: Bool { server.ownUser?.isSelfDeafened ?? false }

    // MARK: Display

    private(set) var connectionState: ConnectionState = .idle
    private(set) var server = ServerState()
    private(set) var voiceStatus: VoiceStatus?
    private(set) var certificateFingerprint: String?
    /// Name of the connected server for titles and messages.
    private(set) var serverName: String?
    /// Client certificate in use (display name), if one is selected.
    private(set) var clientCertificateName: String?
    /// Open question about an unknown or changed server certificate.
    private(set) var trustRequest: TrustRequest?
    private(set) var audioError: String?
    /// Opened `mumble://` link that the server list offers as a new entry.
    var incomingLink: MumbleURL?
    /// Error while reading an opened link, for display.
    var linkError: String?
    /// Failed move of another user, for an alert.
    var moveError: String?
    /// Result of "Register" for an alert.
    var registrationOutcome: SelfRegistration.Outcome?
    /// A certificate is being generated for registering.
    private(set) var isCreatingCertificate = false
    /// Changes when known permissions became invalid (new connection, the
    /// server flushed them); views ask for the ones they need again.
    private(set) var permissionsGeneration = 0
    /// Changes with every new connection: session numbers of users are only
    /// valid within one connection.
    private(set) var connectionGeneration = 0
    /// Last move of another user that the server has not confirmed yet.
    private var pendingMove: (session: UInt32, name: String, channel: UInt32, date: Date)?
    let log = AppLog()

    // MARK: Chat

    private(set) var messages: [ChatMessage] = []
    /// Unread messages from others since the chat was last opened.
    private(set) var unreadCount = 0
    /// The chat is currently shown (then nothing counts as unread).
    var isChatVisible = false {
        didSet { if isChatVisible { unreadCount = 0 } }
    }
    private let maximumMessages = 500

    /// Session active: connected, connecting or reconnecting.
    var isSessionActive: Bool { supervisor.isActive }

    var lastDisconnectReason: String? {
        if case .disconnected(let reason) = connectionState { return reason }
        return nil
    }

    /// Reconnecting in progress (for the status line).
    private(set) var reconnectStatus: ReconnectStatus?
    /// Audio not resumed by itself after an interruption.
    private(set) var isAudioSuspended = false
    /// Kind of output the playback goes to; the volume slider in the
    /// settings edits the volume of this kind.
    private(set) var playbackRoute = VoiceAudioEngine.expectedPlaybackRoute(
        preferSpeaker: AppSettings.audioOptions.preferSpeaker)

    /// Without audio session: the kind of output the next session will
    /// use (the engine reports it while running).
    func refreshPlaybackRoute() {
        guard output == nil else { return }
        playbackRoute = VoiceAudioEngine.expectedPlaybackRoute(preferSpeaker: AppSettings.audioOptions.preferSpeaker)
    }
    /// Current network path (for the status line).
    private(set) var networkPath: NetworkPathSnapshot?

    struct ReconnectStatus: Equatable {
        /// Sequence number of the attempt (from 1).
        let attempt: Int
        /// Time of the next attempt; `nil` while connecting or while
        /// waiting for a network.
        let retryDate: Date?
        let isWaitingForNetwork: Bool
        let reason: String?
    }

    // MARK: Connection

    static let reconnectPolicy = ReconnectPolicy(initialDelay: .seconds(1), multiplier: 2, maximumDelay: .seconds(60),
                                                 jitter: 0.2, maximumAttempts: nil,
                                                 stableConnection: .seconds(30), connectTimeout: .seconds(20))

    /// In the foreground, reconnecting continues indefinitely. In the
    /// background, reconnecting ends after this time: the session is ended
    /// and the audio session released, so that the app does not keep
    /// running in the background.
    static let backgroundReconnectLimit: Duration = .seconds(10 * 60)

    /// Shared model for the app, shortcuts and system buttons.
    static let shared = AppModel()

    private var supervisor = ReconnectSupervisor(policy: AppModel.reconnectPolicy)
    private var client: MumbleClient?
    private var output: VoiceAudioEngine?
    /// Audio only for a measurement recording without a session.
    private var measurementAudio: VoiceAudioEngine?
    private var measurementAudioTasks: [Task<Void, Never>] = []
    /// Tasks of the current connection (end with every reconnect).
    private var tasks: [Task<Void, Never>] = []
    /// Tasks of the whole session (audio events, network path).
    private var sessionTasks: [Task<Void, Never>] = []
    /// Start of the audio engine; source changes wait for it.
    private var audioStart: Task<Void, Never>?
    /// Last switch of the playback source; each switch waits for the
    /// previous one, so that an older client never replaces a newer one.
    private var playbackSwitch: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    /// App in the foreground (after `scenePhaseChanged`).
    private var isInForeground = true
    /// Expires when reconnecting in the background takes too long.
    private var backgroundReconnectTask: Task<Void, Never>?
    /// Time limit paused while the certificate question is open.
    private var isConnectTimeoutPaused = false
    private var pathMonitor: NetworkPathMonitor?
    /// Network path when the current connection was established.
    private var connectionPath: NetworkPathSnapshot?
    private var trustContinuation: CheckedContinuation<Bool, Never>?
    /// The user trusted the certificate during the current attempt (the
    /// server may have given up on the handshake while the dialog was open).
    private var trustedDuringAttempt = false
    let trustStore = UserDefaultsCertificateStore()
    /// Recording delivers here; points to the current client.
    private let microphone = MicrophoneTarget()

    /// The current session is the automatic second attempt after trusting.
    private var isRetryAfterTrust = false

    /// Data of the connected entry for reconnecting.
    private var sessionFavorite: ServerFavorite?
    private var sessionPassword: String?
    private var sessionIdentity: StoredIdentity?
    /// Time of the last own registration request, until the answer.
    private var registrationRequested: Date?
    /// Channel and mute/deafen before the connection loss, restored after
    /// reconnecting.
    private var restoreState: (channelID: UInt32, muted: Bool, deafened: Bool, mutedBeforeDeaf: Bool)?
    /// Own mute state before self-deafening (as the client keeps it), so
    /// that undeafening after a reconnect returns to it.
    private var mutedBeforeDeaf = false

    /// Once when the app starts: wire up the headset button and the
    /// Bluetooth hand microphone, prepare the system push-to-talk button.
    func appLaunched() {
        hardwareButtons.onPress = { [weak self] in
            _ = self?.togglePushToTalk(source: .headset)
        }
        bluetoothMic.onButton = { [weak self] pressed in
            self?.setPushToTalk(pressed, source: .bluetoothMic)
        }
        bluetoothMic.onLog = { [weak self] text in self?.log.add(text) }
        bluetoothMic.update(enabled: AppSettings.bluetoothMicPushToTalk)
        systemPushToTalk.start()
    }

    /// Connects to an entry of the server list.
    /// - Parameter isRetryAfterTrust: second attempt after the first one
    ///   failed right after the certificate was trusted (only once).
    func connect(to favorite: ServerFavorite, password: String?, isRetryAfterTrust: Bool = false) {
        guard !isSessionActive else { return }
        self.isRetryAfterTrust = isRetryAfterTrust
        let favorite = favorite.normalized()
        guard favorite.isValid else {
            log.add("Incomplete entry: \(favorite.validationError ?? "?")")
            return
        }
        // Clean up leftovers of a connection ended by the server.
        closeConnection()
        server = ServerState()
        voiceStatus = nil
        certificateFingerprint = nil
        audioError = nil
        messages = []
        unreadCount = 0
        restoreState = nil
        mutedBeforeDeaf = false
        isAudioSuspended = false
        serverName = favorite.displayName
        sessionFavorite = favorite
        sessionPassword = (password?.isEmpty ?? true) ? nil : password
        sessionIdentity = resolveIdentity(hash: favorite.certificateHash ?? AppSettings.defaultCertificateHash)
        clientCertificateName = sessionIdentity?.info.displayName
        log.add("Connecting to \(favorite.address) as \(favorite.username)")
        startSessionServices()
        perform(supervisor.handle(.start))
    }

    /// Disconnects and ends the session (no reconnecting).
    func disconnect() {
        log.add("Disconnecting")
        perform(supervisor.handle(.stop))
    }

    /// Cut the waiting time short and reconnect immediately.
    func reconnectNow() {
        guard case .waitingToRetry = supervisor.phase else { return }
        log.add("New attempt on request")
        perform(supervisor.handle(.retryTimerFired))
    }

    // MARK: Session: running the state machine

    private func perform(_ actions: [ReconnectSupervisor.Action]) {
        for action in actions {
            switch action {
            case .connect(let attempt):
                openConnection(attempt: attempt)
            case .closeConnection:
                closeConnection()
            case .scheduleRetry(let delay):
                retryTask?.cancel()
                log.add(String(format: "New attempt in %.1f s", Double(delay.components.seconds)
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

    /// Sets or clears the deadline for reconnecting in the background.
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

    /// Deadline in the background expired: end the session (releases the
    /// audio session), show as disconnected and notify.
    private func giveUpReconnectingInBackground() {
        guard !isInForeground, supervisor.isReconnecting else { return }
        let minutes = Int(Self.backgroundReconnectLimit.components.seconds / 60)
        let reason = String(localized: "Disconnected: no connection in the background after \(minutes) minutes")
        log.add("Gave up reconnecting in the background")
        perform(supervisor.handle(.stop))
        connectionState = .disconnected(reason: reason)
        notifyDisconnected(reason)
    }

    /// Notification that the session was ended in the background.
    /// Provisional authorization (without asking): appears quietly in
    /// Notification Center.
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

    /// Sets the time limit for the connection setup. It is paused while
    /// the server certificate question is open (see `requestTrust`).
    private func startConnectTimeout(_ timeout: Duration) {
        connectTimeoutTask?.cancel()
        isConnectTimeoutPaused = false
        connectTimeoutTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled else { return }
            self.connectTimeoutTask = nil
            self.log.add("Connection timed out")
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

    /// Network observation and audio events for the whole session.
    private func startSessionServices() {
        guard pathMonitor == nil else { return }
        let monitor = NetworkPathMonitor()
        pathMonitor = monitor
        sessionTasks.append(Task {
            for await path in monitor.updates {
                self.networkPathChanged(path)
            }
        })
        // A measurement without a session hands over to the session's audio.
        let previousAudio = stopMeasurementAudio()
        let output = VoiceAudioEngine(options: AppSettings.audioOptions)
        self.output = output
        sessionTasks.append(Task {
            for await event in output.events {
                self.logAudioEvent(event)
            }
        })
        let microphone = self.microphone
        // One start for the whole session: the audio session is configured
        // and activated once and the engine runs with input and output until
        // the session ends. Push-to-talk and voice activity only gate
        // sending; the running input keeps the app alive in the background.
        // Ended meanwhile (e.g. while the microphone permission was asked
        // for): `endSession` cancels this task and stops the engine.
        let start = Task {
            await previousAudio?.value
            let options = AppSettings.audioOptions
            let permitted = await VoiceAudioEngine.requestRecordPermission()
            guard !Task.isCancelled, self.output === output else { return }
            if !permitted {
                self.log.add("No microphone permission: receive only (Settings > Privacy > Microphone)")
                self.audioError = String(localized: "No microphone permission")
            }
            do {
                await output.setPlaybackLevels(AppSettings.playbackLevels)
                // Without a source at first; replacePlayback attaches playback
                // to the respective client.
                let silence = AsyncStream<DecodedVoiceFrame> { $0.finish() }
                if permitted {
                    try await output.start(playing: silence, capture: { samples in
                        microphone.process(samples)
                    }, captureStopped: {
                        microphone.endTransmission()
                    })
                } else {
                    try await output.start(playing: silence)
                }
                guard !Task.isCancelled, self.output === output else {
                    // The session ended while starting: never leave an
                    // engine running without a session.
                    await output.stop()
                    return
                }
                let recording = await output.isCapturing
                self.microphoneAvailable = recording
                if recording {
                    self.log.add("Audio started with recording (voice processing "
                                 + "\(options.voiceProcessing ? "on" : "off"), "
                                 + "\(options.lowLatencyCapture ? "Sink" : "Tap"))")
                } else {
                    self.log.add("Audio started, playback only")
                    if permitted, let message = await output.lastError { self.audioError = message }
                }
            } catch {
                guard self.output === output else { return }
                self.audioError = error.localizedDescription
                self.log.add("Audio failed to start: \(error.localizedDescription)")
            }
        }
        audioStart = start
        hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk, title: serverName ?? "Mumble",
                               subtitle: nil)
        systemPushToTalk.sessionStarted(name: serverName ?? "Mumble")
    }

    /// Ends the session: client, network observation, audio.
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
        audioStart?.cancel()
        audioStart = nil
        playbackSwitch?.cancel()
        playbackSwitch = nil
        if let output {
            self.output = nil
            Task {
                await output.stop()
                self.refreshPlaybackRoute()
            }
        }
        if cause == .requested {
            connectionState = .disconnected(reason: nil)
        } else {
            let reason = Self.describe(cause)
            log.add("Session ended: \(reason)")
            if case .disconnected(let existing) = connectionState, existing != nil {
                // Keep the client's text (e.g. the server's rejection).
            } else {
                connectionState = .disconnected(reason: reason)
            }
        }
    }

    /// Creates a new client and connects. The audio engine keeps running;
    /// playback and recording switch to the new client.
    private func openConnection(attempt: Int) {
        closeConnection()
        guard let favorite = sessionFavorite else { return }
        connectionPath = networkPath
        connectionState = .connecting
        connectionGeneration += 1
        trustedDuringAttempt = false
        if attempt > 0 { log.add("Reconnecting (attempt \(attempt))") }

        var configuration = ClientConfiguration(
            username: favorite.username,
            password: sessionPassword,
            tokens: favorite.accessTokens,
            release: "Mumble for iOS (MumbleKit-Swift)",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        configuration.pingInterval = .seconds(5)
        // Detect a dead connection after a network change early (the server
        // itself waits 30 s).
        configuration.pingTimeout = .seconds(20)

        // Like desktop Mumble: certificates confirmed by the system right
        // away, otherwise ask once and remember the decision per host:port.
        let trust = ServerTrustPolicy.trustOnFirstUse(store: trustStore) { [weak self] chain, previous in
            await self?.requestTrust(for: chain, previousFingerprint: previous) ?? false
        }
        let client = MumbleClient.network(host: favorite.host, port: favorite.port, configuration: configuration,
                                          identity: sessionIdentity?.identity, trustPolicy: trust)
        self.client = client
        client.transmitSettings = AppSettings.transmitSettings(inputRoute: inputRoute)
        microphone.client = client
        latch.releaseAll()
        applyLatch()
        isTransmitting = false
        if let output {
            // Only after the engine has started, otherwise start() would
            // overwrite the new source.
            let started = audioStart
            let previous = playbackSwitch
            playbackSwitch = Task {
                await previous?.value
                await started?.value
                guard !Task.isCancelled, self.client === client, self.output === output else { return }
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
                self.checkRegistration()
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
                    self.log.add("Voice path: \(Self.describe(status.path))")
                }
                self.voiceStatus = status
            }
        })
        tasks.append(Task {
            // Level and transmit state about 20 times per second. (The client
            // reads the transmitter's streams itself.)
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
                self.log.add("Connection failed: \(error)")
            }
        })
    }

    /// Client identity from the keychain.
    private func resolveIdentity(hash: String?) -> StoredIdentity? {
        guard let hash else { return nil }
        do {
            if let identity = try IdentityKeychain.identity(hash: hash) {
                log.add("Client certificate: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                return identity
            }
            log.add("Client certificate \(hash) not found, connecting without one")
        } catch {
            log.add("Cannot read keychain: \(error)")
        }
        return nil
    }

    // MARK: Settings

    /// After a change in the settings: apply transmit values, volume,
    /// headset button and time limit to the running session.
    /// Audio options take effect on the next connection.
    func settingsChanged() {
        let settings = AppSettings.transmitSettings(inputRoute: inputRoute)
        if settings.mode != .pushToTalk, latch.releaseAll() { applyLatch() }
        latch.timeLimit = AppSettings.transmitTimeLimit
        scheduleLatchExpiry()
        bluetoothMic.update(enabled: AppSettings.bluetoothMicPushToTalk)
        client?.transmitSettings = settings
        if let output {
            let levels = AppSettings.playbackLevels
            let preferSpeaker = AppSettings.audioOptions.preferSpeaker
            Task {
                await output.setPlaybackLevels(levels)
                await output.setPreferSpeaker(preferSpeaker)
            }
        } else {
            refreshPlaybackRoute()
        }
        if isSessionActive {
            hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk, title: currentChannelTitle,
                                   subtitle: serverName)
        }
    }

    // MARK: Transmitting

    /// Push-to-talk from all sources (screen, headset, shortcut, system
    /// button, Bluetooth hand microphone).
    private var latch = PushToTalkLatch(timeLimit: AppSettings.transmitTimeLimit)
    private var latchExpiryTask: Task<Void, Never>?
    let hardwareButtons = HardwareButtonPushToTalk()
    /// Connected independently of the server connection, so that the
    /// status in the settings is current.
    let bluetoothMic = BluetoothMicPushToTalk()
    let systemPushToTalk = SystemPushToTalk()

    /// Hold down (`true`) or release the push-to-talk button.
    func setPushToTalk(_ pressed: Bool, source: PushToTalkLatch.Source = .screen) {
        if pressed {
            guard canTransmitWithButton(source: source) else { return }
            latch.press(source)
        } else {
            latch.release(source)
        }
        applyLatch()
    }

    /// Turns transmitting on or off (headset button, shortcut). Returns a
    /// short feedback text for the shortcut and the log.
    @discardableResult
    func togglePushToTalk(source: PushToTalkLatch.Source) -> String {
        guard connectionState == .connected else { return String(localized: "Not connected") }
        guard AppSettings.transmitMode == .pushToTalk else {
            return String(localized: "Transmit mode is not “Push to Talk”")
        }
        if !latch.isActive {
            guard canTransmitWithButton(source: source) else {
                return microphoneAvailable ? String(localized: "Self-muted") : String(localized: "Microphone not available")
            }
        }
        latch.toggle(source)
        applyLatch()
        let text = latch.isActive ? String(localized: "Transmitting on") : String(localized: "Transmitting off")
        log.add("\(text) (\(Self.describe(source)))")
        return text
    }

    /// Ends every transmission via the push-to-talk button.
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

    /// Watch the time limit for toggling sources.
    private func scheduleLatchExpiry() {
        latchExpiryTask?.cancel()
        latchExpiryTask = nil
        guard let deadline = latch.deadline else { return }
        latchExpiryTask = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            guard self.latch.expire() else { return }
            self.log.add("Transmitting stopped after the time limit")
            self.applyLatch()
        }
    }

    func toggleSelfMute() {
        guard let client else { return }
        let muted = !isSelfMuted
        Task {
            do { try await client.setSelfMute(muted) } catch { self.log.add("Mute failed: \(error)") }
        }
    }

    func toggleSelfDeaf() {
        guard let client else { return }
        let deafened = !isSelfDeafened
        if deafened { mutedBeforeDeaf = isSelfMuted }
        Task {
            do { try await client.setSelfDeaf(deafened) } catch { self.log.add("Deafen failed: \(error)") }
        }
    }

    private func logAudioEvent(_ event: VoiceAudioEngine.Event) {
        switch event {
        case .interruptionBegan:
            log.add("Audio interrupted")
            stopPushToTalk()
        case .interruptionEnded(let resumed):
            isAudioSuspended = !resumed
            log.add(resumed ? "Audio resumed after interruption"
                    : "Interruption ended, audio paused (resumes in the foreground)")
        case .routeChanged(let reason, let output):
            log.add("Audio route: \(reason) → \(output)")
        case .speakerRouting(let text):
            log.add("Audio route: \(text)")
        case .playbackRoute(let route, let level):
            playbackRoute = route
            log.add("Audio output: \(route.rawValue), volume \(Int((level * 100).rounded())) %")
        case .restarted(let reason):
            isAudioSuspended = false
            log.add("Audio engine restarted (\(reason))")
        case .log(let text):
            log.add("Audio: \(text)")
        case .captureFormat(let rate, let channels):
            captureSampleRate = rate
            log.add("Microphone: \(Int(rate)) Hz, \(channels) channel(s)")
        case .inputRoute(let route, let input):
            log.add("Microphone input: \(input) → equalizer profile \(route.rawValue)")
            setInputRoute(route)
        case .error(let message):
            audioError = message
            log.add("Audio error: \(message)")
        }
    }

    /// Restart audio after an interruption without automatic resumption
    /// (button or return to the foreground).
    func resumeAudio() {
        guard let output else { return }
        Task {
            do {
                try await output.restart(reason: "resume")
                self.isAudioSuspended = false
                self.audioError = nil
                self.log.add("Audio resumed")
            } catch {
                self.audioError = error.localizedDescription
                self.log.add("Audio cannot be resumed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Foreground and background

    /// The app comes to the foreground or goes to the background. Going to
    /// the background changes nothing: the audio session stays active and
    /// the engine keeps running with its input, which is what makes iOS
    /// keep the app alive. Nothing is activated from the background (iOS
    /// refuses that). In the foreground stopped or interrupted audio is
    /// restarted. The state is logged both times.
    func scenePhaseChanged(isActive: Bool) {
        isInForeground = isActive
        updateBackgroundReconnectLimit()
        guard isSessionActive else { return }
        log.add(isActive ? "Foreground" : "Background")
        if let output {
            let started = audioStart
            let phase = isActive ? "foreground" : "background"
            Task {
                await started?.value
                guard self.output === output else { return }
                let recovery = await output.applicationChangedPhase(isForeground: isActive)
                let running = await output.isRunning
                let state = await output.diagnostics()
                if recovery != .none, running {
                    self.isAudioSuspended = false
                    if isActive { self.audioError = nil }
                }
                self.log.add("Audio (\(phase)): \(state)")
            }
        }
        // If an attempt is waiting, do not wait for the timer.
        if isActive, case .waitingToRetry = supervisor.phase { reconnectNow() }
    }

    // MARK: Network path

    private func networkPathChanged(_ path: NetworkPathSnapshot) {
        let previous = networkPath
        networkPath = path
        if previous?.summary != path.summary { log.add("Network: \(path.summary)") }
        let reference = connectionPath ?? previous
        let requiresReconnect = reference.map { path.requiresReconnect(from: $0) } ?? false
        if requiresReconnect, supervisor.phase == .connected {
            log.add("Network change, reconnecting")
            rememberRestoreState()
        }
        perform(supervisor.handle(.network(available: path.isSatisfied, requiresReconnect: requiresReconnect)))
    }

    // MARK: Chat and actions

    /// Sends a text message and adds it to the history.
    func sendText(_ text: String, to target: TextMessageTarget) {
        guard let client else { return }
        Task {
            do {
                let message = try await client.sendTextMessage(text, to: target)
                self.append(message)
            } catch ClientError.messageTooLong(let limit) {
                self.log.add("Message too long (at most \(limit) characters)")
                self.append(self.notice(String(localized: "Message not sent: longer than \(limit) characters")))
            } catch {
                self.log.add("Message not sent: \(error)")
                self.append(self.notice(String(localized: "Message not sent: \(error.localizedDescription)")))
            }
        }
    }

    /// Requests the description of a channel if it is only known as a hash.
    func loadDescription(of channel: Channel) {
        guard let client, channel.description == nil, channel.descriptionHash != nil else { return }
        Task { try? await client.requestChannelDescription(channel.id) }
    }

    /// Registers the own user with the current certificate. Without one,
    /// nothing is sent: the server would refuse.
    func registerSelf() {
        guard let client else { return }
        if let outcome = SelfRegistration.check(hasCertificate: sessionIdentity != nil) {
            log.add("Registering not possible: no client certificate")
            registrationOutcome = outcome
            return
        }
        log.add("Registering \(server.ownUser?.name ?? "")")
        registrationRequested = Date()
        Task {
            do {
                try await client.registerSelf()
            } catch {
                self.log.add("Registering failed: \(error)")
                self.registrationRequested = nil
                self.registrationOutcome = .denied(error.localizedDescription)
            }
        }
    }

    private var isRegistrationPending: Bool {
        guard let requested = registrationRequested else { return false }
        return Date().timeIntervalSince(requested) < SelfRegistration.answerTimeout
    }

    private func checkRegistration() {
        guard let outcome = SelfRegistration.outcome(isPending: isRegistrationPending, in: server) else { return }
        registrationRequested = nil
        log.add("Registered as \(server.ownUser?.name ?? "")")
        registrationOutcome = outcome
    }

    /// Generates a client certificate for the own user name, uses it for
    /// the current server and reconnects; then "Register" works.
    /// - Parameter attach: stores the certificate with the server entry.
    func createCertificateAndReconnect(attach: @escaping (ServerFavorite, String) -> Void) {
        guard !isCreatingCertificate, let favorite = sessionFavorite else { return }
        let name = server.ownUser?.name ?? favorite.username
        isCreatingCertificate = true
        Task {
            // Key generation takes a moment; not on the main actor.
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IdentityKeychain.generate(commonName: name) }
            }.value
            self.isCreatingCertificate = false
            switch result {
            case .success(let identity):
                self.log.add("Certificate generated: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                var updated = favorite
                updated.certificateHash = identity.id
                attach(favorite, identity.id)
                if AppSettings.defaultCertificateHash == nil {
                    UserDefaults.standard.set(identity.id, forKey: AppSettings.Key.defaultCertificate)
                }
                let password = self.sessionPassword
                self.disconnect()
                self.connect(to: updated, password: password)
            case .failure(let error):
                self.log.add("Generating certificate failed: \(error)")
                self.registrationOutcome = .denied(String(localized: "Generating failed: \(String(describing: error))"))
            }
        }
    }

    func join(_ channel: Channel) {
        guard let client, channel.id != server.ownUser?.channelID else { return }
        log.add("Moving to channel \(channel.name) (\(channel.id))")
        Task {
            do {
                try await client.joinChannel(channel.id)
            } catch {
                self.log.add("Channel change failed: \(error)")
            }
        }
    }

    /// Moves a user into a channel; for the own user this is `join`.
    func move(_ session: UInt32, to channelID: UInt32) {
        guard connectionState == .connected, let client, let channel = server.channels[channelID], let user = server.users[session] else { return }
        if session == server.ownSession {
            join(channel)
            return
        }
        guard user.channelID != channelID else { return }
        log.add("Moving \(user.name) to channel \(channel.name) (\(channel.id))")
        pendingMove = (session, user.name, channelID, Date())
        Task {
            do {
                try await client.moveUser(session, to: channelID)
            } catch {
                self.log.add("Move failed: \(error)")
                self.moveError = String(localized: "\(user.name) could not be moved: \(error.localizedDescription)")
            }
        }
    }

    /// Brings a user into the own channel.
    func moveToOwnChannel(_ session: UInt32) {
        guard let own = server.ownUser?.channelID else { return }
        move(session, to: own)
    }

    /// Whether moving is possible as far as known (unknown permissions count as allowed).
    func canMove(_ session: UInt32, to channelID: UInt32) -> Bool {
        guard connectionState == .connected else { return false }
        return server.canMove(session, to: channelID) ?? true
    }

    /// Whether the own user may move `session` at all (`false` only if known).
    func mayMoveOthers(_ session: UInt32) -> Bool {
        guard connectionState == .connected else { return false }
        guard let user = server.users[session], session != server.ownSession else { return true }
        return server.channels[user.channelID]?.knownPermissions?.allowsMove ?? true
    }

    /// Asks for the own permissions in a channel if they are not known yet.
    func requestPermissions(in channelID: UInt32) {
        guard let client, let channel = server.channels[channelID], channel.permissions == nil else { return }
        Task { try? await client.queryPermissions(channelID) }
    }

    private func append(_ message: ChatMessage) {
        messages.append(message)
        if messages.count > maximumMessages { messages.removeFirst(messages.count - maximumMessages) }
        if !message.isOwn && !isChatVisible { unreadCount += 1 }
    }

    /// Notice in the chat (from the app, not from the server).
    private func notice(_ text: String) -> ChatMessage {
        ChatMessage(senderSession: nil, senderName: serverName ?? "Server", text: text, html: text,
                    kind: .server, isOwn: false)
    }

    // MARK: Server certificate

    struct TrustRequest: Identifiable {
        let id = UUID()
        let chain: ServerCertificateChain
        /// Fingerprint stored so far for host:port, if the certificate
        /// has changed.
        let previousFingerprint: String?
    }

    /// Shows the dialog and waits for "Trust" or "Cancel".
    private func requestTrust(for chain: ServerCertificateChain, previousFingerprint: String?) async -> Bool {
        log.add("Server certificate not confirmed by the system (\(chain.systemTrustError ?? "?")), SHA-256 \(chain.sha256Fingerprint ?? "?")")
        answerTrust(false)
        // The time until the decision does not count towards the connection setup.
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
            log.add(trusted ? "Certificate trusted" : "Certificate rejected")
            if trusted { trustedDuringAttempt = true }
        }
        trustRequest = nil
        continuation?.resume(returning: trusted)
        // After the decision, the time limit starts over.
        if isConnectTimeoutPaused {
            isConnectTimeoutPaused = false
            if case .connecting = supervisor.phase {
                startConnectTimeout(supervisor.policy.connectTimeout)
            }
        }
    }

    /// Ends the tasks of the current connection and disconnects the client.
    /// Audio engine and network observation keep running.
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

    // MARK: Internal

    private func connectionStateChanged(_ client: MumbleClient, state: ConnectionState) {
        guard self.client === client else { return }
        switch state {
        case .synchronizing:
            certificateFingerprint = client.serverCertificate?.sha256Fingerprint
            if let chain = client.serverCertificate {
                log.add("Server certificate \(chain.isTrustedBySystem ? "confirmed by the system" : "trusted"): \(chain.sha256Fingerprint ?? "?")")
            }
        case .connected:
            permissionsGeneration += 1
            let reconnected = supervisor.hasConnected
            perform(supervisor.handle(.connected))
            log.add((reconnected ? "Reconnected" : "Connected") + ", server \(server.serverVersion?.description ?? "?")")
            if reconnected {
                append(notice(String(localized: "Connection restored")))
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

    /// Connection ended (error, server, time limit). The state machine
    /// decides about a new attempt.
    private func connectionEnded(_ client: MumbleClient, state: ConnectionState, cause: DisconnectCause) {
        guard self.client === client else { return }
        log.add("Disconnected: \(Self.describe(cause))")
        if supervisor.phase == .connected { rememberRestoreState() }
        // The first attempt is not repeated by the supervisor; if it failed
        // right after the user trusted the certificate (the server stopped
        // waiting for the handshake), try once more: the certificate is
        // stored now, so no dialog appears again.
        let retryAfterTrust = trustedDuringAttempt && !supervisor.hasConnected && !isRetryAfterTrust
            && cause.allowsReconnect
        connectionState = state
        closeConnection()
        perform(supervisor.handle(.disconnected(cause)))
        if retryAfterTrust, !isSessionActive, let favorite = sessionFavorite {
            log.add("Connection failed after trusting the certificate, trying once more")
            connect(to: favorite, password: sessionPassword, isRetryAfterTrust: true)
        }
    }

    /// Remember channel and mute/deafen to restore them after
    /// reconnecting.
    private func rememberRestoreState() {
        guard let own = server.ownUser else { return }
        restoreState = (own.channelID, own.isSelfMuted, own.isSelfDeafened, mutedBeforeDeaf)
    }

    private func restoreAfterReconnect(_ client: MumbleClient) {
        guard let restore = restoreState else { return }
        restoreState = nil
        Task {
            let state = await client.session.state
            do {
                if restore.deafened {
                    try await client.setSelfDeaf(true, mutedBeforeDeaf: restore.mutedBeforeDeaf)
                } else if restore.muted {
                    try await client.setSelfMute(true)
                }
                if let own = state.ownUser, own.channelID != restore.channelID,
                   state.channels[restore.channelID] != nil {
                    try await client.joinChannel(restore.channelID)
                    self.log.add("Back in channel \(state.channels[restore.channelID]?.name ?? "\(restore.channelID)")")
                }
            } catch {
                self.log.add("State not restored after reconnecting: \(error)")
            }
        }
    }

    /// Display for the Lock Screen and system buttons: own channel.
    var currentChannelTitle: String {
        if let own = server.ownUser, let channel = server.channels[own.channelID] { return channel.name }
        return serverName ?? "Mumble"
    }

    private func handle(_ event: ServerEvent) {
        switch event {
        case .rejected(let type, let reason):
            log.add("Rejected: \(reason ?? "") \(type.map { "\($0)" } ?? "")")
        case .userMoved(let session, let from, let to, _):
            if pendingMove?.session == session { pendingMove = nil }
            if session == server.ownSession {
                log.add("Own channel now \(server.channels[to]?.name ?? "\(to)")")
                hardwareButtons.update(enabled: AppSettings.headsetButtonPushToTalk,
                                       title: server.channels[to]?.name ?? currentChannelTitle, subtitle: serverName)
            } else if let own = server.ownUser?.channelID, to == own || from == own {
                playSound(to == own ? .userJoined : .userLeft)
            }
        case .permissionsChanged(channel: nil):
            permissionsGeneration += 1
        case .userLeft(let session, _, _, _):
            // Its player in the engine is no longer needed.
            if let output { Task { await output.removeSpeaker(session) } }
        case .userJoined(let session):
            if session != server.ownSession, server.users[session]?.channelID == server.ownUser?.channelID {
                playSound(.userJoined)
            }
        case .permissionDenied(let denied):
            let reason = PermissionDenial.describe(denied, in: server)
            log.add("Not allowed (\(denied.type)): \(reason)")
            if let outcome = SelfRegistration.outcome(of: denied, isPending: isRegistrationPending, in: server) {
                registrationRequested = nil
                registrationOutcome = outcome
                return
            }
            if let pending = pendingMove, Date().timeIntervalSince(pending.date) < 10,
               UserMove.isMoveDenial(denied) {
                pendingMove = nil
                moveError = denied.type == .channelFull
                    ? String(localized: "\(server.channels[pending.channel]?.name ?? "") is full, \(pending.name) could not be moved")
                    : String(localized: "No permission to move \(pending.name)")
                return
            }
            append(notice(String(localized: "Not allowed: \(reason)")))
        case .textMessage(let received):
            let message = ChatMessage(received: received, state: server)
            log.add("Message from \(message.senderName)")
            append(message)
            playSound(.message)
        default:
            break
        }
    }

    // MARK: Notification sounds

    private enum Sound {
        case message, userJoined, userLeft

        /// Short system sounds of iOS.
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
        case .requested: String(localized: "disconnected by you")
        case .connectFailed(let reason): reason
        case .connectionLost(let reason):
            reason.map { String(localized: "Connection dropped (\($0))") } ?? String(localized: "Connection dropped")
        case .pingTimeout: String(localized: "no response from the server")
        case .certificateRejected: String(localized: "server certificate not trusted")
        case .rejected(_, let reason):
            reason.map { String(localized: "rejected: \($0)") } ?? String(localized: "rejected")
        case .removed(let reason, let banned):
            switch (banned, reason) {
            case (true, let reason?): String(localized: "banned: \(reason)")
            case (true, nil): String(localized: "banned")
            case (false, let reason?): String(localized: "removed by the server: \(reason)")
            case (false, nil): String(localized: "removed by the server")
            }
        }
    }

    static func describe(_ source: PushToTalkLatch.Source) -> String {
        switch source {
        case .screen: "screen"
        case .headset: "headset button"
        case .shortcut: "shortcut"
        case .system: "system button"
        case .bluetoothMic: "Bluetooth hand microphone"
        }
    }

    static func describe(_ path: VoicePath) -> String {
        switch path {
        case .none: String(localized: "no key yet")
        case .udp: "UDP"
        case .tunnel: String(localized: "TCP tunnel")
        }
    }
}

// MARK: Equalizer and measurement recording

extension AppModel {
    /// The microphone input changed: apply its equalizer profile.
    private func setInputRoute(_ route: TransmitInputRoute) {
        guard route != inputRoute else { return }
        inputRoute = route
        client?.transmitSettings = AppSettings.transmitSettings(inputRoute: route)
    }

    /// After a change of the equalizer: apply it to the running session.
    func transmitSettingsChanged() {
        client?.transmitSettings = AppSettings.transmitSettings(inputRoute: inputRoute)
    }

    /// Without running audio: the kind of input from the current route.
    func refreshInputRoute() {
        guard output == nil, measurementAudio == nil else { return }
        setInputRoute(VoiceAudioEngine.currentInputRoute().route)
    }

    /// Feeds the microphone signal into `measurement`. With a session the
    /// running recording is used; without one, audio is started for the
    /// measurement alone (nothing is sent). Returns an error text if no
    /// recording is possible.
    func beginMeasurementCapture(_ measurement: TransmitMeasurement) async -> String? {
        microphone.measurement = measurement
        if output != nil {
            await audioStart?.value
            return microphoneAvailable ? nil : String(localized: "No microphone permission")
        }
        guard measurementAudio == nil else { return nil }
        guard await VoiceAudioEngine.requestRecordPermission() else {
            microphone.measurement = nil
            return String(localized: "No microphone permission")
        }
        // A session may have started meanwhile; it records for the measurement.
        guard output == nil else { return nil }
        let engine = VoiceAudioEngine(options: AppSettings.audioOptions)
        measurementAudio = engine
        measurementAudioTasks.append(Task {
            for await event in engine.events { self.logAudioEvent(event) }
        })
        let microphone = self.microphone
        do {
            let silence = AsyncStream<DecodedVoiceFrame> { $0.finish() }
            try await engine.start(playing: silence, capture: { samples in microphone.process(samples) })
            guard await engine.isCapturing else {
                _ = stopMeasurementAudio()
                return await engine.lastError ?? String(localized: "Recording could not be started")
            }
            log.add("Audio started for a measurement recording")
            return nil
        } catch {
            _ = stopMeasurementAudio()
            return error.localizedDescription
        }
    }

    /// Ends feeding the measurement and stops audio started for it.
    func endMeasurementCapture() {
        microphone.measurement = nil
        _ = stopMeasurementAudio()
    }

    /// Stops the audio of a measurement without a session; the returned
    /// task ends when it is stopped.
    private func stopMeasurementAudio() -> Task<Void, Never>? {
        guard let engine = measurementAudio else { return nil }
        measurementAudio = nil
        let tasks = measurementAudioTasks
        measurementAudioTasks.removeAll()
        return Task {
            await engine.stop()
            for task in tasks { task.cancel() }
            self.log.add("Audio for the measurement recording stopped")
        }
    }
}

/// Target of the recording: the current client. Recording keeps running
/// across reconnects; only the target changes.
final class MicrophoneTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var current: MumbleClient?
    private var currentMeasurement: TransmitMeasurement?

    var client: MumbleClient? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// Also receives the recording while set.
    var measurement: TransmitMeasurement? {
        get { lock.withLock { currentMeasurement } }
        set { lock.withLock { currentMeasurement = newValue } }
    }

    /// Called from the serial queue of the recording.
    func process(_ samples: [Float]) {
        let (client, measurement) = lock.withLock { (current, currentMeasurement) }
        measurement?.append(samples)
        client?.processMicrophone(samples)
    }

    func endTransmission() {
        client?.endTransmission()
    }
}
