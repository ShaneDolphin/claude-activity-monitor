"""Reader and Pydantic model for stats/events.jsonl.

Lenient: any line that fails to parse is skipped with a stderr note. The
analyzer should never fail the whole run on one corrupt event."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Literal, Optional

from pydantic import BaseModel, Field


EventType = Literal[
    "prompt",
    "blocked_attempt",
    "tool_use",
    "tool_fail",
    "file_edit",
    "tier_change",
    "monitor_heartbeat",
]


class Event(BaseModel):
    ts: int
    ts_ms: int = 0
    type: EventType
    session_id: Optional[str] = None
    seq: int = 0

    tool: Optional[str] = None
    target: Optional[str] = None
    ok: Optional[bool] = None
    error: Optional[str] = None
    error_class: Optional[str] = None
    duration_ms: Optional[int] = None

    path: Optional[str] = None
    mode: Optional[str] = None
    bytes_changed: Optional[int] = None

    tier: Optional[str] = None
    prompt_chars: Optional[int] = None
    cwd: Optional[str] = None
    streak_min_at_block: Optional[int] = None
    streak_min: Optional[int] = None

    # `from` is reserved in Python; map via alias.
    from_: Optional[str] = Field(default=None, alias='from')
    to: Optional[str] = None
    reason: Optional[str] = None

    model_config = {"populate_by_name": True, "extra": "ignore"}


def read_events(path: str | Path, since_ts: int = 0, max_events: int = 2000) -> list[Event]:
    p = Path(path)
    if not p.exists():
        return []
    try:
        lines = p.read_text(errors='replace').splitlines()
    except OSError as e:
        sys.stderr.write(f"[causal] read_events: {e}\n")
        return []

    if len(lines) > max_events:
        lines = lines[-max_events:]

    out: list[Event] = []
    for ln in lines:
        ln = ln.strip()
        if not ln:
            continue
        try:
            obj = json.loads(ln)
            ev = Event(**obj)
        except Exception as e:
            sys.stderr.write(f"[causal] skip bad event: {e}\n")
            continue
        if ev.ts < since_ts:
            continue
        out.append(ev)

    out.sort(key=lambda e: (e.ts_ms or e.ts * 1000, e.seq))
    return out
