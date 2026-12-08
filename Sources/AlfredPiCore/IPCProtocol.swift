import Foundation

/// Commands sent from `alfred-pi` CLI / Alfred UI hooks to the persistent `alfred-pi daemon`
/// over the Unix domain socket.
public enum IPCRequestKind: String, Codable, Sendable {
    case ping
    case syncConfig
    case getSnapshot
    case createChat
    case selectChat
    case deleteChat
    case renameChat
    case sendInput
    case abort
    case respondExtensionUI
    case cycleModel
    case cycleThinking
    case compact
    case importSessions
    case getLastAssistantText
    case daemonStatus
    case shutdown
}

public struct IPCRequest: Codable, Sendable {
    public let kind: IPCRequestKind
    public let config: WorkflowConfig?
    public let chatId: String?
    public let sinceRevision: UInt64?
    public let sinceSidebarRevision: UInt64?
    public let filterQuery: String?
    public let text: String?
    public let cwd: String?
    public let extensionRequestId: String?
    public let extensionConfirmed: Bool?
    public let extensionCancelled: Bool?
    public let clearComposer: Bool?

    public init(
        kind: IPCRequestKind,
        config: WorkflowConfig? = nil,
        chatId: String? = nil,
        sinceRevision: UInt64? = nil,
        sinceSidebarRevision: UInt64? = nil,
        filterQuery: String? = nil,
        text: String? = nil,
        cwd: String? = nil,
        extensionRequestId: String? = nil,
        extensionConfirmed: Bool? = nil,
        extensionCancelled: Bool? = nil,
        clearComposer: Bool? = nil
    ) {
        self.kind = kind
        self.config = config
        self.chatId = chatId
        self.sinceRevision = sinceRevision
        self.sinceSidebarRevision = sinceSidebarRevision
        self.filterQuery = filterQuery
        self.text = text
        self.cwd = cwd
        self.extensionRequestId = extensionRequestId
        self.extensionConfirmed = extensionConfirmed
        self.extensionCancelled = extensionCancelled
        self.clearComposer = clearComposer
    }
}

public struct DaemonStatusInfo: Codable, Equatable, Sendable {
    public let pid: Int32
    public let uptimeSeconds: Double
    public let totalChats: Int
    public let liveWorkers: Int
    public let runningWorkers: Int
    public let socketPath: String
    public let piBinaryPath: String

    public init(
        pid: Int32,
        uptimeSeconds: Double,
        totalChats: Int,
        liveWorkers: Int,
        runningWorkers: Int,
        socketPath: String,
        piBinaryPath: String
    ) {
        self.pid = pid
        self.uptimeSeconds = uptimeSeconds
        self.totalChats = totalChats
        self.liveWorkers = liveWorkers
        self.runningWorkers = runningWorkers
        self.socketPath = socketPath
        self.piBinaryPath = piBinaryPath
    }
}

public struct IPCResponse: Codable, Sendable {
    public let ok: Bool
    public let error: String?
    public let snapshot: UISnapshot?
    public let textResult: String?
    public let status: DaemonStatusInfo?

    public init(
        ok: Bool,
        error: String? = nil,
        snapshot: UISnapshot? = nil,
        textResult: String? = nil,
        status: DaemonStatusInfo? = nil
    ) {
        self.ok = ok
        self.error = error
        self.snapshot = snapshot
        self.textResult = textResult
        self.status = status
    }

    public static func failure(_ message: String) -> IPCResponse {
        IPCResponse(ok: false, error: message)
    }
}
