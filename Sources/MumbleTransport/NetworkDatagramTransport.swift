// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Network)
import Foundation
import Network

/// UDP channel with `NWConnection`.
public final class NetworkDatagramTransport: DatagramTransport, @unchecked Sendable {
    public let incoming: AsyncStream<[UInt8]>

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "MumbleTransport.NetworkDatagramTransport")
    private let incomingContinuation: AsyncStream<[UInt8]>.Continuation

    // Protected by `lock`.
    private let lock = NSLock()
    private var connectContinuation: CheckedContinuation<Void, any Error>?
    private var didStart = false

    /// A receive loop is running. Only used on `queue`.
    private var isReceiving = false
    /// How long `connect()` may stay in `.waiting` (seconds).
    private let waitingTimeout: Int
    /// Only used on `queue`.
    private var waitingTimerStarted = false
    private var lastWaitingError: NWError?

    public init(host: String, port: UInt16 = NetworkTransport.defaultPort, waitingTimeout: Int = 10) {
        self.waitingTimeout = waitingTimeout
        (incoming, incomingContinuation) = AsyncStream.makeStream(of: [UInt8].self,
                                                                  bufferingPolicy: .bufferingNewest(256))
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVoice
        let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
    }

    deinit {
        connection.cancel()
    }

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

    public func send(_ datagram: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(datagram), completion: .contentProcessed { error in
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

    private func handle(state: NWConnection.State) {
        switch state {
        case .ready:
            resumeConnect(with: .success(()))
            // `.ready` can come again after `.waiting`; only one loop.
            if !isReceiving {
                isReceiving = true
                receiveNext()
            }
        case .waiting(let error):
            // E.g. no network yet or the Local Network permission dialog:
            // Network.framework continues by itself once it can.
            failAfterWaiting(error)
        case .failed(let error):
            resumeConnect(with: .failure(error))
            incomingContinuation.finish()
        case .cancelled:
            resumeConnect(with: .failure(TransportError.closed))
            incomingContinuation.finish()
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    /// Fails `connect()` if it has not succeeded within `waitingTimeout` of
    /// the first `.waiting`. Only on `queue`.
    private func failAfterWaiting(_ error: NWError) {
        lastWaitingError = error
        guard !waitingTimerStarted else { return }
        waitingTimerStarted = true
        queue.asyncAfter(deadline: .now() + .seconds(waitingTimeout)) { [weak self] in
            guard let self, self.isConnecting, let error = self.lastWaitingError else { return }
            self.resumeConnect(with: .failure(error))
            self.connection.cancel()
        }
    }

    private var isConnecting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectContinuation != nil
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.incomingContinuation.yield([UInt8](data))
            }
            if error != nil {
                // Individual errors (such as ICMP "port unreachable") do not end
                // UDP; keep reading only while the connection is up.
                // Cancellation and failure are reported by `handle(state:)`.
                guard case .ready = self.connection.state else {
                    self.isReceiving = false
                    return
                }
                self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { self.receiveNext() }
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
}
#endif
