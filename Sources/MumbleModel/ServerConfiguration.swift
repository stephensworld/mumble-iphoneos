// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Settings reported by the server (`ServerSync`, `ServerConfig`,
/// `SuggestConfig`, `CodecVersion`).
public struct ServerConfiguration: Sendable, Equatable {
    public var maxBandwidth: UInt32?
    public var welcomeText: String?
    public var allowHTML: Bool?
    public var messageLength: UInt32?
    public var imageMessageLength: UInt32?
    public var maxUsers: UInt32?
    public var recordingAllowed: Bool?
    public var suggestsPushToTalk: Bool?
    public var suggestsPositionalAudio: Bool?
    /// From `CodecVersion`: the server expects Opus.
    public var opus: Bool?

    public init() {}
}
