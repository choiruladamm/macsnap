# Implementer brief template

Fill every `<placeholder>` from the issue and project.md, then send the block as the whole task. The child sees nothing else, so inline what it needs.

---

You are implementing issue #<N> "<issue title>" in `<repo>` (<one-line description of the app>). Your checkout is an isolated git worktree; run everything from it.

**Load these skills first** <Gemini: "by reading each file; don't substitute other skills"> <Claude: "with the Skill tool">:
- <~/.claude/skills/<name>/SKILL.md or skill name>
- <…>
List the skills you loaded in the PR body.

**Context.** <What exists today, files and types to start from, prior PRs this builds on, decisions already made.>

**Spec** (from the issue; all items required):
- [ ] <checklist item>
- [ ] <…>

**Done when:**
- <checkable criterion, e.g. build clean, core tests pass, metric within threshold on fixture X>

**Fixtures / metrics:** <fixture paths in the repo, thresholds, timings>.

**Build and test:**
- Build: `<build command>`
- Core tests: `<core test command>`; run with full output to a log and kill after ~15 minutes if it hangs.
- Screenshots: add/use `<screenshot flag> docs/screenshots/<feature>` to render the new UI offscreen in light and dark mode.

**Keep the app light** (it's a selling point; no hard benchmark, but don't regress it):
- Nothing new runs while idle: no timers, polling, observers or capture sessions unless a feature is in use. Tear them down when it ends.
- Load heavy parts lazily (editors, pipelines, large views) and release them on close.
- Prefer native frameworks; no new dependency without a stated reason in the PR body.
- Watch memory in loops over frames or images (autoreleasepool, no unbounded caches).
- If the feature unavoidably adds idle cost or memory, say so in the PR body under **Performance**.

**Hard limits:**
- Don't launch the app.
- Don't open System Settings or trigger permission prompts.
- Don't touch the capture folder `<capture folder>` or the app's UserDefaults.
- Delete only files you created.
- Test data uses realistic neutral values (e.g. "Quarterly report", "Site Manager"), never tool or AI names.
- Never merge.

**Deliver:**
1. Branch `<feat/branch-name>` from `<base branch>`; conventional commits.
2. Open a PR against `<base branch>` titled `<type(scope): title>`. Body: summary, offscreen light + dark screenshots (table), accessibility notes (VoiceOver labels, Reduce Motion, Increase Contrast, keyboard), skills used, build + test results, `Closes #<N>`.
3. Your last line is exactly: `PR <url>, head <sha>, checks and reviews <state>`.
