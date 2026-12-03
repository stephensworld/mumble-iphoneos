// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Network)
import Foundation
import Network

/// UDP-Kanal mit `NWConnection`.
public final class NetworkDatagramTransport: DatagramTransport, @unchecked Sendable {
    public let incoming: AsyncStream<[UInt8]>

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "MumbleTransport.NetworkDatagramTransport")
    private let incomingContinuation: AsyncStream<[UInt8]>.Continuation

    // Geschützt durch `lock`.
    private let lock = NSLock()
    private var connectContinuation: CheckedContinuation<Void, any Error>?
    private var didStart = false

    /// Eine Empfangsschleife läuft. Nur auf `queue` benutzt.
    private var isReceiving = false

    public init(host: String, port: UInt16 = NetworkTransport.defaultPort) {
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
            // `.ready` kann nach `.waiting` erneut kommen; nur eine Schleife.
            if !isReceiving {
                isReceiving = true
                receiveNext()
            }
        case .waiting(let error):
            resumeConnect(with: .failure(error))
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

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.incomingContinuation.yield([UInt8](data))
            }
            if error != nil {
                // Einzelne Fehler (etwa ICMP "Port nicht erreichbar") beenden
                // UDP nicht; weiterlesen nur, solange die Verbindung steht.
                // Abbruch und Fehlschlag meldet `handle(state:)`.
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
