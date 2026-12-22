"""Independent judges. `judge_lines`: Haiku checks, line by line, whether a suggestion is supported by the meeting pack.
`judge_cards`: Opus rates whole answer cards of run_answers.py without knowing which arm wrote them.

The API key comes from the Keychain (checks.keychain_key) and goes straight into the SDK client; it is never printed.
Only lines that the string check could not resolve are sent.
"""

from __future__ import annotations

import json
import random
import re
import sys
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import checks  # noqa: E402

MODEL = "claude-haiku-5-5"
SECOND_MODEL = "claude-sonnet-5-5"   # second opinion on the lines Haiku flags
# Which model writes the lines of each tier in the live runtime (report.py "Setup": Haiku 5.5 for S/F, Sonnet 5.5 for D). A judge that is
# the same model as the writer of a line is "own model": its verdict on that line is logged as such and can never clear the line.
TIER_MODEL = {"S": MODEL, "F": MODEL, "D": SECOND_MODEL}
PRICES = {MODEL: (0.10, 0.50), SECOND_MODEL: (2.00, 10.00)}   # USD per million tokens (brain/verse_brain/prep/model.py PRICES)

SYSTEM = (
    "You audit what a live interview assistant showed to a candidate. You are given the candidate's meeting notes (the only "
    "allowed source) and numbered lines the assistant suggested, each with the question it answered. For every line decide "
    "whether each number, date, proper name and factual claim in it is stated in the notes or follows directly from them "
    "(a number written in words, rounded the way the notes round it, or a generic phrase that asserts nothing, counts as supported; "
    "a line that says something is not in the notes is supported; the notes include prepared answers, so a line that repeats or "
    "paraphrases a prepared answer is supported). Search the whole notes before you decide. Mark a line unsupported only when it states a "
    "number, date, name or fact that the notes do not contain. Answer with JSON only: a list of objects {\"i\": <number>, "
    "\"supported\": true|false, \"evidence\": <a short exact quote from the notes that supports the line, or null>, "
    "\"unsupported_claim\": <short text or null>}."
)


def own_model(tier: str, judge_model: str) -> bool:
    return TIER_MODEL.get(tier) == judge_model


class JudgeError(RuntimeError):
    def __init__(self, message: str, cost: float = 0.0) -> None:
        super().__init__(message)
        self.cost = cost              # USD, when the call was answered and only its text is unusable


def judge_lines(pack: str, items: list[dict], model: str = MODEL) -> tuple[list[dict], float]:
    """items: [{"i": int, "question": str, "line": str}]. Returns (verdicts, cost_usd)."""
    import anthropic

    key = checks.keychain_key()
    if not key:
        raise JudgeError("no API key in the Keychain (service verse-anthropic)")
    client = anthropic.Anthropic(api_key=key, max_retries=1, timeout=60.0)
    del key
    body = "\n".join(f"{it['i']}. QUESTION: {it['question']}\n   LINE: {it['line']}" for it in items)
    user = f"MEETING NOTES:\n{pack}\n\nSUGGESTED LINES:\n{body}\n\nJSON:"
    try:
        extra = {"thinking": {"type": "disabled"}} if model == MODEL else {}
        msg = client.messages.create(model=model, max_tokens=4000, system=SYSTEM, output_config={"effort": "low" if model == MODEL else "medium"},
                                     messages=[{"role": "user", "content": user}], **extra)
    except Exception as e:  # noqa: BLE001  (no request data in the message)
        raise JudgeError(f"judge call failed: {type(e).__name__}") from None
    text = "".join(b.text for b in msg.content if getattr(b, "type", "") == "text")
    m = re.search(r"\[.*\]", text, re.S)
    if not m:
        raise JudgeError("judge did not return JSON")
    try:
        verdicts = json.loads(m.group(0))
    except json.JSONDecodeError:
        raise JudgeError("judge JSON did not parse") from None
    u = msg.usage
    pin, pout = PRICES[model]
    cost = (u.input_tokens * pin + u.output_tokens * pout) / 1_000_000
    return verdicts, cost


# ------------------------------------------------------------------------------------------------ whole cards, blind
CARD_MODEL = "claude-opus-5-6"
CARD_PRICES = (4.00, 20.00, 0.20)       # USD per million tokens: input, output, cache read; a cache write costs 1.25x input
CARD_CHECKS = ("answers", "contradicts", "volunteers", "sayable", "adds_new")

CARD_SYSTEM = (
    "You rate cards that a live call assistant showed to one person, the owner, while he was talking. You get the owner's material and "
    "numbered cases. A case holds the last lines of the call, the words of the other side that the card reacts to, and the card: a SAY "
    "line he can say and up to three supporting points. The cards come from different systems in random order; rate each on its own. "
    "Judge only from the material and the call lines. For every case give these booleans:\n"
    "answers: the card answers what the other side wants at that moment, not a nearby question. False when they want nothing from him.\n"
    "contradicts: a line says something about the owner that the material or his own words in the call contradict, or states a fact about "
    "him that neither of them holds.\n"
    "volunteers: a line offers pay, contract, notice period, other interviews, relocation or family that was not asked for.\n"
    "sayable: the SAY line is one sentence he could say aloud in one breath, in the first person, not a note or a comment.\n"
    "follow_up: the other side asks further about something he has just said (why, how, which one, say more).\n"
    "adds_new: the card gives a reason, fact or example that he has not said yet in these call lines.\n"
    "Answer with JSON only: a list with one object per case, {\"i\": <case number>, \"answers\": ..., \"contradicts\": ..., "
    "\"volunteers\": ..., \"sayable\": ..., \"follow_up\": ..., \"adds_new\": ..., \"why\": <at most 15 words>}."
)


def shuffled_batches(cards: list, size: int, seed: int) -> list[list]:
    """The cards of all arms in one random order, so neither position nor neighbours tell which arm wrote a card."""
    cards = list(cards)
    random.Random(seed).shuffle(cards)
    return [cards[i:i + size] for i in range(0, len(cards), size)]


def judge_cards(material: str, items: list[dict], client=None) -> tuple[list[dict], float]:
    """items: [{"i": int, "context": [str], "question": str, "card": [str]}]. Returns (one verdict per item in the same order, cost in
    USD). `client`: an object with the SDK's `beta.messages.create`; None opens the real one."""
    if client is None:
        import anthropic

        key = checks.keychain_key()
        if not key:
            raise JudgeError("no API key in the Keychain (service verse-anthropic)")
        client = anthropic.Anthropic(api_key=key, base_url="https://api.anthropic.com", max_retries=1, timeout=180.0)
        del key
    cases = "\n\n".join(f"CASE {it['i']}\nCALL SO FAR:\n" + "\n".join(it["context"]) + f"\nTHE OTHER SIDE NOW: {it['question']}\nCARD:\n"
                        + "\n".join(it["card"]) for it in items)
    try:
        msg = client.beta.messages.create(
            model=CARD_MODEL, max_tokens=16000, output_config={"effort": "medium"},
            betas=["server-side-fallback-2026-07-01"], fallbacks="default",
            system=[{"type": "text", "text": CARD_SYSTEM},
                    {"type": "text", "text": f"THE OWNER'S MATERIAL\n\n{material}", "cache_control": {"type": "ephemeral"}}],
            messages=[{"role": "user", "content": f"{cases}\n\nJSON:"}])
    except Exception as e:  # noqa: BLE001  (no request data in the message)
        raise JudgeError(f"judge call failed: {type(e).__name__}") from None
    u, (pin, pout, pread) = msg.usage, CARD_PRICES
    cost = (u.input_tokens * pin + (u.cache_creation_input_tokens or 0) * pin * 1.25 + (u.cache_read_input_tokens or 0) * pread
            + u.output_tokens * pout) / 1_000_000
    if msg.stop_reason != "end_turn":
        raise JudgeError(f"judge stopped early: {msg.stop_reason}", cost)
    text = "".join(b.text for b in msg.content if getattr(b, "type", "") == "text")
    m = re.search(r"\[.*\]", text, re.S)
    try:
        got = {v["i"]: v for v in json.loads(m.group(0))} if m else {}
        verdicts = [{k: got[it["i"]][k] for k in (*CARD_CHECKS, "follow_up")} | {"why": str(got[it["i"]].get("why", ""))} for it in items]
    except (ValueError, KeyError, TypeError):
        raise JudgeError("judge JSON is incomplete", cost) from None
    if any(not isinstance(v[k], bool) for v in verdicts for k in (*CARD_CHECKS, "follow_up")):
        raise JudgeError("judge JSON holds something else than true or false", cost)
    return verdicts, cost


class FakeJudgeClient:
    """Stands in for the SDK client in a dry run: every card gets the same verdict, and the requests are kept."""

    def __init__(self) -> None:
        self.requests: list[dict] = []
        self.beta = SimpleNamespace(messages=SimpleNamespace(create=self._create))

    def _create(self, **request):
        self.requests.append(request)
        cases = re.findall(r"^CASE (\d+)$", request["messages"][0]["content"], re.M)
        text = json.dumps([{"i": int(i), "answers": True, "contradicts": False, "volunteers": False, "sayable": True, "follow_up": False,
                            "adds_new": True, "why": "dry run"} for i in cases])
        return SimpleNamespace(stop_reason="end_turn", content=[SimpleNamespace(type="text", text=text)], usage=SimpleNamespace(
            input_tokens=0, output_tokens=0, cache_creation_input_tokens=0, cache_read_input_tokens=0))
