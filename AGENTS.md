# AGENTS.md — Alfred AI Workflow (Pi Agent Frontend)

This file is the single source of truth for AI agents and human contributors working on **Alfred AI Workflow**. `GEMINI.md` and `CLAUDE.md` are symlinked directly to this file.

## Project Overview

An **Alfred 6** workflow built with the native **Alfred UI Toolkit** (`.alfredui` / `ui.json`) acting as a persistent, minimalist two-pane frontend for the **Pi Coding Agent** (`pi --mode rpc`).

- **Pure Native Alfred UI**: Two-pane `border` layout with a `dataview` left sidebar and `markdownarea` main chat pane (zero WebView overhead).
- **Persistent Background Daemon**: Single compiled Swift 6 binary (`alfred-pi`) serving both as a Unix-socket background daemon (`alfred-pi daemon`) and an ultra-fast (<5 ms) Alfred UI event/pulse bridge.
- **Concurrent Background Chats**: Each active chat runs its own `pi --mode rpc` subprocess managed by an actor-isolated worker pool (`SessionManager`), surviving chat switches and window close/reopen cycles.
- **Native Pi Session Interop**: Sessions persist in Pi's native `~/.pi/agent/sessions/` store alongside lightweight workflow metadata (`~/Library/Application Support/AlfredPi/metadata.json`) so chats seamlessly resume in terminal `pi --resume`.

## Project Rules (Non-Negotiable)

1. **Commit every change; push on stability.** Make small, atomic, well-described commits for every logical change. Push to `origin main` once builds and tests are green.
2. **Prioritise clear, maintainable code for future revisions.** Keep modules focused, strongly typed, and easy to follow. Avoid monolithic files and clever hacks.
3. **Keep the UI minimalist.** Native AppKit look and feel, generous breathing room, zero visual clutter. Expose power-user Pi features progressively via slash commands, keyboard shortcuts, and compact status indicators.
4. **Ensure responsiveness.** All IPC and pulse paths must be non-blocking and revision-gated (no-op when unchanged) with adaptive pulse intervals (`0.15s` streaming, `0.5s` background activity, `1.5s` idle).
5. **Track bugs via GitHub issues.** Log and reference bugs via GitHub Issues (`gh issue create` / `.github/ISSUE_TEMPLATE/bug_report.md`) and mention issue numbers in commits and `CHANGELOG.md`.
6. **Use `CHANGELOG.md` (Semantic Versioning).** Update `[Unreleased]` on notable changes following Keep a Changelog format (`MAJOR.MINOR.PATCH`).
7. **Maintain `AGENTS.md` (symlinked to `GEMINI.md` / `CLAUDE.md`).** Keep this document updated whenever architecture, commands, or conventions evolve.

## Architecture & Directory Layout

```text
.
├── AGENTS.md                       # Context & rules (canonical)
├── GEMINI.md -> AGENTS.md          # Symlink
├── CLAUDE.md -> AGENTS.md          # Symlink
├── CHANGELOG.md                    # Semantic versioning changelog
├── README.md                       # Setup & usage documentation
├── Package.swift                   # Swift 6 Package (macOS 14+)
├── Sources/
│   ├── AlfredPiCore/               # Pure models, config, strict JSONL framer, Markdown renderer, Alfred UI builders
│   ├── AlfredPiDaemon/             # Unix socket daemon, PiBinaryResolver, PiProcessWorker, SessionManager, SlashCommandRouter
│   └── alfred-pi/                  # Unified CLI executable (daemon, ui, pulse, ask, status, stop, doctor)
├── Tests/
│   └── AlfredPiTests/              # Unit & integration tests (including mock Pi RPC harness)
├── workflow/
│   ├── info.plist                  # Alfred 6 workflow manifest + userconfigurationconfig
│   ├── icon.png                    # Minimalist workflow icon
│   └── ui.alfredui/
│       ├── ui.json                 # Minimalist two-pane Alfred UI definition
│       └── bin/                    # Compiled release binary (gitignored; populated by scripts/build.sh)
└── scripts/
    ├── build.sh                    # Compile release binary, install into workflow bundle, validate JSON/plist
    ├── package.sh                  # Package dist/Alfred-AI-Pi-<version>.alfredworkflow
    └── install-dev.sh              # Build and symlink/install workflow into Alfred 6 for live testing
```

## Critical Technical Invariants

- **Strict JSONL Framing (`PiJSONLFramer`)**: Pi RPC uses LF (`0x0A`, `\n`) as the *sole* record delimiter. Never use line splitters that split on Unicode `U+2028` / `U+2029`, as those characters can appear inside JSON string payloads.
- **Alfred's Stripped `PATH` (`PiBinaryResolver`)**: Alfred launches scripts with minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`). Always resolve `pi` and its Node/Bun runtime across explicit settings, common locations (`~/.local/bin`, `~/.local/share/mise/shims`, `/opt/homebrew/bin`, `~/.nvm`, `~/.bun/bin`), and cached login-shell fallback.
- **Worker Pool Eviction**: `max_background_sessions` caps idle `pi --mode rpc` subprocesses via LRU eviction. **Never evict a chat whose status is `.running` or `.waitingUI`.**
- **Alfred UI Border Layout Regions**: Alfred 6 `border` layouts use `top`, `bottom`, `left`, `right`, and `centre` (British spelling for `centre`), with `constraints.size` for fixed pane widths/heights.
- **Alfred UI `info.plist` & `dataview` Contract**: `alfred.workflow.userinterface.alfredui` requires `path` (e.g. `ui.alfredui`), `launchmode` (`1` = external window, `0` = inline), and `stackview` (`false`). `dataview` dynamic updates must wrap cell objects under `data.src` using `uid` and dot-notation cell component keys (e.g., `titleLabel.text`), and `variablesconfig` entries must set `"scriptenv": true` to reach script subprocesses.

## Common Commands

```bash
# Run full unit & integration test suite
swift test

# Build release binary + validate ui.json and info.plist
./scripts/build.sh

# Package distributable .alfredworkflow archive
./scripts/package.sh

# Install/link workflow into Alfred 6 for local development
./scripts/install-dev.sh

# Check local Pi binary, RPC handshake, and daemon status
./workflow/ui.alfredui/bin/alfred-pi doctor
```
