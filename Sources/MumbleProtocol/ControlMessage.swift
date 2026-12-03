// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import SwiftProtobuf

/// Fehler beim Umwandeln zwischen Rahmen und Nachricht.
public enum ControlMessageError: Error, Sendable {
    /// Die Protobuf-Nutzlast ließ sich nicht dekodieren.
    case malformedPayload(type: MessageType, underlying: any Error)
    /// Die Nachricht ließ sich nicht serialisieren (z. B. Pflichtfeld fehlt).
    case serializationFailed(type: MessageType, underlying: any Error)
}

/// Alle Nachrichten des TCP-Control-Kanals.
///
/// `UDPTunnel` trägt kein Protobuf, sondern ein rohes Sprachpaket im
/// UDP-Format; deshalb liegt dort nur die Byte-Folge.
public enum ControlMessage: Sendable {
    case version(MumbleProto_Version)
    case udpTunnel([UInt8])
    case authenticate(MumbleProto_Authenticate)
    case ping(MumbleProto_Ping)
    case reject(MumbleProto_Reject)
    case serverSync(MumbleProto_ServerSync)
    case channelRemove(MumbleProto_ChannelRemove)
    case channelState(MumbleProto_ChannelState)
    case userRemove(MumbleProto_UserRemove)
    case userState(MumbleProto_UserState)
    case banList(MumbleProto_BanList)
    case textMessage(MumbleProto_TextMessage)
    case permissionDenied(MumbleProto_PermissionDenied)
    case acl(MumbleProto_ACL)
    case queryUsers(MumbleProto_QueryUsers)
    case cryptSetup(MumbleProto_CryptSetup)
    case contextActionModify(MumbleProto_ContextActionModify)
    case contextAction(MumbleProto_ContextAction)
    case userList(MumbleProto_UserList)
    case voiceTarget(MumbleProto_VoiceTarget)
    case permissionQuery(MumbleProto_PermissionQuery)
    case codecVersion(MumbleProto_CodecVersion)
    case userStats(MumbleProto_UserStats)
    case requestBlob(MumbleProto_RequestBlob)
    case serverConfig(MumbleProto_ServerConfig)
    case suggestConfig(MumbleProto_SuggestConfig)
    case pluginDataTransmission(MumbleProto_PluginDataTransmission)
    /// Nachricht eines Typs, den dieser Client nicht kennt.
    case unknown(rawType: UInt16, payload: [UInt8])

    /// Typkennung für den Header; `nil` nur bei `.unknown` mit fremder Kennung.
    public var type: MessageType? {
        switch self {
        case .version: .version
        case .udpTunnel: .udpTunnel
        case .authenticate: .authenticate
        case .ping: .ping
        case .reject: .reject
        case .serverSync: .serverSync
        case .channelRemove: .channelRemove
        case .channelState: .channelState
        case .userRemove: .userRemove
        case .userState: .userState
        case .banList: .banList
        case .textMessage: .textMessage
        case .permissionDenied: .permissionDenied
        case .acl: .acl
        case .queryUsers: .queryUsers
        case .cryptSetup: .cryptSetup
        case .contextActionModify: .contextActionModify
        case .contextAction: .contextAction
        case .userList: .userList
        case .voiceTarget: .voiceTarget
        case .permissionQuery: .permissionQuery
        case .codecVersion: .codecVersion
        case .userStats: .userStats
        case .requestBlob: .requestBlob
        case .serverConfig: .serverConfig
        case .suggestConfig: .suggestConfig
        case .pluginDataTransmission: .pluginDataTransmission
        case .unknown(let rawType, _): MessageType(rawValue: rawType)
        }
    }

    /// Dekodiert einen empfangenen Rahmen.
    public init(frame: ControlFrame) throws(ControlMessageError) {
        guard let type = frame.type else {
            self = .unknown(rawType: frame.rawType, payload: frame.payload)
            return
        }
        let p = frame.payload
        do {
            switch type {
            case .version: self = .version(try Self.decode(p))
            case .udpTunnel: self = .udpTunnel(p)
            case .authenticate: self = .authenticate(try Self.decode(p))
            case .ping: self = .ping(try Self.decode(p))
            case .reject: self = .reject(try Self.decode(p))
            case .serverSync: self = .serverSync(try Self.decode(p))
            case .channelRemove: self = .channelRemove(try Self.decode(p))
            case .channelState: self = .channelState(try Self.decode(p))
            case .userRemove: self = .userRemove(try Self.decode(p))
            case .userState: self = .userState(try Self.decode(p))
            case .banList: self = .banList(try Self.decode(p))
            case .textMessage: self = .textMessage(try Self.decode(p))
            case .permissionDenied: self = .permissionDenied(try Self.decode(p))
            case .acl: self = .acl(try Self.decode(p))
            case .queryUsers: self = .queryUsers(try Self.decode(p))
            case .cryptSetup: self = .cryptSetup(try Self.decode(p))
            case .contextActionModify: self = .contextActionModify(try Self.decode(p))
            case .contextAction: self = .contextAction(try Self.decode(p))
            case .userList: self = .userList(try Self.decode(p))
            case .voiceTarget: self = .voiceTarget(try Self.decode(p))
            case .permissionQuery: self = .permissionQuery(try Self.decode(p))
            case .codecVersion: self = .codecVersion(try Self.decode(p))
            case .userStats: self = .userStats(try Self.decode(p))
            case .requestBlob: self = .requestBlob(try Self.decode(p))
            case .serverConfig: self = .serverConfig(try Self.decode(p))
            case .suggestConfig: self = .suggestConfig(try Self.decode(p))
            case .pluginDataTransmission: self = .pluginDataTransmission(try Self.decode(p))
            }
        } catch {
            throw .malformedPayload(type: type, underlying: error)
        }
    }

    /// Serialisiert die Nachricht zu einem Rahmen.
    public func frame() throws(ControlMessageError) -> ControlFrame {
        let type: MessageType
        let payload: [UInt8]
        do {
            switch self {
            case .version(let m): type = .version; payload = try m.serializedBytes()
            case .udpTunnel(let bytes): type = .udpTunnel; payload = bytes
            case .authenticate(let m): type = .authenticate; payload = try m.serializedBytes()
            case .ping(let m): type = .ping; payload = try m.serializedBytes()
            case .reject(let m): type = .reject; payload = try m.serializedBytes()
            case .serverSync(let m): type = .serverSync; payload = try m.serializedBytes()
            case .channelRemove(let m): type = .channelRemove; payload = try m.serializedBytes()
            case .channelState(let m): type = .channelState; payload = try m.serializedBytes()
            case .userRemove(let m): type = .userRemove; payload = try m.serializedBytes()
            case .userState(let m): type = .userState; payload = try m.serializedBytes()
            case .banList(let m): type = .banList; payload = try m.serializedBytes()
            case .textMessage(let m): type = .textMessage; payload = try m.serializedBytes()
            case .permissionDenied(let m): type = .permissionDenied; payload = try m.serializedBytes()
            case .acl(let m): type = .acl; payload = try m.serializedBytes()
            case .queryUsers(let m): type = .queryUsers; payload = try m.serializedBytes()
            case .cryptSetup(let m): type = .cryptSetup; payload = try m.serializedBytes()
            case .contextActionModify(let m): type = .contextActionModify; payload = try m.serializedBytes()
            case .contextAction(let m): type = .contextAction; payload = try m.serializedBytes()
            case .userList(let m): type = .userList; payload = try m.serializedBytes()
            case .voiceTarget(let m): type = .voiceTarget; payload = try m.serializedBytes()
            case .permissionQuery(let m): type = .permissionQuery; payload = try m.serializedBytes()
            case .codecVersion(let m): type = .codecVersion; payload = try m.serializedBytes()
            case .userStats(let m): type = .userStats; payload = try m.serializedBytes()
            case .requestBlob(let m): type = .requestBlob; payload = try m.serializedBytes()
            case .serverConfig(let m): type = .serverConfig; payload = try m.serializedBytes()
            case .suggestConfig(let m): type = .suggestConfig; payload = try m.serializedBytes()
            case .pluginDataTransmission(let m): type = .pluginDataTransmission; payload = try m.serializedBytes()
            case .unknown(let rawType, let bytes):
                return ControlFrame(rawType: rawType, payload: bytes)
            }
        } catch {
            throw .serializationFailed(type: self.type ?? .version, underlying: error)
        }
        return ControlFrame(type: type, payload: payload)
    }

    /// Serialisiert die Nachricht direkt in Bytes für die Leitung.
    public func encoded() throws(ControlMessageError) -> [UInt8] {
        try frame().encoded()
    }

    private static func decode<M: SwiftProtobuf.Message>(_ bytes: [UInt8]) throws -> M {
        // Pflichtfelder (proto2) nicht erzwingen: ein Server, der ein Feld
        // weglässt, soll nicht die Verbindung kosten.
        try M(serializedBytes: bytes, partial: true)
    }
}
