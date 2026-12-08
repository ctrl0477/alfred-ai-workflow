import Foundation

/// Renders a chat transcript into clean, minimalist Markdown optimized for Alfred 6's `markdownarea`.
public enum TranscriptRenderer {
    public static func render(
        entries: [TranscriptEntry],
        config: WorkflowConfig,
        extensionStatuses: [String: String] = [:],
        extensionWidgets: [String: [String]] = [:],
        pendingUI: PendingExtensionUI? = nil,
        welcomeHint: String? = nil
    ) -> String {
        if entries.isEmpty {
            return renderEmptyState(welcomeHint: welcomeHint)
        }

        var sections: [String] = []
        sections.reserveCapacity(entries.count + 2)

        for entry in entries {
            let block = renderEntry(entry, config: config)
            if !block.isEmpty {
                sections.append(block)
            }
        }

        // Extension widgets (e.g., plan status, progress panels)
        let activeWidgets = extensionWidgets
            .sorted { $0.key < $1.key }
            .filter { !$0.value.isEmpty }
        if !activeWidgets.isEmpty {
            let lines = activeWidgets.flatMap { key, rows in
                ["**\(key)**"] + rows.map { "> \($0)" }
            }
            sections.append(lines.joined(separator: "\n"))
        }

        // Extension status badges (subtle footer lines)
        let activeStatuses = extensionStatuses
            .sorted { $0.key < $1.key }
            .filter { !$0.value.isEmpty }
        if !activeStatuses.isEmpty {
            let line = activeStatuses.map { "`\($0.key): \($0.value)`" }.joined(separator: "  ")
            sections.append(line)
        }

        // Pending interactive extension UI prompt notice inside transcript as fallback clarity
        if let pendingUI {
            sections.append(renderPendingExtensionUI(pendingUI))
        }

        return sections.joined(separator: "\n\n---\n\n")
    }

    private static func renderEmptyState(welcomeHint: String?) -> String {
        var lines = [
            "### Pi",
            "",
            "Start typing below to chat with Pi."
        ]
        if let welcomeHint, !welcomeHint.isEmpty {
            lines.append("")
            lines.append("*\(welcomeHint)*")
        }
        lines.append("")
        lines.append("`/help` commands · `/model` switch model · `/thinking` reasoning · `!cmd` bash · `@path` image")
        return lines.joined(separator: "\n")
    }

    private static func renderEntry(_ entry: TranscriptEntry, config: WorkflowConfig) -> String {
        switch entry.kind {
        case .user:
            return "**You**\n\n\(entry.text)"

        case .assistant:
            var parts: [String] = ["**Pi**"]

            if !entry.thinking.isEmpty {
                if config.showThinking {
                    let quoted = quoteMarkdown(truncateTail(entry.thinking, maxChars: 2400))
                    parts.append("*Thinking*\n\(quoted)")
                } else {
                    let wordCount = entry.thinking.split(whereSeparator: \.isWhitespace).count
                    parts.append("*Thinking (\(wordCount) words — `/thinking show` to expand)*")
                }
            }

            if !entry.tools.isEmpty {
                let toolBlocks = entry.tools.map { renderTool($0, verbosity: config.showToolOutput) }
                parts.append(toolBlocks.joined(separator: "\n\n"))
            }

            let trimmedText = entry.text
            if !trimmedText.isEmpty {
                let suffix = entry.isStreaming ? " ▍" : ""
                parts.append("\(trimmedText)\(suffix)")
            } else if entry.isStreaming {
                if entry.tools.isEmpty && entry.thinking.isEmpty {
                    parts.append("*Thinking… ▍*")
                } else {
                    parts.append("▍")
                }
            }

            return parts.joined(separator: "\n\n")

        case .bash:
            return "**Bash**\n\n```sh\n\(entry.text)\n```"

        case .compaction:
            return "*⟳ Context compacted*\(entry.text.isEmpty ? "" : " — \(entry.text)")"

        case .system:
            return "*\(entry.text)*"

        case .error:
            return "**Error**\n\n> \(entry.text.replacingOccurrences(of: "\n", with: "\n> "))"
        }
    }

    private static func renderTool(_ tool: ToolExecutionRecord, verbosity: ToolOutputVerbosity) -> String {
        let icon: String
        if !tool.isFinished {
            icon = "⋯"
        } else if tool.isError {
            icon = "✕"
        } else {
            icon = "✓"
        }

        let summary = tool.argsSummary.isEmpty ? tool.toolName : "\(tool.toolName) \(tool.argsSummary)"
        let header = "`[\(icon) \(summary)]`"

        switch verbosity {
        case .minimal:
            return header
        case .compact:
            let preview = tool.outputPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preview.isEmpty else { return header }
            let clipped = clipLines(preview, maxLines: 6, maxChars: 500)
            return "\(header)\n```text\n\(clipped)\n```"
        case .full:
            let preview = tool.outputPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preview.isEmpty else { return header }
            let clipped = clipLines(preview, maxLines: 60, maxChars: 6000)
            return "\(header)\n```text\n\(clipped)\n```"
        }
    }

    private static func renderPendingExtensionUI(_ pending: PendingExtensionUI) -> String {
        let req = pending.request
        var lines = ["**Action Required** — \(req.title ?? req.method)"]
        if let message = req.message, !message.isEmpty {
            lines.append(message)
        }
        if let options = req.options, !options.isEmpty {
            for (idx, option) in options.enumerated() {
                lines.append("\(idx + 1). \(option)")
            }
            lines.append("")
            lines.append("*Reply with an option number/text or click Cancel in the prompt bar.*")
        } else if req.method == "confirm" {
            lines.append("*Type `yes` / `no` or use the Confirm / Cancel buttons below.*")
        } else {
            lines.append("*Enter your response below or click Cancel.*")
        }
        return lines.joined(separator: "\n")
    }

    private static func quoteMarkdown(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
    }

    private static func truncateTail(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let start = text.index(text.endIndex, offsetBy: -maxChars)
        return "…\n" + String(text[start...])
    }

    private static func clipLines(_ text: String, maxLines: Int, maxChars: Int) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var truncated = false
        if lines.count > maxLines {
            lines = Array(lines.prefix(maxLines))
            truncated = true
        }
        var joined = lines.joined(separator: "\n")
        if joined.count > maxChars {
            joined = String(joined.prefix(maxChars))
            truncated = true
        }
        return truncated ? joined + "\n…" : joined
    }
}
