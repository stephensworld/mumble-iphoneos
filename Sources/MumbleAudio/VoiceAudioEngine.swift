// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import AVFoundation
import Foundation
import os

/// Playback and recording through a shared `AVAudioEngine`.
///
/// **Playback:** Every speaker gets its own `AVAudioPlayerNode`; the
/// `mainMixerNode` does the mixing. The frames already arrive at the
/// right pace from the `VoiceReceiver`; here they are only scheduled.
///
/// **Recording:** With the system's voice processing (echo cancellation,
/// noise reduction, AGC). So that echo cancellation knows the own playback,
/// recording and playback run through the same engine. The real-time
/// thread only copies into a ring buffer (without waiting and without
/// allocation); a serial queue collects every 5 ms, converts to 48 kHz
/// mono and passes it on to the receiver, e.g.
/// `MumbleClient.processMicrophone(_:)`.
///
/// Audio session (iOS): playback only `.playback`; with recording
/// `.playAndRecord` in mode `.voiceChat` with Bluetooth (HFP via
/// `.allowBluetoothHFP` or `.allowBluetooth` before iOS 18, plus A2DP) and
/// the speaker as default. Interruptions (call, Siri) end the recording
/// and report it via `events`; afterwards the engine restarts if the
/// system allows it. Route and format changes rebuild the
/// engine.
///
/// Background (iOS): the app stays alive only while the session is active
/// and the engine renders. A silent player node therefore loops on the
/// mixer for as long as the engine runs (the hardware runs anyway for
/// voice processing, so this costs next to nothing), configuration changes
/// are never ignored, and `ensureRunning()` repairs a stopped engine
/// proactively instead of waiting for the next voice frame.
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
        /// Engine rebuilt after a format or service change.
        case rebuilt
        /// Recording format of the hardware.
        case captureFormat(sampleRate: Double, channels: Int)
        case error(String)
    }

    /// Waiting time after a configuration change before rebuilding;
    /// further changes during this time are combined.
    public static let configurationChangeDelay: Duration = .milliseconds(300)
    /// Minimum interval between two automatic rebuilds.
    public static let minimumRebuildInterval: Duration = .seconds(1)
    /// At most this many automatic rebuilds within `rebuildBurstWindow`;
    /// after that only via `restart()`, so that no loop arises.
    public static let maximumRebuildBurst = 3
    public static let rebuildBurstWindow: Duration = .seconds(10)
    /// For this long after our own setup (voice processing, start),
    /// configuration changes count as self-triggered.
    static let ownChangeGrace: Duration = .milliseconds(500)

    /// Maximum number of scheduled, not yet played buffers per speaker.
    /// If the queue grows beyond that (clock drift), frames are discarded.
    public static let maximumQueuedBuffers = 15

    public nonisolated let events: AsyncStream<Event>
    public let options: Options
    /// The engine renders right now (asks `AVAudioEngine` itself).
    public var isRunning: Bool { engine.isRunning }
    public private(set) var isCapturing = false
    /// Last error when starting, for display.
    public private(set) var lastError: String?

    private var engine = AVAudioEngine()
    private let playbackFormat: AVAudioFormat
    private var players: [UInt32: Player] = [:]
    /// Plays silence in a loop so that the output is always pulled.
    private var keepAliveNode: AVAudioPlayerNode?
    /// 100 ms of silence for the keep-alive node (created in `attachKeepAlive`).
    private var silence: AVAudioPCMBuffer?
    /// Start errors are not reported while a fallback may still succeed.
    private var suppressStartErrors = false
    private var consumeTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private let eventContinuation: AsyncStream<Event>.Continuation
    private var capture: CapturePipeline?
    private var captureHandler: (@Sendable ([Float]) -> Void)?
    private var captureStopped: (@Sendable () -> Void)?
    private var sinkNode: AVAudioSinkNode?
    private var volume: Float = 1
    private var interrupted = false
    /// Recording was given up in the background to keep playback running;
    /// `ensureRunning(canStartCapture: true)` sets it up again.
    private var captureDeferred = false
    /// Runs during our own setup; the observer checks it synchronously
    /// on the reporting thread.
    private let setupGuard = SetupGuard()
    /// Debounced rebuild after a configuration change.
    private var pendingRebuild: Task<Void, Never>?
    /// Times of the automatic rebuilds (for minimum interval and
    /// limit).
    private var automaticRebuilds: [ContinuousClock.Instant] = []

    /// Marks our own setup of the engine. Configuration changes reported
    /// during it or shortly after (e.g. caused by
    /// `setVoiceProcessingEnabled`) do not trigger a rebuild.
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
        (events, eventContinuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(32))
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

    // MARK: Playback

    /// Starts the engine and plays all frames from `frames` until
    /// `stop()` is called.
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

    /// Switches the playback source, e.g. after the connection was
    /// re-established. Engine, recording and audio session keep running;
    /// this keeps the app alive in the background while reconnecting.
    /// The players of the previous speakers are removed (session numbers
    /// are only valid for one connection).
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

    /// Stops playback and recording and releases the audio session.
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
        // Otherwise startCapture() would get stuck at the guard after another
        // start(playing:), and recording would never start again.
        isCapturing = false
        captureDeferred = false
        interrupted = false
#if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
    }

    /// Overall playback volume (0…1).
    public func setVolume(_ volume: Float) {
        self.volume = max(0, min(1, volume))
        engine.mainMixerNode.outputVolume = self.volume
    }

    /// Removes the player of a speaker, e.g. when they leave the server.
    public func removeSpeaker(_ session: UInt32) {
        guard let player = players.removeValue(forKey: session) else { return }
        player.node.stop()
        engine.detach(player.node)
    }

    // MARK: Recording

    /// Starts recording. `handler` receives 48 kHz mono samples in chunks of
    /// a few milliseconds, always from the same serial queue. `stopped` is
    /// called when recording ends (also through an interruption), so that an
    /// ongoing transmission ends cleanly.
    public func startCapture(_ handler: @escaping @Sendable ([Float]) -> Void,
                             stopped: @escaping @Sendable () -> Void = {}) throws {
        observeNotifications()
        captureHandler = handler
        captureStopped = stopped
        captureDeferred = false
        guard !isCapturing else { return }
        isCapturing = true
        do {
            try rebuildEngine()
        } catch {
            isCapturing = false
            throw error
        }
    }

    /// Ends recording; playback continues.
    public func stopCapture() {
        captureDeferred = false
        guard isCapturing else { return }
        stopCaptureInternal(notify: true)
        isCapturing = false
        captureHandler = nil
        captureStopped = nil
        try? rebuildEngine()
    }

    // MARK: Internal: engine

    private func configureSession() throws {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if isCapturing {
            // HFP for headsets with a microphone, A2DP for playback only.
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
#endif

    private func startEngine() throws {
        setupGuard.begin()
        defer { setupGuard.end(grace: Self.ownChangeGrace) }
        do {
            try configureSession()
            if isCapturing { try setUpCapture() }
            // Never let the engine power the hardware down by itself.
            engine.isAutoShutdownEnabled = false
            // Accessing the mixer connects it to the output.
            engine.mainMixerNode.outputVolume = volume
            attachKeepAlive()
            engine.prepare()
            try engine.start()
            startKeepAlive()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            if !suppressStartErrors { eventContinuation.yield(.error(error.localizedDescription)) }
            throw error
        }
    }

    /// Rebuilds the engine (new object): needed to turn voice processing
    /// on or off and after format or service changes.
    private func rebuildEngine() throws {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        stopCaptureInternal(notify: false)
        tearDownGraph()
        engine.stop()
        engine = AVAudioEngine()
        // Observers are attached to the engine object; register again.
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
        if let keepAliveNode {
            keepAliveNode.stop()
            engine.detach(keepAliveNode)
            self.keepAliveNode = nil
        }
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
    }

    /// Silent source on the mixer (before the start of the engine).
    private func attachKeepAlive() {
        guard keepAliveNode == nil else { return }
        if silence == nil {
            let frames = AVAudioFrameCount(MumbleAudioFormat.sampleRate / 10)   // 100 ms
            if let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: frames) {
                buffer.frameLength = frames   // zero-initialized
                silence = buffer
            }
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: playbackFormat)
        keepAliveNode = node
    }

    /// Loops the silent buffer (after the start of the engine).
    private func startKeepAlive() {
        guard let node = keepAliveNode, engine.isRunning, !node.isPlaying, let silence else { return }
        node.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
        node.play()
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
        if options.voiceProcessing {
            // Must happen before the start; also switches the output to voice
            // processing so that the own echo is known.
            try input.setVoiceProcessingEnabled(true)
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = options.automaticGainControl
            // Duck other audio sources only minimally.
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

    // MARK: Internal: playback

    private func schedule(_ frame: DecodedVoiceFrame) {
        guard !frame.samples.isEmpty, !interrupted else { return }
        if !engine.isRunning {
            // Stopped (e.g. after an interruption without resumption):
            // discard the frame. If no rebuild is pending, rebuild the engine
            // cleanly – never just startEngine(), which would attach a second
            // sink while recording is running. Minimum interval and maximum
            // count as for configuration changes.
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

    /// Created outside the actor so that the block does not count as
    /// actor-isolated (it runs on a thread of AVFoundation).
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

    // MARK: Internal: notifications

    private func observeNotifications() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // A device or format change stops the engine.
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
    /// Notifications during our own setup are not discarded: a change that
    /// really stopped the engine (e.g. the route change after switching to
    /// `.playAndRecord`) often arrives in exactly that window, and dropping
    /// it left the engine stopped until the next voice frame, so that iOS
    /// suspended the app in the background. `configurationChanged` defers
    /// them until the setup is over and only rebuilds a stopped engine.
    private nonisolated static func configurationHandler(
        _ engine: VoiceAudioEngine, guard setupGuard: SetupGuard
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
            let output = AVAudioSession.sharedInstance().currentRoute.outputs
                .map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
            Task { await engine?.routeChanged(reason: Self.describe(reason), output: output) }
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
            // The engine is already stopped; end the ongoing transmission.
            stopCaptureInternal(notify: true)
            for player in players.values { player.node.stop() }
            keepAliveNode?.stop()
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

    /// New format after a route change: rebuild the graph with a matching
    /// recording format. Debounced: several notifications in quick succession
    /// lead to one rebuild, at the earliest `minimumRebuildInterval` after
    /// the last one.
    private func configurationChanged(engineID: ObjectIdentifier) {
        guard engineID == ObjectIdentifier(engine), !interrupted, consumeTask != nil || isCapturing else { return }
        var delay = Self.configurationChangeDelay
        // During our own setup: check only after its grace period.
        if setupGuard.isQuiet, Self.ownChangeGrace + .milliseconds(50) > delay {
            delay = Self.ownChangeGrace + .milliseconds(50)
        }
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
        // If the engine is still running, it was not a change that stopped it
        // (e.g. our own voice processing activation): do nothing.
        guard !engine.isRunning else {
            startKeepAlive()
            return
        }
        guard allowAutomaticRebuild() else { return }
        if isCapturing { captureStopped?() }
        if (try? rebuildEngine()) != nil { eventContinuation.yield(.rebuilt) }
    }

    /// Minimum interval and maximum number of automatic rebuilds; records
    /// the rebuild if it is allowed.
    private func allowAutomaticRebuild() -> Bool {
        let now = ContinuousClock.now
        automaticRebuilds.removeAll { now - $0 > Self.rebuildBurstWindow }
        if let last = automaticRebuilds.last, now - last < Self.minimumRebuildInterval { return false }
        guard automaticRebuilds.count < Self.maximumRebuildBurst else {
            if automaticRebuilds.count == Self.maximumRebuildBurst {
                automaticRebuilds.append(now)   // report only once
                eventContinuation.yield(.error(String(localized: "Audio engine rebuilt repeatedly; please restart", bundle: .module)))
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

    /// Result of `ensureRunning()`.
    public enum Check: Sendable, Equatable {
        /// Running (or not needed / interrupted, see `AudioEngineHealth`).
        case ok(AudioEngineHealth)
        /// Was stopped and has been rebuilt.
        case restarted
        /// Is stopped and could not be restarted (yet).
        case stopped
    }

    /// Makes sure that the engine renders while it is needed, e.g. when the
    /// app goes to the background and periodically. Reactivates the audio
    /// session, restarts the keep-alive source or rebuilds a stopped engine
    /// (with the same limits as automatic rebuilds). Does nothing during an
    /// interruption.
    ///
    /// If the engine cannot be rebuilt with recording (iOS does not allow
    /// starting the microphone in the background), it is rebuilt for
    /// playback only, so that receiving keeps the app alive; recording is
    /// set up again on the next call in the foreground.
    ///
    /// - Parameters:
    ///   - reactivatingSession: also call `setActive(true)` on a running
    ///     engine (on the way to the background, not periodically).
    ///   - canStartCapture: the app is in the foreground.
    @discardableResult
    public func ensureRunning(reactivatingSession: Bool = false, canStartCapture: Bool = true) -> Check {
        if canStartCapture, captureDeferred, !interrupted, captureHandler != nil {
            captureDeferred = false
            isCapturing = true
            if (try? rebuildEngine()) != nil, engine.isRunning {
                eventContinuation.yield(.rebuilt)
                return .restarted
            }
        }
        let health = AudioEngineHealth.evaluate(
            isNeeded: consumeTask != nil || isCapturing, isInterrupted: interrupted,
            isEngineRunning: engine.isRunning, isKeepAlivePlaying: keepAliveNode?.isPlaying ?? false)
        switch health {
        case .idle:
            return .ok(health)
        case .healthy, .restartKeepAlive:
#if os(iOS)
            // Re-asserts the session after a silent deactivation.
            if reactivatingSession { try? AVAudioSession.sharedInstance().setActive(true) }
#endif
            startKeepAlive()
            return .ok(health)
        case .rebuild:
            break
        }
        guard allowAutomaticRebuild() else { return .stopped }
        if isCapturing { captureStopped?() }
        let canFallBack = isCapturing && !canStartCapture
        suppressStartErrors = canFallBack
        let rebuilt = (try? rebuildEngine()) != nil && engine.isRunning
        suppressStartErrors = false
        if !rebuilt {
            guard canFallBack else { return .stopped }
            // Keep receiving without the microphone; an error is reported
            // only if playback does not start either.
            isCapturing = false
            captureDeferred = true
            guard (try? rebuildEngine()) != nil, engine.isRunning else { return .stopped }
        }
        eventContinuation.yield(.rebuilt)
        return .restarted
    }

    /// Short state for the log (engine, keep-alive, session).
    public func diagnostics() -> String {
        var parts = ["engine \(engine.isRunning ? "running" : "stopped")",
                     "keep-alive \(keepAliveNode?.isPlaying == true ? "playing" : "off")",
                     "speakers \(players.count)",
                     "capture \(isCapturing ? "on" : "off")"]
        if interrupted { parts.append("interrupted") }
        if captureDeferred { parts.append("capture deferred") }
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        parts.append("session \(session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: ""))"
                     + "/\(session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: ""))")
        let outputs = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        parts.append("output \(outputs.isEmpty ? "none" : outputs)")
#endif
        return parts.joined(separator: ", ")
    }

    /// Possible remedy after recording did not start or after an
    /// interruption without automatic resumption.
    public func restart() throws {
        interrupted = false
        if captureDeferred, captureHandler != nil {
            captureDeferred = false
            isCapturing = true
        }
        automaticRebuilds.removeAll()
        try rebuildEngine()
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
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Protected by `lock`.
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

    // MARK: Real-time side

    /// Copies samples into the ring buffer; never waits.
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

    /// Block for `AVAudioSinkNode` (runs on the real-time thread).
    func makeSinkBlock() -> AVAudioSinkNodeReceiverBlock {
        // Keeps the pipeline alive as long as the sink node exists.
        { [self] _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            let channels = max(1, Int(first.mNumberChannels))
            let samples = data.assumingMemoryBound(to: Float.self)
            if channels == 1 {
                self.write(samples, frames: Int(frameCount))
            } else {
                // Interleaved: only channel 0, without an intermediate buffer.
                for frame in 0..<Int(frameCount) {
                    self.write(samples + frame * channels, frames: 1)
                }
            }
            return noErr
        }
    }

    /// Block for `installTap` (runs on a thread of AVFoundation).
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

    // MARK: Queue side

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
