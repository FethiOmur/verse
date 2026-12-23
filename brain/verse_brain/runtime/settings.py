"""Fixed settings tuples per route (plan P1-2, spec 5.8) and the runtime's tunable thresholds.

The tuple of a route (model, thinking, effort and, for D, the fallback opt-in) is sent byte-for-byte on the real
call, the pre-warm and the keep-alive. Only `max_tokens` differs: 0 on pre-warm/keep-alive, by definition.
`route_params()` is the single place that builds it, so the three call kinds cannot drift apart.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field

from .embed import AcceptRule
from .follow import FollowParams
from .repeat import RepeatParams
from .own import OwnParams

from ..models import FALLBACK_BETA, MODELS, PRICES, ROLES, model_of, request_params  # noqa: F401 - FALLBACK_BETA is also imported from here

# The live routes and the row of models.py each one uses. S and F share one tuple, and C (follow my answer) takes it byte for byte,
# so all three ride one prompt cache and its pre-warm; D has its own.
ROUTE_ROLES = {"S": "answer_fast", "F": "answer_fast", "C": "follow", "D": "answer"}

# Ask this meeting (spec 2.2, runtime/ask.py): the row behind each choice of the picker.
ASK_ROLES = {"haiku": "ask_haiku", "sonnet": "ask", "opus": "ask_opus"}
# The most input and output one Ask request may use. The models take more (models.py `context`); above this only history is dropped,
# and a Haiku prompt over 100k tokens costs five times as much.
ASK_WINDOW_TOKENS = 200_000
ASK_CONTEXT_SAFETY_TOKENS = 4_000   # headroom for the token estimate of history and excerpts (characters / 3) and the framing
ASK_CONTEXT_MAX_TOKENS = 180_000    # at or below: the whole transcript is cached (full mode); above: chunked mode
ASK_EXCERPT_TOKENS = 60_000         # chunked mode: the excerpts of one question
ASK_HISTORY_PAIRS = 12              # the last Q/A pairs after the last reset that are sent again


ANSWER_PATH_ENV = "VERSE_ANSWER_PATH"


def answer_path() -> tuple[bool, str]:
    """(the single answer route can be used in this process, the route a call starts on when the app names none). Unset: a call starts on
    the classic route and the app may ask for the other one. "single": it starts there. Anything else, "classic" for one: single is off."""
    v = os.environ.get(ANSWER_PATH_ENV, "").strip().lower()
    return v in ("", "single"), "single" if v == "single" else "classic"


def ask_params(model: str) -> dict:
    """The request settings of an Ask choice ("haiku" | "sonnet" | "opus")."""
    return request_params(ASK_ROLES[model])


def ask_input_budget(model: str) -> int:
    """Input tokens one Ask request of `model` ("haiku" | "sonnet" | "opus") may use: the model's window minus its max_tokens
    minus the safety margin. A request over it drops its oldest history pairs (ask.fit_history); the grounding block and the
    question are never cut."""
    p = ask_params(model)
    return min(ASK_WINDOW_TOKENS, MODELS[p["model"]].context) - p["max_tokens"] - ASK_CONTEXT_SAFETY_TOKENS


def warm_route(model: str) -> str:
    """The route whose tuple a pre-warm or keep-alive of `model` sends."""
    return "D" if model == model_of("answer") else "S"


def route_params(route: str, *, max_tokens: int | None = None) -> dict:
    """A fresh copy of the route's settings tuple. `max_tokens=0` gives the pre-warm/keep-alive form."""
    return request_params(ROUTE_ROLES[route], max_tokens=max_tokens)


def tuple_of(params: dict) -> dict:
    """The settings tuple of a request: everything except max_tokens and the prompt itself."""
    return {k: v for k, v in params.items() if k not in ("max_tokens", "system", "messages")}


@dataclass
class Config:
    # S: speculation
    s_max_inflight: int = 3
    s_min_new_words: int = 4
    s_min_gap_s: float = 0.300
    s_max_per_turn: int = 6          # cost bound per turn (not in the plan; ~$0.0004 per extra call)
    match_max_edit: int = 3          # token edit distance for "S input fits the endpoint text"
    # ... and the S input must cover the final text: hold every one of its content words (me.content_words), or, on a final text
    # of 8+ words (engine S_COVER_RESPELL_MIN_WORDS), lack just one of them and be within this share of its length in token
    # edits (engine `s_covers`: a respelled word). A 4-word partial is within 3 edits of a 7-word question whose last words carry
    # its meaning ("so do you still" vs "so do you still use Kotlin daily"); then F answers.
    s_keep_max_edit_share: float = 0.2
    # Statement probe: a `KIND: question` verdict is taken only when the turn has at least this many content words; a cut-off
    # phrase ("and then we we can") has nothing to answer, and an answer to it comes from an older question.
    probe_question_min_content_words: int = 3
    # D
    d_stable_s: float = 0.700
    d_min_words: int = 4
    bank_skip_score: float = 0.85
    bank_verdict_wait_s: float = 3.0  # how long D waits for Haiku's BANK line before firing anyway
    # V, the bank verdict check (engine `_ensure_verdict_src`): the F request of the final text, cut after its first line (the
    # BANK CHECK puts the BANK line first; "BANK: b013" is ~5 tokens). One that stops here without a BANK line gives no verdict.
    verdict_check_max_tokens: int = 24
    # D with a pending bank verdict is fired at once (with the entry) and held until the verdict; a rejection refires it
    # without the entry (engine `_decide_d`). False: D waits for the verdict before it is fired.
    d_speculative_bank: bool = True
    d_retry_max_wait_s: float = 8.0   # a 429 retry-after longer than this makes the answer stale
    # transport
    hedge_after_s: float = 1.5      # S/F (Haiku)
    hedge_after_s_d: float = 2.0    # D: healthy first bytes reach ~1.5 s (P1-2 live run)
    ping_every_s: float = 30.0
    ping_again_s: float = 1.0                # a lost ping is repeated after this long before the call counts as offline
    prewarm_attempts: int = 3
    prewarm_attempt_s: float = 12.0   # a healthy pre-warm takes ~1-2 s; longer means a stalled connection
    prewarm_backoff_s: float = 1.0    # wait before retrying a pre-warm that got 5xx/overloaded/429 (doubles per attempt)
    prewarm_retry_max_wait_s: float = 8.0   # a 429 retry-after is honoured up to this; pre-warm never decides whether the call runs
    offline_ping_every_s: float = 5.0
    keepalive_idle_s: float = 240.0
    keepalive_check_s: float = 10.0
    bucket_fraction: float = 0.80
    # follow my answer (docs/specs/2026-10-16-verse-follow-my-answer-design.md); thresholds and their evidence: docs/follow-tuning.md
    follow_default: bool = False       # `start.follow` absent = off (Swift always sends it; its setting defaults to off)
    follow_langs: tuple[str, ...] = ("en",)   # tuned on English only; other languages keep the card as it is
    follow: FollowParams = field(default_factory=FollowParams)
    own: OwnParams = field(default_factory=OwnParams)     # room route: the owner's own voice told by text (runtime/own.py)
    follow_tick_s: float = 0.1         # timer resolution of the machine (pauses, embed timeouts, the 4 s end)
    follow_repeat: RepeatParams = field(default_factory=RepeatParams)   # a follow line that restates a shown line or his words is dropped
    follow_repeat_wait_s: float = 0.6  # the embedding check of a follow card waits this long, then the lexical rule alone decides
    card_size: bool = True             # the card follows the question: short / normal / deep (runtime/size.py); False = every card as before
    # F2 incremental summary (lowest priority: never competes with S/F/D)
    summary_every_turns: int = 6        # finalized turns (both speakers) between rolling passes
    summary_every_s: float = 180.0      # ...or this much speech (audio clock), whichever comes first
    summary_max_tokens: int = ROLES["rolling"].max_tokens       # rolling pass output cap (not part of the settings tuple)
    summary_bucket_min: float = 0.5     # skip the rolling pass while the Haiku bucket is below this fraction
    summary_budget_frac: float = 0.9    # ...or the session spend is above this fraction of the budget
    summary_partial_stale_s: float = 5.0   # a remote partial untouched this long no longer counts as "a turn is open"
    final_max_tokens: int = ROLES["final"].max_tokens
    final_timeout_s: float = 45.0       # `control stop` waits this long for the merge, then closes with the draft
    stop_warm_wait_s: float = 10.0      # `control stop` during the pre-warm with live lines queued (turns, partials) waits this long
                                        # for the pre-warm so they are answered in order, then takes them into the transcript only.
                                        # With nothing live queued (Swift sends only `history` before `ready`) it does not wait.
    # spend
    budget_usd: float | None = None    # None = no cap (the owner: the Max credit pays, no limits)
    # F3 paraphrase matcher (EmbeddingGemma 2 text 270M, LiteRT-LM) next to Swift's n-gram matcher. Every gate is
    # required: the F3 bench showed 10-12 % wrong ids and premature locks on short prefixes without them.
    embed_enabled: bool = True
    embed_model: str = ("~/Library/Application Support/Verse/models/embeddinggemma-2-text-270m-litert/"
                        "embeddinggemma-2-text-270m.litertlm")
    embed_backend: str = "gpu"
    # Accept rule (2026-11-11 retune, criterion 2 of the eval gates on wrong hits among SHOWN hits <= 5 %). Cosine with the
    # sentence-similarity prefix, EmbeddingGemma 2 text 270M (GPU):
    # - bench/embed/results/emb_gpu_sym.npz, full text: right-entry paraphrases top-1 p10/p50/p90 0.875/0.906/0.941 (n=49);
    #   paraphrases whose top-1 is the WRONG entry 0.867/0.881/0.914 (n=11); the 40 off-bank distractors 0.800/0.841/0.869,
    #   max 0.880. Margins over the runner-up overlap (wrong-entry p90 0.024 vs right-entry p50 0.034): the margin cannot
    #   separate them, the threshold and the consecutive rule have to.
    # - eval/out/f3-embed (stored live replay, 193 evaluated partials): off-bank questions spike on 5-6 word prefixes and
    #   decay with more words ("What would you change about Compass if you joined?" 0.914 -> 0.901 -> 0.890 on one entry;
    #   "How would you measure success for the dispatcher pilot?" 0.920 -> 0.896 -> 0.888). The old rule (0.865, margin 0.02,
    #   2 in a row) shows those as wrong cards: 12/24 paraphrase hits, 4 wrong final hits = 11.4 % of 35 shown (with the
    #   final-text pass 15/24, 6 wrong = 14.3 %). This rule: 13/24 paraphrase hits, 0 wrong (0 of 34 shown), with the
    #   final-text pass carrying most of the hits (4/24 from partials alone), so a paraphrase card shows about 0.57 s (p50) /
    #   0.74 s (p90) after the question's acoustic end instead of during it. On the bench's 60 paraphrases + 40 distractors:
    #   32/60 hits, 2 wrong ids, 0 distractor hits. Neighbours: 0.895 gives 14/24 with 1 wrong (2.8 %); 2 in a row instead of
    #   3 gives 13/24, cards at 0.32 / 0.60 s, but shows the Compass spike as a wrong card. it/tr are not calibrated
    #   (embed_langs below). Replay numbers from the stored partial scores re-decided offline; the final-text pass did not
    #   exist when f3-embed was recorded and is approximated by the turn's last evaluated partial.
    embed_threshold: float = 0.90      # top-1 cosine: above every bench distractor (max 0.880) and the wrong-entry median (0.881)
    embed_margin: float = 0.005        # over the runner-up entry; 0.0-0.01 give the same replay result, 0.01 loses 2 bench hits
    embed_min_words: int = 5           # words in the partial
    embed_consecutive: int = 3         # the same entry on this many consecutive evaluated partials (2 lets prefix spikes through)
    # Support and isolation gates (2026-11-12, embed.AcceptRule; on every evaluation, both lanes and the final text). A single
    # cosine threshold cannot separate near misses (a question on a bank topic that asks something else) from paraphrases:
    # on bench/embed/ml/en_near.json the 0.90 rule showed 7 wrong of 38 shown (3 other-entry paraphrases, 4 near misses), and
    # 0.925 removed them but kept 12/60 hits. Measured with bench/embed/rule_search.py (real model, every word prefix + the
    # final text, embed.step). The gates were chosen on the original set (blind_set.json 60 paraphrases + en_near.json 20 near
    # misses + 40 off-bank) before the fresh set (ml/en_heldout.json: 44 paraphrases, 31 near misses, 15 off-bank, written
    # first) was scored:
    #   rule                          original: hits  other entry  near  off  wrong/shown | fresh: hits  other entry  near  off  wrong/shown
    #   0.90 (before)                           31/60      3        4/20   0     7/38     |        33/44      2       13/31   0    15/48
    #   0.925 threshold only                    12/60      0        0/20   0     0/12     |        28/44      2        4/31   0     6/34
    #   0.90 + support + isolation (this)       30/60      0        2/20   0     2/32     |        33/44      0        9/31   0     9/42
    #   0.89 + support + isolation              34/60      0        2/20   0     2/36     |        33/44      0       10/31   0    10/43
    # Other-entry paraphrase cards go to 0 on both sets (support does that; isolation takes 2 near misses off the original set
    # and is neutral on the fresh one). 0.89 was best on the original set but shows 2 wrong cards on the stored replay
    # eval/out/f3-embed (14/24 hits, 2/36 shown wrong, criterion 2 missed); at 0.90 both stored replays are unchanged
    # (f3-embed 13/24, 0/34; f3-fresh 13/24, 2/36, both wrong cards from Swift's n-gram matcher), re-decided by
    # eval/rescore_bank.py. The fresh near misses that still show are minimal pairs ("How much did it cost to hire the Lantern
    # team?" vs "How much did it cost to run?", "regret" vs "proud of") at a median top-1 of 0.913: no cheap signal tried
    # separates them (rule_search.py: shared / uncovered content words, ask-type agreement, the entry's answer points, a
    # question-answering query prefix, a content-words-only view; each costs hits or does nothing on the fresh set). Both gates
    # use the cosines the index already computes: no extra embedding, no measurable scoring time (p50 0.90 ms either way).
    embed_support: float | None = 0.855    # the top entry's second-best phrase (a bank entry has its question + 3 paraphrases)
    embed_isolation: float | None = 0.045  # top-1 minus the 4th-best entry (isolation_rank 3; measured on a 22-entry bank)
    embed_isolation_rank: int = 3
    # Fast lane (2026-11-12, card delay): ONE evaluated partial at top-1 >= 0.93 with a margin >= 0.03 shows the card at once.
    # - Stored replay f3-embed (embed.step re-deciding the recorded partials, eval/rescore_bank.py): 13/24 paraphrase hits,
    #   0 wrong of 34 shown (unchanged), paraphrase card p50 / p90 0.57 / 0.74 s -> 0.45 / 0.60 s after the acoustic end. Edge
    #   on that data: a single partial at 0.915 (margin 0.03) or 0.910 (margin 0.04) shows an off-bank prefix spike (1-2 wrong
    #   cards, the dispatcher-pilot spike recorded at 0.920 is the closest); 0.925 gives 0.32 / 0.60 s with 0 wrong but only
    #   0.005 above that spike, so 0.93 keeps 0.01.
    # - bench/embed/ml_calib.py (every word prefix of 60 blind paraphrases, 20 near misses, 40 off-bank lines, real model): a
    #   single partial at 0.91 (margin <= 0.02) adds a wrong card for en, en-rev-it and en-rev-tr; 0.915/0.02 and above adds
    #   none; at 0.93/0.03 the wrong counts equal the base lane's in all three.
    # - Two partials in a row at >= 0.905-0.94 instead: 0.48 / 0.60 s, no better; both lanes together: no better either.
    # - Fresh live replay eval/out/f3-fresh (2026-11-12, this rule, speech engine SpeechTranscriber because the Nemotron files
    #   are not installed): 13/24 paraphrase hits, 0 wrong from this matcher (both wrong cards of the run, 2/36, come from
    #   Swift's n-gram matcher), cards at 0.58 / 1.02 s; the base lane alone re-decided 0.62 / 1.02 s. That engine's first
    #   partial holding all of the question's words arrives 0.43 / 0.81 s after the acoustic end (Nemotron in f3-embed: 0.11 /
    #   0.44 s), in bursts just before `turn` (0.68 / 1.02 s, Nemotron 0.52 / 0.72 s): on it, 0.3 s needs a faster recognizer
    #   and endpoint, not a looser rule here.
    embed_fast_threshold: float | None = 0.93
    embed_fast_margin: float = 0.03
    embed_fast_consecutive: int = 1
    # Languages with a calibrated rule. it/tr (2026-11-12, bench/embed/ml/{it,tr}.json, bench/embed/ml_calib.py, real model):
    # no clean separation, so they stay lexical (Swift's n-gram matcher only). Full-text top-1 cosine, n=60 blind
    # paraphrases + 20 recognizer-style + 20 near misses + 40 off-bank per language:
    #   it: right entry p10/p50/p90 0.879/0.904/0.947; WRONG entry top-1 for 21/60 blind paraphrases at 0.876/0.901/0.933
    #       (en: 11/60 at 0.867/0.881/0.914); near misses max 0.913, off-bank max 0.902, prefixes up to 0.928 / 0.923.
    #       3 in a row: 0.900 -> 21/60 + 7/20 hits with 22/50 shown wrong; 0 wrong first at 0.945 (5/60 + 0/20).
    #   tr: right 0.874/0.909/0.946; wrong entry 13/60 at 0.867/0.895/0.933; near max 0.913 (prefixes 0.926), off-bank 0.901.
    #       0.900 -> 28/60 + 6/20, 12/46 wrong; 0 wrong first at 0.935 / margin 0.02 (8/60 + 2/20).
    #   Mixed (English entries with it/tr paraphrases, it/tr questions): it-mixed 20/60 + 4/20 hits, 24/48 wrong at 0.900;
    #   tr-mixed 21/60 + 6/20, 8/35 wrong. Reverse (it/tr entries with English paraphrases, English questions, session en):
    #   en-rev-it 24/60 hits, 6/30 wrong; en-rev-tr 24/60, 7/31 wrong (en itself on the same set: 31/60, 7/38, all 7 being
    #   wrong-entry paraphrases and near misses; 0 off-bank). Centroid scoring, margin-weighted scores and indexing both
    #   languages' paraphrases were tried: best recall at 0 wrong stays <= 12/57 (it) and <= 24/66 (tr), full text only.
    # Re-checked with the support / isolation gates (2026-11-12, bench/embed/rule_search.py; rule chosen on one half of the
    # entries, scored on the other): it: both halves pick isolation 0.06 alone, 0 wrong on the other half (13/60 + 7/20 hits
    # in all), but on a fresh Italian set (ml/it_heldout.json, written before scoring) it shows 8 near-miss cards of 28 shown
    # (20/44 hits). tr: 0.915 on both halves, 3 wrong of 28 shown on the held-out halves (25/80 hits). Both stay off.
    embed_langs: tuple[str, ...] = ("en",)
    # Per-language overrides (keys of AcceptRule: threshold, margin, consecutive, fast_*); a language in `embed_langs`
    # without an entry uses the English fields. Empty: no other language is calibrated (see above).
    embed_lang_rules: dict[str, dict[str, float]] = field(default_factory=dict)
    # One more match on the final text when a remote turn closes with no bank hit yet (partials that never matched, or a
    # statement/fragment whose cue never showed). A single evaluation is enough there (the consecutive-partials gate
    # exists against premature locks on short prefixes; a closed turn has no prefix). The hit goes through `_late_hit`.
    embed_final_pass: bool = True
    # Question heads on the final pass (embed.question_heads, 2026-12-02): the first `embed_head_words` words from each of the
    # last `embed_head_cap` question anchors of the closed turn, each followed by at least `embed_head_min_trail` more words,
    # scored with the same gates as the whole turn and the clause. Long spoken turns keep talking after the question, and the
    # clause (which runs to the end of the turn) falls under the threshold while a short head passes. Chosen by replay over
    # three recorded calls (real model; every closed turn's final text, partials approximated by word prefixes; 319 remote
    # turns, hand labels). Added final-pass hits right / wrong over the current rule (cap 4, 3 trailing words):
    #   6 words 2/0 (with every anchor instead of 4: 3/1) | 7 words 2/1 | 8 words 2/0 | 9 words 3/0 | 10 words 2/0
    # 9 words with 0-2 trailing words adds a near miss on a turn that ends with its question; the trailing floor also keeps out
    # the prefix spikes of off-bank questions (embed.question_heads). The scores move by about 0.03 per word, so the length is
    # a measured choice, not a round number. About 19 ms per head on the GPU, at most 4 heads per closed turn.
    embed_heads: bool = True
    embed_head_words: int = 9
    embed_head_cap: int | None = 4
    embed_head_min_trail: int = 3      # words of the turn after a head: a head that is nearly the whole turn is a prefix of it
    # The single answer route (runtime/answer_route.py). The delay was chosen on pairs of recorded requests: a best case, because two slow
    # requests at the same moment may have the same cause. calls.jsonl has the real times (`hedged`).
    answer_hedge_s: float = 1.1        # no SAY line after this: the same request once more, on the other connection
    answer_limit_s: float = 5.0        # a request without a SAY line after this has failed; so has a card that gets no new text for so long
    lag_max_s: float = 5.0             # `turn.lag_s`: a turn whose last word is older than this gets no card by itself
    # The me layer (docs/specs/2026-10-16-verse-anytime-calls-design.md 2.2): retrieval of chunks of his files for a remote turn
    # (same partials as the bank matcher, on the same embedding thread), and the unprepared / room / card-now rules.
    # cosine floor of a chunk. The real model's background similarity is high: on the Dana fixtures (13 chunks, 9 questions
    # the files answer, 7 they do not) unrelated questions top out at 0.797 and answerable ones sit at 0.76-0.88, so 0.81 keeps
    # all 7 unrelated ones out and 6 of the 9 answerable ones in (the band is narrow: a miss only means no extra chunk). test_runtime_me.py::test_real_model_floor records it.
    me_retrieval_floor: float = 0.81
    me_retrieval_k: int = 3            # chunks per turn in an unprepared call
    me_retrieval_k_prepared: int = 2   # ...and in a prepared one (the pack carries most of it)
    me_retrieval_min_words: int = 5    # words in the partial (the bank matcher's gate)
    me_retrieval_final_wait_s: float = 0.150   # D waits this long for the final-text retrieval; F never waits
    me_files_max_chars: int = 4800     # FROM <OWNER>'S FILES in the tail: about 1,200 tokens
    room_min_words: int = 6            # room route: an automatic card needs a question cue and this many words
    room_probe_min_words: int = 5      # room route: a statement of at least this many words gets the (silent unless it is a question) statement probe (was 8: Italian yes/no questions without a wh-word, "ha avuto esperienza con ...", are 5-7 words and went unanswered)
    room_hold_s: float = 1.2           # room route: a card held back while he reads the one on screen fires after this long without reading
    room_hold_score: float = 0.35      # ... a new card replaces the one he is reading at once only when its text's own-voice share is below this (and a strong cue or the probe says question for him)
    unprepared_statement_min_words: int = 4   # unprepared: a statement shorter than this gets no probe
    card_now_match_edit: int = 6       # the real turn that follows a card-now answer within this edit distance gets no second card

    def embed_rule(self, lang: str) -> AcceptRule:
        """The paraphrase matcher's accept rule for a bank index built in `lang` (the session language)."""
        base = {"threshold": self.embed_threshold, "margin": self.embed_margin, "consecutive": self.embed_consecutive,
                "fast_threshold": self.embed_fast_threshold, "fast_margin": self.embed_fast_margin,
                "fast_consecutive": self.embed_fast_consecutive, "support": self.embed_support,
                "isolation": self.embed_isolation, "isolation_rank": self.embed_isolation_rank}
        base.update(self.embed_lang_rules.get(lang, {}))
        return AcceptRule(**base)


# Memory index and search (docs/specs/2026-10-21-verse-memory-package-design.md 2.1-2.2; memory/index.py, memory/search.py).
MEMORY_CHUNK_ROWS = 8               # a turn chunk: at most this many consecutive transcript rows...
MEMORY_CHUNK_CHARS = 1_200          # ...and this many characters (a longer row is a chunk of its own); prep chunks share the cap
MEMORY_CANDIDATES = 60              # top-N of the BM25 list and of the cosine list that go into the rank fusion
MEMORY_RRF_K = 60                   # reciprocal rank fusion: score = sum of 1 / (K + rank)
MEMORY_SOURCE_WEIGHTS = {"turn": 1.0, "summary": 1.2, "prep": 0.6, "chat": 0.5}
MEMORY_EXCERPT_TOKENS = 16_000      # the excerpts of one question, estimated with ask.est_tokens
MEMORY_SESSION_EXCERPT_TOKENS = 6_000   # ...of which one session may take this much
MEMORY_EMBED_BATCH = 32             # chunks embedded per batch in phase 2 of the index run
MEMORY_EMBED_PIECE_CHARS = 2_400    # a text longer than this is embedded in pieces (EmbeddingGemma takes 1,024 tokens, 1 to 5.8 chars each)
MEMORY_EMBED_MIN_PIECE_CHARS = 64   # a failing piece is halved down to this size; below it the chunk is skipped


# Memory Ask and the pre-meeting brief (spec 2.3, 2.4; runtime/memory_ask.py, memory/brief.py).
MEMORY_HISTORY_PAIRS = 6            # Q/A pairs of a memory chat that are sent again (text only)
MEMORY_CATALOG_MAX = 400            # SESSION CATALOG lines (newest first); older meetings are searched but not listed
BRIEF_MAX_SESSIONS = 8              # past sessions a brief reads
BRIEF_EXCERPT_TOKENS = 18_000       # ...of excerpts in all, split evenly between them
BRIEF_MAX_TOKENS = ROLES["brief"].max_tokens
BRIEF_PACK_CHARS = 2_400            # brief.md as the live model sees it (about 600 tokens)


def brief_params() -> dict:
    """The brief's request tuple. Its row keeps effort low: at medium, thinking used the whole cap before the text (live check)."""
    return request_params("brief")


# The master persona (verse_brain/persona): ONE request per finished session, after the call (never during one).
PERSONA_BUDGET_USD = 0.80           # default spend cap of one session's request; it sizes max_tokens (input priced first)
PERSONA_MAX_TOKENS = ROLES["persona"].max_tokens         # output cap, adaptive thinking included
PERSONA_MIN_TOKENS = 2_000          # a budget that leaves less than this for the output is refused (error kind `budget`)
PERSONA_ROWS_TOKENS = 40_000        # CALL ROWS in the request, cut at whole rows (owner rows measured 2.7-14k tokens per meeting)
PERSONA_CONTEXT_TOKENS = 6_000      # CURRENT PERSONA in the request, cut at whole lines


def persona_params(est_input_tokens: int, budget_usd: float | None = None) -> dict:
    """The persona request tuple with max_tokens sized so that the estimated input plus the whole output stays within `budget_usd` at
    its model's prices. Raises ValueError when the budget leaves less than PERSONA_MIN_TOKENS for the output."""
    budget = PERSONA_BUDGET_USD if budget_usd is None else budget_usd
    pin, pout, _ = PRICES[model_of("persona")]
    left = budget - est_input_tokens * pin / 1e6
    max_tokens = min(PERSONA_MAX_TOKENS, int(left * 1e6 / pout)) if left > 0 else 0
    if max_tokens < PERSONA_MIN_TOKENS:
        raise ValueError(f"a budget of ${budget:.2f} leaves {max(0, max_tokens)} output tokens (need {PERSONA_MIN_TOKENS})")
    return request_params("persona", max_tokens=max_tokens)
