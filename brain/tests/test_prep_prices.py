"""Prices (models.py): what one request costs, the cheaper cache reads of the 5.5 and 5.6 models, Haiku's long-prompt tier, and a model
the table does not know."""

from __future__ import annotations

import logging

import pytest

from verse_brain.models import HAIKU, OPUS_5_5, OPUS_5_6, PRICES, SONNET_5_5, SONNET_5_6, rounded, spend_usd
from verse_brain.prep.model import Usage

M = 1_000_000


@pytest.mark.parametrize("model,pin,pout,pread", [(SONNET_5_5, 2, 10, 0.10), (SONNET_5_6, 2, 10, 0.10), (OPUS_5_5, 4, 20, 0.20),
                                                  (OPUS_5_6, 4, 20, 0.20), (HAIKU, 0.10, 0.50, 0.01)])
def test_each_kind_of_token_has_its_price(model, pin, pout, pread):
    n = 100_000                                        # up to here Haiku is on its normal tier
    assert spend_usd(model, Usage(input=n)) == pytest.approx(pin / 10)
    assert spend_usd(model, Usage(output=M)) == pytest.approx(pout)
    assert spend_usd(model, Usage(cache_read=n)) == pytest.approx(pread / 10)
    assert spend_usd(model, Usage(cache_write=n)) == pytest.approx(1.25 * pin / 10)
    assert spend_usd(model, Usage(1200, 340, 5000, 700)) == pytest.approx(
        (1200 * pin + 340 * pout + 5000 * pread + 700 * 1.25 * pin) / M)


def test_a_model_without_a_price_costs_none_and_is_logged_once(caplog):
    with caplog.at_level(logging.WARNING, logger="verse.models"):
        assert spend_usd("some-new-model", Usage(input=M)) is None
        assert spend_usd("some-new-model", Usage(input=M)) is None
    assert [r.getMessage() for r in caplog.records] == ["no price for model some-new-model: its cost is not counted"]
    assert rounded(None) is None and rounded(0.12345678) == 0.123457


def test_haiku_over_100k_uses_the_long_tier():
    short = Usage(input=0, output=1_000_000, cache_read=100_000)
    assert spend_usd(HAIKU, short) == pytest.approx(0.50 + 100_000 * 0.01 / 1e6)                   # exactly 100k: short tier
    long_ = Usage(input=1_000_000, output=1_000_000, cache_read=100_001, cache_write=0)
    assert spend_usd(HAIKU, long_) == pytest.approx(0.50 * 1 + 2.50 + 100_001 * 0.05 / 1e6)
    # the prompt size counts input + cache read + cache write
    assert spend_usd(HAIKU, Usage(input=10, cache_read=60_000, cache_write=40_001)) == pytest.approx(
        (10 * 0.50 + 40_001 * 0.50 * 1.25 + 60_000 * 0.05) / 1e6)
    # Sonnet and Opus have no long tier
    for model in (SONNET_5_5, SONNET_5_6, OPUS_5_5, OPUS_5_6):
        assert spend_usd(model, Usage(input=500_000)) == pytest.approx(PRICES[model][0] / 2)
