// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Delays the end of a talking indicator, so that short gaps in a
/// transmission (jitter buffer running empty, a quick release and press of
/// push-to-talk) do not let the indicator flicker. A start is shown at
/// once and cancels a pending end.
public struct TalkHangover: Sendable {
    /// How long "talking" stays after the last end.
    public var hold: Duration
    private var pendingEnds: [UInt32: ContinuousClock.Instant] = [:]

    public init(hold: Duration = .milliseconds(400)) {
        self.hold = hold
    }

    /// Talking started: a pending end of `session` is dropped.
    public mutating func started(_ session: UInt32) {
        pendingEnds[session] = nil
    }

    /// Talking ended: the end applies at the returned time, unless
    /// `started` comes first.
    @discardableResult
    public mutating func ended(_ session: UInt32, at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        let deadline = now + hold
        pendingEnds[session] = deadline
        return deadline
    }

    /// Whether an end of `session` is pending.
    public func isPending(_ session: UInt32) -> Bool { pendingEnds[session] != nil }

    /// Earliest pending end (`nil`: none).
    public var nextDeadline: ContinuousClock.Instant? { pendingEnds.values.min() }

    /// Ends that are due at `now`; they are removed.
    public mutating func due(at now: ContinuousClock.Instant = .now) -> [UInt32] {
        let due = pendingEnds.filter { $0.value <= now }.map(\.key).sorted()
        for session in due { pendingEnds[session] = nil }
        return due
    }

    /// Drops all pending ends.
    public mutating func reset() {
        pendingEnds.removeAll()
    }
}
