"""The lines of the single answer route before he reads them (runtime/ground.py). All names, facts and figures are invented."""

import time

import pytest

from verse_brain.runtime import answer_prompt as AP
from verse_brain.runtime.ground import Material, numbers, shown_line

PACK = "## FACTS\n[f001] number | Seven kiosks sold 41,000 tickets in Utrecht. | 41000 | prep:L4\n[b001] Q (en): What is Lantern?\nA: The booking app.\n"
ABOUT = "[m201] Lantern | booking app | Alex built it with Ines.\n"


@pytest.mark.parametrize("kind, raw, shown", [
    ("say", "Seven run today. [f001, me:m201]", "Seven run today."), ("say", "Seven run today (prep:L4).", "Seven run today."),
    ("say", "**Seven** run `today` [said]", "Seven run today"), ("point", "• Two are in Utrecht", "Two are in Utrecht"),
    ("point", "SAY: Two are in Utrecht", "Two are in Utrecht"), ("say", "It took two weeks (2 weeks in all).", "It took two weeks (2 weeks in all)."),
    ("say", "None of them failed.", "None of them failed."), ("ask", "How many kiosks run [f001]", "How many kiosks run"),
])
def test_a_line_loses_everything_that_is_not_for_him(kind, raw, shown):
    assert shown_line(kind, raw) == (shown, None)


@pytest.mark.parametrize("kind, raw, why", [
    ("say", "[f001]", "empty"), ("say", "NONE", "control"), ("point", "(none)", "empty"), ("say", "N/A.", "control"),
    ("point", "The pack has no stated reason for it.", "about_the_notes"), ("point", " ".join(["word"] * 40), "too_long")])
def test_a_line_that_is_only_control_text_is_not_shown(kind, raw, why):
    assert shown_line(kind, raw) == (None, why)


def sentence(n: int, end: str = ".") -> str:
    return "Word" + " word" * (n - 1) + end


def test_a_long_line_is_cut_between_sentences_and_never_inside_one():
    a, b = sentence(12), sentence(20)
    assert shown_line("say", f"{a} {b}") == (a, None)
    assert shown_line("say", sentence(40)) == (sentence(40), None)                # one sentence: he reads it whole
    assert shown_line("say", f"{sentence(12)} {sentence(6)}")[0].count(".") == 2   # it fits
    but = "But " + sentence(18).lower()
    assert shown_line("say", f"{a} {but}")[0] == f"{a} {but}"                      # what takes back a part of it stays


def test_a_header_is_cut_to_its_words():
    assert shown_line("ask", " ".join("abcdefghijkl")) == (" ".join("abcdefghijkl"), None)          # two over the limit
    text = shown_line("ask", " ".join("abcdefghijklmno"))[0]
    assert text == " ".join("abcdefghij") + "…" and AP.words(text) == AP.ASK_WORDS
    assert AP.words(shown_line("hint", "your view on what they said about the night boats")[0]) == AP.MAYBE_WORDS


def test_figures_are_compared_in_one_spelling():
    assert numbers("41,000 or 41.000, 2.5 and 2024") == {"41000", "2.5", "2024"}


@pytest.mark.parametrize("line, refs, question, found", [
    ("We sold 41.000 tickets in Utrecht.", ["f001"], "", []), ("We sold 52,000 tickets.", ["f001"], "", ["number"]),
    ("I built Lantern with Ines.", ["me:m201"], "", []), ("I built Lantern with Marta.", ["me:m201"], "", ["name"]),
    ("I built the app.", [], "", ["no_source"]), ("I built the app.", ["said"], "", []), ("It is a booking app.", ["f999"], "", ["unknown_source"]),
    ("The question is about Lantern.", [], "", ["comment"]), ("Alex built it.", ["me:m201"], "", ["third_person"]),
    ("My salary is good.", ["f001"], "How are you?", ["pay"]), ("My salary is good.", ["f001"], "What about your salary?", []),
])
def test_what_is_doubtful_is_named(line, refs, question, found):
    assert Material(PACK, ABOUT).check(line, refs, question) == found


def test_what_was_said_in_the_call_is_no_invention():
    m = Material(PACK, None)
    assert m.check("Marta will call at 14.", ["said"], "") == ["number"] and m.check("Please ask Marta.", ["said"], "") == ["name"]
    m.hear("Marta calls at 14")
    assert m.check("Please ask Marta at 14.", ["said"], "") == []


def test_a_check_takes_no_time_he_could_notice():
    m = Material(PACK * 2000, ABOUT)
    t = time.process_time()
    for _ in range(100):
        shown_line("say", "I built Lantern with Marta and it sold 52,000 tickets. [f001]")
        m.check("I built Lantern with Marta and it sold 52,000 tickets.", ["f001"], "How many?")
    assert (time.process_time() - t) / 100 < 0.005
