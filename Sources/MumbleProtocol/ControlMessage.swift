// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import SwiftProtobuf

/// Error while converting between frame and message.
public enum ControlMessageError: Error, Sendable {
    /// The protobuf payload could not be decoded.
    case malformedPayload(type: MessageType, underlying: any Error)
    /// The message could not be serialized (e.g. a required field is missing).
    case serializationFailed(type: MessageType, underlying: any Error)
}

/// All messages of the TCP control channel.
///
/// `UDPTunnel` carries no protobuf but a raw voice packet in UDP format;
/// that is why it only holds the bytes.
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
    /// Message of a type this client does not know.
    case unknown(rawType: UInt16, payload: [UInt8])

    /// Type identifier for the header; `nil` only for `.unknown` with a foreign identifier.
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

    /// Decodes a received frame.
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

    /// Serializes the message into a frame.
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

    /// Serializes the message directly into bytes for the wire.
    public func encoded() throws(ControlMessageError) -> [UInt8] {
        try frame().encoded()
    }

    private static func decode<M: SwiftProtobuf.Message>(_ bytes: [UInt8]) throws -> M {
        // Do not enforce required fields (proto2): a server that omits a field
        // should not cost the connection.
        try M(serializedBytes: bytes, partial: true)
    }
}
