# Cloud Agent HQ — todo.md

Handoff board. Newest section on top.

---

## 2026-12-10 — Pipeline brought to life: real PR, real review

**Status: the core loop works end to end, and so does the safety half.**

The proof, in order:

| Step | Evidence |
|---|---|
| Task dispatched from Hermes | `scripts/dispatch-task.py dispatch` → tracking issue #15 |
| Worker ran in CI | run `48401657131`, worker job **success** |
| Agent implemented the change | report: `changes: ["test-cloud-agent-ci.txt"]`, verification **passed** |
| Committed on a dedicated branch | `cloud-agent/chimthuwu-gamevolley-20261210-074706-efb165` |
| Pushed and opened a PR | report: `status: success`, PR `Chimthuwu/GameVolley#3` |
| Independent review ran | run `48418027405`, decision **approve** |
| Review posted to the PR | PR #3 carries the review with findings |
| Tracking issue updated | #15 labelled `status:success`, `status:reviewed` |

Cost: **$0** - GitHub's public-repo Actions minutes and a local Ollama model. The
runner never receives a model credential.

### What changed (all committed and pushed)

| Area | Change |
|---|---|
| `workers/opencode/adapter.sh` | Rewritten: parses the task contract, runs the agent, runs verification commands, commits on `cloud-agent/<task-id>`, pushes, opens the PR, writes a schema-shaped report. Never pushes the base branch. |
| `workers/opencode/review-adapter.sh` | Real diff review with a schema-shaped report. Fetches the PR diff *before* stripping GitHub tokens. |
| `.github/workflows/worker-opencode.yml` | Valid workflow: dispatch inputs, PAT-based clone, Ollama setup, report upload, review dispatch, issue update. |
| `.github/workflows/review-pr.yml` | Rewritten as `workflow_dispatch` only. GitHub expressions cannot call `.split()`, so owner/name are explicit inputs. |
| `.github/workflows/dispatch-task.yml` | Rewritten: task JSON travels as an env var (it used to be spliced into JavaScript and broke the script), missing labels are created, concurrency group uses the short task id. |
| `.github/workflows/worker-codex.yml` | Declared the missing `task_json` input; uses the PAT instead of `GITHUB_TOKEN`. |
| 14 dead probe workflows | Deleted. |
| `registry/`, `workers/opencode/config.yaml` | Default model is now `ollama/qwen3.5-ci:latest`. |

### The bugs that actually stopped it (all found by running it, not by reading it)

1. **Concurrency group over GitHub's 400-character limit.** The group embedded the
   whole task JSON, so every dispatch failed at plan time with zero jobs.
2. **Task JSON spliced into JavaScript.** `JSON.parse("${{ ... }}")` broke the script
   (`SyntaxError: missing ) after argument list`). The payload now travels as an
   environment variable and is read from disk.
3. **Wrong CLI package.** CI installed `opencode-ai@latest` (the legacy package); the
   modern CLI is `@opencode/cli@latest`. The old build printed its help text and
   exited 1 on `--archived`.
4. **A stale API key.** `OPENCODE_GO_API_KEY` returned `Invalid credential`. The free
   models turned out to work with **no credential at all**, so the runner now receives
   no model secret whatsoever.
5. **Ollama's default context window is 4k.** The agent died with "the prompt is
   longer than the context length". Fixed with `num_ctx 32768` and
   `OLLAMA_CONTEXT_LENGTH=32768`.
6. **No git identity on the runner.** The agent's work was correct but the commit
   failed with "Please tell me who you are" (exit 128). The adapter now sets the bot
   identity when git has none.
7. **The adapter pushed to the base branch.** It committed on whatever branch was
   checked out - which would have bypassed review entirely. It now creates
   `cloud-agent/<task-id>` and refuses to push the base branch.
8. **The report was written inside the target repo**, so it was committed with the
   work. Report paths are now absolute and outside the repository.

### The last three bugs (all found by running it)

9. **The repo's `CLOUD_AGENT_HQ_PAT` secret was dead.** Cloning a *public* target
   still succeeds with a broken token, so the failure only surfaced later as
   `Invalid username or token` on the push. The secret now holds the working
   `gh` credential, and the workflow reports `pat-auth-status` on every run.
10. **The review workflow posted with its own `GITHUB_TOKEN`**, which cannot write
    to the target repository (403 `Resource not accessible by integration`). It
    posts with the PAT now.
11. **The reviewer's inline `python3 -c` parser was mangled by bash quoting** (a
    single quote in the script ended the quoted string early), and the adapter
    silently ignored the workflow's `OPENCODE_MODEL`, falling back to a 4k-context
    model. The parser now lives in a file, and the reviewer uses a right-sized
    8k-context model.

### Still open

- [x] ~~Close the proof PRs.~~ PRs #1 (local dry run) and #2 (harness stub) are
      closed; **PR #3 is the live proof** and can be closed whenever you like.
- [x] ~~Install the Hermes `/cloud` commands.~~ The skill is installed at
      `Z:/HERMES/.hermes/skills/cloud-agent-hq/` with the dispatch script bundled.
- [x] ~~Exercise the review workflow.~~ It ran, approved, and posted to the PR.
- [x] ~~Clean up the stale tracking issues.~~ Issues #1–#14 are closed; #15 is the
      live task with `status:success` + `status:reviewed`.
- [ ] **Gemini and Claude workers remain stubs** (`exit 1`).
- [ ] **Codex worker has never been executed** - its adapter is complete but untested.
- [ ] **The agent is slow on CI runners** (CPU-only Ollama): ~20 minutes for the
      worker and ~17 minutes for the reviewer, even for a one-file change. A
      larger model, a GPU runner, or a smaller prompt would be faster.
- [ ] **Private target repositories** still need a PAT with access to each one.

### Environment notes worth keeping

- `opencode` on Windows: the MSYS bash shim rewrites `$PWD` to `/z/...`, which the
  native binary cannot `chdir` into. Run the native `opencode.exe`, or set
  `OPENCODE_BIN`.
- Native Windows binaries cannot open MSYS paths (`/z/...`) - pass native paths.
- Ollama model ids need an explicit tag (`ollama/qwen3.5-ci:latest`), otherwise opencode
  reports "Model unavailable".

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
