// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

#if MUMBLE_PUSH_TO_TALK && canImport(PushToTalk)
import AVFoundation
import PushToTalk

/// Sprechtaste des Systems (Push-to-Talk-Framework, iOS 16+): Knopf auf
/// dem Sperrbildschirm und in der Dynamic Island, solange ein Kanal
/// beigetreten ist.
///
/// Nur mit dem Build-Schalter `MUMBLE_PUSH_TO_TALK` (siehe
/// `App/pushtotalk.yml`) und dem Entitlement
/// `com.apple.developer.push-to-talk`. Genutzt wird nur der Systemknopf für
/// eigenes Senden. Empfang läuft wie ohne Framework über den
/// Hintergrundmodus „Audio“ und die dauerhaft aktive Audio-Session; PTT-
/// Push-Nachrichten gibt es nicht, weil der Mumble-Server keine schickt.
/// Aktive Sprecher werden dem System nicht gemeldet, weil das Framework
/// danach die Audio-Session selbst deaktivieren würde.
@MainActor
final class SystemPushToTalk: NSObject {
    static let isAvailable = true

    private var manager: PTChannelManager?
    private var isSystemTransmitting = false
    private var pendingJoinName: String?
    /// Feste Kennung des einen Kanals dieser App.
    private let channelUUID: UUID = {
        let key = "systemPushToTalkChannel"
        if let text = UserDefaults.standard.string(forKey: key), let uuid = UUID(uuidString: text) { return uuid }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: key)
        return uuid
    }()
    private nonisolated static let nameKey = "systemPushToTalkChannelName"

    private var model: AppModel { AppModel.shared }

    /// Beim Start der App: Kanalverwaltung anlegen (auch, damit ein vom
    /// System wiederhergestellter Kanal verlassen werden kann).
    func start() {
        guard manager == nil else { return }
        Task {
            do {
                let manager = try await PTChannelManager.channelManager(delegate: self, restorationDelegate: self)
                self.manager = manager
                if manager.activeChannelUUID != nil, !model.isSessionActive {
                    manager.leaveChannel(channelUUID: channelUUID)
                }
                if let name = pendingJoinName {
                    pendingJoinName = nil
                    sessionStarted(name: name)
                }
            } catch {
                model.log.add("Systemsprechtaste nicht verfügbar: \(error.localizedDescription)")
            }
        }
    }

    /// Sitzung beginnt (im Vordergrund): Kanal beitreten.
    func sessionStarted(name: String) {
        UserDefaults.standard.set(name, forKey: Self.nameKey)
        guard let manager else {
            pendingJoinName = name
            return
        }
        manager.requestJoinChannel(channelUUID: channelUUID, descriptor: PTChannelDescriptor(name: name, image: nil))
    }

    /// Sitzung endet: Kanal verlassen.
    func sessionEnded() {
        pendingJoinName = nil
        guard let manager, manager.activeChannelUUID != nil else { return }
        manager.leaveChannel(channelUUID: channelUUID)
    }

    /// Senden endete aus anderem Grund (Zeitgrenze, Unterbrechung): die
    /// Anzeige des Systems mitnehmen.
    func transmittingChanged(_ active: Bool) {
        guard !active, isSystemTransmitting, let manager else { return }
        manager.stopTransmitting(channelUUID: channelUUID)
    }

    fileprivate func began() {
        isSystemTransmitting = true
        model.setPushToTalk(true, source: .system)
        if !model.isPushToTalkPressed { manager?.stopTransmitting(channelUUID: channelUUID) }
    }

    fileprivate func ended() {
        isSystemTransmitting = false
        model.setPushToTalk(false, source: .system)
    }

    fileprivate func left() {
        isSystemTransmitting = false
        model.setPushToTalk(false, source: .system)
        // Über die Systemanzeige verlassen: Sitzung beenden.
        if model.isSessionActive { model.disconnect() }
    }
}

extension SystemPushToTalk: PTChannelManagerDelegate {
    nonisolated func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID,
                                    reason: PTChannelJoinReason) {
        Task { @MainActor in self.model.log.add("Systemsprechtaste: Kanal beigetreten") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID,
                                    reason: PTChannelLeaveReason) {
        Task { @MainActor in
            self.model.log.add("Systemsprechtaste: Kanal verlassen")
            self.left()
        }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID,
                                    didBeginTransmittingFrom source: PTChannelTransmitRequestSource) {
        Task { @MainActor in self.began() }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID,
                                    didEndTransmittingFrom source: PTChannelTransmitRequestSource) {
        Task { @MainActor in self.ended() }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, receivedEphemeralPushToken pushToken: Data) {
        // Ohne Push-Dienst des Servers nicht verwendet.
    }

    nonisolated func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID,
                                        pushPayload: [String: Any]) -> PTPushResult {
        // Kommt nicht vor (keine Push-Nachrichten); vorsichtshalber verlassen.
        .leaveChannel
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in self.model.log.add("Systemsprechtaste: Audio-Session aktiviert") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        Task { @MainActor in
            self.model.log.add("Systemsprechtaste: Audio-Session deaktiviert")
            // Der Empfang braucht die dauerhaft aktive Audio-Session: nach dem
            // Senden über den Systemknopf wieder aktivieren und die Engine
            // neu aufbauen.
            if self.model.isSessionActive { self.model.resumeAudio() }
        }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, failedToJoinChannel channelUUID: UUID,
                                    error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.model.log.add("Systemsprechtaste: Beitritt fehlgeschlagen: \(text)") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager,
                                    failedToBeginTransmittingInChannel channelUUID: UUID, error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.model.log.add("Systemsprechtaste: Senden nicht möglich: \(text)") }
    }
}

extension SystemPushToTalk: PTChannelRestorationDelegate {
    nonisolated func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        PTChannelDescriptor(name: UserDefaults.standard.string(forKey: Self.nameKey) ?? "Mumble", image: nil)
    }
}

#else

/// Ohne Build-Schalter `MUMBLE_PUSH_TO_TALK`: keine Systemsprechtaste.
/// Senden von außen geht über den Kurzbefehl „Sprechen“ und die
/// Headset-Taste.
@MainActor
final class SystemPushToTalk {
    static let isAvailable = false

    func start() {}
    func sessionStarted(name: String) {}
    func sessionEnded() {}
    func transmittingChanged(_ active: Bool) {}
}

#endif
