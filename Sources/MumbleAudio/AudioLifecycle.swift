// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Rules of the audio lifecycle. Platform independent, so that they can be
/// tested without AVFoundation.
///
/// The app works like a voice chat app: the audio session is configured
/// and activated once when the session starts, and one engine with input
/// and output runs for the whole connection (push-to-talk and voice
/// activity only gate encoding and sending). The running input is what
/// keeps iOS from suspending the app in the background. Going to the
/// background therefore never touches the audio session; activating a
/// session from the background is refused by iOS ('!int').
///
/// What may be done to a stopped engine depends on what stopped it:
public enum AudioRecovery: Sendable, Equatable {
    /// Nothing to do.
    case none
    /// Start the same engine again with the current hardware formats. No
    /// call to the audio session and no new engine, so that the restart
    /// cannot cause a further configuration change.
    case restartInPlace
    /// Activate the session again (no category change), then restart the
    /// same engine. Only after a genuine end of an interruption.
    case activateAndRestart
    /// Configure and activate the session and build a new engine. Only in
    /// the foreground, on request of the user or after the media services
    /// were reset.
    case reconfigureAndRebuild

    public enum Trigger: Sendable, Equatable {
        /// `AVAudioEngineConfigurationChange` (after debouncing).
        case configurationChange
        /// A voice frame arrived while the engine was stopped.
        case voiceFrame
        /// The app went to the background.
        case background
        /// The app came to the foreground.
        case foreground
        case interruptionEnded(shouldResume: Bool)
        case mediaServicesReset
    }

    /// - Parameters:
    ///   - isNeeded: a session runs (playback or recording was started).
    ///   - isInterrupted: an audio interruption is in progress.
    ///   - isEngineRunning: `AVAudioEngine.isRunning`.
    public static func decide(trigger: Trigger, isNeeded: Bool, isInterrupted: Bool,
                              isEngineRunning: Bool) -> AudioRecovery {
        guard isNeeded else { return .none }
        switch trigger {
        case .configurationChange, .voiceFrame, .background:
            // A notification about a change that did not stop the engine
            // (e.g. caused by our own setup) is ignored; during an
            // interruption (call, Siri) the engine must stay stopped.
            return isInterrupted || isEngineRunning ? .none : .restartInPlace
        case .foreground:
            // In the foreground the app may always activate its session,
            // also when an interruption never reported its end.
            return isInterrupted || !isEngineRunning ? .reconfigureAndRebuild : .none
        case .interruptionEnded(let shouldResume):
            return shouldResume ? .activateAndRestart : .none
        case .mediaServicesReset:
            return .reconfigureAndRebuild
        }
    }

    /// The action calls `AVAudioSession.setActive`.
    public var touchesSession: Bool {
        switch self {
        case .none, .restartInPlace: false
        case .activateAndRestart, .reconfigureAndRebuild: true
        }
    }
}

/// Limits automatic restarts of the engine, so that a restart that itself
/// causes the next configuration change cannot turn into a loop.
///
/// Once `maximumBurst` restarts happened within `window`, the limiter gives
/// up and refuses every further request until `reset()` (start, foreground,
/// manual restart, setting change). Without that, a restart that never
/// sticks would be retried in a new burst every `window`.
public struct AudioRestartLimiter: Sendable {
    public enum Verdict: Sendable, Equatable {
        case allowed
        /// Less than `minimumInterval` since the last restart.
        case tooSoon
        /// Too many restarts within `window`; refused until `reset()`.
        /// `isFirstRefusal` is true once (for reporting).
        case exhausted(isFirstRefusal: Bool)
    }

    public var minimumInterval: Duration
    public var maximumBurst: Int
    public var window: Duration
    private var restarts: [ContinuousClock.Instant] = []
    private var reported = false
    /// Gave up; only `reset()` allows restarts again.
    public private(set) var isExhausted = false

    public init(minimumInterval: Duration = .seconds(1), maximumBurst: Int = 3, window: Duration = .seconds(10)) {
        self.minimumInterval = minimumInterval
        self.maximumBurst = maximumBurst
        self.window = window
    }

    /// Asks for a restart at `now` and records it if it is allowed.
    public mutating func request(at now: ContinuousClock.Instant) -> Verdict {
        if isExhausted { return refuse() }
        restarts.removeAll { now - $0 > window }
        if let last = restarts.last, now - last < minimumInterval { return .tooSoon }
        guard restarts.count < maximumBurst else {
            isExhausted = true
            return refuse()
        }
        restarts.append(now)
        return .allowed
    }

    private mutating func refuse() -> Verdict {
        let first = !reported
        reported = true
        return .exhausted(isFirstRefusal: first)
    }

    /// Earliest time at which the minimum interval allows the next restart.
    public var earliestNext: ContinuousClock.Instant? {
        restarts.last.map { $0 + minimumInterval }
    }

    /// Forgets the history, e.g. when the user restarts audio.
    public mutating func reset() {
        restarts.removeAll()
        reported = false
        isExhausted = false
    }
}
