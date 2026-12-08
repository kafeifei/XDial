import Foundation

public enum TunnelProviderOptionKey {
    public static let singBoxJSON = "sing_box_json"
    public static let scenarioID = "scenario_id"
    public static let workingDir = "working_dir"
}

/// Codable IPC messages exchanged between the host app and `PacketTunnelProvider` via `sendProviderMessage`.
public enum TunnelIPCMessage: Codable, Sendable, Hashable {
    case handshake
    case reloadConfig(singBoxJSON: String, scenarioID: String)
    case status
    case wake

    private enum CodingKeys: String, CodingKey {
        case type
        case singBoxJSON = "sing_box_json"
        case scenarioID = "scenario_id"
    }

    private enum MessageType: String, Codable {
        case handshake
        case reloadConfig = "reload_config"
        case status
        case wake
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
            self = .reloadConfig(singBoxJSON: json, scenarioID: scenarioID)
        case .status:
            self = .status
        case .wake:
            self = .wake
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .handshake:
            try container.encode(MessageType.handshake, forKey: .type)
        case .reloadConfig(let singBoxJSON, let scenarioID):
            try container.encode(MessageType.reloadConfig, forKey: .type)
            try container.encode(singBoxJSON, forKey: .singBoxJSON)
            try container.encode(scenarioID, forKey: .scenarioID)
        case .status:
            try container.encode(MessageType.status, forKey: .type)
        case .wake:
            try container.encode(MessageType.wake, forKey: .type)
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
    public var lastError: String?

    public enum CodingKeys: String, CodingKey {
        case commandPort = "command_port"
        case commandSecret = "command_secret"
        case scenarioID = "scenario_id"
        case lastError = "last_error"
    }

    public init(
        commandPort: Int,
        commandSecret: String,
        scenarioID: String,
        lastError: String? = nil
    ) {
        self.commandPort = commandPort
        self.commandSecret = commandSecret
        self.scenarioID = scenarioID
        self.lastError = lastError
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
