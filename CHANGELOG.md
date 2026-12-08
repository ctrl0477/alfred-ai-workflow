# Changelog

All notable changes to **Alfred AI Workflow** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- Streamlined the minimalist UI in `workflow/ui.alfredui/ui.json` by removing the Refresh (`import`), `+` (New Chat), Model, Thinking, and Compact toolbar buttons in favor of their slash commands (`/sessions`, `/new`, `/model`, `/thinking`, `/compact`) and root-level keyboard shortcuts (`⌘N`, `⌘⇧M`, `⌘⇧T`).

## [0.1.3] - 2026-12-08

### Changed
- Switched `alfred.workflow.userinterface.alfredui` to floating inline Alfred mode (`launchmode: 0` with `vitoclose: true` on keyword & Universal Action triggers and `movablebybackground: true`) so the UI floats natively inside Alfred's panel instead of spawning a standalone app window tiled by yabai.

### Fixed
- Avoided removing and recreating an already-valid workflow symlink in `scripts/install-dev.sh` so Alfred 6 never unloads the workflow during dev rebuilds.
- Removed redundant initial `data.src: []` on `sidebarList` in `ui.json` to match Alfred 6's `dataview` contract cleanly.

## [0.1.2] - 2026-12-08

### Fixed
- Wired keyword (`pi`), Hotkey, Universal Action, and External Trigger (`open`) directly to `alfred.workflow.userinterface.alfredui` (removing intermediate `Run Script` delay/failure point) and passing upstream input via `variablesconfig` `initial_prompt: args[0]`.
- Eliminated sidebar selection feedback loop by tracking `sidebarRevision` separately (`ui_sidebar_rev`) and making `selectChat` a true no-op when the chat is already active with no unread updates.
- Removed unverified `weight` keys from `ui.json` `font` blocks and added automatic Alfred 6 workflow reload (`reload workflow`) to `scripts/install-dev.sh`.

## [0.1.1] - 2026-12-08

### Fixed
- Fixed Alfred 6 UI window failing to open by switching `alfred.workflow.userinterface.alfredui` in `workflow/info.plist` to Alfred 6's required `path`, `launchmode`, and `stackview` keys (#1).
- Aligned `workflow/ui.alfredui/ui.json` and `AlfredUIActionBuilder` with Alfred 6's verified schema: `frameautosave`, `scriptenv: true` on `variablesconfig`, `launched` init trigger, `top`/`bottom`/`left`/`right`/`centre` border regions, native blurred glass two-pane styling with SF Symbols, dynamic `hidden` toggling for the Stop button and Extension UI prompt bar, and `dataview` `data.src` dot-notation updates (#1).
- Fixed `scripts/build.sh` to remove the previous binary before copying so Apple Silicon code-signature caching never invalidates rebuilt binaries in-place.

## [0.1.0] - 2026-12-08

### Added
- Repository foundation: Swift 6 package scaffold (`AlfredPiCore`, `AlfredPiDaemon`, `alfred-pi`), `AGENTS.md` (with `GEMINI.md` and `CLAUDE.md` symlinks), `README.md`, `.gitignore`, and GitHub bug report issue template.
- `AlfredPiCore`: `WorkflowConfig` (Alfred settings parser), strict LF-only `PiJSONLFramer`, Pi 1.8.0 RPC models, session & IPC models, minimalist `TranscriptRenderer`, and `AlfredUIActionBuilder` with adaptive pulse intervals.
- `AlfredPiDaemon`: `PiBinaryResolver` (handles Alfred's stripped PATH + mise/nvm/homebrew/local), FIFO-ordered `PiProcessWorker`, concurrent multi-chat `SessionManager` (native `~/.pi/agent/sessions` interop, LRU idle eviction, context-limit compaction/warning, extension UI bridge), `SlashCommandRouter`, and POSIX Unix-socket `DaemonServer` + `IPCClient`.
- `alfred-pi` unified CLI (`daemon`, `ui`, `pulse`, `ask`, `status`, `stop`, `doctor`) and 15 unit/integration tests with mock Pi RPC harness.
- Alfred 6 workflow (`workflow/info.plist`, `workflow/ui.alfredui/ui.json`, `workflow/icon.png`, UI bridge scripts) featuring a minimalist two-pane native UI (`dataview` sidebar + `markdownarea` transcript), keyboard shortcuts, keyword/hotkey/Universal Action triggers, and full Alfred Workflow Configuration settings (model, provider, reasoning level, auto-compaction, context limits, workspace, worker pool, display options).
- Build, packaging, and local dev-install automation (`scripts/build.sh`, `scripts/package.sh`, `scripts/install-dev.sh`).
