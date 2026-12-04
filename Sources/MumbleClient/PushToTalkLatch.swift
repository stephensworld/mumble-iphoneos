// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Sprechtaste aus mehreren Quellen. Gesendet wird, solange mindestens
/// eine Quelle aktiv ist.
///
/// - Gehaltene Quellen (`screen`, `system`) melden Drücken und Loslassen.
/// - Rastende Quellen (`headset`, `shortcut`) schalten um, weil eine
///   Headset-Taste oder ein Kurzbefehl kein Halten kennt. Für sie gilt
///   `timeLimit`: Danach endet die Übertragung von selbst, damit ein
///   vergessenes Umschalten (etwa an einem Funk-Gateway) nicht dauerhaft
///   sendet.
public struct PushToTalkLatch: Sendable, Equatable {
    public enum Source: String, Sendable, CaseIterable {
        /// Knopf auf dem Bildschirm (halten).
        case screen
        /// Taste am Headset oder an der Kopfhörer-Fernbedienung.
        case headset
        /// Kurzbefehl, Siri oder Aktionstaste.
        case shortcut
        /// Systemknopf des Push-to-Talk-Frameworks.
        case system

        public var isLatching: Bool {
            switch self {
            case .screen, .system: false
            case .headset, .shortcut: true
            }
        }
    }

    public private(set) var activeSources: Set<Source> = []
    /// Höchstdauer für rastende Quellen; `nil` ohne Grenze.
    public var timeLimit: Duration?
    private var latchedSince: ContinuousClock.Instant?

    public init(timeLimit: Duration? = .seconds(120)) {
        self.timeLimit = timeLimit
    }

    public var isActive: Bool { !activeSources.isEmpty }

    /// Zeitpunkt, zu dem rastende Quellen enden (`nil`: keine aktiv oder
    /// keine Grenze).
    public var deadline: ContinuousClock.Instant? {
        guard let timeLimit, let latchedSince else { return nil }
        return latchedSince + timeLimit
    }

    /// Quelle aktiv. Liefert `true`, wenn sich `isActive` geändert hat.
    @discardableResult
    public mutating func press(_ source: Source, at now: ContinuousClock.Instant = .now) -> Bool {
        let was = isActive
        activeSources.insert(source)
        if source.isLatching, latchedSince == nil { latchedSince = now }
        return was != isActive
    }

    /// Quelle losgelassen.
    @discardableResult
    public mutating func release(_ source: Source) -> Bool {
        let was = isActive
        activeSources.remove(source)
        updateLatch()
        return was != isActive
    }

    /// Umschalten: Ist eine rastende Quelle oder `source` selbst aktiv,
    /// enden alle rastenden Quellen und `source`; sonst wird `source` aktiv.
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

    /// Alles beenden (Unterbrechung, Trennung, anderer Sendemodus).
    @discardableResult
    public mutating func releaseAll() -> Bool {
        let was = isActive
        activeSources.removeAll()
        latchedSince = nil
        return was
    }

    /// Beendet rastende Quellen, wenn `timeLimit` abgelaufen ist. Liefert
    /// `true`, wenn dabei etwas beendet wurde.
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
