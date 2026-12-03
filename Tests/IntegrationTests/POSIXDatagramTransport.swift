// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import Glibc
import MumbleKit

/// UDP über BSD-Sockets für Integrationstests unter Linux. Ein eigener
/// Thread liest mit kurzem Timeout, damit `close()` ihn beenden kann.
final class POSIXDatagramTransport: DatagramTransport, @unchecked Sendable {
    let incoming: AsyncStream<[UInt8]>
    private let continuation: AsyncStream<[UInt8]>.Continuation
    private let host: String
    private let port: UInt16
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var closed = false
    private var dropping = false
    /// Verwirft eingehende Datagramme (gesperrter UDP-Weg).
    var dropIncoming: Bool {
        get { lock.withLock { dropping } }
        set { lock.withLock { dropping = newValue } }
    }

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        (incoming, continuation) = AsyncStream.makeStream(of: [UInt8].self)
    }

    func connect() async throws {
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        guard fd >= 0 else { throw TransportError.connectionFailed("socket: \(errno)") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            Glibc.close(fd)
            throw TransportError.connectionFailed("Adresse \(host)")
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Glibc.close(fd)
            throw TransportError.connectionFailed("connect: \(errno)")
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        lock.withLock { socketFD = fd }

        let thread = Thread { [self] in self.readLoop(fd: fd) }
        thread.start()
    }

    private func readLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while !lock.withLock({ closed }) {
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                if !dropIncoming {
                    continuation.yield(Array(buffer[0..<count]))
                }
            } else if count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != ECONNREFUSED && errno != EINTR {
                break
            }
        }
        continuation.finish()
        Glibc.close(fd)
    }

    func send(_ datagram: [UInt8]) async throws {
        let fd = lock.withLock { closed ? -1 : socketFD }
        guard fd >= 0 else { throw TransportError.notConnected }
        _ = datagram.withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, 0) }
    }

    func close() async {
        lock.withLock { closed = true }
    }
}
#endif
