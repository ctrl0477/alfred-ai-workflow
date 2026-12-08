import Foundation
import Testing
@testable import AlfredPiCore

@Suite("TranscriptRenderer")
struct TranscriptRendererTests {
    @Test("Renders empty state with minimalist welcome hint")
    func rendersEmptyState() {
        let md = TranscriptRenderer.render(
            entries: [],
            config: WorkflowConfig(),
            welcomeHint: "openrouter/deepseek · high"
        )
        #expect(md.contains("### Pi"))
        #expect(md.contains("openrouter/deepseek · high"))
        #expect(md.contains("/help"))
    }

    @Test("Respects showThinking toggle and streaming cursor")
    func respectsThinkingToggle() {
        let entries = [
            TranscriptEntry(kind: .user, text: "Explain actors"),
            TranscriptEntry(
                kind: .assistant,
                text: "Actors isolate mutable state.",
                thinking: "Checking Swift concurrency rules.",
                isStreaming: true
            )
        ]

        let expanded = TranscriptRenderer.render(entries: entries, config: WorkflowConfig(showThinking: true))
        #expect(expanded.contains("> Checking Swift concurrency rules."))
        #expect(expanded.contains("Actors isolate mutable state. ▍"))

        let collapsed = TranscriptRenderer.render(entries: entries, config: WorkflowConfig(showThinking: false))
        #expect(!collapsed.contains("> Checking Swift concurrency rules."))
        #expect(collapsed.contains("/thinking show"))
    }

    @Test("Renders tool execution across minimal, compact, and full verbosity")
    func rendersToolVerbosity() {
        let tool = ToolExecutionRecord(
            toolCallId: "t1",
            toolName: "bash",
            argsSummary: "ls -la",
            outputPreview: (1...10).map { "line \($0)" }.joined(separator: "\n"),
            isFinished: true,
            isError: false
        )
        let entries = [TranscriptEntry(kind: .assistant, text: "Done.", tools: [tool])]

        let minimal = TranscriptRenderer.render(entries: entries, config: WorkflowConfig(showToolOutput: .minimal))
        #expect(minimal.contains("`[✓ bash ls -la]`"))
        #expect(!minimal.contains("line 1"))

        let compact = TranscriptRenderer.render(entries: entries, config: WorkflowConfig(showToolOutput: .compact))
        #expect(compact.contains("line 1"))
        #expect(compact.contains("line 6"))
        #expect(!compact.contains("line 10"))
        #expect(compact.contains("…"))

        let full = TranscriptRenderer.render(entries: entries, config: WorkflowConfig(showToolOutput: .full))
        #expect(full.contains("line 10"))
    }
}
