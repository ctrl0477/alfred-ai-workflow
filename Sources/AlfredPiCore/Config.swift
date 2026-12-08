import Foundation

/// Thinking / reasoning depth levels supported by Pi (`pi --thinking <level>`).
public enum ThinkingLevel: String, Codable, CaseIterable, Sendable {
    case `default` = "default"
    case off = "off"
    case minimal = "minimal"
    case low = "low"
    case medium = "medium"
    case high = "high"
    case xhigh = "xhigh"
    case max = "max"

    /// Ordered levels valid for Pi RPC `set_thinking_level`.
    public static let rpcLevels: [ThinkingLevel] = [
        .off, .minimal, .low, .medium, .high, .xhigh, .max
    ]

    public var shortLabel: String {
        switch self {
        case .default: return "auto"
        case .off: return "off"
        case .minimal: return "min"
        case .low: return "low"
        case .medium: return "med"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        }
    }
}

public enum ContextLimitAction: String, Codable, CaseIterable, Sendable {
    case compact = "compact"
    case warn = "warn"
}

public enum ToolOutputVerbosity: String, Codable, CaseIterable, Sendable {
    case minimal = "minimal"
    case compact = "compact"
    case full = "full"
}

/// Configuration populated from Alfred Workflow Configuration environment variables
/// or persisted daemon defaults.
public struct WorkflowConfig: Codable, Equatable, Sendable {
    public var piBinaryPath: String
    public var defaultProvider: String
    public var defaultModel: String
    public var defaultThinkingLevel: ThinkingLevel
    public var autoCompaction: Bool
    /// Percentage threshold (0 = disabled, 10...99 = enforce via `contextLimitAction`).
    public var contextLimitPercent: Int
    public var contextLimitAction: ContextLimitAction
    public var defaultCwd: String
    public var maxBackgroundSessions: Int
    public var showThinking: Bool
    public var showToolOutput: ToolOutputVerbosity
    public var extraPiArgs: String

    public init(
        piBinaryPath: String = "",
        defaultProvider: String = "",
        defaultModel: String = "",
        defaultThinkingLevel: ThinkingLevel = .default,
        autoCompaction: Bool = true,
        contextLimitPercent: Int = 80,
        contextLimitAction: ContextLimitAction = .compact,
        defaultCwd: String = "~",
        maxBackgroundSessions: Int = 5,
        showThinking: Bool = true,
        showToolOutput: ToolOutputVerbosity = .compact,
        extraPiArgs: String = ""
    ) {
        self.piBinaryPath = piBinaryPath
        self.defaultProvider = defaultProvider
        self.defaultModel = defaultModel
        self.defaultThinkingLevel = defaultThinkingLevel
        self.autoCompaction = autoCompaction
        self.contextLimitPercent = Self.clampContextPercent(contextLimitPercent)
        self.contextLimitAction = contextLimitAction
        self.defaultCwd = defaultCwd.isEmpty ? "~" : defaultCwd
        self.maxBackgroundSessions = max(1, min(32, maxBackgroundSessions))
        self.showThinking = showThinking
        self.showToolOutput = showToolOutput
        self.extraPiArgs = extraPiArgs
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> WorkflowConfig {
        let thinkingRaw = env["default_thinking_level"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "default"
        let thinking = ThinkingLevel(rawValue: thinkingRaw) ?? .default

        let limitActionRaw = env["context_limit_action"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "compact"
        let limitAction = ContextLimitAction(rawValue: limitActionRaw) ?? .compact

        let toolOutRaw = env["show_tool_output"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "compact"
        let toolOut = ToolOutputVerbosity(rawValue: toolOutRaw) ?? .compact

        let contextPercent = Int(env["context_limit_percent"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 80
        let maxBg = Int(env["max_background_sessions"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 5

        return WorkflowConfig(
            piBinaryPath: env["pi_binary_path"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            defaultProvider: env["default_provider"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            defaultModel: env["default_model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            defaultThinkingLevel: thinking,
            autoCompaction: parseBool(env["auto_compaction"], default: true),
            contextLimitPercent: contextPercent,
            contextLimitAction: limitAction,
            defaultCwd: env["default_cwd"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "~",
            maxBackgroundSessions: maxBg,
            showThinking: parseBool(env["show_thinking"], default: true),
            showToolOutput: toolOut,
            extraPiArgs: env["extra_pi_args"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )
    }

    /// Returns true if any Alfred-specific workflow setting env var is present.
    public static func hasAlfredEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let keys = [
            "alfred_workflow_bundleid",
            "default_model",
            "default_thinking_level",
            "auto_compaction",
            "context_limit_percent",
            "default_cwd",
            "pi_binary_path"
        ]
        return keys.contains { env[$0] != nil }
    }

    public var resolvedDefaultCwd: String {
        let expanded = (defaultCwd as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return expanded
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    public var parsedExtraPiArgs: [String] {
        guard !extraPiArgs.isEmpty else { return [] }
        return ShellWords.split(extraPiArgs)
    }

    private static func clampContextPercent(_ value: Int) -> Int {
        if value <= 0 { return 0 }
        return max(10, min(99, value))
    }

    private static func parseBool(_ raw: String?, default defaultValue: Bool) -> Bool {
        guard let raw else { return defaultValue }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return defaultValue
        }
    }
}

/// Canonical filesystem locations for AlfredPi runtime state and shared Pi sessions.
public struct RuntimePaths: Sendable {
    public let supportDirectory: URL
    public let socketURL: URL
    public let pidURL: URL
    public let metadataURL: URL
    public let logURL: URL
    public let piSessionsDirectory: URL

    public init(supportDirectory: URL? = nil, piSessionsDirectory: URL? = nil) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        let baseSupport: URL
        if let supportDirectory {
            baseSupport = supportDirectory
        } else if let override = ProcessInfo.processInfo.environment["ALFRED_PI_DATA_DIR"], !override.isEmpty {
            baseSupport = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            baseSupport = home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("AlfredPi", isDirectory: true)
        }

        let sessionsDir: URL
        if let piSessionsDirectory {
            sessionsDir = piSessionsDirectory
        } else if let envDir = ProcessInfo.processInfo.environment["PI_CODING_AGENT_SESSION_DIR"], !envDir.isEmpty {
            sessionsDir = URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            sessionsDir = home
                .appendingPathComponent(".pi", isDirectory: true)
                .appendingPathComponent("agent", isDirectory: true)
                .appendingPathComponent("sessions", isDirectory: true)
        }

        self.supportDirectory = baseSupport
        self.socketURL = baseSupport.appendingPathComponent("daemon.sock")
        self.pidURL = baseSupport.appendingPathComponent("daemon.pid")
        self.metadataURL = baseSupport.appendingPathComponent("metadata.json")
        self.logURL = baseSupport.appendingPathComponent("daemon.log")
        self.piSessionsDirectory = sessionsDir
    }

    public func ensureSupportDirectoryExists() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

/// Minimal POSIX-like shell argument splitter supporting single/double quotes and backslash escapes.
public enum ShellWords {
    public static func split(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaping = false

        for ch in input {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaping = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}
