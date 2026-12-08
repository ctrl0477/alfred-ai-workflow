# Alfred AI Workflow — Pi Agent Frontend

A minimalist, native **Alfred 6** workflow powered by the **Alfred UI Toolkit** and a persistent Swift background daemon for the **[Pi Coding Agent](https://github.com/earendil-works/pi)** (`pi --mode rpc`).

## Features

- **Persistent Background Multi-Chat**: Run multiple Pi Agent sessions concurrently in the background—switch chats freely or close and reopen the window without interrupting active runs.
- **Minimalist Two-Pane Native UI**: Native macOS AppKit interface (`dataview` left sidebar + `markdownarea` transcript + composer + slim status strip) built with Alfred 6's `.alfredui` toolkit.
- **Full Pi Feature Support**:
  - Streaming responses, thinking/reasoning blocks, and live tool execution visibility
  - Mid-run steering (`Send` while running), queued follow-ups (`>> message`), and instant abort (`⌘.`)
  - Dynamic model & thinking level switching (`/model`, `/thinking`, `⌘⇧M`, `⌘⇧T`)
  - Context usage tracking, manual/auto compaction, and configurable context-limit thresholds
  - Session tree forking (`/fork`), HTML export (`/export`), renaming (`/rename`), and direct `!bash` execution
  - Native passthrough for Pi skills, prompt templates, extension slash commands, `@image` attachments, and interactive extension UI prompts
  - Shared `~/.pi/agent/sessions/` persistence—resume any Alfred chat in terminal `pi --resume`
- **Configurable in Alfred Settings**: Default provider/model, thinking level, auto-compaction & context limits, working directory, background worker pool cap, thinking/tool display verbosity, and custom `pi` binary path/flags.

## Requirements

- macOS 14+
- [Alfred 6](https://www.alfredapp.com/) with Powerpack
- [Pi Coding Agent](https://github.com/earendil-works/pi) (`pi` CLI) installed and authenticated
- Swift 6 / Xcode Command Line Tools (to build from source)

## Quick Start

```bash
# Run tests
swift test

# Build the native Swift binary and validate workflow manifests
./scripts/build.sh

# Install into Alfred 6 for local development
./scripts/install-dev.sh

# Verify Pi CLI resolution and RPC handshake
./workflow/ui.alfredui/bin/alfred-pi doctor
```

To create a shareable `.alfredworkflow` package:

```bash
./scripts/package.sh
```

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘N` | New chat |
| `⌘K` / `⌘L` | Focus composer |
| `⌘F` | Focus sidebar filter |
| `⌘.` | Abort active generation |
| `⌘⇧M` | Cycle model |
| `⌘⇧T` | Cycle thinking level |

## Composer Commands

- `/new [path]` — Start a new chat (optionally in a specific directory)
- `/cd <path>` — Change working directory for the active chat
- `/model [provider/id]` — List models or switch model
- `/thinking [level]` — Set thinking level (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`)
- `/compact [instructions]` — Compact current session context
- `/fork [entry]` — Fork the session tree
- `/rename <title>` — Rename the current chat
- `/attach <path>` or `@/path/to/image.png` — Attach an image
- `!command` — Execute a bash command directly in Pi
- `>> message` — Queue a follow-up message behind the active run
- Any other `/command` — Forwarded directly to Pi (skills, prompt templates, extensions)

## Bug Tracking & Contributing

Please report bugs via [GitHub Issues](https://github.com/ctrl0477/alfred-ai-workflow/issues) using the bug report template. See [AGENTS.md](AGENTS.md) for architecture details and project conventions.
