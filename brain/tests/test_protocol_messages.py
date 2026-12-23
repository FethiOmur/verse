"""protocol/messages.json, the contract between the app and the brain: its examples follow its own rules, and it says what the brain's
constants say. `problems` is the check another test can use on a message it caught."""

from __future__ import annotations

import copy
import json
import re
from pathlib import Path

import pytest

from verse_brain.runtime import protocol as P
from verse_brain.runtime.call import CALL_TYPES

SPEC = json.loads((Path(__file__).resolve().parents[2] / "protocol" / "messages.json").read_text(encoding="utf-8"))
MESSAGES, EXAMPLES = SPEC["messages"], SPEC["examples"]
STEPS = [(ex["name"], sender, msg) for ex in EXAMPLES for step in ex["steps"] for sender, msg in step.items()]

IS = {
    "string": lambda v: isinstance(v, str),
    "bool": lambda v: isinstance(v, bool),
    "int": lambda v: isinstance(v, int) and not isinstance(v, bool),
    "number": lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    "strings": lambda v: isinstance(v, list) and all(isinstance(x, str) for x in v),
    "ints": lambda v: isinstance(v, list) and all(IS["int"](x) for x in v),
    "object": lambda v: isinstance(v, dict),
}


def _field_problems(fields: dict, obj: dict, at: str = "") -> list[str]:
    out = [f"{at}{k} is not declared" for k in obj if k not in fields]
    for name, f in fields.items():
        if name not in obj:
            if f.get("required"):
                out.append(f"{at}{name} is missing")
            continue
        v = obj[name]
        if v is None:
            if not f.get("null"):
                out.append(f"{at}{name} is null")
        elif not IS[f["type"]](v):
            out.append(f"{at}{name} is not {f['type']}")
        elif "values" in f and v not in f["values"]:
            out.append(f"{at}{name} has an unknown value")
        elif "max" in f and len(v) > f["max"]:
            out.append(f"{at}{name} is too long")
        elif f["type"] == "object":
            out += _field_problems(f["fields"], v, f"{at}{name}.")
    return out


def problems(msg: dict) -> list[str]:
    """Everything that is wrong with one message by the contract; empty when it is right."""
    spec = MESSAGES.get(msg.get("type"))
    if spec is None:
        return ["unknown type"]
    out = _field_problems(spec["fields"], msg)
    if "by" not in spec:
        return out
    case = spec["cases"].get(msg.get(spec["by"]))
    if case is None:
        return out + [f"unknown {spec['by']}"]
    needs, may = case.get("needs", []), case.get("may", [])
    out += [f"{k} is missing here" for k in needs if k not in msg]
    out += [f"{k} does not belong here" for k in msg
            if k in spec["fields"] and not spec["fields"][k].get("required") and k not in needs and k not in may]
    out += [f"{k} has a value that does not belong here" for k, allowed in case.get("values", {}).items() if k in msg and msg[k] not in allowed]
    out += [f"{k} is not empty" for k in case.get("empty", []) if msg.get(k)]
    return out


# ---------------------------------------------------------------- the contract itself
@pytest.mark.parametrize("name", list(MESSAGES))
def test_the_description_of_a_message_is_complete(name):
    spec = MESSAGES[name]
    fields = spec["fields"]
    assert spec["from"] in ("app", "brain") and fields["type"]["values"] == [name]
    nested = [g for f in fields.values() for g in f.get("fields", {}).values()]
    for f in [*fields.values(), *nested]:
        assert f["type"] in IS and set(f) <= {"type", "required", "null", "values", "max", "doc", "fields"}
        assert (f["type"] == "object") == ("fields" in f)
    if "by" in spec:
        assert fields[spec["by"]].get("required")
        for case in spec["cases"].values():
            assert set(case) <= {"needs", "may", "values", "empty", "doc"}
            assert {*case.get("needs", []), *case.get("may", []), *case.get("values", {}), *case.get("empty", [])} <= set(fields)


def test_it_names_what_the_brain_names():
    assert SPEC["protocol"] == P.PROTOCOL
    assert {n for n, m in MESSAGES.items() if m["from"] == "app"} <= P.IN_TYPES
    assert set(MESSAGES["shown"]["fields"]) == {"type", "me_active", *P.SHOWN_NUMBERS, *P.SHOWN_NAMES}
    assert set(MESSAGES["status"]["cases"]) == P.STATUS_STATES
    assert set(MESSAGES["card_mark"]["fields"]["mark"]["values"]) == P.MARKS
    turn = MESSAGES["turn"]["fields"]
    assert set(turn["kind"]["values"]) == P.TURN_KINDS and set(turn["closed_by"]["values"]) == P.TURN_CLOSED_BY
    assert set(MESSAGES["control"]["fields"]["call_type"]["values"]) == set(CALL_TYPES)


# ---------------------------------------------------------------- the examples
@pytest.mark.parametrize("example", EXAMPLES, ids=lambda ex: ex["name"])
def test_every_message_of_an_example_follows_the_contract(example):
    for step in example["steps"]:
        (sender, msg), = step.items()
        assert problems(msg) == [], msg
        assert MESSAGES[msg["type"]]["from"] == sender


def test_the_examples_show_every_message_case_field_and_reason():
    seen = [m for _, _, m in STEPS]
    for name, spec in MESSAGES.items():
        mine = [m for m in seen if m["type"] == name]
        assert {k for m in mine for k in m} == set(spec["fields"]), name
    for name, by in (("card", "state"), ("control", "action")):
        assert {m[by] for m in seen if m["type"] == name} == set(MESSAGES[name]["cases"])
    for field in ("origin", "reason"):
        assert {m[field] for m in seen if m["type"] == "card" and field in m} == set(MESSAGES["card"]["fields"][field]["values"])


@pytest.mark.parametrize("example", EXAMPLES, ids=lambda ex: ex["name"])
def test_the_cards_of_an_example_keep_the_order_rules(example):
    last: dict[str, dict] = {}
    for step in example["steps"]:
        msg = step.get("brain")
        if msg is None or msg["type"] != "card":
            continue
        assert re.fullmatch(r"[\w.:-]{1,40}", msg["card_id"], re.ASCII)
        assert all(0 <= i < len(msg["points"]) for i in msg["covered"])
        before = last.get(msg["card_id"])
        if before is None:
            assert msg["rev"] == 1
        else:
            assert msg["rev"] - before["rev"] in (0, 1) and msg["origin"] == before["origin"]
            assert before["state"] in ("waiting", "partial") or before["state"] == msg["state"] == "final"
            if "say" in before:
                assert (msg["rev"], msg.get("say")) == (before["rev"], before["say"])
                assert msg["points"][:len(before["points"])] == before["points"]
        last[msg["card_id"]] = msg
    assert all(m["state"] not in ("waiting", "partial") for m in last.values()), "a card was begun and not ended"


# ---------------------------------------------------------------- the check finds what it should
def _card(state: str) -> dict:
    return copy.deepcopy(next(m for _, _, m in STEPS if m["type"] == "card" and m["state"] == state))


@pytest.mark.parametrize("state, change, problem", [
    ("final", {"sentence": "x"}, "sentence is not declared"),
    ("final", {"rev": None}, "rev is null"),
    ("final", {"rev": True}, "rev is not int"),
    ("final", {"origin": "key"}, "origin has an unknown value"),
    ("final", {"points": ["a", "b", "c", "d"]}, "points is too long"),
    ("final", {"reason": "failed"}, "reason does not belong here"),
    ("waiting", {"add": "the month"}, "add does not belong here"),
    ("waiting", {"points": ["a"]}, "points is not empty"),
    ("hint", {"reason": "failed"}, "reason has a value that does not belong here"),
    ("none", {"state": "gone"}, "unknown state"),
])
def test_a_wrong_message_is_found(state, change, problem):
    assert problem in problems(_card(state) | change)


@pytest.mark.parametrize("state, field, problem", [("final", "card_id", "card_id is missing"), ("final", "say", "say is missing here"),
                                                   ("none", "reason", "reason is missing here")])
def test_a_missing_field_is_found(state, field, problem):
    msg = _card(state)
    del msg[field]
    assert problem in problems(msg)


def test_a_wrong_nested_field_is_found():
    ready = copy.deepcopy(next(m for _, _, m in STEPS if m.get("state") == "ready" and m["notes"]))
    del ready["notes"]["answers"]
    assert problems(ready) == ["notes.answers is missing"]


@pytest.mark.parametrize("bad", [{"text": "So?"}, {"turn_id": "r1"}, {"turn_id": "r1", "text": 3}, {"turn_id": 1, "text": "So?"}])
def test_a_completed_turn_needs_its_id_and_its_text(bad):
    assert P.parse_line(json.dumps({"type": "turn_amend", "turn_id": "r1", "text": "So?"}))["text"] == "So?"
    with pytest.raises(ValueError):
        P.parse_line(json.dumps({"type": "turn_amend", **bad}))
    with pytest.raises(ValueError, match="unknown message type"):       # what an older brain says to it, and goes on
        P.parse_line(json.dumps({"type": "turn_amend_of_tomorrow", **bad}))
