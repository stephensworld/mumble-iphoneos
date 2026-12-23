// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleClient

@Suite("Hangover of talking indicators")
struct TalkHangoverTests {
    private let t0 = ContinuousClock.now

    @Test func endAppliesAfterHold() {
        var hangover = TalkHangover(hold: .milliseconds(400))
        hangover.started(5)
        let deadline = hangover.ended(5, at: t0)
        #expect(deadline == t0 + .milliseconds(400))
        #expect(hangover.nextDeadline == deadline)
        #expect(hangover.due(at: t0 + .milliseconds(399)).isEmpty)
        #expect(hangover.due(at: t0 + .milliseconds(400)) == [5])
        #expect(hangover.nextDeadline == nil)
        #expect(hangover.due(at: t0 + .seconds(1)).isEmpty)
    }

    @Test func restartWithinHoldCancelsEnd() {
        var hangover = TalkHangover(hold: .milliseconds(400))
        hangover.ended(5, at: t0)
        hangover.started(5)
        #expect(!hangover.isPending(5))
        #expect(hangover.due(at: t0 + .seconds(1)).isEmpty)
    }

    @Test func usersAreIndependent() {
        var hangover = TalkHangover(hold: .milliseconds(400))
        hangover.ended(1, at: t0)
        hangover.ended(2, at: t0 + .milliseconds(200))
        hangover.started(3)
        #expect(hangover.nextDeadline == t0 + .milliseconds(400))
        #expect(hangover.due(at: t0 + .milliseconds(500)) == [1])
        #expect(hangover.due(at: t0 + .milliseconds(600)) == [2])
    }

    @Test func laterEndMovesDeadline() {
        var hangover = TalkHangover(hold: .milliseconds(400))
        hangover.ended(1, at: t0)
        hangover.ended(1, at: t0 + .milliseconds(300))
        #expect(hangover.due(at: t0 + .milliseconds(500)).isEmpty)
        #expect(hangover.due(at: t0 + .milliseconds(700)) == [1])
        hangover.ended(1, at: t0)
        hangover.reset()
        #expect(hangover.nextDeadline == nil)
    }
}
