# Project values

The only file in this skill that names the product. Update it on a rebrand or when a command changes.

## Identity

| Key | Value |
|---|---|
| App name | MacSnap (native macOS menu bar capture app) |
| Bundle id | `com.choiruladamm.macsnap` |
| GitHub repo | `choiruladamm/macsnap` |
| Main branch | `main` |
| URL scheme | `macsnap://` (handled in `AppDelegate.application(_:open:)`; trigger features with `open macsnap://<command>`) |

## Platform

- macOS 15+ (`MACOSX_DEPLOYMENT_TARGET = 15.0`), Swift 6, default actor isolation `MainActor`.
- Debug builds sign automatically ("Apple Development", ad-hoc in worktrees). TCC grants (Screen Recording, Accessibility, Input Monitoring, Microphone) may drop on rebuild; device checks may need a re-grant by the user.

## Build

```bash
xcodebuild -project MacSnap.xcodeproj -scheme MacSnap -configuration Debug -derivedDataPath build build
```

Built app: `build/Build/Products/Debug/MacSnap.app` (relative to the checkout or worktree).

## Core tests

```bash
scripts/run-recording-core-tests.sh                     # unit + offline E2E
scripts/run-recording-core-tests.sh --benchmark         # + 60s 1080p60 memory/cancel benchmark
```

Offscreen screenshot flags (each takes an output dir, e.g. `docs/screenshots/<feature>`):
`--save-screenshots`, `--save-polish-screenshots`, `--save-editor-screenshots`, `--save-recording-start-screenshots`, `--save-clean-recordings-screenshots`. New UI work adds its own `--save-<feature>-screenshots` flag in `scripts/test-recording-core.swift` and writes light + dark PNGs.

- Harness source: `scripts/test-recording-core.swift`; the runner compiles listed app sources with `swiftc`, so new core files must be added to `scripts/run-recording-core-tests.sh`.
- Fixtures: `scripts/fixtures/recording/` (real recorded `.events.json` sidecars).
- PR screenshots live in `docs/screenshots/<feature>/` and are linked in the PR body via `?raw=true` blob URLs.

## Cleanup tools

lsregister:

```bash
/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
```

Relaunch main (from the main checkout), **through Finder**:

```bash
pkill -x MacSnap; osascript -e 'tell application "Finder" to open POSIX file "'"$PWD"'/build/Build/Products/Debug/MacSnap.app"'
```

Don't launch the app the user will test with plain `open` from an agent shell. The agent host counts it as the agent's process and SIGKILLs it when the agent session restarts (the log says `exited due to SIGKILL | sent by T3 Code`), so it looks like the app crashed mid-test. Plain `open` is fine for the coordinator's own short checks.

## Protected (never touch)

- Capture folder `~/Pictures/MacSnap`.
- The app's UserDefaults (`defaults` domain `com.choiruladamm.macsnap`).
- System Settings and permission prompts.

## Required skills

From issue #1 "Agent skills" (`gh issue view 1`). Gemini children get the path; Claude children load by name.

| Skill | Path | Use for |
|---|---|---|
| `swiftui-pro` | `~/.claude/skills/swiftui-pro/SKILL.md` | SwiftUI views; self-review with `references/swift.md` + `references/hygiene.md` |
| `swift-concurrency` | `~/.claude/skills/swift-concurrency/SKILL.md` | async/await, `nonisolated`, `Sendable`, Swift 6 errors |
| `verify-and-stop` | `~/.claude/skills/verify-and-stop/SKILL.md` | Final verification before commit / PR |
| `diagnosing-bugs` | `~/.claude/skills/diagnosing-bugs/SKILL.md` | Only when something breaks and the cause is unclear |
| `code-review` | `~/.claude/skills/code-review/SKILL.md` | Reviewer of any PR |
| `impeccable` | `~/.claude/skills/impeccable/SKILL.md` | Reviewer critique lens for UI PRs (skip its context script) |
| `mobilebuildmcp-cli` | `~/.claude/skills/mobilebuildmcp-cli/SKILL.md` | Optional; plain `xcodebuild` works too |

Defaults: implementer of UI work → `swiftui-pro`, `swift-concurrency`, `verify-and-stop`; non-UI → `swift-concurrency`, `verify-and-stop`. Reviewer → `code-review`, `swiftui-pro`, `swift-concurrency`, `verify-and-stop` (+ `impeccable` for UI).
