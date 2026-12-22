# Verse replay harness and eval (P1-6)

English-only replay of synthetic dialogues through the real `verse-run --file` and the live brain, scored against labels.

```
# once: build the runner in this worktree
cd app && swift build -c release

# the brain venv exists only in the main checkout (read-only use)
export VERSE_BRAIN_DIR=$HOME/Desktop/ProjectExamples/CursorExamples/Verse/brain
PY=$VERSE_BRAIN_DIR/.venv/bin/python

cd eval
$PY -m pytest tests -q                                   # unit tests (no network, no audio)
$PY run_replay.py --run live1                            # all 12 dialogues, live brain (spend is tracked in out/spend.json, cap $1.50)
$PY run_replay.py --run dev --dialogues d01 --fake-brain # plumbing only
$PY score.py --run live1 --judge                         # scores.json + grounding judge (Haiku, Sonnet second opinion)
$PY report.py --run live1                                # writes ../docs/eval-report-v1.md and runs the secret scan
```

- `dialogues/*.json`: labels (regenerate with `tools/make_dialogues.py`; audio is never stored). English only.
- `dialogues_it/*.json`: a small Italian set (it01, it02: d01/d02 in Italian). Its session is built from the English one:
  `python tools/make_it_session.py --src <sample-interview> --out <folder>`; then
  `run_replay.py --run <name> --dialogues-dir dialogues_it --session <folder> --lead-in 6` and pass `--dialogues-dir dialogues_it`
  to `score.py` / `rescore_bank.py` too.
- `rescore_bank.py --run <run>`: criterion 2 re-decided under the brain's current paraphrase accept rule (`embed.step`), offline.
- Paraphrase matcher calibration per language (real model, no API): `cd ../bench/embed && ../../brain/.venv/bin/python ml_calib.py --grid`.
- `run_replay.py`: builds the audio in a temp dir with `say`, runs `verse-run`, records every stdout line with its wall time in `out/<run>/<id>.jsonl`, watches the session folder for audio files, deletes the audio.
- `score.py`, `grounding.py`, `judge.py`, `grounding_run.py`: scoring. `report.py`: the table against spec section 9.
- Dev runs: set `VERSE_EVAL_OUT` to keep them out of the repo (the spend ledger always stays in `out/spend.json`).
- Times are measured from the true acoustic end of each utterance (known from the generated audio), not from the recognizer's estimate.

## Two-track replay (me channel and speaker bleed)

```
export VERSE_EVAL_OUT=/some/scratch VERSE_BRAIN_DIR=$PWD/../brain
cd eval
python3 run_twotrack.py --fixture t01 --name clean                                   # Ingrid on the remote track, the owner on the me track (fake brain)
python3 run_twotrack.py --name b25 --bleed-db 25 --bleed-delay-ms 40 --noise-dbfs -55   # me track = the remote track 25 dB down, 40 ms late, room noise
python3 run_twotrack.py --name b25own --bleed-db 25 --with-own                          # ... plus the owner talking
python3 run_twotrack.py --name b25off --bleed-db 25 --no-bleed-gate --no-echo-guard     # both echo defenses off
python3 matrix_table.py $VERSE_EVAL_OUT/twotrack                                        # table of runs named m_<A|C|D|O>_<none|gate|guard|both>
python3 -m pytest tests -q
```

`twotrack.py` renders `twotrack/<id>.json` with two `say` voices (offsets may be negative: overlaps and interruptions), `score_twotrack.py`
counts answered questions, me turns and wrong triggers. Report: `docs/p1-replay-bleed-report.md`.

## Follow my answer (t02, t03, t04)

`docs/specs/2026-10-16-verse-follow-my-answer-design.md`; thresholds and their evidence: `docs/follow-tuning.md`; live card: `docs/follow-live-t03.md`.

```
cd eval; export VERSE_EVAL_OUT=/some/scratch
python3 run_follow.py --fixture t02 --name t02_fake --brain-dir ../brain          # he reads / paraphrases the card: 0 follow cards, points struck
python3 run_follow.py --fixture t03 --name t03_fake --brain-dir ../brain          # off the card, pack topic: a follow card
python3 run_follow.py --fixture t04 --name t04_fake --brain-dir ../brain          # off the card, outside the pack
python3 run_follow.py --fixture t03 --name t03_live --brain-dir ../brain --live --session <session with a STYLE GUIDE>   # real Haiku, spends (~$0.03)
PYTHONPATH=../brain ../brain/.venv/bin/python tune_follow.py                       # the detector tuning (8 min)
```

`run_follow.py` feeds the Python brain directly (fake brain = canned transport answering from the pack's bank, with the embedding
model; with `--no-embed` follow cannot diverge, it only strikes points: the embedder is required for a follow card). It exists because `verse-run` has no `--follow` yet and sends no `partial` for the user's
speech without it; the `say` voices only fix the true start and end of each utterance and the words are delivered like a streaming
recognizer would (see the module docstring). `score_twotrack.py` adds, per labelled owner utterance, `follow_events`, `detection_ms`
(first `follow` event after the first off-card word was spoken), `first_sentence_ms` (first complete SAY line of the follow card),
the card's point count and the `covered` events. Detection and first-sentence times assume the audio clock starts at `session_t0.t`
(exact for `run_follow.py`).

## Answer prompt replay (`run_answers.py`)

Replays every turn of the other side of a recorded call through `verse_brain/runtime/answer_prompt.py` (one writer that first decides
whether the owner is being asked, then writes one short card) and measures several arms: model, settings, pack, call type. It needs
no engine and no audio, only a session folder with `transcript.jsonl` (and `events.jsonl` for the exact close times).

```
PY=../brain/.venv/bin/python
$PY run_answers.py --config arms.json --baseline                                          # score the cards the recorded call showed
$PY run_answers.py --config arms.json --out <private folder> --dry-run                    # fake answers: no network, no key, no cost
$PY run_answers.py --config arms.json --out <private folder> --live --budget-usd 3 --turns 10    # paid
$PY run_answers.py --config arms.json --out <private folder> --judge --live --budget-usd 2       # paid, blind judge over those cards
```

```json
{"arms": [{"name": "opus", "session": "sessions/demo", "pack": "packs/demo", "call_type": "interview",
           "model": "claude-opus-5-6", "effort": "low", "zero_thinking": true, "repeat": 2},
          {"name": "haiku", "session": "sessions/demo", "pack": "packs/demo", "call_type": "interview",
           "model": "claude-haiku-5-5", "thinking": "disabled"}],
 "hedge": [["opus#1", "opus#2"], ["opus#1", "haiku"]],
 "labels": ["cards.csv"], "labels_silent": ["silent.csv"], "labels_complete": ["demo"]}
```

- Optional per arm: `max_tokens`, `ask_words`, `window` (transcript turns sent), `start` and `turns` (a slice), `prompt` (a file that
  replaces the system template). `pack` is a folder with `pack.md` and optionally `about.md`; the default is the session folder.
- **Results hold transcript text.** `--out` must be outside every git checkout and is never overwritten: `<arm>.jsonl`, `summary.json`,
  `judge.jsonl`. The terminal shows counts, times and money only. The session folder is only read.
- Times count from the recorded close of the turn. A newer piece of the same utterance cancels a call that has no complete SAY line
  yet; the cancelled call counts in time and cost. The calls run back to back, so the prompt cache never expires as it could in a long silence.
- `hedge` computes from two finished runs what a second request started after T seconds would have saved. Where the second run
  has no SAY line, the first request's own time counts; `unrescued` is the number of turns without a SAY from either, and they count as
  endless in p50 and p90 (`never`, null in the file). Two slow requests at the same moment may share a cause, so for a repeat of the
  same model this is a best case. Retries after an error are not simulated.
- Labels are CSV files: `session,turn,label,reply_wanted` for turns that got a card, `session,turn,missed,note` for silent turns that
  wanted one. `labels_complete` names sessions in which every other turn was read and wants no reply; elsewhere a card on an unlabelled
  turn is counted apart. All intervals are 95 %.
- Prices are gross list prices. The output of a cancelled call is estimated, because its final usage never arrives.
