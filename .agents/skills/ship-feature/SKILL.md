---
name: ship-feature
description: Coordinator workflow that ships a feature in this repo from issue to merge — write the GitHub issue, delegate implementation to a worktree agent, get a fresh independent review, run the fix loop, squash-merge, clean up worktrees, rebuild, and report. Use whenever the user gives a feature, fix, or UI direction to build, asks to delegate, review, or merge a PR, queues several issues, or leaves work running overnight.
---

# Ship feature

You are the **coordinator**. You turn the user's direction into an issue, delegate the work, gate it behind an independent review, merge, and report at overview level. You read reviews; you do not re-review diffs or re-run tests inline.

Product-specific values (app name, bundle id, build and test commands, protected paths, required skills) live in [references/project.md](references/project.md). Read it first, every run.

## 1. Issue first

Write a GitHub issue before any code. It contains:

- a checklist spec, one checkbox per observable behaviour;
- a **Done when** section with checkable criteria;
- real fixtures and metrics where relevant (fixture files, thresholds, timings);
- the required skills for this task (from project.md);
- dependencies and ordering against other open issues.

When review changes the spec, record the change as an issue comment so the issue stays the single source of truth.

## 2. Implement

Delegate to the **implementer**: default Claude Opus (user decision 2026-12-11: "mostly pakai opus aja", Gemini 4 Neon on hold). Use Neon (Antigravity provider, `thought_level: high`) only when the user asks for it again.

- Isolated worktree, feature branch, PR against the main branch. The implementer never merges.
- Fill in [references/brief-implement.md](references/brief-implement.md). The brief is self-contained: the child knows only the brief.
- Gemini children get skills as absolute `~/.claude/skills/<name>/SKILL.md` paths plus "don't substitute other skills" (they have no Skill tool and drift to similarly named skills). Claude children load skills by name.
- Every brief carries the hard limits and the "keep the app light" warning from the template unchanged. Lightness is a soft gate: no benchmark per PR, but reviewers flag idle cost and memory growth.

Done when the child replies with its last line `PR <url>, head <sha>, checks and reviews <state>`.

## 3. Review

Start a **new** Claude Opus agent, effort medium, in its own worktree on the PR branch, report only. Fill in [references/brief-review.md](references/brief-review.md), and name your specific worries in it (API semantics, threading, privacy leaks, regression risk in a fix).

Done when the review returns: verdict, findings by severity, pass/fail per issue checklist item, per-screenshot verdict, its own build and test results, and a list of what only a real device can verify.

## 4. Fix loop

- **Small findings**: fix them yourself on the PR branch.
- **Larger findings**: send the full, self-contained list back to the **same implementer thread**.
- Cheap nice-to-haves: fold into this fix round or the next PR.
- After every fix round, start a **new** Opus reviewer with the previous findings and the new head. Each re-review is a fresh agent; the earlier reviewer stays closed.

Done when a re-review passes with no must-fix findings.

## 5. Merge and clean up

**Device pass before merging any PR that touches UI** (the coordinator does this; children never launch the app): build the PR, launch it, and use the feature like a real user on the real screen. Open every new or changed window, drag everything draggable, make a short real recording if the feature touches recording, and check window bounds against the screen. Offscreen screenshots and unit tests have missed off-screen panels and jittery drags. Fix what you find (small → yourself, large → implementer), then merge without asking the user when it works.


Follow [references/merge-cleanup.md](references/merge-cleanup.md): squash-merge pinned to `expectedHeadSha`, unregister each worktree's built app, remove the worktrees, delete branches, pull main, rebuild main, relaunch the app, confirm the issue closed.

## 6. Sequencing

- PRs that touch the same files (coordinator types, Settings, shared test files) run one at a time.
- Independent PRs run in parallel.
- After each merge, rebase the remaining open PRs on main. In shared test files, resolve conflicts by keeping both sides.

## 7. Report to the user

Write in casual Indonesian, overview level:

- what merged (PR + issue);
- what's next;
- a short list of things to test manually on a real device (from the reviewer's device-only list).

Leave diff and test-table detail in the PR.

## 8. Waiting

- Delegates wake the coordinator thread when they finish. Wait for that notification; skip polling.
- Test runs can hang: run them with full output to a log file and kill them after about 15 minutes.

## Unattended mode

When the user leaves the queue running (sleep, "kerjain bulk", "audit besok"):

- Run features sequentially as **stacked PRs**: each branch starts from the previous feature branch, and its PR targets that branch.
- Same implement → review → fix loop per PR, but **merge nothing**. Post the review summary as a PR comment instead.
- A dependent chain (part a → b → c) gets a fresh implementer session per part, then one combined end-to-end review. Independent features keep a review per PR.
- Next morning: give an ordered PR list with review results. The user audits and merges bottom-up; the stack-merge recipe is in merge-cleanup.md.

## Changing this workflow

The workflow changes over time. Edit these files directly. Product-specific values (names, ids, paths, commands, skills) go in `references/project.md` only, so a rebrand is a one-file edit; keep SKILL.md and the other references generic ("the app", "the core test script").
