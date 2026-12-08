import Foundation
import Darwin
import AlfredPiCore

public enum IPCError: Error, LocalizedError, Sendable {
    case socketPathTooLong(String)
    case syscallFailed(String, Int32)
    case daemonUnavailable
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Unix socket path exceeds macOS sun_path limit: \(path)"
        case .syscallFailed(let op, let code):
            return "\(op) failed: \(String(cString: strerror(code))) (errno \(code))"
        case .daemonUnavailable:
            return "Could not connect to AlfredPi background daemon."
        case .emptyResponse:
            return "Empty response from AlfredPi daemon."
        }
    }
}

/// Persistent Unix domain socket (`AF_UNIX`) server hosting `SessionManager`.
public final class DaemonServer: @unchecked Sendable {
    private let paths: RuntimePaths
    private let sessionManager: SessionManager
    private let acceptQueue = DispatchQueue(label: "com.ctrl0477.alfred-pi.daemon-accept")
    private let clientQueue = DispatchQueue(label: "com.ctrl0477.alfred-pi.daemon-client", attributes: .concurrent)

    private var listenFD: Int32 = -1
    private var isStopping = false
    private var isStopped = false
    private let stopLock = NSLock()
    private var stopContinuation: CheckedContinuation<Void, Never>?

    public init(paths: RuntimePaths = RuntimePaths(), sessionManager: SessionManager) {
        self.paths = paths
        self.sessionManager = sessionManager
    }

    public func start() async throws {
        try paths.ensureSupportDirectoryExists()
        await sessionManager.bootstrap()

        // Clean stale socket if no live daemon responds
        if FileManager.default.fileExists(atPath: paths.socketURL.path) {
            if (try? IPCClient(paths: paths).send(IPCRequest(kind: .ping), timeoutSeconds: 0.5))?.ok == true {
                throw IPCError.syscallFailed("bind (daemon already running)", EADDRINUSE)
            }
            unlink(paths.socketURL.path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCError.syscallFailed("socket", errno)
        }

        var addr = try makeSockAddrUn(path: paths.socketURL.path)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCError.syscallFailed("bind", err)
        }

        chmod(paths.socketURL.path, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(paths.socketURL.path)
            throw IPCError.syscallFailed("listen", err)
        }

        self.listenFD = fd

        // Write PID file
        let pidStr = "\(ProcessInfo.processInfo.processIdentifier)\n"
        try? pidStr.write(to: paths.pidURL, atomically: true, encoding: .utf8)

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func waitUntilStopped() async {
        await withCheckedContinuation { continuation in
            stopLock.lock()
            if isStopped {
                stopLock.unlock()
                continuation.resume()
            } else {
                stopContinuation = continuation
                stopLock.unlock()
            }
        }
    }

    public func stop() async {
        let shouldProceed: Bool = stopLock.withLock {
            if isStopping { return false }
            isStopping = true
            return true
        }
        guard shouldProceed else { return }

        if listenFD >= 0 {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            listenFD = -1
        }

        await sessionManager.shutdownAllWorkers()
        unlink(paths.socketURL.path)
        try? FileManager.default.removeItem(at: paths.pidURL)

        let cont = stopLock.withLock { () -> CheckedContinuation<Void, Never>? in
            isStopped = true
            let c = stopContinuation
            stopContinuation = nil
            return c
        }
        cont?.resume()
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }
            var nosigpipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        var framer = PiJSONLFramer()
        var buf = [UInt8](repeating: 0, count: 16384)
        var requestLine: Data?

        while requestLine == nil {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            let frames = framer.append(Data(bytes: buf, count: n))
            if let first = frames.first {
                requestLine = first
            }
        }

        guard let line = requestLine else { return }

        let request: IPCRequest
        do {
            request = try JSONDecoder().decode(IPCRequest.self, from: line)
        } catch {
            writeResponse(IPCResponse.failure("Malformed IPC request: \(error.localizedDescription)"), to: fd)
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var response: IPCResponse = .failure("Internal error") }
        let box = Box()

        Task {
            box.response = await self.sessionManager.handle(request)
            semaphore.signal()
            if request.kind == .shutdown {
                await self.stop()
            }
        }
        semaphore.wait()

        writeResponse(box.response, to: fd)
    }

    private func writeResponse(_ response: IPCResponse, to fd: Int32) {
        guard let line = try? PiJSONLFramer.encodeLine(response) else { return }
        _ = writeAll(fd: fd, data: line)
    }
}

/// Fast synchronous Unix-socket IPC client used by `alfred-pi ui` and `alfred-pi pulse`.
public struct IPCClient: Sendable {
    private let paths: RuntimePaths

    public init(paths: RuntimePaths = RuntimePaths()) {
        self.paths = paths
    }

    public func send(_ request: IPCRequest, timeoutSeconds: Double = 15.0) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCError.syscallFailed("socket", errno)
        }
        defer { Darwin.close(fd) }

        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
        )
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = try makeSockAddrUn(path: paths.socketURL.path)
        let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            let err = errno
            if err == ENOENT || err == ECONNREFUSED {
                throw IPCError.daemonUnavailable
            }
            throw IPCError.syscallFailed("connect", err)
        }

        let payload = try PiJSONLFramer.encodeLine(request)
        guard writeAll(fd: fd, data: payload) else {
            throw IPCError.syscallFailed("write", errno)
        }

        var framer = PiJSONLFramer()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw IPCError.syscallFailed("read", errno)
            }
            if n == 0 {
                if let tail = framer.flush() {
                    return try JSONDecoder().decode(IPCResponse.self, from: tail)
                }
                throw IPCError.emptyResponse
            }
            let frames = framer.append(Data(bytes: buf, count: n))
            if let first = frames.first {
                return try JSONDecoder().decode(IPCResponse.self, from: first)
            }
        }
    }

    /// Sends a request, automatically spawning a detached `alfred-pi daemon` if not yet running.
    public func sendEnsuringDaemon(
        _ request: IPCRequest,
        executablePath: String,
        timeoutSeconds: Double = 15.0
    ) throws -> IPCResponse {
        do {
            return try send(request, timeoutSeconds: timeoutSeconds)
        } catch IPCError.daemonUnavailable {
            try spawnDetachedDaemon(executablePath: executablePath)
            // Poll briefly until Unix socket accepts connections (~20-120ms typical)
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                usleep(25_000)
                if let resp = try? send(request, timeoutSeconds: timeoutSeconds) {
                    return resp
                }
            }
            throw IPCError.daemonUnavailable
        }
    }

    private func spawnDetachedDaemon(executablePath: String) throws {
        try paths.ensureSupportDirectoryExists()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["daemon", "--data-dir", paths.supportDirectory.path]
        proc.environment = PiBinaryResolver.enrichedEnvironment()

        // Redirect daemon stdout/stderr to daemon.log so parent Alfred UI process never blocks waiting on inherited pipes
        if !FileManager.default.fileExists(atPath: paths.logURL.path) {
            FileManager.default.createFile(atPath: paths.logURL.path, contents: nil)
        }
        let devNull = FileHandle(forReadingAtPath: "/dev/null")
        let logHandle = try? FileHandle(forWritingTo: paths.logURL)
        logHandle?.seekToEndOfFile()

        proc.standardInput = devNull
        proc.standardOutput = logHandle ?? FileHandle(forWritingAtPath: "/dev/null")
        proc.standardError = logHandle ?? FileHandle(forWritingAtPath: "/dev/null")

        try proc.run()
    }
}

// MARK: - Low-level Socket Helpers

private func makeSockAddrUn(path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxLen else {
        throw IPCError.socketPathTooLong(path)
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (idx, byte) in pathBytes.enumerated() {
            rawBuf[idx] = byte
        }
    }
    return addr
}

private func writeAll(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { rawPtr in
        guard let base = rawPtr.baseAddress else { return true }
        var total = 0
        while total < data.count {
            let written = Darwin.write(fd, base.advanced(by: total), data.count - total)
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            total += written
        }
        return true
    }
}
