// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import MumbleProtocol

/// Zerlegt einen aufgezeichneten Bytestrom in Nachrichten.
func decodeMessages(_ bytes: [UInt8], chunkSize: Int = .max) throws -> [ControlMessage] {
    var decoder = ControlFrameDecoder()
    var messages: [ControlMessage] = []
    var index = 0
    while index < bytes.count {
        let end = min(bytes.count, index + max(1, min(chunkSize, bytes.count)))
        for frame in try decoder.feed(bytes[index..<end]) {
            messages.append(try ControlMessage(frame: frame))
        }
        index = end
    }
    return messages
}

func channel(_ id: UInt32, parent: UInt32? = nil, name: String? = nil, position: Int32? = nil,
             configure: (inout MumbleProto_ChannelState) -> Void = { _ in }) -> ControlMessage {
    var m = MumbleProto_ChannelState()
    m.channelID = id
    if let parent { m.parent = parent }
    if let name { m.name = name }
    if let position { m.position = position }
    configure(&m)
    return .channelState(m)
}

func user(_ session: UInt32, name: String? = nil, channel: UInt32? = nil,
          configure: (inout MumbleProto_UserState) -> Void = { _ in }) -> ControlMessage {
    var m = MumbleProto_UserState()
    m.session = session
    if let name { m.name = name }
    if let channel { m.channelID = channel }
    configure(&m)
    return .userState(m)
}

func userRemove(_ session: UInt32, actor: UInt32? = nil, reason: String? = nil, ban: Bool = false) -> ControlMessage {
    var m = MumbleProto_UserRemove()
    m.session = session
    if let actor { m.actor = actor }
    if let reason { m.reason = reason }
    if ban { m.ban = true }
    return .userRemove(m)
}

func channelRemove(_ id: UInt32) -> ControlMessage {
    var m = MumbleProto_ChannelRemove()
    m.channelID = id
    return .channelRemove(m)
}

func serverSync(_ session: UInt32, welcome: String? = nil) -> ControlMessage {
    var m = MumbleProto_ServerSync()
    m.session = session
    if let welcome { m.welcomeText = welcome }
    return .serverSync(m)
}

/// Typische Anmeldefolge: Wurzel, zwei Kanäle, ein Unterkanal, zwei Benutzer.
let basicLogin: [ControlMessage] = [
    channel(0, name: "Root"),
    channel(1, parent: 0, name: "Relais", position: 10),
    channel(2, parent: 0, name: "Ortsverband"),
    channel(3, parent: 1, name: "Technik"),
    user(5, name: "DL4STE", channel: 0),
    user(7, name: "DB0XYZ", channel: 1),
    serverSync(5, welcome: "Willkommen"),
]
