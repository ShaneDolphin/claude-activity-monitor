#!/usr/bin/env bash
# Continuously monitors Claude Code activity and nudges the user to take
# a break. The activity signal is data/last_prompt.ts — hook.sh touches
# it on every UserPromptSubmit, so only real user prompts count
# (mouse movement, typing outside Claude Code, background agents,
# autonomous loops, and Claude's own tool use do not).
#
#   private (gitignored)  -> data/state.json, data/monitor.log, data/last_prompt.ts
#   shareable (committed) -> stats/activity.log, stats/active.txt
#
# stats/active.txt holds the currently-active tier (nudge or block) and
# its message body. It's read by the Claude Code hook (hook.sh) on every
# user prompt; when non-empty, its contents get injected as context or
# refuse the prompt outright. If the user manually deletes
# stats/active.txt the monitor interprets that as "I'm taking a break
# now, reset" and sets streak_start to now on the next poll.

set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR="$ROOT/data"
STATS_DIR="$ROOT/stats"
CONFIG="$ROOT/config.yaml"
mkdir -p "$DATA_DIR" "$STATS_DIR"

STATE_FILE="$DATA_DIR/state.json"
PRIVATE_LOG="$DATA_DIR/monitor.log"
PUBLIC_LOG="$STATS_DIR/activity.log"
ACTIVE_FILE="$STATS_DIR/active.txt"
LAST_PROMPT_FILE="$DATA_DIR/last_prompt.ts"

# Minimal YAML reader. Supports three forms for a top-level key:
#   key: value                 — plain scalar
#   key: "quoted value"        — quotes stripped
#   key: |                     — literal block; following lines indented
#     line one                   by 2 spaces become the value (indent
#     line two                   stripped, newlines preserved)
# Trailing `# comment` on inline values is stripped.
yaml_get() {
  local key="$1" inline
  inline=$(sed -nE "s/^${key}:[[:space:]]*(.*)$/\1/p" "$CONFIG" | head -1)
  inline=$(printf '%s' "$inline" | sed -E 's/[[:space:]]*#.*$//; s/[[:space:]]+$//')
  if [[ "$inline" == "|" || "$inline" == "|-" || "$inline" == ">" ]]; then
    awk -v k="$key" '
      $0 ~ "^"k":[[:space:]]*[|>][-]?[[:space:]]*$" { in_block=1; next }
      in_block {
        if ($0 ~ /^  /)              { sub(/^  /, ""); print; next }
        if ($0 ~ /^[[:space:]]*$/)   { print ""; next }
        exit
      }
    ' "$CONFIG"
  else
    printf '%s' "$inline" | sed -E 's/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'
  fi
}
yaml_int() { yaml_get "$1" | tr -d '[:space:]'; }

POLL_INTERVAL=$(yaml_int poll_interval_seconds)
IDLE_THRESHOLD=$(( $(yaml_int idle_threshold_minutes) * 60 ))
NUDGE_THRESHOLD=$(( $(yaml_int nudge_minutes) * 60 ))
BLOCK_THRESHOLD=$(( $(yaml_int block_minutes) * 60 ))
NOTIFY_COOLDOWN=$(( $(yaml_int notify_cooldown_minutes) * 60 ))

# --- Causal explainer wiring -----------------------------------------
# The sentinel file is the hot-path gate read by hook.sh and
# post_tool_hook.sh. They check `[[ -f $SENTINEL ]]` once per
# invocation — cheaper than re-parsing YAML on every prompt/tool call.
EXPLAINER_SENTINEL="$DATA_DIR/explainer.enabled"
EVENTS_FILE="$STATS_DIR/events.jsonl"
NARRATIVE_FILE="$STATS_DIR/explainer_narrative.txt"
REASON_FILE="$STATS_DIR/explainer_reason.txt"
GRAPH_FILE="$STATS_DIR/explainer_graph.mmd"
EXPLAINER_PY="$ROOT/.venv/bin/python"
[[ -x "$EXPLAINER_PY" ]] || EXPLAINER_PY="$(command -v python3 2>/dev/null || true)"
EVENTS_MAX_BYTES=$(( 5 * 1024 * 1024 ))
explainer_last_run=0

is_explainer_enabled() {
  local raw
  raw=$(yaml_get explainer_enabled | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  [[ "$raw" == "true" || "$raw" == "yes" || "$raw" == "1" || -z "$raw" ]]
}

maintain_sentinel() {
  if is_explainer_enabled; then
    : > "$EXPLAINER_SENTINEL"
  else
    rm -f "$EXPLAINER_SENTINEL" "$NARRATIVE_FILE" "$REASON_FILE" "$GRAPH_FILE" 2>/dev/null || true
  fi
}

rotate_events_if_needed() {
  [[ -f "$EVENTS_FILE" ]] || return 0
  local size
  size=$(stat -c '%s' "$EVENTS_FILE" 2>/dev/null || stat -f '%z' "$EVENTS_FILE" 2>/dev/null || echo 0)
  if (( size > EVENTS_MAX_BYTES )); then
    mv -f "$EVENTS_FILE" "${EVENTS_FILE}.1" 2>/dev/null || true
    : > "$EVENTS_FILE"
    plog "rotated events.jsonl (was ${size} bytes)"
  fi
}

run_explainer() {
  is_explainer_enabled || return 0
  [[ -n "$EXPLAINER_PY" && -x "$EXPLAINER_PY" ]] || return 0
  "$EXPLAINER_PY" -m causal.analyze --repo "$ROOT" >/dev/null 2>>"$PRIVATE_LOG" || true
  explainer_last_run=$(date +%s)
}

# Escape a string for embedding inside JSON. One jq call per write;
# keep tier-change events rare (only at transitions) so this is cheap.
json_escape() { printf '%s' "$1" | jq -Rs . 2>/dev/null || printf '""'; }

emit_tier_change() {
  is_explainer_enabled || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local from="$1" to="$2" streak_min="$3" reason="$4" ts ts_ms from_j to_j reason_j
  ts=$(date +%s)
  ts_ms=$(date +%s%3N 2>/dev/null); [[ "$ts_ms" == *N ]] && ts_ms="${ts}000"
  from_j=$(json_escape "$from")
  to_j=$(json_escape "$to")
  reason_j=$(json_escape "$reason")
  printf '{"ts":%s,"ts_ms":%s,"type":"tier_change","session_id":null,"seq":0,"from":%s,"to":%s,"streak_min":%s,"reason":%s}\n' \
    "$ts" "$ts_ms" "$from_j" "$to_j" "$streak_min" "$reason_j" \
    >> "$EVENTS_FILE"
}

# Substitute {mins}, {idle_min}, {nudge_min} placeholders.
render_template() {
  local tpl="$1" mins="$2"
  local idle_min=$(( IDLE_THRESHOLD / 60 ))
  local nudge_min=$(( NUDGE_THRESHOLD / 60 ))
  tpl=${tpl//\{mins\}/$mins}
  tpl=${tpl//\{idle_min\}/$idle_min}
  tpl=${tpl//\{nudge_min\}/$nudge_min}
  printf '%s' "$tpl"
}

plog() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$PRIVATE_LOG"; }
slog() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$PUBLIC_LOG"; }

mtime() {
  # Portable file mtime in epoch seconds. Try GNU/Linux (`stat -c %Y`)
  # first — on Linux, `stat -f` silently prints filesystem info
  # (success exit, junk output) which would poison downstream
  # arithmetic. macOS falls through to `stat -f %m`.
  stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null
}

latest_event_epoch() {
  # Activity = most recent UserPromptSubmit in any Claude Code session.
  # hook.sh touches $LAST_PROMPT_FILE on every prompt, so this mtime
  # is the canonical "user is engaged" signal. Mouse movement and
  # typing in other apps deliberately do NOT count — the tool is
  # scoped to coding with Claude.
  if [[ -f "$LAST_PROMPT_FILE" ]]; then
    mtime "$LAST_PROMPT_FILE"
  else
    echo 0
  fi
}

send_notification() {
  # Platform-agnostic banner notification. Preference order:
  #   1. osascript (macOS built-in) — routes through Script Editor;
  #      needs the user to grant Script Editor notification permission
  #      once, but otherwise just works.
  #   2. terminal-notifier (macOS, brew install terminal-notifier) —
  #      has its own app bundle. Fallback because its permission state
  #      can silently desync (exit 0 but no banner) on some setups.
  #   3. notify-send (Linux libnotify).
  # Pass urgency=urgent as the third arg to use a more jarring sound and
  # pierce Do Not Disturb (where the notifier supports it).
  local title="$1" body="$2" urgency="${3:-normal}"
  local sound="Glass"
  [[ "$urgency" == "urgent" ]] && sound="Basso"
  if command -v osascript >/dev/null 2>&1; then
    local t="${title//\\/\\\\}"; t="${t//\"/\\\"}"
    local b="${body//\\/\\\\}";  b="${b//\"/\\\"}"
    osascript -e "display notification \"${b}\" with title \"${t}\" sound name \"${sound}\"" >/dev/null 2>&1 || true
  elif command -v terminal-notifier >/dev/null 2>&1; then
    local flags=(-title "$title" -message "$body" -sound "$sound")
    [[ "$urgency" == "urgent" ]] && flags+=(-ignoreDnD)
    terminal-notifier "${flags[@]}" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then
    local urgency_flag=()
    [[ "$urgency" == "urgent" ]] && urgency_flag=(--urgency=critical)
    notify-send "${urgency_flag[@]}" "$title" "$body" >/dev/null 2>&1 || true
  fi
}

play_audio() {
  # Fire-and-forget audio clip. Called at tier transitions alongside
  # the OS banner so the user gets an unmissable "heads up, thing
  # just happened" signal. Empty path is the off switch. Path can
  # be absolute or relative to the repo root.
  local path="$1"
  [[ -z "$path" ]] && return 0
  [[ "$path" = /* ]] || path="$ROOT/$path"
  [[ -f "$path" ]] || { plog "audio file not found: $path"; return 0; }
  if command -v afplay >/dev/null 2>&1; then
    afplay "$path" >/dev/null 2>&1 &
  elif command -v paplay >/dev/null 2>&1; then
    paplay "$path" >/dev/null 2>&1 &
  elif command -v aplay >/dev/null 2>&1; then
    aplay "$path" >/dev/null 2>&1 &
  fi
}

notify() {
  # All break-monitor notifications pass urgency=urgent so they pierce
  # Do Not Disturb / Focus modes. The whole point of this tool is to
  # tell the user things they would otherwise ignore.
  local mins="$1" tier="$2"
  local title body
  title=$(render_template "$(yaml_get "${tier}_notification_title")" "$mins")
  body=$(render_template  "$(yaml_get "${tier}_notification_body")"  "$mins")
  send_notification "$title" "$body" urgent
  play_audio "$(yaml_get "${tier}_audio_file")"
}

# Fire-and-forget SwiftBar refresh so the menubar reflects a tier
# change immediately instead of waiting on its ~1-min polling cadence
# (filename convention is *.1m.sh). Without this, the OS banner fires
# on the tier flip but the menubar sits stale until the next refresh.
refresh_menubar() {
  [[ "$(uname)" == "Darwin" ]] || return
  /usr/bin/open -g 'swiftbar://refreshallplugins' >/dev/null 2>&1 &
}

write_nudge() {
  local mins="$1" tier="$2" key body
  case "$tier" in
    nudge) key=nudge_instructions ;;
    block) key=block_message ;;
    *) return ;;
  esac
  body=$(render_template "$(yaml_get "$key")" "$mins")
  {
    printf 'TIER=%s\n' "$tier"
    printf '%s\n' "$body"
  } > "$ACTIVE_FILE"
  refresh_menubar
}

clear_nudge() { : > "$ACTIVE_FILE"; refresh_menubar; }

read_state() {
  if [[ -f "$STATE_FILE" ]]; then cat "$STATE_FILE"
  else echo '{"last_event":0,"streak_start":0,"last_notified":0,"last_release":0,"last_tier":""}'
  fi
}

# last_tier is the most recent tier the monitor wrote to active.txt
# ("nudge"/"block", or "" if the file was cleared). Lets the loop
# distinguish "monitor cleared the active tier" (we set last_tier="")
# from "user manually deleted active.txt to request a reset"
# (last_tier still non-empty but active.txt is gone).
write_state() {
  printf '{"last_event":%s,"streak_start":%s,"last_notified":%s,"last_release":%s,"last_tier":"%s"}\n' \
    "$1" "$2" "$3" "$4" "$5" > "$STATE_FILE"
}

plog "monitor started (pid=$$, nudge=${NUDGE_THRESHOLD}s, block=${BLOCK_THRESHOLD}s, idle=${IDLE_THRESHOLD}s, poll=${POLL_INTERVAL}s)"
[[ -f "$ACTIVE_FILE" ]] || clear_nudge
maintain_sentinel

while true; do
  now=$(date +%s)
  latest=$(latest_event_epoch); latest=${latest:-0}
  maintain_sentinel
  rotate_events_if_needed

  state=$(read_state)
  # Use `// 0` / `// ""` on every field so a corrupt state.json never
  # propagates empty strings into the write_state printf (which would
  # produce invalid JSON like `"last_notified":,` and wedge the loop).
  last_event=$(echo "$state" | jq -r '.last_event // 0')
  streak_start=$(echo "$state" | jq -r '.streak_start // 0')
  last_notified=$(echo "$state" | jq -r '.last_notified // 0')
  last_release=$(echo "$state" | jq -r '.last_release // 0')
  last_tier=$(echo "$state" | jq -r '.last_tier // ""')
  # Belt and suspenders: if jq failed entirely (e.g. corrupt JSON
  # parse error), every variable is the string "null" or "". Coerce
  # all the numeric ones so arithmetic never sees "".
  [[ "$last_event"    =~ ^[0-9]+$ ]] || last_event=0
  [[ "$streak_start"  =~ ^[0-9]+$ ]] || streak_start=0
  [[ "$last_notified" =~ ^[0-9]+$ ]] || last_notified=0
  [[ "$last_release"  =~ ^[0-9]+$ ]] || last_release=0

  # Manual reset: user deleted/emptied active.txt while the monitor
  # believed a nudge was in effect. Treat as "I'm taking a break now"
  # — clear the streak, fire a release notification if the prior
  # streak was significant, and skip the rest of this poll.
  active_empty=0
  [[ ! -s "$ACTIVE_FILE" ]] && active_empty=1
  if [[ -n "$last_tier" ]] && (( active_empty == 1 )); then
    prior_streak=$(( last_event - streak_start ))
    (( prior_streak < 0 )) && prior_streak=0
    slog "manual_reset prior_streak_min=$(( prior_streak / 60 )) prior_tier=${last_tier}"
    emit_tier_change "$last_tier" "" "$(( prior_streak / 60 ))" "manual_reset"
    if [[ "$last_tier" == "block" ]]; then
      last_release=$now
      send_notification "Claude Code: unblocked" "Manual reset. You can prompt again." urgent
      play_audio "$(yaml_get release_audio_file)"
    fi
    streak_start=$now
    last_event=$now
    last_tier=""
    write_state "$last_event" "$streak_start" "$last_notified" "$last_release" "$last_tier"
    refresh_menubar
    sleep "$POLL_INTERVAL"
    continue
  fi

  if (( latest > last_event )); then
    gap=$(( latest - last_event ))
    if (( last_event == 0 || gap > IDLE_THRESHOLD )); then
      if (( last_event > 0 )); then
        streak_len=$(( last_event - streak_start ))
        slog "break_end prior_streak_min=$(( streak_len / 60 )) gap_min=$(( gap / 60 )) prior_tier=${last_tier}"
        # Only block-tier streaks trigger a release ping. Nudge
        # idle-crossings don't: the user just wants to know when
        # a refusal has lifted, not every time they step away
        # mid-nudge. (Normally the idle-crossing branch below
        # fires the release *while* the user is still away, but
        # we keep this path too for the edge case where the poll
        # cadence races the user's return prompt.)
        if [[ "$last_tier" == "block" ]]; then
          last_release=$now
          slog "release prior_streak_min=$(( streak_len / 60 ))"
          send_notification "Claude Code: unblocked" "Break registered. You can prompt again." urgent
          play_audio "$(yaml_get release_audio_file)"
        fi
      fi
      if [[ -n "$last_tier" ]]; then
        # streak_len is set above only when last_event > 0; guard.
        emit_tier_change "$last_tier" "" "$(( ${streak_len:-0} / 60 ))" "idle_reset"
      fi
      streak_start=$latest
      clear_nudge
      last_tier=""
    fi
    last_event=$latest
  fi

  # Currently coding = last event is within idle threshold of now.
  if (( last_event > 0 )) && (( now - last_event < IDLE_THRESHOLD )); then
    active_streak=$(( now - streak_start ))
    tier=""
    if   (( active_streak >= BLOCK_THRESHOLD )); then tier=block
    elif (( active_streak >= NUDGE_THRESHOLD )); then tier=nudge
    fi
    if [[ -n "$tier" ]]; then
      mins=$(( active_streak / 60 ))
      # Only rewrite active.txt on tier transitions. Rewriting every
      # poll causes two problems: different Claude Code sessions
      # prompting seconds apart see different {mins} values, and the
      # mtime churn breaks any "fire once per tier-epoch" gating the
      # hook might want to do. Freeze the message at the moment the
      # tier flips; it stays stable until the next transition.
      if [[ "$last_tier" != "$tier" ]]; then
        write_nudge "$mins" "$tier"
        emit_tier_change "$last_tier" "$tier" "$mins" "threshold_crossed"
        last_tier=$tier
        # Synchronous on transition — narrative must exist before the
        # user's next prompt hits hook.sh for it to be injected.
        run_explainer
      fi
      if (( now - last_notified >= NOTIFY_COOLDOWN )); then
        notify "$mins" "$tier"
        slog "nudged tier=${tier} streak_min=${mins}"
        last_notified=$now
      fi
    else
      if [[ -n "$last_tier" ]]; then
        emit_tier_change "$last_tier" "" "$mins" "idle_reset"
      fi
      clear_nudge
      last_tier=""
    fi
  else
    # On a break right now — no nudge needed. If we were in a tier
    # on the prior poll and the streak was long enough to matter,
    # fire the release exactly once at the moment the idle timer
    # crossed the threshold (not on the next prompt — the user
    # wants to hear "break registered" while they're still away,
    # not when they come back).
    if [[ -n "$last_tier" ]]; then
      prior_streak=$(( last_event - streak_start ))
      (( prior_streak < 0 )) && prior_streak=0
      slog "break_end prior_streak_min=$(( prior_streak / 60 )) prior_tier=${last_tier}"
      # Release sound only fires on BLOCK lift — the one moment
      # that actually matters (the refusal has stopped). Firing on
      # every nudge-tier idle crossing would ping the user every
      # time they step away for a few minutes mid-session, which
      # is noise, not signal.
      if [[ "$last_tier" == "block" ]]; then
        last_release=$now
        slog "release prior_streak_min=$(( prior_streak / 60 ))"
        send_notification "Claude Code: unblocked" "Break registered. You can prompt again." urgent
        play_audio "$(yaml_get release_audio_file)"
      fi
      # Pre-seed last_event so the "user prompted after idle gap"
      # path in the next poll doesn't *also* fire a second release
      # for the same streak. The next real prompt will update
      # last_event normally via the latest-mtime read.
      emit_tier_change "$last_tier" "" "$(( prior_streak / 60 ))" "idle_reset"
      last_event=$now
      streak_start=$now
    fi
    clear_nudge
    last_tier=""
  fi

  # Background refresh while a tier is active so late-arriving tool
  # events (failures, retries) work their way into the narrative. Cap
  # at explainer_refresh_seconds so we don't thrash the CPU.
  if [[ -n "$last_tier" ]] && is_explainer_enabled; then
    refresh_interval=$(yaml_int explainer_refresh_seconds); refresh_interval=${refresh_interval:-60}
    if (( now - explainer_last_run >= refresh_interval )); then
      run_explainer &
    fi
  fi

  write_state "$last_event" "$streak_start" "$last_notified" "$last_release" "$last_tier"
  sleep "$POLL_INTERVAL"
done
