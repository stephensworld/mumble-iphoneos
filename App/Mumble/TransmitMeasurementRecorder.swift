// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AVFoundation
import Foundation
import MumbleKit
import Observation

/// Measurement recording of the transmit chain: 20 s of the microphone
/// signal before and after equalizer and transmit gain as WAV files, plus
/// a JSON file with input route, equalizer and gain, in
/// Documents/Measurements (visible in the Files app).
@MainActor
@Observable
final class TransmitMeasurementRecorder {
    enum State: Equatable {
        case idle
        case starting
        case recording(remainingSeconds: Int)
        case saving
        case saved(name: String)
        case failed(String)
    }

    static let duration = 20.0
    /// Without new samples for this long the recording ends early.
    static let stallTimeout: Duration = .seconds(5)

    private(set) var state = State.idle
    private var task: Task<Void, Never>?

    var isBusy: Bool {
        switch state {
        case .starting, .recording, .saving: true
        case .idle, .saved, .failed: false
        }
    }

    nonisolated static var directory: URL {
        URL.documentsDirectory.appending(path: "Measurements", directoryHint: .isDirectory)
    }

    func start(model: AppModel) {
        guard !isBusy else { return }
        model.refreshInputRoute()
        let route = model.inputRoute
        let enabled = AppSettings.transmitEQEnabled
        let equalizer = enabled ? AppSettings.transmitEQProfiles[route] : .flat
        let gain = AppSettings.transmitGain
        let measurement = TransmitMeasurement(duration: Self.duration, equalizer: equalizer, inputGain: gain)
        let started = Date()
        state = .starting
        task = Task {
            if let error = await model.beginMeasurementCapture(measurement) {
                model.endMeasurementCapture()
                state = .failed(error)
                return
            }
            state = .recording(remainingSeconds: Int(Self.duration))
            var lastCount = -1
            var lastProgress = ContinuousClock.now
            while !measurement.isComplete {
                try? await Task.sleep(for: .milliseconds(200))
                let count = measurement.recordedSamples
                let remaining = Double(measurement.capacity - count) / Double(measurement.sampleRate)
                state = .recording(remainingSeconds: Int(remaining.rounded(.up)))
                if count != lastCount {
                    lastCount = count
                    lastProgress = .now
                } else if ContinuousClock.now - lastProgress > Self.stallTimeout {
                    break
                }
            }
            let info = Self.info(model: model, route: route, enabled: enabled, started: started)
            model.endMeasurementCapture()
            guard measurement.recordedSamples >= measurement.sampleRate else {
                state = .failed(String(localized: "No microphone signal"))
                return
            }
            state = .saving
            do {
                let name = try await Self.save(measurement, info: info, started: started, route: route)
                model.log.add("Measurement recording saved: Measurements/\(name)")
                state = .saved(name: name)
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Route, hardware and settings at the end of the recording.
    private static func info(model: AppModel, route: TransmitInputRoute, enabled: Bool,
                             started: Date) -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let ports = { (ports: [AVAudioSessionPortDescription]) in
            ports.map { ["portType": $0.portType.rawValue, "portName": $0.portName] }
        }
        let options = AppSettings.audioOptions
        return [
            "timestamp": ISO8601DateFormatter().string(from: started),
            "inputRoute": [
                "profile": route.rawValue,
                "inputs": ports(session.currentRoute.inputs),
                "outputs": ports(session.currentRoute.outputs),
                "hardwareSampleRate": session.sampleRate,
                "captureSampleRate": model.captureSampleRate ?? session.sampleRate,
                "inputChannels": session.inputNumberOfChannels,
                "sessionMode": session.mode.rawValue,
            ] as [String: Any],
            "transmit": [
                "equalizerEnabled": enabled,
                "softClipKnee": Double(TransmitVolume.clipKnee),
            ] as [String: Any],
            "audioOptions": [
                "echoCancellation": options.voiceProcessing,
                "lowLatencyCapture": options.lowLatencyCapture,
                "preferSpeaker": options.preferSpeaker,
            ],
            "connected": model.connectionState == .connected,
            "app": AppLog.deviceSummary,
        ]
    }

    private static func save(_ measurement: TransmitMeasurement, info: [String: Any], started: Date,
                             route: TransmitInputRoute) async throws -> String {
        nonisolated(unsafe) let info = info
        return try await Task.detached(priority: .utility) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let base = "\(formatter.string(from: started))-\(route.rawValue)"
            let directory = Self.directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let (raw, processed) = measurement.recordings()
            let rawName = "\(base)-raw.wav", processedName = "\(base)-processed.wav"
            try WAVFile.pcm16(raw, sampleRate: measurement.sampleRate)
                .write(to: directory.appending(path: rawName), options: .atomic)
            try WAVFile.pcm16(processed, sampleRate: measurement.sampleRate)
                .write(to: directory.appending(path: processedName), options: .atomic)

            var json = info
            json["sampleRate"] = measurement.sampleRate
            json["durationSeconds"] = Double(raw.count) / Double(measurement.sampleRate)
            json["files"] = ["raw": rawName, "processed": processedName]
            json["format"] = "WAV, 16-bit PCM, mono"
            let rawLevels = TransmitMeasurement.levels(of: raw)
            let processedLevels = TransmitMeasurement.levels(of: processed)
            json["levels"] = [
                "raw": ["rmsDBFS": rawLevels.rms, "peakDBFS": rawLevels.peak],
                "processed": ["rmsDBFS": processedLevels.rms, "peakDBFS": processedLevels.peak],
            ]
            let equalizer = try JSONSerialization.jsonObject(with: JSONEncoder().encode(measurement.equalizer))
            json["equalizer"] = equalizer
            var transmit = json["transmit"] as? [String: Any] ?? [:]
            let gain = Double(measurement.inputGain)
            transmit["inputGainLinear"] = gain
            transmit["inputGainDecibels"] = gain > 0 ? 20 * log10(gain) : -120
            json["transmit"] = transmit
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appending(path: "\(base).json"), options: .atomic)
            return base
        }.value
    }
}
