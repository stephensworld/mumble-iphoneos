// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto

/// Protokollversion in der Form Major.Minor.Patch.
///
/// Mumble kennt zwei Kodierungen:
/// - `version_v1` (alt, 32 Bit): `major << 16 | minor << 8 | patch`, Patch
///   höchstens 255.
/// - `version_v2` (ab 1.5, 64 Bit): `major << 48 | minor << 32 | patch << 16`,
///   die unteren 16 Bit sind reserviert.
public struct MumbleVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var major: UInt16
    public var minor: UInt16
    public var patch: UInt16

    public init(_ major: UInt16, _ minor: UInt16, _ patch: UInt16) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Erste Version mit `version_v2` und Protobuf-UDP-Paketen.
    public static let v1_5_0 = MumbleVersion(1, 5, 0)
    /// Letzte Version vor 1.5; Mindeststand für Opus-Aushandlung ist 1.2.4.
    public static let v1_2_4 = MumbleVersion(1, 2, 4)
    /// Version, die dieser Client meldet.
    public static let client = MumbleVersion(1, 5, 0)

    // MARK: Kodierung

    /// Kodierung im alten 32-Bit-Format. Major und Minor werden auf 8 Bit
    /// (Major 16 Bit) begrenzt, Patch auf 255, wie im Desktop-Client.
    public var v1: UInt32 {
        let p = UInt32(min(patch, 255))
        let mi = UInt32(min(minor, 255))
        return UInt32(major) << 16 | mi << 8 | p
    }

    /// Kodierung im 64-Bit-Format ab Mumble 1.5.
    public var v2: UInt64 {
        UInt64(major) << 48 | UInt64(minor) << 32 | UInt64(patch) << 16
    }

    public init(v1: UInt32) {
        self.init(UInt16(truncatingIfNeeded: v1 >> 16),
                  UInt16(truncatingIfNeeded: (v1 >> 8) & 0xFF),
                  UInt16(truncatingIfNeeded: v1 & 0xFF))
    }

    public init(v2: UInt64) {
        self.init(UInt16(truncatingIfNeeded: v2 >> 48),
                  UInt16(truncatingIfNeeded: v2 >> 32),
                  UInt16(truncatingIfNeeded: v2 >> 16))
    }

    // MARK: Vergleich und Eigenschaften

    public static func < (lhs: MumbleVersion, rhs: MumbleVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    /// Gegenstelle versteht das Protobuf-basierte UDP-Format (`MumbleUDP.proto`).
    public var supportsProtobufUDP: Bool { self >= .v1_5_0 }
}

// MARK: - Aushandlung über die Version-Nachricht

extension MumbleVersion {
    /// Liest die Version aus einer empfangenen `Version`-Nachricht.
    /// `version_v2` hat Vorrang; fehlt es, gilt `version_v1`; fehlt beides,
    /// nimmt der Desktop-Client 1.2.0 an.
    public init(message: MumbleProto_Version) {
        if message.hasVersionV2 {
            self.init(v2: message.versionV2)
        } else if message.hasVersionV1 {
            self.init(v1: message.versionV1)
        } else {
            self.init(1, 2, 0)
        }
    }
}

extension MumbleProto_Version {
    /// Version-Nachricht, die ein Client nach dem TLS-Handshake sendet.
    /// Beide Felder werden gesetzt, damit auch Server vor 1.5 die Version lesen.
    public static func client(
        version: MumbleVersion = .client,
        release: String,
        os: String,
        osVersion: String
    ) -> MumbleProto_Version {
        var msg = MumbleProto_Version()
        msg.versionV1 = version.v1
        msg.versionV2 = version.v2
        msg.release = release
        msg.os = os
        msg.osVersion = osVersion
        return msg
    }
}

/// Ergebnis der Versionsaushandlung zwischen Client und Server.
public struct NegotiatedProtocol: Sendable, Equatable {
    public var client: MumbleVersion
    public var server: MumbleVersion

    public init(client: MumbleVersion, server: MumbleVersion) {
        self.client = client
        self.server = server
    }

    /// Gemeinsamer Stand: die kleinere der beiden Versionen.
    public var effective: MumbleVersion { min(client, server) }

    /// Sprachpakete im 1.5-Format (UDP und Tunnel). Sonst Legacy-Format.
    public var usesProtobufUDP: Bool { effective.supportsProtobufUDP }
}
