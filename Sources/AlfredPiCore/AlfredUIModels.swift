import Foundation

/// Well-known Alfred UI component IDs shared between `workflow/ui.alfredui/ui.json`
/// and the Swift `AlfredUIActionBuilder`.
public enum AlfredUIComponentID {
    public static let sidebarList = "sidebarList"
    public static let sidebarFilter = "sidebarFilter"
    public static let chatTitle = "chatTitle"
    public static let statusLine = "statusLine"
    public static let transcript = "transcript"
    public static let composer = "composer"
    public static let sendButton = "sendButton"
    public static let stopButton = "stopButton"
    public static let extensionPromptBar = "extensionPromptBar"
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

    /// Converts to Alfred 6 `dataview` `data.src` item format (`uid` + dot-notation component bindings).
    public var alfredDataItem: JSONValue {
        .object([
            "uid": .string(id),
            "glyphLabel.text": .string(glyph),
            "titleLabel.text": .string(title),
            "subtitleLabel.text": .string(subtitle)
        ])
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

        // Persist revision, sidebarRevision & activeChatId into Alfred UI variables
        // so subsequent pulses are revision-gated and never re-send unchanged dataview rows.
        root["variables"] = .object([
            "ui_rev": .string(String(snapshot.revision)),
            "ui_sidebar_rev": .string(String(snapshot.sidebarRevision)),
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

        // Sidebar chat list (`dataview` expects `{ "data": { "src": [ ... ] } }`).
        // Only emit when sidebar items actually changed so selection never flickers or triggers feedback loops.
        if !snapshot.sidebarUnchanged {
            let cellItems: [JSONValue] = snapshot.chats.map { summary in
                SidebarCellItem(summary: summary, now: now).alfredDataItem
            }
            ids[AlfredUIComponentID.sidebarList] = .object([
                "data": .object([
                    "src": .array(cellItems)
                ])
            ])
        }

        // Send / Steer / Reply button icon & tooltip; Stop button visible only while running
        let sendSymbol: String
        let sendTooltip: String
        if snapshot.pendingExtensionUI != nil {
            sendSymbol = "checkmark.circle.fill"
            sendTooltip = "Send Reply (↩)"
        } else if snapshot.activeRunning {
            sendSymbol = "arrow.turn.right.up"
            sendTooltip = "Steer Pi (↩) · >> for follow-up"
        } else {
            sendSymbol = "arrow.up.circle.fill"
            sendTooltip = "Send (↩)"
        }
        ids[AlfredUIComponentID.sendButton] = .object([
            "image": .object([
                "type": .string("symbol"),
                "src": .string(sendSymbol)
            ]),
            "tooltip": .string(sendTooltip)
        ])
        ids[AlfredUIComponentID.stopButton] = .object([
            "hidden": .bool(!snapshot.activeRunning)
        ])

        // Extension UI prompt bar (completely hidden when idle)
        if let pending = snapshot.pendingExtensionUI {
            ids[AlfredUIComponentID.extensionPromptBar] = .object([
                "hidden": .bool(false)
            ])
            ids[AlfredUIComponentID.extensionPromptLabel] = .object([
                "text": .string(pending.promptDescription)
            ])
            ids[AlfredUIComponentID.extensionConfirmButton] = .object([
                "hidden": .bool(pending.request.method != "confirm")
            ])
        } else {
            ids[AlfredUIComponentID.extensionPromptBar] = .object([
                "hidden": .bool(true)
            ])
            ids[AlfredUIComponentID.extensionPromptLabel] = .object([
                "text": .string("")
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
            "relayout": .bool(true),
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
