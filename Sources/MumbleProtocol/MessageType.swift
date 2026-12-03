// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Typkennung einer Control-Nachricht im TCP-Header.
///
/// Die Nummern entsprechen der Reihenfolge der Nachrichten in `Mumble.proto`
/// (siehe `src/Message.h` im Mumble-Quellbaum).
public enum MessageType: UInt16, CaseIterable, Sendable, CustomStringConvertible {
    case version = 0
    case udpTunnel = 1
    case authenticate = 2
    case ping = 3
    case reject = 4
    case serverSync = 5
    case channelRemove = 6
    case channelState = 7
    case userRemove = 8
    case userState = 9
    case banList = 10
    case textMessage = 11
    case permissionDenied = 12
    case acl = 13
    case queryUsers = 14
    case cryptSetup = 15
    case contextActionModify = 16
    case contextAction = 17
    case userList = 18
    case voiceTarget = 19
    case permissionQuery = 20
    case codecVersion = 21
    case userStats = 22
    case requestBlob = 23
    case serverConfig = 24
    case suggestConfig = 25
    case pluginDataTransmission = 26

    public var description: String {
        switch self {
        case .version: "Version"
        case .udpTunnel: "UDPTunnel"
        case .authenticate: "Authenticate"
        case .ping: "Ping"
        case .reject: "Reject"
        case .serverSync: "ServerSync"
        case .channelRemove: "ChannelRemove"
        case .channelState: "ChannelState"
        case .userRemove: "UserRemove"
        case .userState: "UserState"
        case .banList: "BanList"
        case .textMessage: "TextMessage"
        case .permissionDenied: "PermissionDenied"
        case .acl: "ACL"
        case .queryUsers: "QueryUsers"
        case .cryptSetup: "CryptSetup"
        case .contextActionModify: "ContextActionModify"
        case .contextAction: "ContextAction"
        case .userList: "UserList"
        case .voiceTarget: "VoiceTarget"
        case .permissionQuery: "PermissionQuery"
        case .codecVersion: "CodecVersion"
        case .userStats: "UserStats"
        case .requestBlob: "RequestBlob"
        case .serverConfig: "ServerConfig"
        case .suggestConfig: "SuggestConfig"
        case .pluginDataTransmission: "PluginDataTransmission"
        }
    }
}
