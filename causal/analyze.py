"""CLI entrypoint invoked by monitor.sh on each active-tier tick.

    python -m causal.analyze --repo /path/to/claude-activity-monitor

Reads stats/events.jsonl, applies rules, and atomically writes three
files:
    stats/explainer_narrative.txt   — long narrative (hook injection + SwiftBar)
    stats/explainer_reason.txt      — short one-liner (statusline suffix)
    stats/explainer_graph.mmd       — Mermaid DAG (optional, gated by config)

Exits 0 on every failure mode (missing pyrapide, corrupt events.jsonl,
I/O errors) so monitor.sh's poll loop is never wedged by the explainer."""

from __future__ import annotations

import argparse
import os
import sys
import time
from pathlib import Path

from . import config as cfg_mod
from . import events as ev_mod
from . import narrative as narr_mod
from . import rules as rules_mod
from . import mermaid as mmd_mod


NARRATIVE_FILE = "stats/explainer_narrative.txt"
REASON_FILE = "stats/explainer_reason.txt"
GRAPH_FILE = "stats/explainer_graph.mmd"
EVENTS_FILE = "stats/events.jsonl"
CONFIG_FILE = "config.yaml"
STATE_FILE = "data/state.json"


def _atomic_write(path: Path, text: str) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def _streak_minutes(state_path: Path) -> int:
    try:
        import json
        data = json.loads(state_path.read_text())
        start = int(data.get("streak_start") or 0)
        if start == 0:
            return 0
        return max(0, (int(time.time()) - start) // 60)
    except Exception:
        return 0


def _thresholds_from_config(cfg: dict) -> dict:
    return {
        "thrash_file_count": cfg_mod.get_int(cfg, "explainer_thrash_file_count", 3),
        "thrash_window_seconds": cfg_mod.get_int(cfg, "explainer_thrash_window_seconds", 300),
        "test_loop_window_seconds": cfg_mod.get_int(cfg, "explainer_test_loop_window_seconds", 600),
        "blocked_retry_count": cfg_mod.get_int(cfg, "explainer_blocked_retry_count", 2),
        "timeout_pileup_count": cfg_mod.get_int(cfg, "explainer_timeout_pileup_count", 2),
        "timeout_pileup_window_seconds": cfg_mod.get_int(cfg, "explainer_timeout_pileup_window_seconds", 900),
        "context_thrash_files": cfg_mod.get_int(cfg, "explainer_context_thrash_files", 6),
        "context_thrash_window_seconds": cfg_mod.get_int(cfg, "explainer_context_thrash_window_seconds", 600),
        "nudge_grind_prompts": cfg_mod.get_int(cfg, "explainer_nudge_grind_prompts", 3),
    }


def run(repo: Path) -> int:
    cfg = cfg_mod.load(repo / CONFIG_FILE)
    enabled = cfg_mod.get_bool(cfg, "explainer_enabled", True)
    if not enabled:
        _atomic_write(repo / NARRATIVE_FILE, "")
        _atomic_write(repo / REASON_FILE, "")
        return 0

    max_events = cfg_mod.get_int(cfg, "explainer_max_events", 2000)
    tone = cfg_mod.get_str(cfg, "explainer_tone", "gentle")
    include_mermaid = cfg_mod.get_bool(cfg, "explainer_include_mermaid", False)

    events = ev_mod.read_events(repo / EVENTS_FILE, max_events=max_events)
    streak_min = _streak_minutes(repo / STATE_FILE)

    thresholds = _thresholds_from_config(cfg)
    matches = rules_mod.apply_rules(events, thresholds, streak_min=streak_min)

    long_text = narr_mod.render_long(matches, tone=tone)
    short_text = narr_mod.render_short(matches)

    _atomic_write(repo / NARRATIVE_FILE, long_text)
    _atomic_write(repo / REASON_FILE, short_text)

    if include_mermaid:
        # build_poset is best-effort — if pyrapide isn't installed, skip
        # silently. The rule-based narrative above does not depend on it.
        _ = rules_mod.build_poset(events)
        mmd = mmd_mod.render_mermaid(matches)
        _atomic_write(repo / GRAPH_FILE, mmd)

    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True, help="Path to claude-activity-monitor repo")
    args = parser.parse_args(argv)
    try:
        return run(Path(args.repo))
    except Exception as e:
        sys.stderr.write(f"[causal] analyze failed: {e}\n")
        try:
            repo = Path(args.repo)
            _atomic_write(repo / NARRATIVE_FILE, "")
            _atomic_write(repo / REASON_FILE, "")
        except Exception:
            pass
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
