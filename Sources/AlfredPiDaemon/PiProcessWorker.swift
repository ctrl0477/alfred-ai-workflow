import Foundation
import AlfredPiCore

public enum PiWorkerError: Error, LocalizedError, Sendable {
    case binaryNotFound
    case processNotRunning
    case rpcFailed(String)
    case timeout(String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Could not find the `pi` binary. Set `pi_binary_path` in Alfred Workflow Configuration or ensure `pi` is on your PATH."
        case .processNotRunning:
            return "Pi RPC subprocess is not running."
        case .rpcFailed(let msg):
            return msg
        case .timeout(let cmd):
            return "Timed out waiting for Pi RPC response to '\(cmd)'."
        case .closed:
            return "Pi RPC connection closed unexpectedly."
        }
    }
}

public struct PiWorkerLaunchOptions: Sendable {
    public let binaryPath: String
    public let environment: [String: String]
    public let cwd: String
    public let sessionFile: String?
    public let sessionDir: String?
    public let provider: String?
    public let model: String?
    public let thinking: ThinkingLevel
    public let extraArgs: [String]

    public init(
        binaryPath: String,
        environment: [String: String],
        cwd: String,
        sessionFile: String? = nil,
        sessionDir: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        thinking: ThinkingLevel = .default,
        extraArgs: [String] = []
    ) {
        self.binaryPath = binaryPath
        self.environment = environment
        self.cwd = cwd
        self.sessionFile = sessionFile
        self.sessionDir = sessionDir
        self.provider = provider
        self.model = model
        self.thinking = thinking
        self.extraArgs = extraArgs
    }
}

/// Manages a single long-lived `pi --mode rpc` subprocess with strict LF JSONL framing
/// and async request/response correlation.
public actor PiProcessWorker {
    public typealias EventHandler = @Sendable (String, [String: JSONValue]) async -> Void
    public typealias ExtensionUIHandler = @Sendable (PiExtensionUIRequest) async -> Void
    public typealias ExitHandler = @Sendable (Int32, String) async -> Void

    private let options: PiWorkerLaunchOptions
    private let onEvent: EventHandler
    private let onExtensionUI: ExtensionUIHandler
    private let onExit: ExitHandler

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?

    private var nextRequestId: UInt64 = 1
    private var pending: [String: CheckedContinuation<PiRPCResponse, Error>] = [:]
    private var stderrRing = ""
    private var isStopped = false
    private var lineStreamContinuation: AsyncStream<Data>.Continuation?
    private var lineConsumerTask: Task<Void, Never>?

    private let ioQueue = DispatchQueue(label: "com.ctrl0477.alfred-pi.worker-io")

    public init(
        options: PiWorkerLaunchOptions,
        onEvent: @escaping EventHandler,
        onExtensionUI: @escaping ExtensionUIHandler,
        onExit: @escaping ExitHandler
    ) {
        self.options = options
        self.onEvent = onEvent
        self.onExtensionUI = onExtensionUI
        self.onExit = onExit
    }

    public var isRunning: Bool {
        process?.isRunning ?? false
    }

    public func start() throws {
        guard process == nil else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: options.binaryPath)
        proc.environment = options.environment

        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: options.cwd, isDirectory: &isDir), isDir.boolValue {
            proc.currentDirectoryURL = URL(fileURLWithPath: options.cwd, isDirectory: true)
        }

        var args: [String] = ["--mode", "rpc"]
        if let sessionDir = options.sessionDir, !sessionDir.isEmpty {
            args += ["--session-dir", sessionDir]
        }
        if let sessionFile = options.sessionFile, !sessionFile.isEmpty {
            args += ["--session", sessionFile]
        }
        if let model = options.model, !model.isEmpty {
            if let provider = options.provider, !provider.isEmpty, !model.contains("/") {
                args += ["--provider", provider, "--model", model]
            } else {
                args += ["--model", model]
            }
        }
        if options.thinking != .default {
            args += ["--thinking", options.thinking.rawValue]
        }
        if !options.extraArgs.isEmpty {
            args += options.extraArgs
        }
        proc.arguments = args

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading

        // Strict FIFO stream so rapidly emitted stdout JSONL frames never race out of order
        let (lineStream, continuation) = AsyncStream<Data>.makeStream()
        self.lineStreamContinuation = continuation
        self.lineConsumerTask = Task { [weak self] in
            for await frame in lineStream {
                await self?.handleLine(frame)
            }
        }

        // Actor-safe byte framing box isolated to ioQueue
        final class FramerBox: @unchecked Sendable {
            var framer = PiJSONLFramer()
        }
        let framerBox = FramerBox()

        outHandle.readabilityHandler = { [ioQueue] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                ioQueue.async {
                    if let tail = framerBox.framer.flush() {
                        continuation.yield(tail)
                    }
                    continuation.finish()
                }
                return
            }
            ioQueue.async {
                let frames = framerBox.framer.append(data)
                for frame in frames {
                    continuation.yield(frame)
                }
            }
        }

        errHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { await self?.appendStderr(text) }
        }

        proc.terminationHandler = { [weak self] finishedProc in
            let status = finishedProc.terminationStatus
            Task { await self?.handleTermination(status: status) }
        }

        try proc.run()

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = outHandle
        self.stderrHandle = errHandle
        self.isStopped = false
    }

    public func nextId() -> String {
        let id = "req-\(nextRequestId)"
        nextRequestId += 1
        return id
    }

    /// Sends a command expecting a correlated `response` record from Pi.
    public func send(_ command: PiRPCCommand, timeoutSeconds: Double = 30.0) async throws -> PiRPCResponse {
        guard let stdinHandle, process?.isRunning == true else {
            throw PiWorkerError.processNotRunning
        }

        let reqId = command.id ?? nextId()
        let payloadCommand = command.id == nil
            ? PiRPCCommand(id: reqId, type: command.type, payload: command.payload)
            : command

        let lineData = try PiJSONLFramer.encodeLine(payloadCommand)

        return try await withCheckedThrowingContinuation { continuation in
            self.pending[reqId] = continuation

            do {
                try stdinHandle.write(contentsOf: lineData)
            } catch {
                if let cont = self.pending.removeValue(forKey: reqId) {
                    cont.resume(throwing: error)
                }
                return
            }

            // Timeout guard
            let commandType = payloadCommand.type
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.expireRequest(id: reqId, commandType: commandType)
            }
        }
    }

    /// Sends a fire-and-forget command (e.g., `extension_ui_response`) without waiting for a response record.
    public func sendOneWay(_ command: PiRPCCommand) throws {
        guard let stdinHandle, process?.isRunning == true else {
            throw PiWorkerError.processNotRunning
        }
        let lineData = try PiJSONLFramer.encodeLine(command)
        try stdinHandle.write(contentsOf: lineData)
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true

        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        lineStreamContinuation?.finish()
        lineStreamContinuation = nil
        lineConsumerTask?.cancel()
        lineConsumerTask = nil
        try? stdinHandle?.close()
        stdinHandle = nil

        if let proc = process, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }

        let lingering = pending
        pending.removeAll()
        for (_, cont) in lingering {
            cont.resume(throwing: PiWorkerError.closed)
        }
        process = nil
    }

    public func recentStderr() -> String {
        stderrRing
    }

    // MARK: - Internal Handlers

    private func handleLine(_ data: Data) async {
        do {
            let record = try PiRPCRecord.parse(lineData: data)
            switch record {
            case .response(let response):
                if let id = response.id, let cont = pending.removeValue(forKey: id) {
                    if response.success {
                        cont.resume(returning: response)
                    } else {
                        cont.resume(throwing: PiWorkerError.rpcFailed(response.error ?? "Pi RPC command '\(response.command ?? "unknown")' failed"))
                    }
                }
            case .extensionUIRequest(let request):
                await onExtensionUI(request)
            case .event(let type, let payload):
                await onEvent(type, payload)
            }
        } catch {
            // Ignore malformed non-JSON lines (e.g. accidental plugin stdout) without crashing the worker.
            let raw = String(decoding: data, as: UTF8.self)
            appendStderr("[non-json stdout] \(raw)\n")
        }
    }

    private func appendStderr(_ text: String) {
        stderrRing.append(text)
        if stderrRing.count > 4096 {
            stderrRing = String(stderrRing.suffix(4096))
        }
    }

    private func expireRequest(id: String, commandType: String) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: PiWorkerError.timeout(commandType))
        }
    }

    private func handleTermination(status: Int32) async {
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdinHandle = nil
        process = nil

        let lingering = pending
        pending.removeAll()
        for (_, cont) in lingering {
            cont.resume(throwing: PiWorkerError.closed)
        }

        if !isStopped {
            await onExit(status, stderrRing)
        }
    }
}
