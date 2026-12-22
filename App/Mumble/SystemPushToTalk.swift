// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

#if MUMBLE_PUSH_TO_TALK && canImport(PushToTalk)
import AVFoundation
import PushToTalk

/// The system's push-to-talk button (Push to Talk framework, iOS 16+): a
/// button on the Lock Screen and in the Dynamic Island while a channel is
/// joined.
///
/// Only with the build flag `MUMBLE_PUSH_TO_TALK` (see
/// `App/pushtotalk.yml`) and the entitlement
/// `com.apple.developer.push-to-talk`. Only the system button for own
/// transmitting is used. Receiving works as without the framework, via the
/// "audio" background mode and the permanently active audio session; there
/// are no PTT push notifications, because the Mumble server sends none.
/// Active speakers are not reported to the system, because the framework
/// would then deactivate the audio session itself.
@MainActor
final class SystemPushToTalk: NSObject {
    static let isAvailable = true

    private var manager: PTChannelManager?
    private var isSystemTransmitting = false
    private var pendingJoinName: String?
    /// Leaves requested by the app itself whose confirmation has not
    /// arrived yet; they must not end a session started meanwhile.
    private var pendingOwnLeaves = 0
    /// Fixed identifier of the one channel of this app.
    private let channelUUID: UUID = {
        let key = "systemPushToTalkChannel"
        if let text = UserDefaults.standard.string(forKey: key), let uuid = UUID(uuidString: text) { return uuid }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: key)
        return uuid
    }()
    private nonisolated static let nameKey = "systemPushToTalkChannelName"

    private var model: AppModel { AppModel.shared }

    /// When the app starts: create the channel manager (also so that a
    /// channel restored by the system can be left).
    func start() {
        guard manager == nil else { return }
        Task {
            do {
                let manager = try await PTChannelManager.channelManager(delegate: self, restorationDelegate: self)
                self.manager = manager
                if manager.activeChannelUUID != nil, !model.isSessionActive {
                    pendingOwnLeaves += 1
                    manager.leaveChannel(channelUUID: channelUUID)
                }
                if let name = pendingJoinName {
                    pendingJoinName = nil
                    sessionStarted(name: name)
                }
            } catch {
                model.log.add("System push-to-talk not available: \(error.localizedDescription)")
            }
        }
    }

    /// The session starts (in the foreground): join the channel.
    func sessionStarted(name: String) {
        UserDefaults.standard.set(name, forKey: Self.nameKey)
        guard let manager else {
            pendingJoinName = name
            return
        }
        manager.requestJoinChannel(channelUUID: channelUUID, descriptor: PTChannelDescriptor(name: name, image: nil))
    }

    /// The session ends: leave the channel.
    func sessionEnded() {
        pendingJoinName = nil
        guard let manager, manager.activeChannelUUID != nil else { return }
        pendingOwnLeaves += 1
        manager.leaveChannel(channelUUID: channelUUID)
    }

    /// Transmitting ended for another reason (time limit, interruption):
    /// bring the system's display along.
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

    fileprivate func left(requestedByApp: Bool) {
        isSystemTransmitting = false
        model.setPushToTalk(false, source: .system)
        // Confirmation of a leave the app asked for (possibly arriving after
        // the next session started): nothing else to do.
        if pendingOwnLeaves > 0 {
            pendingOwnLeaves -= 1
            return
        }
        if requestedByApp { return }
        // Left via the system display: end the session.
        if model.isSessionActive { model.disconnect() }
    }

    fileprivate func failedToLeave() {
        if pendingOwnLeaves > 0 { pendingOwnLeaves -= 1 }
    }
}

extension SystemPushToTalk: PTChannelManagerDelegate {
    nonisolated func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID,
                                    reason: PTChannelJoinReason) {
        Task { @MainActor in self.model.log.add("System push-to-talk: channel joined") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID,
                                    reason: PTChannelLeaveReason) {
        let programmatic = reason == .developerRequest
        Task { @MainActor in
            self.model.log.add("System push-to-talk: channel left")
            self.left(requestedByApp: programmatic)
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
        // Not used without a push service on the server.
    }

    nonisolated func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID,
                                        pushPayload: [String: Any]) -> PTPushResult {
        // Does not occur (no push notifications); leave as a precaution.
        .leaveChannel
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in self.model.log.add("System push-to-talk: audio session activated") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        Task { @MainActor in
            self.model.log.add("System push-to-talk: audio session deactivated")
            // Receiving needs the permanently active audio session: activate
            // it again after transmitting via the system button and rebuild
            // the engine.
            if self.model.isSessionActive { self.model.resumeAudio() }
        }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, failedToJoinChannel channelUUID: UUID,
                                    error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.model.log.add("System push-to-talk: joining failed: \(text)") }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager, failedToLeaveChannel channelUUID: UUID,
                                    error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in
            self.model.log.add("System push-to-talk: leaving failed: \(text)")
            self.failedToLeave()
        }
    }

    nonisolated func channelManager(_ channelManager: PTChannelManager,
                                    failedToBeginTransmittingInChannel channelUUID: UUID, error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.model.log.add("System push-to-talk: cannot transmit: \(text)") }
    }
}

extension SystemPushToTalk: PTChannelRestorationDelegate {
    nonisolated func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        PTChannelDescriptor(name: UserDefaults.standard.string(forKey: Self.nameKey) ?? "Mumble", image: nil)
    }
}

#else

/// Without the build flag `MUMBLE_PUSH_TO_TALK`: no system push-to-talk
/// button. Transmitting from outside the app works via the shortcut
/// "Talk" and the headset button.
@MainActor
final class SystemPushToTalk {
    static let isAvailable = false

    func start() {}
    func sessionStarted(name: String) {}
    func sessionEnded() {}
    func transmittingChanged(_ active: Bool) {}
}

#endif
