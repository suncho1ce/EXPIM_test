"""Движок FIFO отдельно от базы."""

import pytest

from app.fifo import Lot, SaleLine, Shortage, allocate


def test_sale_takes_oldest_lots_first():
    lots = [Lot(2, "2026-12-03", 3, 300_000), Lot(1, "2026-12-01", 1, 80_000)]
    sales = [SaleLine(10, "2026-12-05", 2), SaleLine(11, "2026-12-06", 1)]

    result = {(a.sale_id, a.lot_id): (a.qty, a.cost) for a in allocate(lots, sales)}

    assert result == {(10, 1): (1, 80_000), (10, 2): (1, 100_000), (11, 2): (1, 100_000)}


def test_lot_received_after_sale_is_not_used():
    lots = [Lot(1, "2026-12-10", 5, 50_000)]
    with pytest.raises(Shortage) as e:
        allocate(lots, [SaleLine(1, "2026-12-05", 1)])
    assert e.value.missing == 1


def test_partial_takes_add_up_to_lot_amount_exactly():
    # 1000 ₽ за 3 шт. не делится на копейки: сумма списаний всё равно ровно 1000 ₽.
    lots = [Lot(1, "2026-12-01", 3, 100_000)]
    sales = [SaleLine(i, "2026-12-02", 1) for i in (1, 2, 3)]
    costs = [a.cost for a in allocate(lots, sales)]
    assert costs == [33_333, 33_334, 33_333]  # копейка округления уходит туда, где накопилась
    assert sum(costs) == 100_000
