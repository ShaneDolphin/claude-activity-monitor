"""Causal rules — pattern-match recent events, emit Matches for the renderer.

Each rule looks for a specific event shape inside a sliding time window
and returns a Match with a narrative key plus params for templating. The
caller picks the top-weighted matches for the long narrative and the
single top match for the short statusline reason.

PyRapide is used to build a Poset (partially-ordered event set) from the
event list so the DAG is available for visualization; the rule logic
itself runs over the flat chronological list for simplicity and speed.
PyRapide's own Pattern DSL could replace this eventually but isn't
required to ship the feature."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Optional

from .events import Event


@dataclass
class Match:
    key: str
    weight: int
    params: dict
    edges: list[tuple[Event, Event]] = field(default_factory=list)


DEFAULT_THRESHOLDS = {
    "thrash_file_count": 3,
    "thrash_window_seconds": 300,
    "test_loop_window_seconds": 600,
    "blocked_retry_count": 2,
    "timeout_pileup_count": 2,
    "timeout_pileup_window_seconds": 900,
    "context_thrash_files": 6,
    "context_thrash_window_seconds": 600,
    "nudge_grind_prompts": 3,
}


_TEST_CMD_MARKERS = ("test", "pytest", "jest", "vitest", "mocha", "rspec", "go test", "cargo test")


def _is_test_cmd(target: Optional[str]) -> bool:
    if not target:
        return False
    low = target.lower()
    return any(m in low for m in _TEST_CMD_MARKERS)


def _rule_thrashing_file(events: list[Event], t: dict) -> Optional[Match]:
    window = t["thrash_window_seconds"]
    need = t["thrash_file_count"]
    edits = [e for e in events if e.type == "file_edit" and e.path]
    if not edits:
        return None
    by_path: dict[str, list[Event]] = {}
    for e in edits:
        by_path.setdefault(e.path or "", []).append(e)
    best: Optional[tuple[str, list[Event]]] = None
    for path, evs in by_path.items():
        for i in range(len(evs)):
            j = i
            while j < len(evs) and evs[j].ts - evs[i].ts <= window:
                j += 1
            run = evs[i:j]
            if len(run) >= need and (best is None or len(run) > len(best[1])):
                best = (path, run)
    if best is None:
        return None
    path, run = best
    edges = [(run[k], run[k + 1]) for k in range(len(run) - 1)]
    return Match(
        key="thrashing_file",
        weight=8,
        params={"path": path, "count": len(run)},
        edges=edges,
    )


def _rule_test_fix_loop(events: list[Event], t: dict) -> Optional[Match]:
    window = t["test_loop_window_seconds"]
    fails = [e for e in events if e.type == "tool_fail" and e.tool == "Bash" and _is_test_cmd(e.target)]
    if len(fails) < 2:
        return None
    run: list[Event] = []
    for f in fails:
        if not run or f.ts - run[0].ts <= window:
            run.append(f)
        else:
            if len(run) >= 2 and _has_edit_between(events, run[0], run[-1]):
                break
            run = [f]
    if len(run) >= 2 and _has_edit_between(events, run[0], run[-1]):
        edges = [(run[k], run[k + 1]) for k in range(len(run) - 1)]
        return Match(
            key="test_fix_loop",
            weight=9,
            params={"fail_count": len(run)},
            edges=edges,
        )
    return None


def _has_edit_between(events: list[Event], a: Event, b: Event) -> bool:
    return any(e.type == "file_edit" and a.ts < e.ts < b.ts for e in events)


def _rule_fighting_the_block(events: list[Event], t: dict) -> Optional[Match]:
    need = t["blocked_retry_count"]
    last_block_idx = None
    for i, e in enumerate(events):
        if e.type == "tier_change" and e.to == "block":
            last_block_idx = i
    if last_block_idx is None:
        return None
    attempts = [e for e in events[last_block_idx + 1:] if e.type == "blocked_attempt"]
    if len(attempts) < need:
        return None
    return Match(
        key="fighting_the_block",
        weight=10,
        params={"attempt_count": len(attempts)},
        edges=[(events[last_block_idx], attempts[0])] + [(attempts[k], attempts[k + 1]) for k in range(len(attempts) - 1)],
    )


def _rule_timeout_pileup(events: list[Event], t: dict) -> Optional[Match]:
    window = t["timeout_pileup_window_seconds"]
    need = t["timeout_pileup_count"]
    timeouts = [e for e in events if e.type == "tool_fail" and e.error_class == "timeout"]
    for i in range(len(timeouts)):
        run = [timeouts[i]]
        for j in range(i + 1, len(timeouts)):
            if timeouts[j].ts - run[0].ts <= window:
                run.append(timeouts[j])
            else:
                break
        if len(run) >= need:
            last_target = run[-1].target or "?"
            edges = [(run[k], run[k + 1]) for k in range(len(run) - 1)]
            return Match(
                key="timeout_pileup",
                weight=7,
                params={"count": len(run), "last_target": last_target},
                edges=edges,
            )
    return None


def _rule_context_thrashing(events: list[Event], t: dict) -> Optional[Match]:
    window = t["context_thrash_window_seconds"]
    need = t["context_thrash_files"]
    edits = [e for e in events if e.type == "file_edit" and e.path]
    if not edits:
        return None
    for i in range(len(edits)):
        window_edits = [e for e in edits[i:] if e.ts - edits[i].ts <= window]
        distinct = {e.path for e in window_edits}
        if len(distinct) >= need:
            top_list = list(distinct)[:4]
            edges = [(window_edits[k], window_edits[k + 1]) for k in range(len(window_edits) - 1)]
            return Match(
                key="context_thrashing",
                weight=6,
                params={"distinct_files": len(distinct), "top_files": top_list},
                edges=edges,
            )
    return None


def _rule_grinding_past_nudge(events: list[Event], t: dict) -> Optional[Match]:
    need = t["nudge_grind_prompts"]
    last_nudge_idx = None
    for i, e in enumerate(events):
        if e.type == "tier_change" and e.to == "nudge":
            last_nudge_idx = i
    if last_nudge_idx is None:
        return None
    prompts = [e for e in events[last_nudge_idx + 1:] if e.type == "prompt" and e.tier == "nudge"]
    if len(prompts) < need:
        return None
    edges = [(events[last_nudge_idx], prompts[0])] + [(prompts[k], prompts[k + 1]) for k in range(len(prompts) - 1)]
    return Match(
        key="grinding_past_nudge",
        weight=5,
        params={"prompts_since_nudge": len(prompts)},
        edges=edges,
    )


def _rule_plain_streak_fallback(events: list[Event], streak_min: int) -> Match:
    return Match(
        key="plain_streak",
        weight=1,
        params={"streak_min": streak_min},
    )


def apply_rules(events: list[Event], thresholds: dict, streak_min: int = 0) -> list[Match]:
    """Run every rule against the event list; return non-empty matches.

    Always returns at least one match (the plain_streak fallback) so the
    renderer has something to say when no interesting pattern is present."""
    t = {**DEFAULT_THRESHOLDS, **(thresholds or {})}
    matches: list[Match] = []
    for rule in (
        _rule_thrashing_file,
        _rule_test_fix_loop,
        _rule_fighting_the_block,
        _rule_timeout_pileup,
        _rule_context_thrashing,
        _rule_grinding_past_nudge,
    ):
        m = rule(events, t)
        if m is not None:
            matches.append(m)
    if not matches:
        matches.append(_rule_plain_streak_fallback(events, streak_min))
    matches.sort(key=lambda m: m.weight, reverse=True)
    return matches


def build_poset(events: list[Event]):
    """Build a pyrapide Poset of the events for visualization.

    PyRapide is imported lazily so analyze.main can intercept an import
    failure and still produce the rule-based narrative — the Poset is
    only needed for the Mermaid diagram.

    Returns None if pyrapide is not importable."""
    try:
        from pyrapide import Poset, Event as PREvent  # type: ignore
    except Exception:
        return None
    try:
        pr_events = [
            PREvent(
                name=e.type,
                timestamp=e.ts_ms or e.ts * 1000,
                payload={
                    k: v for k, v in e.model_dump(exclude_none=True).items()
                    if k not in {"ts", "ts_ms", "type"}
                },
            )
            for e in events
        ]
        return Poset(pr_events)
    except Exception:
        return None
