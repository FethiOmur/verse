# The prepared note

One markdown file per call. Verse imports it in about a second, without a model and without cost, and nothing in it is rewritten.

```
cd brain
.venv/bin/python -m verse_brain.prep import NOTE.md            # build the session
.venv/bin/python -m verse_brain.prep import NOTE.md --check    # only check it, write nothing
.venv/bin/python -m verse_brain.prep import --from-session S   # after editing note.md in session S
.venv/bin/python -m verse_brain.prep import NOTE.md --leave-out "The import tool"   # only for a very long note, see below
```

## Format

Only the title is required. A section can be left out, and sections can stand in any order.

```
# Northwind weekly, Tuesday 3 March 2026
Call: work
Language: en

## Meeting
- Who: Dana (team lead), Omar (product).
- Goal: agree on the date for the import tool.

## Facts
- The import tool reads 12 file types.

## Never say
- the name of the pilot customer; instead: one of our pilot customers

## Positions
- I want one release a week, not a big one a month.

## How I speak
- Short sentences. The answer first, then one example.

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
### Q: Is the import tool ready?
Why they ask: Omar plans the launch (source: roadmap).
Answer: "Yes, it is ready for the pilot."
Points: It reads 12 file types (source: test report). The error messages are still short.
Follow-ups: When can we launch? 'After the pilot, in two weeks.' Who tests it? 'Dana and I.'

## Terms
- dry run: an import that writes nothing
```

| Part | Meaning |
|---|---|
| `Call:` | `interview`, `work` or `private`. Without it the import takes `--call`, then the type of the last session of the same series, then it asks in a terminal. Otherwise it stops and writes nothing. |
| `Language:` | `en` (default), `it` or `tr` |
| `## Facts` | One fact per bullet. They win over every other source. |
| `## Never say` | One thing per bullet. `instead:` says what to give. |
| `## My update` | Your own status for a daily, in up to three parts, with the names above. During the call ⌥⌘↑ shows them one after the other: the first line of a part large, the rest as its points. |
| Any other `##` | A topic with `### Q:` blocks or plain text. |
| `### Q:` | `Answer:` is needed. Its quoted text is what you say first. `Points:` is one line of sentences or a list. `Follow-ups:` are questions, each with its answer. `Fallback:` is what to say when you do not know. |
| `Why they ask:` | For you. It does not reach the live model. |
| `(source: ...)` | For checking. It is removed from every spoken line and kept in the session's `bank.jsonl`. |
| `OWNER TO CONFIRM: <fact>; <what to say instead>` | The fact is never stated until you confirm it: its sentence is left out wherever it stands (only a table is kept as it is), and the fact becomes a "do not say" rule. When a whole answer is marked, its `Fallback:` is said instead; without one the block is reported. |
| `### Nudge:` | A reminder that comes up at its moment, see `brain/verse_brain/prep/nudges.py`. |

Notes without these sections still work: labels above the first `##`, such as `Confirmed facts (...):`, `Fixed positions:` and `How I speak today:`,
are read as the sections with those names. A sentence up there such as "I never talk about money first" also counts as a rule.
A "Do you have questions for us?" block goes to your questions. A block that cannot be read stays in the pack as plain text and is reported with its line number.

## Can you say it?

You read the card while you talk, so the prepared lines have the limits of the live card (`brain/verse_brain/runtime/answer_prompt.py`).
The import lists every line that breaks one. It only warns and never changes the text.

- An answer has at most 18 words, a point at most 14.
- One number in one line. A date counts as one.
- At most one comma or bracket in an answer.
- An abbreviation, or a word of 12 letters or more, is in Terms.

## What the import writes

A session folder, named after the title and the date of the meeting (`--session-id` sets another name): `note.md`, `pack.md`, `pack-classic.md`,
`bank.jsonl`, `facts.jsonl`, `glossary.jsonl`, `snippets.jsonl`, `nudges.jsonl` when there are any, `review.md`, `meta.json`, and `call_type` in `call.json`.

`pack.md` is what the live model reads: the whole note, with nothing cut. The largest size that was tried in a call is about 46,000 tokens
(some 120,000 characters). Above it the import lists the topics with their sizes and asks which ones to leave out. Outside a terminal it stops,
writes nothing, and takes the answer as `--leave-out TOPIC` (the text of a `##` heading; repeat it for more topics). `--whole-pack` keeps
everything anyway. A topic you leave out stays in `note.md` and `bank.jsonl`, `review.md` names it, and importing the session again does not ask again:
while the note is too long, the topics you left out before stay out, and a new `--leave-out` adds to them. A note that is under the limit gets every
topic back when you import it again, except those you name in that import.

`pack-classic.md` is the same material in about 12,000 tokens, for "Classic answers". Facts, rules, positions, your questions
(a "Do you have questions for us?" block too) and your update always stay.
When the rest is too long, follow-up questions go first, then further points, and a whole answer only when nothing else is left.
`review.md` lists everything that was shortened or left out there.

To change a prepared session, edit its `note.md` and import with `--from-session S`. After such an edit, importing the original file again stops
with an error, so the edit is not lost. To replace the edited note on purpose, give both: `import NOTE.md --from-session S`.

A session that already has a transcript is never changed. Import the note under a new name instead.
