"""The answer prompt: structure of the request and of the parsed card. All names, facts and questions are invented."""

import pytest

from verse_brain.runtime import answer_prompt as A
from verse_brain.runtime.prompt import Turn

PACK = "## ANSWER BANK\n[b001] Q (en): How many kiosks run today?\nSAY: Seven kiosks run today.\n- They say: hello first.\n"
PARAMS = {"model": "m", "max_tokens": 800}


def read(text, call_type="interview", chunk=3):
    r = A.AnswerReader(call_type)
    kinds = []
    for i in range(0, len(text), chunk):
        kinds += r.feed(text[i:i + chunk])
    return r.card, kinds + r.close()


def turns(n):
    return [Turn(f"r{i}", "remote" if i % 2 else "me", f"line {i}") for i in range(n)]


# ---- the system text
@pytest.mark.parametrize("call_type", A.CALL_TYPES)
def test_no_placeholder_is_left(call_type):
    text = A.system_text(call_type)
    assert "{" not in text and "}" not in text
    assert "[Alex Rivera] lines are his" in text


def test_only_interviews_know_maybe_and_ask_when_unsure():
    iv, work, private = (A.system_text(t) for t in A.CALL_TYPES)
    assert "MAYBE:" in iv and "probably want something from him, write ASK" in iv
    assert "MAYBE" not in work and "If unsure, write SKIP." in work
    assert private == work


def test_unknown_call_type_is_an_error():
    with pytest.raises(ValueError):
        A.system_text("career")


def test_ask_limit_can_be_shortened():
    assert "at most 6 words, with" in A.system_text("work", ask_words=6)


@pytest.mark.parametrize("about", [None, "ABOUT ALEX RIVERA\n- me:m001 Speaks Dutch\n"])
def test_zero_thinking_is_the_last_thing_in_the_system_prompt(about):
    on = A.system_blocks("work", about=about)
    assert on[-1]["text"].endswith(A.ZERO_THINKING)
    assert sum(A.ZERO_THINKING in b["text"] for b in on) == 1
    assert not any(A.ZERO_THINKING in b["text"] for b in A.system_blocks("work", about=about, zero_thinking=False))
    assert [("cache_control" in b) for b in on] == [False] * (len(on) - 1) + [True]


# ---- the request
def test_a_longer_transcript_only_appends():
    def prefix(n):
        r = A.build_request(PARAMS, "work", PACK, turns(n), A.answer_tail(["q"], "en", "work"))
        return r["system"], [b["text"] for b in r["messages"][0]["content"][:-1]]
    (s1, a), (s2, b) = prefix(9), prefix(10)
    assert s1 == s2 and b[:len(a)] == a and len(b) == len(a) + 1


def test_cache_breakpoints_stay_within_the_api_limit():
    r = A.build_request(PARAMS, "work", PACK, turns(9), "tail", about="ABOUT")
    blocks = r["system"] + r["messages"][0]["content"]
    assert sum("cache_control" in b for b in blocks) == 3
    assert "cache_control" not in blocks[-1]


def test_stored_answers_lose_the_output_label():
    text = A.build_request(PARAMS, "work", PACK, [], "tail")["messages"][0]["content"][0]["text"]
    assert "\nA: Seven kiosks run today." in text and "\nSAY:" not in text
    assert "They say: hello first." in text


def test_tail_marks_the_newest_piece_and_ends_with_the_words():
    one = A.answer_tail(["Where do you  live"], "en", "work")
    assert one.splitlines() == ["Language: English", "Call: work", "LATEST FROM THE OTHER SIDE:", "Where do you live", A.REPLY_AT_ONCE]
    assert A.answer_tail(["Where do you  live"], "en", "work", zero_thinking=False).splitlines() == one.splitlines()[:-1]
    two = A.answer_tail(["So the kiosks", "how many"], "it", "interview", on_screen=["SAY: a"], last_used=["SAY: b"]).splitlines()
    assert two[0] == "Language: Italian"
    assert two[-3:] == ["So the kiosks", "NEWEST PIECE OF THE SAME TURN: how many", A.REPLY_AT_ONCE]
    assert two.index("SAY: a") < two.index("THE LAST CARD HE USED:") < two.index("SAY: b")


def test_window_moves_in_steps_and_never_exceeds_its_size():
    starts = [A.window_start(n, 40) for n in range(200)]
    assert all(n - s <= 40 for n, s in enumerate(starts))
    assert starts == sorted(starts) and all(s % A.BP2_EVERY == 0 for s in starts)
    assert len(set(starts[:101])) == 4                         # 0, 20, 40, 60: not a new prefix with every turn
    assert A.window_start(500, None) == 0


# ---- the answer
def test_full_card():
    c, kinds = read("ASK: how many kiosks run\nSAY: Seven run today. [f001]\n- Two are in Utrecht. [me:m002, said]\nADD: the opening date\n")
    assert kinds == ["ask", "say", "point", "add"]
    assert (c.verdict, c.ask, c.say, c.points, c.add) == (
        "ask", "how many kiosks run", "Seven run today.", ["Two are in Utrecht."], "the opening date")
    assert c.refs == [["f001"], ["me:m002", "said"]]
    assert c.lines() == ["ASK: how many kiosks run", "SAY: Seven run today.", "- Two are in Utrecht."]


@pytest.mark.parametrize("text", ["SKIP", "SKIP\n", "SKIP - they are explaining", "**SKIP**"])
def test_skip_ends_the_answer(text):
    c, kinds = read(text + "\nSAY: never shown")
    assert c.verdict == "skip" and kinds == ["skip"] and not c.say and c.settled


def test_maybe_is_a_hint_in_interviews_and_a_skip_elsewhere():
    c, _ = read("MAYBE: a reaction to the plan\nSAY: x")
    assert (c.verdict, c.ask, c.say) == ("maybe", "a reaction to the plan", "")
    c, _ = read("MAYBE: a reaction to the plan", "work")
    assert (c.verdict, c.ask) == ("skip", "")


def test_nofact_replaces_say():
    c, kinds = read("ASK: whether he has been to Oslo\nNOFACT\nSAY: No, not yet.")
    assert kinds == ["ask", "nofact", "dropped"] and c.nofact and not c.say and c.settled


@pytest.mark.parametrize("text, ack, cue, why", [("I see what you mean", True, True, "ack"), ("Good point", False, False, "short"),
                                                 ("And why?", False, True, None), ("and the thing you", False, False, None), ("", False, False, "short")])
def test_only_acknowledgements_and_very_short_turns_cause_no_request(text, ack, cue, why):
    assert A.skip_reason(text, ack=ack, cue=cue) == why


def test_a_key_press_and_the_answer_it_replaces_are_named_before_the_words():
    lines = A.answer_tail(["Where do you live"], "en", "private", key=True, avoid="In Utrecht.").splitlines()
    assert lines[2:] == [A.KEY_PRESSED, A.ANOTHER_ANSWER, "SAY: In Utrecht.", "LATEST FROM THE OTHER SIDE:", "Where do you live", A.REPLY_AT_ONCE]


def test_answer_without_a_decision_is_shown_without_a_header():
    c, _ = read("SAY: Seven run today.")
    assert (c.verdict, c.ask, c.say) == ("ask", "", "Seven run today.")


@pytest.mark.parametrize("text", ["Here is a card", "ASK:", "- a point first", "ADD: a date", "NOFACT"])
def test_malformed_first_line(text):
    c, kinds = read(text + "\nSAY: Seven.")
    assert c.malformed and c.verdict is None and kinds == ["malformed"] and not c.say


def test_lines_without_a_place_are_dropped():
    c, kinds = read("ASK: a\nADD: a date\n- early\nSAY: b\n- 1\n- 2\n- 3\n- 4\nSAY: again\n")
    assert kinds == ["ask", "dropped", "dropped", "say", "point", "point", "point", "dropped", "dropped"]
    assert c.points == ["1", "2", "3"] and c.say == "b" and c.add == ""


def test_only_a_header_is_not_settled():
    r = A.AnswerReader("work")
    r.feed("ASK: a\nSAY: half a li")
    assert not r.card.settled and r.card.say == ""
    r.feed("ne\n")
    assert r.card.settled and r.card.say == "half a line"


def test_brackets_that_are_no_source_stay():
    assert A.split_refs("Say [pause] seven [f010 f011] now") == ("Say [pause] seven now", ["f010", "f011"])


def test_size_problems():
    long = " ".join(["w"] * 19)
    assert A.size_problems(A.Card("ask", ask=long, say=long, points=[long], add=long)) == [
        "ask_long", "say_long", "point_long", "add_long"]
    assert A.size_problems(A.Card("ask", ask="a b", say="c", points=["d"])) == []
    assert A.size_problems(A.Card("ask", ask="a b c d e f g"), ask_words=6) == ["ask_long"]
