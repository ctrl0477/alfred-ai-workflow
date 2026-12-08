import Foundation
import Testing
@testable import AlfredPiCore
@testable import AlfredPiDaemon

/// Writes a self-contained mock `pi --mode rpc` script into a temp directory for deterministic testing.
private func createMockPiBinary(in dir: URL) throws -> URL {
    let scriptURL = dir.appendingPathComponent("mock-pi")
    let script = """
    #!/usr/bin/env python3
    import json, sys, time, os

    state = {
        "model": {"id": "mock-model-1", "name": "Mock Model", "provider": "mock", "reasoning": True, "contextWindow": 100000},
        "thinkingLevel": "medium",
        "isStreaming": False,
        "isCompacting": False,
        "sessionId": "mock-session-" + str(os.getpid()),
        "sessionFile": None,
        "autoCompactionEnabled": True,
        "messageCount": 0,
        "pendingMessageCount": 0
    }
    stats = {
        "tokens": {"input": 100, "output": 50, "total": 150},
        "cost": 0.0012,
        "contextUsage": {"tokens": 85000, "contextWindow": 100000, "percent": 85.0}
    }
    compactions = 0

    def emit(obj):
        sys.stdout.write(json.dumps(obj) + "\\n")
        sys.stdout.flush()

    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        cmd = json.loads(raw)
        cid = cmd.get("id")
        ctype = cmd.get("type")

        if ctype == "get_state":
            emit({"id": cid, "type": "response", "command": "get_state", "success": True, "data": state})
        elif ctype == "get_commands":
            emit({"id": cid, "type": "response", "command": "get_commands", "success": True, "data": {
                "commands": [{"name": "mcp", "description": "Manage MCP servers", "source": "extension"}]
            }})
        elif ctype == "get_available_models":
            emit({"id": cid, "type": "response", "command": "get_available_models", "success": True, "data": {
                "models": [
                    {"id": "mock-model-1", "provider": "mock", "name": "Mock 1"},
                    {"id": "mock-model-2", "provider": "mock", "name": "Mock 2"}
                ]
            }})
        elif ctype == "set_model":
            state["model"]["id"] = cmd.get("modelId", "mock-model-2")
            state["model"]["provider"] = cmd.get("provider", "mock")
            emit({"id": cid, "type": "response", "command": "set_model", "success": True, "data": state["model"]})
        elif ctype == "set_thinking_level":
            state["thinkingLevel"] = cmd.get("level", "high")
            emit({"id": cid, "type": "response", "command": "set_thinking_level", "success": True})
        elif ctype == "set_auto_compaction":
            state["autoCompactionEnabled"] = bool(cmd.get("enabled", True))
            emit({"id": cid, "type": "response", "command": "set_auto_compaction", "success": True})
        elif ctype == "get_session_stats":
            emit({"id": cid, "type": "response", "command": "get_session_stats", "success": True, "data": stats})
        elif ctype == "compact":
            compactions += 1
            stats["contextUsage"]["percent"] = 20.0
            stats["contextUsage"]["tokens"] = 20000
            emit({"id": cid, "type": "response", "command": "compact", "success": True, "data": {"summary": f"Compacted #{compactions}"}})
        elif ctype == "bash":
            emit({"id": cid, "type": "response", "command": "bash", "success": True, "data": {"output": "hello-from-bash\\n", "exitCode": 0}})
        elif ctype == "prompt":
            msg = cmd.get("message", "")
            emit({"id": cid, "type": "response", "command": "prompt", "success": True})
            emit({"type": "agent_start"})
            emit({"type": "message_start", "message": {"role": "assistant"}})
            emit({"type": "message_update", "assistantMessageEvent": {"type": "thinking_delta", "delta": "Analyzing..."}})
            emit({"type": "tool_execution_start", "toolCallId": "tc1", "toolName": "read", "args": {"path": "README.md"}})
            emit({"type": "tool_execution_end", "toolCallId": "tc1", "toolName": "read", "result": {"content": [{"type": "text", "text": "README content"}]}, "isError": False})
            if "ask-confirm" in msg:
                emit({"type": "extension_ui_request", "id": "ext-1", "method": "confirm", "title": "Proceed?", "message": "Confirm action"})
                # Wait for extension_ui_response on stdin
                reply_raw = sys.stdin.readline().strip()
                reply = json.loads(reply_raw) if reply_raw else {}
                confirmed = reply.get("confirmed", False)
                emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": f"Confirmed={confirmed}"}})
            else:
                if "slow" in msg:
                    time.sleep(0.15)
                emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": f"Echo: {msg}"}})
            emit({"type": "message_end", "message": {"role": "assistant", "content": []}})
            emit({"type": "agent_end", "messages": []})
        elif ctype == "abort":
            emit({"id": cid, "type": "response", "command": "abort", "success": True})
        else:
            emit({"id": cid, "type": "response", "command": ctype, "success": True, "data": {}})
    """
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}

@Suite("Daemon, SessionManager & Mock Pi RPC")
struct DaemonAndSessionTests {
    @Test("Streams concurrent chats, enforces context limit compaction, and handles extension UI")
    func fullMultiChatAndExtensionUIFlow() async throws {
        let tmpRoot = URL(fileURLWithPath: "/tmp/alfred-pi-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let sessionsDir = tmpRoot.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let mockPi = try createMockPiBinary(in: tmpRoot)
        let paths = RuntimePaths(supportDirectory: tmpRoot, piSessionsDirectory: sessionsDir)
        let config = WorkflowConfig(
            piBinaryPath: mockPi.path,
            autoCompaction: true,
            contextLimitPercent: 80,
            contextLimitAction: .compact,
            defaultCwd: tmpRoot.path,
            maxBackgroundSessions: 4,
            showThinking: true,
            showToolOutput: .compact
        )

        let manager = SessionManager(paths: paths, initialConfig: config)
        await manager.bootstrap()

        // 1. Send prompt in Chat A — streams thinking, tool, text, AND triggers context limit auto-compaction (85% >= 80%)
        let sendA = await manager.handle(IPCRequest(kind: .sendInput, text: "Hello A"))
        #expect(sendA.ok)
        let chatAId = try #require(sendA.snapshot?.activeChatId)

        // Create Chat B while A runs / finishes and send a prompt in B
        let createB = await manager.handle(IPCRequest(kind: .createChat))
        let chatBId = try #require(createB.snapshot?.activeChatId)
        #expect(chatBId != chatAId)

        let sendB = await manager.handle(IPCRequest(kind: .sendInput, chatId: chatBId, text: "Hello B"))
        #expect(sendB.ok)

        // Allow async streaming + post-turn context compaction to complete
        try await Task.sleep(nanoseconds: 450_000_000)

        let snapA = await manager.handle(IPCRequest(kind: .selectChat, chatId: chatAId))
        let mdA = snapA.snapshot?.transcriptMarkdown ?? ""
        #expect(mdA.contains("Echo: Hello A"))
        #expect(mdA.contains("Analyzing..."))
        #expect(mdA.contains("[✓ read README.md]"))
        #expect(mdA.contains("Context compacted"))

        let snapB = await manager.handle(IPCRequest(kind: .selectChat, chatId: chatBId))
        #expect(snapB.snapshot?.transcriptMarkdown.contains("Echo: Hello B") == true)

        // 2. Test interactive extension_ui_request -> respondExtensionUI
        _ = await manager.handle(IPCRequest(kind: .sendInput, chatId: chatBId, text: "please ask-confirm"))
        try await Task.sleep(nanoseconds: 250_000_000)

        let waitingSnap = await manager.handle(IPCRequest(kind: .getSnapshot, chatId: chatBId))
        #expect(waitingSnap.snapshot?.activeChatStatus == .waitingUI)
        #expect(waitingSnap.snapshot?.pendingExtensionUI?.request.id == "ext-1")

        _ = await manager.handle(IPCRequest(
            kind: .respondExtensionUI,
            chatId: chatBId,
            extensionRequestId: "ext-1",
            extensionConfirmed: true,
            extensionCancelled: false
        ))
        try await Task.sleep(nanoseconds: 250_000_000)

        let afterConfirm = await manager.handle(IPCRequest(kind: .getSnapshot, chatId: chatBId))
        #expect(afterConfirm.snapshot?.transcriptMarkdown.contains("Confirmed=True") == true)

        // 3. Test !bash execution
        _ = await manager.handle(IPCRequest(kind: .sendInput, chatId: chatBId, text: "!echo hi"))
        let afterBash = await manager.handle(IPCRequest(kind: .getSnapshot, chatId: chatBId))
        #expect(afterBash.snapshot?.transcriptMarkdown.contains("hello-from-bash") == true)

        await manager.shutdownAllWorkers()
    }

    @Test("Unix domain socket DaemonServer + IPCClient round-trip & revision gating")
    func daemonUnixSocketRoundTrip() async throws {
        // Keep socket path short (<104 bytes macOS sun_path limit)
        let tmpRoot = URL(fileURLWithPath: "/tmp/api-sock-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let sessionsDir = tmpRoot.appendingPathComponent("s", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let paths = RuntimePaths(supportDirectory: tmpRoot, piSessionsDirectory: sessionsDir)
        let manager = SessionManager(paths: paths, initialConfig: WorkflowConfig(defaultCwd: tmpRoot.path))
        let server = DaemonServer(paths: paths, sessionManager: manager)
        try await server.start()

        let client = IPCClient(paths: paths)
        let ping = try client.send(IPCRequest(kind: .ping))
        #expect(ping.ok)

        let snap1 = try client.send(IPCRequest(kind: .getSnapshot))
        #expect(snap1.ok)
        let rev1 = try #require(snap1.snapshot?.revision)
        #expect(snap1.snapshot?.unchanged == false)

        // Revision-gated pulse returns unchanged=true
        let snap2 = try client.send(IPCRequest(kind: .getSnapshot, sinceRevision: rev1))
        #expect(snap2.ok)
        #expect(snap2.snapshot?.unchanged == true)

        // Status reports live daemon
        let status = try client.send(IPCRequest(kind: .daemonStatus))
        #expect(status.ok)
        #expect(status.status?.totalChats == 1)

        // Shutdown cleans up socket
        let stopResp = try client.send(IPCRequest(kind: .shutdown))
        #expect(stopResp.ok)
        await server.waitUntilStopped()
        #expect(!FileManager.default.fileExists(atPath: paths.socketURL.path))
    }
}
