// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto

/// Protocol version in the form major.minor.patch.
///
/// Mumble knows two encodings:
/// - `version_v1` (legacy, 32 bits): `major << 16 | minor << 8 | patch`, patch
///   at most 255.
/// - `version_v2` (since 1.5, 64 bits): `major << 48 | minor << 32 | patch << 16`,
///   the lower 16 bits are reserved.
public struct MumbleVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var major: UInt16
    public var minor: UInt16
    public var patch: UInt16

    public init(_ major: UInt16, _ minor: UInt16, _ patch: UInt16) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// First version with `version_v2` and protobuf UDP packets.
    public static let v1_5_0 = MumbleVersion(1, 5, 0)
    /// Last version before 1.5; the minimum for Opus negotiation is 1.2.4.
    public static let v1_2_4 = MumbleVersion(1, 2, 4)
    /// Version reported by this client.
    public static let client = MumbleVersion(1, 5, 0)

    // MARK: Encoding

    /// Encoding in the legacy 32-bit format. Major and minor are limited to 8 bits
    /// (major 16 bits), patch to 255, as in the desktop client.
    public var v1: UInt32 {
        let p = UInt32(min(patch, 255))
        let mi = UInt32(min(minor, 255))
        return UInt32(major) << 16 | mi << 8 | p
    }

    /// Encoding in the 64-bit format since Mumble 1.5.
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

    // MARK: Comparison and properties

    public static func < (lhs: MumbleVersion, rhs: MumbleVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    /// The peer understands the protobuf-based UDP format (`MumbleUDP.proto`).
    public var supportsProtobufUDP: Bool { self >= .v1_5_0 }
}

// MARK: - Negotiation via the Version message

extension MumbleVersion {
    /// Reads the version from a received `Version` message.
    /// `version_v2` takes precedence; if it is missing, `version_v1` applies; if
    /// both are missing, the desktop client assumes 1.2.0.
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
    /// Version message a client sends after the TLS handshake.
    /// Both fields are set so that servers before 1.5 can read the version too.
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

/// Result of the version negotiation between client and server.
public struct NegotiatedProtocol: Sendable, Equatable {
    public var client: MumbleVersion
    public var server: MumbleVersion

    public init(client: MumbleVersion, server: MumbleVersion) {
        self.client = client
        self.server = server
    }

    /// Common level: the lower of the two versions.
    public var effective: MumbleVersion { min(client, server) }

    /// Voice packets in the 1.5 format (UDP and tunnel). Otherwise legacy format.
    public var usesProtobufUDP: Bool { effective.supportsProtobufUDP }
}
