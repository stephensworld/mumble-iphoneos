// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Zuverlässiger, verschlüsselter Bytestrom zum Server (TLS über TCP).
///
/// Implementierungen: `NetworkTransport` (Network.framework, nur Apple),
/// `InMemoryTransport` (Tests, Vorschauen). Das Framing liegt darüber in
/// `ControlConnection`; ein Transport kennt nur Bytes.
public protocol ByteStreamTransport: Sendable {
    /// Baut die Verbindung auf und kehrt zurück, sobald Daten gesendet
    /// werden können (TLS-Handshake abgeschlossen).
    func connect() async throws

    /// Sendet Bytes. Kehrt zurück, wenn der Transport sie übernommen hat.
    func send(_ bytes: [UInt8]) async throws

    /// Empfangene Daten in beliebig großen Stücken. Endet beim Schließen
    /// der Verbindung, mit Fehler bei einem Abbruch. Nur ein Leser.
    var incoming: AsyncThrowingStream<[UInt8], any Error> { get }

    /// Schließt die Verbindung. Mehrfaches Aufrufen ist erlaubt.
    func close() async
}

/// Fehler auf Transportebene.
public enum TransportError: Error, Sendable, Equatable {
    case notConnected
    case alreadyConnected
    case closed
    case connectionFailed(String)
    case serverCertificateRejected
}
