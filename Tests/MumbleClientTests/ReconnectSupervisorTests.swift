// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleClient

@Suite("Reconnecting: waiting times")
struct ReconnectPolicyTests {
    @Test func delaysGrowExponentiallyUpToTheLimit() {
        let policy = ReconnectPolicy(initialDelay: .seconds(1), multiplier: 2, maximumDelay: .seconds(30), jitter: 0)
        let delays = (1...8).map { policy.delay(forAttempt: $0, random: 0.5) }
        #expect(delays == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16),
                           .seconds(30), .seconds(30), .seconds(30)])
    }

    @Test func jitterShortensButNeverLengthens() {
        let policy = ReconnectPolicy(initialDelay: .seconds(10), multiplier: 2, maximumDelay: .seconds(60), jitter: 0.2)
        #expect(policy.delay(forAttempt: 1, random: 0) == .seconds(10))
        #expect(policy.delay(forAttempt: 1, random: 0.5) == .seconds(9))
        #expect(policy.delay(forAttempt: 1, random: 0.999_999) == .milliseconds(8_000))
        // Even at the upper limit, only downwards.
        #expect(policy.delay(forAttempt: 20, random: 1) == .seconds(48))
        #expect(policy.delay(forAttempt: 20, random: 0) == .seconds(60))
    }

    @Test func invalidValuesAreClamped() {
        let policy = ReconnectPolicy(multiplier: 0.5, jitter: 3)
        #expect(policy.multiplier == 1)
        #expect(policy.jitter == 1)
        #expect(policy.delay(forAttempt: 0, random: 0) == policy.initialDelay)
        #expect(policy.delay(forAttempt: 5, random: -1) == policy.initialDelay)
    }
}

@Suite("Reconnecting: state machine")
struct ReconnectSupervisorTests {
    private let t0 = ContinuousClock.now
    private let policy = ReconnectPolicy(initialDelay: .seconds(1), multiplier: 2, maximumDelay: .seconds(8),
                                         jitter: 0, stableConnection: .seconds(30), connectTimeout: .seconds(20))

    private func makeSupervisor(_ policy: ReconnectPolicy? = nil) -> ReconnectSupervisor {
        ReconnectSupervisor(policy: policy ?? self.policy, random: { 0 })
    }

    /// Connected at time `t0 + at` seconds.
    private func connected(_ supervisor: inout ReconnectSupervisor, at seconds: Int = 0) {
        _ = supervisor.handle(.start, at: t0 + .seconds(seconds))
        _ = supervisor.handle(.connected, at: t0 + .seconds(seconds))
    }

    @Test func startConnectsWithTimeout() {
        var supervisor = makeSupervisor()
        #expect(!supervisor.isActive)
        #expect(supervisor.handle(.start, at: t0) == [.connect(attempt: 0), .scheduleConnectTimeout(.seconds(20))])
        #expect(supervisor.phase == .connecting(attempt: 0))
        #expect(supervisor.isActive)
        #expect(!supervisor.isReconnecting)
        // Starting twice does nothing.
        #expect(supervisor.handle(.start, at: t0).isEmpty)
        #expect(supervisor.handle(.connected, at: t0) == [.cancelConnectTimeout])
        #expect(supervisor.phase == .connected)
        #expect(supervisor.hasConnected)
    }

    @Test func firstAttemptFailureEndsSession() {
        var supervisor = makeSupervisor()
        _ = supervisor.handle(.start, at: t0)
        let cause = DisconnectCause.connectFailed("Host unbekannt")
        #expect(supervisor.handle(.disconnected(cause), at: t0) == [.cancelConnectTimeout, .finish(cause)])
        #expect(supervisor.phase == .stopped(cause))
        #expect(!supervisor.isActive)
    }

    @Test func firstAttemptTimeoutClosesAndEnds() {
        var supervisor = makeSupervisor()
        _ = supervisor.handle(.start, at: t0)
        let actions = supervisor.handle(.connectTimedOut, at: t0 + .seconds(20))
        #expect(actions.first == .cancelConnectTimeout)
        #expect(actions.contains(.closeConnection))
        guard case .finish(.connectFailed) = actions.last else { Issue.record("\(actions)"); return }
    }

    @Test func lostConnectionRetriesWithGrowingDelay() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        let lost = DisconnectCause.connectionLost("Netz weg")
        #expect(supervisor.handle(.disconnected(lost), at: t0 + .seconds(5))
                == [.cancelConnectTimeout, .scheduleRetry(.seconds(1))])
        #expect(supervisor.phase == .waitingToRetry(attempt: 1, delay: .seconds(1)))
        #expect(supervisor.isReconnecting)
        #expect(supervisor.lastCause == lost)

        var delays: [Duration] = []
        for attempt in 1...5 {
            #expect(supervisor.handle(.retryTimerFired, at: t0) == [.connect(attempt: attempt),
                                                                    .scheduleConnectTimeout(.seconds(20))])
            #expect(supervisor.isReconnecting)
            for action in supervisor.handle(.disconnected(.connectFailed("x")), at: t0) {
                if case .scheduleRetry(let delay) = action { delays.append(delay) }
            }
        }
        #expect(delays == [.seconds(2), .seconds(4), .seconds(8), .seconds(8), .seconds(8)])
    }

    @Test func stableConnectionResetsCounter() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(100))
        _ = supervisor.handle(.retryTimerFired, at: t0 + .seconds(101))
        _ = supervisor.handle(.connected, at: t0 + .seconds(102))
        // Gone again after 5 s: the counter keeps running (second attempt, 2 s).
        #expect(supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(107)).last == .scheduleRetry(.seconds(2)))
        _ = supervisor.handle(.retryTimerFired, at: t0 + .seconds(109))
        _ = supervisor.handle(.connected, at: t0 + .seconds(110))
        // This time stable for 30 s: back to 1 s.
        #expect(supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(140)).last == .scheduleRetry(.seconds(1)))
        #expect(supervisor.phase == .waitingToRetry(attempt: 1, delay: .seconds(1)))
    }

    @Test(arguments: [
        DisconnectCause.removed(reason: "Quiet", banned: false),
        .removed(reason: nil, banned: true),
        .rejected(.wrongUserPw, reason: nil),
        .certificateRejected,
    ])
    func finalCausesEndSession(cause: DisconnectCause) {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        #expect(supervisor.handle(.disconnected(cause), at: t0 + .seconds(60)) == [.cancelConnectTimeout, .finish(cause)])
        #expect(supervisor.phase == .stopped(cause))
    }

    @Test func usernameInUseAfterReconnectIsRetried() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.connectionLost(nil)), at: t0 + .seconds(60))
        _ = supervisor.handle(.retryTimerFired, at: t0 + .seconds(61))
        let actions = supervisor.handle(.disconnected(.rejected(.usernameInUse, reason: nil)), at: t0 + .seconds(61))
        #expect(actions.last == .scheduleRetry(.seconds(2)))
    }

    @Test func stopDuringEachPhase() {
        var supervisor = makeSupervisor()
        #expect(supervisor.handle(.stop, at: t0).isEmpty)

        _ = supervisor.handle(.start, at: t0)
        #expect(supervisor.handle(.stop, at: t0)
                == [.cancelRetry, .cancelConnectTimeout, .closeConnection, .finish(.requested)])
        #expect(supervisor.phase == .stopped(.requested))

        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(40))
        #expect(supervisor.handle(.stop, at: t0) == [.cancelRetry, .cancelConnectTimeout, .finish(.requested)])
        // A timer or abort arriving later changes nothing any more.
        #expect(supervisor.handle(.retryTimerFired, at: t0).isEmpty)
        #expect(supervisor.handle(.disconnected(.pingTimeout), at: t0).isEmpty)
        #expect(supervisor.handle(.connected, at: t0).isEmpty)
        #expect(supervisor.phase == .stopped(.requested))

        // Starting again resets everything.
        #expect(supervisor.handle(.start, at: t0).first == .connect(attempt: 0))
        #expect(!supervisor.hasConnected)
    }

    @Test func maximumAttemptsEndsSession() {
        var limited = policy
        limited.maximumAttempts = 2
        var supervisor = makeSupervisor(limited)
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(60))
        _ = supervisor.handle(.retryTimerFired, at: t0)
        _ = supervisor.handle(.disconnected(.connectFailed("1")), at: t0)
        _ = supervisor.handle(.retryTimerFired, at: t0)
        let actions = supervisor.handle(.disconnected(.connectFailed("2")), at: t0)
        #expect(actions.last == .finish(.connectFailed("2")))
        #expect(!supervisor.isActive)
    }

    @Test func noNetworkWaitsWithoutCountingAndRetriesImmediately() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        #expect(supervisor.handle(.network(available: false, requiresReconnect: false), at: t0).isEmpty)
        #expect(supervisor.phase == .connected)
        // Connection breaks off without a network: no timer, just wait.
        #expect(supervisor.handle(.disconnected(.connectionLost(nil)), at: t0 + .seconds(60)) == [.cancelConnectTimeout])
        #expect(supervisor.phase == .waitingForNetwork(attempt: 1))
        #expect(supervisor.isReconnecting)
        // Further notifications without a network change nothing.
        #expect(supervisor.handle(.network(available: false, requiresReconnect: false), at: t0).isEmpty)
        // Network back: connect immediately.
        #expect(supervisor.handle(.network(available: true, requiresReconnect: true), at: t0)
                == [.connect(attempt: 1), .scheduleConnectTimeout(.seconds(20))])
    }

    @Test func networkLossDuringWaitCancelsTimer() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.connectionLost(nil)), at: t0 + .seconds(60))
        _ = supervisor.handle(.retryTimerFired, at: t0)
        _ = supervisor.handle(.disconnected(.connectFailed("x")), at: t0)
        #expect(supervisor.phase == .waitingToRetry(attempt: 2, delay: .seconds(2)))
        #expect(supervisor.handle(.network(available: false, requiresReconnect: false), at: t0) == [.cancelRetry])
        #expect(supervisor.phase == .waitingForNetwork(attempt: 2))
        // A late timer starts nothing.
        #expect(supervisor.handle(.retryTimerFired, at: t0).isEmpty)
        #expect(supervisor.handle(.network(available: true, requiresReconnect: false), at: t0).first == .connect(attempt: 2))
    }

    @Test func networkReturningDuringWaitSkipsDelay() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(60))
        // Small change on the same network: the waiting time runs on.
        #expect(supervisor.handle(.network(available: true, requiresReconnect: false), at: t0).isEmpty)
        #expect(supervisor.phase == .waitingToRetry(attempt: 1, delay: .seconds(1)))
        #expect(supervisor.handle(.network(available: true, requiresReconnect: true), at: t0)
                == [.cancelRetry, .connect(attempt: 1), .scheduleConnectTimeout(.seconds(20))])
    }

    @Test func interfaceChangeWhileConnectedReconnectsAtOnce() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        // Same network, only details changed: do nothing.
        #expect(supervisor.handle(.network(available: true, requiresReconnect: false), at: t0).isEmpty)
        #expect(supervisor.handle(.network(available: true, requiresReconnect: true), at: t0 + .seconds(60))
                == [.closeConnection, .connect(attempt: 1), .scheduleConnectTimeout(.seconds(20))])
        #expect(supervisor.isReconnecting)
        guard case .connectionLost(let reason) = supervisor.lastCause else {
            Issue.record("\(String(describing: supervisor.lastCause))"); return
        }
        #expect(matchesLocalized(reason, en: "network change", de: "Netzwechsel"))
        // If the setup succeeds, everything is back to normal.
        #expect(supervisor.handle(.connected, at: t0 + .seconds(61)) == [.cancelConnectTimeout])
        #expect(!supervisor.isReconnecting)
    }

    @Test func connectTimeoutDuringReconnectRetries() {
        var supervisor = makeSupervisor()
        connected(&supervisor)
        _ = supervisor.handle(.disconnected(.pingTimeout), at: t0 + .seconds(60))
        _ = supervisor.handle(.retryTimerFired, at: t0 + .seconds(61))
        let actions = supervisor.handle(.connectTimedOut, at: t0 + .seconds(81))
        #expect(actions == [.cancelConnectTimeout, .closeConnection, .scheduleRetry(.seconds(2))])
        // The late abort of the closed client does not count twice.
        #expect(supervisor.handle(.disconnected(.connectionLost(nil)), at: t0 + .seconds(81)).isEmpty)
        #expect(supervisor.handle(.connectTimedOut, at: t0).isEmpty)
    }
}
