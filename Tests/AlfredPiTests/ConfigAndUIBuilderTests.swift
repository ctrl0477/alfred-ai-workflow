import Foundation
import Testing
@testable import AlfredPiCore

@Suite("Config & AlfredUIActionBuilder")
struct ConfigAndUIBuilderTests {
    @Test("Parses WorkflowConfig from Alfred environment variables")
    func parsesAlfredEnv() {
        let env: [String: String] = [
            "pi_binary_path": "/Users/test/.local/bin/pi",
            "default_provider": "anthropic",
            "default_model": "claude-sonnet-4-5",
            "default_thinking_level": "high",
            "auto_compaction": "false",
            "context_limit_percent": "75",
            "context_limit_action": "warn",
            "default_cwd": "/tmp",
            "max_background_sessions": "8",
            "show_thinking": "0",
            "show_tool_output": "minimal",
            "extra_pi_args": "--no-mcp --tools \"read,bash\""
        ]

        let cfg = WorkflowConfig.fromEnvironment(env)
        #expect(cfg.piBinaryPath == "/Users/test/.local/bin/pi")
        #expect(cfg.defaultProvider == "anthropic")
        #expect(cfg.defaultModel == "claude-sonnet-4-5")
        #expect(cfg.defaultThinkingLevel == .high)
        #expect(cfg.autoCompaction == false)
        #expect(cfg.contextLimitPercent == 75)
        #expect(cfg.contextLimitAction == .warn)
        #expect(cfg.maxBackgroundSessions == 8)
        #expect(cfg.showThinking == false)
        #expect(cfg.showToolOutput == .minimal)
        #expect(cfg.parsedExtraPiArgs == ["--no-mcp", "--tools", "read,bash"])
    }

    @Test("Builds revision-gated no-op payload when unchanged")
    func buildsNoOpWhenUnchanged() {
        let snap = UISnapshot(revision: 42, unchanged: true, activeChatId: "c1", anyRunning: false, activeRunning: false)
        let payload = AlfredUIActionBuilder.buildUpdatePayload(snapshot: snap)

        #expect(payload["update"] == nil)
        #expect(payload["pulse"]?["interval"]?.doubleValue == AdaptivePulse.idleInterval)
        #expect(payload["variables"]?["ui_rev"]?.stringValue == "42")
    }

    @Test("Adapts pulse interval based on active/background streaming state")
    func adaptsPulseInterval() {
        let streaming = UISnapshot(revision: 1, anyRunning: true, activeRunning: true)
        #expect(AdaptivePulse.interval(for: streaming) == AdaptivePulse.streamingInterval)

        let background = UISnapshot(revision: 2, anyRunning: true, activeRunning: false)
        #expect(AdaptivePulse.interval(for: background) == AdaptivePulse.backgroundInterval)

        let idle = UISnapshot(revision: 3, anyRunning: false, activeRunning: false)
        #expect(AdaptivePulse.interval(for: idle) == AdaptivePulse.idleInterval)
    }

    @Test("Never clears composer during background pulse updates and emits Alfred 6 dataview format")
    func doesNotClobberComposerDuringPulse() {
        let chat = ChatSummary(
            id: "c1",
            title: "Chat 1",
            cwdDisplay: "~/code",
            status: .running,
            hasUnread: false,
            modelShort: "sonnet",
            updatedAt: Date(),
            isSelected: true
        )
        let snap = UISnapshot(
            revision: 5,
            unchanged: false,
            activeChatId: "c1",
            activeChatTitle: "Chat 1",
            activeChatStatus: .running,
            transcriptMarkdown: "Streaming…",
            chats: [chat],
            anyRunning: true,
            activeRunning: true
        )
        let payload = AlfredUIActionBuilder.buildUpdatePayload(snapshot: snap, clearComposer: false)
        let ids = payload["update"]?["ids"]?.objectValue
        #expect(ids?[AlfredUIComponentID.composer] == nil)
        #expect(ids?[AlfredUIComponentID.sendButton]?["image"]?["src"]?.stringValue == "arrow.turn.right.up")
        #expect(ids?[AlfredUIComponentID.stopButton]?["hidden"]?.boolValue == false)
        #expect(ids?[AlfredUIComponentID.extensionPromptBar]?["hidden"]?.boolValue == true)
        let src = ids?[AlfredUIComponentID.sidebarList]?["data"]?["src"]?.arrayValue
        #expect(src?.count == 1)
        #expect(src?[0]["uid"]?.stringValue == "c1")
        #expect(src?[0]["titleLabel.text"]?.stringValue == "Chat 1")
    }
}
