import Foundation

public enum TunnelProviderOptionKey {
    public static let singBoxJSON = "sing_box_json"
    public static let scenarioID = "scenario_id"
    public static let runtimeFingerprint = "runtime_fingerprint"
    public static let workingDir = "working_dir"
}

public struct TunnelReloadPayload: Codable, Sendable, Hashable {
    public var singBoxJSON: String
    public var scenarioID: String
    public var runtimeFingerprint: String?

    public enum CodingKeys: String, CodingKey {
        case singBoxJSON = "sing_box_json"
        case scenarioID = "scenario_id"
        case runtimeFingerprint = "runtime_fingerprint"
    }

    public init(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil
    ) {
        self.singBoxJSON = singBoxJSON
        self.scenarioID = scenarioID
        self.runtimeFingerprint = runtimeFingerprint
    }
}

/// Codable IPC messages exchanged between the host app and `PacketTunnelProvider` via `sendProviderMessage`.
public enum TunnelIPCMessage: Codable, Sendable, Hashable {
    case handshake
    case reloadConfig(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String? = nil)
    case status
    case wake
    /// Replaces the configuration envelope and runtime fingerprint held by the running extension
    /// WITHOUT reloading the service. Sent after a live hot switch (selector outbound, Tailscale exit
    /// node) so the extension's handshake fingerprint and on-disk cold-start envelope stay in sync
    /// with what is actually running. Answered with `TunnelReloadResponse`.
    case updateEnvelope(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String? = nil)

    private enum CodingKeys: String, CodingKey {
        case type
        case singBoxJSON = "sing_box_json"
        case scenarioID = "scenario_id"
        case runtimeFingerprint = "runtime_fingerprint"
    }

    private enum MessageType: String, Codable {
        case handshake
        case reloadConfig = "reload_config"
        case status
        case wake
        case updateEnvelope = "update_envelope"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(MessageType.self, forKey: .type)
        switch type {
        case .handshake:
            self = .handshake
        case .reloadConfig:
            let json = try container.decode(String.self, forKey: .singBoxJSON)
            let scenarioID = try container.decode(String.self, forKey: .scenarioID)
            let runtimeFingerprint = try container.decodeIfPresent(String.self, forKey: .runtimeFingerprint)
            self = .reloadConfig(
                singBoxJSON: json,
                scenarioID: scenarioID,
                runtimeFingerprint: runtimeFingerprint
            )
        case .status:
            self = .status
        case .wake:
            self = .wake
        case .updateEnvelope:
            let json = try container.decode(String.self, forKey: .singBoxJSON)
            let scenarioID = try container.decode(String.self, forKey: .scenarioID)
            let runtimeFingerprint = try container.decodeIfPresent(String.self, forKey: .runtimeFingerprint)
            self = .updateEnvelope(
                singBoxJSON: json,
                scenarioID: scenarioID,
                runtimeFingerprint: runtimeFingerprint
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .handshake:
            try container.encode(MessageType.handshake, forKey: .type)
        case .reloadConfig(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            try container.encode(MessageType.reloadConfig, forKey: .type)
            try container.encode(singBoxJSON, forKey: .singBoxJSON)
            try container.encode(scenarioID, forKey: .scenarioID)
            try container.encodeIfPresent(runtimeFingerprint, forKey: .runtimeFingerprint)
        case .status:
            try container.encode(MessageType.status, forKey: .type)
        case .wake:
            try container.encode(MessageType.wake, forKey: .type)
        case .updateEnvelope(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            try container.encode(MessageType.updateEnvelope, forKey: .type)
            try container.encode(singBoxJSON, forKey: .singBoxJSON)
            try container.encode(scenarioID, forKey: .scenarioID)
            try container.encodeIfPresent(runtimeFingerprint, forKey: .runtimeFingerprint)
        }
    }

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(from data: Data) throws -> TunnelIPCMessage {
        try JSONDecoder().decode(TunnelIPCMessage.self, from: data)
    }
}

public struct TunnelHandshakeResponse: Codable, Sendable, Hashable {
    public var commandPort: Int
    public var commandSecret: String
    public var scenarioID: String
    public var runtimeFingerprint: String?
    public var lastError: String?

    public enum CodingKeys: String, CodingKey {
        case commandPort = "command_port"
        case commandSecret = "command_secret"
        case scenarioID = "scenario_id"
        case runtimeFingerprint = "runtime_fingerprint"
        case lastError = "last_error"
    }

    public init(
        commandPort: Int,
        commandSecret: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil,
        lastError: String? = nil
    ) {
        self.commandPort = commandPort
        self.commandSecret = commandSecret
        self.scenarioID = scenarioID
        self.runtimeFingerprint = runtimeFingerprint
        self.lastError = lastError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commandPort = try container.decode(Int.self, forKey: .commandPort)
        self.commandSecret = try container.decode(String.self, forKey: .commandSecret)
        self.scenarioID = try container.decode(String.self, forKey: .scenarioID)
        self.runtimeFingerprint = try container.decodeIfPresent(String.self, forKey: .runtimeFingerprint)
        self.lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
    }
}

public struct TunnelReloadResponse: Codable, Sendable, Hashable {
    public var ok: Bool
    public var scenarioID: String
    public var error: String?

    public enum CodingKeys: String, CodingKey {
        case ok
        case scenarioID = "scenario_id"
        case error
    }

    public init(ok: Bool, scenarioID: String, error: String? = nil) {
        self.ok = ok
        self.scenarioID = scenarioID
        self.error = error
    }
}

public struct TunnelStatusResponse: Codable, Sendable, Hashable {
    public var scenarioID: String
    public var running: Bool
    public var lastError: String?

    public enum CodingKeys: String, CodingKey {
        case scenarioID = "scenario_id"
        case running
        case lastError = "last_error"
    }

    public init(scenarioID: String, running: Bool, lastError: String? = nil) {
        self.scenarioID = scenarioID
        self.running = running
        self.lastError = lastError
    }
}
