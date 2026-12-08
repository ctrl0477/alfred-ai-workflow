import Foundation

/// Flexible JSON value representation for untyped or extensible Pi RPC fields.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): return Int(v)
        case .double(let v): return Int(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(_ key: String) -> JSONValue? {
        objectValue?[key]
    }

    /// Extracts human-readable text from a Pi content block array or plain string.
    public var extractedText: String {
        switch self {
        case .string(let s):
            return s
        case .array(let items):
            return items.compactMap { item -> String? in
                guard let obj = item.objectValue else { return item.stringValue }
                if obj["type"]?.stringValue == "text" {
                    return obj["text"]?.stringValue
                }
                return obj["text"]?.stringValue
            }.joined()
        case .object(let obj):
            if let text = obj["text"]?.stringValue { return text }
            if let content = obj["content"] { return content.extractedText }
            return ""
        default:
            return ""
        }
    }
}

// MARK: - Pi RPC Outgoing Commands

public struct PiImageAttachment: Codable, Equatable, Sendable {
    public let type: String
    public let data: String
    public let mimeType: String

    public init(data: String, mimeType: String) {
        self.type = "image"
        self.data = data
        self.mimeType = mimeType
    }
}

/// Typed command sent to `pi --mode rpc` over stdin.
public struct PiRPCCommand: Encodable, Sendable {
    public let id: String?
    public let type: String
    public let payload: [String: JSONValue]

    public init(id: String? = nil, type: String, payload: [String: JSONValue] = [:]) {
        self.id = id
        self.type = type
        self.payload = payload
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        if let id {
            try container.encode(id, forKey: DynamicCodingKey("id"))
        }
        try container.encode(type, forKey: DynamicCodingKey("type"))
        for (key, value) in payload {
            try container.encode(value, forKey: DynamicCodingKey(key))
        }
    }

    // Convenience builders matching Pi 1.8.0 RPC spec
    public static func prompt(
        id: String,
        message: String,
        images: [PiImageAttachment] = [],
        streamingBehavior: String? = nil
    ) -> PiRPCCommand {
        var p: [String: JSONValue] = ["message": .string(message)]
        if !images.isEmpty {
            p["images"] = .array(images.map { img in
                .object([
                    "type": .string(img.type),
                    "data": .string(img.data),
                    "mimeType": .string(img.mimeType)
                ])
            })
        }
        if let streamingBehavior {
            p["streamingBehavior"] = .string(streamingBehavior)
        }
        return PiRPCCommand(id: id, type: "prompt", payload: p)
    }

    public static func steer(id: String, message: String, images: [PiImageAttachment] = []) -> PiRPCCommand {
        var p: [String: JSONValue] = ["message": .string(message)]
        if !images.isEmpty {
            p["images"] = .array(images.map {
                .object(["type": .string($0.type), "data": .string($0.data), "mimeType": .string($0.mimeType)])
            })
        }
        return PiRPCCommand(id: id, type: "steer", payload: p)
    }

    public static func followUp(id: String, message: String, images: [PiImageAttachment] = []) -> PiRPCCommand {
        var p: [String: JSONValue] = ["message": .string(message)]
        if !images.isEmpty {
            p["images"] = .array(images.map {
                .object(["type": .string($0.type), "data": .string($0.data), "mimeType": .string($0.mimeType)])
            })
        }
        return PiRPCCommand(id: id, type: "follow_up", payload: p)
    }

    public static func abort(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "abort")
    }

    public static func getState(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_state")
    }

    public static func getMessages(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_messages")
    }

    public static func getCommands(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_commands")
    }

    public static func getAvailableModels(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_available_models")
    }

    public static func setModel(id: String, provider: String, modelId: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "set_model", payload: [
            "provider": .string(provider),
            "modelId": .string(modelId)
        ])
    }

    public static func cycleModel(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "cycle_model")
    }

    public static func setThinkingLevel(id: String, level: ThinkingLevel) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "set_thinking_level", payload: ["level": .string(level.rawValue)])
    }

    public static func cycleThinkingLevel(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "cycle_thinking_level")
    }

    public static func compact(id: String, customInstructions: String? = nil) -> PiRPCCommand {
        var p: [String: JSONValue] = [:]
        if let customInstructions, !customInstructions.isEmpty {
            p["customInstructions"] = .string(customInstructions)
        }
        return PiRPCCommand(id: id, type: "compact", payload: p)
    }

    public static func setAutoCompaction(id: String, enabled: Bool) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "set_auto_compaction", payload: ["enabled": .bool(enabled)])
    }

    public static func setAutoRetry(id: String, enabled: Bool) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "set_auto_retry", payload: ["enabled": .bool(enabled)])
    }

    public static func bash(id: String, command: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "bash", payload: ["command": .string(command)])
    }

    public static func abortBash(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "abort_bash")
    }

    public static func getSessionStats(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_session_stats")
    }

    public static func setSessionName(id: String, name: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "set_session_name", payload: ["name": .string(name)])
    }

    public static func newSession(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "new_session")
    }

    public static func switchSession(id: String, sessionPath: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "switch_session", payload: ["sessionPath": .string(sessionPath)])
    }

    public static func getForkMessages(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_fork_messages")
    }

    public static func fork(id: String, entryId: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "fork", payload: ["entryId": .string(entryId)])
    }

    public static func exportHtml(id: String, outputPath: String? = nil) -> PiRPCCommand {
        var p: [String: JSONValue] = [:]
        if let outputPath, !outputPath.isEmpty {
            p["outputPath"] = .string(outputPath)
        }
        return PiRPCCommand(id: id, type: "export_html", payload: p)
    }

    public static func getLastAssistantText(id: String) -> PiRPCCommand {
        PiRPCCommand(id: id, type: "get_last_assistant_text")
    }

    public static func extensionUIResponse(
        requestId: String,
        value: String? = nil,
        confirmed: Bool? = nil,
        cancelled: Bool? = nil
    ) -> PiRPCCommand {
        var p: [String: JSONValue] = [:]
        if let value { p["value"] = .string(value) }
        if let confirmed { p["confirmed"] = .bool(confirmed) }
        if let cancelled { p["cancelled"] = .bool(cancelled) }
        return PiRPCCommand(id: requestId, type: "extension_ui_response", payload: p)
    }
}

// MARK: - Pi RPC Incoming Records

public struct PiRPCResponse: Sendable {
    public let id: String?
    public let command: String?
    public let success: Bool
    public let data: JSONValue?
    public let error: String?

    public init(id: String?, command: String?, success: Bool, data: JSONValue?, error: String?) {
        self.id = id
        self.command = command
        self.success = success
        self.data = data
        self.error = error
    }
}

public struct PiModelInfo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String?
    public let provider: String
    public let reasoning: Bool?
    public let contextWindow: Int?
    public let maxTokens: Int?

    public init(
        id: String,
        name: String? = nil,
        provider: String,
        reasoning: Bool? = nil,
        contextWindow: Int? = nil,
        maxTokens: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.reasoning = reasoning
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
    }

    public var displayName: String {
        if id.contains("/") { return id }
        return "\(provider)/\(id)"
    }

    public var shortName: String {
        if let last = id.split(separator: "/").last {
            return String(last)
        }
        return id
    }
}

public struct PiSlashCommandInfo: Codable, Equatable, Sendable {
    public let name: String
    public let description: String?
    public let source: String?

    public init(name: String, description: String? = nil, source: String? = nil) {
        self.name = name
        self.description = description
        self.source = source
    }
}

public struct PiStateData: Sendable {
    public let model: PiModelInfo?
    public let thinkingLevel: ThinkingLevel
    public let isStreaming: Bool
    public let isCompacting: Bool
    public let sessionId: String?
    public let sessionFile: String?
    public let sessionName: String?
    public let autoCompactionEnabled: Bool
    public let messageCount: Int
    public let pendingMessageCount: Int

    public static func parse(from value: JSONValue?) -> PiStateData? {
        guard let obj = value?.objectValue else { return nil }
        var modelInfo: PiModelInfo?
        if let m = obj["model"]?.objectValue,
           let id = m["id"]?.stringValue,
           let provider = m["provider"]?.stringValue {
            modelInfo = PiModelInfo(
                id: id,
                name: m["name"]?.stringValue,
                provider: provider,
                reasoning: m["reasoning"]?.boolValue,
                contextWindow: m["contextWindow"]?.intValue,
                maxTokens: m["maxTokens"]?.intValue
            )
        }
        let thinking = ThinkingLevel(rawValue: obj["thinkingLevel"]?.stringValue ?? "default") ?? .default
        return PiStateData(
            model: modelInfo,
            thinkingLevel: thinking,
            isStreaming: obj["isStreaming"]?.boolValue ?? false,
            isCompacting: obj["isCompacting"]?.boolValue ?? false,
            sessionId: obj["sessionId"]?.stringValue,
            sessionFile: obj["sessionFile"]?.stringValue,
            sessionName: obj["sessionName"]?.stringValue,
            autoCompactionEnabled: obj["autoCompactionEnabled"]?.boolValue ?? true,
            messageCount: obj["messageCount"]?.intValue ?? 0,
            pendingMessageCount: obj["pendingMessageCount"]?.intValue ?? 0
        )
    }
}

public struct PiExtensionUIRequest: Codable, Equatable, Sendable {
    public let id: String
    public let method: String
    public let title: String?
    public let message: String?
    public let options: [String]?
    public let placeholder: String?
    public let prefill: String?
    public let notifyType: String?
    public let statusKey: String?
    public let statusText: String?
    public let widgetKey: String?
    public let widgetLines: [String]?

    public init(
        id: String,
        method: String,
        title: String? = nil,
        message: String? = nil,
        options: [String]? = nil,
        placeholder: String? = nil,
        prefill: String? = nil,
        notifyType: String? = nil,
        statusKey: String? = nil,
        statusText: String? = nil,
        widgetKey: String? = nil,
        widgetLines: [String]? = nil
    ) {
        self.id = id
        self.method = method
        self.title = title
        self.message = message
        self.options = options
        self.placeholder = placeholder
        self.prefill = prefill
        self.notifyType = notifyType
        self.statusKey = statusKey
        self.statusText = statusText
        self.widgetKey = widgetKey
        self.widgetLines = widgetLines
    }

    /// True if Pi is blocking awaiting an `extension_ui_response` from the host.
    public var requiresResponse: Bool {
        switch method {
        case "select", "confirm", "input", "editor":
            return true
        default:
            return false
        }
    }
}

/// Parsed incoming record from `pi --mode rpc` stdout.
public enum PiRPCRecord: Sendable {
    case response(PiRPCResponse)
    case extensionUIRequest(PiExtensionUIRequest)
    case event(type: String, payload: [String: JSONValue])

    public static func parse(lineData: Data) throws -> PiRPCRecord {
        let root = try JSONDecoder().decode(JSONValue.self, from: lineData)
        guard let obj = root.objectValue, let type = obj["type"]?.stringValue else {
            throw PiRPCParseError.missingType
        }

        if type == "response" {
            return .response(PiRPCResponse(
                id: obj["id"]?.stringValue,
                command: obj["command"]?.stringValue,
                success: obj["success"]?.boolValue ?? false,
                data: obj["data"],
                error: obj["error"]?.stringValue
            ))
        }

        if type == "extension_ui_request" {
            let req = PiExtensionUIRequest(
                id: obj["id"]?.stringValue ?? UUID().uuidString,
                method: obj["method"]?.stringValue ?? "notify",
                title: obj["title"]?.stringValue,
                message: obj["message"]?.stringValue,
                options: obj["options"]?.arrayValue?.compactMap { $0.stringValue },
                placeholder: obj["placeholder"]?.stringValue,
                prefill: obj["prefill"]?.stringValue,
                notifyType: obj["notifyType"]?.stringValue,
                statusKey: obj["statusKey"]?.stringValue,
                statusText: obj["statusText"]?.stringValue,
                widgetKey: obj["widgetKey"]?.stringValue,
                widgetLines: obj["widgetLines"]?.arrayValue?.compactMap { $0.stringValue }
            )
            return .extensionUIRequest(req)
        }

        return .event(type: type, payload: obj)
    }
}

public enum PiRPCParseError: Error, LocalizedError, Sendable {
    case missingType

    public var errorDescription: String? {
        "Incoming Pi RPC JSON line missing 'type' field"
    }
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(_ string: String) {
        self.stringValue = string
        self.intValue = nil
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = "\(intValue)"
        self.intValue = intValue
    }
}
