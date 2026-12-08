# Changelog

All notable changes to **Alfred AI Workflow** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Repository foundation: Swift 6 package scaffold (`AlfredPiCore`, `AlfredPiDaemon`, `alfred-pi`), `AGENTS.md` (with `GEMINI.md` and `CLAUDE.md` symlinks), `README.md`, `.gitignore`, and GitHub bug report issue template.
- `AlfredPiCore`: `WorkflowConfig` (Alfred settings parser), strict LF-only `PiJSONLFramer`, Pi 1.8.0 RPC models, session & IPC models, minimalist `TranscriptRenderer`, and `AlfredUIActionBuilder` with adaptive pulse intervals.
- `AlfredPiDaemon`: `PiBinaryResolver` (handles Alfred's stripped PATH + mise/nvm/homebrew/local), FIFO-ordered `PiProcessWorker`, concurrent multi-chat `SessionManager` (native `~/.pi/agent/sessions` interop, LRU idle eviction, context-limit compaction/warning, extension UI bridge), `SlashCommandRouter`, and POSIX Unix-socket `DaemonServer` + `IPCClient`.
- `alfred-pi` unified CLI (`daemon`, `ui`, `pulse`, `ask`, `status`, `stop`, `doctor`) and 15 unit/integration tests with mock Pi RPC harness.
