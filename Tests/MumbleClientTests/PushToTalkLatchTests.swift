// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleClient

@Suite("Push-to-talk from several sources")
struct PushToTalkLatchTests {
    private let t0 = ContinuousClock.now

    @Test func screenButtonIsHeld() {
        var latch = PushToTalkLatch()
        #expect(latch.press(.screen, at: t0) == true)
        #expect(latch.isActive)
        #expect(latch.deadline == nil)
        #expect(latch.press(.screen, at: t0) == false)
        #expect(latch.release(.screen) == true)
        #expect(!latch.isActive)
        #expect(latch.release(.screen) == false)
    }

    @Test func headsetToggles() {
        var latch = PushToTalkLatch(timeLimit: .seconds(60))
        #expect(latch.toggle(.headset, at: t0) == true)
        #expect(latch.isActive)
        #expect(latch.deadline == t0 + .seconds(60))
        #expect(latch.toggle(.headset, at: t0 + .seconds(5)) == true)
        #expect(!latch.isActive)
        #expect(latch.deadline == nil)
    }

    @Test func shortcutStopsHeadsetTransmission() {
        var latch = PushToTalkLatch()
        latch.toggle(.headset, at: t0)
        // A second trigger from another source ends it instead of doubling.
        #expect(latch.toggle(.shortcut, at: t0) == true)
        #expect(!latch.isActive)
    }

    @Test func heldScreenSurvivesToggleOff() {
        var latch = PushToTalkLatch()
        latch.toggle(.headset, at: t0)
        latch.press(.screen, at: t0)
        #expect(latch.toggle(.headset, at: t0) == false)
        #expect(latch.activeSources == [.screen])
        #expect(latch.release(.screen) == true)
    }

    @Test func toggleWhileScreenHeldStartsLatch() {
        var latch = PushToTalkLatch()
        latch.press(.screen, at: t0)
        #expect(latch.toggle(.headset, at: t0) == false)
        #expect(latch.activeSources == [.screen, .headset])
        // Releasing on the screen: the headset keeps transmitting.
        #expect(latch.release(.screen) == false)
        #expect(latch.isActive)
    }

    @Test func timeLimitEndsLatchedSourcesOnly() {
        var latch = PushToTalkLatch(timeLimit: .seconds(120))
        latch.toggle(.shortcut, at: t0)
        latch.press(.system, at: t0 + .seconds(10))
        #expect(latch.expire(at: t0 + .seconds(119)) == false)
        #expect(latch.expire(at: t0 + .seconds(120)) == true)
        #expect(latch.activeSources == [.system])
        #expect(latch.deadline == nil)
        #expect(latch.expire(at: t0 + .seconds(500)) == false)
    }

    @Test func deadlineCountsFromFirstLatch() {
        var latch = PushToTalkLatch(timeLimit: .seconds(30))
        latch.press(.headset, at: t0)
        latch.press(.shortcut, at: t0 + .seconds(20))
        #expect(latch.deadline == t0 + .seconds(30))
        latch.release(.headset)
        #expect(latch.deadline == t0 + .seconds(30))
        latch.release(.shortcut)
        #expect(latch.deadline == nil)
    }

    @Test func noLimitNeverExpires() {
        var latch = PushToTalkLatch(timeLimit: nil)
        latch.toggle(.headset, at: t0)
        #expect(latch.deadline == nil)
        #expect(latch.expire(at: t0 + .seconds(100_000)) == false)
        #expect(latch.isActive)
    }

    @Test func releaseAllEndsEverything() {
        var latch = PushToTalkLatch()
        #expect(latch.releaseAll() == false)
        latch.press(.screen, at: t0)
        latch.toggle(.headset, at: t0)
        #expect(latch.releaseAll() == true)
        #expect(!latch.isActive)
        #expect(latch.deadline == nil)
    }

    @Test func bluetoothMicIsHeld() {
        var latch = PushToTalkLatch(timeLimit: .seconds(30))
        #expect(!PushToTalkLatch.Source.bluetoothMic.isLatching)
        #expect(latch.press(.bluetoothMic, at: t0) == true)
        #expect(latch.deadline == nil)
        // Held: the time limit does not end it.
        #expect(latch.expire(at: t0 + .seconds(600)) == false)
        #expect(latch.isActive)
        #expect(latch.release(.bluetoothMic) == true)
        #expect(!latch.isActive)
    }

    @Test func bluetoothMicSurvivesToggleOffAndScreenRelease() {
        var latch = PushToTalkLatch()
        latch.press(.bluetoothMic, at: t0)
        latch.press(.screen, at: t0)
        #expect(latch.release(.screen) == false)
        #expect(latch.toggle(.headset, at: t0) == false)
        #expect(latch.toggle(.headset, at: t0) == false)
        #expect(latch.activeSources == [.bluetoothMic])
        #expect(latch.release(.bluetoothMic) == true)
    }
}
