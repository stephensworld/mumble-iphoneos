// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Decides whether the audio engine has to be repaired. Platform
/// independent, so that the rules can be tested without AVFoundation.
///
/// iOS keeps an app with the "audio" background mode running only while
/// its audio session is active and its audio I/O actually runs. An engine
/// that was stopped by a configuration change, and is only restarted when
/// the next voice frame arrives, lets the app be suspended as soon as it
/// goes to the background (the sockets are then aborted with
/// ECONNABORTED). So the engine is checked proactively: after every
/// configuration change, when the app goes to the background and
/// periodically, not only on demand.
public enum AudioEngineHealth: Sendable, Equatable {
    /// Nothing to do.
    case healthy
    /// The engine is not needed (no session) or must not run
    /// (interruption by a call, Siri, another app).
    case idle
    /// The engine runs, but the silent keep-alive source has stopped:
    /// start it again (cheap, no rebuild).
    case restartKeepAlive
    /// The engine is stopped although it is needed: rebuild it.
    case rebuild

    /// - Parameters:
    ///   - isNeeded: playback or recording is active (session running).
    ///   - isInterrupted: an audio interruption is in progress.
    ///   - isEngineRunning: `AVAudioEngine.isRunning`.
    ///   - isKeepAlivePlaying: the silent player node is playing.
    public static func evaluate(isNeeded: Bool, isInterrupted: Bool, isEngineRunning: Bool,
                                isKeepAlivePlaying: Bool) -> AudioEngineHealth {
        guard isNeeded, !isInterrupted else { return .idle }
        guard isEngineRunning else { return .rebuild }
        return isKeepAlivePlaying ? .healthy : .restartKeepAlive
    }
}

/// What the app does with audio and connection when it changes between
/// foreground and background.
///
/// Background operation like a voice chat app: going to the background
/// never stops the engine, deactivates the audio session or closes the
/// connection; it only makes sure that the engine really runs, because
/// otherwise iOS suspends the app.
public enum AudioLifecycle {
    public enum Action: Sendable, Equatable {
        /// Check the engine and repair it if needed (see `AudioEngineHealth`).
        case ensureAudioRunning
        /// Restart audio after an interruption without automatic resumption
        /// (only allowed in the foreground).
        case resumeAudio
        /// A new connection attempt is waiting: do not wait for the timer.
        case reconnectNow
    }

    public static func actions(isActive: Bool, isSessionActive: Bool, isAudioSuspended: Bool,
                               isWaitingToReconnect: Bool) -> [Action] {
        guard isSessionActive else { return [] }
        guard isActive else {
            // An interrupted session cannot be resumed in the background;
            // otherwise keep it running.
            return isAudioSuspended ? [] : [.ensureAudioRunning]
        }
        var actions: [Action] = [isAudioSuspended ? .resumeAudio : .ensureAudioRunning]
        if isWaitingToReconnect { actions.append(.reconnectNow) }
        return actions
    }
}

extension AudioLifecycle {
    /// After the engine check on the way to the foreground: an interruption
    /// that never reported its end (`.idle` while a session runs) is
    /// resumed, because in the foreground the app is always allowed to.
    /// Never from the periodic check, which would restart audio in the
    /// middle of Siri or a call.
    public static func shouldResume(after health: AudioEngineHealth, isForegroundTransition: Bool) -> Bool {
        isForegroundTransition && health == .idle
    }
}

/// Interval of the periodic engine check: short while all is well, growing
/// after failed repairs, so that a lasting failure does not rebuild and log
/// every few seconds.
public struct AudioWatchdogSchedule: Sendable, Equatable {
    public var baseInterval: Duration
    public var maximumInterval: Duration
    public private(set) var consecutiveFailures = 0

    public init(baseInterval: Duration = .seconds(5), maximumInterval: Duration = .seconds(60)) {
        self.baseInterval = baseInterval
        self.maximumInterval = maximumInterval
    }

    /// Waiting time before the next check.
    public var nextInterval: Duration {
        var interval = baseInterval
        for _ in 0..<min(consecutiveFailures, 16) {
            interval = interval * 2
            if interval >= maximumInterval { return maximumInterval }
        }
        return min(interval, maximumInterval)
    }

    /// Records the result of a check: `false` when the engine is still stopped.
    public mutating func record(success: Bool) {
        consecutiveFailures = success ? 0 : consecutiveFailures + 1
    }

    /// The check is skipped while audio is suspended by an interruption.
    public static func shouldCheck(isAudioSuspended: Bool) -> Bool {
        !isAudioSuspended
    }
}
