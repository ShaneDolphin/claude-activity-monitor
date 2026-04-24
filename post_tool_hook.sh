#!/usr/bin/env bash
# Claude Code hook, registered for PostToolUse. Emits one JSONL event per
# tool call (tool_use or tool_fail) into stats/events.jsonl, plus a
# second file_edit event when the tool is Edit/Write/MultiEdit.
#
# Hot path — budget ~50ms on a warm machine. Never exits non-zero
# (a PostToolUse exit 2 can abort Claude's response). Never touches
# data/last_prompt.ts — only real user prompts count as activity.

ROOT="$(cd "$(dirname "$0")" && pwd)"
EVENTS="$ROOT/stats/events.jsonl"
SENTINEL="$ROOT/data/explainer.enabled"

# Fast path out: if the explainer is disabled there's nothing to log.
# Sentinel is a zero-byte file maintained by monitor.sh — one `[[ -f ]]`
# stat beats parsing config.yaml on every tool call.
[[ -f "$SENTINEL" ]] || exit 0

input=$(cat 2>/dev/null || true)
[[ -z "$input" ]] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

mkdir -p "$(dirname "$EVENTS")" 2>/dev/null

# One jq call parses everything we care about. Fields we can't find
# come back as empty strings; we coerce to null in the JSON build.
tsv=$(printf '%s' "$input" | jq -r '
  [
    (.tool_name // ""),
    (.tool_response.is_error // .tool_response.success | not | tostring),
    (.tool_response.error // .error // "" | tostring | .[0:200]),
    (.tool_input.file_path // .tool_input.path // .tool_input.notebook_path // "" | tostring),
    (.tool_input.command // .tool_input.pattern // "" | tostring | .[0:120]),
    (.tool_response.duration_ms // empty | tostring),
    (.session_id // ""),
    (.tool_input | tostring | length | tostring)
  ] | @tsv' 2>/dev/null)

IFS=$'\t' read -r tool is_error error file_target cmd_target dur session payload_len <<<"$tsv"

# Pick the best "target" we can. File tools want file_path; shell tools
# want command; grep wants pattern.
target=""
case "$tool" in
  Edit|Write|MultiEdit|Read|NotebookEdit) target="$file_target" ;;
  Bash|BashOutput) target="$cmd_target" ;;
  Grep|Glob)       target="${cmd_target:-$file_target}" ;;
  *)               target="${file_target:-$cmd_target}" ;;
esac

# Classify the failure (if any) into a small bucket the rules understand.
# Rules only need coarse classes — exact error text would make the
# pattern-matcher brittle to upstream wording changes.
error_class="other"
if [[ "$is_error" == "true" || "$is_error" == "1" ]]; then
  case "$error" in
    *"timed out"*|*"timeout"*|*"killed after"*)  error_class="timeout" ;;
    *"not found"*|*"No such file"*)              error_class="not_found" ;;
    *"permission denied"*|*"EACCES"*)            error_class="permission" ;;
    *"SyntaxError"*|*"parse error"*|*"invalid syntax"*) error_class="parse_error" ;;
    *"exit"*|*"non-zero"*|*"nonzero"*)           error_class="exit_nonzero" ;;
  esac
else
  is_error=""
fi

ts=$(date +%s)
# Nanoseconds aren't available on macOS `date` — fall back to ts*1000.
ts_ms=$(date +%s%3N 2>/dev/null)
[[ "$ts_ms" == *N ]] && ts_ms="${ts}000"

# Escape user strings for JSON. jq is the single available JSON-safe
# string encoder we already depend on.
esc() { printf '%s' "$1" | jq -Rs . 2>/dev/null; }

tool_j=$(esc "$tool")
target_j=$(esc "$target")
error_j=$(esc "$error")
error_class_j=$(esc "$error_class")
session_j=$(esc "$session")

dur_field=""
if [[ -n "$dur" && "$dur" != "null" && "$dur" =~ ^[0-9]+$ ]]; then
  dur_field=",\"duration_ms\":${dur}"
fi

if [[ "$is_error" == "true" || "$is_error" == "1" ]]; then
  printf '{"ts":%s,"ts_ms":%s,"type":"tool_fail","session_id":%s,"seq":0,"tool":%s,"target":%s,"error":%s,"error_class":%s%s}\n' \
    "$ts" "$ts_ms" "$session_j" "$tool_j" "$target_j" "$error_j" "$error_class_j" "$dur_field" \
    >> "$EVENTS"
else
  printf '{"ts":%s,"ts_ms":%s,"type":"tool_use","session_id":%s,"seq":0,"tool":%s,"target":%s,"ok":true%s}\n' \
    "$ts" "$ts_ms" "$session_j" "$tool_j" "$target_j" "$dur_field" \
    >> "$EVENTS"
fi

# Second event for editor tools. Separate type keeps the thrash rule
# cheap (grep for type=file_edit rather than tool+ok combos).
case "$tool" in
  Edit|Write|MultiEdit|NotebookEdit)
    mode="edit"
    [[ "$tool" == "Write" ]]        && mode="write"
    [[ "$tool" == "MultiEdit" ]]    && mode="multi_edit"
    [[ "$tool" == "NotebookEdit" ]] && mode="notebook_edit"
    mode_j=$(esc "$mode")
    path_j="$target_j"
    [[ -z "$target" ]] && path_j='""'
    printf '{"ts":%s,"ts_ms":%s,"type":"file_edit","session_id":%s,"seq":0,"path":%s,"tool":%s,"mode":%s}\n' \
      "$ts" "$ts_ms" "$session_j" "$path_j" "$tool_j" "$mode_j" \
      >> "$EVENTS"
    ;;
esac

exit 0
