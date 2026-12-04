// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Waiting times between connection attempts: growing exponentially with
/// a random component, capped at the top.
public struct ReconnectPolicy: Sendable, Equatable {
    /// Waiting time before the first new attempt.
    public var initialDelay: Duration
    /// Factor per further attempt.
    public var multiplier: Double
    /// Upper limit of the waiting time.
    public var maximumDelay: Duration
    /// Random component (0…1): the waiting time lies between `(1 - jitter)`
    /// and `1` times the exponential value, so that not all clients come back
    /// at the same time after a server restart.
    public var jitter: Double
    /// Maximum number of consecutive attempts; `nil` tries indefinitely (for
    /// gateways that should stay connected permanently).
    public var maximumAttempts: Int?
    /// A connection must stay up this long before the counter starts at zero
    /// again. If it breaks off earlier, the waiting time keeps growing.
    public var stableConnection: Duration
    /// Longest time for a connection setup until "connected".
    public var connectTimeout: Duration

    public init(initialDelay: Duration = .seconds(1), multiplier: Double = 2,
                maximumDelay: Duration = .seconds(60), jitter: Double = 0.2,
                maximumAttempts: Int? = nil, stableConnection: Duration = .seconds(30),
                connectTimeout: Duration = .seconds(20)) {
        self.initialDelay = initialDelay
        self.multiplier = max(1, multiplier)
        self.maximumDelay = maximumDelay
        self.jitter = min(max(jitter, 0), 1)
        self.maximumAttempts = maximumAttempts
        self.stableConnection = stableConnection
        self.connectTimeout = connectTimeout
    }

    /// Waiting time before attempt `attempt` (from 1). `random` lies in 0..<1.
    public func delay(forAttempt attempt: Int, random: Double) -> Duration {
        let exponent = Double(max(0, attempt - 1))
        let base = initialDelay.seconds * pow(multiplier, exponent)
        let capped = min(base, maximumDelay.seconds)
        let factor = 1 - jitter * min(max(random, 0), 1)
        return .milliseconds(Int64((capped * factor * 1_000).rounded()))
    }
}

/// State machine for connecting, automatic reconnecting and network
/// changes. Pure: it receives events (with a time) and returns actions;
/// the caller runs timers, client and network observation.
///
/// Rules:
/// - Automatic reconnecting only happens after the session has been
///   connected once; if the very first attempt fails, it ends (typos in
///   the address should not be tried forever).
/// - Kick, ban, wrong password, rejected certificate or own disconnect
///   end the session (`DisconnectCause.allowsReconnect`).
/// - Without a network nothing is counted or tried; if the network comes
///   back or changes during a waiting time, an attempt follows
///   immediately.
/// - If the network changes so that the existing connection no longer
///   works (`requiresReconnect`), it is re-established immediately.
public struct ReconnectSupervisor: Sendable {
    public enum Phase: Sendable, Equatable {
        /// No session.
        case idle
        /// Connection setup in progress; `attempt` 0 is the first setup.
        case connecting(attempt: Int)
        case connected
        /// Waits `delay` until attempt `attempt`.
        case waitingToRetry(attempt: Int, delay: Duration)
        /// Waits for a network for attempt `attempt`.
        case waitingForNetwork(attempt: Int)
        /// Session ended, without a new attempt.
        case stopped(DisconnectCause)
    }

    public enum Event: Sendable, Equatable {
        /// The user wants to connect.
        case start
        /// The user disconnects.
        case stop
        /// Login completed.
        case connected
        /// Connection ended or setup failed.
        case disconnected(DisconnectCause)
        /// Waiting time expired.
        case retryTimerFired
        /// Connection setup takes too long.
        case connectTimedOut
        /// Network available or not; `requiresReconnect`: the previous
        /// connection no longer works (interface gone or a better one).
        case network(available: Bool, requiresReconnect: Bool)
    }

    public enum Action: Sendable, Equatable {
        /// Create a new client and connect (the old one is already ended).
        case connect(attempt: Int)
        /// End the running client (without ending the session).
        case closeConnection
        /// Set the timer for `retryTimerFired`.
        case scheduleRetry(Duration)
        case cancelRetry
        /// Set or clear the timer for `connectTimedOut`.
        case scheduleConnectTimeout(Duration)
        case cancelConnectTimeout
        /// The session is over (release audio, show the list).
        case finish(DisconnectCause)
    }

    public let policy: ReconnectPolicy
    public private(set) var phase: Phase = .idle
    /// The session has been connected at least once since `start`.
    public private(set) var hasConnected = false
    public private(set) var isNetworkAvailable = true
    /// Last reason for a new attempt, for display.
    public private(set) var lastCause: DisconnectCause?
    private var connectedAt: ContinuousClock.Instant?
    private var failures = 0
    private let random: @Sendable () -> Double

    public init(policy: ReconnectPolicy = .init(),
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.policy = policy
        self.random = random
    }

    /// Session active: connected, connecting or reconnecting.
    public var isActive: Bool {
        switch phase {
        case .idle, .stopped: false
        default: true
        }
    }

    /// Waiting for a new attempt (time or network).
    public var isReconnecting: Bool {
        switch phase {
        case .waitingToRetry, .waitingForNetwork: true
        case .connecting(let attempt): attempt > 0
        default: false
        }
    }

    public mutating func handle(_ event: Event, at now: ContinuousClock.Instant = .now) -> [Action] {
        switch event {
        case .start:
            guard !isActive else { return [] }
            hasConnected = false
            failures = 0
            lastCause = nil
            connectedAt = nil
            return beginConnecting(attempt: 0)

        case .stop:
            guard isActive else { return [] }
            let wasConnecting = phase.isConnectingOrConnected
            phase = .stopped(.requested)
            var actions: [Action] = [.cancelRetry, .cancelConnectTimeout]
            if wasConnecting { actions.append(.closeConnection) }
            actions.append(.finish(.requested))
            return actions

        case .connected:
            guard case .connecting = phase else { return [] }
            phase = .connected
            hasConnected = true
            connectedAt = now
            return [.cancelConnectTimeout]

        case .disconnected(let cause):
            guard phase.isConnectingOrConnected else { return [] }
            if case .connected = phase, let connectedAt, now - connectedAt >= policy.stableConnection {
                failures = 0
            }
            connectedAt = nil
            return connectionEnded(cause, closing: false)

        case .connectTimedOut:
            guard case .connecting = phase else { return [] }
            return connectionEnded(.connectFailed(String(localized: "Connection timed out", bundle: .module)), closing: true)

        case .retryTimerFired:
            guard case .waitingToRetry(let attempt, _) = phase else { return [] }
            return beginConnecting(attempt: attempt)

        case .network(let available, let requiresReconnect):
            isNetworkAvailable = available
            switch phase {
            case .waitingToRetry(let attempt, _):
                guard available else {
                    phase = .waitingForNetwork(attempt: attempt)
                    return [.cancelRetry]
                }
                // Different network: do not wait for the timer. Smaller
                // changes on the same network let the waiting time run on.
                guard requiresReconnect else { return [] }
                return [.cancelRetry] + beginConnecting(attempt: attempt)
            case .waitingForNetwork(let attempt):
                guard available else { return [] }
                return beginConnecting(attempt: attempt)
            case .connected, .connecting:
                // Without a network the connection reports itself (error or
                // ping timeout); on a change, re-establish immediately.
                guard available, requiresReconnect else { return [] }
                if case .connected = phase, let connectedAt, now - connectedAt >= policy.stableConnection {
                    failures = 0
                }
                connectedAt = nil
                lastCause = .connectionLost(String(localized: "network change", bundle: .module))
                let attempt = failures + 1
                return [.closeConnection] + beginConnecting(attempt: attempt)
            case .idle, .stopped:
                return []
            }
        }
    }

    private mutating func beginConnecting(attempt: Int) -> [Action] {
        phase = .connecting(attempt: attempt)
        return [.connect(attempt: attempt), .scheduleConnectTimeout(policy.connectTimeout)]
    }

    private mutating func connectionEnded(_ cause: DisconnectCause, closing: Bool) -> [Action] {
        var actions: [Action] = [.cancelConnectTimeout]
        if closing { actions.append(.closeConnection) }
        guard hasConnected, cause.allowsReconnect else {
            phase = .stopped(cause)
            return actions + [.finish(cause)]
        }
        failures += 1
        lastCause = cause
        if let maximum = policy.maximumAttempts, failures > maximum {
            phase = .stopped(cause)
            return actions + [.finish(cause)]
        }
        guard isNetworkAvailable else {
            phase = .waitingForNetwork(attempt: failures)
            return actions
        }
        let delay = policy.delay(forAttempt: failures, random: random())
        phase = .waitingToRetry(attempt: failures, delay: delay)
        return actions + [.scheduleRetry(delay)]
    }
}

private extension ReconnectSupervisor.Phase {
    var isConnectingOrConnected: Bool {
        switch self {
        case .connecting, .connected: true
        default: false
        }
    }
}

private extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
