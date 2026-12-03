// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol

/// Hält den Zustand einer Serververbindung und verteilt Änderungen.
///
/// Eingehende Control-Nachrichten werden mit `handle(_:)` angewendet.
/// Beobachter abonnieren Ereignisse (`events()`) oder unveränderliche
/// Schnappschüsse (`snapshots()`), etwa für ein ViewModel auf dem Main Actor.
public actor ServerSession {
    public private(set) var state: ServerState

    private var eventContinuations: [Int: AsyncStream<ServerEvent>.Continuation] = [:]
    private var snapshotContinuations: [Int: AsyncStream<ServerState>.Continuation] = [:]
    private var nextSubscriberID = 0

    public init(state: ServerState = ServerState()) {
        self.state = state
    }

    deinit {
        for continuation in eventContinuations.values { continuation.finish() }
        for continuation in snapshotContinuations.values { continuation.finish() }
    }

    /// Wendet eine Nachricht an und benachrichtigt die Abonnenten.
    @discardableResult
    public func handle(_ message: ControlMessage) -> [ServerEvent] {
        let events = state.apply(message)
        publish(events)
        return events
    }

    /// Wendet mehrere Nachrichten an; Schnappschüsse werden nur einmal verschickt.
    @discardableResult
    public func handle<S: Sequence & Sendable>(_ messages: S) -> [ServerEvent] where S.Element == ControlMessage {
        let events = state.apply(messages)
        publish(events)
        return events
    }

    /// Setzt den Sprechstatus eines Benutzers.
    @discardableResult
    public func setTalking(_ session: UInt32, _ isTalking: Bool, context: UInt32 = 0) -> [ServerEvent] {
        let events = state.setTalking(session, isTalking, context: context)
        publish(events)
        return events
    }

    /// Setzt den Zustand zurück, z. B. vor einem neuen Verbindungsaufbau.
    public func reset() {
        state = ServerState()
        for continuation in snapshotContinuations.values { continuation.yield(state) }
    }

    /// Strom aller Ereignisse ab dem Zeitpunkt des Abonnierens.
    public func events(bufferingPolicy: AsyncStream<ServerEvent>.Continuation.BufferingPolicy = .unbounded)
        -> AsyncStream<ServerEvent>
    {
        let (stream, continuation) = AsyncStream.makeStream(of: ServerEvent.self, bufferingPolicy: bufferingPolicy)
        let id = makeSubscriberID()
        eventContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventSubscriber(id) }
        }
        return stream
    }

    /// Strom von Schnappschüsssen; beginnt mit dem aktuellen Zustand und
    /// behält bei langsamen Lesern nur den neuesten.
    public func snapshots() -> AsyncStream<ServerState> {
        let (stream, continuation) = AsyncStream.makeStream(of: ServerState.self, bufferingPolicy: .bufferingNewest(1))
        let id = makeSubscriberID()
        snapshotContinuations[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotSubscriber(id) }
        }
        return stream
    }

    private func publish(_ events: [ServerEvent]) {
        guard !events.isEmpty else { return }
        for continuation in eventContinuations.values {
            for event in events { continuation.yield(event) }
        }
        for continuation in snapshotContinuations.values { continuation.yield(state) }
    }

    private func makeSubscriberID() -> Int {
        nextSubscriberID += 1
        return nextSubscriberID
    }

    private func removeEventSubscriber(_ id: Int) { eventContinuations[id] = nil }
    private func removeSnapshotSubscriber(_ id: Int) { snapshotContinuations[id] = nil }
}
