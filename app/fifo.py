"""Движок FIFO: чистая функция без базы данных.

Правила:
- партии берутся по порядку (дата поступления, id), продажи списываются по порядку (дата продажи, id);
- продажа может списать только партию, поступившую в тот же день или раньше;
- если товара на дату продажи не хватает, это ошибка (`Shortage`), а не отрицательный остаток;
- стоимость частичного списания считается от накопленной доли партии, поэтому при полном
  списании сумма по партии сходится до копейки (1000 ₽ за 3 шт. = 333,33 + 333,34 + 333,33).
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Lot:
    id: int
    received_at: str  # ISO-дата YYYY-MM-DD
    qty: int
    amount: int  # копейки, сумма всей партии


@dataclass(frozen=True)
class SaleLine:
    id: int
    sold_at: str
    qty: int


@dataclass(frozen=True)
class Allocation:
    sale_id: int
    lot_id: int
    qty: int
    cost: int  # копейки


class Shortage(Exception):
    """На дату продажи товара меньше, чем продано."""

    def __init__(self, sale: SaleLine, missing: int):
        self.sale = sale
        self.missing = missing
        super().__init__(f"sale {sale.id} on {sale.sold_at}: missing {missing}")


def _share(amount: int, part: int, whole: int) -> int:
    """amount * part / whole с округлением половины вверх, в целых числах."""
    return (2 * amount * part + whole) // (2 * whole)


def allocate(lots: list[Lot], sales: list[SaleLine]) -> list[Allocation]:
    """Списывает продажи одного товара с партий по FIFO."""
    ordered_lots = sorted(lots, key=lambda lot: (lot.received_at, lot.id))
    consumed = [0] * len(ordered_lots)
    allocations: list[Allocation] = []
    first_open = 0  # первая партия с остатком

    for sale in sorted(sales, key=lambda s: (s.sold_at, s.id)):
        need = sale.qty
        i = first_open
        while need > 0 and i < len(ordered_lots) and ordered_lots[i].received_at <= sale.sold_at:
            lot = ordered_lots[i]
            left = lot.qty - consumed[i]
            if left > 0:
                take = min(left, need)
                before = consumed[i]
                consumed[i] += take
                cost = _share(lot.amount, consumed[i], lot.qty) - _share(lot.amount, before, lot.qty)
                allocations.append(Allocation(sale.id, lot.id, take, cost))
                need -= take
            if consumed[i] == lot.qty and i == first_open:
                first_open += 1
            i += 1
        if need > 0:
            raise Shortage(sale, need)

    return allocations
