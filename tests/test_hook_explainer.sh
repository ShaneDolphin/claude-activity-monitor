#!/usr/bin/env bash
# Verify hook.sh's explainer integration: narrative injection on
# nudge (fresh vs stale), and prompt/blocked_attempt event logging.

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/helpers.sh"
HOOK="$DIR/../hook.sh"

command -v jq >/dev/null || { echo "skip: jq not available"; exit 0; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stats" "$TMP/data"
cp "$HOOK" "$TMP/hook.sh"

ACTIVE="$TMP/stats/active.txt"
NARR="$TMP/stats/explainer_narrative.txt"
EVENTS="$TMP/stats/events.jsonl"
SENTINEL="$TMP/data/explainer.enabled"
INJECTED="$TMP/data/last_injected.ts"

echo "== hook.sh + explainer =="

# 1. Nudge with narrative newer than active.txt → narrative appended.
cat > "$ACTIVE" <<EOF
TIER=nudge
original nudge body
EOF
: > "$SENTINEL"
sleep 1
echo "You have edited foo.py 4 times." > "$NARR"
rm -f "$INJECTED"
out=$(bash "$TMP/hook.sh" 2>/dev/null)
assert_contains "$out" "original nudge body" "fresh narr: body printed"
assert_contains "$out" "Why you specifically" "fresh narr: marker printed"
assert_contains "$out" "edited foo.py" "fresh narr: narrative appended"

# 2. Nudge with STALE narrative (older than active.txt) → narrative NOT appended.
#    Recreate active.txt so its mtime jumps past the narrative.
sleep 1
cat > "$ACTIVE" <<EOF
TIER=nudge
newer nudge body
EOF
rm -f "$INJECTED"
out=$(bash "$TMP/hook.sh" 2>/dev/null)
assert_contains "$out" "newer nudge body" "stale narr: body still printed"
if [[ "$out" != *"Why you specifically"* ]]; then
  PASS=$((PASS + 1)); echo "  ✓ stale narr: explanation NOT appended (mtime gate held)"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("stale narr injected")
  echo "  ✗ stale narr: explanation was appended"
fi

# 3. Sentinel off → no explanation even if narrative is newer.
rm -f "$SENTINEL"
sleep 1
cat > "$ACTIVE" <<EOF
TIER=nudge
poem body
EOF
echo "fresh narrative" > "$NARR"
rm -f "$INJECTED"
out=$(bash "$TMP/hook.sh" 2>/dev/null)
if [[ "$out" != *"Why you specifically"* ]]; then
  PASS=$((PASS + 1)); echo "  ✓ explainer off: explanation NOT appended"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("explainer off but injected")
  echo "  ✗ explainer off: explanation was appended"
fi

# 4. Prompt event logged when sentinel on and not blocked.
: > "$SENTINEL"
: > "$ACTIVE"
rm -f "$EVENTS"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"s1","cwd":"/tmp","prompt":"hello world"}' \
  | bash "$TMP/hook.sh" >/dev/null 2>&1
if [[ -f "$EVENTS" ]] && [[ -s "$EVENTS" ]]; then
  typ=$(jq -r '.type' "$EVENTS" | head -1)
  assert_eq "$typ" "prompt" "prompt event: type=prompt"
  sid=$(jq -r '.session_id' "$EVENTS" | head -1)
  assert_eq "$sid" "s1" "prompt event: session_id captured"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("prompt event not logged")
  echo "  ✗ prompt event not logged"
fi

# 5. blocked_attempt event logged on block-tier refusal.
cat > "$ACTIVE" <<EOF
TIER=block
you are blocked
EOF
rm -f "$EVENTS"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"s2","prompt":"retry"}' \
  | bash "$TMP/hook.sh" >/dev/null 2>&1
if [[ -s "$EVENTS" ]]; then
  typ=$(jq -r '.type' "$EVENTS" | head -1)
  assert_eq "$typ" "blocked_attempt" "block event: type=blocked_attempt"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("blocked_attempt event not logged")
  echo "  ✗ blocked_attempt event not logged"
fi

# 6. Sentinel off → NO events logged even on prompt.
rm -f "$SENTINEL" "$EVENTS"
: > "$ACTIVE"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"s3","prompt":"x"}' \
  | bash "$TMP/hook.sh" >/dev/null 2>&1
if [[ ! -f "$EVENTS" ]] || [[ ! -s "$EVENTS" ]]; then
  PASS=$((PASS + 1)); echo "  ✓ explainer off: prompt event NOT logged"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("events logged with sentinel off")
  echo "  ✗ explainer off: event was logged anyway"
fi

report
