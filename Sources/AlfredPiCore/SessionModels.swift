import Foundation

public enum ChatStatus: String, Codable, Equatable, Sendable {
    case idle
    case running
    case waitingUI
    case error

    public var glyph: String {
        switch self {
        case .running: return "●"
        case .waitingUI: return "◐"
        case .idle: return "○"
        case .error: return "✕"
        }
    }
}

public struct ToolExecutionRecord: Codable, Equatable, Sendable {
    public let toolCallId: String
    public let toolName: String
    public var argsSummary: String
    public var outputPreview: String
    public var isFinished: Bool
    public var isError: Bool

    public init(
        toolCallId: String,
        toolName: String,
        argsSummary: String = "",
        outputPreview: String = "",
        isFinished: Bool = false,
        isError: Bool = false
    ) {
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.argsSummary = argsSummary
        self.outputPreview = outputPreview
        self.isFinished = isFinished
        self.isError = isError
    }
}

public enum TranscriptEntryKind: String, Codable, Equatable, Sendable {
    case user
    case assistant
    case bash
    case system
    case compaction
    case error
}

public struct TranscriptEntry: Codable, Equatable, Sendable {
    public let id: String
    public let kind: TranscriptEntryKind
    public var text: String
    public var thinking: String
    public var tools: [ToolExecutionRecord]
    public var isStreaming: Bool
    public let timestamp: Date

    public init(
        id: String = UUID().uuidString,
        kind: TranscriptEntryKind,
        text: String = "",
        thinking: String = "",
        tools: [ToolExecutionRecord] = [],
        isStreaming: Bool = false,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.thinking = thinking
        self.tools = tools
        self.isStreaming = isStreaming
        self.timestamp = timestamp
    }
}

public struct SessionStatsSnapshot: Codable, Equatable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var totalTokens: Int
    public var cost: Double
    public var contextTokens: Int
    public var contextWindow: Int
    public var contextPercent: Double

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        totalTokens: Int = 0,
        cost: Double = 0,
        contextTokens: Int = 0,
        contextWindow: Int = 0,
        contextPercent: Double = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cost = cost
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.contextPercent = contextPercent
    }

    public static func parse(from data: JSONValue?) -> SessionStatsSnapshot? {
        guard let obj = data?.objectValue else { return nil }
        let tokens = obj["tokens"]?.objectValue
        let ctx = obj["contextUsage"]?.objectValue
        return SessionStatsSnapshot(
            inputTokens: tokens?["input"]?.intValue ?? 0,
            outputTokens: tokens?["output"]?.intValue ?? 0,
            totalTokens: tokens?["total"]?.intValue ?? 0,
            cost: obj["cost"]?.doubleValue ?? 0,
            contextTokens: ctx?["tokens"]?.intValue ?? 0,
            contextWindow: ctx?["contextWindow"]?.intValue ?? 0,
            contextPercent: ctx?["percent"]?.doubleValue ?? 0
        )
    }
}

public struct PendingExtensionUI: Codable, Equatable, Sendable {
    public let request: PiExtensionUIRequest

    public init(request: PiExtensionUIRequest) {
        self.request = request
    }

    public var promptDescription: String {
        let title = request.title ?? "Extension Prompt"
        let msg = request.message.map { "\n\($0)" } ?? ""
        if let options = request.options, !options.isEmpty {
            let indexed = options.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "  ·  ")
            return "\(title)\(msg)\nOptions: \(indexed)"
        }
        return "\(title)\(msg)"
    }
}

/// Persisted lightweight metadata for a chat in AlfredPi's registry.
/// Conversation messages live in Pi's native JSONL session file (`sessionFile`).
public struct ChatMetadata: Codable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var cwd: String
    public var sessionFile: String?
    public var piSessionId: String?
    public var modelLabel: String
    public var thinkingLevel: ThinkingLevel
    public var createdAt: Date
    public var updatedAt: Date
    public var archived: Bool

    public init(
        id: String = UUID().uuidString,
        title: String = "New Chat",
        cwd: String,
        sessionFile: String? = nil,
        piSessionId: String? = nil,
        modelLabel: String = "",
        thinkingLevel: ThinkingLevel = .default,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        archived: Bool = false
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.sessionFile = sessionFile
        self.piSessionId = piSessionId
        self.modelLabel = modelLabel
        self.thinkingLevel = thinkingLevel
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.archived = archived
    }
}

/// Summary row sent to the left sidebar `dataview`.
public struct ChatSummary: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let cwdDisplay: String
    public let status: ChatStatus
    public let hasUnread: Bool
    public let modelShort: String
    public let updatedAt: Date
    public let isSelected: Bool

    public init(
        id: String,
        title: String,
        cwdDisplay: String,
        status: ChatStatus,
        hasUnread: Bool,
        modelShort: String,
        updatedAt: Date,
        isSelected: Bool
    ) {
        self.id = id
        self.title = title
        self.cwdDisplay = cwdDisplay
        self.status = status
        self.hasUnread = hasUnread
        self.modelShort = modelShort
        self.updatedAt = updatedAt
        self.isSelected = isSelected
    }
}

/// Complete UI snapshot returned by the daemon over IPC.
public struct UISnapshot: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let sidebarRevision: UInt64
    public let sidebarUnchanged: Bool
    public let unchanged: Bool
    public let activeChatId: String?
    public let activeChatTitle: String
    public let activeChatStatus: ChatStatus
    public let statusLine: String
    public let transcriptMarkdown: String
    public let chats: [ChatSummary]
    public let pendingExtensionUI: PendingExtensionUI?
    public let anyRunning: Bool
    public let activeRunning: Bool
    public let contextWarning: String?
    public let toastMessage: String?

    public init(
        revision: UInt64,
        sidebarRevision: UInt64 = 0,
        sidebarUnchanged: Bool = false,
        unchanged: Bool = false,
        activeChatId: String? = nil,
        activeChatTitle: String = "Pi",
        activeChatStatus: ChatStatus = .idle,
        statusLine: String = "",
        transcriptMarkdown: String = "",
        chats: [ChatSummary] = [],
        pendingExtensionUI: PendingExtensionUI? = nil,
        anyRunning: Bool = false,
        activeRunning: Bool = false,
        contextWarning: String? = nil,
        toastMessage: String? = nil
    ) {
        self.revision = revision
        self.sidebarRevision = sidebarRevision
        self.sidebarUnchanged = sidebarUnchanged
        self.unchanged = unchanged
        self.activeChatId = activeChatId
        self.activeChatTitle = activeChatTitle
        self.activeChatStatus = activeChatStatus
        self.statusLine = statusLine
        self.transcriptMarkdown = transcriptMarkdown
        self.chats = chats
        self.pendingExtensionUI = pendingExtensionUI
        self.anyRunning = anyRunning
        self.activeRunning = activeRunning
        self.contextWarning = contextWarning
        self.toastMessage = toastMessage
    }
}
