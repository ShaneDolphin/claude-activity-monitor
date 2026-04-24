"""Minimal reader for the flat keys in config.yaml.

Mirrors monitor.sh:yaml_get for top-level scalars only (no nesting, no
block scalars — the explainer keys are all flat scalars). Keeps the
Python side dep-free (no PyYAML)."""

from __future__ import annotations

import re
from pathlib import Path


_SCALAR_RE = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$')


def load(config_path: str | Path) -> dict[str, str]:
    out: dict[str, str] = {}
    try:
        text = Path(config_path).read_text()
    except OSError:
        return out
    for line in text.splitlines():
        if line.startswith('#') or not line.strip():
            continue
        m = _SCALAR_RE.match(line)
        if not m:
            continue
        key, raw = m.group(1), m.group(2)
        raw = re.sub(r'\s+#.*$', '', raw).strip()
        if raw in ('|', '|-', '>'):
            continue
        if raw.startswith('"') and raw.endswith('"'):
            raw = raw[1:-1]
        elif raw.startswith("'") and raw.endswith("'"):
            raw = raw[1:-1]
        out[key] = raw
    return out


def get_int(cfg: dict[str, str], key: str, default: int) -> int:
    raw = cfg.get(key, '')
    try:
        return int(raw)
    except (TypeError, ValueError):
        return default


def get_bool(cfg: dict[str, str], key: str, default: bool) -> bool:
    raw = cfg.get(key, '').lower()
    if raw in ('true', 'yes', '1', 'on'):
        return True
    if raw in ('false', 'no', '0', 'off'):
        return False
    return default


def get_str(cfg: dict[str, str], key: str, default: str) -> str:
    return cfg.get(key, default) or default
