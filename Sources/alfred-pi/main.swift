import Foundation
import Darwin
import AlfredPiCore
import AlfredPiDaemon

@main
struct AlfredPiCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let executablePath = resolveExecutablePath()

        guard let subcommand = args.first else {
            printUsage()
            exit(0)
        }

        let rest = Array(args.dropFirst())
        let (dataDir, filteredArgs) = extractOption("--data-dir", from: rest)
        let paths = RuntimePaths(
            supportDirectory: dataDir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        )

        switch subcommand {
        case "daemon":
            await runDaemon(paths: paths)

        case "pulse":
            runPulse(args: filteredArgs, paths: paths, executablePath: executablePath)

        case "ui":
            runUIAction(args: filteredArgs, paths: paths, executablePath: executablePath)

        case "ask":
            runAsk(args: filteredArgs, paths: paths, executablePath: executablePath)

        case "status":
            runStatus(paths: paths)

        case "stop":
            runStop(paths: paths)

        case "doctor":
            await runDoctor(paths: paths)

        case "--version", "-v", "version":
            print("alfred-pi 0.1.0")

        case "--help", "-h", "help":
            printUsage()

        default:
            fputs("Unknown subcommand: \(subcommand)\n", stderr)
            printUsage()
            exit(1)
        }
    }

    // MARK: - Daemon Mode

    private static func runDaemon(paths: RuntimePaths) async {
        // Ignore SIGPIPE so closed client sockets never terminate the daemon
        signal(SIGPIPE, SIG_IGN)
        // Detach from controlling terminal session if spawned by Alfred
        _ = setsid()

        let config = WorkflowConfig.fromEnvironment()
        let manager = SessionManager(paths: paths, initialConfig: config)
        let server = DaemonServer(paths: paths, sessionManager: manager)

        do {
            try await server.start()
        } catch {
            fputs("alfred-pi daemon failed to start: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        // Clean shutdown on SIGTERM / SIGINT
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sigQueue = DispatchQueue(label: "com.ctrl0477.alfred-pi.signals")
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)

        termSource.setEventHandler { Task { await server.stop() } }
        intSource.setEventHandler { Task { await server.stop() } }
        termSource.resume()
        intSource.resume()

        await server.waitUntilStopped()
        termSource.cancel()
        intSource.cancel()
    }

    // MARK: - Pulse Mode (Ultra-Fast Polling Bridge)

    private static func runPulse(args: [String], paths: RuntimePaths, executablePath: String) {
        let env = ProcessInfo.processInfo.environment
        let (chatArg, rem1) = extractOption("--chat", from: args)
        let (revArg, rem2) = extractOption("--rev", from: rem1)
        let (filterArg, _) = extractOption("--filter", from: rem2)

        let chatId = nonEmpty(chatArg) ?? nonEmpty(env["active_chat_id"])
        let revStr = nonEmpty(revArg) ?? nonEmpty(env["ui_rev"])
        let sinceRev = revStr.flatMap { UInt64($0) }
        let sinceSidebarRev = nonEmpty(env["ui_sidebar_rev"]).flatMap { UInt64($0) }
        let filter = nonEmpty(filterArg) ?? nonEmpty(env["sidebar_filter"])

        let request = IPCRequest(
            kind: .getSnapshot,
            config: WorkflowConfig.hasAlfredEnvironment(env) ? WorkflowConfig.fromEnvironment(env) : nil,
            chatId: chatId,
            sinceRevision: sinceRev,
            sinceSidebarRevision: sinceSidebarRev,
            filterQuery: filter
        )

        let client = IPCClient(paths: paths)
        do {
            let response = try client.sendEnsuringDaemon(request, executablePath: executablePath, timeoutSeconds: 8.0)
            if let snapshot = response.snapshot {
                let payload = AlfredUIActionBuilder.buildUpdatePayload(
                    snapshot: snapshot,
                    clearComposer: false,
                    focusComposer: false,
                    includePulse: true
                )
                printJSON(payload)
            } else if let err = response.error {
                printJSON(AlfredUIActionBuilder.buildErrorPayload(err))
            }
        } catch {
            printJSON(AlfredUIActionBuilder.buildErrorPayload(error.localizedDescription))
        }
    }

    // MARK: - UI Event Actions

    private static func runUIAction(args: [String], paths: RuntimePaths, executablePath: String) {
        guard let action = args.first else {
            printJSON(AlfredUIActionBuilder.buildErrorPayload("Missing UI action"))
            return
        }

        let env = ProcessInfo.processInfo.environment
        let rest = Array(args.dropFirst())
        let argText = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let activeChat = nonEmpty(env["active_chat_id"])
        let filter = nonEmpty(env["sidebar_filter"])
        let cfg = WorkflowConfig.hasAlfredEnvironment(env) ? WorkflowConfig.fromEnvironment(env) : nil
        let client = IPCClient(paths: paths)

        var clearComposer = false
        var focusComposer = false
        var scrollToEnd = false
        let request: IPCRequest

        switch action {
        case "init":
            focusComposer = true
            if let initialPrompt = nonEmpty(argText) {
                scrollToEnd = true
                request = IPCRequest(kind: .sendInput, config: cfg, chatId: activeChat, filterQuery: filter, text: initialPrompt)
            } else {
                request = IPCRequest(kind: .syncConfig, config: cfg, chatId: activeChat, filterQuery: filter)
            }

        case "send":
            let text = nonEmpty(argText) ?? nonEmpty(env["composer_text"]) ?? ""
            guard !text.isEmpty else { return }
            clearComposer = true
            focusComposer = true
            scrollToEnd = true
            request = IPCRequest(kind: .sendInput, config: cfg, chatId: activeChat, filterQuery: filter, text: text)

        case "stop", "abort":
            request = IPCRequest(kind: .abort, config: cfg, chatId: activeChat, filterQuery: filter)

        case "new":
            focusComposer = true
            let cwd = nonEmpty(argText)
            request = IPCRequest(kind: .createChat, config: cfg, filterQuery: filter, cwd: cwd)

        case "select":
            let target = nonEmpty(argText) ?? nonEmpty(env["selected_chat_id"]) ?? activeChat
            let sinceRev = nonEmpty(env["ui_rev"]).flatMap { UInt64($0) }
            let sinceSidebarRev = nonEmpty(env["ui_sidebar_rev"]).flatMap { UInt64($0) }
            scrollToEnd = true
            request = IPCRequest(
                kind: .selectChat,
                config: cfg,
                chatId: target,
                sinceRevision: sinceRev,
                sinceSidebarRevision: sinceSidebarRev,
                filterQuery: filter
            )

        case "filter":
            let query = nonEmpty(argText) ?? env["sidebar_filter"] ?? ""
            request = IPCRequest(kind: .getSnapshot, config: cfg, chatId: activeChat, sinceRevision: nil, filterQuery: query)

        case "delete":
            let target = nonEmpty(argText) ?? activeChat
            request = IPCRequest(kind: .deleteChat, config: cfg, chatId: target, filterQuery: filter)

        case "cycle-model":
            request = IPCRequest(kind: .cycleModel, config: cfg, chatId: activeChat, filterQuery: filter)

        case "cycle-thinking":
            request = IPCRequest(kind: .cycleThinking, config: cfg, chatId: activeChat, filterQuery: filter)

        case "compact":
            request = IPCRequest(kind: .compact, config: cfg, chatId: activeChat, filterQuery: filter, text: nonEmpty(argText))

        case "import":
            request = IPCRequest(kind: .importSessions, config: cfg, filterQuery: filter)

        case "ext-confirm":
            let extId = nonEmpty(env["pending_ext_id"])
            request = IPCRequest(
                kind: .respondExtensionUI,
                config: cfg,
                chatId: activeChat,
                filterQuery: filter,
                extensionRequestId: extId,
                extensionConfirmed: true,
                extensionCancelled: false
            )

        case "ext-cancel":
            let extId = nonEmpty(env["pending_ext_id"])
            request = IPCRequest(
                kind: .respondExtensionUI,
                config: cfg,
                chatId: activeChat,
                filterQuery: filter,
                extensionRequestId: extId,
                extensionCancelled: true
            )

        case "copy-last":
            let copyTarget = nonEmpty(argText) ?? activeChat
            do {
                let resp = try client.sendEnsuringDaemon(
                    IPCRequest(kind: .getLastAssistantText, chatId: copyTarget),
                    executablePath: executablePath,
                    timeoutSeconds: 8.0
                )
                let text = resp.textResult ?? ""
                if !text.isEmpty {
                    copyToPasteboard(text)
                }
                let snapResp = try client.sendEnsuringDaemon(
                    IPCRequest(kind: .getSnapshot, chatId: activeChat, sinceRevision: nil, filterQuery: filter),
                    executablePath: executablePath,
                    timeoutSeconds: 8.0
                )
                if let snapshot = snapResp.snapshot {
                    printJSON(AlfredUIActionBuilder.buildUpdatePayload(snapshot: snapshot))
                }
            } catch {
                printJSON(AlfredUIActionBuilder.buildErrorPayload(error.localizedDescription))
            }
            return

        default:
            printJSON(AlfredUIActionBuilder.buildErrorPayload("Unknown UI action '\(action)'"))
            return
        }

        do {
            let response = try client.sendEnsuringDaemon(request, executablePath: executablePath, timeoutSeconds: 35.0)
            if let snapshot = response.snapshot {
                let payload = AlfredUIActionBuilder.buildUpdatePayload(
                    snapshot: snapshot,
                    clearComposer: clearComposer,
                    focusComposer: focusComposer,
                    scrollToEnd: scrollToEnd,
                    includePulse: true
                )
                printJSON(payload)
            } else if let err = response.error {
                printJSON(AlfredUIActionBuilder.buildErrorPayload(err))
            }
        } catch {
            printJSON(AlfredUIActionBuilder.buildErrorPayload(error.localizedDescription))
        }
    }

    // MARK: - Quick Ask Entrypoint (Keyword / Universal Action)

    private static func runAsk(args: [String], paths: RuntimePaths, executablePath: String) {
        let env = ProcessInfo.processInfo.environment
        let prompt = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let cfg = WorkflowConfig.hasAlfredEnvironment(env) ? WorkflowConfig.fromEnvironment(env) : nil
        let client = IPCClient(paths: paths)

        do {
            if prompt.isEmpty {
                _ = try client.sendEnsuringDaemon(
                    IPCRequest(kind: .syncConfig, config: cfg),
                    executablePath: executablePath,
                    timeoutSeconds: 10.0
                )
            } else {
                _ = try client.sendEnsuringDaemon(
                    IPCRequest(kind: .sendInput, config: cfg, text: prompt),
                    executablePath: executablePath,
                    timeoutSeconds: 30.0
                )
            }
        } catch {
            fputs("alfred-pi ask error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // MARK: - Management & Diagnostics

    private static func runStatus(paths: RuntimePaths) {
        let client = IPCClient(paths: paths)
        do {
            let resp = try client.send(IPCRequest(kind: .daemonStatus), timeoutSeconds: 5.0)
            if let status = resp.status {
                print("Status:          running")
                print("PID:             \(status.pid)")
                print("Uptime:          \(Int(status.uptimeSeconds))s")
                print("Total chats:     \(status.totalChats)")
                print("Live workers:    \(status.liveWorkers)")
                print("Running workers: \(status.runningWorkers)")
                print("Socket:          \(status.socketPath)")
                print("Pi binary:       \(status.piBinaryPath)")
            } else {
                print("Status:          unknown (\(resp.error ?? "no details"))")
            }
        } catch {
            print("Status:          stopped")
            print("Socket:          \(paths.socketURL.path)")
        }
    }

    private static func runStop(paths: RuntimePaths) {
        let client = IPCClient(paths: paths)
        do {
            _ = try client.send(IPCRequest(kind: .shutdown), timeoutSeconds: 5.0)
            print("AlfredPi daemon stopped.")
        } catch {
            print("AlfredPi daemon is not running.")
        }
    }

    private static func runDoctor(paths: RuntimePaths) async {
        print("Alfred AI Workflow — Diagnostics")
        print("--------------------------------")

        let config = WorkflowConfig.fromEnvironment()
        let fm = FileManager.default

        // 1. Alfred 6 check
        let alfredExists = fm.fileExists(atPath: "/Applications/Alfred 6.app")
        print("[\(alfredExists ? "OK" : "WARN")] Alfred 6: \(alfredExists ? "/Applications/Alfred 6.app" : "not found in /Applications")")

        // 2. Pi binary check
        guard let resolved = PiBinaryResolver.resolve(config: config) else {
            print("[FAIL] Pi binary: not found (set pi_binary_path or add pi to PATH)")
            exit(1)
        }
        print("[OK]   Pi binary: \(resolved.binaryPath)")

        // 3. Pi RPC handshake check
        let worker = PiProcessWorker(
            options: PiWorkerLaunchOptions(
                binaryPath: resolved.binaryPath,
                environment: resolved.environment,
                cwd: config.resolvedDefaultCwd,
                extraArgs: ["--no-session"]
            ),
            onEvent: { _, _ in },
            onExtensionUI: { _ in },
            onExit: { _, _ in }
        )

        do {
            try await worker.start()
            let stateId = await worker.nextId()
            let stateResp = try await worker.send(PiRPCCommand.getState(id: stateId), timeoutSeconds: 15.0)
            let state = PiStateData.parse(from: stateResp.data)
            let modelStr = state?.model?.displayName ?? "(none)"
            let thinkingStr = state?.thinkingLevel.rawValue ?? "default"
            print("[OK]   Pi RPC get_state: model=\(modelStr), thinking=\(thinkingStr)")

            let cmdId = await worker.nextId()
            let cmdResp = try await worker.send(PiRPCCommand.getCommands(id: cmdId), timeoutSeconds: 10.0)
            let cmdCount = cmdResp.data?["commands"]?.arrayValue?.count ?? 0
            print("[OK]   Pi RPC get_commands: \(cmdCount) extension/skill command(s) discovered")
            await worker.stop()
        } catch {
            print("[FAIL] Pi RPC handshake failed: \(error.localizedDescription)")
            let stderrText = await worker.recentStderr()
            if !stderrText.isEmpty {
                print("       stderr: \(stderrText.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            await worker.stop()
            exit(1)
        }

        // 4. Native Pi sessions dir
        let sessionsExist = fm.fileExists(atPath: paths.piSessionsDirectory.path)
        print("[\(sessionsExist ? "OK" : "INFO")] Pi sessions dir: \(paths.piSessionsDirectory.path)\(sessionsExist ? "" : " (will be created on first chat)")")

        // 5. Daemon health
        let daemonUp = (try? IPCClient(paths: paths).send(IPCRequest(kind: .ping), timeoutSeconds: 1.0))?.ok == true
        print("[INFO] Daemon: \(daemonUp ? "running at \(paths.socketURL.path)" : "stopped (auto-starts on first workflow launch)")")
    }

    // MARK: - Helpers

    private static func resolveExecutablePath() -> String {
        let arg0 = CommandLine.arguments[0]
        if arg0.hasPrefix("/") {
            return URL(fileURLWithPath: arg0).standardizedFileURL.path
        }
        let cwd = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: cwd).appendingPathComponent(arg0).standardizedFileURL.path
    }

    private static func extractOption(_ flag: String, from args: [String]) -> (String?, [String]) {
        var value: String?
        var remaining: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == flag, i + 1 < args.count {
                value = args[i + 1]
                i += 2
            } else {
                remaining.append(args[i])
                i += 1
            }
        }
        return (value, remaining)
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func printJSON(_ payload: [String: JSONValue]) {
        if let json = try? AlfredUIActionBuilder.encodeJSON(payload) {
            print(json)
        }
    }

    private static func copyToPasteboard(_ text: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        proc.standardInput = pipe
        if (try? proc.run()) != nil {
            try? pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
            try? pipe.fileHandleForWriting.close()
            proc.waitUntilExit()
        }
    }

    private static func printUsage() {
        print("""
        alfred-pi — Persistent Pi Agent daemon & Alfred 6 UI bridge

        Usage:
          alfred-pi daemon [--data-dir <dir>]
          alfred-pi pulse [--chat <id>] [--rev <n>] [--filter <q>]
          alfred-pi ui <init|send|stop|new|select|filter|delete|cycle-model|cycle-thinking|compact|import|ext-confirm|ext-cancel|copy-last> [args...]
          alfred-pi ask [prompt...]
          alfred-pi status
          alfred-pi stop
          alfred-pi doctor
        """)
    }
}
