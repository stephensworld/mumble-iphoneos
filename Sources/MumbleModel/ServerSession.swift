// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol

/// Holds the state of a server connection and distributes changes.
///
/// Incoming control messages are applied with `handle(_:)`.
/// Observers subscribe to events (`events()`) or immutable
/// snapshots (`snapshots()`), e.g. for a view model on the main actor.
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

    /// Applies a message and notifies the subscribers.
    @discardableResult
    public func handle(_ message: ControlMessage) -> [ServerEvent] {
        let events = state.apply(message)
        publish(events)
        return events
    }

    /// Applies several messages; snapshots are sent only once.
    @discardableResult
    public func handle<S: Sequence & Sendable>(_ messages: S) -> [ServerEvent] where S.Element == ControlMessage {
        let events = state.apply(messages)
        publish(events)
        return events
    }

    /// Sets the talking state of a user.
    @discardableResult
    public func setTalking(_ session: UInt32, _ isTalking: Bool, context: UInt32 = 0) -> [ServerEvent] {
        let events = state.setTalking(session, isTalking, context: context)
        publish(events)
        return events
    }

    /// Resets the state, e.g. before a new connection attempt.
    public func reset() {
        state = ServerState()
        for continuation in snapshotContinuations.values { continuation.yield(state) }
    }

    /// Stream of all events from the moment of subscribing.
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

    /// Stream of snapshots; starts with the current state and keeps only the
    /// newest one for slow readers.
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
