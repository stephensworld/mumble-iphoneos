// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Network)
import Foundation
import Network
import Security

/// Client identity (certificate with private key) from the keychain.
public struct TLSClientIdentity: @unchecked Sendable {
    // SecIdentity is immutable and thread-safe, but not marked as
    // Sendable.
    public let identity: SecIdentity

    public init(_ identity: SecIdentity) {
        self.identity = identity
    }
}

/// TLS-over-TCP transport with `NWConnection`.
public final class NetworkTransport: ByteStreamTransport, @unchecked Sendable {
    public static let defaultPort: UInt16 = 64738

    public let incoming: AsyncThrowingStream<[UInt8], any Error>

    /// Chain presented by the server, once the handshake has delivered it.
    public var serverCertificate: ServerCertificateChain? { trustState.chain }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let incomingContinuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private let trustState: TrustState
    /// How long the connection setup may stay in `.waiting` (seconds).
    private let waitingTimeout: Int
    /// Only used on `queue`.
    private var waitingTimerStarted = false
    private var lastWaitingError: NWError?

    // Protected by `lock`.
    private let lock = NSLock()
    private var connectContinuation: CheckedContinuation<Void, any Error>?
    private var didStart = false

    public init(
        host: String,
        port: UInt16 = NetworkTransport.defaultPort,
        identity: TLSClientIdentity? = nil,
        trustPolicy: ServerTrustPolicy = .system,
        connectionTimeout: Int = 15
    ) {
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(of: [UInt8].self)
        let queue = DispatchQueue(label: "MumbleTransport.NetworkTransport")
        let trustState = TrustState()
        self.queue = queue
        self.trustState = trustState
        waitingTimeout = connectionTimeout

        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        // Murmur 1.2.x and later with OpenSSL ≥ 1.0.1 speaks TLS 1.2; Apple no
        // longer enables older versions anyway. No ALPN: Mumble does not
        // negotiate one. Network.framework sets SNI from the host name
        // (none for IP addresses), which is correct for Mumble.
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        if let identity, let secIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(sec, secIdentity)
        }
        // Evaluate the chain ourselves, like desktop Mumble: without this block
        // the handshake aborts with errSSLBadCert (-9808) for self-signed
        // certificates. The block must be set before NWParameters/NWConnection
        // are created, because they copy the options; if set later, it is
        // never called.
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            let chain = NetworkTransport.chain(from: trust, host: host, port: port)
            trustState.chain = chain
            let completion = VerifyCompletion(complete)
            Task {
                let accepted = await trustPolicy.evaluate(chain)
                if !accepted { trustState.rejected = true }
                completion(accepted)
            }
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = connectionTimeout
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10

        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVoice

        let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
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

    // MARK: Internal

    private func handle(state: NWConnection.State) {
        switch state {
        case .ready:
            resumeConnect(with: .success(()))
            receiveNext()
        case .waiting(let error):
            if case .posix(.ECONNREFUSED) = error {
                // Nobody listens: fail right away, the app decides about a
                // new attempt.
                resumeConnect(with: .failure(mapped(error)))
                connection.cancel()
            } else {
                // E.g. no network yet, or the Local Network permission
                // dialog on the first connection to a server in the LAN:
                // Network.framework continues by itself once it can. Give
                // up only after the time limit.
                failAfterWaiting(error)
            }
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

    /// Fails the connection setup if it has not succeeded within
    /// `waitingTimeout` of the first `.waiting`. Only on `queue`.
    private func failAfterWaiting(_ error: NWError) {
        lastWaitingError = error
        guard !waitingTimerStarted else { return }
        waitingTimerStarted = true
        queue.asyncAfter(deadline: .now() + .seconds(waitingTimeout)) { [weak self] in
            guard let self, self.isConnecting, let error = self.lastWaitingError else { return }
            self.resumeConnect(with: .failure(self.mapped(error)))
            self.connection.cancel()
        }
    }

    private var isConnecting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectContinuation != nil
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

    private func mapped(_ error: NWError) -> any Error {
        guard trustState.rejected else { return error }
        return TransportError.serverCertificateRejected(
            fingerprint: trustState.chain?.sha256Fingerprint ?? "")
    }

    private static func chain(from trust: sec_trust_t, host: String, port: UInt16) -> ServerCertificateChain {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        var systemError: CFError?
        let systemTrusted = SecTrustEvaluateWithError(secTrust, &systemError)
        let certificates = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]) ?? []
        return ServerCertificateChain(
            host: host,
            port: port,
            certificates: certificates.map { SecCertificateCopyData($0) as Data },
            isTrustedBySystem: systemTrusted,
            systemTrustError: systemError.map { CFErrorCopyDescription($0) as String }
        )
    }
}

/// Result of the certificate check, shared between the verify block and the transport.
private final class TrustState: @unchecked Sendable {
    private let lock = NSLock()
    private var _chain: ServerCertificateChain?
    private var _rejected = false

    var chain: ServerCertificateChain? {
        get { lock.withLock { _chain } }
        set { lock.withLock { _chain = newValue } }
    }

    var rejected: Bool {
        get { lock.withLock { _rejected } }
        set { lock.withLock { _rejected = newValue } }
    }
}

/// Completion of the verify block. Network.framework allows calling it from
/// any thread, exactly once; the type is just not marked as Sendable.
private struct VerifyCompletion: @unchecked Sendable {
    let complete: sec_protocol_verify_complete_t

    init(_ complete: @escaping sec_protocol_verify_complete_t) {
        self.complete = complete
    }

    func callAsFunction(_ accepted: Bool) {
        complete(accepted)
    }
}
#endif
