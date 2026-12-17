"""Граничные случаи API и защита публичного демо."""

import sqlite3
from concurrent.futures import ThreadPoolExecutor

from tests.conftest import rub


def test_stock_before_first_purchase_is_empty_not_error(client):
    r = client.get("/api/stock", params={"date_to": "2026-11-30"})
    assert r.status_code == 200
    assert (r.json()["total_qty"], r.json()["total_value"]) == (0, 0)


def test_one_sided_period(client):
    r = client.get("/api/dashboard", params={"date_from": "2026-12-10"})
    assert r.status_code == 200
    assert r.json()["kpi"]["revenue"] == 0
    r = client.get("/api/sales", params={"date_to": "2026-12-05"})
    assert [line["sold_at"] for line in r.json()["lines"]] == ["2026-12-05"]
    assert client.get("/api/dashboard", params={"date_from": "2026-12-10", "date_to": "2026-12-01"}).status_code == 422


def test_sales_filters_and_totals_match_kpi(client):
    r = client.get("/api/sales", params={"marketplace_id": 1}).json()
    assert {line["marketplace"] for line in r["lines"]} == {"Ozon"}
    assert (r["totals"]["revenue"], r["totals"]["profit"], r["totals"]["margin"]) == (rub(5400), rub(1410), 26.1)
    kpi = client.get("/api/dashboard").json()["kpi"]
    all_sales = client.get("/api/sales").json()["totals"]
    assert (all_sales["profit"], all_sales["margin"]) == (kpi["profit"], kpi["margin"])


def test_percent_rounds_half_away_from_zero():
    from app.reports import percent

    assert percent(105, 2000) == 5.3  # 5,25% → 5,3, а не банковское 5,2
    assert percent(-105, 2000) == -5.3
    assert percent(1, 0) is None


def test_lot_amount_not_divisible_by_qty(client):
    r = client.post("/api/purchases", json={"product_id": 2, "received_at": "2026-12-08", "qty": 3, "amount": "1000"})
    assert r.status_code == 201
    lots = client.get("/api/stock", params={"date_to": "2026-12-31"}).json()["lots"]
    assert [lot["amount"] for lot in lots if lot["received_at"] == "2026-12-08"] == [rub(1000)]
    both = {"product_id": 2, "received_at": "2026-12-08", "qty": 3, "amount": "1000", "unit_price": "5"}
    assert client.post("/api/purchases", json=both).status_code == 422


def test_unknown_sale_and_pages(client):
    assert client.get("/api/sales/999").status_code == 404
    assert client.get("/health").json() == {"status": "ok"}
    assert "EXPIM" in client.get("/").text
    refs = client.get("/api/references").json()
    assert [p["name"] for p in refs["products"]] == ["Товар А", "Товар Б"]
    assert refs["bounds"] == {"min": "2026-12-01", "max": "2026-12-07", "sales_max": "2026-12-07"}


def test_post_requires_json_content_type(client):
    """Простая HTML-форма с чужого сайта не может отправить JSON: защита от CSRF."""
    r = client.post("/api/reset", content="x", headers={"Content-Type": "text/plain"})
    assert r.status_code == 415


def test_reset_is_rate_limited(client):
    codes = [client.post("/api/reset", json={}).status_code for _ in range(6)]
    assert codes[:5] == [200] * 5
    assert codes[5] == 429


def test_concurrent_sales_never_oversell(client):
    """Товара А осталась 1 шт.: из пяти одновременных продаж по 1 шт. проходит ровно одна."""
    sale = {"sold_at": "2026-12-08", "marketplace_id": 1, "product_id": 1, "qty": 1, "unit_price": "1500"}
    with ThreadPoolExecutor(max_workers=5) as pool:
        codes = list(pool.map(lambda _: client.post("/api/sales", json=sale).status_code, range(5)))
    assert sorted(codes) == [201, 422, 422, 422, 422]
    assert client.get("/api/stock").json()["by_product"][0]["qty"] == 0


def test_database_error_returns_503(client, monkeypatch):
    from app import reports

    def broken(*_args, **_kwargs):
        raise sqlite3.OperationalError("database is locked")

    monkeypatch.setattr(reports, "dashboard", broken)
    r = client.get("/api/dashboard")
    assert r.status_code == 503


def test_export_sales_csv_for_excel(client):
    r = client.get("/api/export/sales.csv", params={"date_from": "2026-12-01", "date_to": "2026-12-31"})
    assert r.status_code == 200
    assert "expim_sales_2026-12-01_2026-12-31.csv" in r.headers["content-disposition"]
    text = r.content.decode("utf-8")
    assert text.startswith("﻿Дата;Площадка;Товар")
    lines = text.strip().split("\r\n")
    assert lines[1] == "05.12.2026;Ozon;Товар А;2;3000,00;1800,00;300,00;100,00;150,00;550,00;650,00;21,7"
    assert lines[-1].startswith("Итого;;;5;6900,00;4000,00;")
    assert lines[-1].endswith(";1610,00;23,3")


def test_export_lots_csv(client):
    text = client.get("/api/export/lots.csv", params={"date_to": "2026-12-31"}).content.decode("utf-8")
    assert text.strip().split("\r\n")[-1] == "Итого;;;;;;4;2800,00"
    assert client.get("/api/export/other.csv").status_code == 422
