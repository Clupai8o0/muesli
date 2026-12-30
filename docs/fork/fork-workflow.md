# Fork workflow

Keep upstream history easy to update, put Sam's integration work on `fork/main`, and make each change on a small topic branch.
These are workflow instructions; this documentation task did not fetch, switch branches, commit, or push.

## Remotes and branches

The checkout currently has:

| Name | URL / purpose |
|---|---|
| `origin` | `https://github.com/Clupai8o0/muesli.git` — Sam's fork |
| `upstream` | `https://github.com/Muesli-HQ/muesli.git` — shared project |
| `main` | Keep as the upstream baseline where possible |
| `fork/main` | Proposed persistent branch combining that baseline with reviewed fork changes |
| `fork/docs/<topic>`, `fork/fix/<topic>`, `fork/feat/<topic>` | Short-lived branches based on `fork/main` |

Inspect before changing anything:

```bash
git status --short
git remote -v
git remote get-url upstream
```

If `upstream` is absent in another clone, add it once with `git remote add upstream https://github.com/Muesli-HQ/muesli.git`.
Check the URLs rather than assuming that `origin` is upstream.

## Sync procedure

Check active sessions and worktrees first; branch switches affect every session in the same worktree, and Git cannot check out one branch in two worktrees.
Use a clean dedicated worktree for integration, and do not stash a shared working tree.

```bash
git fetch origin
git fetch upstream
git worktree list
```

If local `fork/main` is absent but `origin/fork/main` exists, preserve the established fork history by creating its local tracking branch/worktree:

```bash
git worktree add --track -b fork/main ../muesli-worktrees/fork-sync origin/fork/main
```

Only when neither local nor remote `fork/main` exists, create the fork's first integration branch/worktree from the current baseline; save any wanted uncommitted changes separately first, since they are not copied:

```bash
git worktree add -b fork/main ../muesli-worktrees/fork-sync main
```

On later runs, use that existing worktree after coordinating with its owner; if `fork/main` exists but is not checked out anywhere, attach it with `git worktree add ../muesli-worktrees/fork-sync fork/main`.
If `origin/fork/main` has advanced, reconcile it there first (`git merge --ff-only origin/fork/main` for a fast-forward); coordinate and merge deliberately if both sides have new commits.
Then integrate upstream directly without needing to switch the primary worktree's `main`:

```bash
git -C ../muesli-worktrees/fork-sync merge upstream/main
```

Optionally update baseline `main` with `git merge --ff-only upstream/main` from the clean worktree that already owns it.
If that refuses because `main` has fork commits, preserve them and reconcile on the integration branch; do not reset, force-push, or discard work to make the command succeed.
Resolve conflicts by preserving upstream behavior and reapplying only the intended fork change, then rerun the checks appropriate to the affected files.
Do not rebase an integration branch that other agents have based work on.

## Make one change

```bash
git worktree add -b fork/docs/onboarding ../muesli-worktrees/fork-docs fork/main
```

Prefer a separate worktree per coding task and a separate A/B/C dev lane per simultaneous app test; follow the existing [cache/lane rules](../../AGENTS.md#build-artifacts-and-worktrees).
Keep fork docs in `docs/fork/` and keep the pointer at the top of `AGENTS.md` short.
Link upstream guides rather than copying them; put broadly useful fixes in separate commits so they can be proposed upstream without Sam-specific policy.
For app changes, use focused commits and explicit settings where appropriate instead of renaming app identities or applying broad formatting changes.

Before a future commit/PR:

- Review the diff and run the relevant checks; documentation-only changes do not require an app rebuild.
- Keep local handoffs, `Context/`, credentials, recordings, transcripts, databases, downloaded models, and generated build artifacts out of the commit.
- Follow [CONTRIBUTING's DCO](../../CONTRIBUTING.md#developer-certificate-of-origin): use `git commit --signoff` and verify the author-matching trailer; preserve others' authorship.
- Push only the intended branch to `origin` after review; proposing an upstream PR is a separate action.

CI uses GitHub-hosted runners by default; a routine fork change is not authorization for paid `ci:blacksmith` acceleration.
