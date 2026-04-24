#!/usr/bin/env bash
# Verify post_tool_hook.sh emits correctly-shaped JSON events.

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/helpers.sh"
HOOK="$DIR/../post_tool_hook.sh"

command -v jq >/dev/null || { echo "skip: jq not available"; exit 0; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stats" "$TMP/data"
cp "$HOOK" "$TMP/post_tool_hook.sh"

EVENTS="$TMP/stats/events.jsonl"
SENTINEL="$TMP/data/explainer.enabled"

echo "== post_tool_hook.sh =="

# 1. No sentinel → no events logged, exit 0.
rm -f "$EVENTS" "$SENTINEL"
out=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"/x/foo.py"}}' | bash "$TMP/post_tool_hook.sh" 2>&1); ec=$?
assert_exit "$ec" "0" "no sentinel: exit 0"
[[ ! -f "$EVENTS" ]] && {
  PASS=$((PASS + 1)); echo "  ✓ no sentinel: events.jsonl not created"
} || {
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("no sentinel: events.jsonl created")
  echo "  ✗ no sentinel: events.jsonl was created"
}

# 2. Sentinel on, Edit tool → tool_use + file_edit events emitted.
: > "$SENTINEL"
rm -f "$EVENTS"
printf '{"tool_name":"Edit","tool_input":{"file_path":"/x/foo.py"},"tool_response":{"success":true}}' \
  | bash "$TMP/post_tool_hook.sh" >/dev/null 2>&1
lines=$(wc -l < "$EVENTS" | tr -d ' ')
assert_eq "$lines" "2" "Edit tool: 2 events (tool_use + file_edit)"
first_type=$(head -1 "$EVENTS" | jq -r '.type')
second_type=$(tail -1 "$EVENTS" | jq -r '.type')
assert_eq "$first_type" "tool_use" "Edit: first event is tool_use"
assert_eq "$second_type" "file_edit" "Edit: second event is file_edit"
path=$(tail -1 "$EVENTS" | jq -r '.path')
assert_eq "$path" "/x/foo.py" "file_edit: path captured"

# 3. Read tool (non-editor) → only tool_use, no file_edit.
rm -f "$EVENTS"
printf '{"tool_name":"Read","tool_input":{"file_path":"/x/foo.py"},"tool_response":{"success":true}}' \
  | bash "$TMP/post_tool_hook.sh" >/dev/null 2>&1
lines=$(wc -l < "$EVENTS" | tr -d ' ')
assert_eq "$lines" "1" "Read tool: 1 event (no file_edit)"
typ=$(head -1 "$EVENTS" | jq -r '.type')
assert_eq "$typ" "tool_use" "Read: type is tool_use"

# 4. Failed Bash tool → tool_fail with error_class classification.
rm -f "$EVENTS"
printf '{"tool_name":"Bash","tool_input":{"command":"npm test"},"tool_response":{"is_error":true,"error":"exit 1: tests failed"}}' \
  | bash "$TMP/post_tool_hook.sh" >/dev/null 2>&1
typ=$(head -1 "$EVENTS" | jq -r '.type')
assert_eq "$typ" "tool_fail" "failed Bash: type is tool_fail"
ec_class=$(head -1 "$EVENTS" | jq -r '.error_class')
assert_eq "$ec_class" "exit_nonzero" "failed Bash: classified as exit_nonzero"
target=$(head -1 "$EVENTS" | jq -r '.target')
assert_contains "$target" "npm test" "failed Bash: target captured"

# 5. Timeout failure classification.
rm -f "$EVENTS"
printf '{"tool_name":"Bash","tool_input":{"command":"long-running"},"tool_response":{"is_error":true,"error":"Command timed out after 30s"}}' \
  | bash "$TMP/post_tool_hook.sh" >/dev/null 2>&1
ec_class=$(head -1 "$EVENTS" | jq -r '.error_class')
assert_eq "$ec_class" "timeout" "timeout error: classified as timeout"

# 6. Never exits non-zero — a PostToolUse exit 2 would abort Claude's
#    response. Feed malformed JSON and confirm exit 0.
rm -f "$EVENTS"
out=$(printf 'not valid json' | bash "$TMP/post_tool_hook.sh" 2>&1); ec=$?
assert_exit "$ec" "0" "malformed input: exit 0 (never abort Claude)"

# 7. Empty stdin — also exit 0.
out=$(printf '' | bash "$TMP/post_tool_hook.sh" 2>&1); ec=$?
assert_exit "$ec" "0" "empty stdin: exit 0"

report
