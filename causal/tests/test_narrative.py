from causal.narrative import render_long, render_short
from causal.rules import Match


def test_render_long_includes_file_and_count_for_thrashing():
    m = Match(key="thrashing_file", weight=8, params={"path": "src/foo.py", "count": 4})
    out = render_long([m], tone="gentle")
    assert "src/foo.py" in out
    assert "4" in out


def test_render_long_handles_multiple_matches_joined_by_blank_line():
    ms = [
        Match(key="thrashing_file", weight=8, params={"path": "a.py", "count": 3}),
        Match(key="timeout_pileup", weight=7, params={"count": 2, "last_target": "npm test"}),
    ]
    out = render_long(ms, tone="gentle")
    assert "a.py" in out
    assert "npm test" in out
    assert "\n\n" in out


def test_render_short_mentions_file_basename_only():
    m = Match(key="thrashing_file", weight=8, params={"path": "deeply/nested/path/to/foo.py", "count": 5})
    out = render_short([m])
    assert "foo.py" in out
    assert "deeply/nested" not in out


def test_render_short_respects_limit():
    m = Match(key="thrashing_file", weight=8, params={"path": "x" * 200, "count": 3})
    out = render_short([m], limit=40)
    assert len(out) <= 40


def test_render_short_empty_for_no_matches():
    assert render_short([]) == ""


def test_render_long_empty_for_no_matches():
    assert render_long([]) == ""


def test_tone_selection_changes_output():
    m = Match(key="plain_streak", weight=1, params={"streak_min": 65})
    gentle = render_long([m], tone="gentle")
    blunt = render_long([m], tone="blunt")
    assert gentle != blunt
    assert "65" in gentle
    assert "65" in blunt


def test_unknown_tone_falls_back_to_gentle():
    m = Match(key="plain_streak", weight=1, params={"streak_min": 30})
    out = render_long([m], tone="nonexistent")
    assert "30" in out
