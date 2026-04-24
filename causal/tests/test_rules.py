from pathlib import Path

from causal.events import read_events
from causal.rules import apply_rules, DEFAULT_THRESHOLDS


FIXTURES = Path(__file__).parent / "fixtures"


def _keys(matches):
    return [m.key for m in matches]


def test_thrashing_rule_fires_on_repeated_edits_same_file():
    events = read_events(FIXTURES / "thrashing.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS)
    assert "thrashing_file" in _keys(matches)
    top = next(m for m in matches if m.key == "thrashing_file")
    assert top.params["path"] == "src/foo.py"
    assert top.params["count"] >= 3


def test_test_fix_loop_fires_on_interleaved_fails_and_edits():
    events = read_events(FIXTURES / "test_fix_loop.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS)
    assert "test_fix_loop" in _keys(matches)


def test_fighting_the_block_fires_on_post_block_retries():
    events = read_events(FIXTURES / "blocked_retries.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS)
    assert "fighting_the_block" in _keys(matches)
    m = next(m for m in matches if m.key == "fighting_the_block")
    assert m.params["attempt_count"] == 3


def test_clean_session_falls_back_to_plain_streak():
    events = read_events(FIXTURES / "clean_session.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS, streak_min=65)
    assert _keys(matches) == ["plain_streak"]
    assert matches[0].params["streak_min"] == 65


def test_empty_events_still_returns_fallback():
    matches = apply_rules([], DEFAULT_THRESHOLDS, streak_min=42)
    assert _keys(matches) == ["plain_streak"]
    assert matches[0].params["streak_min"] == 42


def test_rules_return_at_least_one_match_on_any_input():
    events = read_events(FIXTURES / "clean_session.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS)
    assert len(matches) >= 1


def test_matches_sorted_by_weight_descending():
    events = read_events(FIXTURES / "blocked_retries.jsonl")
    matches = apply_rules(events, DEFAULT_THRESHOLDS)
    weights = [m.weight for m in matches]
    assert weights == sorted(weights, reverse=True)
