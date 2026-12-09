#!/usr/bin/env bash
# Cloud Agent HQ — OpenCode Review Adapter
# Fetches a pull request diff and asks an independent OpenCode session to review it.
#
# Usage: review-adapter.sh <owner/repo> <pr-number> <output-report-file>

set -uo pipefail

REPOSITORY="${1:-}"
PR_NUMBER="${2:-}"
REPORT_OUTPUT="${3:-}"

if [[ -z "$REPOSITORY" || -z "$PR_NUMBER" || -z "$REPORT_OUTPUT" ]]; then
    echo "Usage: $0 <owner/repo> <pr-number> <output-report-file>" >&2
    exit 1
fi

START_TIME=$(date +%s)
STARTED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Review model is deliberately different from the implementer's model.
export OPENCODE_MODEL="${REVIEW_MODEL:-${OPENCODE_REVIEW_MODEL:-${OPENCODE_MODEL:-ollama/qwen3.5:4b}}}"

# Same two traps as the worker adapter: strip GitHub tokens (they send opencode
# down the Copilot auth path) and strip stale API keys ("Invalid credential").
# The free models work without any credential, so no secret is exposed.
unset GITHUB_TOKEN GH_TOKEN GITHUB_ACTOR GITHUB_API_URL GITHUB_SERVER_URL GITHUB_GRAPHQL_URL
unset OPENCODE_API_KEY OPENCODE_GO_API_KEY

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PR_DETAILS_FILE="${PR_DETAILS_FILE:-pr-details.json}"
if [[ ! -f "$PR_DETAILS_FILE" ]]; then
    PR_DETAILS_FILE="$(mktemp)"
    gh pr view "$PR_NUMBER" --repo "$REPOSITORY" --json title,body,baseRefName,headRefName,files \
        > "$PR_DETAILS_FILE" 2>/dev/null || echo "{}" > "$PR_DETAILS_FILE"
fi

write_report() {
    local decision="$1" summary="$2" findings_json="$3" requires_human="$4"
    local completed_at duration
    completed_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    duration=$(( $(date +%s) - START_TIME ))
    jq -n --arg task_id "${TASK_ID:-}" --argjson pr_number "${PR_NUMBER:-0}" \
      --arg reviewer_profile "opencode" --arg decision "$decision" --arg summary "$summary" \
      --argjson findings "$findings_json" --argjson requires_human_review "$requires_human" \
      --argjson duration_seconds "$duration" --arg reviewed_at "$completed_at" \
      '{task_id:$task_id, pr_number:$pr_number, reviewer_profile:$reviewer_profile, decision:$decision,
        summary:$summary, findings:$findings, requires_human_review:$requires_human_review,
        duration_seconds:$duration_seconds, reviewed_at:$reviewed_at}' > "$REPORT_OUTPUT"
}

# Build the review prompt from the PR diff
PROMPT_FILE="$(mktemp)"
DIFF_FILE="$(mktemp)"

if command -v gh >/dev/null 2>&1; then
    gh pr diff "$PR_NUMBER" --repo "$REPOSITORY" > "$DIFF_FILE" 2>/dev/null || true
fi
if [[ ! -s "$DIFF_FILE" ]]; then
    jq -r '.files[]? | "--- \(.filename)\n\(.patch // "(no patch available)")"' "$PR_DETAILS_FILE" > "$DIFF_FILE" 2>/dev/null || true
fi

cat > "$PROMPT_FILE" <<EOF
You are an independent code reviewer. You did NOT write this code.
Review pull request #$PR_NUMBER in $REPOSITORY.

## Diff
$(head -c 8000 "$DIFF_FILE")

## Original task
$(jq -r '.body // "unknown"' "$PR_DETAILS_FILE" 2>/dev/null | head -c 2000)

## Rules
- Judge whether the diff correctly and completely does what the task asked.
- Look for regressions, security issues, broken conventions, missing tests and unclear documentation.
- Be concrete and specific. Cite file names.
- Do not modify any files. Only review.

## Output format
Reply with ONLY a JSON object, no prose, no markdown fences, in exactly this shape:
{
  "decision": "approve" | "request_changes" | "comment",
  "summary": "one or two sentence summary",
  "findings": [
    {"severity": "critical" | "major" | "minor" | "info" | "praise",
     "category": "task_completion" | "architecture" | "conventions" | "regression" | "security" | "testing" | "build" | "documentation" | "performance",
     "file": "path/or/empty",
     "line": 0,
     "message": "what is wrong or good",
     "suggestion": "concrete fix or empty"}
  ]
}
Use "request_changes" only for critical or major findings, otherwise "comment".
EOF

PROMPT=$(cat "$PROMPT_FILE")
rm -f "$PROMPT_FILE"

echo "=== Cloud Agent HQ — OpenCode reviewer ==="
echo "PR: $REPOSITORY#$PR_NUMBER"
echo "Model: $OPENCODE_MODEL"

# Same Copilot-auth trap as the worker adapter: strip GitHub tokens now that
# the diff has already been fetched with gh.
unset GITHUB_TOKEN GH_TOKEN GITHUB_ACTOR GITHUB_API_URL GITHUB_SERVER_URL GITHUB_GRAPHQL_URL

OPENCODE_FLAGS=(--model "$OPENCODE_MODEL" --auto)
RUN_HELP="$(opencode run --help 2>&1 || true)"
if grep -q -- "--archived" <<<"$RUN_HELP"; then
    OPENCODE_FLAGS+=(--archived)
fi

MODEL_RAW=$(mktemp)
set +e
MODEL_ERR="$(mktemp)"
timeout 25m opencode run "${OPENCODE_FLAGS[@]}" "$PROMPT" > "$MODEL_RAW" 2>"$MODEL_ERR"
MODEL_EXIT=$?
set -e

MODEL_TEXT=$(cat "$MODEL_RAW")
rm -f "$MODEL_RAW" "$DIFF_FILE"

if [[ $MODEL_EXIT -ne 0 || -z "$MODEL_TEXT" ]]; then
    # Never swallow the reason: an exit 1 with no output used to look like a
    # mysterious failure.
    ERROR_DETAIL="$(tail -c 500 "$MODEL_ERR" | tr '\n' ' ')"
    echo "⚠️  opencode review failed (exit $MODEL_EXIT): $ERROR_DETAIL"
    if [[ -n "$ERROR_DETAIL" ]]; then
        write_report "comment" "Automated review could not run (opencode exit $MODEL_EXIT): $ERROR_DETAIL" '[]' true
    else
        write_report "comment" "Automated review could not run (opencode exit $MODEL_EXIT); human review required." '[]' true
    fi
    rm -f "$MODEL_ERR"
    exit 0
fi
rm -f "$MODEL_ERR"

# Extract the first complete JSON object from the model output
# The parser lives in a file: an inline "python3 -c '...'" breaks as soon as
# the script contains a single quote.
PARSER_FILE="$(mktemp --suffix=.py)"
cat > "$PARSER_FILE" <<'PYEOF'
import json
import sys

text = sys.stdin.read()
start = text.find("{")
while start != -1:
    depth = 0
    in_str = False
    esc = False
    for i in range(start, len(text)):
        ch = text[i]
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                try:
                    obj = json.loads(text[start:i + 1])
                except Exception:
                    break
                if isinstance(obj, dict) and "decision" in obj:
                    print(json.dumps(obj))
                    sys.exit(0)
                break
    start = text.find("{", start + 1)
print("{}")
PYEOF

PARSED=$(printf '%s' "$MODEL_TEXT" | python3 "$PARSER_FILE")
rm -f "$PARSER_FILE"

DECISION=$(printf '%s' "$PARSED" | jq -r '.decision // "comment"')
SUMMARY=$(printf '%s' "$PARSED" | jq -r '.summary // "Automated review completed."')
FINDINGS=$(printf '%s' "$PARSED" | jq -c '.findings // []')

# Normalise finding fields so the report always matches the schema
FINDINGS=$(printf '%s' "$FINDINGS" | jq -c '
  map({
    severity: (.severity // "info"),
    category: (.category // "documentation"),
    file: (.file // ""),
    line: (.line // 0),
    message: (.message // ""),
    suggestion: (.suggestion // "")
  })')

REQUIRES_HUMAN=$(printf '%s' "$DECISION" | grep -q '^approve$' && echo false || echo true)

write_report "$DECISION" "$SUMMARY" "$FINDINGS" "$REQUIRES_HUMAN"

echo "Decision: $DECISION"
echo "Summary: $SUMMARY"
exit 0
