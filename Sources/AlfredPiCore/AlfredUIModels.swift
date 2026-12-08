import Foundation

/// Well-known Alfred UI component IDs shared between `workflow/ui.alfredui/ui.json`
/// and the Swift `AlfredUIRenderer`.
public enum AlfredUIComponentID {
    public static let sidebarList = "sidebarList"
    public static let sidebarFilter = "sidebarFilter"
    public static let chatTitle = "chatTitle"
    public static let statusLine = "statusLine"
    public static let transcript = "transcript"
    public static let composer = "composer"
    public static let sendButton = "sendButton"
    public static let stopButton = "stopButton"
    public static let extensionPromptLabel = "extensionPromptLabel"
    public static let extensionConfirmButton = "extensionConfirmButton"
    public static let extensionCancelButton = "extensionCancelButton"
}

/// Cell payload structure bound to `sidebarList` (`dataview`) items.
public struct SidebarCellItem: Codable, Equatable, Sendable {
    public let id: String
    public let glyph: String
    public let title: String
    public let subtitle: String
    public let status: String

    public init(summary: ChatSummary, now: Date = Date()) {
        self.id = summary.id
        self.glyph = summary.hasUnread && summary.status == .idle ? "◆" : summary.status.glyph
        self.title = summary.title
        let rel = RelativeTimeFormatter.compact(from: summary.updatedAt, to: now)
        let modelPart = summary.modelShort.isEmpty ? "" : "\(summary.modelShort) · "
        self.subtitle = "\(summary.cwdDisplay) · \(modelPart)\(rel)"
        self.status = summary.status.rawValue
    }
}

/// Adaptive polling interval helper to balance instant streaming feel with zero idle CPU.
public enum AdaptivePulse {
    public static let streamingInterval: Double = 0.15
    public static let backgroundInterval: Double = 0.50
    public static let idleInterval: Double = 1.50

    public static func interval(for snapshot: UISnapshot) -> Double {
        if snapshot.activeRunning {
            return streamingInterval
        }
        if snapshot.anyRunning {
            return backgroundInterval
        }
        return idleInterval
    }
}

/// Builds Alfred 6 UI JSON Action documents emitted to stdout by `alfred-pi ui` and `alfred-pi pulse`.
public enum AlfredUIActionBuilder {
    /// Builds a JSON action payload updating all changed UI components and pulse timing.
    public static func buildUpdatePayload(
        snapshot: UISnapshot,
        clearComposer: Bool = false,
        focusComposer: Bool = false,
        scrollToEnd: Bool = false,
        includePulse: Bool = true,
        now: Date = Date()
    ) -> [String: JSONValue] {
        var root: [String: JSONValue] = [:]

        // Persist revision & activeChatId into Alfred UI variables so subsequent pulses are revision-gated.
        root["variables"] = .object([
            "ui_rev": .string(String(snapshot.revision)),
            "active_chat_id": .string(snapshot.activeChatId ?? ""),
            "pending_ext_id": .string(snapshot.pendingExtensionUI?.request.id ?? "")
        ])

        if includePulse {
            root["pulse"] = .object([
                "interval": .double(AdaptivePulse.interval(for: snapshot))
            ])
        }

        // Fast no-op path for unchanged pulses
        if snapshot.unchanged && !clearComposer && !focusComposer {
            return root
        }

        var ids: [String: JSONValue] = [:]

        // Header title & status strip
        ids[AlfredUIComponentID.chatTitle] = .object([
            "text": .string(snapshot.activeChatTitle)
        ])

        var statusText = snapshot.statusLine
        if let warning = snapshot.contextWarning, !warning.isEmpty {
            statusText = statusText.isEmpty ? warning : "\(statusText)  ·  \(warning)"
        }
        if let toast = snapshot.toastMessage, !toast.isEmpty {
            statusText = statusText.isEmpty ? toast : "\(toast)  ·  \(statusText)"
        }
        ids[AlfredUIComponentID.statusLine] = .object([
            "text": .string(statusText)
        ])

        // Main chat transcript (`markdownarea`)
        let scrollMode = (scrollToEnd || snapshot.activeRunning) ? "end" : "auto"
        ids[AlfredUIComponentID.transcript] = .object([
            "text": .string(snapshot.transcriptMarkdown),
            "behaviour": .object([
                "mode": .string("replace"),
                "scroll": .string(scrollMode)
            ])
        ])

        // Sidebar chat list (`dataview`)
        let cellItems: [JSONValue] = snapshot.chats.map { summary in
            let cell = SidebarCellItem(summary: summary, now: now)
            return .object([
                "id": .string(cell.id),
                "glyph": .string(cell.glyph),
                "title": .string(cell.title),
                "subtitle": .string(cell.subtitle),
                "status": .string(cell.status)
            ])
        }
        ids[AlfredUIComponentID.sidebarList] = .object([
            "data": .array(cellItems)
        ])

        // Send / Steer & Stop button states
        let sendLabel: String
        if snapshot.pendingExtensionUI != nil {
            sendLabel = "Reply"
        } else if snapshot.activeRunning {
            sendLabel = "Steer"
        } else {
            sendLabel = "Send"
        }
        ids[AlfredUIComponentID.sendButton] = .object([
            "text": .string(sendLabel)
        ])
        ids[AlfredUIComponentID.stopButton] = .object([
            "enabled": .bool(snapshot.activeRunning)
        ])

        // Extension UI prompt bar (empty when idle)
        if let pending = snapshot.pendingExtensionUI {
            ids[AlfredUIComponentID.extensionPromptLabel] = .object([
                "text": .string(pending.promptDescription)
            ])
            ids[AlfredUIComponentID.extensionConfirmButton] = .object([
                "enabled": .bool(pending.request.method == "confirm")
            ])
            ids[AlfredUIComponentID.extensionCancelButton] = .object([
                "enabled": .bool(true)
            ])
        } else {
            ids[AlfredUIComponentID.extensionPromptLabel] = .object([
                "text": .string("")
            ])
            ids[AlfredUIComponentID.extensionConfirmButton] = .object([
                "enabled": .bool(false)
            ])
            ids[AlfredUIComponentID.extensionCancelButton] = .object([
                "enabled": .bool(false)
            ])
        }

        // Composer updates (ONLY on explicit action, never during background pulse)
        if clearComposer || focusComposer {
            var composerProps: [String: JSONValue] = [:]
            if clearComposer {
                composerProps["text"] = .string("")
            }
            if focusComposer {
                composerProps["focus"] = .bool(true)
            }
            ids[AlfredUIComponentID.composer] = .object(composerProps)
        }

        root["update"] = .object([
            "ids": .object(ids)
        ])
        return root
    }

    public static func buildErrorPayload(_ message: String) -> [String: JSONValue] {
        [
            "update": .object([
                "ids": .object([
                    AlfredUIComponentID.statusLine: .object([
                        "text": .string("Error: \(message)")
                    ])
                ])
            ])
        ]
    }

    public static func encodeJSON(_ payload: [String: JSONValue]) throws -> String {
        let data = try JSONEncoder().encode(JSONValue.object(payload))
        return String(decoding: data, as: UTF8.self)
    }
}

public enum RelativeTimeFormatter {
    public static func compact(from date: Date, to now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 45 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 30 { return "\(days)d" }
        let months = days / 30
        return "\(months)mo"
    }
}
