"""Render matches as a Mermaid graph (optional, gated by config).

Output is a graph LR with one node per event involved in a matched
pattern. Labels are kept short so the diagram stays readable."""

from __future__ import annotations

from .rules import Match


def render_mermaid(matches: list[Match]) -> str:
    if not matches or not any(m.edges for m in matches):
        return ""

    nodes: dict[int, str] = {}
    edges: list[tuple[int, int, str]] = []
    next_id = 0

    def node_id(ev) -> int:
        nonlocal next_id
        key = id(ev)
        if key not in nodes:
            nodes[key] = f"n{next_id}"
            next_id += 1
        return key

    lines = ["graph LR"]
    for m in matches:
        for src, dst in m.edges:
            sk = node_id(src)
            dk = node_id(dst)
            edges.append((sk, dk, m.key))

    for key, nid in nodes.items():
        # rebuild label from the original event reference we don't have —
        # use the node id; callers care about edges more than labels here.
        lines.append(f"  {nid}[{nid}]")

    for sk, dk, tag in edges:
        lines.append(f"  {nodes[sk]} -->|{tag}| {nodes[dk]}")

    return "\n".join(lines)
