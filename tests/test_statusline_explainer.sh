#!/usr/bin/env bash
# Verify statusline.sh appends the short reason when the sentinel is
# present and the reason file is fresh; stays unchanged otherwise.

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/helpers.sh"
STATUSLINE="$DIR/../statusline.sh"

command -v jq >/dev/null || { echo "skip: jq not available"; exit 0; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stats" "$TMP/data"
cp "$STATUSLINE" "$TMP/statusline.sh"
# statusline.sh reads config.yaml at $ROOT/config.yaml. Produce a
# minimal one so the yaml_int helpers find their keys.
cat > "$TMP/config.yaml" <<'YAML'
nudge_minutes: 2
block_minutes: 4
idle_threshold_minutes: 1
YAML

STATE="$TMP/data/state.json"
ACTIVE="$TMP/stats/active.txt"
SENTINEL="$TMP/data/explainer.enabled"
REASON="$TMP/stats/explainer_reason.txt"

now=$(date +%s)

# Simulate "currently coding, at nudge tier".
streak_start=$(( now - 180 ))     # 3 min streak
last_event=$(( now - 5 ))         # recent prompt
cat > "$STATE" <<EOF
{"last_event":$last_event,"streak_start":$streak_start,"last_notified":0,"last_release":0,"last_tier":"nudge"}
EOF
cat > "$ACTIVE" <<EOF
TIER=nudge
body
EOF

echo "== statusline.sh + explainer =="

# 1. Sentinel off, reason file absent → baseline statusline only.
rm -f "$SENTINEL" "$REASON"
out=$(bash "$TMP/statusline.sh" </dev/null 2>/dev/null)
assert_contains "$out" "since break" "baseline: shows streak"
if [[ "$out" != *"·"*"·"* ]]; then
  # The baseline line already has one " · ". A second means we injected.
  PASS=$((PASS + 1)); echo "  ✓ explainer off: no extra suffix"
fi

# 2. Sentinel on + fresh reason file → suffix appended.
: > "$SENTINEL"
echo "thrashing foo.py" > "$REASON"
out=$(bash "$TMP/statusline.sh" </dev/null 2>/dev/null)
assert_contains "$out" "thrashing foo.py" "fresh reason: suffix appended"

# 3. Reason older than 5 min → suffix dropped (stale).
touch -t "$(date -v-10M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-10 min' +%Y%m%d%H%M.%S)" "$REASON"
out=$(bash "$TMP/statusline.sh" </dev/null 2>/dev/null)
if [[ "$out" != *"thrashing"* ]]; then
  PASS=$((PASS + 1)); echo "  ✓ stale reason: suffix NOT appended"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("stale reason appended")
  echo "  ✗ stale reason: suffix was appended"
fi

# 4. No tier active (streak under threshold) → suffix NOT appended even
#    with fresh reason. Clear active.txt and set a short streak.
rm -f "$ACTIVE"
cat > "$STATE" <<EOF
{"last_event":$last_event,"streak_start":$(( now - 30 )),"last_notified":0,"last_release":0,"last_tier":""}
EOF
echo "thrashing foo.py" > "$REASON"
out=$(bash "$TMP/statusline.sh" </dev/null 2>/dev/null)
if [[ "$out" != *"thrashing"* ]]; then
  PASS=$((PASS + 1)); echo "  ✓ no tier active: reason suffix skipped"
else
  FAIL=$((FAIL + 1)); FAILED_TESTS+=("suffix appended with no tier")
  echo "  ✗ no tier active but suffix was appended"
fi

report
