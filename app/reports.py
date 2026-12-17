"""Отчёты для экрана руководителя. Вся арифметика по деньгам в копейках."""

from __future__ import annotations

import csv
import io
import sqlite3
from decimal import ROUND_HALF_UP, Decimal
from functools import cache
from pathlib import Path

SQL_DIR = Path(__file__).parent / "sql"


@cache
def sql(name: str) -> str:
    return (SQL_DIR / f"{name}.sql").read_text(encoding="utf-8")


MONEY_FIELDS = ("revenue", "cost", "commission", "logistics", "advertising", "expenses", "profit")


def percent(part: int, whole: int) -> float | None:
    """Доля в процентах с одним знаком, округление половины от нуля (как в бухгалтерии).

    Все проценты считаются только здесь, на сервере: интерфейс их не пересчитывает,
    поэтому плитка KPI и итог таблицы детализации всегда совпадают.
    """
    if not whole:
        return None
    return float((Decimal(part) * 100 / Decimal(whole)).quantize(Decimal("0.1"), rounding=ROUND_HALF_UP))


def margin(profit: int, revenue: int) -> float | None:
    """Маржинальность = прибыль / выручка."""
    return percent(profit, revenue)


def _rollup(rows: list[dict], key: str, name: str) -> list[dict]:
    groups: dict[int, dict] = {}
    for r in rows:
        g = groups.setdefault(
            r[key], {"id": r[key], "name": r[name], "qty": 0, "sales_count": 0, **dict.fromkeys(MONEY_FIELDS, 0)}
        )
        for f in (*MONEY_FIELDS, "qty", "sales_count"):
            g[f] += r[f]
    result = list(groups.values())
    for g in result:
        g["margin"] = margin(g["profit"], g["revenue"])
    return sorted(result, key=lambda g: g["profit"], reverse=True)


def data_bounds(conn: sqlite3.Connection) -> dict:
    """Границы данных. Для стартового периода интерфейс берёт месяц последней продажи,
    чтобы поступление в будущем месяце не открывало пустой экран."""
    row = conn.execute(
        "SELECT MIN(d) AS min_date, MAX(d) AS max_date FROM ("
        " SELECT received_at AS d FROM purchases UNION ALL SELECT sold_at FROM sales)"
    ).fetchone()
    sales = conn.execute("SELECT MIN(sold_at) AS min_date, MAX(sold_at) AS max_date FROM sales").fetchone()
    return {
        "min": row["min_date"],
        "max": row["max_date"],
        "sales_max": sales["max_date"] or row["max_date"],
    }


def sales_lines(
    conn: sqlite3.Connection,
    date_from: str,
    date_to: str,
    product_id: int | None = None,
    marketplace_id: int | None = None,
) -> list[dict]:
    params = {"date_from": date_from, "date_to": date_to, "product_id": product_id, "marketplace_id": marketplace_id}
    lines = [dict(r) for r in conn.execute(sql("sales_pnl"), params)]
    for line in lines:
        line["margin"] = margin(line["profit"], line["revenue"])
    return lines


def sales_totals(lines: list[dict]) -> dict:
    totals = {f: sum(line[f] for line in lines) for f in (*MONEY_FIELDS, "qty")}
    totals["margin"] = margin(totals["profit"], totals["revenue"])
    return totals


def sales_report(conn: sqlite3.Connection, date_from: str, date_to: str, **filters) -> dict:
    """Продажи с итогами: итог считается здесь же, чтобы совпадать с KPI до копейки и десятой процента."""
    lines = sales_lines(conn, date_from, date_to, **filters)
    return {"lines": lines, "totals": sales_totals(lines)}


def stock(conn: sqlite3.Connection, date_to: str) -> dict:
    lots = [dict(r) for r in conn.execute(sql("stock_lots"), {"date_to": date_to})]
    by_product: dict[int, dict] = {
        r["id"]: {"product_id": r["id"], "product": r["name"], "qty": 0, "value": 0, "lots": []}
        for r in conn.execute("SELECT id, name FROM products ORDER BY name")
    }
    for lot in lots:
        p = by_product[lot["product_id"]]
        p["qty"] += lot["remaining_qty"]
        p["value"] += lot["remaining_value"]
        if lot["remaining_qty"] > 0:
            p["lots"].append(lot)
    products = list(by_product.values())
    return {
        "date": date_to,
        "total_qty": sum(p["qty"] for p in products),
        "total_value": sum(p["value"] for p in products),
        "by_product": products,
        "lots": lots,
    }


def dashboard(conn: sqlite3.Connection, date_from: str, date_to: str) -> dict:
    matrix = [dict(r) for r in conn.execute(sql("pnl_matrix"), {"date_from": date_from, "date_to": date_to})]
    for cell in matrix:
        cell["margin"] = margin(cell["profit"], cell["revenue"])

    totals = {f: sum(c[f] for c in matrix) for f in (*MONEY_FIELDS, "qty", "sales_count")}
    stock_data = stock(conn, date_to)
    kpi = {
        **totals,
        "gross_profit": totals["revenue"] - totals["cost"],
        "margin": margin(totals["profit"], totals["revenue"]),
        "expense_share": percent(totals["expenses"], totals["revenue"]),
        "stock_value": stock_data["total_value"],
        "stock_qty": stock_data["total_qty"],
    }

    by_marketplace = _rollup(matrix, "marketplace_id", "marketplace")
    for m in by_marketplace:
        m["expense_share"] = percent(m["expenses"], m["revenue"])

    return {
        "period": {"from": date_from, "to": date_to},
        "bounds": data_bounds(conn),
        "kpi": kpi,
        "by_product": _rollup(matrix, "product_id", "product"),
        "by_marketplace": by_marketplace,
        "matrix": matrix,
        "stock": stock_data,
        "sales": sales_report(conn, date_from, date_to),
    }


def sale_detail(conn: sqlite3.Connection, sale_id: int) -> dict | None:
    row = conn.execute("SELECT * FROM sale_pnl WHERE sale_id = ?", (sale_id,)).fetchone()
    if row is None:
        return None
    line = dict(row)
    line["margin"] = margin(line["profit"], line["revenue"])
    line["allocations"] = [dict(r) for r in conn.execute(sql("sale_allocations"), {"sale_id": sale_id})]
    line["operations"] = [
        dict(r)
        for r in conn.execute("SELECT op_type, amount FROM operations WHERE sale_id = ? ORDER BY id", (sale_id,))
    ]
    return line


def references(conn: sqlite3.Connection) -> dict:
    return {
        "products": [dict(r) for r in conn.execute("SELECT id, sku, name FROM products ORDER BY name")],
        "marketplaces": [dict(r) for r in conn.execute("SELECT id, code, name FROM marketplaces ORDER BY id")],
    }


# --- Выгрузка в CSV для Excel ----------------------------------------------------------------
# Excel в русской локали ждёт разделитель «;», запятую в дробях и BOM для UTF-8.


def _rub(kop: int) -> str:
    sign = "-" if kop < 0 else ""
    kop = abs(kop)
    return f"{sign}{kop // 100},{kop % 100:02d}"


def _ru_date(iso: str) -> str:
    return f"{iso[8:10]}.{iso[5:7]}.{iso[0:4]}"


def _pct(value: float | None) -> str:
    return "" if value is None else f"{value:.1f}".replace(".", ",")


def _csv(header: list[str], rows: list[list]) -> str:
    buf = io.StringIO()
    writer = csv.writer(buf, delimiter=";", lineterminator="\r\n")
    writer.writerow(header)
    writer.writerows(rows)
    return "﻿" + buf.getvalue()


def sales_csv(conn: sqlite3.Connection, date_from: str, date_to: str) -> str:
    report = sales_report(conn, date_from, date_to)
    money = ("revenue", "cost", "commission", "logistics", "advertising", "expenses", "profit")
    rows = [
        [
            _ru_date(r["sold_at"]),
            r["marketplace"],
            r["product"],
            r["qty"],
            *(_rub(r[f]) for f in money),
            _pct(r["margin"]),
        ]
        for r in report["lines"]
    ]
    t = report["totals"]
    rows.append(["Итого", "", "", t["qty"], *(_rub(t[f]) for f in money), _pct(t["margin"])])
    header = ["Дата", "Площадка", "Товар", "Кол-во", "Выручка", "Себестоимость FIFO", "Комиссия", "Логистика",
              "Реклама", "Расходы площадки", "Прибыль", "Маржа, %"]  # fmt: skip
    return _csv(header, rows)


def lots_csv(conn: sqlite3.Connection, date_to: str) -> str:
    data = stock(conn, date_to)
    rows = [
        [_ru_date(lot["received_at"]), lot["product"], lot["qty"], _rub(round(lot["amount"] / lot["qty"])),
         _rub(lot["amount"]), lot["sold_qty"], lot["remaining_qty"], _rub(lot["remaining_value"])]
        for lot in data["lots"]
    ]  # fmt: skip
    rows.append(["Итого", "", "", "", "", "", data["total_qty"], _rub(data["total_value"])])
    header = ["Дата поступления", "Товар", "Кол-во", "Цена за шт.", "Сумма партии",
              f"Списано на {_ru_date(date_to)}", "Остаток, шт.", "Остаток, ₽"]  # fmt: skip
    return _csv(header, rows)
