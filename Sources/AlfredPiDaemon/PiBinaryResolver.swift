import Foundation
import AlfredPiCore

/// Locates the `pi` CLI binary and constructs a complete `PATH` environment
/// so subprocesses work reliably even under Alfred's stripped default `PATH`.
public enum PiBinaryResolver {
    public struct Resolution: Sendable, Equatable {
        public let binaryPath: String
        public let environment: [String: String]

        public init(binaryPath: String, environment: [String: String]) {
            self.binaryPath = binaryPath
            self.environment = environment
        }
    }

    public static func resolve(
        config: WorkflowConfig,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Resolution? {
        let env = enrichedEnvironment(base: baseEnvironment)
        let fm = FileManager.default

        // 1. Explicit override via test/dev env var
        if let override = baseEnvironment["ALFRED_PI_BINARY"], !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return Resolution(binaryPath: expanded, environment: env)
            }
        }

        // 2. Explicit Alfred workflow configuration setting
        if !config.piBinaryPath.isEmpty {
            let expanded = (config.piBinaryPath as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return Resolution(binaryPath: expanded, environment: env)
            }
        }

        // 3. Search enriched PATH directories (covers ~/.local/bin, mise, homebrew, nvm, bun, volta)
        if let pathString = env["PATH"] {
            for dir in pathString.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("pi").path
                if fm.isExecutableFile(atPath: candidate) {
                    return Resolution(binaryPath: candidate, environment: env)
                }
            }
        }

        // 4. Direct check of ~/.pi/agent/bin/pi
        let piAgentBin = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/bin/pi").path
        if fm.isExecutableFile(atPath: piAgentBin) {
            return Resolution(binaryPath: piAgentBin, environment: env)
        }

        // 5. Fallback login shell probe
        if let probed = probeViaLoginShell(), fm.isExecutableFile(atPath: probed) {
            var updatedEnv = env
            let dir = URL(fileURLWithPath: probed).deletingLastPathComponent().path
            updatedEnv["PATH"] = prependUniquePath(dir, to: updatedEnv["PATH"] ?? "")
            return Resolution(binaryPath: probed, environment: updatedEnv)
        }

        return nil
    }

    /// Builds an environment dictionary with standard macOS developer toolchains on `PATH`.
    public static func enrichedEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        var candidates: [String] = [
            "\(home)/.local/bin",
            "\(home)/.pi/agent/bin",
            "\(home)/.local/share/mise/shims",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin",
            "\(home)/.npm-global/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin"
        ]

        // Include active mise node installs if present
        let miseNodeRoot = "\(home)/.local/share/mise/installs/node"
        if let entries = try? fm.contentsOfDirectory(atPath: miseNodeRoot) {
            for entry in entries.sorted().reversed() {
                candidates.append("\(miseNodeRoot)/\(entry)/bin")
            }
        }

        // Include newest nvm node install if present
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let entries = try? fm.contentsOfDirectory(atPath: nvmRoot) {
            for entry in entries.sorted().reversed() {
                candidates.append("\(nvmRoot)/\(entry)/bin")
            }
        }

        let existing = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)

        var seen = Set<String>()
        var merged: [String] = []
        for dir in candidates + existing {
            guard !dir.isEmpty, !seen.contains(dir) else { continue }
            var isDir: ObjCBool = false
            if existing.contains(dir) || (fm.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue) {
                seen.insert(dir)
                merged.append(dir)
            }
        }

        env["PATH"] = merged.joined(separator: ":")
        if env["HOME"] == nil {
            env["HOME"] = home
        }
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env
    }

    private static func prependUniquePath(_ dir: String, to path: String) -> String {
        let parts = path.split(separator: ":").map(String.init)
        if parts.contains(dir) { return path }
        return ([dir] + parts).joined(separator: ":")
    }

    private static func probeViaLoginShell() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", "command -v pi"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let result = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? nil : result
        } catch {
            return nil
        }
    }
}
