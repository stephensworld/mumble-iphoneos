// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Push-to-talk from several sources. Transmitting continues as long as at
/// least one source is active.
///
/// - Held sources (`screen`, `system`, `bluetoothMic`) report press and
///   release.
/// - Latching sources (`headset`, `shortcut`) toggle, because a headset
///   button or a shortcut cannot be held. `timeLimit` applies to them:
///   after it, the transmission ends by itself, so that a forgotten
///   toggle (e.g. on a radio gateway) does not transmit
///   permanently.
public struct PushToTalkLatch: Sendable, Equatable {
    public enum Source: String, Sendable, CaseIterable {
        /// Button on the screen (hold).
        case screen
        /// Button on the headset or on the headphone remote.
        case headset
        /// Shortcut, Siri or Action button.
        case shortcut
        /// System button of the Push to Talk framework.
        case system
        /// PTT button of a Bluetooth LE hand microphone (hold).
        case bluetoothMic

        public var isLatching: Bool {
            switch self {
            case .screen, .system, .bluetoothMic: false
            case .headset, .shortcut: true
            }
        }
    }

    public private(set) var activeSources: Set<Source> = []
    /// Maximum duration for latching sources; `nil` without a limit.
    public var timeLimit: Duration?
    private var latchedSince: ContinuousClock.Instant?

    public init(timeLimit: Duration? = .seconds(120)) {
        self.timeLimit = timeLimit
    }

    public var isActive: Bool { !activeSources.isEmpty }

    /// Time at which latching sources end (`nil`: none active or
    /// no limit).
    public var deadline: ContinuousClock.Instant? {
        guard let timeLimit, let latchedSince else { return nil }
        return latchedSince + timeLimit
    }

    /// Source active. Returns `true` if `isActive` changed.
    @discardableResult
    public mutating func press(_ source: Source, at now: ContinuousClock.Instant = .now) -> Bool {
        let was = isActive
        activeSources.insert(source)
        if source.isLatching, latchedSince == nil { latchedSince = now }
        return was != isActive
    }

    /// Source released.
    @discardableResult
    public mutating func release(_ source: Source) -> Bool {
        let was = isActive
        activeSources.remove(source)
        updateLatch()
        return was != isActive
    }

    /// Toggle: if a latching source or `source` itself is active, all
    /// latching sources and `source` end; otherwise `source` becomes active.
    @discardableResult
    public mutating func toggle(_ source: Source, at now: ContinuousClock.Instant = .now) -> Bool {
        if activeSources.contains(source) || activeSources.contains(where: \.isLatching) {
            let was = isActive
            activeSources = activeSources.filter { !$0.isLatching && $0 != source }
            updateLatch()
            return was != isActive
        }
        return press(source, at: now)
    }

    /// End everything (interruption, disconnect, other transmit mode).
    @discardableResult
    public mutating func releaseAll() -> Bool {
        let was = isActive
        activeSources.removeAll()
        latchedSince = nil
        return was
    }

    /// Ends latching sources when `timeLimit` has expired. Returns
    /// `true` if something was ended.
    @discardableResult
    public mutating func expire(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let deadline, now >= deadline else { return false }
        activeSources = activeSources.filter { !$0.isLatching }
        latchedSince = nil
        return true
    }

    private mutating func updateLatch() {
        if !activeSources.contains(where: \.isLatching) { latchedSince = nil }
    }
}
