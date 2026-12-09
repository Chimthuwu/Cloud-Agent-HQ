# Cloud Agent HQ — todo.md

Handoff board. Newest section on top.

---

## 2026-12-10 — Audit: where this actually stands

**What this is:** Hermes (local control centre) dispatches a coding task → this repo's
GitHub Actions → an interchangeable coding worker (OpenCode / Codex / Gemini / Claude)
→ branch + PR on the target repo. $0/month on public repos. Built in one sitting
(2026-11-21, 45 commits, 10:46 → 12:58 AEDT), then idle for ~3 weeks.

**Repo state (verified):** public `github.com/Chimthuwu/Cloud-Agent-HQ`, 45 commits,
all on 2026-11-21. `origin/main` = `e1982c0`; local branch is `master` carrying the
same commit, working tree clean, no stashes, no other branches. Nothing was lost —
the work just stopped mid-debug.

### Status by layer

| Layer | State |
|---|---|
| Docs (7 files, ARCHITECTURE 20KB), `registry/*.yaml`, `schemas/*.json` | ✅ complete |
| `scripts/dispatch-task.py` (393 lines) → `dispatch-task.yml` → `createWorkflowDispatch` → `worker-*.yml` | ✅ complete, chain proven |
| `worker-codex.yml` + `workers/codex/adapter.sh` | ✅ built, **never executed** — only adapter that commits, pushes and opens a PR |
| `workers/gemini`, `workers/claude` adapters | ⚠️ stubs — write a "not yet implemented" report and `exit 1` |
| OpenCode worker | ❌ broken (see below) — was the only worker exercised in CI, never succeeded |
| `review-pr.yml` | ❌ invalid to GitHub; phantom 0-job failure on every push; no `pull_request` trigger |
| Hermes `/cloud` commands | ❌ never installed — `cloud-agent-hq-skill.md` has never been copied into `Z:/HERMES/.hermes/skills/` |
| 12 of the 20 workflow files | 🗑️ one-off debug probes (`worker-env-test`, `worker-checkout-test`, `worker-gh-clone-test`, …) — clutter, make "is it green?" unreadable |

### The three things that stopped it

1. **OpenCode in CI never authenticated.** All 6 invocation styles exited 1.
   Captured error (run `44852814532`):
   `Bad Request: bad request: the Copilot Integration Id header does not match the GitHub App that issued this installation access token`.
   Cause: `GITHUB_TOKEN` is exported to the whole job, and opencode v2.x auto-detects
   GitHub auth and takes the Copilot path with an installation token that isn't valid
   for it. Fix: don't export `GITHUB_TOKEN` to the opencode step (give the PAT to
   `git`/`gh` only) and pin `OPENCODE_MODEL` to a model the `OPENCODE_GO_API_KEY` can
   actually serve.
2. **`workers/opencode/adapter.sh` was deleted in the final commit** (`e1982c0`) while
   `worker-opencode-v2.yml` still calls it — so the OpenCode worker cannot run at all
   today (missing file). Recover with `git show 0cc5854:workers/opencode/adapter.sh`.
   Even that version was only a 6-method probe: it never committed, pushed or opened a PR,
   it wrote a `partial` report and stopped.
3. **`review-pr.yml` does not validate.** Every push produces a 0-job failed run
   ("This run likely failed because of a workflow file issue"). Independent review —
   the safety half of the design — has never run.

### Evidence

- 7 × `Worker - OpenCode v2` runs, all "success", each reporting `"status": "partial"`
  with `exit codes: 1=1, 2=1, 3=1, 4=1, 5=1, 6=1` (artifact `execution-report-test-037`).
- **0 PRs have ever existed** on GameVolley or anywhere (`gh pr list --state all` empty).
- Issues #1–#5 (`test-005/006/007/008/010`) still open. #1 is wrongly labelled
  `status:completed` + `status:pr-ready` by the success branch of the issue-update step
  even though no PR was created.
- Secrets present: `CLOUD_AGENT_HQ_PAT`, `OPENCODE_GO_API_KEY`, `OPENCODE_MODEL`.

### Local facts (2026-12-10)

- `opencode` v2.3.0 is installed and **works**: `opencode run "reply with exactly: PONG"`
  → `PONG` (model `muse-ember-1.1-free`). ⚠️ It must be launched with `PWD`/`OLDPWD`
  unset — git-bash exports `PWD=/z/...` and opencode does `chdir($PWD)`, failing with
  `Failed to change directory to /z/...`. Run it from a native cwd with a cleaned env.
- `codex` and `gemini` CLIs: not verified on this machine.

### Next, in order (cheap + certain first)

1. Restore `workers/opencode/adapter.sh` and rewrite it as a real worker: prompt from the
   task contract → run → `git add/commit/push` → `gh pr create` (copy the shape of
   `workers/codex/adapter.sh`, which already does all of this).
2. Fix the two OpenCode CI blockers (unset `GITHUB_TOKEN` for the invocation; valid
   `OPENCODE_MODEL`).
3. Delete the 12 probe workflows; keep `dispatch-task.yml`, `worker-*.yml`, `review-pr.yml`.
4. **One real end-to-end task** on GameVolley — `Create test-cloud-agent.txt with "Hello
   from Cloud Agent HQ"` — and confirm the PR exists. Then close issues #1–#5.
5. Rebuild `review-pr.yml` (add `pull_request`, fix the validation error) and prove one
   independent review on that PR.
6. First Codex run — the adapter is complete but has never been executed; it validates the
   worker abstraction with a second CLI.
7. Install the Hermes skill (`cloud-agent-hq-skill.md` → `Z:/HERMES/.hermes/skills/cloud-agent-hq/SKILL.md`)
   and wire `/cloud dispatch` to `scripts/dispatch-task.py`. If the command should exist in
   Discord, add it to `plugins/platforms/discord/discord_command_manifest.py` at the same
   time (slash-command persistence policy).
8. Then: gemini/claude adapters, private-repo minute-budget path, concurrency queue.

### Blocked / decisions

- Nothing externally blocked.
- Decision needed: should `/cloud` be a Discord slash command (→ manifest entry + repo
  backup) or Hermes-CLI-only?
