// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Foundation
import os

/// Playback and recording through one shared `AVAudioEngine`.
///
/// **Playback:** Every speaker gets its own `AVAudioPlayerNode`. A
/// playback mixer sums them, Apple's peak limiter keeps the sum below full
/// scale (with the make-up gain of quiet outputs as its pre-gain), and the
/// `mainMixerNode` applies the attenuation after it (players →
/// playback mixer → limiter → main mixer, all 48 kHz mono up to the main
/// mixer). The frames already arrive at the right pace from the
/// `VoiceReceiver`; here they are only scheduled.
///
/// **Recording:** With the system's voice processing (echo cancellation,
/// noise reduction, AGC). So that echo cancellation knows the own playback,
/// recording and playback run through the same engine. The real-time
/// thread only copies into a ring buffer (without waiting and without
/// allocation); a serial queue collects every 5 ms, converts to 48 kHz
/// mono and passes it on to the receiver, e.g.
/// `MumbleClient.processMicrophone(_:)`.
///
/// **Lifecycle** (like a voice chat app, see `AudioRecovery`):
/// - `start(playing:capture:)` configures the audio session once
///   (`.playAndRecord` / `.voiceChat` with recording, `.playback` without
///   microphone permission; `.default` instead of `.voiceChat` on the
///   built-in speaker without echo cancellation, see `SessionMode`),
///   activates it once and starts one engine with
///   input and output. The input runs for the whole session; push-to-talk
///   and voice activity only gate encoding and sending. The running input
///   is what keeps iOS from suspending the app in the background.
/// - Going to the background does not touch the session or the engine.
/// - `AVAudioEngineConfigurationChange` is debounced and ignored while the
///   engine still runs. If it stopped the engine, the *same* engine is
///   started again with the new hardware formats; the session is not
///   touched and voice processing is not toggled, so that the restart
///   cannot cause the next configuration change.
/// - The session is activated again only after a genuine end of an
///   interruption, after a reset of the media services and by `restart()`
///   (user, foreground).
/// - `stop()` ends everything and releases the session.
public actor VoiceAudioEngine {
    public struct Options: Sendable, Equatable {
        /// Voice processing (echo cancellation, noise reduction) when recording.
        public var voiceProcessing: Bool
        /// Automatic gain control of voice processing.
        public var automaticGainControl: Bool
        /// Recording via an `AVAudioSinkNode` (small buffers, low latency).
        /// `false` uses a tap that delivers buffers of about 100 ms, as a
        /// fallback in case the sink delivers nothing on a device.
        public var lowLatencyCapture: Bool
        /// Without headphones, through the speaker instead of the receiver.
        public var preferSpeaker: Bool

        public init(voiceProcessing: Bool = true, automaticGainControl: Bool = true,
                    lowLatencyCapture: Bool = true, preferSpeaker: Bool = true) {
            self.voiceProcessing = voiceProcessing
            self.automaticGainControl = automaticGainControl
            self.lowLatencyCapture = lowLatencyCapture
            self.preferSpeaker = preferSpeaker
        }
    }

    /// Messages for display and log.
    public enum Event: Sendable, Equatable {
        case interruptionBegan
        case interruptionEnded(resumed: Bool)
        /// Audio route changed (reason, new output).
        case routeChanged(reason: String, output: String)
        /// Decision about the speaker override, once per change (e.g.
        /// "speaker forced (start)").
        case speakerRouting(String)
        /// The playback went to another kind of output; its own volume
        /// (slider position) applies now.
        case playbackRoute(PlaybackRoute, level: Double)
        /// The engine was stopped and runs again (with the reason).
        case restarted(reason: String)
        /// Recording format of the hardware.
        case captureFormat(sampleRate: Double, channels: Int)
        /// The microphone input changed to another kind (with the port
        /// description); its own equalizer applies now.
        case inputRoute(TransmitInputRoute, input: String)
        case error(String)
        /// Diagnostic line for the log (session activation, engine start,
        /// stop and restart with the reason).
        case log(String)
    }

    /// Waiting time after a configuration change before the engine is
    /// checked; further changes during this time are combined.
    public static let configurationChangeDelay: Duration = .milliseconds(300)

    /// Maximum number of scheduled, not yet played buffers per speaker.
    /// If the queue grows beyond that (clock drift), frames are discarded.
    public static let maximumQueuedBuffers = 15

    public nonisolated let events: AsyncStream<Event>
    /// `preferSpeaker` can be changed while running (`setPreferSpeaker`),
    /// the others take effect on the next start.
    public private(set) var options: Options
    /// Kind of output the playback goes to; `nil` before the start.
    public private(set) var playbackRoute: PlaybackRoute?
    /// Kind of the current microphone input (while recording).
    public private(set) var inputRoute: TransmitInputRoute?
    /// The engine renders right now (asks `AVAudioEngine` itself).
    public var isRunning: Bool { engine.isRunning }
    /// Recording is part of the engine (independent of transmitting).
    public private(set) var isCapturing = false
    /// Last error when starting, for display.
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
    /// Sum of all speakers, in front of the limiter.
    private var playbackMixer: AVAudioMixerNode?
    /// Peak limiter between the playback mixer and the main mixer; `nil`
    /// if the audio unit is unavailable (then connected directly).
    private var playbackLimiter: AVAudioUnitEffect?
    private var limiterUnavailableLogged = false
    /// Volume per kind of output (see `PlaybackRoute`).
    private var levels = PlaybackLevels()
    /// Successful engine starts, so that a check can tell whether a
    /// restart happened in the meantime.
    private var engineStarts = 0
    /// Check after a change of the speaker setting.
    private var pendingSettingCheck: Task<Void, Never>?
    private var interrupted = false
    /// Debounced check after a configuration change.
    private var pendingRecovery: Task<Void, Never>?
    /// Limits automatic restarts, so that no loop arises.
    private var limiter = AudioRestartLimiter()
    /// Counts configuration changes for the log.
    private var configurationChanges = 0
    /// Our `overrideOutputAudioPort(.speaker)` is in effect.
    private var speakerOverridden = false
    /// Limits forcing the speaker, so that an override that does not stick
    /// cannot turn into a loop with its own route change notification.
    private var speakerForceLimiter = AudioRestartLimiter(minimumInterval: .zero, maximumBurst: 4,
                                                          window: .seconds(5))
    /// Limits switching the session mode (see `SessionMode`), so that the
    /// route changes caused by a switch cannot turn into a loop.
    private var modeSwitchLimiter = AudioRestartLimiter(minimumInterval: .zero, maximumBurst: 4,
                                                        window: .seconds(10))

    /// Recording is wanted but could not be set up when the engine last
    /// started (e.g. no input format while a Bluetooth route is still being
    /// set up); the engine plays without it and recording is retried on the
    /// next route or configuration change.
    private var captureSetupFailed = false

    /// A session runs: the engine is supposed to render.
    private var isNeeded: Bool { consumeTask != nil || isCapturing }

    private struct Player {
        let node: AVAudioPlayerNode
        var pending: PendingCounter
    }

    /// Counter for scheduled buffers; the completion callback runs on a
    /// thread of AVFoundation.
    private final class PendingCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() { lock.lock(); value += 1; lock.unlock() }
        func decrement() { lock.lock(); value = max(0, value - 1); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    public init(options: Options = Options()) {
        self.options = options
        // Mumble works with 48 kHz mono throughout.
        playbackFormat = AVAudioFormat(standardFormatWithSampleRate: Double(MumbleAudioFormat.sampleRate),
                                       channels: 1)!
        (events, eventContinuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(128))
    }

    deinit {
        eventContinuation.finish()
    }

    /// Requests the microphone permission (with a dialog the first time).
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

    // MARK: Start and stop

    /// Configures and activates the audio session and starts the engine,
    /// once for the whole session. Plays all frames from `frames` until
    /// `stop()` is called.
    ///
    /// With `capture` (microphone permission granted) the input runs from
    /// the start and for the whole session: `capture` receives 48 kHz mono
    /// samples in chunks of a few milliseconds, always from the same serial
    /// queue, and decides itself what is transmitted. `captureStopped` is
    /// called when recording pauses (interruption, restart of the engine),
    /// so that an ongoing transmission ends cleanly.
    ///
    /// If the engine cannot start with recording, it starts for playback
    /// only; `isCapturing` tells which one it is.
    public func start(playing frames: AsyncStream<DecodedVoiceFrame>,
                      capture: (@Sendable ([Float]) -> Void)? = nil,
                      captureStopped: @escaping @Sendable () -> Void = {}) throws {
        observeNotifications()
        captureHandler = capture
        self.captureStopped = capture == nil ? nil : captureStopped
        isCapturing = capture != nil
        interrupted = false
        limiter.reset()
        consume(frames)
        do {
            try configureSession(reason: "start")
            try startEngine(reason: "start", toleratesCaptureFailure: false)
        } catch where isCapturing {
            log("start with recording failed: \(Self.describe(error)); trying playback only")
            isCapturing = false
            do {
                try configureSession(reason: "start, playback only")
                try rebuildEngine(reason: "start, playback only")
            } catch {
                report(error)
                throw error
            }
        } catch {
            report(error)
            throw error
        }
    }

    /// Switches the playback source, e.g. after the connection was
    /// re-established. Engine, recording and audio session keep running;
    /// this keeps the app alive in the background while reconnecting.
    /// The players of the previous speakers are removed (session numbers
    /// are only valid for one connection).
    public func replacePlayback(with frames: AsyncStream<DecodedVoiceFrame>) {
        for session in Array(players.keys) { removeSpeaker(session) }
        consume(frames)
    }

    private func consume(_ frames: AsyncStream<DecodedVoiceFrame>) {
        consumeTask?.cancel()
        consumeTask = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.schedule(frame)
            }
        }
    }

    /// Stops playback and recording and releases the audio session.
    public func stop() {
        consumeTask?.cancel()
        consumeTask = nil
        stopCaptureInternal(notify: true)
        captureHandler = nil
        captureStopped = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        pendingRecovery?.cancel()
        pendingRecovery = nil
        pendingSettingCheck?.cancel()
        pendingSettingCheck = nil
        tearDownGraph()
        engine.stop()
        playbackRoute = nil
        inputRoute = nil
        isCapturing = false
        captureSetupFailed = false
        interrupted = false
        speakerOverridden = false
        log("engine stopped (session ended)")
#if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            log("session deactivated (session ended)")
        } catch {
            log("session deactivation failed (session ended): \(Self.describe(error))")
        }
#endif
    }

    /// Volume per kind of output as slider positions (see `PlaybackVolume`),
    /// boost as limiter pre-gain, attenuation after the limiter; the one of the current output takes
    /// effect immediately, the others on the next route change.
    public func setPlaybackLevels(_ levels: PlaybackLevels) {
        self.levels = levels
        applyPlaybackRoute()
    }

    /// Determines the current kind of output and applies its volume.
    /// Reports a change of the kind once.
    private func applyPlaybackRoute() {
        guard isNeeded else { return }
#if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        // Without outputs (during a change) the previous kind stays.
        let route = PlaybackRoute(outputPortTypes: outputs) ?? playbackRoute ?? .speaker
#else
        let route = PlaybackRoute.speaker
#endif
        if route != playbackRoute {
            playbackRoute = route
            eventContinuation.yield(.playbackRoute(route, level: levels[route]))
        }
        // Before the start the mixer is not touched: creating it would
        // connect it with the format of a session that is not configured
        // yet. `startEngine` applies the volume.
        if engine.isRunning { applyPlaybackGain(levels.gain(for: route)) }
    }

    /// Kind of the current microphone input, from the route of the audio
    /// session (built-in microphone without a route).
    public nonisolated static func currentInputRoute() -> (route: TransmitInputRoute, input: String) {
#if os(iOS)
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        let description = inputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        return (TransmitInputRoute(inputPortTypes: inputs.map(\.portType.rawValue)), description)
#else
        return (.builtIn, "")
#endif
    }

    /// Determines the kind of microphone input and reports a change once.
    /// Without inputs (during a change) the previous kind stays.
    private func applyInputRoute() {
        guard isCapturing else { return }
        let current = Self.currentInputRoute()
        guard !current.input.isEmpty || inputRoute == nil else { return }
        if current.route != inputRoute {
            inputRoute = current.route
            eventContinuation.yield(.inputRoute(current.route, input: current.input))
        }
    }

    /// Boost as pre-gain of the limiter, so that it catches the boosted
    /// peaks, attenuation as volume of the main mixer after it. Without a
    /// limiter there is no boost (it would clip).
    private func applyPlaybackGain(_ gain: PlaybackGain) {
        if let playbackLimiter {
            Self.configure(playbackLimiter, preGainDecibels: gain.boostDecibels)
        }
        engine.mainMixerNode.outputVolume = Float(gain.attenuation)
    }

    /// Kind of output the playback will go to, also without a session (see
    /// `PlaybackRoute.expected`), for the settings.
    public nonisolated static func expectedPlaybackRoute(preferSpeaker: Bool) -> PlaybackRoute {
#if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        return PlaybackRoute.expected(outputPortTypes: outputs, preferSpeaker: preferSpeaker)
#else
        return .speaker
#endif
    }

    /// Removes the player of a speaker, e.g. when they leave the server.
    public func removeSpeaker(_ session: UInt32) {
        guard let player = players.removeValue(forKey: session) else { return }
        player.node.stop()
        engine.detach(player.node)
    }

    /// Adds recording to a session that was started without it (e.g. the
    /// microphone permission was granted later). Changes the category of
    /// the session and builds a new engine, so only call it in the
    /// foreground.
    public func startCapture(_ handler: @escaping @Sendable ([Float]) -> Void,
                             stopped: @escaping @Sendable () -> Void = {}) throws {
        observeNotifications()
        captureHandler = handler
        captureStopped = stopped
        guard !isCapturing else { return }
        isCapturing = true
        do {
            try configureSession(reason: "recording added")
            try rebuildEngine(reason: "recording added", toleratesCaptureFailure: false)
        } catch {
            isCapturing = false
            report(error)
            throw error
        }
    }

    /// Restarts audio completely: configures and activates the session and
    /// builds a new engine. For the user (button) and the return to the
    /// foreground after an interruption without automatic resumption; not
    /// from the background, where iOS refuses the activation.
    public func restart(reason: String = "restart requested") throws {
        interrupted = false
        limiter.reset()
        if isCapturing { captureStopped?() }
        do {
            try configureSession(reason: reason)
            try rebuildEngine(reason: reason)
        } catch {
            report(error)
            throw error
        }
        if engine.isRunning { eventContinuation.yield(.restarted(reason: reason)) }
    }

    /// The app changed between foreground and background. Going to the
    /// background never touches the session; a stopped engine is at most
    /// started again in place. In the foreground stopped or interrupted
    /// audio is restarted completely. Returns what was done.
    @discardableResult
    public func applicationChangedPhase(isForeground: Bool) -> AudioRecovery {
        // The limit holds until the foreground (see the refusal message).
        if isForeground { limiter.reset() }
        let action = AudioRecovery.decide(trigger: isForeground ? .foreground : .background, isNeeded: isNeeded,
                                          isInterrupted: interrupted, isEngineRunning: engine.isRunning)
        switch action {
        case .none:
            break
        case .restartInPlace:
            restartStoppedEngine(reason: isForeground ? "foreground" : "background")
        case .activateAndRestart, .reconfigureAndRebuild:
            try? restart(reason: isForeground ? "foreground" : "background")
        }
#if os(iOS)
        if isForeground {
            speakerForceLimiter.reset()
            modeSwitchLimiter.reset()
            applySpeakerRouting(trigger: "foreground")
            applySessionMode(trigger: "foreground")
        }
#endif
        return action
    }

    /// Switches between speaker and receiver while running. Changes the
    /// category options only if `.defaultToSpeaker` differs, then checks
    /// the route (speaker override if it is still on the receiver).
    public func setPreferSpeaker(_ preferSpeaker: Bool) {
        guard options.preferSpeaker != preferSpeaker else { return }
        options.preferSpeaker = preferSpeaker
#if os(iOS)
        guard isNeeded else { return }
        let session = AVAudioSession.sharedInstance()
        var categoryChanged = false
        if isCapturing, session.category == .playAndRecord {
            let mode = decidedSessionMode ?? session.mode
            if session.categoryOptions.contains(.defaultToSpeaker) != preferSpeaker || session.mode != mode {
                do {
                    try session.setCategory(.playAndRecord, mode: mode, options: captureCategoryOptions)
                    // A category change removes any override.
                    speakerOverridden = false
                    categoryChanged = true
                    log("category options changed (speaker setting): \(Self.sessionDescription)")
                } catch {
                    log("changing category options failed (speaker setting): \(Self.describe(error))")
                }
            }
        }
        speakerForceLimiter.reset()
        modeSwitchLimiter.reset()
        applySpeakerRouting(trigger: "setting")
        applyPlaybackRoute()
        scheduleCategoryCheck(reason: "speaker setting", categoryChanged: categoryChanged)
#endif
    }

    /// Waiting time after a change of the speaker setting before the engine
    /// is checked; longer than `configurationChangeDelay`, so that the
    /// regular recovery comes first.
    public static let settingCheckDelay: Duration = .milliseconds(900)

#if os(iOS)
    /// Changing the category options or the mode of the active session (and
    /// removing the override) moves the route under the running engine.
    /// The configuration change that should follow does not always arrive,
    /// and with voice processing the engine may keep "running" without
    /// rendering. Therefore check once the route has settled.
    private func scheduleCategoryCheck(reason: String, categoryChanged: Bool) {
        let startsBefore = engineStarts
        pendingSettingCheck?.cancel()
        pendingSettingCheck = Task { [weak self] in
            do { try await Task.sleep(for: Self.settingCheckDelay) } catch { return }
            await self?.checkAfterCategoryChange(reason: reason, startsBefore: startsBefore,
                                                 categoryChanged: categoryChanged)
        }
    }

    /// After a change of the speaker setting or the mode: if the engine was
    /// not started again in the meantime and the category changed under it
    /// (or it stopped), it is restarted in place (playback chain connected
    /// again with the new output format). Logs the resulting route.
    private func checkAfterCategoryChange(reason: String, startsBefore: Int, categoryChanged: Bool) {
        guard !Task.isCancelled else { return }
        pendingSettingCheck = nil
        guard isNeeded, !interrupted else { return }
        if engineStarts == startsBefore, pendingRecovery == nil, categoryChanged || !engine.isRunning {
            restartStoppedEngine(reason: reason)
        }
        applySpeakerRouting(trigger: "\(reason) check")
        applyPlaybackRoute()
        log("\(reason) applied (speaker \(options.preferSpeaker ? "on" : "off")): engine "
            + "\(engine.isRunning ? "running" : "stopped"), \(Self.sessionDescription)")
    }
#endif

    /// Short state for the log (engine, recording, session, route).
    public func diagnostics() -> String {
        var parts = ["engine \(engine.isRunning ? "running" : "stopped")", engineDescription,
                     "speakers \(players.count)"]
        if interrupted { parts.append("interrupted") }
#if os(iOS)
        parts.append("session \(Self.sessionDescription)")
#endif
        return parts.joined(separator: ", ")
    }

    // MARK: Internal: session

    private func log(_ text: String) {
        eventContinuation.yield(.log(text))
    }

    private func report(_ error: any Error) {
        lastError = error.localizedDescription
        eventContinuation.yield(.error(error.localizedDescription))
    }

    private nonisolated static func describe(_ error: any Error) -> String {
        let nsError = error as NSError
        return "\(nsError.localizedDescription) [\(nsError.domain) \(nsError.code)]"
    }

    /// Category, mode and activation. Only at the start of the session and
    /// for a complete restart (`AudioRecovery.reconfigureAndRebuild`).
    private func configureSession(reason: String) throws {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            if isCapturing {
                // HFP for headsets with a microphone, A2DP for playback only.
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: captureCategoryOptions)
            } else {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try? session.setPreferredSampleRate(Double(MumbleAudioFormat.sampleRate))
            try? session.setPreferredIOBufferDuration(0.005)
            // setCategory removes an earlier override.
            speakerOverridden = false
            try session.setActive(true)
            log("session activated (\(reason)): \(Self.sessionDescription)")
        } catch {
            log("session activation failed (\(reason)): \(Self.describe(error)), \(Self.sessionDescription)")
            throw error
        }
        speakerForceLimiter.reset()
        modeSwitchLimiter.reset()
        applySpeakerRouting(trigger: reason)
        // Decided on the active session, where the available inputs (a
        // connected HFP device) are known; the engine starts afterwards.
        applySessionMode(trigger: reason, checkEngine: false)
#endif
    }

    /// Activates the session again without changing it (after the end of
    /// an interruption).
    private func activateSession(reason: String) throws {
#if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            log("session activated (\(reason)): \(Self.sessionDescription)")
        } catch {
            log("session activation failed (\(reason)): \(Self.describe(error)), \(Self.sessionDescription)")
            throw error
        }
        applySpeakerRouting(trigger: reason)
#endif
    }

#if os(iOS)
    /// Category options for recording: HFP for headsets with a microphone,
    /// A2DP for playback only, and the speaker if preferred.
    private var captureCategoryOptions: AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [Self.bluetoothHFP, .allowBluetoothA2DP]
        if self.options.preferSpeaker { options.insert(.defaultToSpeaker) }
        return options
    }

    /// Checks the current route and forces the built-in speaker if it is
    /// on the receiver alone and the setting asks for the speaker; removes
    /// our override if the setting is off or an external device appeared.
    /// Logs only when something is done. The route change caused by the
    /// override itself finds the speaker and does nothing, so no loop.
    private func applySpeakerRouting(trigger: String, newDeviceAvailable: Bool = false, followUp: Bool = true) {
        guard isNeeded else { return }
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { SpeakerRouting.Output(portType: $0.portType.rawValue) }
        let decision = SpeakerRouting.decide(preferSpeaker: options.preferSpeaker, outputs: outputs,
                                             isOverridden: speakerOverridden,
                                             canOverride: session.category == .playAndRecord,
                                             newDeviceAvailable: newDeviceAvailable)
        switch decision {
        case .keep:
            return
        case .forceSpeaker:
            switch speakerForceLimiter.request(at: .now) {
            case .allowed, .tooSoon:
                break
            case .exhausted(let isFirstRefusal):
                if isFirstRefusal {
                    eventContinuation.yield(.speakerRouting("speaker override does not stick, giving up until "
                                                            + "the next start, foreground or setting change"))
                }
                return
            }
            do {
                try session.overrideOutputAudioPort(.speaker)
                speakerOverridden = true
                eventContinuation.yield(.speakerRouting("speaker forced (\(trigger))"))
            } catch {
                eventContinuation.yield(.speakerRouting("speaker override failed (\(trigger)): \(Self.describe(error))"))
            }
        case .clearOverride:
            do {
                try session.overrideOutputAudioPort(.none)
            } catch {
                eventContinuation.yield(.speakerRouting("removing speaker override failed (\(trigger)): "
                                                        + Self.describe(error)))
            }
            speakerOverridden = false
            eventContinuation.yield(.speakerRouting("speaker override removed (\(trigger))"))
            // Without the override the route may fall back to the receiver.
            if followUp { applySpeakerRouting(trigger: trigger, followUp: false) }
        }
    }

    /// Mode the session should have now (see `SessionMode`); `nil` while
    /// the route has no outputs.
    private var decidedSessionMode: AVAudioSession.Mode? {
        let session = AVAudioSession.sharedInstance()
        let decision = SessionMode.decide(
            voiceProcessing: options.voiceProcessing, preferSpeaker: options.preferSpeaker,
            outputPortTypes: session.currentRoute.outputs.map(\.portType.rawValue),
            availableInputPortTypes: (session.availableInputs ?? []).map(\.portType.rawValue))
        switch decision {
        case .voiceChat?: return .voiceChat
        case .default?: return .default
        case nil: return nil
        }
    }

    /// Switches the mode of the recording session if `SessionMode` asks for
    /// another one (built-in speaker without echo cancellation: `.default`;
    /// Bluetooth, other outputs, receiver or echo cancellation:
    /// `.voiceChat`). Only the mode changes, with the same category options;
    /// afterwards the speaker routing is checked again and, with
    /// `checkEngine`, the engine like after the speaker setting.
    private func applySessionMode(trigger: String, checkEngine: Bool = true) {
        guard isCapturing, !interrupted else { return }
        let session = AVAudioSession.sharedInstance()
        guard session.category == .playAndRecord, let mode = decidedSessionMode, mode != session.mode else { return }
        switch modeSwitchLimiter.request(at: .now) {
        case .allowed, .tooSoon:
            break
        case .exhausted(let isFirstRefusal):
            if isFirstRefusal {
                log("session mode switch refused (\(trigger)): too many switches, keeping "
                    + "\(Self.sessionDescription) until the next start, foreground or setting change")
            }
            return
        }
        do {
            try session.setCategory(.playAndRecord, mode: mode, options: captureCategoryOptions)
            // A category change removes any override.
            speakerOverridden = false
            log("session mode switched (\(trigger)): \(Self.sessionDescription)")
        } catch {
            log("switching session mode failed (\(trigger)): \(Self.describe(error))")
            return
        }
        applySpeakerRouting(trigger: "mode switch, \(trigger)")
        applyPlaybackRoute()
        if checkEngine { scheduleCategoryCheck(reason: "mode switch", categoryChanged: true) }
    }

    /// Bluetooth headsets with a microphone (HFP). Since iOS 18 under the new
    /// name `.allowBluetoothHFP`; `.allowBluetooth` is deprecated.
    private static var bluetoothHFP: AVAudioSession.CategoryOptions {
#if compiler(>=6.2)
        // Only the SDK of Xcode 26 knows the new name.
        if #available(iOS 18.0, *) { return .allowBluetoothHFP }
#endif
        // iOS 17: the same value as `.allowBluetooth` (0x4), without a
        // deprecation warning.
        return AVAudioSession.CategoryOptions(rawValue: 0x4)
    }

    /// Category, mode, hardware and route of the session for the log.
    private static var sessionDescription: String {
        let session = AVAudioSession.sharedInstance()
        let category = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let inputs = session.currentRoute.inputs.map(\.portName).joined(separator: ", ")
        let outputs = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        return "\(category)/\(mode), \(Int(session.sampleRate)) Hz, "
            + "in \(inputs.isEmpty ? "none" : inputs), out \(outputs.isEmpty ? "none" : outputs)"
    }
#endif

    // MARK: Internal: engine

    /// Formats of the engine for the log.
    private var engineDescription: String {
        var parts: [String] = []
        // Without recording the input node is never touched.
        if isCapturing {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            parts.append("input \(Int(format.sampleRate)) Hz \(format.channelCount) ch")
            parts.append("voice processing \(input.isVoiceProcessingEnabled ? "on" : "off")")
            parts.append("capture \(capture == nil ? "paused" : "on")")
        } else {
            parts.append("capture off")
        }
        let output = engine.outputNode.outputFormat(forBus: 0)
        parts.append("output \(Int(output.sampleRate)) Hz \(output.channelCount) ch")
        return parts.joined(separator: ", ")
    }

    /// Connects the graph with the current hardware formats and starts the
    /// engine. Does not touch the audio session.
    /// - Parameter toleratesCaptureFailure: if recording cannot be set up,
    ///   start for playback anyway and retry recording later (restarts
    ///   during the session); `false` throws instead (first start, which
    ///   has its own playback-only fallback).
    private func startEngine(reason: String, toleratesCaptureFailure: Bool = true) throws {
        do {
            captureSetupFailed = false
            if isCapturing {
                do {
                    try setUpCapture()
                } catch where toleratesCaptureFailure {
                    captureSetupFailed = true
                    log("recording setup failed (\(reason)): \(Self.describe(error)); playback only, "
                        + "retrying on the next route or configuration change")
                }
            }
            reconnectPlaybackChain()
            engine.prepare()
            try engine.start()
            engineStarts += 1
            lastError = nil
            // Players stop with the engine and do not resume by themselves.
            for player in players.values { player.node.play() }
            applyPlaybackRoute()
            applyInputRoute()
            log("engine started (\(reason)): \(engineDescription)")
#if os(iOS)
            // Voice processing and a new engine can move the route.
            applySpeakerRouting(trigger: "engine started, \(reason)")
#endif
        } catch {
            log("engine start failed (\(reason)): \(Self.describe(error))")
            throw error
        }
    }

    /// Starts the same engine again after a change stopped it: the input
    /// and the output are connected again with the new hardware formats.
    /// No new engine, no call to the session and voice processing stays as
    /// it is, so that this cannot cause a further configuration change.
    private func restartInPlace(reason: String) throws {
        engine.stop()
        try startEngine(reason: reason)
    }

    /// Before every start: connects the main mixer with the current
    /// hardware format of the output (read again, never cached; the main
    /// mixer converts the mono chain to it, also 2 → 1 channels) and the
    /// whole playback chain again. Players are stopped and get a fresh
    /// counter: buffers scheduled before a stop may never complete, and a
    /// counter stuck at the maximum would discard every new frame.
    private func reconnectPlaybackChain() {
        let main = engine.mainMixerNode
        let output = engine.outputNode.outputFormat(forBus: 0)
        if output.sampleRate > 0, output.channelCount > 0 {
            engine.connect(main, to: engine.outputNode, format: output)
        }
        let mixer = connectPlaybackBus()
        for (session, var player) in players {
            player.node.stop()
            // Their format (48 kHz mono) never changes; only a lost
            // connection is made again, on a free bus of the mixer.
            if engine.outputConnectionPoints(for: player.node, outputBus: 0).isEmpty {
                engine.connect(player.node, to: mixer, fromBus: 0, toBus: mixer.nextAvailableInputBus,
                               format: playbackFormat)
            }
            player.pending = PendingCounter()
            players[session] = player
        }
        guard !players.isEmpty || engineStarts > 0 else { return }
        log("playback chain reconnected: \(players.count) players, \(playbackLimiter == nil ? "no limiter" : "limiter"), "
            + "output \(Int(output.sampleRate)) Hz \(output.channelCount) ch")
    }

    /// Replaces the engine by a new object and starts it. Does not touch
    /// the audio session. Needed to add recording, after a reset of the
    /// media services and when a restart in place fails.
    private func rebuildEngine(reason: String, toleratesCaptureFailure: Bool = true) throws {
        pendingRecovery?.cancel()
        pendingRecovery = nil
        stopCaptureInternal(notify: false)
        tearDownGraph()
        engine.stop()
        engine = AVAudioEngine()
        log("engine replaced by a new one (\(reason))")
        guard isNeeded else { return }
        try startEngine(reason: reason, toleratesCaptureFailure: toleratesCaptureFailure)
    }

    /// Restarts a stopped engine without touching the session: in place,
    /// or with a new engine if that fails. Limited, so that no loop arises.
    /// - Parameter quiet: no log line when the limit refuses (for callers
    ///   that ask very often).
    @discardableResult
    private func restartStoppedEngine(reason: String, quiet: Bool = false) -> Bool {
        switch limiter.request(at: .now) {
        case .allowed:
            break
        case .tooSoon:
            if !quiet { log("engine restart skipped (\(reason)): too soon after the last one") }
            return false
        case .exhausted(let isFirstRefusal):
            if isFirstRefusal {
                log("engine restart refused (\(reason)): restarted \(limiter.maximumBurst) times within "
                    + "\(limiter.window.components.seconds) s, giving up until the foreground or a manual restart")
                eventContinuation.yield(.error(String(localized: "Audio engine rebuilt repeatedly; please restart",
                                                      bundle: .module)))
            }
            return false
        }
        if isCapturing { captureStopped?() }
        do {
            try restartInPlace(reason: reason)
        } catch {
            do {
                try rebuildEngine(reason: "\(reason), restart in place failed")
            } catch {
                report(error)
                return false
            }
        }
        guard engine.isRunning else { return false }
        eventContinuation.yield(.restarted(reason: reason))
        return true
    }

    private func tearDownGraph() {
        for player in players.values {
            player.node.stop()
            engine.detach(player.node)
        }
        players.removeAll()
        if let playbackMixer {
            engine.detach(playbackMixer)
            self.playbackMixer = nil
        }
        if let playbackLimiter {
            engine.detach(playbackLimiter)
            self.playbackLimiter = nil
        }
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
    }

    private func setUpCapture() throws {
        guard let handler = captureHandler else { return }
        // Never two consumers at the same time: remove leftovers of an
        // earlier setup.
        stopCaptureInternal(notify: false)
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
        let input = engine.inputNode
        // Must happen before the start; also switches the output to voice
        // processing so that the own echo is known. Only when it differs:
        // switching changes the hardware configuration.
        if input.isVoiceProcessingEnabled != options.voiceProcessing {
            try input.setVoiceProcessingEnabled(options.voiceProcessing)
        }
        if options.voiceProcessing {
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = options.automaticGainControl
            // Duck other audio sources only minimally.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        // The output format of the input node keeps the format of the last
        // connection; after a change of the hardware (route, voice
        // processing) it no longer matches and connecting with it raises an
        // Objective-C exception. The sample rate must come from the
        // hardware side.
        guard let format = Self.captureFormat(node: input.outputFormat(forBus: 0),
                                              hardware: input.inputFormat(forBus: 0)) else {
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

    /// Format for tapping the input node: sample rate of the hardware
    /// input, channel layout of the node's output side (with voice
    /// processing mono). `nil` while no microphone is available.
    static func captureFormat(node: AVAudioFormat, hardware: AVAudioFormat) -> AVAudioFormat? {
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return nil }
        let channels = node.channelCount > 0 ? node.channelCount : hardware.channelCount
        if node.sampleRate == hardware.sampleRate, node.channelCount == channels { return node }
        return AVAudioFormat(commonFormat: node.commonFormat == .otherFormat ? .pcmFormatFloat32 : node.commonFormat,
                             sampleRate: hardware.sampleRate, channels: channels,
                             interleaved: node.isInterleaved)
    }

    private func stopCaptureInternal(notify: Bool) {
        guard let pipeline = capture else { return }
        capture = nil
        pipeline.stop()
        if !options.lowLatencyCapture { engine.inputNode.removeTap(onBus: 0) }
        if notify { captureStopped?() }
    }

    // MARK: Internal: playback

    private func schedule(_ frame: DecodedVoiceFrame) {
        guard !frame.samples.isEmpty, !interrupted else { return }
        if !engine.isRunning {
            // Stopped although nothing announced it: discard the frame and,
            // if no check is pending anyway, start the engine again.
            guard pendingRecovery == nil,
                  restartStoppedEngine(reason: "voice frame while stopped", quiet: true) else { return }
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

    /// Created outside the actor so that the block does not count as
    /// actor-isolated (it runs on a thread of AVFoundation).
    private nonisolated static func completion(for pending: PendingCounter) -> @Sendable () -> Void {
        { pending.decrement() }
    }

    private func player(for session: UInt32) -> Player {
        if let existing = players[session] { return existing }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: playbackMixer ?? connectPlaybackBus(), format: playbackFormat)
        let player = Player(node: node, pending: PendingCounter())
        players[session] = player
        return player
    }

    /// Attaches the playback mixer and the limiter if necessary and
    /// connects them to the main mixer, again on every start (the main
    /// mixer may have been reconnected with new hardware formats).
    /// Explicit buses, so that reconnecting does not occupy new inputs.
    @discardableResult
    private func connectPlaybackBus() -> AVAudioMixerNode {
        let mixer: AVAudioMixerNode
        if let playbackMixer {
            mixer = playbackMixer
        } else {
            mixer = AVAudioMixerNode()
            engine.attach(mixer)
            playbackMixer = mixer
            if let limiter = Self.makePeakLimiter() {
                engine.attach(limiter)
                playbackLimiter = limiter
            } else if !limiterUnavailableLogged {
                limiterUnavailableLogged = true
                log("peak limiter unavailable: speakers are mixed without limiting")
            }
        }
        let main = engine.mainMixerNode
        if let limiter = playbackLimiter {
            engine.connect(mixer, to: limiter, fromBus: 0, toBus: 0, format: playbackFormat)
            engine.connect(limiter, to: main, fromBus: 0, toBus: 0, format: playbackFormat)
        } else {
            engine.connect(mixer, to: main, fromBus: 0, toBus: 0, format: playbackFormat)
        }
        return mixer
    }

    /// Apple's peak limiter, set up for speech (see `configure`); `nil` if
    /// the system does not provide it.
    nonisolated static func makePeakLimiter() -> AVAudioUnitEffect? {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                    componentSubType: kAudioUnitSubType_PeakLimiter,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        guard AudioComponentFindNext(nil, &description) != nil else { return nil }
        let limiter = AVAudioUnitEffect(audioComponentDescription: description)
        configure(limiter, preGainDecibels: 0)
        return limiter
    }

    /// Attack 30 ms and release 60 ms (the maxima of the unit): measured
    /// offline, shorter attack times make the unit reduce far more than
    /// needed under sustained overdrive (a sine 18 dB over full scale comes
    /// out at 0.09 with 5 ms, at 0.67 with 30 ms), so boosted speech would
    /// get quieter instead of louder; onsets stay below full scale anyway. `preGainDecibels` is the
    /// make-up gain in front of the limiting (unit range −40…+40 dB).
    /// Set completely every time, also after the unit was reinitialized.
    nonisolated static func configure(_ limiter: AVAudioUnitEffect, preGainDecibels: Double) {
        let unit = limiter.audioUnit
        AudioUnitSetParameter(unit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.03, 0)
        AudioUnitSetParameter(unit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.06, 0)
        AudioUnitSetParameter(unit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0,
                              AudioUnitParameterValue(min(40, max(-40, preGainDecibels))), 0)
    }

    // MARK: Internal: notifications

    private func observeNotifications() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // A device or format change stops the engine. Observed for every
        // engine object; `configurationChanged` only accepts the current one.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil,
                                            queue: nil, using: Self.configurationHandler(self)))
#if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: nil, using: Self.interruptionHandler(self)))
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: nil, using: Self.routeHandler(self)))
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: nil, using: Self.handler(self) { await $0.mediaServicesReset() }))
#endif
    }

    /// Observer blocks are created outside the actor so that they do not
    /// count as actor-isolated; they run on arbitrary threads.
    private nonisolated static func handler(
        _ engine: VoiceAudioEngine,
        _ action: @escaping @Sendable (VoiceAudioEngine) async -> Void
    ) -> @Sendable (Notification) -> Void {
        { [weak engine] _ in
            guard let engine else { return }
            Task { await action(engine) }
        }
    }

    /// Remembers which engine the notification belongs to, so that late
    /// notifications of a replaced engine do not trigger anything.
    private nonisolated static func configurationHandler(
        _ engine: VoiceAudioEngine
    ) -> @Sendable (Notification) -> Void {
        { [weak engine] notification in
            guard let object = notification.object else { return }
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
            let session = AVAudioSession.sharedInstance()
            let output = session.currentRoute.outputs
                .map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
                + ", \(Int(session.sampleRate)) Hz"
            Task {
                await engine?.routeChanged(reason: Self.describe(reason), output: output,
                                           newDeviceAvailable: reason == .newDeviceAvailable)
            }
        }
    }

    private nonisolated static func describe(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .newDeviceAvailable: "new device"
        case .oldDeviceUnavailable: "device removed"
        case .categoryChange: "category"
        case .override: "override"
        case .wakeFromSleep: "wake from sleep"
        case .noSuitableRouteForCategory: "no suitable route"
        case .routeConfigurationChange: "configuration"
        default: "unknown"
        }
    }

    private func interruption(began: Bool, shouldResume: Bool) {
        if began {
            interrupted = true
            pendingRecovery?.cancel()
            pendingRecovery = nil
            // The system has stopped the engine; end the ongoing transmission.
            stopCaptureInternal(notify: true)
            for player in players.values { player.node.stop() }
            log("interruption began: engine \(engine.isRunning ? "running" : "stopped")")
            eventContinuation.yield(.interruptionBegan)
        } else {
            interrupted = false
            let action = AudioRecovery.decide(trigger: .interruptionEnded(shouldResume: shouldResume),
                                              isNeeded: isNeeded, isInterrupted: false,
                                              isEngineRunning: engine.isRunning)
            log("interruption ended: should resume \(shouldResume ? "yes" : "no")")
            var resumed = false
            if action == .activateAndRestart {
                resumed = (try? resumeAfterInterruption()) != nil && engine.isRunning
            }
            // Not resumed: the session stays inactive, so nothing restarts
            // by itself (voice frames, configuration changes) until the
            // foreground or a manual restart; a restart in place would fail
            // or run without a session.
            interrupted = !resumed && isNeeded
            eventContinuation.yield(.interruptionEnded(resumed: resumed))
        }
    }

    /// Genuine end of an interruption: the only case in which the session
    /// is activated again by itself.
    private func resumeAfterInterruption() throws {
        let reason = "interruption ended"
        try activateSession(reason: reason)
        do {
            try restartInPlace(reason: reason)
        } catch {
            try rebuildEngine(reason: "\(reason), restart in place failed")
        }
    }

    private func routeChanged(reason: String, output: String, newDeviceAvailable: Bool) {
        eventContinuation.yield(.routeChanged(reason: reason, output: output))
        applySpeakerRouting(trigger: "route change: \(reason)", newDeviceAvailable: newDeviceAvailable)
        applyPlaybackRoute()
        applyInputRoute()
        applySessionMode(trigger: "route change: \(reason)")
        retryCaptureIfNeeded(trigger: "route change: \(reason)")
    }
#endif

    /// Recording could not be set up at the last engine start: restart the
    /// engine in place once the hardware reports an input again.
    private func retryCaptureIfNeeded(trigger: String) {
        guard captureSetupFailed, isCapturing, isNeeded, !interrupted, pendingRecovery == nil else { return }
        let hardware = engine.inputNode.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return }
        restartStoppedEngine(reason: "recording retry, \(trigger)")
    }

    /// The hardware configuration changed (route, sample rate, channels).
    /// Debounced: several notifications in quick succession lead to one
    /// check. Notifications caused by our own setup arrive while the engine
    /// keeps running and are ignored by that check.
    private func configurationChanged(engineID: ObjectIdentifier) {
        guard engineID == ObjectIdentifier(engine) else { return }
        configurationChanges += 1
        log("configuration change #\(configurationChanges): engine \(engine.isRunning ? "running" : "stopped")"
            + (interrupted ? ", interrupted" : ""))
        guard !interrupted, isNeeded else { return }
        var delay = Self.configurationChangeDelay
        if let earliest = limiter.earliestNext {
            let wait = earliest - ContinuousClock.now
            if wait > delay { delay = wait }
        }
        pendingRecovery?.cancel()
        pendingRecovery = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.recoverAfterConfigurationChange()
        }
    }

    private func recoverAfterConfigurationChange() {
        guard !Task.isCancelled else { return }
        pendingRecovery = nil
        let action = AudioRecovery.decide(trigger: .configurationChange, isNeeded: isNeeded,
                                          isInterrupted: interrupted, isEngineRunning: engine.isRunning)
        guard action == .restartInPlace else {
            if captureSetupFailed, isNeeded, !interrupted {
                retryCaptureIfNeeded(trigger: "configuration change")
            } else if isNeeded, !interrupted {
                log("configuration change ignored: engine still running")
            }
            return
        }
        restartStoppedEngine(reason: "configuration change")
    }

    /// The media services were restarted: all audio objects are invalid.
    private func mediaServicesReset() {
        guard isNeeded else { return }
        log("media services were reset")
        try? restart(reason: "media services reset")
    }
}

/// Recording error.
public enum CaptureError: Error, Sendable, Equatable {
    /// No microphone available (format without channels).
    case noInput
    /// Conversion to 48 kHz not possible.
    case converterUnavailable
}

extension CaptureError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noInput: String(localized: "No microphone available", bundle: .module)
        case .converterUnavailable: String(localized: "Audio conversion to 48 kHz not possible", bundle: .module)
        }
    }
}

/// Path of the recording from the real-time thread to encoding.
///
/// The real-time thread copies channel 0 into a ring buffer. If the lock
/// is currently taken, the block is discarded instead of waiting. A serial
/// queue reads it out every 5 ms, converts to 48 kHz with `AVAudioConverter`
/// and calls the receiver.
final class CapturePipeline: @unchecked Sendable {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    /// Copy of the ring buffer's content, only used on `queue` (allocated
    /// once, so that the lock is held only for copying).
    private let scratch: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Protected by `lock`.
    private var readIndex = 0
    private var count = 0
    /// Discarded blocks (lock taken or buffer full).
    private(set) var dropped = 0
    /// Blocks discarded because the lock was taken; only touched by the
    /// writing thread and added to `dropped` on its next successful write.
    private var missedLocks = 0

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
        scratch = .allocate(capacity: capacity)
        scratch.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        self.handler = handler
        guard let input = AVAudioFormat(standardFormatWithSampleRate: inputSampleRate, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: Double(MumbleAudioFormat.sampleRate), channels: 1)
        else {
            storage.deallocate()
            scratch.deallocate()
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
                scratch.deallocate()
                lock.deallocate()
                throw CaptureError.converterUnavailable
            }
            converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
            self.converter = converter
        }
    }

    deinit {
        storage.deallocate()
        scratch.deallocate()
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

    // MARK: Real-time side

    /// Copies `frames` samples, `stride` apart, into the ring buffer with
    /// one lock per callback; never waits and never allocates.
    func write(_ source: UnsafePointer<Float>, frames: Int, stride: Int = 1) {
        guard os_unfair_lock_trylock(lock) else {
            missedLocks &+= 1
            return
        }
        if missedLocks > 0 {
            dropped &+= missedLocks
            missedLocks = 0
        }
        let n = min(frames, capacity - count)
        var writeIndex = (readIndex + count) % capacity
        var sourceIndex = 0
        for _ in 0..<n {
            storage[writeIndex] = source[sourceIndex]
            sourceIndex += stride
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
        }
        count += n
        if n < frames { dropped &+= 1 }
        os_unfair_lock_unlock(lock)
    }

    /// Block for `AVAudioSinkNode` (runs on the real-time thread).
    func makeSinkBlock() -> AVAudioSinkNodeReceiverBlock {
        // Keeps the pipeline alive as long as the sink node exists.
        { [self] _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            // Interleaved: only channel 0, without an intermediate buffer.
            let channels = max(1, Int(first.mNumberChannels))
            self.write(data.assumingMemoryBound(to: Float.self), frames: Int(frameCount), stride: channels)
            return noErr
        }
    }

    /// Block for `installTap` (runs on a thread of AVFoundation).
    func makeTapBlock() -> AVAudioNodeTapBlock {
        { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            self.write(channel, frames: Int(buffer.frameLength), stride: max(1, buffer.stride))
        }
    }

    // MARK: Queue side

    /// Takes everything out of the ring buffer (copied into `scratch` while
    /// the lock is held, without allocating). Only on `queue`.
    func takeSamples() -> [Float] {
        os_unfair_lock_lock(lock)
        let available = count
        let first = min(available, capacity - readIndex)
        scratch.update(from: storage + readIndex, count: first)
        if available > first { (scratch + first).update(from: storage, count: available - first) }
        readIndex = (readIndex + available) % capacity
        count = 0
        os_unfair_lock_unlock(lock)
        return Array(UnsafeBufferPointer(start: scratch, count: available))
    }

    private func drain() {
        let samples = takeSamples()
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
        // The block is only called synchronously within convert.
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
