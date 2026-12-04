// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleAudio

@Suite("Audio engine health")
struct AudioEngineHealthTests {
    @Test func stoppedEngineIsRebuiltWhileNeeded() {
        // The case that let iOS suspend the app: stopped while idle (no
        // speaker), must be repaired without waiting for a voice frame.
        #expect(AudioEngineHealth.evaluate(isNeeded: true, isInterrupted: false, isEngineRunning: false,
                                           isKeepAlivePlaying: false) == .rebuild)
    }

    @Test func runningEngineWithKeepAliveIsHealthy() {
        #expect(AudioEngineHealth.evaluate(isNeeded: true, isInterrupted: false, isEngineRunning: true,
                                           isKeepAlivePlaying: true) == .healthy)
    }

    @Test func stoppedKeepAliveIsRestartedWithoutRebuild() {
        #expect(AudioEngineHealth.evaluate(isNeeded: true, isInterrupted: false, isEngineRunning: true,
                                           isKeepAlivePlaying: false) == .restartKeepAlive)
    }

    @Test func nothingDuringInterruptionOrWithoutSession() {
        #expect(AudioEngineHealth.evaluate(isNeeded: true, isInterrupted: true, isEngineRunning: false,
                                           isKeepAlivePlaying: false) == .idle)
        #expect(AudioEngineHealth.evaluate(isNeeded: false, isInterrupted: false, isEngineRunning: false,
                                           isKeepAlivePlaying: false) == .idle)
    }
}

@Suite("Audio across foreground and background")
struct AudioLifecycleTests {
    @Test func backgroundKeepsAudioRunning() {
        // Going to the background only checks the engine; it never stops
        // audio or the connection.
        let actions = AudioLifecycle.actions(isActive: false, isSessionActive: true, isAudioSuspended: false,
                                             isWaitingToReconnect: true)
        #expect(actions == [.ensureAudioRunning])
    }

    @Test func backgroundDoesNotResumeInterruptedAudio() {
        let actions = AudioLifecycle.actions(isActive: false, isSessionActive: true, isAudioSuspended: true,
                                             isWaitingToReconnect: false)
        #expect(actions.isEmpty)
    }

    @Test func foregroundChecksAudioAndReconnects() {
        #expect(AudioLifecycle.actions(isActive: true, isSessionActive: true, isAudioSuspended: false,
                                       isWaitingToReconnect: true) == [.ensureAudioRunning, .reconnectNow])
        #expect(AudioLifecycle.actions(isActive: true, isSessionActive: true, isAudioSuspended: true,
                                       isWaitingToReconnect: false) == [.resumeAudio])
    }

    @Test func nothingWithoutSession() {
        #expect(AudioLifecycle.actions(isActive: false, isSessionActive: false, isAudioSuspended: false,
                                       isWaitingToReconnect: false).isEmpty)
        #expect(AudioLifecycle.actions(isActive: true, isSessionActive: false, isAudioSuspended: true,
                                       isWaitingToReconnect: true).isEmpty)
    }
}

@Suite("Resuming and watchdog")
struct AudioWatchdogTests {
    @Test func foregroundResumesEndlessInterruption() {
        #expect(AudioLifecycle.shouldResume(after: .idle, isForegroundTransition: true))
        #expect(!AudioLifecycle.shouldResume(after: .healthy, isForegroundTransition: true))
        #expect(!AudioLifecycle.shouldResume(after: .restartKeepAlive, isForegroundTransition: true))
    }

    @Test func watchdogNeverResumesInterruption() {
        // E.g. during Siri or a call.
        #expect(!AudioLifecycle.shouldResume(after: .idle, isForegroundTransition: false))
    }

    @Test func watchdogSkipsSuspendedAudio() {
        #expect(!AudioWatchdogSchedule.shouldCheck(isAudioSuspended: true))
        #expect(AudioWatchdogSchedule.shouldCheck(isAudioSuspended: false))
    }

    @Test func watchdogBacksOffAfterFailures() {
        var schedule = AudioWatchdogSchedule(baseInterval: .seconds(5), maximumInterval: .seconds(60))
        #expect(schedule.nextInterval == .seconds(5))
        schedule.record(success: false)
        #expect(schedule.nextInterval == .seconds(10))
        schedule.record(success: false)
        #expect(schedule.nextInterval == .seconds(20))
        schedule.record(success: false)
        #expect(schedule.nextInterval == .seconds(40))
        schedule.record(success: false)
        #expect(schedule.nextInterval == .seconds(60))
        for _ in 0..<100 { schedule.record(success: false) }
        #expect(schedule.nextInterval == .seconds(60))
        schedule.record(success: true)
        #expect(schedule.nextInterval == .seconds(5))
    }
}
