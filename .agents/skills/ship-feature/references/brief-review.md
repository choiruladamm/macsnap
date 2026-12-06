# Reviewer brief template

Always a **new** Claude Opus agent, effort medium, in its own worktree. For a re-review, also fill the "Previous round" block. Fill every `<placeholder>`.

---

Review PR #<P> "<title>" (head `<sha>`, branch `<branch>`) in `<repo>`, implementing issue #<N>. Your checkout is an isolated worktree on that branch. **Report only**: no merge, no push, no PR or issue comments.

**Load with the Skill tool:** `code-review`, `swiftui-pro`, `swift-concurrency`, `verify-and-stop`<, and `impeccable` as a critique lens for this UI PR; skip its context script>. Use context7 for Apple API docs whenever a claim depends on API semantics.

**Spec:** read the issue with `gh issue view <N> --comments` (comments hold spec amendments).

**My specific worries:**
- <e.g. does API X actually behave as the PR assumes?>
- <e.g. threading: is Y touched off the main actor?>
- <e.g. privacy: can Z leak user content into stored files?>
- <e.g. regression risk in the fix for …>

**Floating windows check** (always, for any new or changed panel): offscreen screenshots don't show where a window lands. Check that placement survives SwiftUI resizing the window after `setFrame` (AppKit keeps the top-left corner, so a panel that grows ends up off the bottom of the screen), that the panel is clamped to `visibleFrame`, and that it can still be dragged if the spec says so. Put "real on-screen position" in the device-only list.

**Lightness check** (soft: report as should-fix, not must-fix, unless it's a leak or runaway CPU): anything new running while idle (timers, polling, observers, capture sessions), heavy parts not loaded lazily or not released, new dependencies, unbounded caches or per-frame allocations.

**Previous round** (re-review only): findings were <list>; the fix is in `<old sha>..<new sha>`. Confirm each is fixed and nothing regressed.

**Do:**
1. Build: `<build command>`.
2. Core tests: `<core test command>` with full output to a log; kill after ~15 minutes if it hangs.
3. Check `git diff main...HEAD` on test files: no assertion removed, loosened, or skipped without a stated reason.
4. For risky logic, write your own small harness with your own test data and run it.
5. Open each screenshot in the PR and judge it.

**Hard limits:** don't launch the app; don't open System Settings or trigger permission prompts; don't touch `<capture folder>` or the app's UserDefaults; delete only files you created; test data uses realistic neutral values, never tool or AI names.

**Report:**
- Verdict: merge / fix first.
- Findings by severity (must-fix / should-fix / nice-to-have), each with file:line and a concrete failure scenario.
- Issue checklist: pass/fail per item.
- Per-screenshot verdict.
- Build + test results table (your runs).
- Device-only checks: what only a real device can verify.
- Skills loaded.
