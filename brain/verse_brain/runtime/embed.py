"""Paraphrase bank matcher (plan Phase 1b F3): EmbeddingGemma 2 (text 270M, LiteRT-LM, GPU) over the session bank.

The Swift n-gram matcher catches exact phrasings; this path catches the same question asked in other words. It runs in
the brain because the brain already receives every remote `partial` and holds the session's bank.

- `start`: the bank index (question + paraphrases of every entry, the phrases Swift's `BankEntry.phrases(for:)` uses) is
  embedded once, on the embedding thread, while the pre-warm runs.
- Every remote partial that passes the cheap gates (index ready, question cue, >= `embed_min_words` words, no Swift
  n-gram hit for the turn) is queued. One job runs at a time on a single worker thread; while it runs, newer partials
  replace older queued ones (stale partials are dropped, the newest always runs). The event loop never waits for it.
- A hit needs top-1 >= `embed_threshold`, a margin >= `embed_margin` over the runner-up entry, the top entry's second-best
  phrase >= `embed_support`, top-1 minus the 4th-best entry >= `embed_isolation` (near misses, 2026-11-12), and the same
  entry on `embed_consecutive` consecutive evaluated partials of the turn (F3: short prefixes lock on the wrong entry).
- If `litert_lm` or the model is missing, or the engine fails, the path logs once and stays off; nothing else changes.

Query and document prefix: the symmetric "sentence similarity" task prompt (`bench/embed`, mode `sym`; the accept rule in
`settings.py` was measured on its vectors and on the stored replay `eval/out/f3-embed`).

Clause anchoring (`question_clause`): real turns are long and unpunctuated, with the question at their end after 20-90
words of preamble, and the whole turn never reaches the threshold against a short prepared question. A job therefore also
scores the text from the last mid-turn question cue to the end of the turn, with its own accept-rule state and the same
gates; the engine takes the better of the two hits.

Question heads (`question_heads`, final pass only): the clause still runs to the end of the turn, and talk after the question
dilutes it. The final text of a closed turn is also scored as short heads (the first `HEAD_WORDS` words from each of the last
question anchors), with the same gates; the best passing lane wins. Every text is put through `spoken_form` before it is
embedded ("C sharp" -> "C#"), queries and bank phrases alike.
"""

from __future__ import annotations

import asyncio
import logging
import math
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from operator import mul
from typing import Callable, Protocol

log = logging.getLogger("verse.runtime.embed")

PREFIX = "task: sentence similarity | text: "   # query and document (bench/embed PREFIX["sym"])

DEFAULT_MODEL = ("~/Library/Application Support/Verse/models/embeddinggemma-2-text-270m-litert/"
                 "embeddinggemma-2-text-270m.litertlm")


class EmbedUnavailable(Exception):
    """The embedding path cannot run (library or model missing, engine failed to load)."""


class Embedder(Protocol):
    def embed(self, text: str) -> list[float]: ...

    def close(self) -> None: ...


class LiteRtEmbedder:
    """`litert_lm.EmbeddingEngine` on one thread. Build, call and close it on the same (embedding) thread."""

    def __init__(self, model_path: str = DEFAULT_MODEL, backend: str = "gpu") -> None:
        path = os.path.expanduser(model_path)
        if not os.path.isfile(path):
            raise EmbedUnavailable(f"model not found: {path}")
        try:
            import litert_lm  # noqa: PLC0415 - optional dependency, loaded only when the path is used
        except ImportError as e:
            raise EmbedUnavailable(f"litert_lm not importable: {e}") from e
        try:
            litert_lm.set_min_log_severity(litert_lm.LogSeverity.ERROR)
            be = litert_lm.Backend.GPU() if backend == "gpu" else litert_lm.Backend.CPU()
            # The engine refuses to start when its cache folder is missing (a freshly installed model has none).
            cache_dir = os.path.join(os.path.dirname(path), "cache")
            os.makedirs(cache_dir, exist_ok=True)
            self._eng = litert_lm.EmbeddingEngine(path, backend=be, cache_dir=cache_dir)
        except Exception as e:  # noqa: BLE001 - any engine failure turns the path off
            raise EmbedUnavailable(f"engine failed to load: {type(e).__name__}: {e}") from e

    def embed(self, text: str) -> list[float]:
        return list(self._eng.compute_embedding(text).embedding)

    def close(self) -> None:
        eng, self._eng = getattr(self, "_eng", None), None
        if eng is not None:
            eng.close()


def accepted(top1: float, second: float, threshold: float, margin: float) -> bool:
    """The cosine and margin gates of one evaluation (the consecutive-partials gate is counted by the caller)."""
    return top1 >= threshold and top1 - second >= margin


@dataclass(frozen=True)
class AcceptRule:
    """The accept rule of one language (settings.Config.embed_rule builds it).

    Base lane: top-1 >= `threshold`, margin >= `margin`, the same entry on `consecutive` consecutive evaluated partials; the
    final text of a closed turn needs one evaluation. Fast lane (off when `fast_threshold` is None): the same entry on
    `fast_consecutive` consecutive evaluations that each pass `fast_threshold` / `fast_margin` hits at once, one partial
    earlier than the base lane allows.

    Two more gates on every evaluation (both lanes and the final text; None turns one off), computed from the same cosines:
    - `support`: the top entry's SECOND-best phrase must score at least this. A real paraphrase is close to several of the
      entry's phrasings; a near miss or another entry's paraphrase usually rides on one of them (`Scores.support`).
    - `isolation`: top-1 minus the score of the entry ranked `isolation_rank` + 1 must be at least this. A near miss on a
      bank topic sits close to several related entries at once; a paraphrase stands out from the pack (`Scores.isolation`)."""
    threshold: float
    margin: float
    consecutive: int
    fast_threshold: float | None = None
    fast_margin: float = 0.0
    fast_consecutive: int = 2
    support: float | None = None
    isolation: float | None = None
    isolation_rank: int = 3


@dataclass(frozen=True)
class Scores:
    """One query scored against the bank index. `entries`: the best entries by their best phrase (id, cosine), at most
    `RANKED` of them; `support`: the top entry's second-best phrase (its best one when it has a single phrase, so the support
    gate cannot reject an entry that has nothing to support it with)."""
    entries: list[tuple[str, float]]
    support: float | None

    RANKED = 6

    @property
    def top(self) -> list[tuple[str, float]]:
        return self.entries[:2]

    def isolation(self, rank: int = 3) -> float | None:
        """top-1 minus the entry at index `rank` (the 4th best for rank 3; the last one in a smaller bank, 1.0 with one entry)."""
        if not self.entries:
            return None
        if len(self.entries) == 1:
            return 1.0
        return self.entries[0][1] - self.entries[min(rank, len(self.entries) - 1)][1]


def entry_scores(phrase_scores: list[float], doc_entry: list[int], ids: list[str]) -> Scores:
    """Per-entry best and second-best phrase cosine -> Scores. Shared by BankIndex and the offline tools (ml_calib, rescore)."""
    best = [-2.0] * len(ids)
    second = [-2.0] * len(ids)
    count = [0] * len(ids)
    for s, e in zip(phrase_scores, doc_entry):
        count[e] += 1
        if s > best[e]:
            best[e], second[e] = s, best[e]
        elif s > second[e]:
            second[e] = s
    order = sorted((i for i in range(len(ids)) if count[i]), key=lambda i: best[i], reverse=True)
    if not order:
        return Scores([], None)
    t = order[0]
    sup = second[t] if count[t] > 1 else best[t]
    return Scores([(ids[i], best[i]) for i in order[:Scores.RANKED]], sup)


def gate_failed(rule: AcceptRule, s1: float, s2: float, support: float | None = None,
                isolation: float | None = None) -> str | None:
    """The first per-evaluation gate of `rule` that rejects the evaluation ("threshold", "margin", "support", "isolation"), or
    None when every gate passes (the events.jsonl `embed` event records it, so a call's decisions can be read afterwards)."""
    if s1 < rule.threshold:
        return "threshold"
    if s1 - s2 < rule.margin:
        return "margin"
    if rule.support is not None and (support is None or support < rule.support):
        return "support"
    if rule.isolation is not None and (isolation is None or isolation < rule.isolation):
        return "isolation"
    return None


def gates_ok(rule: AcceptRule, s1: float, s2: float, support: float | None = None, isolation: float | None = None) -> bool:
    """Every per-evaluation gate of `rule`: cosine, margin, and (when the rule has them) support and isolation. A gate the rule
    has but whose value is missing (None) fails: an evaluation that cannot be checked is not accepted. Shared by the engine and
    the offline tools (eval/rescore_bank.py, bench/embed/ml_calib.py), which re-decide stored evaluations with it."""
    return gate_failed(rule, s1, s2, support, isolation) is None


@dataclass
class MatchState:
    """Per-turn state of the accept rule: the current candidate, its run lengths, the last id sent."""
    cand: str | None = None
    count: int = 0          # consecutive evaluations of `cand` that pass the base gates
    fast: int = 0           # ... of which the trailing run also passes the fast gates
    sent: str | None = None

    def reset(self) -> None:
        self.cand, self.count, self.fast = None, 0, 0


def step(state: MatchState, rule: AcceptRule, top: str | None, s1: float, s2: float, final: bool = False,
         support: float | None = None, isolation: float | None = None) -> str | None:
    """Advance the rule by one evaluation. -> the bank id to show now, or None. Shared by the engine and the offline tools
    (eval/rescore_bank.py, bench/embed/ml_calib.py), so a replayed decision is the engine's decision. `support` / `isolation`
    are the evaluation's Scores.support / Scores.isolation(rule.isolation_rank) (needed when the rule has those gates)."""
    if top is None or not gates_ok(rule, s1, s2, support, isolation):
        state.reset()
        return None
    if top == state.cand:
        state.count += 1
    else:
        state.cand, state.count, state.fast = top, 1, 0
    fast_ok = rule.fast_threshold is not None and accepted(s1, s2, rule.fast_threshold, rule.fast_margin)
    state.fast = state.fast + 1 if fast_ok else 0
    hit = final or state.count >= rule.consecutive or (fast_ok and state.fast >= rule.fast_consecutive)
    if hit and top != state.sent:
        state.sent = top
        return top
    return None


# Question cues that may open the clause, per language (the English sets of Swift's `Cues.swift`). A language without an
# entry has no clause lane. An auxiliary opens a clause only in question order, followed by a subject ("do you", "is there"):
# in statement order ("the role is open", "what the result was") it is no cue.
_CLAUSE_WH = {"en": frozenset({"what", "why", "how", "when", "where", "which", "who", "whom", "whose", "what's", "how's",
                               "who's"})}
_CLAUSE_ASK = {"en": frozenset({"explain", "describe", "tell", "walk", "talk", "elaborate"})}
_CLAUSE_AUX = {"en": frozenset({"do", "does", "did", "can", "could", "would", "will", "is", "are", "have", "has", "should",
                                "was", "were"})}
_CLAUSE_SUBJECTS = {"en": frozenset({"you", "your", "we", "they", "i", "he", "she", "it", "there"})}
# A question word followed by a subject or a determiner opens a subordinate clause, not a question ("where you are today",
# "what we care about", "when the team grew"): Swift's `enClauseAfterWh`.
_CLAUSE_AFTER_WH = {"en": frozenset({"i", "we", "they", "he", "she", "it", "you", "that", "this", "the", "a", "an", "my", "our",
                                     "your", "their", "his", "her"})}
# Words in front of a cue that do not make it "mid-turn" ("so, how did you ..." is a turn that starts with its question).
_CLAUSE_LEADERS = {"en": frozenset({"and", "so", "but", "okay", "ok", "well", "alright", "then", "now", "also", "yeah", "um",
                                    "uh", "right", "great", "thanks", "thank", "sure", "good", "oh", "hey", "hi", "hello",
                                    "perfect", "nice", "cool", "you", "know", "like"})}


_CLAUSE_WH_REACH = 4      # words between a question word and its auxiliary ("what kind of tools do you")


def _word(w: str) -> str:
    return w.lower().strip(".,;:!?\"()[]")


def question_clause(text: str, lang: str, min_words: int) -> tuple[int, str] | None:
    """The question clause at the end of a long turn: (word index of its first word, the text from there to the end), or None.

    The clause starts at the last run of question cue words after word 0 ("... and the team moved last year so how long would
    the migration take" -> "how long would the migration take"). None when the language has no cue set, when no cue
    follows real preamble (only leader words in front of it: that turn starts with its question and the whole-turn lane
    already scores it), or when the clause has fewer than `min_words` words (the same floor as the whole turn)."""
    wh, ask, aux = _CLAUSE_WH.get(lang), _CLAUSE_ASK.get(lang), _CLAUSE_AUX.get(lang)
    if wh is None or ask is None or aux is None:
        return None
    subjects, leaders, after_wh = _CLAUSE_SUBJECTS[lang], _CLAUSE_LEADERS[lang], _CLAUSE_AFTER_WH[lang]
    words = text.split()
    low = [_word(w) for w in words]

    def asks_wh(i: int) -> bool:
        return low[i] in wh and ("'" in low[i] or i + 1 >= len(low) or low[i + 1] not in after_wh)

    def cue(i: int) -> bool:
        w = low[i]
        return asks_wh(i) or w in ask or (w in aux and i + 1 < len(low) and low[i + 1] in subjects)

    anchor = None
    for i in range(1, len(low)):
        if cue(i) and not cue(i - 1):        # the first word of a run ("when would you": the clause opens at "when")
            anchor = i
    if anchor is not None and low[anchor] in aux:
        # a question-order auxiliary a few words after a question word belongs to it ("how soon could you", "what kind of
        # tools do you"): the clause opens at the question word
        for j in range(anchor - 1, max(0, anchor - _CLAUSE_WH_REACH) - 1, -1):
            if j >= 1 and asks_wh(j):
                anchor = j
                break
    if anchor is None or all(w in leaders or not w for w in low[:anchor]):
        return None
    if len(words) - anchor < min_words:
        return None
    return anchor, " ".join(words[anchor:])


HEAD_WORDS = 9      # words of a question head (question_heads)
HEAD_CAP = 4        # ... from at most this many anchors, the last ones of the turn
HEAD_MIN_TRAIL = 3  # ... each followed by at least this many words of the turn


def question_anchors(text: str, lang: str) -> list[int]:
    """Word indices where a question starts: the first word of every run of question cue words, word 0 included when it is a
    cue (the cue definition of `question_clause`; a question-order auxiliary a few words after a question word moves the
    anchor back to that word). Empty for a language without a cue set."""
    wh, ask, aux = _CLAUSE_WH.get(lang), _CLAUSE_ASK.get(lang), _CLAUSE_AUX.get(lang)
    if wh is None or ask is None or aux is None:
        return []
    subjects, after_wh = _CLAUSE_SUBJECTS[lang], _CLAUSE_AFTER_WH[lang]
    low = [_word(w) for w in text.split()]

    def asks_wh(i: int) -> bool:
        return low[i] in wh and ("'" in low[i] or i + 1 >= len(low) or low[i + 1] not in after_wh)

    def cue(i: int) -> bool:
        w = low[i]
        return asks_wh(i) or w in ask or (w in aux and i + 1 < len(low) and low[i + 1] in subjects)

    out: set[int] = set()
    for i in range(len(low)):
        if cue(i) and (i == 0 or not cue(i - 1)):
            a = i
            if low[a] in aux:
                for j in range(a - 1, max(0, a - _CLAUSE_WH_REACH) - 1, -1):
                    if asks_wh(j):
                        a = j
                        break
            out.add(a)
    return sorted(out)


def question_heads(text: str, lang: str, min_words: int, n: int = HEAD_WORDS, cap: int | None = HEAD_CAP,
                   min_trail: int = HEAD_MIN_TRAIL, first: int = 0) -> list[tuple[int, str]]:
    """Short question heads of a closed turn: the first `n` words from each of the last `cap` question anchors
    (`question_anchors`; None = every anchor), as (word index, text). The clause lane runs to the end of the turn, and the
    talk that follows a question dilutes it under the threshold ("can you start in March because the team is small and the
    project is already late" passes as the head "can you start in March because the team is", not as the whole clause). A head
    shorter than `min_words` is left out, and so is one followed by fewer than `min_trail` words of the turn: heads are for
    the talk after a question, and a head that is nearly the whole turn is a prefix of it. Prefixes of an off-bank question
    spike above the threshold ("What would you change about X if you" over "... if you joined"); the partial lanes keep them
    out with the consecutive gate, and a final pass has a single evaluation. Scored on the final pass only (engine
    `_embed_final`), with the same gates as the other lanes. Anchors before word `first` are left out (the engine passes the
    start of a continuation piece that asks a question of its own: a head from an earlier piece's question can only hit that
    older question's entry)."""
    words = text.split()
    anchors = [a for a in question_anchors(text, lang) if a >= first]
    if cap is not None:
        anchors = anchors[-cap:] if cap > 0 else []
    out = []
    for a in anchors:
        head = words[a:a + n]
        if len(head) >= min_words and len(words) - (a + len(head)) >= max(1, min_trail):
            out.append((a, " ".join(head)))
    return out


# Spoken forms of names the bank writes in symbols: the recogniser writes "C sharp" where the prepared question says "C#", and
# on a recorded call that cost the right entry about 0.045 of cosine (enough to fail the threshold). Applied to every text before it is embedded
# (queries and bank phrases alike); word positions (clause, heads) are counted on the text as heard.
_SPOKEN_FORMS = tuple((re.compile(p, re.IGNORECASE), r) for p, r in (
    (r"\bc[\s-]+sharp\b", "C#"),
    (r"\bf[\s-]+sharp\b", "F#"),
    (r"\bc[\s-]+plus[\s-]+plus\b", "C++"),
    (r"\basp[\s-]+dot[\s-]*net\b", "ASP.NET"),
    (r"(?<![\w.])dot[\s-]*net\b", ".NET"),
))


def spoken_form(text: str) -> str:
    """`text` with the spoken forms of _SPOKEN_FORMS written as the bank writes them (unchanged when it has none)."""
    for rx, rep in _SPOKEN_FORMS:
        text = rx.sub(rep, text)
    return text


def unit(v: list[float]) -> list[float]:
    n = math.sqrt(sum(x * x for x in v))
    return [x / n for x in v] if n > 0 else list(v)


def bank_phrases(rec: dict, lang: str) -> list[str]:
    """The entry's question plus its paraphrases in `lang` (all languages when `lang` has none), as in Swift's
    `BankEntry.phrases(for:)`."""
    out = [rec.get("question", "")]
    para = rec.get("paraphrases") or {}
    if para.get(lang):
        out += list(para[lang])
    else:
        for k in sorted(para):
            out += list(para[k] or [])
    return [p for p in out if isinstance(p, str) and p.strip()]


class BankIndex:
    """Unit vectors of every bank phrase; scores a query as the best phrase per entry (cosine)."""

    def __init__(self, embedder: Embedder, bank: dict[str, dict], lang: str) -> None:
        self.lang = lang                       # the accept rule is chosen by the language the index was built in
        self.ids: list[str] = sorted(bank)
        self.doc_entry: list[int] = []
        self.vecs: list[list[float]] = []
        for ei, bid in enumerate(self.ids):
            for p in bank_phrases(bank[bid], lang):
                self.vecs.append(unit(embedder.embed(PREFIX + spoken_form(p.strip()))))
                self.doc_entry.append(ei)

    def __len__(self) -> int:
        return len(self.vecs)

    def score(self, qv: list[float]) -> Scores:
        return entry_scores([sum(map(mul, qv, dv)) for dv in self.vecs], self.doc_entry, self.ids)

    def top2(self, qv: list[float]) -> list[tuple[str, float]]:
        return self.score(qv).top


@dataclass
class Job:
    turn_id: str
    text: str
    queued: float          # time.perf_counter() when queued
    final: bool = False    # the closed turn's final text (one pass at the endpoint), not a growing partial
    clause: str | None = None   # the question clause at the end of `text` (question_clause), scored in the same job
    clause_at: int = -1         # its first word's index in `text`
    heads: tuple[tuple[int, str], ...] = ()   # question heads of a final text (question_heads): (word index, text)


@dataclass
class Result:
    top: list[tuple[str, float]]
    ms: float               # embed + match on the worker thread
    wait_ms: float          # queued -> started
    lang: str = ""          # the language of the index that scored it
    scores: Scores | None = None    # support / isolation of the same evaluation (None from callers that only have top-2)
    clause: Scores | None = None    # the job's question clause scored on its own (None when the job has no clause)
    heads: list[Scores] | None = None   # each of the job's question heads, in the job's order (None when it has none)


class EmbedPath:
    """Owns the worker thread, the index and the coalescing queue. `on_result(job, result)` runs on the event loop."""

    def __init__(self, factory: Callable[[], Embedder], on_result: Callable[[Job, Result], None],
                 spawn: Callable, emit_metric: Callable[..., None]) -> None:
        self._factory = factory
        self._on_result = on_result
        self._spawn = spawn
        self._metric = emit_metric
        self._pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="verse-embed")
        self._embedder: Embedder | None = None
        self._index: BankIndex | None = None
        self.state = "off"          # off | loading | ready | unavailable
        self._pending: Job | None = None
        self._busy = False
        self._warned = False
        self._gen = 0               # bumps on every (re)start and on close: results of an older index are dropped
        self._closed = False

    @property
    def ready(self) -> bool:
        return self.state == "ready"

    # ---- start: load the engine and embed the bank, off the event loop
    def start(self, bank: dict[str, dict], lang: str) -> None:
        if self.state == "unavailable" or self._closed:
            return
        self._gen += 1
        self.state = "loading"
        self._index = None
        self._pending = None
        self._spawn(self._load(bank, lang, self._gen))

    def _load_sync(self, bank: dict[str, dict], lang: str) -> tuple[BankIndex, float, float]:
        t0 = time.perf_counter()
        if self._embedder is None:
            emb = self._factory()
            if self._closed:            # closed while the engine loaded: nobody else will close it (review P4)
                emb.close()
                raise EmbedUnavailable("closed while loading")
            self._embedder = emb
        t1 = time.perf_counter()
        idx = BankIndex(self._embedder, bank, lang)
        return idx, (t1 - t0) * 1000, (time.perf_counter() - t1) * 1000

    async def _load(self, bank: dict[str, dict], lang: str, gen: int) -> None:
        loop = asyncio.get_running_loop()
        try:
            idx, load_ms, index_ms = await loop.run_in_executor(self._pool, self._load_sync, bank, lang)
        except Exception as e:  # noqa: BLE001 - EmbedUnavailable or anything the engine throws: the path stays off
            if not self._closed:
                self._unavailable(e)
            return
        if gen != self._gen or self._closed:
            return
        self._index = idx
        self.state = "ready"
        self._metric("", "embed_ready", docs=len(idx), entries=len(idx.ids), load_ms=round(load_ms, 1),
                     index_ms=round(index_ms, 1))
        self._kick()

    def _unavailable(self, e: BaseException) -> None:
        self.state = "unavailable"
        self._pending = None
        if not self._warned:
            self._warned = True
            reason = str(e) if isinstance(e, EmbedUnavailable) else f"{type(e).__name__}: {e}"
            log.warning("embedding matcher off: %s", reason)
            self._metric("", "embed_unavailable", reason=reason[:200])

    # ---- partials
    def submit(self, turn_id: str, text: str, final: bool = False, clause: tuple[int, str] | None = None,
               heads: list[tuple[int, str]] | None = None) -> None:
        """Queue a partial (or, with `final`, the text of a closed turn), with its question clause when it has one
        (`question_clause`) and, for a final text, its question heads (`question_heads`); a queued, not yet started job is
        replaced (only the newest runs)."""
        if self.state not in ("ready", "loading"):
            return
        at, ctext = clause if clause is not None else (-1, None)
        self._pending = Job(turn_id, text, time.perf_counter(), final, ctext, at, tuple(heads or ()))
        self._kick()

    def drop(self, turn_id: str) -> None:
        if self._pending is not None and self._pending.turn_id == turn_id:
            self._pending = None

    def _kick(self) -> None:
        if self._busy or self._pending is None or not self.ready:
            return
        self._busy = True
        self._spawn(self._drain())

    def _match_sync(self, job: Job, index: BankIndex, embedder: Embedder) -> Result:
        # The index and the engine are captured on the event loop when the job is dispatched: a restart (language change)
        # replaces self._index while this runs, and the result is then dropped by the generation check (review P4).
        t0 = time.perf_counter()

        def score(text: str) -> Scores:
            return index.score(unit(embedder.embed(PREFIX + spoken_form(text.strip()))))

        sc = score(job.text)
        cs = score(job.clause) if job.clause else None
        hs = [score(h) for _, h in job.heads] if job.heads else None
        return Result(sc.top, (time.perf_counter() - t0) * 1000, (t0 - job.queued) * 1000, index.lang, sc, cs, hs)

    async def _drain(self) -> None:
        loop = asyncio.get_running_loop()
        try:
            while self._pending is not None and self.ready and self._index is not None and self._embedder is not None:
                job, self._pending = self._pending, None
                gen, index, embedder = self._gen, self._index, self._embedder
                try:
                    res = await loop.run_in_executor(self._pool, self._match_sync, job, index, embedder)
                except Exception as e:  # noqa: BLE001
                    if gen == self._gen:     # a failure of an index that has been replaced or closed is not the path failing
                        self._unavailable(e)
                    return
                if gen == self._gen:
                    self._on_result(job, res)
        finally:
            self._busy = False

    # ---- other jobs on the same thread (follow my answer: card lines, pack lines, his words)
    async def run_job(self, fn: Callable[[Embedder], object]):
        """Run `fn(embedder)` on the embedding worker thread (serialised with the bank jobs; the engine and the GPU are
        shared) once the model is loaded. Raises EmbedUnavailable when the path is off or failed."""
        while self.state == "loading":
            await asyncio.sleep(0.02)
        if self.state != "ready" or self._embedder is None:
            raise EmbedUnavailable(f"embedding path {self.state}")
        loop = asyncio.get_running_loop()
        return await loop.run_in_executor(self._pool, fn, self._embedder)

    # ---- shutdown
    def close(self) -> None:
        self.state = "off" if self.state != "unavailable" else self.state
        self._closed = True
        self._gen += 1              # a load or a match still on the worker thread is dropped when it returns
        self._pending = None
        emb, self._embedder = self._embedder, None
        if emb is not None:
            try:
                self._pool.submit(emb.close)
            except RuntimeError:
                pass
        self._pool.shutdown(wait=False)
