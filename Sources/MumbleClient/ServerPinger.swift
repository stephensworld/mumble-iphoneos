// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import MumbleTransport

/// Antwort eines Servers auf einen unverschlüsselten UDP-Ping (ohne Anmeldung).
public struct ServerPingInfo: Sendable, Equatable {
    public var version: MumbleVersion
    public var userCount: UInt32
    public var maxUserCount: UInt32
    /// Bandbreitengrenze pro Benutzer in Bit/s.
    public var maxBandwidthPerUser: UInt32
    /// Laufzeit hin und zurück.
    public var latency: Duration

    public init(version: MumbleVersion, userCount: UInt32, maxUserCount: UInt32,
                maxBandwidthPerUser: UInt32, latency: Duration) {
        self.version = version
        self.userCount = userCount
        self.maxUserCount = maxUserCount
        self.maxBandwidthPerUser = maxBandwidthPerUser
        self.latency = latency
    }

    /// Laufzeit in Millisekunden.
    public var latencyMilliseconds: Double {
        let (seconds, attoseconds) = latency.components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }
}

public enum ServerPingError: Error, Sendable, Equatable {
    /// Keine Antwort in der vorgegebenen Zeit.
    case timeout
}

/// Fragt Version, Benutzerzahl und Bandbreite eines Servers per UDP ab, wie
/// die Serverliste des Desktop-Clients.
///
/// Gesendet wird die erweiterte Ping-Anfrage im alten Format (12 Byte), die
/// jeder Server seit 1.2 beantwortet; die Antwort darf im alten oder im
/// Protobuf-Format kommen. Der Zeitstempel ist die Sendezeit, daraus ergibt
/// sich die Laufzeit.
public enum ServerPinger {
    /// Sendet bis zu `attempts` Anfragen, gleichmäßig über `timeout`
    /// verteilt, und liefert die erste passende Antwort. Der Transport wird
    /// verbunden und danach geschlossen.
    public static func ping(using transport: any DatagramTransport,
                            timeout: Duration = .seconds(3),
                            attempts: Int = 3) async throws -> ServerPingInfo {
        let attempts = max(1, attempts)
        let codec = UDPPacketCodec(format: .legacy, role: .client)
        let clock = ContinuousClock()
        let reference = clock.now
        // Zeitstempel: Nanosekunden seit `reference`, nie 0.
        @Sendable func elapsedNanoseconds() -> UInt64 {
            let (seconds, attoseconds) = reference.duration(to: clock.now).components
            return UInt64(max(0, seconds)) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000) + 1
        }

        do {
            try await transport.connect()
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
                // Die erste fertige Aufgabe entscheidet: eine Antwort, oder
                // Zeitablauf bzw. Ende des Empfangs.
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

#if canImport(Network)
extension ServerPinger {
    /// Ping über das Netz (Network.framework).
    public static func ping(host: String, port: UInt16 = NetworkTransport.defaultPort,
                            timeout: Duration = .seconds(3)) async throws -> ServerPingInfo {
        try await ping(using: NetworkDatagramTransport(host: host, port: port), timeout: timeout)
    }
}
#endif
