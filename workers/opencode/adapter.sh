#!/usr/bin/env bash
# Cloud Agent HQ — OpenCode Worker Adapter
#
# Runs an OpenCode coding agent against the checked-out target repository,
# then commits, pushes and opens a pull request for the result.
#
# Usage: adapter.sh <task-json-file> <workspace-dir> <output-report-file>

set -uo pipefail

TASK_JSON_FILE="${1:-}"
WORKSPACE="${2:-}"
REPORT_OUTPUT="${3:-}"

if [[ -z "$TASK_JSON_FILE" || -z "$WORKSPACE" || -z "$REPORT_OUTPUT" ]]; then
    echo "Usage: $0 <task-json-file> <workspace-dir> <output-report-file>" >&2
    exit 1
fi

# Normalise MSYS-style paths (/z/folder) to native ones (Z:/folder): the native
# Windows binaries used here (jq, git, opencode) cannot open /z/... paths.
to_native_path() {
    local candidate="$1"
    if [[ "$candidate" =~ ^/([a-zA-Z])/(.*)$ ]]; then
        printf '%s:/%s' "${BASH_REMATCH[1]^^}" "${BASH_REMATCH[2]}"
    else
        printf '%s' "$candidate"
    fi
}
TASK_JSON_FILE="$(to_native_path "$TASK_JSON_FILE")"
WORKSPACE="$(to_native_path "$WORKSPACE")"
REPORT_OUTPUT="$(to_native_path "$REPORT_OUTPUT")"

if [[ ! -f "$TASK_JSON_FILE" ]]; then
    echo "Task file not found: $TASK_JSON_FILE" >&2
    exit 1
fi

TASK_ID=$(jq -r '.task_id // "unknown"' "$TASK_JSON_FILE")
REPOSITORY=$(jq -r '.repository // ""' "$TASK_JSON_FILE")
BASE_BRANCH=$(jq -r '.base_branch // "main"' "$TASK_JSON_FILE")
INSTRUCTIONS=$(jq -r '.instructions // ""' "$TASK_JSON_FILE")
VERIFICATION_CMDS=$(jq -c '.verification_commands // []' "$TASK_JSON_FILE")
TOOL_PERMISSIONS=$(jq -c '.tool_permissions // ["read","write","edit","bash","grep","glob"]' "$TASK_JSON_FILE")
ENV_VARS=$(jq -c '.environment_vars // {}' "$TASK_JSON_FILE")
TIMEOUT_MINUTES=$(jq -r '.timeout_minutes // 30' "$TASK_JSON_FILE")

START_TIME=$(date +%s)
STARTED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Resolve both paths to absolute BEFORE changing directory: a relative report
# path would be written inside the target repository and committed to it.
REPORT_FILE="$(cd "$(dirname "$REPORT_OUTPUT")" 2>/dev/null && pwd)/$(basename "$REPORT_OUTPUT")" || REPORT_FILE="$REPORT_OUTPUT"
REPORT_FILE="$(to_native_path "$REPORT_FILE")"
WORK_DIR="$(cd "$WORKSPACE" 2>/dev/null && pwd)" || WORK_DIR="$WORKSPACE"
cd "$WORK_DIR" || { echo "Cannot enter workspace $WORK_DIR" >&2; exit 1; }

# ---------------------------------------------------------------- report helpers

report_init() {
    cat > "$REPORT_FILE" <<EOF
{
  "task_id": "$TASK_ID",
  "worker_profile": "opencode",
  "status": "running",
  "branch": "",
  "pr_number": 0,
  "pr_url": "",
  "summary": "",
  "changes": [],
  "verification_results": {"commands_run": [], "passed": [], "failed": [], "output": ""},
  "errors": [],
  "warnings": [],
  "duration_seconds": 0,
  "tokens_used": {"input": 0, "output": 0, "total": 0},
  "metadata": {},
  "started_at": "$STARTED_AT",
  "completed_at": ""
}
EOF
}

report_append_array() { jq --arg k "$1" --arg v "$2" '.[$k] += [$v]' "$REPORT_FILE" > "$REPORT_FILE.tmp" && mv "$REPORT_FILE.tmp" "$REPORT_FILE"; }
report_update_string() { jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$REPORT_FILE" > "$REPORT_FILE.tmp" && mv "$REPORT_FILE.tmp" "$REPORT_FILE"; }

report_finalize() {
    local status="$1" summary="$2" branch="$3" pr_number="$4" pr_url="$5" changes_json="$6" verification_json="$7" errors_json="$8" warnings_json="$9" duration="${10}" metadata_json="${11}"
    local completed_at
    completed_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    jq -n --arg task_id "$TASK_ID" --arg worker_profile "opencode" --arg status "$status" \
      --arg branch "$branch" --argjson pr_number "$pr_number" --arg pr_url "$pr_url" --arg summary "$summary" \
      --argjson changes "$changes_json" --argjson verification_results "$verification_json" \
      --argjson errors "$errors_json" --argjson warnings "$warnings_json" --argjson duration_seconds "$duration" \
      --argjson tokens_used '{"input":0,"output":0,"total":0}' --argjson metadata "$metadata_json" \
      --arg started_at "$STARTED_AT" --arg completed_at "$completed_at" \
      '{task_id:$task_id, worker_profile:$worker_profile, status:$status, branch:$branch,
        pr_number:$pr_number, pr_url:$pr_url, summary:$summary, changes:$changes,
        verification_results:$verification_results, errors:$errors, warnings:$warnings,
        duration_seconds:$duration_seconds, tokens_used:$tokens_used, metadata:$metadata,
        started_at:$started_at, completed_at:$completed_at}' > "$REPORT_FILE"
}

report_init

# ---------------------------------------------------------------- environment

export OPENCODE_MODEL="${OPENCODE_MODEL:-ollama/qwen3.5-ci:latest}"

# CRITICAL 1: opencode auto-detects GitHub auth when a GitHub token is present
# and then takes the Copilot provider path, which fails in CI with
# "the CopilotIntegrationId header does not match the GitHub App that issued
# this installation access token". Strip every GitHub token from the agent's
# environment.
unset GITHUB_TOKEN GH_TOKEN GITHUB_ACTOR GITHUB_API_URL GITHUB_SERVER_URL GITHUB_GRAPHQL_URL

# CRITICAL 2: an invalid/stale API key makes opencode reject every request
# ("Error: Invalid credential"). The free models (opencode-go/muse-ember-1.1-free
# and friends) work without any credential, so the agent runs keyless and no
# secret is ever exposed to the agent process.
unset OPENCODE_API_KEY OPENCODE_GO_API_KEY

# Task-supplied environment variables
while IFS= read -r line; do
    [[ -n "$line" ]] && eval "$line"
done < <(echo "$ENV_VARS" | jq -r 'to_entries[] | "export \(.key)=\(.value)"')

echo "=== Cloud Agent HQ — OpenCode worker ==="
echo "Task:      $TASK_ID"
echo "Repository: $REPOSITORY"
echo "Branch:    $(git branch --show-current 2>/dev/null || echo '?')"
echo "Model:     $OPENCODE_MODEL"

# ---------------------------------------------------------------- prompt

REPO_INSTRUCTIONS=""
if [[ -n "${REPO_INSTRUCTIONS_FILE:-}" && -f "$REPO_INSTRUCTIONS_FILE" ]]; then
    REPO_INSTRUCTIONS=$(head -c 6000 "$REPO_INSTRUCTIONS_FILE")
elif [[ -n "${REPO_INSTRUCTIONS:-}" ]]; then
    REPO_INSTRUCTIONS=$(printf '%s' "$REPO_INSTRUCTIONS" | head -c 6000)
fi
PROMPT_FILE="$(mktemp)"
cat > "$PROMPT_FILE" <<EOF
You are a coding agent working inside the checked-out repository at $(pwd).

## Task
$INSTRUCTIONS

## Repository instructions (follow these)
$REPO_INSTRUCTIONS

## Rules
- Make the smallest set of changes that fully satisfies the task.
- Do NOT run \`git commit\`, \`git push\`, or open pull requests. The harness does that for you.
- Do NOT modify secrets, GitHub Actions workflows, or CI configuration unless the task explicitly asks for it.
- Do NOT delete existing tests or weaken existing behaviour to make something pass.
- If a verification command is listed below, run it and make sure it passes.
$(
    if [[ "$VERIFICATION_CMDS" != "[]" ]]; then
        echo ""
        echo "## Verification commands"
        echo "$VERIFICATION_CMDS" | jq -r '.[] | "- " + .'
    fi
)
When you are done, print a short summary of exactly which files you changed and why.
EOF

PROMPT=$(cat "$PROMPT_FILE")
rm -f "$PROMPT_FILE"

# ---------------------------------------------------------------- run agent

OPENCODE_OUTPUT="$(mktemp)"
OPENCODE_ERROR="$(mktemp)"

echo "--- running opencode ---"

# Only pass flags this CLI build actually understands (older builds print the
# help text and exit 1 on unknown flags).
OPENCODE_BIN="${OPENCODE_BIN:-opencode}"
OPENCODE_FLAGS=(--model "$OPENCODE_MODEL" --auto)
RUN_HELP="$("$OPENCODE_BIN" run --help 2>&1 || true)"
if grep -q -- "--archived" <<<"$RUN_HELP"; then
    OPENCODE_FLAGS+=(--archived)
fi

# On Windows git-bash, $PWD is an MSYS path (/z/...) that the native opencode
# binary cannot chdir into ("Failed to change directory to /z/..."). Point PWD at
# the native path before launching the agent.
if command -v pwd > /dev/null 2>&1 && pwd -W > /dev/null 2>&1; then
    export PWD="$(pwd -W)"
fi

set +e
timeout "${TIMEOUT_MINUTES}m" "$OPENCODE_BIN" run "${OPENCODE_FLAGS[@]}" \
    "$PROMPT" >"$OPENCODE_OUTPUT" 2>"$OPENCODE_ERROR"
OPENCODE_EXIT=$?
set -e

if [[ $OPENCODE_EXIT -ne 0 ]]; then
    echo "opencode exited with code $OPENCODE_EXIT"
    echo "--- stderr ---"
    tail -40 "$OPENCODE_ERROR" || true
    report_append_array "errors" "opencode exited with code $OPENCODE_EXIT: $(tail -5 "$OPENCODE_ERROR" | tr '\n' ' ')"
else
    echo "--- opencode output ---"
    tail -40 "$OPENCODE_OUTPUT" || true
fi

# ---------------------------------------------------------------- verification

VERIFICATION_PASSED=()
VERIFICATION_FAILED=()
VERIFICATION_OUTPUT=""

while IFS= read -r cmd; do
    [[ -z "$cmd" ]] && continue
    echo "Running verification: $cmd"
    report_append_array "verification_results.commands_run" "$cmd"
    if eval "$cmd" >>"$OPENCODE_OUTPUT" 2>&1; then
        VERIFICATION_PASSED+=("$cmd")
        report_append_array "verification_results.passed" "$cmd"
        VERIFICATION_OUTPUT+=$'\n✅ '"$cmd"
    else
        VERIFICATION_FAILED+=("$cmd")
        report_append_array "verification_results.failed" "$cmd"
        VERIFICATION_OUTPUT+=$'\n❌ '"$cmd"
    fi
done < <(echo "$VERIFICATION_CMDS" | jq -r '.[]')

report_update_string "verification_results.output" "$VERIFICATION_OUTPUT"

# ---------------------------------------------------------------- commit / push / PR

# CI runners have no git identity, and the commit would fail with
# "Please tell me who you are" - set the bot identity when it is missing.
if [[ -z "$(git config user.name || true)" ]]; then
    git config user.name "cloud-agent[bot]"
    git config user.email "cloud-agent@users.noreply.github.com"
fi

# Always work on a dedicated branch. Pushing straight to the base branch would
# bypass review entirely - that is the whole point of the pipeline.
BRANCH_NAME="cloud-agent/$(printf '%s' "$TASK_ID" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/-$//' | cut -c1-60)"
CURRENT_BRANCH=$(git branch --show-current)
if [[ "$CURRENT_BRANCH" != "$BRANCH_NAME" ]]; then
    git checkout -q -b "$BRANCH_NAME" 2>/dev/null || git checkout -q "$BRANCH_NAME"
    echo "--- working on branch $BRANCH_NAME (was $CURRENT_BRANCH) ---"
fi

CHANGES=$(git status --porcelain | awk '{print $2}')
CHANGES_ARRAY=$(echo "$CHANGES" | jq -R . | jq -s .)
PR_NUMBER=0
PR_URL=""
FINAL_STATUS="unknown"
SUMMARY=""

if [[ -n "$CHANGES" ]]; then
    git add -A
    if COMMIT_OUTPUT=$(git commit -q -m "cloud-agent: $TASK_ID

Automated implementation by Cloud Agent HQ (OpenCode worker)

Task: $TASK_ID
Repository: $REPOSITORY
Worker: opencode
Model: $OPENCODE_MODEL

Changes:
$(echo "$CHANGES" | sed 's/^/- /')

Verification: ${#VERIFICATION_PASSED[@]} passed, ${#VERIFICATION_FAILED[@]} failed" 2>&1); then
        COMMIT_OK=0
        [[ -n "$COMMIT_OUTPUT" ]] && echo "$COMMIT_OUTPUT"
    else
        COMMIT_OK=1
        echo "$COMMIT_OUTPUT" | tail -5
        report_append_array "errors" "git commit failed: $(echo "$COMMIT_OUTPUT" | tr '\n' ' ' | cut -c1-300)"
        echo "::error::git commit failed"
    fi
else
    COMMIT_OK=1
    report_append_array "warnings" "Agent made no file changes"
fi

if [[ $COMMIT_OK -eq 0 ]]; then
    if [[ "$BRANCH_NAME" == "$BASE_BRANCH" ]]; then
        report_append_array "errors" "refusing to push directly to the base branch"
        echo "::error::refusing to push directly to $BASE_BRANCH"
        COMMIT_OK=1
    fi
fi

if [[ $COMMIT_OK -eq 0 ]]; then
    echo "--- pushing $BRANCH_NAME ---"
    PUSH_OUTPUT=$(git push -u origin "$BRANCH_NAME" 2>&1) && PUSH_EXIT=0 || PUSH_EXIT=$?
    echo "$PUSH_OUTPUT" | tail -10
    if [[ $PUSH_EXIT -ne 0 ]]; then
        report_append_array "errors" "git push failed: $(echo "$PUSH_OUTPUT" | tail -3 | tr '\n' ' ')"
        SUMMARY="Task completed but the branch could not be pushed"
        FINAL_STATUS="failed"
    else
        # gh needs a token of its own; use the HQ PAT when available.
        export GH_TOKEN="${CLOUD_AGENT_HQ_PAT:-${GITHUB_TOKEN:-}}"
        PR_TITLE="cloud-agent: $TASK_ID"
        PR_BODY="## Cloud Agent Task: $TASK_ID

**Repository:** $REPOSITORY
**Worker:** OpenCode
**Model:** $OPENCODE_MODEL
**Base Branch:** $BASE_BRANCH
**Branch:** \`$BRANCH_NAME\`
**Status:** $FINAL_STATUS

### Instructions
$INSTRUCTIONS

### Changes
$(echo "$CHANGES" | sed 's/^/- /')

### Verification Results
$(printf '%s\n' "${VERIFICATION_PASSED[@]:-}" | sed 's/^/- ✅ /')
$(printf '%s\n' "${VERIFICATION_FAILED[@]:-}" | sed 's/^/- ❌ /')

---
*Generated by Cloud Agent HQ — OpenCode worker*"

        PR_OUTPUT=$(gh pr create --repo "$REPOSITORY" --base "$BASE_BRANCH" --head "$BRANCH_NAME" \
            --title "$PR_TITLE" --body "$PR_BODY" 2>&1) && PR_EXIT=0 || PR_EXIT=$?
        if [[ $PR_EXIT -eq 0 ]]; then
            PR_URL=$(echo "$PR_OUTPUT" | grep -o 'https://github.com/[^ ]*' | head -1)
            PR_NUMBER=$(echo "$PR_URL" | grep -o '[0-9]*$' | head -1)
            PR_NUMBER="${PR_NUMBER:-0}"
            FINAL_STATUS="success"
            SUMMARY="Changes committed, pushed and opened as PR #$PR_NUMBER"
            echo "Created PR: $PR_URL (#$PR_NUMBER)"
        else
            echo "Failed to create PR: $PR_OUTPUT"
            report_append_array "errors" "PR creation failed: $(echo "$PR_OUTPUT" | tail -3 | tr '\n' ' ')"
            SUMMARY="Changes pushed but pull request could not be created"
            FINAL_STATUS="failed"
        fi
    fi
else
    SUMMARY="No changes were made by the agent"
    FINAL_STATUS="failed"
fi

# ---------------------------------------------------------------- status

if [[ "$FINAL_STATUS" == "unknown" ]]; then
    FINAL_STATUS="failed"
    [[ -n "$SUMMARY" ]] || SUMMARY="Task did not produce a pull request"
fi
if [[ "$FINAL_STATUS" == "success" && ${#VERIFICATION_FAILED[@]} -gt 0 ]]; then
    FINAL_STATUS="partial"
    SUMMARY="PR #$PR_NUMBER opened, but ${#VERIFICATION_FAILED[@]} verification command(s) failed"
fi
if [[ "$FINAL_STATUS" == "success" && $OPENCODE_EXIT -ne 0 ]]; then
    FINAL_STATUS="partial"
    SUMMARY="PR #$PR_NUMBER opened, but the agent exited with code $OPENCODE_EXIT"
fi

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

VERIFICATION_JSON=$(jq -n \
    --argjson passed "$(printf '%s\n' "${VERIFICATION_PASSED[@]:-}" | jq -R . | jq -s 'map(select(. != ""))')" \
    --argjson failed "$(printf '%s\n' "${VERIFICATION_FAILED[@]:-}" | jq -R . | jq -s 'map(select(. != ""))')" \
    --arg output "$VERIFICATION_OUTPUT" \
    '{commands_run: ($passed + $failed), passed: $passed, failed: $failed, output: $output}')

ERRORS_JSON=$(cat "$REPORT_FILE" | jq -c '.errors')
WARNINGS_JSON=$(cat "$REPORT_FILE" | jq -c '.warnings')
METADATA_JSON=$(jq -n --arg model "$OPENCODE_MODEL" --argjson exit_code "$OPENCODE_EXIT" \
    '{model: $model, opencode_exit_code: $exit_code}')

report_finalize "$FINAL_STATUS" "$SUMMARY" "$BRANCH_NAME" "$PR_NUMBER" "$PR_URL" \
    "$CHANGES_ARRAY" "$VERIFICATION_JSON" "$ERRORS_JSON" "$WARNINGS_JSON" "$DURATION" "$METADATA_JSON"

rm -f "$OPENCODE_OUTPUT" "$OPENCODE_ERROR"

echo "=== Task $TASK_ID completed with status: $FINAL_STATUS ==="
echo "Duration: ${DURATION}s"
echo "Report:   $REPORT_FILE"

if [[ "$FINAL_STATUS" == "success" || "$FINAL_STATUS" == "partial" ]]; then
    exit 0
fi
exit 1
