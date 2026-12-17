"""Изменение данных: новое поступление или продажа с пересчётом FIFO.

Каждая операция идёт в одной транзакции: запись → пересчёт FIFO товара → сравнение
себестоимости продаж до и после. Если пересчёт не сходится (товара не хватает), всё откатывается.
"""

from __future__ import annotations

import sqlite3

from app import db, fifo

MAX_MANUAL_ROWS = 300  # защита публичного демо от разрастания базы


class DomainError(Exception):
    """Понятная пользователю ошибка бизнес-правила."""


def _sale_costs(conn: sqlite3.Connection, product_id: int) -> dict[int, sqlite3.Row]:
    return {
        r["sale_id"]: r
        for r in conn.execute(
            "SELECT sale_id, sold_at, marketplace, product, qty, cost, profit FROM sale_pnl WHERE product_id = ?",
            (product_id,),
        )
    }


def _stock_value(conn: sqlite3.Connection, product_id: int) -> int:
    return conn.execute(
        "SELECT COALESCE((SELECT SUM(amount) FROM purchases WHERE product_id = ?), 0)"
        " - COALESCE((SELECT SUM(a.cost) FROM fifo_allocations a JOIN sales s ON s.id = a.sale_id"
        "             WHERE s.product_id = ?), 0)",
        (product_id, product_id),
    ).fetchone()[0]


def _diff(before: dict[int, sqlite3.Row], after: dict[int, sqlite3.Row]) -> list[dict]:
    changed = []
    for sale_id, old in before.items():
        new = after[sale_id]
        if old["cost"] != new["cost"]:
            changed.append(
                {
                    "sale_id": sale_id,
                    "sold_at": new["sold_at"],
                    "marketplace": new["marketplace"],
                    "product": new["product"],
                    "qty": new["qty"],
                    "cost_before": old["cost"],
                    "cost_after": new["cost"],
                    "profit_before": old["profit"],
                    "profit_after": new["profit"],
                }
            )
    return sorted(changed, key=lambda c: (c["sold_at"], c["sale_id"]))


def _product_name(conn: sqlite3.Connection, product_id: int) -> str:
    row = conn.execute("SELECT name FROM products WHERE id = ?", (product_id,)).fetchone()
    if row is None:
        raise DomainError("Такого товара нет")
    return row["name"]


def _check_limit(conn: sqlite3.Connection, table: str) -> None:
    count = conn.execute(f"SELECT COUNT(*) FROM {table} WHERE source = 'manual'").fetchone()[0]
    if count >= MAX_MANUAL_ROWS:
        raise DomainError("В демо добавлено слишком много записей. Верните тестовые данные кнопкой «Сбросить».")


def _recalc(conn: sqlite3.Connection, product_id: int, product: str, new_sale_id: int | None = None) -> None:
    try:
        db.recalc_product(conn, product_id)
    except fifo.Shortage as e:
        sale = conn.execute(
            "SELECT s.sold_at, m.name AS marketplace FROM sales s JOIN marketplaces m ON m.id = s.marketplace_id"
            " WHERE s.id = ?",
            (e.sale.id,),
        ).fetchone()
        day = _ru_date(sale["sold_at"])
        if e.sale.id == new_sale_id:
            raise DomainError(
                f"На {day} на складе не хватает {e.missing} шт. товара «{product}» для этой продажи."
            ) from None
        raise DomainError(
            f"Эта продажа забирает товар «{product}», уже списанный на продажу {day} ({sale['marketplace']}): "
            f"ей не хватит {e.missing} шт."
        ) from None


def _ru_date(iso: str) -> str:
    y, m, d = iso.split("-")
    return f"{d}.{m}.{y}"


def add_purchase(conn: sqlite3.Connection, product_id: int, received_at: str, qty: int, unit_price: int) -> dict:
    """unit_price в копейках. Возвращает id партии и список продаж, у которых изменилась себестоимость."""
    with db.write_lock, db.transaction(conn):
        product = _product_name(conn, product_id)
        _check_limit(conn, "purchases")
        before = _sale_costs(conn, product_id)
        stock_before = _stock_value(conn, product_id)
        purchase_id = conn.execute(
            "INSERT INTO purchases (product_id, received_at, qty, amount) VALUES (?, ?, ?, ?)",
            (product_id, received_at, qty, qty * unit_price),
        ).lastrowid
        _recalc(conn, product_id, product)
        return {
            "purchase_id": purchase_id,
            "product": product,
            "changed_sales": _diff(before, _sale_costs(conn, product_id)),
            "stock_value_before": stock_before,
            "stock_value_after": _stock_value(conn, product_id),
        }


def add_sale(
    conn: sqlite3.Connection,
    *,
    sold_at: str,
    marketplace_id: int,
    product_id: int,
    qty: int,
    unit_price: int,
    commission: int,
    logistics: int,
    advertising: int,
) -> dict:
    """Суммы в копейках; расходы положительными числами. Продажа сверх остатка отклоняется."""
    with db.write_lock, db.transaction(conn):
        product = _product_name(conn, product_id)
        if conn.execute("SELECT 1 FROM marketplaces WHERE id = ?", (marketplace_id,)).fetchone() is None:
            raise DomainError("Такой площадки нет")
        _check_limit(conn, "sales")
        before = _sale_costs(conn, product_id)
        stock_before = _stock_value(conn, product_id)
        sale_id = conn.execute(
            "INSERT INTO sales (sold_at, marketplace_id, product_id, qty, revenue) VALUES (?, ?, ?, ?, ?)",
            (sold_at, marketplace_id, product_id, qty, qty * unit_price),
        ).lastrowid
        db.insert_operations(conn, sale_id, commission, logistics, advertising)
        _recalc(conn, product_id, product, new_sale_id=sale_id)
        after = _sale_costs(conn, product_id)
        new_sale = after.pop(sale_id)
        return {
            "sale_id": sale_id,
            "product": product,
            "sale_cost": new_sale["cost"],
            "sale_profit": new_sale["profit"],
            "changed_sales": _diff(before, after),
            "stock_value_before": stock_before,
            "stock_value_after": _stock_value(conn, product_id),
        }
