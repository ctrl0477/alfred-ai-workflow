import Foundation
import AlfredPiCore

/// Persisted registry stored at `~/Library/Application Support/AlfredPi/metadata.json`.
private struct RegistryFile: Codable, Sendable {
    var version: Int = 1
    var activeChatId: String?
    var config: WorkflowConfig
    var chats: [ChatMetadata]
}

/// Live in-memory representation of a chat session.
private struct ChatState {
    var metadata: ChatMetadata
    var status: ChatStatus = .idle
    var hasUnread: Bool = false
    var entries: [TranscriptEntry] = []
    var transcriptLoaded: Bool = false
    var stats: SessionStatsSnapshot = SessionStatsSnapshot()
    var availableModels: [PiModelInfo] = []
    var availableCommands: [PiSlashCommandInfo] = []
    var extensionStatuses: [String: String] = [:]
    var extensionWidgets: [String: [String]] = [:]
    var pendingExtensionUI: PendingExtensionUI?
    var contextWarning: String?
    var lastTouchedAt: Date = Date()
    var worker: PiProcessWorker?
    var isCompacting: Bool = false
    var autoCompactionEnabled: Bool = true
}

/// Actor managing multiple concurrent background Pi RPC sessions, native `~/.pi/agent/sessions/`
/// discovery, LRU idle worker eviction, slash command routing, and UI snapshot generation.
public actor SessionManager {
    private let paths: RuntimePaths
    private let startedAt = Date()

    private var config: WorkflowConfig
    private var chats: [String: ChatState] = [:]
    private var activeChatId: String?
    private var revision: UInt64 = 1
    private var sidebarRevision: UInt64 = 1
    private var toastMessage: String?
    private var toastExpiry: Date?
    private var cachedPiBinary: String?

    public init(paths: RuntimePaths = RuntimePaths(), initialConfig: WorkflowConfig = WorkflowConfig()) {
        self.paths = paths
        self.config = initialConfig
    }

    /// Loads persisted metadata and ensures at least one chat exists.
    public func bootstrap() {
        try? paths.ensureSupportDirectoryExists()
        loadRegistry()

        if chats.isEmpty {
            let discovered = discoverNativePiSessions(limit: 12)
            for meta in discovered {
                chats[meta.id] = ChatState(metadata: meta)
            }
        }

        if chats.isEmpty {
            let first = ChatMetadata(
                title: "New Chat",
                cwd: config.resolvedDefaultCwd,
                modelLabel: defaultModelLabel(),
                thinkingLevel: config.defaultThinkingLevel
            )
            chats[first.id] = ChatState(metadata: first, transcriptLoaded: true)
            activeChatId = first.id
            saveRegistry()
        } else if activeChatId == nil || chats[activeChatId!] == nil {
            activeChatId = sortedChats().first?.metadata.id
        }

        if let id = activeChatId {
            hydrateTranscriptFromDiskIfNeeded(chatId: id)
        }
        bumpRevision()
    }

    // MARK: - IPC Command Entry Points

    public func handle(_ request: IPCRequest) async -> IPCResponse {
        if let incomingConfig = request.config {
            await applyConfigUpdate(incomingConfig)
        }

        switch request.kind {
        case .ping:
            return IPCResponse(ok: true)

        case .syncConfig:
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .getSnapshot:
            if let chatId = request.chatId, !chatId.isEmpty, chats[chatId] != nil, chatId != activeChatId {
                selectChatInternal(chatId)
            }
            return IPCResponse(
                ok: true,
                snapshot: buildSnapshot(
                    sinceRevision: request.sinceRevision,
                    sinceSidebarRevision: request.sinceSidebarRevision,
                    filterQuery: request.filterQuery
                )
            )

        case .createChat:
            let cwd = resolveDirectory(request.cwd ?? config.resolvedDefaultCwd)
            let created = createChatInternal(cwd: cwd)
            return IPCResponse(
                ok: true,
                snapshot: buildSnapshot(sinceRevision: nil, sinceSidebarRevision: nil, filterQuery: request.filterQuery, forceActiveId: created.id)
            )

        case .selectChat:
            guard let target = request.chatId, chats[target] != nil else {
                return IPCResponse.failure("Chat not found.")
            }
            let changed = selectChatInternal(target)
            if !changed, let sinceRev = request.sinceRevision, sinceRev == revision {
                return IPCResponse(
                    ok: true,
                    snapshot: buildSnapshot(
                        sinceRevision: sinceRev,
                        sinceSidebarRevision: request.sinceSidebarRevision,
                        filterQuery: request.filterQuery
                    )
                )
            }
            return IPCResponse(
                ok: true,
                snapshot: buildSnapshot(
                    sinceRevision: nil,
                    sinceSidebarRevision: request.sinceSidebarRevision,
                    filterQuery: request.filterQuery
                )
            )

        case .deleteChat:
            let target = request.chatId ?? activeChatId
            if let target {
                await deleteChatInternal(target)
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .renameChat:
            guard let target = request.chatId ?? activeChatId,
                  let newTitle = request.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !newTitle.isEmpty else {
                return IPCResponse.failure("Title cannot be empty.")
            }
            await renameChatInternal(chatId: target, title: newTitle)
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .sendInput:
            guard let raw = request.text else {
                return IPCResponse.failure("Missing input text.")
            }
            let target = ensureActiveChat(preferredId: request.chatId)
            await handleComposerInput(chatId: target, rawInput: raw)
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .abort:
            if let target = request.chatId ?? activeChatId {
                await abortChat(chatId: target)
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .respondExtensionUI:
            if let target = request.chatId ?? activeChatId {
                await respondToExtensionUI(
                    chatId: target,
                    requestId: request.extensionRequestId,
                    value: request.text,
                    confirmed: request.extensionConfirmed,
                    cancelled: request.extensionCancelled ?? false
                )
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .cycleModel:
            if let target = request.chatId ?? activeChatId {
                await cycleModel(chatId: target)
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .cycleThinking:
            if let target = request.chatId ?? activeChatId {
                await cycleThinking(chatId: target)
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .compact:
            if let target = request.chatId ?? activeChatId {
                await compactChat(chatId: target, instructions: request.text)
            }
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .importSessions:
            let count = importNativeSessionsInternal()
            setToast(count > 0 ? "Imported \(count) Pi session\(count == 1 ? "" : "s")" : "Sessions up to date")
            return IPCResponse(ok: true, snapshot: buildSnapshot(sinceRevision: nil, filterQuery: request.filterQuery))

        case .getLastAssistantText:
            let text = lastAssistantText(chatId: request.chatId ?? activeChatId)
            return IPCResponse(ok: true, textResult: text)

        case .daemonStatus:
            return IPCResponse(ok: true, status: buildStatusInfo())

        case .shutdown:
            await shutdownAllWorkers()
            return IPCResponse(ok: true)
        }
    }

    public func shutdownAllWorkers() async {
        for (id, state) in chats {
            if let worker = state.worker {
                await worker.stop()
                chats[id]?.worker = nil
            }
        }
        saveRegistry()
    }

    // MARK: - Composer Routing & Pi RPC Dispatch

    private func handleComposerInput(chatId: String, rawInput: String) async {
        // If an extension UI prompt is waiting, route plain replies directly to it
        if let pending = chats[chatId]?.pendingExtensionUI {
            let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "/cancel" || trimmed.lowercased() == "cancel" {
                await respondToExtensionUI(chatId: chatId, requestId: pending.request.id, value: nil, confirmed: nil, cancelled: true)
                return
            }
            if pending.request.method == "confirm" {
                let lower = trimmed.lowercased()
                let yes = ["y", "yes", "ok", "confirm", "true", "1"].contains(lower)
                await respondToExtensionUI(chatId: chatId, requestId: pending.request.id, value: nil, confirmed: yes, cancelled: false)
                return
            }
            if pending.request.method == "select", let options = pending.request.options, !options.isEmpty {
                var chosen = trimmed
                if let idx = Int(trimmed), idx >= 1 && idx <= options.count {
                    chosen = options[idx - 1]
                }
                await respondToExtensionUI(chatId: chatId, requestId: pending.request.id, value: chosen, confirmed: nil, cancelled: false)
                return
            }
            await respondToExtensionUI(chatId: chatId, requestId: pending.request.id, value: trimmed, confirmed: nil, cancelled: false)
            return
        }

        let cwd = chats[chatId]?.metadata.cwd ?? config.resolvedDefaultCwd
        let action = SlashCommandRouter.parse(rawInput, cwd: cwd)

        switch action {
        case .error(let msg):
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: msg))

        case .newChat(let targetCwd):
            let dir = resolveDirectory(targetCwd ?? config.resolvedDefaultCwd)
            _ = createChatInternal(cwd: dir)

        case .changeDirectory(let path):
            let resolved = resolveDirectory(path, relativeTo: cwd)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
                appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Directory not found: \(resolved)"))
                return
            }
            if let existingWorker = chats[chatId]?.worker {
                await existingWorker.stop()
                chats[chatId]?.worker = nil
            }
            chats[chatId]?.metadata.cwd = resolved
            chats[chatId]?.metadata.updatedAt = Date()
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: "Working directory set to `\(abbreviatePath(resolved))`"))
            saveRegistry()

        case .renameChat(let title):
            await renameChatInternal(chatId: chatId, title: title)

        case .deleteChat:
            await deleteChatInternal(chatId)

        case .thinking(let arg):
            await handleThinkingCommand(chatId: chatId, arg: arg)

        case .toolVerbosity(let arg):
            handleToolsCommand(chatId: chatId, arg: arg)

        case .model(let query):
            await handleModelCommand(chatId: chatId, query: query)

        case .compact(let instructions):
            await compactChat(chatId: chatId, instructions: instructions)

        case .fork(let arg):
            await handleForkCommand(chatId: chatId, arg: arg)

        case .exportHTML(let path):
            await handleExportCommand(chatId: chatId, outputPath: path)

        case .stats:
            await handleStatsCommand(chatId: chatId)

        case .sessions:
            let count = importNativeSessionsInternal()
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .system,
                text: count > 0
                    ? "Imported \(count) native Pi session\(count == 1 ? "" : "s") from `~/.pi/agent/sessions`."
                    : "All native Pi sessions in `~/.pi/agent/sessions` are already listed."
            ))

        case .help:
            let commands = await fetchAvailableCommandsIfNeeded(chatId: chatId)
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .system,
                text: SlashCommandRouter.helpMarkdown(piCommands: commands)
            ))

        case .bash(let command):
            await executeBash(chatId: chatId, command: command)

        case .followUp(let message, let images):
            await sendPromptOrSteer(chatId: chatId, message: message, images: images, forceFollowUp: true)

        case .prompt(let message, let images):
            await sendPromptOrSteer(chatId: chatId, message: message, images: images, forceFollowUp: false)
        }
    }

    private func sendPromptOrSteer(
        chatId: String,
        message: String,
        images: [PiImageAttachment],
        forceFollowUp: Bool
    ) async {
        let isCurrentlyRunning = chats[chatId]?.status == .running
        let displayMessage = images.isEmpty ? message : "\(message)\n\n*[\(images.count) image\(images.count == 1 ? "" : "s") attached]*"
        appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .user, text: displayMessage))
        autoTitleIfNeeded(chatId: chatId, firstMessage: message)

        do {
            let worker = try await ensureWorker(chatId: chatId)
            let reqId = await worker.nextId()

            if isCurrentlyRunning {
                let cmd = forceFollowUp
                    ? PiRPCCommand.followUp(id: reqId, message: message, images: images)
                    : PiRPCCommand.steer(id: reqId, message: message, images: images)
                _ = try await worker.send(cmd, timeoutSeconds: 30)
                setToast(forceFollowUp ? "Follow-up queued" : "Steering sent")
            } else {
                chats[chatId]?.status = .running
                chats[chatId]?.contextWarning = nil
                chats[chatId]?.lastTouchedAt = Date()
                bumpRevision()

                let cmd = PiRPCCommand.prompt(id: reqId, message: message, images: images)
                _ = try await worker.send(cmd, timeoutSeconds: 30)
            }
        } catch {
            chats[chatId]?.status = .error
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: error.localizedDescription))
        }
    }

    private func executeBash(chatId: String, command: String) async {
        appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .user, text: "`!\(command)`"))
        do {
            let worker = try await ensureWorker(chatId: chatId)
            chats[chatId]?.status = .running
            bumpRevision()

            let reqId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.bash(id: reqId, command: command), timeoutSeconds: 120)
            let output = resp.data?["output"]?.stringValue ?? ""
            let exitCode = resp.data?["exitCode"]?.intValue ?? 0
            let header = "$ \(command)\n"
            let footer = exitCode == 0 ? "" : "\n[exit \(exitCode)]"
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .bash, text: header + output + footer))
            chats[chatId]?.status = .idle
            bumpRevision()
        } catch {
            chats[chatId]?.status = .error
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: error.localizedDescription))
        }
    }

    private func abortChat(chatId: String) async {
        guard let worker = chats[chatId]?.worker else { return }
        do {
            let reqId = await worker.nextId()
            _ = try await worker.send(PiRPCCommand.abort(id: reqId), timeoutSeconds: 10)
            setToast("Aborted")
        } catch {
            setToast("Abort failed: \(error.localizedDescription)")
        }
    }

    private func respondToExtensionUI(
        chatId: String,
        requestId: String?,
        value: String?,
        confirmed: Bool?,
        cancelled: Bool
    ) async {
        guard let pending = chats[chatId]?.pendingExtensionUI else { return }
        let id = requestId ?? pending.request.id
        chats[chatId]?.pendingExtensionUI = nil
        if chats[chatId]?.status == .waitingUI {
            chats[chatId]?.status = .running
        }
        bumpRevision()

        guard let worker = chats[chatId]?.worker else { return }
        let cmd = PiRPCCommand.extensionUIResponse(
            requestId: id,
            value: cancelled ? nil : value,
            confirmed: cancelled ? nil : confirmed,
            cancelled: cancelled ? true : nil
        )
        do {
            try await worker.sendOneWay(cmd)
        } catch {
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Failed to send extension UI response: \(error.localizedDescription)"))
        }
    }

    // MARK: - Model, Thinking, Compaction & Session Commands

    private func handleModelCommand(chatId: String, query: String?) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let listId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.getAvailableModels(id: listId), timeoutSeconds: 20)
            let models = parseModels(from: resp.data)
            chats[chatId]?.availableModels = models

            guard let query, !query.isEmpty else {
                let current = chats[chatId]?.metadata.modelLabel ?? ""
                let rows = models.prefix(25).map { m -> String in
                    let marker = (m.displayName == current || m.id == current) ? " **(current)**" : ""
                    return "- `\(m.displayName)`\(marker)"
                }
                let more = models.count > 25 ? "\n\n*…and \(models.count - 25) more. Use `/model <filter>` to switch.*" : ""
                appendEntry(chatId: chatId, entry: TranscriptEntry(
                    kind: .system,
                    text: "**Available Models**\n\n" + rows.joined(separator: "\n") + more
                ))
                return
            }

            let needle = query.lowercased()
            let match = models.first { $0.displayName.lowercased() == needle || $0.id.lowercased() == needle }
                ?? models.first { $0.displayName.lowercased().contains(needle) || ($0.name?.lowercased().contains(needle) ?? false) }

            guard let selected = match else {
                appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "No available model matching '\(query)'."))
                return
            }

            let setId = await worker.nextId()
            _ = try await worker.send(PiRPCCommand.setModel(id: setId, provider: selected.provider, modelId: selected.id), timeoutSeconds: 20)
            chats[chatId]?.metadata.modelLabel = selected.displayName
            chats[chatId]?.metadata.updatedAt = Date()
            saveRegistry()
            setToast("Model: \(selected.shortName)")
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: "Switched model to `\(selected.displayName)`."))
        } catch {
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: error.localizedDescription))
        }
    }

    private func cycleModel(chatId: String) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let reqId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.cycleModel(id: reqId), timeoutSeconds: 20)
            if let m = resp.data?["model"]?.objectValue,
               let id = m["id"]?.stringValue,
               let provider = m["provider"]?.stringValue {
                let info = PiModelInfo(id: id, name: m["name"]?.stringValue, provider: provider)
                chats[chatId]?.metadata.modelLabel = info.displayName
                saveRegistry()
                setToast("Model: \(info.shortName)")
            } else {
                setToast("Only one model configured")
            }
            bumpRevision()
        } catch {
            setToast("Model switch failed: \(error.localizedDescription)")
        }
    }

    private func handleThinkingCommand(chatId: String, arg: String?) async {
        guard let raw = arg?.lowercased(), !raw.isEmpty else {
            await cycleThinking(chatId: chatId)
            return
        }
        if raw == "show" {
            config.showThinking = true
            saveRegistry()
            setToast("Thinking visible")
            bumpRevision()
            return
        }
        if raw == "hide" {
            config.showThinking = false
            saveRegistry()
            setToast("Thinking collapsed")
            bumpRevision()
            return
        }
        guard let level = ThinkingLevel(rawValue: raw), level != .default else {
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .error,
                text: "Invalid thinking level '\(raw)'. Use: off, minimal, low, medium, high, xhigh, max, show, or hide."
            ))
            return
        }
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let reqId = await worker.nextId()
            _ = try await worker.send(PiRPCCommand.setThinkingLevel(id: reqId, level: level), timeoutSeconds: 15)
            chats[chatId]?.metadata.thinkingLevel = level
            saveRegistry()
            setToast("Thinking: \(level.shortLabel)")
            bumpRevision()
        } catch {
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: error.localizedDescription))
        }
    }

    private func cycleThinking(chatId: String) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let reqId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.cycleThinkingLevel(id: reqId), timeoutSeconds: 15)
            if let levelRaw = resp.data?["level"]?.stringValue, let level = ThinkingLevel(rawValue: levelRaw) {
                chats[chatId]?.metadata.thinkingLevel = level
                saveRegistry()
                setToast("Thinking: \(level.shortLabel)")
            } else {
                setToast("Model does not support thinking levels")
            }
            bumpRevision()
        } catch {
            setToast("Thinking switch failed: \(error.localizedDescription)")
        }
    }

    private func handleToolsCommand(chatId: String, arg: String?) {
        guard let raw = arg?.lowercased(), let mode = ToolOutputVerbosity(rawValue: raw) else {
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .system,
                text: "Tool output verbosity is `\(config.showToolOutput.rawValue)`. Usage: `/tools minimal|compact|full`."
            ))
            return
        }
        config.showToolOutput = mode
        saveRegistry()
        setToast("Tool output: \(mode.rawValue)")
        bumpRevision()
    }

    private func compactChat(chatId: String, instructions: String?) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            chats[chatId]?.isCompacting = true
            bumpRevision()
            let reqId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.compact(id: reqId, customInstructions: instructions), timeoutSeconds: 120)
            chats[chatId]?.isCompacting = false
            chats[chatId]?.contextWarning = nil
            let summary = resp.data?["summary"]?.stringValue ?? ""
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .compaction,
                text: summary.isEmpty ? "Done" : String(summary.prefix(240))
            ))
            await refreshStats(chatId: chatId)
            setToast("Context compacted")
        } catch {
            chats[chatId]?.isCompacting = false
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Compaction failed: \(error.localizedDescription)"))
        }
    }

    private func handleForkCommand(chatId: String, arg: String?) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let listId = await worker.nextId()
            let listResp = try await worker.send(PiRPCCommand.getForkMessages(id: listId), timeoutSeconds: 15)
            let messages = listResp.data?["messages"]?.arrayValue ?? []

            guard let arg, let index = Int(arg), index >= 1, index <= messages.count else {
                if messages.isEmpty {
                    appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: "No forkable user messages yet."))
                    return
                }
                let lines = messages.enumerated().map { idx, item -> String in
                    let preview = (item["text"]?.stringValue ?? "").replacingOccurrences(of: "\n", with: " ")
                    return "\(idx + 1). \(String(preview.prefix(90)))"
                }
                appendEntry(chatId: chatId, entry: TranscriptEntry(
                    kind: .system,
                    text: "**Forkable Messages**\n\n" + lines.joined(separator: "\n") + "\n\n*Run `/fork <number>` to fork from that point.*"
                ))
                return
            }

            guard let entryId = messages[index - 1]["entryId"]?.stringValue else {
                appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Missing entryId for fork point."))
                return
            }

            let forkId = await worker.nextId()
            _ = try await worker.send(PiRPCCommand.fork(id: forkId, entryId: entryId), timeoutSeconds: 20)
            await syncStateFromWorker(chatId: chatId, worker: worker)
            await reloadMessagesFromWorker(chatId: chatId, worker: worker)
            setToast("Session forked")
        } catch {
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Fork failed: \(error.localizedDescription)"))
        }
    }

    private func handleExportCommand(chatId: String, outputPath: String?) async {
        do {
            let worker = try await ensureWorker(chatId: chatId)
            let reqId = await worker.nextId()
            let resp = try await worker.send(PiRPCCommand.exportHtml(id: reqId, outputPath: outputPath), timeoutSeconds: 30)
            let path = resp.data?["path"]?.stringValue ?? outputPath ?? "exported.html"
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: "Exported HTML transcript to `\(path)`."))
        } catch {
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: "Export failed: \(error.localizedDescription)"))
        }
    }

    private func handleStatsCommand(chatId: String) async {
        await refreshStats(chatId: chatId)
        guard let stats = chats[chatId]?.stats else { return }
        let pct = String(format: "%.1f%%", stats.contextPercent)
        let cost = String(format: "$%.4f", stats.cost)
        let msg = """
        **Session Stats**
        - Context: `\(stats.contextTokens)` / `\(stats.contextWindow)` (\(pct))
        - Tokens: in `\(stats.inputTokens)` · out `\(stats.outputTokens)` · total `\(stats.totalTokens)`
        - Estimated cost: `\(cost)`
        """
        appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: msg))
    }

    // MARK: - Pi RPC Worker Lifecycle & Event Handling

    private func ensureWorker(chatId: String) async throws -> PiProcessWorker {
        if let existing = chats[chatId]?.worker, await existing.isRunning {
            chats[chatId]?.lastTouchedAt = Date()
            return existing
        }

        guard let resolved = PiBinaryResolver.resolve(config: config) else {
            throw PiWorkerError.binaryNotFound
        }
        cachedPiBinary = resolved.binaryPath

        guard let state = chats[chatId] else {
            throw PiWorkerError.rpcFailed("Unknown chat ID.")
        }

        await evictIdleWorkersIfNeeded(keeping: chatId)

        let launch = PiWorkerLaunchOptions(
            binaryPath: resolved.binaryPath,
            environment: resolved.environment,
            cwd: state.metadata.cwd,
            sessionFile: state.metadata.sessionFile,
            sessionDir: paths.piSessionsDirectory.path,
            provider: config.defaultProvider.isEmpty ? nil : config.defaultProvider,
            model: config.defaultModel.isEmpty ? nil : config.defaultModel,
            thinking: state.metadata.thinkingLevel != .default ? state.metadata.thinkingLevel : config.defaultThinkingLevel,
            extraArgs: config.parsedExtraPiArgs
        )

        let worker = PiProcessWorker(
            options: launch,
            onEvent: { [weak self] type, payload in
                await self?.handlePiEvent(chatId: chatId, type: type, payload: payload)
            },
            onExtensionUI: { [weak self] req in
                await self?.handlePiExtensionUI(chatId: chatId, request: req)
            },
            onExit: { [weak self] exitCode, stderr in
                await self?.handleWorkerExit(chatId: chatId, exitCode: exitCode, stderr: stderr)
            }
        )

        try await worker.start()
        chats[chatId]?.worker = worker
        chats[chatId]?.lastTouchedAt = Date()

        // Sync initial state & apply Alfred auto-compaction setting
        await syncStateFromWorker(chatId: chatId, worker: worker)
        if state.autoCompactionEnabled != config.autoCompaction {
            let acId = await worker.nextId()
            _ = try? await worker.send(PiRPCCommand.setAutoCompaction(id: acId, enabled: config.autoCompaction), timeoutSeconds: 10)
            chats[chatId]?.autoCompactionEnabled = config.autoCompaction
        }

        // Load existing messages if resuming an existing Pi session and transcript isn't loaded yet
        if state.entries.isEmpty, state.metadata.sessionFile != nil {
            await reloadMessagesFromWorker(chatId: chatId, worker: worker)
        }

        return worker
    }

    private func syncStateFromWorker(chatId: String, worker: PiProcessWorker) async {
        let reqId = await worker.nextId()
        guard let resp = try? await worker.send(PiRPCCommand.getState(id: reqId), timeoutSeconds: 15),
              let stateData = PiStateData.parse(from: resp.data) else {
            return
        }

        if let model = stateData.model {
            chats[chatId]?.metadata.modelLabel = model.displayName
        }
        chats[chatId]?.metadata.thinkingLevel = stateData.thinkingLevel
        if let file = stateData.sessionFile, !file.isEmpty {
            chats[chatId]?.metadata.sessionFile = file
        }
        if let sid = stateData.sessionId, !sid.isEmpty {
            chats[chatId]?.metadata.piSessionId = sid
        }
        if let name = stateData.sessionName, !name.isEmpty, chats[chatId]?.metadata.title == "New Chat" {
            chats[chatId]?.metadata.title = name
        }
        chats[chatId]?.autoCompactionEnabled = stateData.autoCompactionEnabled
        saveRegistry()
        bumpRevision()
    }

    private func reloadMessagesFromWorker(chatId: String, worker: PiProcessWorker) async {
        let reqId = await worker.nextId()
        guard let resp = try? await worker.send(PiRPCCommand.getMessages(id: reqId), timeoutSeconds: 15),
              let arr = resp.data?["messages"]?.arrayValue else {
            return
        }
        let parsed = parsePiMessagesArray(arr)
        if !parsed.isEmpty {
            chats[chatId]?.entries = parsed
            chats[chatId]?.transcriptLoaded = true
            bumpRevision()
        }
    }

    private func fetchAvailableCommandsIfNeeded(chatId: String) async -> [PiSlashCommandInfo] {
        if let cached = chats[chatId]?.availableCommands, !cached.isEmpty {
            return cached
        }
        guard let worker = try? await ensureWorker(chatId: chatId) else { return [] }
        let reqId = await worker.nextId()
        guard let resp = try? await worker.send(PiRPCCommand.getCommands(id: reqId), timeoutSeconds: 15),
              let arr = resp.data?["commands"]?.arrayValue else {
            return []
        }
        let commands = arr.compactMap { item -> PiSlashCommandInfo? in
            guard let name = item["name"]?.stringValue else { return nil }
            return PiSlashCommandInfo(
                name: name,
                description: item["description"]?.stringValue,
                source: item["source"]?.stringValue
            )
        }
        chats[chatId]?.availableCommands = commands
        return commands
    }

    private func handlePiEvent(chatId: String, type: String, payload: [String: JSONValue]) async {
        guard chats[chatId] != nil else { return }
        chats[chatId]?.lastTouchedAt = Date()
        chats[chatId]?.metadata.updatedAt = Date()

        switch type {
        case "agent_start":
            chats[chatId]?.status = .running
            bumpSidebarRevision()
            bumpRevision()

        case "message_start":
            let role = payload["message"]?["role"]?.stringValue ?? "assistant"
            if role == "assistant" {
                let entry = TranscriptEntry(kind: .assistant, text: "", thinking: "", tools: [], isStreaming: true)
                chats[chatId]?.entries.append(entry)
                bumpRevision()
            }

        case "message_update":
            guard let evt = payload["assistantMessageEvent"]?.objectValue,
                  let evtType = evt["type"]?.stringValue else {
                return
            }
            ensureStreamingAssistantEntry(chatId: chatId)
            guard let idx = lastAssistantIndex(chatId: chatId) else { return }

            switch evtType {
            case "text_delta":
                if let delta = evt["delta"]?.stringValue {
                    chats[chatId]?.entries[idx].text.append(delta)
                    markUnreadIfBackground(chatId: chatId)
                    bumpRevision()
                }
            case "thinking_delta":
                if let delta = evt["delta"]?.stringValue {
                    chats[chatId]?.entries[idx].thinking.append(delta)
                    bumpRevision()
                }
            case "error":
                let reason = evt["reason"]?.stringValue ?? "Generation error"
                chats[chatId]?.entries[idx].isStreaming = false
                chats[chatId]?.status = .error
                appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: reason))
            default:
                break
            }

        case "message_end":
            let role = payload["message"]?["role"]?.stringValue ?? ""
            if role == "assistant", let idx = lastAssistantIndex(chatId: chatId) {
                chats[chatId]?.entries[idx].isStreaming = false
                if let content = payload["message"]?["content"] {
                    let finalText = content.extractedText
                    if !finalText.isEmpty && chats[chatId]?.entries[idx].text.isEmpty == true {
                        chats[chatId]?.entries[idx].text = finalText
                    }
                }
                if let errMsg = payload["message"]?["errorMessage"]?.stringValue, !errMsg.isEmpty {
                    chats[chatId]?.status = .error
                    appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: errMsg))
                }
                markUnreadIfBackground(chatId: chatId)
                bumpRevision()
            }

        case "tool_execution_start":
            ensureStreamingAssistantEntry(chatId: chatId)
            guard let idx = lastAssistantIndex(chatId: chatId) else { return }
            let toolCallId = payload["toolCallId"]?.stringValue ?? UUID().uuidString
            let toolName = payload["toolName"]?.stringValue ?? "tool"
            let argsSummary = summarizeToolArgs(toolName: toolName, args: payload["args"])
            let record = ToolExecutionRecord(toolCallId: toolCallId, toolName: toolName, argsSummary: argsSummary)
            chats[chatId]?.entries[idx].tools.append(record)
            bumpRevision()

        case "tool_execution_update":
            guard let idx = lastAssistantIndex(chatId: chatId),
                  let toolCallId = payload["toolCallId"]?.stringValue else { return }
            let partial = payload["partialResult"]?.extractedText ?? ""
            if let tIdx = chats[chatId]?.entries[idx].tools.firstIndex(where: { $0.toolCallId == toolCallId }) {
                chats[chatId]?.entries[idx].tools[tIdx].outputPreview = partial
                bumpRevision()
            }

        case "tool_execution_end":
            guard let idx = lastAssistantIndex(chatId: chatId),
                  let toolCallId = payload["toolCallId"]?.stringValue else { return }
            let resultText = payload["result"]?.extractedText ?? ""
            let isError = payload["isError"]?.boolValue ?? false
            if let tIdx = chats[chatId]?.entries[idx].tools.firstIndex(where: { $0.toolCallId == toolCallId }) {
                if !resultText.isEmpty {
                    chats[chatId]?.entries[idx].tools[tIdx].outputPreview = resultText
                }
                chats[chatId]?.entries[idx].tools[tIdx].isFinished = true
                chats[chatId]?.entries[idx].tools[tIdx].isError = isError
                bumpRevision()
            }

        case "auto_compaction_start":
            chats[chatId]?.isCompacting = true
            setToast("Compacting context…")
            bumpRevision()

        case "auto_compaction_end":
            chats[chatId]?.isCompacting = false
            chats[chatId]?.contextWarning = nil
            let summary = payload["result"]?["summary"]?.stringValue ?? ""
            appendEntry(chatId: chatId, entry: TranscriptEntry(
                kind: .compaction,
                text: summary.isEmpty ? "Auto-compacted" : String(summary.prefix(240))
            ))
            Task { [weak self] in
                await self?.refreshStats(chatId: chatId)
            }

        case "auto_retry_start":
            let attempt = payload["attempt"]?.intValue ?? 1
            let maxAttempts = payload["maxAttempts"]?.intValue ?? 3
            setToast("Retrying (\(attempt)/\(maxAttempts))…")
            bumpRevision()

        case "agent_end":
            if let idx = lastAssistantIndex(chatId: chatId) {
                chats[chatId]?.entries[idx].isStreaming = false
            }
            if chats[chatId]?.status != .error {
                chats[chatId]?.status = .idle
            }
            markUnreadIfBackground(chatId: chatId)
            bumpSidebarRevision()
            bumpRevision()
            saveRegistry()
            // Run post-turn stats & context-limit check outside the worker's FIFO stdout reader loop
            // so `worker.send(getSessionStats)` never blocks waiting on the reader itself.
            Task { [weak self] in
                await self?.refreshStatsAndEnforceContextLimit(chatId: chatId)
            }

        default:
            break
        }
    }

    private func handlePiExtensionUI(chatId: String, request: PiExtensionUIRequest) async {
        guard chats[chatId] != nil else { return }

        switch request.method {
        case "notify":
            if let msg = request.message, !msg.isEmpty {
                setToast(msg)
                appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .system, text: msg))
            }
        case "setStatus":
            if let key = request.statusKey {
                if let text = request.statusText, !text.isEmpty {
                    chats[chatId]?.extensionStatuses[key] = text
                } else {
                    chats[chatId]?.extensionStatuses.removeValue(forKey: key)
                }
                bumpRevision()
            }
        case "setWidget":
            if let key = request.widgetKey {
                if let lines = request.widgetLines, !lines.isEmpty {
                    chats[chatId]?.extensionWidgets[key] = lines
                } else {
                    chats[chatId]?.extensionWidgets.removeValue(forKey: key)
                }
                bumpRevision()
            }
        case "setTitle":
            if let title = request.title, !title.isEmpty {
                chats[chatId]?.metadata.title = title
                saveRegistry()
                bumpRevision()
            }
        default:
            if request.requiresResponse {
                chats[chatId]?.pendingExtensionUI = PendingExtensionUI(request: request)
                chats[chatId]?.status = .waitingUI
                markUnreadIfBackground(chatId: chatId)
                bumpRevision()
            }
        }
    }

    private func handleWorkerExit(chatId: String, exitCode: Int32, stderr: String) async {
        guard chats[chatId] != nil else { return }
        chats[chatId]?.worker = nil
        chats[chatId]?.pendingExtensionUI = nil
        if let idx = lastAssistantIndex(chatId: chatId) {
            chats[chatId]?.entries[idx].isStreaming = false
        }
        if exitCode != 0 {
            chats[chatId]?.status = .error
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = detail.isEmpty
                ? "Pi process exited with status \(exitCode)."
                : "Pi process exited (\(exitCode)): \(String(detail.suffix(400)))"
            appendEntry(chatId: chatId, entry: TranscriptEntry(kind: .error, text: msg))
        } else {
            chats[chatId]?.status = .idle
            bumpRevision()
        }
    }

    private func refreshStats(chatId: String) async {
        guard let worker = chats[chatId]?.worker, await worker.isRunning else { return }
        let reqId = await worker.nextId()
        guard let resp = try? await worker.send(PiRPCCommand.getSessionStats(id: reqId), timeoutSeconds: 10),
              let stats = SessionStatsSnapshot.parse(from: resp.data) else {
            return
        }
        chats[chatId]?.stats = stats
        bumpRevision()
    }

    private func refreshStatsAndEnforceContextLimit(chatId: String) async {
        await refreshStats(chatId: chatId)
        guard config.contextLimitPercent > 0,
              let state = chats[chatId],
              !state.isCompacting,
              state.stats.contextPercent >= Double(config.contextLimitPercent) else {
            return
        }

        let pct = Int(state.stats.contextPercent.rounded())
        switch config.contextLimitAction {
        case .compact:
            setToast("Context \(pct)% ≥ \(config.contextLimitPercent)% — compacting…")
            await compactChat(chatId: chatId, instructions: nil)
        case .warn:
            chats[chatId]?.contextWarning = "⚠ ctx \(pct)% (limit \(config.contextLimitPercent)%)"
            bumpRevision()
        }
    }

    // MARK: - Worker Pool Eviction (LRU Idle Only)

    private func evictIdleWorkersIfNeeded(keeping protectedId: String) async {
        let liveIds = chats.compactMap { id, state -> (String, Date)? in
            guard state.worker != nil else { return nil }
            return (id, state.lastTouchedAt)
        }
        let maxWorkers = max(1, config.maxBackgroundSessions)
        guard liveIds.count >= maxWorkers else { return }

        // Only evict idle/error chats — NEVER evict running or waitingUI chats
        let evictable = liveIds
            .filter { id, _ in
                guard id != protectedId, let status = chats[id]?.status else { return false }
                return status == .idle || status == .error
            }
            .sorted { $0.1 < $1.1 }

        let overflow = (liveIds.count - maxWorkers) + 1
        for (id, _) in evictable.prefix(overflow) {
            if let worker = chats[id]?.worker {
                await worker.stop()
                chats[id]?.worker = nil
            }
        }
    }

    // MARK: - Chat CRUD & Snapshot Building

    private func createChatInternal(cwd: String) -> ChatMetadata {
        let meta = ChatMetadata(
            title: "New Chat",
            cwd: cwd,
            modelLabel: defaultModelLabel(),
            thinkingLevel: config.defaultThinkingLevel
        )
        chats[meta.id] = ChatState(metadata: meta, transcriptLoaded: true)
        activeChatId = meta.id
        saveRegistry()
        bumpSidebarRevision()
        bumpRevision()
        return meta
    }

    @discardableResult
    private func selectChatInternal(_ chatId: String) -> Bool {
        let wasActive = (activeChatId == chatId)
        let hadUnread = (chats[chatId]?.hasUnread == true)
        if wasActive && !hadUnread {
            return false
        }
        activeChatId = chatId
        chats[chatId]?.hasUnread = false
        chats[chatId]?.lastTouchedAt = Date()
        hydrateTranscriptFromDiskIfNeeded(chatId: chatId)
        saveRegistry()
        if hadUnread {
            bumpSidebarRevision()
        }
        bumpRevision()
        return true
    }

    private func deleteChatInternal(_ chatId: String) async {
        if let worker = chats[chatId]?.worker {
            await worker.stop()
        }
        chats.removeValue(forKey: chatId)

        if activeChatId == chatId {
            activeChatId = sortedChats().first?.metadata.id
        }
        if chats.isEmpty {
            _ = createChatInternal(cwd: config.resolvedDefaultCwd)
        } else {
            saveRegistry()
            bumpSidebarRevision()
            bumpRevision()
        }
    }

    private func renameChatInternal(chatId: String, title: String) async {
        chats[chatId]?.metadata.title = title
        chats[chatId]?.metadata.updatedAt = Date()
        saveRegistry()
        bumpSidebarRevision()
        bumpRevision()

        if let worker = chats[chatId]?.worker, await worker.isRunning {
            let reqId = await worker.nextId()
            _ = try? await worker.send(PiRPCCommand.setSessionName(id: reqId, name: title), timeoutSeconds: 10)
        }
    }

    private func ensureActiveChat(preferredId: String?) -> String {
        if let preferredId, !preferredId.isEmpty, chats[preferredId] != nil {
            activeChatId = preferredId
            return preferredId
        }
        if let current = activeChatId, chats[current] != nil {
            return current
        }
        return createChatInternal(cwd: config.resolvedDefaultCwd).id
    }

    private func applyConfigUpdate(_ incoming: WorkflowConfig) async {
        let changed = incoming != config
        config = incoming
        if changed {
            for (id, state) in chats {
                if let worker = state.worker, await worker.isRunning, state.autoCompactionEnabled != incoming.autoCompaction {
                    let reqId = await worker.nextId()
                    _ = try? await worker.send(PiRPCCommand.setAutoCompaction(id: reqId, enabled: incoming.autoCompaction), timeoutSeconds: 10)
                    chats[id]?.autoCompactionEnabled = incoming.autoCompaction
                }
            }
            saveRegistry()
            bumpRevision()
        }
    }

    private func buildSnapshot(
        sinceRevision: UInt64?,
        sinceSidebarRevision: UInt64? = nil,
        filterQuery: String?,
        forceActiveId: String? = nil
    ) -> UISnapshot {
        let anyRunning = chats.values.contains { $0.status == .running || $0.isCompacting }
        let selectedId = forceActiveId ?? activeChatId
        let activeState = selectedId.flatMap { chats[$0] }
        let activeRunning = (activeState?.status == .running) || (activeState?.isCompacting == true)
        let hasFilter = !(filterQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let sidebarUnchanged = !hasFilter && (sinceSidebarRevision == sidebarRevision)

        if let sinceRevision, sinceRevision == revision, !hasFilter {
            return UISnapshot(
                revision: revision,
                sidebarRevision: sidebarRevision,
                sidebarUnchanged: true,
                unchanged: true,
                activeChatId: selectedId,
                anyRunning: anyRunning,
                activeRunning: activeRunning
            )
        }

        let needle = filterQuery?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ordered = sortedChats().filter { state in
            guard !needle.isEmpty else { return true }
            return state.metadata.title.lowercased().contains(needle)
                || state.metadata.cwd.lowercased().contains(needle)
                || state.metadata.modelLabel.lowercased().contains(needle)
        }

        let summaries: [ChatSummary] = ordered.map { state in
            ChatSummary(
                id: state.metadata.id,
                title: state.metadata.title,
                cwdDisplay: abbreviatePath(state.metadata.cwd),
                status: state.status,
                hasUnread: state.hasUnread,
                modelShort: shortModelName(state.metadata.modelLabel),
                updatedAt: state.metadata.updatedAt,
                isSelected: state.metadata.id == selectedId
            )
        }

        let markdown: String
        let statusLine: String
        if let active = activeState {
            statusLine = buildStatusLine(for: active)
            markdown = TranscriptRenderer.render(
                entries: active.entries,
                config: config,
                extensionStatuses: active.extensionStatuses,
                extensionWidgets: active.extensionWidgets,
                pendingUI: active.pendingExtensionUI,
                welcomeHint: statusLine
            )
        } else {
            statusLine = ""
            markdown = TranscriptRenderer.render(entries: [], config: config)
        }

        let activeToast: String?
        if let expiry = toastExpiry, expiry > Date() {
            activeToast = toastMessage
        } else {
            toastMessage = nil
            toastExpiry = nil
            activeToast = nil
        }

        return UISnapshot(
            revision: revision,
            sidebarRevision: sidebarRevision,
            sidebarUnchanged: sidebarUnchanged,
            unchanged: false,
            activeChatId: selectedId,
            activeChatTitle: activeState?.metadata.title ?? "Pi",
            activeChatStatus: activeState?.status ?? .idle,
            statusLine: statusLine,
            transcriptMarkdown: markdown,
            chats: summaries,
            pendingExtensionUI: activeState?.pendingExtensionUI,
            anyRunning: anyRunning,
            activeRunning: activeRunning,
            contextWarning: activeState?.contextWarning,
            toastMessage: activeToast
        )
    }

    private func buildStatusLine(for state: ChatState) -> String {
        var parts: [String] = []
        let model = shortModelName(state.metadata.modelLabel)
        if !model.isEmpty { parts.append(model) }
        parts.append(state.metadata.thinkingLevel.shortLabel)
        if state.stats.contextWindow > 0 {
            parts.append("ctx \(Int(state.stats.contextPercent.rounded()))%")
        }
        parts.append(abbreviatePath(state.metadata.cwd))
        if state.isCompacting {
            parts.append("compacting…")
        } else if state.status == .running {
            parts.append("running")
        } else if state.status == .waitingUI {
            parts.append("awaiting input")
        }
        return parts.joined(separator: "  ·  ")
    }

    private func buildStatusInfo() -> DaemonStatusInfo {
        let liveWorkers = chats.values.filter { $0.worker != nil }.count
        let runningWorkers = chats.values.filter { $0.status == .running || $0.isCompacting }.count
        return DaemonStatusInfo(
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: Date().timeIntervalSince(startedAt),
            totalChats: chats.count,
            liveWorkers: liveWorkers,
            runningWorkers: runningWorkers,
            socketPath: paths.socketURL.path,
            piBinaryPath: cachedPiBinary ?? PiBinaryResolver.resolve(config: config)?.binaryPath ?? "(not found)"
        )
    }

    // MARK: - Persistence & Native ~/.pi/agent/sessions Discovery

    private func loadRegistry() {
        guard let data = try? Data(contentsOf: paths.metadataURL),
              let registry = try? JSONDecoder().decode(RegistryFile.self, from: data) else {
            return
        }
        if !WorkflowConfig.hasAlfredEnvironment() {
            config = registry.config
        }
        for meta in registry.chats where !meta.archived {
            chats[meta.id] = ChatState(metadata: meta)
        }
        activeChatId = registry.activeChatId
    }

    private func saveRegistry() {
        try? paths.ensureSupportDirectoryExists()
        let registry = RegistryFile(
            activeChatId: activeChatId,
            config: config,
            chats: sortedChats().map(\.metadata)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(registry) {
            try? data.write(to: paths.metadataURL, options: .atomic)
        }
    }

    private func importNativeSessionsInternal() -> Int {
        let knownFiles = Set(chats.values.compactMap(\.metadata.sessionFile))
        let discovered = discoverNativePiSessions(limit: 40)
        var added = 0
        for meta in discovered {
            if let file = meta.sessionFile, knownFiles.contains(file) { continue }
            chats[meta.id] = ChatState(metadata: meta)
            added += 1
        }
        if added > 0 {
            saveRegistry()
            bumpSidebarRevision()
            bumpRevision()
        }
        return added
    }

    private func discoverNativePiSessions(limit: Int) -> [ChatMetadata] {
        let fm = FileManager.default
        let root = paths.piSessionsDirectory
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var files: [(URL, Date)] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            files.append((url, mod))
        }

        files.sort { $0.1 > $1.1 }

        var results: [ChatMetadata] = []
        for (url, modDate) in files.prefix(limit) {
            if let meta = inspectPiSessionHeader(url: url, modifiedAt: modDate) {
                results.append(meta)
            }
        }
        return results
    }

    private func inspectPiSessionHeader(url: URL, modifiedAt: Date) -> ChatMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        var framer = PiJSONLFramer()
        let lines = framer.append(data) + (framer.flush().map { [$0] } ?? [])
        guard !lines.isEmpty else { return nil }

        var sessionId: String?
        var cwd = config.resolvedDefaultCwd
        var title: String?
        var modelLabel = ""

        for line in lines.prefix(30) {
            guard let obj = (try? JSONDecoder().decode(JSONValue.self, from: line))?.objectValue,
                  let type = obj["type"]?.stringValue else { continue }
            switch type {
            case "session":
                sessionId = obj["id"]?.stringValue
                if let c = obj["cwd"]?.stringValue, !c.isEmpty { cwd = c }
            case "session_info":
                if let name = obj["name"]?.stringValue, !name.isEmpty { title = name }
            case "model_change":
                if let m = obj["modelId"]?.stringValue {
                    let p = obj["provider"]?.stringValue ?? ""
                    modelLabel = p.isEmpty ? m : "\(p)/\(m)"
                }
            case "message":
                if title == nil, obj["message"]?["role"]?.stringValue == "user" {
                    let text = obj["message"]?["content"]?.extractedText ?? ""
                    if !text.isEmpty {
                        title = makeShortTitle(from: text)
                    }
                }
            default:
                break
            }
        }

        return ChatMetadata(
            id: sessionId ?? url.deletingPathExtension().lastPathComponent,
            title: title ?? url.deletingPathExtension().lastPathComponent,
            cwd: cwd,
            sessionFile: url.path,
            piSessionId: sessionId,
            modelLabel: modelLabel,
            thinkingLevel: .default,
            createdAt: modifiedAt,
            updatedAt: modifiedAt
        )
    }

    private func hydrateTranscriptFromDiskIfNeeded(chatId: String) {
        guard let state = chats[chatId], !state.transcriptLoaded else { return }
        chats[chatId]?.transcriptLoaded = true
        guard let sessionPath = state.metadata.sessionFile,
              let data = try? Data(contentsOf: URL(fileURLWithPath: sessionPath)) else {
            return
        }

        var framer = PiJSONLFramer()
        let lines = framer.append(data) + (framer.flush().map { [$0] } ?? [])
        var rawMessages: [JSONValue] = []
        for line in lines {
            guard let obj = (try? JSONDecoder().decode(JSONValue.self, from: line))?.objectValue,
                  obj["type"]?.stringValue == "message",
                  let msg = obj["message"] else { continue }
            rawMessages.append(msg)
        }
        let entries = parsePiMessagesArray(rawMessages)
        if !entries.isEmpty {
            chats[chatId]?.entries = entries
        }
    }

    // MARK: - Helpers

    private func parsePiMessagesArray(_ arr: [JSONValue]) -> [TranscriptEntry] {
        var result: [TranscriptEntry] = []
        for item in arr {
            guard let role = item["role"]?.stringValue else { continue }
            if role == "user" {
                let text = item["content"]?.extractedText ?? ""
                if !text.isEmpty {
                    result.append(TranscriptEntry(kind: .user, text: text))
                }
            } else if role == "assistant" {
                var textParts: [String] = []
                var thinkingParts: [String] = []
                var tools: [ToolExecutionRecord] = []
                if let blocks = item["content"]?.arrayValue {
                    for block in blocks {
                        let bType = block["type"]?.stringValue ?? ""
                        if bType == "text", let t = block["text"]?.stringValue {
                            textParts.append(t)
                        } else if bType == "thinking", let t = block["thinking"]?.stringValue {
                            thinkingParts.append(t)
                        } else if bType == "toolCall" {
                            let id = block["id"]?.stringValue ?? UUID().uuidString
                            let name = block["name"]?.stringValue ?? "tool"
                            let summary = summarizeToolArgs(toolName: name, args: block["arguments"])
                            tools.append(ToolExecutionRecord(toolCallId: id, toolName: name, argsSummary: summary, isFinished: true))
                        }
                    }
                } else if let plain = item["content"]?.stringValue {
                    textParts.append(plain)
                }
                result.append(TranscriptEntry(
                    kind: .assistant,
                    text: textParts.joined(),
                    thinking: thinkingParts.joined(separator: "\n"),
                    tools: tools,
                    isStreaming: false
                ))
            }
        }
        return result
    }

    private func parseModels(from data: JSONValue?) -> [PiModelInfo] {
        guard let arr = data?["models"]?.arrayValue else { return [] }
        return arr.compactMap { item -> PiModelInfo? in
            guard let id = item["id"]?.stringValue, let provider = item["provider"]?.stringValue else { return nil }
            return PiModelInfo(
                id: id,
                name: item["name"]?.stringValue,
                provider: provider,
                reasoning: item["reasoning"]?.boolValue,
                contextWindow: item["contextWindow"]?.intValue,
                maxTokens: item["maxTokens"]?.intValue
            )
        }
    }

    private func lastAssistantText(chatId: String?) -> String {
        guard let chatId, let entries = chats[chatId]?.entries else { return "" }
        return entries.last(where: { $0.kind == .assistant && !$0.text.isEmpty })?.text ?? ""
    }

    private func ensureStreamingAssistantEntry(chatId: String) {
        if let last = chats[chatId]?.entries.last, last.kind == .assistant, last.isStreaming {
            return
        }
        chats[chatId]?.entries.append(TranscriptEntry(kind: .assistant, isStreaming: true))
    }

    private func lastAssistantIndex(chatId: String) -> Int? {
        chats[chatId]?.entries.lastIndex(where: { $0.kind == .assistant })
    }

    private func appendEntry(chatId: String, entry: TranscriptEntry) {
        chats[chatId]?.entries.append(entry)
        chats[chatId]?.metadata.updatedAt = Date()
        bumpRevision()
    }

    private func autoTitleIfNeeded(chatId: String, firstMessage: String) {
        guard chats[chatId]?.metadata.title == "New Chat" else { return }
        let title = makeShortTitle(from: firstMessage)
        chats[chatId]?.metadata.title = title
        bumpSidebarRevision()
        saveRegistry()
    }

    private func makeShortTitle(from text: String) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 36 { return singleLine }
        return String(singleLine.prefix(35)) + "…"
    }

    private func markUnreadIfBackground(chatId: String) {
        if chatId != activeChatId && chats[chatId]?.hasUnread != true {
            chats[chatId]?.hasUnread = true
            bumpSidebarRevision()
        }
    }

    private func sortedChats() -> [ChatState] {
        chats.values.sorted { lhs, rhs in
            lhs.metadata.updatedAt > rhs.metadata.updatedAt
        }
    }

    private func bumpRevision() {
        revision &+= 1
    }

    private func bumpSidebarRevision() {
        sidebarRevision &+= 1
    }

    private func setToast(_ message: String) {
        toastMessage = message
        toastExpiry = Date().addingTimeInterval(4.0)
        bumpRevision()
    }

    private func defaultModelLabel() -> String {
        if config.defaultModel.isEmpty { return "" }
        if config.defaultProvider.isEmpty || config.defaultModel.contains("/") {
            return config.defaultModel
        }
        return "\(config.defaultProvider)/\(config.defaultModel)"
    }

    private func shortModelName(_ full: String) -> String {
        guard !full.isEmpty else { return "" }
        if let last = full.split(separator: "/").last {
            return String(last)
        }
        return full
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    private func resolveDirectory(_ path: String, relativeTo base: String? = nil) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        let root = base ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: root).appendingPathComponent(expanded).standardizedFileURL.path
    }

    private func summarizeToolArgs(toolName: String, args: JSONValue?) -> String {
        guard let obj = args?.objectValue else { return "" }
        if let cmd = obj["command"]?.stringValue {
            let line = cmd.replacingOccurrences(of: "\n", with: " ")
            return String(line.prefix(64))
        }
        if let path = obj["path"]?.stringValue {
            return abbreviatePath(path)
        }
        if let file = obj["file"]?.stringValue {
            return abbreviatePath(file)
        }
        if let query = obj["query"]?.stringValue {
            return String(query.prefix(48))
        }
        return ""
    }
}
