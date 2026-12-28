# AIStatusMonitor v2

Floating macOS panel showing live status of Codex (ChatGPT desktop, Codex
view), Antigravity, and Muse sessions: 等你处理 (red) / 运行中 (yellow) /
已完成未看 (green). Single-file Swift/AppKit app, light theme, width 300
(compact 264), max 4 rows + overflow, app icons, minute-granularity elapsed,
unread-completed semantics with clear-all, sounds, collapsed capsule with
red/yellow/green counts, hover-to-expand (right-click 悬停展开 toggle,
default on; click expands and pins, hover-leave collapses after 0.6s),
right-click menu (忽略这一行 / 悬停展开 / 固定展开 / 紧凑模式 / 静音 / 设置… / 关于 / 退出),
running rows show the current tool/action （跑命令中 / 改文件中 / 搜索中 …),
draggable
always-on-top panel with persisted position.

## Why v2

v1 reconstructed state from hook events. Missing events (Antigravity approval
dialogs emit no hook; Muse self-reports are voluntary) forced guessing and a
stream of patches. v2 reads each app's own native local state instead — the
source of truth — so approval/question/completion states are exact, titles
and previews come from the same place, and internal/subagent threads are
filtered by the apps' own metadata.

## Architecture

```
CodexMonitor        ~/.codex/state_*.sqlite (threads) + rollout-*.jsonl tails
AntigravityMonitor  ~/.gemini/antigravity/conversation_summaries.db
                    + brain/<id>/.system_generated/logs/transcript.jsonl
MuseMonitor         ~/.ai-status-probe/muse-events.jsonl (self-reports)
        \           |           /
         ObservedConversation (unified model)
                    |
         StateStore.reconcile  (baseline + acknowledged/dismissed stamps,
                                persisted to ~/.ai-status-probe/v2-state.json)
                    |
         [TaskItem] -> AppKit panel (poll 1.5s on background queue)
```

- **Codex**: threads table (archived/subagent filtered in SQL) for title,
  project, updated time; rollout tail parsed for task_started/task_complete,
  pending `request_user_input*`/approval events, active work, 3s completion
  settle window, and last assistant message as preview. Click opens
  `codex://threads/<id>`.
- **Antigravity**: conversation_summaries rows (root conversations only);
  waiting state decoded from `raw_summary` protobuf `waiting_steps`
  (field 8) for both root and subagent conversations, plus transcript tail
  checks (`ask_question`, plan feedback, WAITING/APPROVAL). Title/preview
  from DB columns. Click activates the app (exact jump would need
  Accessibility permission — deliberately not used).
- **Muse**: Muse has no local state store or hook, so this adapter parses
  the metadata-only self-report file Muse appends to
  (`UserPromptSubmit` / `PermissionRequest` / `PreToolUse`
  `request_user_input` / `Stop` / `Interrupt` / `SessionEnd`, last 2h).
  Click activates the Muse app (`hatch://thread/<uuid>` was tested
  2026-12-28 and does not open the chat on macOS).
- **StateStore**: green (completed-unread) shows only if completed after the
  persisted baseline or the session was seen active, and not yet
  acknowledged; red can be dismissed per stamp. First launch seeds the
  baseline 2 hours in the past (matching v1's unread window) instead of
  "now", so currently-unread items still show; historical items older than
  that never flood in. Stamps prune after 30 days.
- Sounds: Ping on transition to 等你处理， Glass on running → completed.
  No sound on first poll. Mute persisted.

## Privacy

Local read-only files only. SQLite databases are opened
`SQLITE_OPEN_READONLY` with `PRAGMA query_only = ON` (with an
`immutable=1` URI fallback for WAL checkpoint races); transcript/rollout
files are tail-read. No network, no Accessibility, no screen capture, no
telemetry. The only writes are `~/.ai-status-probe/v2-state.json` and
UserDefaults UI prefs (position/collapsed + settings window options).

## Settings

Header gear button or right-click 设置… opens a settings window (single
instance, light). All options persist in UserDefaults and apply live:
which apps to show (Codex/Antigravity/Muse), max rows 2–8 (default 4),
window width 260/300/340 (default 300, compact = width−36), compact mode,
hover-to-expand, sound master + per-type （等你处理 / 完成） toggles, preview
line on/off (off shrinks row height), current-tool label on/off, poll
interval 1/1.5/3/5s (default 1.5), completed-unread retention
30min/2h/never (default 2h), and launch-at-login via `SMAppService`
(reflects actual registration status; needs .app bundle form).

## Build

```sh
./build-app.sh            # builds AIStatusMonitor.app (ad-hoc signed)
./build-app.sh --install  # also copies to /Applications
# or bare binary:
swiftc -O -target arm64-apple-macos13.0 -lsqlite3 -o AIStatusMonitor main.swift
```

Bundle id `com.zh.aistatusmonitor`, `LSUIElement` (no Dock icon), min
macOS 13. The auto-update channel rebuilds the single file into the
existing bundle, so settings code stays single-file compatible.

`-lsqlite3` links the system SQLite3 C library used via `import SQLite3`
(available with Xcode Command Line Tools). macOS 13+ APIs only, no SwiftUI.

## Attribution

Core models and monitors (TaskItem/PersistedState, SQLiteReader,
TailFileReader, DateParsing, AntigravityMonitor, CodexMonitor, StateStore)
are adapted from **AITrafficLight** (https://github.com/Wuyf5275/AITrafficLight),
MIT License, Copyright (c) 2026 AITrafficLight Contributors. Changes: Claude
Code adapter replaced with the Muse self-report adapter, preview field added
(Codex last assistant message / Antigravity DB preview), state file moved to
`~/.ai-status-probe/v2-state.json`, baseline seeded 2h back, UI replaced with
the v1 light panel. The MIT license text applies to the adapted portions;
keep this attribution when redistributing.

## Known limits

- Muse coverage depends on voluntary self-reporting; a session that never
  reports is invisible, and a missed Stop leaves a row until the 30-minute
  stale cutoff. A scheduled sync from Muse's execution records is the
  planned fallback if misses recur.
- Antigravity/Codex state schemas are undocumented local formats; an app
  update can change columns/fields. Adapters fail soft (empty/cached
  results) rather than crash.
- Antigravity and Muse rows activate the app only; no exact-session jump.
- Codex cloud threads are not covered (would need Accessibility).
