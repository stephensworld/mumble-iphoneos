// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Reliable, encrypted byte stream to the server (TLS over TCP).
///
/// Implementations: `NetworkTransport` (Network.framework, Apple only),
/// `InMemoryTransport` (tests, previews). Framing sits on top of it in
/// `ControlConnection`; a transport only knows bytes.
public protocol ByteStreamTransport: Sendable {
    /// Establishes the connection and returns as soon as data can be
    /// sent (TLS handshake completed).
    func connect() async throws

    /// Sends bytes. Returns when the transport has taken them over.
    func send(_ bytes: [UInt8]) async throws

    /// Received data in chunks of any size. Ends when the connection is
    /// closed, with an error if it is aborted. Single reader only.
    var incoming: AsyncThrowingStream<[UInt8], any Error> { get }

    /// Closes the connection. Calling it more than once is allowed.
    func close() async

    /// Certificate chain presented by the server, once known; nil for
    /// transports without TLS verification.
    var serverCertificate: ServerCertificateChain? { get }
}

extension ByteStreamTransport {
    public var serverCertificate: ServerCertificateChain? { nil }
}

/// Error on the transport level.
public enum TransportError: Error, Sendable, Equatable {
    case notConnected
    case alreadyConnected
    case closed
    case connectionFailed(String)
    /// The trust policy rejected the certificate;
    /// `fingerprint` is the SHA-256 of the server certificate.
    case serverCertificateRejected(fingerprint: String)
}

extension TransportError: CustomStringConvertible, LocalizedError {
    public var description: String {
        switch self {
        case .notConnected: String(localized: "not connected", bundle: .module)
        case .alreadyConnected: String(localized: "already connected", bundle: .module)
        case .closed: String(localized: "connection closed", bundle: .module)
        case .connectionFailed(let reason): String(localized: "connection failed: \(reason)", bundle: .module)
        case .serverCertificateRejected(let fingerprint):
            fingerprint.isEmpty
                ? String(localized: "server certificate not trusted (SHA-256 unknown)", bundle: .module)
                : String(localized: "server certificate not trusted (SHA-256 \(fingerprint))", bundle: .module)
        }
    }

    public var errorDescription: String? { description }
}
