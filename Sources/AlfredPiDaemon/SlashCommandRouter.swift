import Foundation
import AlfredPiCore

/// Parsed intent from the user's composer input.
public enum ComposerAction: Equatable, Sendable {
    case prompt(message: String, images: [PiImageAttachment])
    case followUp(message: String, images: [PiImageAttachment])
    case bash(command: String)
    case newChat(cwd: String?)
    case changeDirectory(path: String)
    case renameChat(title: String)
    case deleteChat
    case model(query: String?)
    case thinking(arg: String?)
    case toolVerbosity(arg: String?)
    case compact(instructions: String?)
    case fork(arg: String?)
    case exportHTML(path: String?)
    case stats
    case sessions
    case help
    case error(String)
}

/// Parses composer input into workflow meta-commands, bash commands, image attachments,
/// follow-ups, or Pi RPC prompts (including passthrough of all Pi extension/skill `/commands`).
public enum SlashCommandRouter {
    private static let supportedImageExtensions: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp"
    ]

    public static func parse(_ rawInput: String, cwd: String) -> ComposerAction {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .error("Message is empty.")
        }

        // Direct bash execution: !cmd or !!cmd
        if trimmed.hasPrefix("!") {
            let stripped = trimmed.hasPrefix("!!")
                ? String(trimmed.dropFirst(2))
                : String(trimmed.dropFirst(1))
            let cmd = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else {
                return .error("Usage: !<shell command>")
            }
            return .bash(command: cmd)
        }

        // Explicit follow-up queue: >> message
        if trimmed.hasPrefix(">>") {
            let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else {
                return .error("Usage: >> <follow-up message>")
            }
            let (cleanText, images, err) = extractImages(from: body, cwd: cwd)
            if let err { return .error(err) }
            return .followUp(message: cleanText, images: images)
        }

        // Workflow & Pi slash commands
        if trimmed.hasPrefix("/") {
            let split = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let cmd = String(split[0]).lowercased()
            let arg = split.count > 1 ? String(split[1]).trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let nonEmptyArg = (arg?.isEmpty == false) ? arg : nil

            switch cmd {
            case "/new":
                return .newChat(cwd: nonEmptyArg)
            case "/cd":
                guard let path = nonEmptyArg else {
                    return .error("Usage: /cd <directory>")
                }
                return .changeDirectory(path: path)
            case "/rename", "/name":
                guard let title = nonEmptyArg else {
                    return .error("Usage: /rename <new title>")
                }
                return .renameChat(title: title)
            case "/delete":
                return .deleteChat
            case "/model":
                return .model(query: nonEmptyArg)
            case "/thinking":
                return .thinking(arg: nonEmptyArg)
            case "/tools":
                return .toolVerbosity(arg: nonEmptyArg)
            case "/compact":
                return .compact(instructions: nonEmptyArg)
            case "/fork":
                return .fork(arg: nonEmptyArg)
            case "/export":
                return .exportHTML(path: nonEmptyArg)
            case "/stats":
                return .stats
            case "/sessions":
                return .sessions
            case "/help":
                return .help
            case "/attach":
                guard let rawPath = nonEmptyArg else {
                    return .error("Usage: /attach <image-path> [prompt]")
                }
                let parts = rawPath.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                let pathToken = String(parts[0])
                let message = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : "Describe this image."
                switch loadImage(path: pathToken, cwd: cwd) {
                case .success(let img):
                    return .prompt(message: message, images: [img])
                case .failure(let error):
                    return .error(error.localizedDescription)
                }
            default:
                // Forward all other slash commands directly to Pi (skills, prompt templates, extension commands)
                return .prompt(message: trimmed, images: [])
            }
        }

        // Normal prompt with optional @/path/to/image.png attachments
        let (cleanText, images, err) = extractImages(from: trimmed, cwd: cwd)
        if let err { return .error(err) }
        return .prompt(message: cleanText, images: images)
    }

    public static func helpMarkdown(piCommands: [PiSlashCommandInfo]) -> String {
        var lines: [String] = [
            "### Commands",
            "",
            "**Workflow**",
            "- `/new [dir]` — Create a new chat (optionally in a directory)",
            "- `/cd <dir>` — Switch working directory for this chat",
            "- `/rename <title>` — Rename current chat",
            "- `/delete` — Delete current chat",
            "- `/model [query]` — List available models or switch model",
            "- `/thinking [off|minimal|low|medium|high|xhigh|max|show|hide]` — Adjust reasoning depth or display",
            "- `/tools [minimal|compact|full]` — Set tool output verbosity",
            "- `/compact [instructions]` — Compact conversation context",
            "- `/fork [number]` — List forkable messages or fork session",
            "- `/export [path]` — Export session transcript to HTML",
            "- `/stats` — Show token usage, cost, and context percentage",
            "- `/sessions` — Discover and import terminal Pi sessions from `~/.pi/agent/sessions`",
            "- `/attach <image> [prompt]` or `@/path/to/image.png` — Attach an image",
            "- `!cmd` — Execute a bash command via Pi",
            "- `>> msg` — Queue a follow-up message behind the current run"
        ]

        if !piCommands.isEmpty {
            lines.append("")
            lines.append("**Pi Skills, Templates & Extensions**")
            for command in piCommands.sorted(by: { $0.name < $1.name }) {
                let desc = command.description.map { " — \($0)" } ?? ""
                let source = command.source.map { " (`\($0)`)" } ?? ""
                lines.append("- `/\(command.name)`\(desc)\(source)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func extractImages(
        from input: String,
        cwd: String
    ) -> (message: String, images: [PiImageAttachment], error: String?) {
        let tokens = input.split(separator: " ", omittingEmptySubsequences: false)
        var keptTokens: [Substring] = []
        var images: [PiImageAttachment] = []

        for token in tokens {
            guard token.hasPrefix("@"), token.count > 2 else {
                keptTokens.append(token)
                continue
            }
            let rawPath = String(token.dropFirst())
            let ext = URL(fileURLWithPath: rawPath).pathExtension.lowercased()
            guard supportedImageExtensions[ext] != nil else {
                // Keep non-image @mentions (e.g., @file.swift for Pi's own handling)
                keptTokens.append(token)
                continue
            }
            switch loadImage(path: rawPath, cwd: cwd) {
            case .success(let image):
                images.append(image)
            case .failure(let error):
                return (input, [], error.localizedDescription)
            }
        }

        let cleaned = keptTokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalMessage = cleaned.isEmpty && !images.isEmpty ? "Please inspect the attached image(s)." : cleaned
        return (finalMessage, images, nil)
    }

    private static func loadImage(path: String, cwd: String) -> Result<PiImageAttachment, ImageAttachError> {
        let expanded = (path as NSString).expandingTildeInPath
        let resolved: URL
        if expanded.hasPrefix("/") {
            resolved = URL(fileURLWithPath: expanded)
        } else {
            resolved = URL(fileURLWithPath: cwd).appendingPathComponent(expanded)
        }

        let ext = resolved.pathExtension.lowercased()
        guard let mime = supportedImageExtensions[ext] else {
            return .failure(.unsupportedType(ext))
        }
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            return .failure(.notFound(resolved.path))
        }
        do {
            let data = try Data(contentsOf: resolved)
            return .success(PiImageAttachment(data: data.base64EncodedString(), mimeType: mime))
        } catch {
            return .failure(.readFailed(resolved.path, error.localizedDescription))
        }
    }

    private enum ImageAttachError: LocalizedError {
        case unsupportedType(String)
        case notFound(String)
        case readFailed(String, String)

        var errorDescription: String? {
            switch self {
            case .unsupportedType(let ext):
                return "Unsupported image format '.\(ext)' (supported: png, jpg, jpeg, gif, webp)."
            case .notFound(let path):
                return "Image file not found: \(path)"
            case .readFailed(let path, let reason):
                return "Failed to read image '\(path)': \(reason)"
            }
        }
    }
}
