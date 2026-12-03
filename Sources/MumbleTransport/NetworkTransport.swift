// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Network)
import Foundation
import Network
import Security

/// Client-Identität (Zertifikat mit privatem Schlüssel) aus der Keychain.
public struct TLSClientIdentity: @unchecked Sendable {
    // SecIdentity ist unveränderlich und threadsicher, aber nicht als
    // Sendable markiert.
    public let identity: SecIdentity

    public init(_ identity: SecIdentity) {
        self.identity = identity
    }
}

/// Zertifikatskette des Servers, wie sie beim Handshake vorgelegt wurde.
public struct ServerCertificateChain: Sendable {
    /// DER-kodierte Zertifikate, Server-Zertifikat zuerst.
    public let certificates: [Data]
    /// Ergebnis der Systemprüfung (Vertrauensanker, Hostname, Gültigkeit).
    public let isTrustedBySystem: Bool

    public var leaf: Data? { certificates.first }
}

/// Entscheidet, ob einem Server-Zertifikat vertraut wird.
public enum ServerTrustPolicy: Sendable {
    /// Nur Zertifikate, die das System als gültig ansieht.
    case system
    /// Eigene Entscheidung, etwa Vertrauen beim ersten Kontakt mit
    /// gespeichertem Fingerabdruck. Wird auf einer internen Queue aufgerufen.
    case custom(@Sendable (ServerCertificateChain) -> Bool)
}

/// TLS-über-TCP-Transport mit `NWConnection`.
public final class NetworkTransport: ByteStreamTransport, @unchecked Sendable {
    public static let defaultPort: UInt16 = 64738

    public let incoming: AsyncThrowingStream<[UInt8], any Error>

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "MumbleTransport.NetworkTransport")
    private let incomingContinuation: AsyncThrowingStream<[UInt8], any Error>.Continuation

    // Geschützt durch `lock`.
    private let lock = NSLock()
    private var connectContinuation: CheckedContinuation<Void, any Error>?
    private var didStart = false
    private var trustRejected = false

    public init(
        host: String,
        port: UInt16 = NetworkTransport.defaultPort,
        identity: TLSClientIdentity? = nil,
        trustPolicy: ServerTrustPolicy = .system,
        connectionTimeout: Int = 15
    ) {
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(of: [UInt8].self)

        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        if let identity, let secIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(sec, secIdentity)
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = connectionTimeout
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10

        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVoice

        let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)

        // Der Verify-Block braucht `self`, deshalb nach der Initialisierung.
        sec_protocol_options_set_verify_block(sec, { [weak self] _, trust, complete in
            let accepted = Self.evaluate(trust: trust, policy: trustPolicy)
            if !accepted { self?.markTrustRejected() }
            complete(accepted)
        }, queue)
    }

    deinit {
        connection.cancel()
    }

    // MARK: ByteStreamTransport

    public func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.lock()
            guard !didStart else {
                lock.unlock()
                continuation.resume(throwing: TransportError.alreadyConnected)
                return
            }
            didStart = true
            connectContinuation = continuation
            lock.unlock()

            connection.stateUpdateHandler = { [weak self] state in
                self?.handle(state: state)
            }
            connection.start(queue: queue)
        }
    }

    public func send(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    public func close() async {
        connection.cancel()
        resumeConnect(with: .failure(TransportError.closed))
        incomingContinuation.finish()
    }

    // MARK: Intern

    private func handle(state: NWConnection.State) {
        switch state {
        case .ready:
            resumeConnect(with: .success(()))
            receiveNext()
        case .waiting(let error):
            // Ohne Netz oder bei abgelehnter Verbindung nicht endlos warten:
            // die App entscheidet über einen neuen Versuch.
            resumeConnect(with: .failure(mapped(error)))
            connection.cancel()
        case .failed(let error):
            let mappedError = mapped(error)
            resumeConnect(with: .failure(mappedError))
            incomingContinuation.finish(throwing: mappedError)
        case .cancelled:
            resumeConnect(with: .failure(TransportError.closed))
            incomingContinuation.finish()
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.incomingContinuation.yield([UInt8](data))
            }
            if let error {
                self.incomingContinuation.finish(throwing: error)
                return
            }
            if isComplete {
                self.incomingContinuation.finish()
                return
            }
            self.receiveNext()
        }
    }

    private func resumeConnect(with result: Result<Void, any Error>) {
        lock.lock()
        let continuation = connectContinuation
        connectContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func markTrustRejected() {
        lock.lock()
        trustRejected = true
        lock.unlock()
    }

    private func mapped(_ error: NWError) -> any Error {
        lock.lock()
        let rejected = trustRejected
        lock.unlock()
        return rejected ? TransportError.serverCertificateRejected : error
    }

    private static func evaluate(trust: sec_trust_t, policy: ServerTrustPolicy) -> Bool {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        var systemError: CFError?
        let systemTrusted = SecTrustEvaluateWithError(secTrust, &systemError)
        switch policy {
        case .system:
            return systemTrusted
        case .custom(let decide):
            let chain = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]) ?? []
            let der = chain.map { SecCertificateCopyData($0) as Data }
            return decide(ServerCertificateChain(certificates: der, isTrustedBySystem: systemTrusted))
        }
    }
}
#endif
