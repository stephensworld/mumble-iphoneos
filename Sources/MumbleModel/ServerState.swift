// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import MumbleProtocol

/// Vollständiger Zustand einer Serververbindung als Wertetyp.
///
/// `apply(_:)` verarbeitet eine Control-Nachricht und liefert die daraus
/// folgenden Ereignisse. Die Logik folgt dem Desktop-Client und MumbleKit:
/// Kanäle und Benutzer werden beim ersten Auftauchen angelegt, spätere
/// Nachrichten ändern nur die gesetzten Felder.
public struct ServerState: Sendable, Equatable {
    public private(set) var channels: [UInt32: Channel] = [:]
    public private(set) var users: [UInt32: User] = [:]
    /// Eigene Sitzung, bekannt ab `ServerSync`.
    public private(set) var ownSession: UInt32?
    /// `true`, sobald `ServerSync` eingetroffen ist.
    public private(set) var isSynchronized = false
    public private(set) var serverVersion: MumbleVersion?
    public private(set) var configuration = ServerConfiguration()

    public init() {}

    // MARK: - Abfragen

    public var rootChannel: Channel? { channels[Channel.rootID] }
    public var ownUser: User? { ownSession.flatMap { users[$0] } }

    /// Unterkanäle in Anzeigereihenfolge: Position, dann Name.
    public func children(of channelID: UInt32) -> [Channel] {
        channels.values
            .filter { $0.parentID == channelID && $0.id != channelID }
            .sorted(by: Self.channelOrder)
    }

    /// Benutzer in einem Kanal, nach Namen sortiert.
    public func users(in channelID: UInt32) -> [User] {
        users.values
            .filter { $0.channelID == channelID }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.session < rhs.session : order == .orderedAscending
            }
    }

    /// Kanalnamen von der Wurzel bis zum Kanal.
    public func path(to channelID: UInt32) -> [Channel] {
        var result: [Channel] = []
        var current = channels[channelID]
        var seen: Set<UInt32> = []
        while let channel = current, seen.insert(channel.id).inserted {
            result.append(channel)
            current = channel.parentID.flatMap { channels[$0] }
        }
        return result.reversed()
    }

    /// Prüft, ob `candidate` im Teilbaum unter `ancestor` liegt (inklusive).
    public func isDescendant(_ candidate: UInt32, of ancestor: UInt32) -> Bool {
        var current: UInt32? = candidate
        var seen: Set<UInt32> = []
        while let id = current, seen.insert(id).inserted {
            if id == ancestor { return true }
            current = channels[id]?.parentID
        }
        return false
    }

    /// Kanalbaum ab `channelID` für die Anzeige.
    public func tree(from channelID: UInt32 = Channel.rootID) -> ChannelNode? {
        tree(from: channelID, visited: [])
    }

    private func tree(from channelID: UInt32, visited: Set<UInt32>) -> ChannelNode? {
        guard let channel = channels[channelID], !visited.contains(channelID) else { return nil }
        let next = visited.union([channelID])
        return ChannelNode(
            channel: channel,
            users: users(in: channelID),
            children: children(of: channelID).compactMap { tree(from: $0.id, visited: next) }
        )
    }

    static func channelOrder(_ lhs: Channel, _ rhs: Channel) -> Bool {
        if lhs.position != rhs.position { return lhs.position < rhs.position }
        let order = lhs.name.localizedStandardCompare(rhs.name)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.id < rhs.id
    }

    // MARK: - Sprechstatus

    /// Setzt den Sprechstatus eines Benutzers (aus dem Sprachkanal).
    @discardableResult
    public mutating func setTalking(_ session: UInt32, _ isTalking: Bool, context: UInt32 = 0) -> [ServerEvent] {
        guard var user = users[session] else { return [] }
        let changed = user.isTalking != isTalking
        user.isTalking = isTalking
        user.talkContext = isTalking ? context : 0
        users[session] = user
        return changed ? [.talkingChanged(session, isTalking: isTalking)] : []
    }

    /// Benutzer, die gerade sprechen.
    public var talkingUsers: [User] {
        users.values.filter(\.isTalking).sorted { $0.session < $1.session }
    }

    // MARK: - Nachrichten anwenden

    /// Wendet eine Control-Nachricht an. Nachrichten ohne Einfluss auf den
    /// Zustand liefern eine leere Liste.
    @discardableResult
    public mutating func apply(_ message: ControlMessage) -> [ServerEvent] {
        switch message {
        case .version(let m): return applyVersion(m)
        case .reject(let m):
            return [.rejected(m.hasType ? m.type : nil, reason: m.hasReason ? m.reason : nil)]
        case .serverSync(let m): return applyServerSync(m)
        case .serverConfig(let m): return applyServerConfig(m)
        case .suggestConfig(let m):
            if m.hasPushToTalk { configuration.suggestsPushToTalk = m.pushToTalk }
            if m.hasPositional { configuration.suggestsPositionalAudio = m.positional }
            return [.serverConfigChanged]
        case .codecVersion(let m):
            configuration.opus = m.opus
            return [.serverConfigChanged]
        case .channelState(let m): return applyChannelState(m)
        case .channelRemove(let m): return removeChannel(m.channelID)
        case .userState(let m): return applyUserState(m)
        case .userRemove(let m): return applyUserRemove(m)
        case .permissionQuery(let m): return applyPermissionQuery(m)
        case .textMessage(let m):
            return [.textMessage(ReceivedTextMessage(
                actor: m.hasActor ? m.actor : nil,
                targetSessions: m.session,
                targetChannels: m.channelID,
                targetTrees: m.treeID,
                message: m.message
            ))]
        case .permissionDenied(let m): return [.permissionDenied(m)]
        default: return []
        }
    }

    /// Wendet mehrere Nachrichten nacheinander an.
    @discardableResult
    public mutating func apply<S: Sequence>(_ messages: S) -> [ServerEvent] where S.Element == ControlMessage {
        messages.flatMap { apply($0) }
    }

    private mutating func applyVersion(_ m: MumbleProto_Version) -> [ServerEvent] {
        let version = MumbleVersion(message: m)
        serverVersion = version
        return [.serverVersion(version, release: m.hasRelease ? m.release : nil)]
    }

    private mutating func applyServerSync(_ m: MumbleProto_ServerSync) -> [ServerEvent] {
        var events: [ServerEvent] = []
        if m.hasMaxBandwidth { configuration.maxBandwidth = m.maxBandwidth }
        if m.hasWelcomeText { configuration.welcomeText = m.welcomeText }
        if m.hasPermissions, channels[Channel.rootID] != nil {
            channels[Channel.rootID]?.permissions = UInt32(truncatingIfNeeded: m.permissions)
            events.append(.permissionsChanged(channel: Channel.rootID))
        }
        if m.hasSession {
            ownSession = m.session
            isSynchronized = true
            events.append(.synchronized(ownSession: m.session))
        }
        return events
    }

    private mutating func applyServerConfig(_ m: MumbleProto_ServerConfig) -> [ServerEvent] {
        if m.hasMaxBandwidth { configuration.maxBandwidth = m.maxBandwidth }
        if m.hasWelcomeText { configuration.welcomeText = m.welcomeText }
        if m.hasAllowHtml { configuration.allowHTML = m.allowHtml }
        if m.hasMessageLength { configuration.messageLength = m.messageLength }
        if m.hasImageMessageLength { configuration.imageMessageLength = m.imageMessageLength }
        if m.hasMaxUsers { configuration.maxUsers = m.maxUsers }
        if m.hasRecordingAllowed { configuration.recordingAllowed = m.recordingAllowed }
        return [.serverConfigChanged]
    }

    // MARK: Kanäle

    private mutating func applyChannelState(_ m: MumbleProto_ChannelState) -> [ServerEvent] {
        guard m.hasChannelID else { return [] }
        let id = m.channelID
        var events: [ServerEvent] = []

        if channels[id] == nil {
            // Neue Kanäle brauchen einen Elternkanal, nur die Wurzel nicht.
            guard id == Channel.rootID || m.hasParent else { return [] }
            channels[id] = Channel(id: id, parentID: id == Channel.rootID ? nil : m.parent)
            events.append(.channelAdded(id))
        } else if m.hasParent, id != Channel.rootID, channels[id]?.parentID != m.parent {
            // Verschieben, aber keine Zyklen zulassen.
            if m.parent != id && !isDescendant(m.parent, of: id) {
                let old = channels[id]?.parentID
                channels[id]?.parentID = m.parent
                events.append(.channelMoved(id, from: old, to: m.parent))
            }
        }

        guard var channel = channels[id] else { return events }
        let before = channel

        if m.hasName { channel.name = m.name }
        if m.hasPosition { channel.position = m.position }
        if m.hasTemporary { channel.isTemporary = m.temporary }
        if m.hasMaxUsers { channel.maxUsers = m.maxUsers }
        if m.hasIsEnterRestricted { channel.isEnterRestricted = m.isEnterRestricted }
        if m.hasCanEnter { channel.canEnter = m.canEnter }
        if m.hasDescriptionHash {
            if channel.descriptionHash != m.descriptionHash { channel.description = nil }
            channel.descriptionHash = m.descriptionHash
        }
        if m.hasDescription_p {
            channel.description = m.description_p
            if !m.hasDescriptionHash { channel.descriptionHash = nil }
        }
        channels[id] = channel
        if channel != before && !events.contains(.channelAdded(id)) {
            events.append(.channelChanged(id))
        }

        // Verknüpfungen; eine leere `links`-Liste ist von "nicht gesetzt" nicht
        // zu unterscheiden und wird daher wie im Desktop-Client ignoriert.
        var linksChanged = false
        if !m.links.isEmpty {
            for other in channels[id]?.links ?? [] { unlink(id, other) }
            for other in m.links { link(id, other) }
            linksChanged = true
        }
        for other in m.linksAdd { link(id, other); linksChanged = true }
        for other in m.linksRemove { unlink(id, other); linksChanged = true }
        if linksChanged { events.append(.channelLinksChanged(id)) }

        return events
    }

    private mutating func link(_ a: UInt32, _ b: UInt32) {
        guard a != b, channels[a] != nil, channels[b] != nil else { return }
        channels[a]?.links.insert(b)
        channels[b]?.links.insert(a)
    }

    private mutating func unlink(_ a: UInt32, _ b: UInt32) {
        channels[a]?.links.remove(b)
        channels[b]?.links.remove(a)
    }

    private mutating func removeChannel(_ id: UInt32) -> [ServerEvent] {
        guard let channel = channels[id], id != Channel.rootID else { return [] }
        var events: [ServerEvent] = []
        // Unterkanäle zuerst entfernen (der Server schickt sie normalerweise
        // selbst vorher, das hier ist nur Absicherung).
        for child in children(of: id) {
            events += removeChannel(child.id)
        }
        // Verbliebene Benutzer in den Elternkanal setzen.
        let fallback = channel.parentID ?? Channel.rootID
        for user in users.values where user.channelID == id {
            users[user.session]?.channelID = fallback
            events.append(.userMoved(user.session, from: id, to: fallback, actor: nil))
        }
        for other in channel.links { unlink(id, other) }
        for session in users.keys { users[session]?.listeningChannels.remove(id) }
        channels[id] = nil
        events.append(.channelRemoved(id))
        return events
    }

    private mutating func applyPermissionQuery(_ m: MumbleProto_PermissionQuery) -> [ServerEvent] {
        var events: [ServerEvent] = []
        if m.hasFlush && m.flush {
            for key in channels.keys { channels[key]?.permissions = nil }
            events.append(.permissionsChanged(channel: nil))
        }
        if m.hasChannelID, m.hasPermissions, channels[m.channelID] != nil {
            channels[m.channelID]?.permissions = m.permissions
            events.append(.permissionsChanged(channel: m.channelID))
        }
        return events
    }

    // MARK: Benutzer

    private mutating func applyUserState(_ m: MumbleProto_UserState) -> [ServerEvent] {
        guard m.hasSession else { return [] }
        let session = m.session
        var events: [ServerEvent] = []

        if users[session] == nil {
            // Wie im Desktop-Client: unbekannte Sitzung nur mit Namen anlegen.
            guard m.hasName else { return [] }
            users[session] = User(session: session, name: m.name,
                                  channelID: m.hasChannelID ? m.channelID : Channel.rootID)
            events.append(.userJoined(session))
        }
        guard var user = users[session] else { return events }
        let before = user
        let actor = m.hasActor ? m.actor : nil

        if m.hasName { user.name = m.name }
        if m.hasUserID { user.userID = m.userID }
        if m.hasMute { user.isMuted = m.mute }
        if m.hasDeaf { user.isDeafened = m.deaf }
        if m.hasSuppress { user.isSuppressed = m.suppress }
        if m.hasSelfMute { user.isSelfMuted = m.selfMute }
        if m.hasSelfDeaf { user.isSelfDeafened = m.selfDeaf }
        if m.hasPrioritySpeaker { user.isPrioritySpeaker = m.prioritySpeaker }
        if m.hasRecording { user.isRecording = m.recording }
        if m.hasHash { user.certificateHash = m.hash }
        if m.hasCommentHash {
            if user.commentHash != m.commentHash { user.comment = nil }
            user.commentHash = m.commentHash
        }
        if m.hasComment {
            user.comment = m.comment.isEmpty ? nil : m.comment
            if !m.hasCommentHash { user.commentHash = nil }
        }
        if m.hasTextureHash {
            if user.textureHash != m.textureHash { user.texture = nil }
            user.textureHash = m.textureHash
        }
        if m.hasTexture {
            user.texture = m.texture.isEmpty ? nil : m.texture
            if !m.hasTextureHash { user.textureHash = nil }
        }
        user.listeningChannels.formUnion(m.listeningChannelAdd)
        user.listeningChannels.subtract(m.listeningChannelRemove)

        var moved: (from: UInt32, to: UInt32)?
        if m.hasChannelID, user.channelID != m.channelID {
            moved = (user.channelID, m.channelID)
            user.channelID = m.channelID
        }

        users[session] = user
        let isNew = events.contains(.userJoined(session))
        if let moved, !isNew {
            events.append(.userMoved(session, from: moved.from, to: moved.to, actor: actor))
        }
        var withoutMove = user
        withoutMove.channelID = before.channelID
        if !isNew && withoutMove != before {
            events.append(.userChanged(session))
        }
        return events
    }

    private mutating func applyUserRemove(_ m: MumbleProto_UserRemove) -> [ServerEvent] {
        let session = m.session
        guard users.removeValue(forKey: session) != nil else { return [] }
        let actor = m.hasActor ? m.actor : nil
        let reason = m.hasReason && !m.reason.isEmpty ? m.reason : nil
        let banned = m.hasBan && m.ban
        var events: [ServerEvent] = [.userLeft(session, actor: actor, reason: reason, banned: banned)]
        if session == ownSession {
            events.append(.ownUserRemoved(actor: actor, reason: reason, banned: banned))
        }
        return events
    }
}

/// Knoten des Kanalbaums für die Anzeige.
public struct ChannelNode: Sendable, Equatable, Identifiable {
    public var channel: Channel
    public var users: [User]
    public var children: [ChannelNode]
    public var id: UInt32 { channel.id }

    /// Alle Benutzer im Teilbaum.
    public var totalUserCount: Int {
        users.count + children.reduce(0) { $0 + $1.totalUserCount }
    }
}
