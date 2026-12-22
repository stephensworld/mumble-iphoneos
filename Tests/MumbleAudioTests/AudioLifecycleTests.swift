// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleAudio

@Suite("Audio recovery")
struct AudioRecoveryTests {
    private func decide(_ trigger: AudioRecovery.Trigger, needed: Bool = true, interrupted: Bool = false,
                        running: Bool) -> AudioRecovery {
        AudioRecovery.decide(trigger: trigger, isNeeded: needed, isInterrupted: interrupted, isEngineRunning: running)
    }

    @Test func configurationChangeOfRunningEngineIsIgnored() {
        // E.g. the change reported for our own setup: no restart, no loop.
        #expect(decide(.configurationChange, running: true) == .none)
    }

    @Test func stoppedEngineIsRestartedInPlace() {
        #expect(decide(.configurationChange, running: false) == .restartInPlace)
        #expect(decide(.voiceFrame, running: false) == .restartInPlace)
    }

    @Test func backgroundNeverTouchesTheSession() {
        // iOS refuses to activate a session from the background ('!int').
        for running in [true, false] {
            for interrupted in [true, false] {
                let action = decide(.background, interrupted: interrupted, running: running)
                #expect(!action.touchesSession)
            }
        }
        #expect(decide(.background, running: true) == .none)
        #expect(decide(.background, running: false) == .restartInPlace)
        #expect(decide(.configurationChange, running: false).touchesSession == false)
        #expect(decide(.voiceFrame, running: false).touchesSession == false)
    }

    @Test func nothingDuringInterruption() {
        // E.g. during Siri or a call.
        #expect(decide(.configurationChange, interrupted: true, running: false) == .none)
        #expect(decide(.voiceFrame, interrupted: true, running: false) == .none)
        #expect(decide(.background, interrupted: true, running: false) == .none)
    }

    @Test func foregroundRepairsStoppedOrInterruptedAudio() {
        #expect(decide(.foreground, running: true) == .none)
        #expect(decide(.foreground, running: false) == .reconfigureAndRebuild)
        // An interruption that never reported its end.
        #expect(decide(.foreground, interrupted: true, running: false) == .reconfigureAndRebuild)
    }

    @Test func interruptionEndResumesOnlyWhenTheSystemSaysSo() {
        #expect(decide(.interruptionEnded(shouldResume: true), running: false) == .activateAndRestart)
        #expect(decide(.interruptionEnded(shouldResume: false), running: false) == .none)
    }

    @Test func mediaServicesResetRebuildsEverything() {
        #expect(decide(.mediaServicesReset, running: true) == .reconfigureAndRebuild)
        #expect(decide(.mediaServicesReset, running: false) == .reconfigureAndRebuild)
    }

    @Test func nothingWithoutSession() {
        let triggers: [AudioRecovery.Trigger] = [.configurationChange, .voiceFrame, .background, .foreground,
                                                 .interruptionEnded(shouldResume: true), .mediaServicesReset]
        for trigger in triggers {
            #expect(decide(trigger, needed: false, running: false) == .none)
        }
    }
}

@Suite("Audio restart limiter")
struct AudioRestartLimiterTests {
    @Test func enforcesMinimumInterval() {
        var limiter = AudioRestartLimiter(minimumInterval: .seconds(1), maximumBurst: 3, window: .seconds(10))
        let start = ContinuousClock.now
        #expect(limiter.earliestNext == nil)
        #expect(limiter.request(at: start) == .allowed)
        #expect(limiter.request(at: start + .milliseconds(500)) == .tooSoon)
        #expect(limiter.earliestNext == start + .seconds(1))
        #expect(limiter.request(at: start + .seconds(1)) == .allowed)
    }

    @Test func stopsARestartLoopAndReportsOnce() {
        var limiter = AudioRestartLimiter(minimumInterval: .seconds(1), maximumBurst: 3, window: .seconds(10))
        let start = ContinuousClock.now
        for second in 0..<3 {
            #expect(limiter.request(at: start + .seconds(second)) == .allowed)
        }
        #expect(limiter.request(at: start + .seconds(4)) == .exhausted(isFirstRefusal: true))
        #expect(limiter.request(at: start + .seconds(6)) == .exhausted(isFirstRefusal: false))
    }

    @Test func spreadOutRestartsAreAllowed() {
        var limiter = AudioRestartLimiter(minimumInterval: .seconds(1), maximumBurst: 2, window: .seconds(10))
        let start = ContinuousClock.now
        #expect(limiter.request(at: start) == .allowed)
        #expect(limiter.request(at: start + .seconds(2)) == .allowed)
        // The first restart is older than the window: no burst.
        #expect(limiter.request(at: start + .seconds(13)) == .allowed)
        #expect(!limiter.isExhausted)
    }

    @Test func staysExhaustedUntilReset() {
        var limiter = AudioRestartLimiter(minimumInterval: .seconds(1), maximumBurst: 2, window: .seconds(10))
        let start = ContinuousClock.now
        #expect(limiter.request(at: start) == .allowed)
        #expect(limiter.request(at: start + .seconds(2)) == .allowed)
        #expect(limiter.request(at: start + .seconds(4)) == .exhausted(isFirstRefusal: true))
        #expect(limiter.isExhausted)
        // No new burst after the window: given up until reset.
        #expect(limiter.request(at: start + .seconds(20)) == .exhausted(isFirstRefusal: false))
        #expect(limiter.request(at: start + .seconds(60)) == .exhausted(isFirstRefusal: false))
        limiter.reset()
        #expect(!limiter.isExhausted)
        #expect(limiter.request(at: start + .seconds(61)) == .allowed)
        #expect(limiter.request(at: start + .seconds(63)) == .allowed)
        #expect(limiter.request(at: start + .seconds(65)) == .exhausted(isFirstRefusal: true))
    }
}
