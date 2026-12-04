// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Wartezeiten zwischen Verbindungsversuchen: exponentiell wachsend mit
/// Zufallsanteil, nach oben begrenzt.
public struct ReconnectPolicy: Sendable, Equatable {
    /// Wartezeit vor dem ersten neuen Versuch.
    public var initialDelay: Duration
    /// Faktor pro weiterem Versuch.
    public var multiplier: Double
    /// Obergrenze der Wartezeit.
    public var maximumDelay: Duration
    /// Zufallsanteil (0…1): Die Wartezeit liegt zwischen `(1 - jitter)` und
    /// `1` mal dem exponentiellen Wert, damit nach einem Serverneustart
    /// nicht alle Clients gleichzeitig kommen.
    public var jitter: Double
    /// Höchstzahl der Versuche in Folge; `nil` versucht es unbegrenzt (für
    /// Gateways, die dauerhaft verbunden bleiben sollen).
    public var maximumAttempts: Int?
    /// So lange muss eine Verbindung stehen, bis der Zähler wieder bei
    /// null beginnt. Bricht sie früher ab, wächst die Wartezeit weiter.
    public var stableConnection: Duration
    /// Längste Zeit für einen Verbindungsaufbau bis „verbunden“.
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

    /// Wartezeit vor Versuch `attempt` (ab 1). `random` liegt in 0..<1.
    public func delay(forAttempt attempt: Int, random: Double) -> Duration {
        let exponent = Double(max(0, attempt - 1))
        let base = initialDelay.seconds * pow(multiplier, exponent)
        let capped = min(base, maximumDelay.seconds)
        let factor = 1 - jitter * min(max(random, 0), 1)
        return .milliseconds(Int64((capped * factor * 1_000).rounded()))
    }
}

/// Zustandsautomat für Verbinden, automatisches Wiederverbinden und
/// Netzwechsel. Rein: Er bekommt Ereignisse (mit Zeitpunkt) und liefert
/// Aktionen; Zeitgeber, Client und Netzbeobachtung führt der Aufrufer aus.
///
/// Regeln:
/// - Automatisch neu verbunden wird erst, nachdem die Sitzung einmal
///   verbunden war; scheitert schon der erste Versuch, endet sie (Tippfehler
///   in der Adresse sollen nicht endlos probiert werden).
/// - Kick, Bann, falsches Passwort, abgelehntes Zertifikat oder eigene
///   Trennung beenden die Sitzung (`DisconnectCause.allowsReconnect`).
/// - Ohne Netz wird nicht gezählt und nicht probiert; kommt das Netz
///   zurück oder wechselt es während einer Wartezeit, folgt sofort ein
///   Versuch.
/// - Wechselt das Netz so, dass die bestehende Verbindung nicht mehr trägt
///   (`requiresReconnect`), wird sofort neu aufgebaut.
public struct ReconnectSupervisor: Sendable {
    public enum Phase: Sendable, Equatable {
        /// Keine Sitzung.
        case idle
        /// Verbindungsaufbau läuft; `attempt` 0 ist der erste Aufbau.
        case connecting(attempt: Int)
        case connected
        /// Wartet `delay` bis Versuch `attempt`.
        case waitingToRetry(attempt: Int, delay: Duration)
        /// Wartet auf Netz für Versuch `attempt`.
        case waitingForNetwork(attempt: Int)
        /// Sitzung beendet, ohne neuen Versuch.
        case stopped(DisconnectCause)
    }

    public enum Event: Sendable, Equatable {
        /// Benutzer will verbinden.
        case start
        /// Benutzer trennt.
        case stop
        /// Anmeldung abgeschlossen.
        case connected
        /// Verbindung beendet oder Aufbau gescheitert.
        case disconnected(DisconnectCause)
        /// Wartezeit abgelaufen.
        case retryTimerFired
        /// Verbindungsaufbau dauert zu lange.
        case connectTimedOut
        /// Netz verfügbar oder nicht; `requiresReconnect`: die bisherige
        /// Verbindung trägt nicht mehr (Schnittstelle weg oder besser).
        case network(available: Bool, requiresReconnect: Bool)
    }

    public enum Action: Sendable, Equatable {
        /// Neuen Client anlegen und verbinden (alter ist bereits beendet).
        case connect(attempt: Int)
        /// Laufenden Client beenden (ohne die Sitzung zu beenden).
        case closeConnection
        /// Zeitgeber für `retryTimerFired` stellen.
        case scheduleRetry(Duration)
        case cancelRetry
        /// Zeitgeber für `connectTimedOut` stellen bzw. löschen.
        case scheduleConnectTimeout(Duration)
        case cancelConnectTimeout
        /// Sitzung ist zu Ende (Audio freigeben, Liste zeigen).
        case finish(DisconnectCause)
    }

    public let policy: ReconnectPolicy
    public private(set) var phase: Phase = .idle
    /// Sitzung war seit `start` mindestens einmal verbunden.
    public private(set) var hasConnected = false
    public private(set) var isNetworkAvailable = true
    /// Letzter Grund für einen neuen Versuch, für die Anzeige.
    public private(set) var lastCause: DisconnectCause?
    private var connectedAt: ContinuousClock.Instant?
    private var failures = 0
    private let random: @Sendable () -> Double

    public init(policy: ReconnectPolicy = .init(),
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.policy = policy
        self.random = random
    }

    /// Sitzung aktiv: verbunden, im Aufbau oder im Wiederverbinden.
    public var isActive: Bool {
        switch phase {
        case .idle, .stopped: false
        default: true
        }
    }

    /// Wartet auf einen neuen Versuch (Zeit oder Netz).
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
            return connectionEnded(.connectFailed("Zeitüberschreitung beim Verbinden"), closing: true)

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
                // Anderes Netz: nicht bis zum Ablauf warten. Kleinere
                // Änderungen am selben Netz lassen die Wartezeit laufen.
                guard requiresReconnect else { return [] }
                return [.cancelRetry] + beginConnecting(attempt: attempt)
            case .waitingForNetwork(let attempt):
                guard available else { return [] }
                return beginConnecting(attempt: attempt)
            case .connected, .connecting:
                // Ohne Netz meldet sich die Verbindung selbst (Fehler oder
                // Ping-Zeitlimit); bei einem Wechsel sofort neu aufbauen.
                guard available, requiresReconnect else { return [] }
                if case .connected = phase, let connectedAt, now - connectedAt >= policy.stableConnection {
                    failures = 0
                }
                connectedAt = nil
                lastCause = .connectionLost("Netzwechsel")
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
