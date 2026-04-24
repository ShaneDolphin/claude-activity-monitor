"""Narrative templates for each rule match, keyed by explainer_tone.

Long narrative: concatenation of up to 3 top-weighted matches, separated
by blank lines. Goes into Claude's context and the SwiftBar dropdown.

Short reason: one match, one line, capped to ~40 chars. Goes into the
statusline suffix."""

from __future__ import annotations

from .rules import Match


_TEMPLATES_LONG = {
    "gentle": {
        "thrashing_file": "You've edited {path} {count} times in the last few minutes. That's usually the moment to step away and come back with a plan.",
        "test_fix_loop": "Your test command has failed {fail_count} times recently, with edits in between. This is the classic 'one more fix' spiral — the fix usually comes after the break.",
        "fighting_the_block": "You've hit the block {attempt_count} times since it fired. The block is working as designed; every attempt just confirms the monitor was right to stop you.",
        "timeout_pileup": "{count} commands have timed out recently, most recently `{last_target}`. Fresh eyes catch what a tired debugger can't.",
        "context_thrashing": "You've touched {distinct_files} different files recently ({top_files}). A break lets you return with a clearer map of what you're actually trying to change.",
        "grinding_past_nudge": "You've sent {prompts_since_nudge} prompts since the nudge fired. The nudge was the polite one; the block is next.",
        "plain_streak": "No single red flag — just a long session: {streak_min} minutes of continuous prompting. Breaks are preventive, not only reactive.",
    },
    "blunt": {
        "thrashing_file": "Stop. You've edited {path} {count} times. You're not fixing it anymore, you're thrashing.",
        "test_fix_loop": "{fail_count} test failures with edits between. Walk away. Come back with a theory, not another guess.",
        "fighting_the_block": "{attempt_count} blocked attempts. The answer is still no. Take the break.",
        "timeout_pileup": "{count} timeouts, latest was `{last_target}`. Your machine is telling you something your brain already knows.",
        "context_thrashing": "{distinct_files} different files in minutes. You've lost the plot. Find it again after a walk.",
        "grinding_past_nudge": "{prompts_since_nudge} prompts past the nudge. The block is coming either way.",
        "plain_streak": "{streak_min} minutes straight. Stop now or stop later.",
    },
    "dry": {
        "thrashing_file": "File {path} has been edited {count} times in this window; likely unproductive iteration.",
        "test_fix_loop": "Detected {fail_count} test failures interleaved with edits. Pattern indicates fix-by-guess.",
        "fighting_the_block": "{attempt_count} post-block prompt attempts. Block is operating nominally.",
        "timeout_pileup": "{count} tool timeouts in window. Last target: `{last_target}`.",
        "context_thrashing": "{distinct_files} distinct files edited recently ({top_files}).",
        "grinding_past_nudge": "{prompts_since_nudge} prompts since nudge fired.",
        "plain_streak": "Continuous session: {streak_min} min. No specific anomaly.",
    },
}


_TEMPLATES_SHORT = {
    "thrashing_file": "thrashing {path}",
    "test_fix_loop": "{fail_count} test fails",
    "fighting_the_block": "{attempt_count} blocked attempts",
    "timeout_pileup": "{count} timeouts",
    "context_thrashing": "{distinct_files} files touched",
    "grinding_past_nudge": "{prompts_since_nudge} past nudge",
    "plain_streak": "{streak_min}m straight",
}


def _fmt_params(params: dict) -> dict:
    out = dict(params)
    if "top_files" in out and isinstance(out["top_files"], list):
        files = out["top_files"]
        out["top_files"] = ", ".join(f"`{f}`" for f in files[:3])
    if "path" in out and isinstance(out["path"], str):
        basename = out["path"].rsplit("/", 1)[-1]
        out.setdefault("path_basename", basename)
    return out


def render_long(matches: list[Match], tone: str = "gentle", top_n: int = 3) -> str:
    if not matches:
        return ""
    tpl_set = _TEMPLATES_LONG.get(tone, _TEMPLATES_LONG["gentle"])
    parts: list[str] = []
    for m in matches[:top_n]:
        tpl = tpl_set.get(m.key)
        if not tpl:
            continue
        try:
            parts.append(tpl.format(**_fmt_params(m.params)))
        except (KeyError, IndexError):
            continue
    return "\n\n".join(parts)


def render_short(matches: list[Match], limit: int = 40) -> str:
    if not matches:
        return ""
    m = matches[0]
    tpl = _TEMPLATES_SHORT.get(m.key, "")
    if not tpl:
        return ""
    try:
        params = _fmt_params(m.params)
        if "path" in params and isinstance(params["path"], str):
            # prefer basename in short form to stay under limit
            params["path"] = params.get("path_basename", params["path"])
        text = tpl.format(**params)
    except (KeyError, IndexError):
        return ""
    if len(text) > limit:
        text = text[: limit - 1] + "…"
    return text
