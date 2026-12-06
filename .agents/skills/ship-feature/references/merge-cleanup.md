# Merge + cleanup checklist

Commands, paths, and the bundle id come from project.md. Run from the main checkout.

## Merge

- [ ] Latest review passed with no must-fix findings; PR head equals the reviewed sha.
- [ ] Squash-merge with `expectedHeadSha: <reviewed sha>` (merge refuses if the head moved).

## Clean up (before starting the next task)

For every worktree of this task (implementer, reviewers, re-reviewers):

- [ ] Unregister its built app first, so stale registrations with the same bundle id stop hijacking the URL scheme:
      `<lsregister> -u <worktree>/<built app path>`
- [ ] `git worktree remove <worktree>` (add `--force` only for build output you created).

Then:

- [ ] Sweep stale registrations too (a reviewer may have deleted `build/` first, which leaves the registration behind; `open <scheme>://…` then silently goes nowhere):
      `<lsregister> -dump | grep -E '^path:.*<App>.app' ` → `<lsregister> -u <path>` for every path that isn't the main checkout's build, then `<lsregister> -f <main build app>`.
- [ ] Delete the local branch and the remote branch (`git push origin --delete <branch>` if the merge left it).
- [ ] `git worktree prune`.
- [ ] `git checkout <main branch> && git pull`.
- [ ] Rebuild main into the repo's `build/` with the build command.
- [ ] Relaunch the app from the main build (relaunch command in project.md).
- [ ] Confirm the issue closed (`gh issue view <N> --json state`); close it with a comment if `Closes #N` didn't.
- [ ] Rebase any remaining open PRs on main; in shared test files resolve conflicts by keeping both sides; build before pushing.

## Merging a stack (unattended mode)

Squash-merging breaks ancestry, so before squashing the next PR in a stack:

1. Retarget it to main.
2. If its branch already contains everything on main: `git merge -X ours origin/main`, then check `git diff <old head> HEAD` is empty.
3. For a sibling branch: `git diff <old base head> origin/main | git apply -3 --index`, then `git commit-tree $(git write-tree) -p HEAD -p origin/main`.
4. Always build before merging (an `-X ours` merge once duplicated a property line). No force push needed.
