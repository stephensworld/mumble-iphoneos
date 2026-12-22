// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import MumbleTransport

/// Response of a server to an unencrypted UDP ping (without login).
public struct ServerPingInfo: Sendable, Equatable {
    public var version: MumbleVersion
    public var userCount: UInt32
    public var maxUserCount: UInt32
    /// Bandwidth limit per user in bit/s.
    public var maxBandwidthPerUser: UInt32
    /// Round-trip time.
    public var latency: Duration

    public init(version: MumbleVersion, userCount: UInt32, maxUserCount: UInt32,
                maxBandwidthPerUser: UInt32, latency: Duration) {
        self.version = version
        self.userCount = userCount
        self.maxUserCount = maxUserCount
        self.maxBandwidthPerUser = maxBandwidthPerUser
        self.latency = latency
    }

    /// Round-trip time in milliseconds.
    public var latencyMilliseconds: Double {
        let (seconds, attoseconds) = latency.components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }
}

public enum ServerPingError: Error, Sendable, Equatable {
    /// No response within the given time.
    case timeout
}

/// Queries version, user count and bandwidth of a server via UDP, like
/// the server list of the desktop client.
///
/// The extended ping request in the legacy format (12 bytes) is sent, which
/// every server since 1.2 answers; the response may come in the legacy or
/// the protobuf format. The timestamp is the send time, from which the
/// round-trip time follows.
public enum ServerPinger {
    /// Sends up to `attempts` requests, evenly spread over `timeout`, and
    /// returns the first matching response. The transport is connected and
    /// closed afterwards.
    public static func ping(using transport: any DatagramTransport,
                            timeout: Duration = .seconds(3),
                            attempts: Int = 3) async throws -> ServerPingInfo {
        let attempts = max(1, attempts)
        let codec = UDPPacketCodec(format: .legacy, role: .client)
        let clock = ContinuousClock()
        let reference = clock.now
        // Timestamp: nanoseconds since `reference`, never 0.
        @Sendable func elapsedNanoseconds() -> UInt64 {
            let (seconds, attoseconds) = reference.duration(to: clock.now).components
            return UInt64(max(0, seconds)) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000) + 1
        }

        do {
            try await connect(transport, timeout: timeout)
            let info = try await withThrowingTaskGroup(of: ServerPingInfo?.self) { group in
                group.addTask {
                    for await datagram in transport.incoming {
                        guard case .ping(let ping)? = codec.decode(datagram, unencrypted: true),
                              let version = ping.serverVersion else { continue }
                        let now = elapsedNanoseconds()
                        guard ping.timestamp > 0, ping.timestamp <= now else { continue }
                        return ServerPingInfo(
                            version: version,
                            userCount: ping.userCount ?? 0,
                            maxUserCount: ping.maxUserCount ?? 0,
                            maxBandwidthPerUser: ping.maxBandwidthPerUser ?? 0,
                            latency: .nanoseconds(Int64(now - ping.timestamp))
                        )
                    }
                    return nil
                }
                group.addTask {
                    for _ in 0..<attempts {
                        let request = UDPPing(timestamp: elapsedNanoseconds(), requestExtendedInformation: true)
                        try await transport.send(try codec.encode(request))
                        try await Task.sleep(for: timeout / attempts)
                    }
                    return nil
                }
                defer { group.cancelAll() }
                // The first finished task decides: a response, or the timeout or
                // the end of receiving.
                guard let first = try await group.next(), let info = first else { throw ServerPingError.timeout }
                return info
            }
            await transport.close()
            return info
        } catch {
            await transport.close()
            throw error
        }
    }
}

extension ServerPinger {
    /// Connects, but waits at most `timeout` (e.g. while the system asks for
    /// the Local Network permission, the transport keeps waiting).
    static func connect(_ transport: any DatagramTransport, timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await transport.connect()
                return true
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            let connected = try await group.next() ?? false
            group.cancelAll()
            // Closing ends a connect that is still waiting.
            if !connected { await transport.close() }
            while (try? await group.next()) != nil {}
            if !connected { throw ServerPingError.timeout }
        }
    }
}

#if canImport(Network)
extension ServerPinger {
    /// Ping over the network (Network.framework).
    public static func ping(host: String, port: UInt16 = NetworkTransport.defaultPort,
                            timeout: Duration = .seconds(3)) async throws -> ServerPingInfo {
        try await ping(using: NetworkDatagramTransport(host: host, port: port), timeout: timeout)
    }
}
#endif
