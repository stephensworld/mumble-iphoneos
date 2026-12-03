// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Unzuverlässiger Datagramm-Kanal zum Server (UDP) für Sprache und Ping.
///
/// Implementierungen: `NetworkDatagramTransport` (Network.framework, nur
/// Apple), `InMemoryDatagramTransport` (Tests). Verschlüsselung und
/// Paketformat liegen darüber; ein Transport kennt nur Datagramme.
public protocol DatagramTransport: Sendable {
    /// Bereitet den Kanal vor. Bei UDP gibt es keinen Handshake; die
    /// Methode kehrt zurück, sobald gesendet werden kann.
    func connect() async throws

    /// Sendet ein Datagramm. Verluste werden nicht gemeldet.
    func send(_ datagram: [UInt8]) async throws

    /// Empfangene Datagramme. Endet beim Schließen. Nur ein Leser.
    var incoming: AsyncStream<[UInt8]> { get }

    /// Schließt den Kanal. Mehrfaches Aufrufen ist erlaubt.
    func close() async
}

/// Datagramm-Kanal ohne Netz für Tests: Gesendetes landet in `outgoing`,
/// Empfangenes wird mit `deliver(_:)` eingespeist. Mit `isBlocked` lässt
/// sich ein gesperrter UDP-Weg nachbilden.
public actor InMemoryDatagramTransport: DatagramTransport {
    public nonisolated let incoming: AsyncStream<[UInt8]>
    public nonisolated let outgoing: AsyncStream<[UInt8]>

    private let incomingContinuation: AsyncStream<[UInt8]>.Continuation
    private let outgoingContinuation: AsyncStream<[UInt8]>.Continuation
    public private(set) var isConnected = false
    public private(set) var isClosed = false
    /// Verwirft alles in beide Richtungen.
    public var isBlocked = false
    public private(set) var sentDatagrams: [[UInt8]] = []

    public init() {
        (incoming, incomingContinuation) = AsyncStream.makeStream(of: [UInt8].self)
        (outgoing, outgoingContinuation) = AsyncStream.makeStream(of: [UInt8].self)
    }

    public func connect() async throws {
        guard !isClosed else { throw TransportError.closed }
        isConnected = true
    }

    public func send(_ datagram: [UInt8]) async throws {
        guard isConnected, !isClosed else { throw TransportError.notConnected }
        guard !isBlocked else { return }
        sentDatagrams.append(datagram)
        outgoingContinuation.yield(datagram)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        incomingContinuation.finish()
        outgoingContinuation.finish()
    }

    public func setBlocked(_ blocked: Bool) {
        isBlocked = blocked
    }

    /// Speist ein Datagramm ein, als käme es vom Server.
    public func deliver(_ datagram: [UInt8]) {
        guard !isBlocked else { return }
        incomingContinuation.yield(datagram)
    }
}
