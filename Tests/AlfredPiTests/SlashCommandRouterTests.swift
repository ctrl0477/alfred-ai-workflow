import Foundation
import Testing
@testable import AlfredPiCore
@testable import AlfredPiDaemon

@Suite("SlashCommandRouter")
struct SlashCommandRouterTests {
    @Test("Routes bash, follow-up, and workflow slash commands")
    func routesBuiltinCommands() {
        #expect(SlashCommandRouter.parse("!ls -la", cwd: "/tmp") == .bash(command: "ls -la"))
        #expect(SlashCommandRouter.parse("!!pwd", cwd: "/tmp") == .bash(command: "pwd"))
        #expect(SlashCommandRouter.parse(">> also run tests", cwd: "/tmp") == .followUp(message: "also run tests", images: []))
        #expect(SlashCommandRouter.parse("/new ~/code", cwd: "/tmp") == .newChat(cwd: "~/code"))
        #expect(SlashCommandRouter.parse("/cd /tmp", cwd: "/tmp") == .changeDirectory(path: "/tmp"))
        #expect(SlashCommandRouter.parse("/rename API Refactor", cwd: "/tmp") == .renameChat(title: "API Refactor"))
        #expect(SlashCommandRouter.parse("/model sonnet", cwd: "/tmp") == .model(query: "sonnet"))
        #expect(SlashCommandRouter.parse("/thinking high", cwd: "/tmp") == .thinking(arg: "high"))
        #expect(SlashCommandRouter.parse("/compact focus on API", cwd: "/tmp") == .compact(instructions: "focus on API"))
        #expect(SlashCommandRouter.parse("/fork 2", cwd: "/tmp") == .fork(arg: "2"))
        #expect(SlashCommandRouter.parse("/stats", cwd: "/tmp") == .stats)
        #expect(SlashCommandRouter.parse("/sessions", cwd: "/tmp") == .sessions)
        #expect(SlashCommandRouter.parse("/help", cwd: "/tmp") == .help)
    }

    @Test("Passes custom Pi extension and skill slash commands through as prompts")
    func passesThroughPiCommands() {
        #expect(
            SlashCommandRouter.parse("/skill:swift-review Sources/", cwd: "/tmp")
            == .prompt(message: "/skill:swift-review Sources/", images: [])
        )
        #expect(
            SlashCommandRouter.parse("/mcp status", cwd: "/tmp")
            == .prompt(message: "/mcp status", images: [])
        )
    }

    @Test("Extracts @image file attachments into base64 PiImageAttachment")
    func attachesImages() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let imgURL = tmpDir.appendingPathComponent("sample.png")
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47])
        try fakePNG.write(to: imgURL)

        let parsed = SlashCommandRouter.parse("Inspect @\(imgURL.path) please", cwd: tmpDir.path)
        guard case .prompt(let message, let images) = parsed else {
            Issue.record("Expected .prompt, got \(parsed)")
            return
        }
        #expect(message == "Inspect please")
        #expect(images.count == 1)
        #expect(images[0].mimeType == "image/png")
        #expect(images[0].data == fakePNG.base64EncodedString())
    }
}
