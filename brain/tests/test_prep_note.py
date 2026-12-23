"""prep/note.py and `prep import`: a prepared note becomes a session without a model. Every note here is invented."""

import json
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import pytest

from verse_brain.prep import __main__ as cli
from verse_brain.prep import note as N
from verse_brain.prep.model import PrepError
from verse_brain.prep.pack import CLASSIC_CAP, PACK_CAP
from verse_brain.prep.pipeline import import_note
from verse_brain.runtime.answer_prompt import POINT_WORDS, SAY_WORDS
from verse_brain.runtime.call import load_call
from verse_brain.runtime.prompt import pack_has_do_not_say
from verse_brain.runtime.protocol import load_session

NOW = datetime(2026, 3, 2, 9, 0, tzinfo=timezone.utc)
ROOT = Path(__file__).resolve().parents[2]

SECTIONED = """# Northwind weekly, Tuesday 3 March 2026
Call: work
Language: en

## Meeting
- Who: Dana (team lead) and Omar (product).

## Facts
- The import tool reads 12 file types.
- The pilot started on 9 February 2026 with 40 users
  in two offices.

## Never say
- the name of the pilot customer; instead: one of our pilot customers

## Positions
- I want one release a week.

## How I speak
- Short sentences.

## My questions
- Who decides about the launch date?

## My update
### Since last time
- The import tool reads all file types.
### Today
- I write the error messages.
### What I need
- A review from Dana.

## The import tool
The part Omar cares about.

### Q: Is the import tool ready?
Why they ask: Omar plans the launch (source: roadmap).
Answer: "Yes, it is ready for the pilot." Points: It reads 12 file types (source: test report (March), page 2). Prof. Lind tested it. The error messages are still short (source: my notes).
Follow-ups: When can we launch? 'After the pilot. Is two weeks fine?' Who tests it? Dana and I. (source: plan)

### Q: Do you have questions for us?
Answer: "Yes. Who will use it first?"
Points:
- I ask it to learn where to start.
- Then I listen.

### Nudge: Launch date
When: the launch is being discussed
Keys: launch, date
Say: Ask for the date.

## Terms
- dry run: an import that writes nothing
"""

LABELLED = """# Harbor Labs: first talk

Date: Monday 2 March 2026. Platform: video. Language: Italian.
Who: Rita Vance, who leads
the platform.

How to read this note: it is a question bank. Build one entry per block. Never propose a second
meeting.

How I speak today:
- I never talk about money first. I answer first.
- I did not build the scheduler. I never speak as if I did.
- If I do not hear a question I say: 'Could you repeat that?'
- I do not know the office yet.

Confirmed facts (these win over memory):
- The robot never stops and never asks why.
- If they say the budget is 90: I do not accept a number on the call.

Fixed positions:
- Remote is fine.

## Work

### Q: What did you build?
Answer: "A planner for robots."
Points: It plans 30 routes. The date is OWNER TO CONFIRM. OWNER TO CONFIRM: number of robots; say several robots
Follow-ups: Is it live? OWNER TO CONFIRM. Fallback: 'I will check and tell you.' Is it open? 'No.'

### Q: What broke?
Points: Nothing I can name.
"""


def entry(note, i=0):
    return note.entries[i]


def write(tmp_path, text, name="n.md"):
    p = tmp_path / name
    p.write_text(text, encoding="utf-8")
    return p


def tree(folder):
    return {p.name: p.read_bytes() for p in folder.iterdir()}


# ------------------------------------------------------------------------------------------------------------ parsing

def test_every_section_of_the_format_is_read():
    n = N.parse_note(SECTIONED)
    assert (n.title, n.call_type, n.language) == ("Northwind weekly, Tuesday 3 March 2026", "work", "en")
    assert [x.text for x in n.facts][1] == "The pilot started on 9 February 2026 with 40 users in two offices."
    assert [(r.text, r.instead) for r in n.never_say] == [("the name of the pilot customer", "one of our pilot customers")]
    assert len(n.positions) == len(n.how_i_speak) == len(n.terms) == 1 and n.terms[0].term == "dry run"
    assert [t.title for t in n.update] == list(N.UPDATE_PARTS)
    assert [t.title for t in n.topics] == ["The import tool"]
    assert len(n.nudges.records) == 1 and n.problems == []


def test_a_question_block_is_split_into_what_he_says_and_what_only_helps_him():
    e = entry(N.parse_note(SECTIONED))
    assert e.opener == "Yes, it is ready for the pilot."
    assert e.points == ["It reads 12 file types.", "Prof. Lind tested it.", "The error messages are still short."]
    assert [(f.question, f.answer) for f in e.follow_ups] == [
        ("When can we launch?", "After the pilot. Is two weeks fine?"), ("Who tests it?", "Dana and I.")]
    assert e.sources == ["test report (March), page 2", "my notes", "plan", "roadmap"]


def test_questions_for_them_go_to_my_questions_and_a_list_of_points_stays_a_list():
    n = N.parse_note(SECTIONED)
    asked = n.my_questions[1]
    assert isinstance(asked, N.Entry) and asked.points == ["I ask it to learn where to start.", "Then I listen."]
    pack = N.render_note_pack(n).text
    assert pack.index("Do you have questions for us?") < pack.index("## ANSWER BANK") < pack.index("Is the import tool ready?")


def test_header_labels_of_notes_without_sections_are_read_as_sections():
    n = N.parse_note(LABELLED)
    assert n.language == "it" and n.call_type is None
    assert len(n.facts) == 2 and len(n.how_i_speak) == 4 and [x.text for x in n.positions] == ["Remote is fine."]
    assert [x.text for x in n.meeting][1] == "Who: Rita Vance, who leads the platform."


def test_rules_come_from_what_he_never_does_not_from_every_never():
    rules = [r.text for r in N.parse_note(LABELLED).never_say if not r.unconfirmed]
    assert rules == ["Never propose a second meeting.", "I never talk about money first.",
                     "I did not build the scheduler. I never speak as if I did.",
                     "If they say the budget is 90: I do not accept a number on the call."]


def test_an_unconfirmed_fact_is_a_rule_and_never_a_spoken_line():
    n = N.parse_note(LABELLED)
    assert [(r.text, r.instead) for r in n.never_say if r.unconfirmed] == [("number of robots", "say several robots"), ("The date", "")]
    e = entry(n)
    assert e.points == ["It plans 30 routes."]
    assert [(f.question, f.answer) for f in e.follow_ups] == [("Is it live?", "I will check and tell you."), ("Is it open?", "No.")]
    assert "OWNER TO" not in N.render_note_pack(n).text


@pytest.mark.parametrize("body, opener, rule", [
    ('Answer: "It works. We have 50 users (OWNER TO CONFIRM)."', "It works.", "We have 50 users"),
    ('Answer: "The count is OWNER TO CONFIRM." Fallback: "I will look it up."', "I will look it up.", "The count"),
    ('Answer: "OWNER TO CONFIRM: we have 50 users." Points: It works.', None, "we have 50 users"),
    ("Answer: OWNER TO CONFIRM: we have 50 users; say several. It works.", "It works.", "we have 50 users"),
    ('Answer: "It works." Fallback: "Maybe 50 users, OWNER TO CONFIRM."', "It works.", "Maybe 50 users"),
    ("Answer: \"It works.\"\nFollow-ups: How many? 'We have 50 users (OWNER TO CONFIRM).' Is it open? 'No.'", "It works.", "We have 50 users"),
])
def test_an_unconfirmed_answer_is_never_what_he_says(body, opener, rule):
    n = N.parse_note(f"# T\n\n### Q: How many?\n{body}\n")
    pack = N.render_note_pack(n).text
    assert [e.opener for e in n.entries] == ([opener] if opener else [])
    assert [r.text.rstrip(".") for r in n.never_say] == [rule]
    rest = [ln for ln in pack.splitlines() if not ln.startswith("- unconfirmed: ")]
    assert "OWNER TO" not in pack and "50" not in "\n".join(rest) and "50" not in json.dumps(N.bank_records(n))
    if opener is None:          # no answer is left: he is told, and the rest of the block stays
        assert "not confirmed" in n.problems[0].text and "It works." in "\n".join(rest)
    if "Is it open?" in body:
        assert [(f.question, f.answer) for f in n.entries[0].follow_ups] == [("How many?", ""), ("Is it open?", "No.")]


@pytest.mark.parametrize("section", ["Facts", "Positions", "Meeting", "How I speak", "My questions", "My update", "The import tool"])
def test_an_unconfirmed_line_of_a_section_is_a_rule_only(section):
    n = N.parse_note(f"# T\n\n## {section}\n- OWNER TO CONFIRM: 50 users; say several\n- The date is OWNER TO CONFIRM. It works.\n")
    pack = N.render_note_pack(n).text
    assert [(r.text, r.instead) for r in n.never_say] == [("50 users", "say several"), ("The date", "")]
    assert "OWNER TO" not in pack and pack.count("50 users") == 1 and "It works." in pack and "50" not in json.dumps(N.fact_records(n))


def test_a_block_that_cannot_be_read_stays_as_text_and_is_reported_with_its_line():
    n = N.parse_note(LABELLED)
    assert (n.q_blocks, len(n.entries)) == (2, 1)
    line = LABELLED.splitlines().index("### Q: What broke?") + 1
    assert [p.line for p in n.problems] == [line]
    pack = N.render_note_pack(n).text
    assert "What broke?" in pack and "Nothing I can name." in pack


def test_a_fallback_ends_with_its_quotation():
    n = N.parse_note("# T\n\n### Q: Is it safe?\nAnswer: \"Yes.\" Points: One check runs. Fallback: \"I will look it up.\" Two people read it.\n")
    assert entry(n).fallback == "I will look it up." and entry(n).points == ["One check runs.", "Two people read it."]


# ------------------------------------------------------------------------------------------------------------ the pack

def long_note(n, call="work"):
    blocks = [f"### Q: What about part {i}?\nAnswer: \"Part {i} works.\"\nPoints: " + " ".join(
        f"Detail {i}x{k} of this part is written down here in some length." for k in range(5))
        + f"\nFollow-ups: Who owns part {i}? 'Owner {i}.'\n" for i in range(n)]
    return (f"# Long call\nCall: {call}\n\n## Facts\n- The key fact.\n\n## Never say\n- the secret\n\n## My questions\n- What is next?\n\n"
            "## Parts\nIntro text.\n\n" + "\n".join(blocks))


def test_the_whole_pack_holds_every_word_he_prepared():
    n = N.parse_note(long_note(150))
    pack = N.render_note_pack(n)
    assert pack.tokens > CLASSIC_CAP and pack.left_out == []
    for e in n.entries:
        for s in (e.question, e.opener, *e.points, *(x for f in e.follow_ups for x in (f.question, f.answer))):
            assert s in pack.text
    assert "(source" not in N.render_note_pack(N.parse_note(SECTIONED)).text and "Why they ask" not in pack.text


def test_pack_order_and_labels():
    text = N.render_note_pack(N.parse_note(SECTIONED)).text
    heads = [h.split(" (")[0] for h in re.findall(r"^## (.+)$", text, re.M)]
    assert heads == ["MEETING", "DO NOT SAY", "FACTS", "POSITIONS", "MY QUESTIONS", "MY UPDATE", "ANSWER BANK", "GLOSSARY", "HOW I SPEAK"]
    assert not re.search(r"^SAY:", text, re.M) and "[b001] Q: Is the import tool ready?\nA: Yes, it is ready" in text
    assert pack_has_do_not_say(text) and "(instead: one of our pilot customers)" in text


@pytest.mark.parametrize("n, answers_lost", [(150, False), (300, False), (700, True)])
def test_a_budget_keeps_facts_rules_and_answers_longest_and_names_what_it_cut(n, answers_lost):
    note = N.parse_note(long_note(n))
    pack = N.render_note_pack(note, CLASSIC_CAP)
    assert pack.tokens <= CLASSIC_CAP
    assert "[f001] The key fact." in pack.text and "- the secret | prep:L" in pack.text and "What is next?" in pack.text
    absent = [e.id for e in note.entries if e.opener not in pack.text]
    assert absent == pack.entries_out and bool(absent) == answers_lost
    changed = [e for e in note.entries if any(ln not in pack.text for ln in N._entry_lines(e))]
    assert {f"L{e.line}" for e in changed} <= {x.split(":")[0] for x in pack.left_out}


@pytest.mark.parametrize("n", [150, 700])
def test_his_questions_for_them_are_never_cut(n):
    note = N.parse_note(long_note(n) + "\n### Q: Do you have questions for us?\nAnswer: \"Yes, two.\"\nPoints:\n- Who will use it first?\n"
                        "- Who decides?\nFollow-ups: Anything else? 'Not today.'\n")
    pack = N.render_note_pack(note, CLASSIC_CAP)
    asked = note.entries[-1]
    assert pack.tokens <= CLASSIC_CAP and pack.left_out and len(asked.points) == 2
    assert "\n".join(N._entry_lines(asked)) in pack.text and asked.id not in pack.entries_out


def test_same_note_same_bytes():
    assert N.render_note_pack(N.parse_note(SECTIONED), 300) == N.render_note_pack(N.parse_note(SECTIONED), 300)


# ------------------------------------------------------------------------------------------------------------ the speakable check

def kinds(answer="Yes.", points="It works.", terms=""):
    n = N.parse_note(f"# T\n\n### Q: Why?\nAnswer: \"{answer}\"\nPoints: {points}\n\n## Terms\n{terms}")
    return [(p.kind, p.line) for p in N.check_note(n)]


@pytest.mark.parametrize("kw, kind", [
    ({"answer": "word " * SAY_WORDS + "end."}, "answer_long"),
    ({"points": "Word " + "word " * (POINT_WORDS - 1) + "end."}, "point_long"),
    ({"points": "It went from 12 to 40."}, "numbers"),
    ({"answer": "Fast, cheap, and safe."}, "commas"),
    ({"points": "The QXR is ready."}, "abbreviation"),
    ({"points": "The electrolysis is ready."}, "long_word"),
])
def test_one_finding_per_rule(kw, kind):
    assert kinds(**kw) == [(kind, 4)]


def test_what_is_fine_to_say_is_not_reported():
    assert kinds("word " * (SAY_WORDS - 1) + "end.", "Word " + "word " * (POINT_WORDS - 2) + "end.") == []
    assert kinds(points="It started on 3 March 2026.") == []
    assert kinds(points="It is NOT ready. We do not wait.") == []
    assert kinds(points="The QXR does electrolysis.", terms="- QXR: a machine\n- electrolysis: a process") == []


def test_the_report_ends_with_the_count():
    n = N.parse_note(SECTIONED)
    assert N.report_lines(n, N.check_note(n))[-1] == "0 of 2 answers are too long to say in one breath"


# ------------------------------------------------------------------------------------------------------------ the session folder

def test_import_writes_a_session_the_runtime_and_the_app_can_read(tmp_path):
    r = import_note(write(tmp_path, SECTIONED), tmp_path / "s", now=NOW)
    assert r.folder.name == "northwind-weekly-2026-03-03"
    assert {p.name for p in r.folder.iterdir()} == {"note.md", "pack.md", "pack-classic.md", "bank.jsonl", "facts.jsonl", "glossary.jsonl", "snippets.jsonl",
                                                    "nudges.jsonl", "meta.json", "review.md", "call.json"}
    s = load_session(r.folder)
    assert len(s.bank) == 2 and s.meta["prep_model"] is None and s.meta["prep_spend_usd"] == 0 and s.meta["pack_format"] == 2
    for rec in s.bank.values():
        assert set(rec) == {"id", "lang", "question", "paraphrases", "opener", "points", "deep", "sources"} and len(rec["points"]) <= 3
        assert all(re.fullmatch(r"prep:L\d+", x["ref"]) for x in rec["sources"])
    assert json.loads((r.folder / "call.json").read_text()) == {"call_type": "work"} and load_call(r.folder) is None
    facts = [json.loads(x) for x in (r.folder / "facts.jsonl").read_text().splitlines()]
    assert [(f["kind"], f["value"]) for f in facts] == [("number", "12"), ("date", "9 February 2026"), ("number", "40")]
    assert (r.folder / "note.md").read_text() == SECTIONED
    review = (r.folder / "review.md").read_text()
    assert "without a model" in review and "effort" not in review


def two_topics(big, small=3):
    """A note whose topic Parts is far longer than the live pack may be, and a small one."""
    return long_note(big) + "\n## Harbor plan\n" + "\n".join(f"### Q: Harbor question {i}?\nAnswer: \"Harbor answer {i}.\"\n" for i in range(small))


def test_the_live_pack_is_the_whole_note_and_the_short_one_is_for_classic_answers(tmp_path):
    r = import_note(write(tmp_path, long_note(150)), tmp_path / "s", now=NOW)
    whole, short = (r.folder / "pack.md").read_text(), (r.folder / "pack-classic.md").read_text()
    assert CLASSIC_CAP < N.estimate_tokens(whole) <= PACK_CAP and N.estimate_tokens(short) <= CLASSIC_CAP
    assert whole == N.render_note_pack(r.note).text and (load_session(r.folder).whole, load_session(r.folder).pack) == (whole, short)
    meta, review = json.loads((r.folder / "meta.json").read_text()), (r.folder / "review.md").read_text()
    assert meta["stats"]["pack_trimmed"]["bank"] == 0 and meta["stats"]["classic_cap"] == CLASSIC_CAP and "left_out_topics" not in meta
    assert "## Shortened for Classic answers only" in review and "## Not in the live pack" not in review


def test_a_note_that_is_too_long_is_never_cut_by_itself(tmp_path, monkeypatch, capsys):
    note = write(tmp_path, two_topics(700))
    monkeypatch.setattr(sys.stdin, "isatty", lambda: False, raising=False)
    assert cli.main(["import", str(note), "--out", str(tmp_path / "s"), "--no-voice"]) == 1
    err = capsys.readouterr().err
    assert "too long" in err and "Parts: 700 answers, about" in err and "Harbor plan: 3 answers" in err and "--leave-out" in err
    assert not (tmp_path / "s").exists()
    with pytest.raises(PrepError, match="no topic 'Harbour'.*Parts; Harbor plan"):
        import_note(note, tmp_path / "s", leave_out=["Harbour"], now=NOW)
    assert not (tmp_path / "s").exists()
    whole = import_note(note, tmp_path / "s", whole_pack=True, now=NOW)
    assert whole.pack.tokens > PACK_CAP and whole.left_out == [] and "What about part 699?" in (whole.folder / "pack.md").read_text()


def test_what_he_leaves_out_is_out_of_both_packs_and_is_remembered(tmp_path):
    note, asked = write(tmp_path, two_topics(700)), []

    def ask(tokens, topics):
        asked.append((tokens, [t.name for t in topics]))
        return ["parts"]

    r = import_note(note, tmp_path, ask_leave_out=ask, now=NOW)
    assert len(asked) == 1 and asked[0][0] > PACK_CAP and asked[0][1] == ["Parts", "Harbor plan"]
    for name in ("pack.md", "pack-classic.md"):
        text = (r.folder / name).read_text()
        assert "What about part" not in text and "Harbor answer 2." in text and "[f001] The key fact." in text and "the secret" in text
    assert len(load_session(r.folder).bank) == 703 and (r.folder / "note.md").read_text() == note.read_text()
    assert 'the topic "Parts" with 700 answers is left out, as you chose' in (r.folder / "review.md").read_text()
    again = import_note(None, tmp_path, from_session=r.folder.name, now=NOW)            # no question the second time
    assert [t.name for t in again.left_out] == ["Parts"] and again.pack == r.pack
    (r.folder / "note.md").write_text(two_topics(20))                                   # it fits now, so nothing is left out any more
    assert import_note(None, tmp_path, from_session=r.folder.name, now=NOW).left_out == []


def test_topics_left_out_in_several_imports_add_up(tmp_path):
    """Two topics are too long each on their own: the advice of the error, followed word by word, must work."""
    note = write(tmp_path, long_note(700) + "\n" + long_note(700).split("\n## ", 1)[1].replace("Parts", "Spares").join(["## ", ""])
                 + "\n## Harbor plan\n### Q: Harbor question?\nAnswer: \"Harbor answer.\"\n")
    names = [s.name for s in N.topic_sizes(N.parse_note(note.read_text()))]
    assert {"Parts", "Spares", "Harbor plan"} <= set(names)
    with pytest.raises(PrepError) as e:
        import_note(note, tmp_path, leave_out=["Parts"], now=NOW)
    assert "already left out: Parts" in str(e.value) and '--leave-out "Parts" --leave-out "TOPIC"' in str(e.value)
    r = import_note(note, tmp_path, leave_out=["Parts", "Spares"], now=NOW)
    again = import_note(None, tmp_path, from_session=r.folder.name, leave_out=["Harbor plan"], now=NOW)       # one more: the others stay out
    assert {t.name for t in again.left_out} == {"Parts", "Spares", "Harbor plan"}
    (r.folder / "note.md").write_text(two_topics(20))
    short = import_note(None, tmp_path, from_session=r.folder.name, leave_out=["Harbor plan"], now=NOW)       # it fits: only what he names now
    assert [t.name for t in short.left_out] == ["Harbor plan"]


def test_the_question_takes_numbers_and_enter_keeps_everything(tmp_path, monkeypatch, capsys):
    note = write(tmp_path, two_topics(700))
    monkeypatch.setattr(sys.stdin, "isatty", lambda: True, raising=False)
    for sid, typed, gone in (("a", ["7", "x", "1"], True), ("b", [""], False)):
        answers = iter(typed)
        monkeypatch.setattr("builtins.input", lambda _: next(answers))
        assert cli.main(["import", str(note), "--session-id", sid, "--out", str(tmp_path / "s"), "--no-voice"]) == 0
        assert ("What about part 5?" not in (tmp_path / "s" / sid / "pack.md").read_text()) == gone and next(answers, None) is None
        assert ("left out, as you chose: Parts (700 answers)" in capsys.readouterr().out) == gone


def test_topic_sizes_add_up_and_a_topic_without_a_heading_can_be_left_out():
    n = N.parse_note("# T\n### Q: Why?\nAnswer: \"Yes.\"\n\n## B\ntext\n### Q: How?\nAnswer: \"So.\"\n\n## B\n### Q: Who?\nAnswer: \"Me.\"\n")
    assert [(s.name, s.answers) for s in N.topic_sizes(n)] == [(N.NO_HEADING, 1), ("B", 2)]
    assert [t.title for t in N.without_topics(n, [N.NO_HEADING]).topics] == ["B", "B"] and N.without_topics(n, ["b"]).topics[0].title == ""
    big = N.parse_note(two_topics(150))
    assert abs(sum(s.tokens for s in N.topic_sizes(big)) - N.render_note_pack(big).tokens) < 700       # the rest is headings and rules


def test_the_call_type_is_required_and_nothing_is_written_without_it(tmp_path, monkeypatch, capsys):
    note = write(tmp_path, LABELLED)
    monkeypatch.setattr(sys.stdin, "isatty", lambda: False, raising=False)
    assert cli.main(["import", str(note), "--out", str(tmp_path / "s"), "--no-voice"]) == 1
    assert "call type is missing" in capsys.readouterr().err and not (tmp_path / "s").exists()
    with pytest.raises(PrepError, match="call type"):
        import_note(note, tmp_path / "s", ask=lambda: "maybe")
    assert not (tmp_path / "s").exists()
    assert import_note(note, tmp_path / "s", ask=lambda: "Interview").call_type == "interview"


def test_the_call_type_of_the_series_counts_and_is_named(tmp_path):
    out, plain = tmp_path / "s", SECTIONED.replace("Call: work\n", "")
    for sid, call, day in (("harbor-daily-2026-02-27", "private", 1), ("harbor-daily-2026-02-28-v2", "work", 2), ("other-2026-02-28", "interview", 3)):
        import_note(write(tmp_path, SECTIONED), out, call=call, session_id=sid, now=NOW.replace(day=day))
    r = import_note(write(tmp_path, plain), out, session_id="harbor-daily-2026-03-03", now=NOW)
    assert (r.call_type, r.call_from) == ("work", "as in harbor-daily-2026-02-28-v2")
    with pytest.raises(PrepError, match="call type"):
        import_note(write(tmp_path, plain), out, session_id="new-topic", now=NOW)


def test_a_held_session_is_never_changed(tmp_path):
    note = write(tmp_path, SECTIONED)
    folder = import_note(note, tmp_path, now=NOW).folder
    (folder / "transcript.jsonl").write_text("")
    before = tree(folder)
    for kw in ({"session_id": folder.name}, {"from_session": folder.name}, {}):
        with pytest.raises(PrepError, match=f"--session-id {folder.name}-2"):
            import_note(note, tmp_path, now=NOW, **kw)
    assert tree(folder) == before


def test_a_prepared_session_is_imported_again_from_its_own_note(tmp_path):
    note = write(tmp_path, SECTIONED)
    folder = import_note(note, tmp_path, now=NOW).folder
    (folder / "call.json").write_text('{"call_type": "private", "card_lines": 2}')
    (folder / "brief.md").write_text("earlier")
    text = SECTIONED.replace("Call: work\n", "").replace("ready for the pilot", "done")
    (folder / "note.md").write_text(text[: text.index("### Nudge")])
    r = import_note(None, tmp_path, from_session=folder.name, now=NOW)
    assert "A: Yes, it is done." in (folder / "pack.md").read_text() and r.call_type == "private"
    assert json.loads((folder / "call.json").read_text()) == {"call_type": "private", "card_lines": 2}
    assert (folder / "brief.md").read_text() == "earlier" and not (folder / "nudges.jsonl").exists()
    assert json.loads((folder / "meta.json").read_text())["prep_note"] == str(note)


def test_his_edits_in_the_session_are_not_overwritten_by_the_original_file(tmp_path):
    note = write(tmp_path, SECTIONED)
    folder = import_note(note, tmp_path, now=NOW).folder
    write(tmp_path, SECTIONED.replace("one release", "two releases"))
    import_note(note, tmp_path, now=NOW)                        # the file changed and the session did not: a normal second import
    edited = SECTIONED.replace("ready for the pilot", "done")
    (folder / "note.md").write_text(edited)
    for again in (False, True):                                 # before and after the edit was imported, also a second time
        if again:
            import_note(None, tmp_path, from_session=folder.name, now=NOW)
            import_note(None, tmp_path, from_session=folder.name, now=NOW)
        before = tree(folder)
        with pytest.raises(PrepError, match=f"was edited after the import.*--from-session {folder.name}"):
            import_note(note, tmp_path, now=NOW)
        assert tree(folder) == before
    write(tmp_path, edited)                                     # the same text on both sides: nothing to lose
    import_note(note, tmp_path, now=NOW)
    (folder / "note.md").write_text(SECTIONED)
    import_note(note, tmp_path, from_session=folder.name, now=NOW)
    assert (folder / "note.md").read_text() == edited           # replaced on request


def test_a_session_from_another_note_is_only_replaced_on_request(tmp_path):
    folder = import_note(write(tmp_path, SECTIONED, "a.md"), tmp_path, now=NOW).folder
    before = tree(folder)
    with pytest.raises(PrepError, match="--from-session"):
        import_note(write(tmp_path, SECTIONED, "b.md"), tmp_path, now=NOW)
    (folder / "note.md").unlink()
    (tmp_path / "a.md").unlink()
    with pytest.raises(PrepError, match="left alone"):
        import_note(None, tmp_path, from_session=folder.name, now=NOW)
    before.pop("note.md")
    assert tree(folder) == before
    with pytest.raises(PrepError, match="not a session name"):
        import_note(write(tmp_path, SECTIONED), tmp_path, session_id="../x", now=NOW)


# ------------------------------------------------------------------------------------------------------------ the command

def test_check_reports_and_writes_nothing(tmp_path, capsys):
    assert cli.main(["import", str(write(tmp_path, LABELLED)), "--check", "--out", str(tmp_path / "s")]) == 0
    assert "could not be read" in capsys.readouterr().out and not (tmp_path / "s").exists()


@pytest.mark.parametrize("readable, flags, imported", [(4, [], True), (3, [], False), (4, ["--rewrite"], False)])
def test_prep_note_imports_when_enough_blocks_can_be_read(tmp_path, monkeypatch, readable, flags, imported):
    blocks = ["### Q: Why?\nAnswer: \"Yes.\"\n"] * readable + ["### Q: Why?\nno label\n"] * (5 - readable)
    built = []

    def build(*a, **k):
        built.append(a)
        raise PrepError("the model route")

    monkeypatch.setattr(cli, "build", build)
    monkeypatch.setattr(cli, "read_api_key", lambda: "k")
    note = write(tmp_path, "# T\nCall: work\n\n" + "\n".join(blocks))
    rc = cli.main(["--prep-note", str(note), "--out", str(tmp_path / "s"), "--no-vault", "--no-voice", *flags])
    assert (rc == 0, not built) == (imported, imported)


def test_the_example_in_the_docs_is_a_clean_note():
    doc = (ROOT / "docs" / "note-format.md").read_text(encoding="utf-8")
    n = N.parse_note(re.search(r"^```\n(# .+?)^```", doc, re.M | re.S).group(1))
    assert len(n.entries) == 1 and n.problems == [] and N.check_note(n) == []
    assert n.call_type == "work" and n.meeting and n.facts and n.never_say and n.positions and n.how_i_speak and n.my_questions and n.update and n.terms
    assert f"at most {SAY_WORDS} words, a point at most {POINT_WORDS}" in doc


@pytest.mark.parametrize("module", ["verse_brain.runtime.prompt", "verse_brain.runtime.answer_prompt", "verse_brain.prep.note"])
def test_the_limits_come_from_the_card_without_an_import_cycle(module):
    subprocess.run([sys.executable, "-c", f"import {module}"], check=True, cwd=ROOT / "brain")


# The app has the same rule (the session series); both sides keep this table.
@pytest.mark.parametrize("name, series", [
    ("harbor-daily-2026-03-03", "harbor-daily"),
    ("harbor-daily-2026-03-03-clean", "harbor-daily"),
    ("harbor-daily-2026-03-03-cards-2", "harbor-daily"),
    ("Harbor-Daily-20260303", "harbor-daily"),
    ("harbor-review-2026-03", "harbor-review"),
    ("northwind-first-interview-v2", "northwind-first-interview"),
    ("northwind-rita-18nov", "northwind-rita"),
    ("northwind-rita-27nov-terms", "northwind-rita-terms"),
    ("harbor-phase2-sync", "harbor-phase2-sync"),
    ("adhoc-20260303-1100-meeting", ""),
    ("conv-20260303-1100-harbor", ""),
    ("20260303-110000-0a1b2c3d", ""),
    ("2026-03-03", ""),
])
def test_series_name(name, series):
    assert N.series_name(name) == series


def test_session_name_uses_the_title_and_the_date_of_the_meeting():
    assert N.session_name(N.parse_note("# Çağrı: ilk görüşme\nDate: 5 Mart 2026"), "2026-01-01") == "cagri-2026-03-05"
    assert N.session_name(N.parse_note("# Weekly (team)"), "2026-01-01") == "weekly-2026-01-01"
