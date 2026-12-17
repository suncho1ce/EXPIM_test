"""Ключевая бизнес-логика через API: эталон из задания, пересчёт задним числом, защита от продажи сверх остатка."""

from tests.conftest import rub


def test_reference_numbers_from_task(client):
    """Цифры совпадают с ручным расчётом по тестовым данным (эталон в README)."""
    d = client.get("/api/dashboard", params={"date_from": "2026-12-01", "date_to": "2026-12-31"}).json()
    k = d["kpi"]
    assert (k["revenue"], k["cost"], k["expenses"], k["profit"]) == (rub(6900), rub(4000), rub(1290), rub(1610))
    assert k["margin"] == 23.3
    assert (k["stock_value"], k["stock_qty"]) == (rub(2800), 4)

    lines = {(c["product"], c["marketplace"]): (c["cost"], c["profit"], c["margin"]) for c in d["matrix"]}
    assert lines == {
        ("Товар А", "Ozon"): (rub(1800), rub(650), 21.7),
        ("Товар А", "Wildberries"): (rub(1000), rub(200), 13.3),
        ("Товар Б", "Ozon"): (rub(1200), rub(760), 31.7),
    }
    by_product = {p["name"]: (p["revenue"], p["profit"]) for p in d["by_product"]}
    assert by_product == {"Товар А": (rub(4500), rub(850)), "Товар Б": (rub(2400), rub(760))}
    stock = {p["product"]: (p["qty"], p["value"]) for p in d["stock"]["by_product"]}
    assert stock == {"Товар А": (1, rub(1000)), "Товар Б": (3, rub(1800))}


def test_backdated_purchase_recalculates_past_sale(client):
    """Поступление задним числом меняет себестоимость уже прошедшей продажи и остатки."""
    r = client.post(
        "/api/purchases", json={"product_id": 1, "received_at": "2026-12-02", "qty": 1, "unit_price": "700"}
    )
    assert r.status_code == 201
    changed = r.json()["changed_sales"]
    assert [(c["sold_at"], c["cost_before"], c["cost_after"]) for c in changed] == [
        ("2026-12-05", rub(1800), rub(1500))
    ]

    k = client.get("/api/dashboard").json()["kpi"]
    assert (k["cost"], k["profit"], k["stock_value"]) == (rub(3700), rub(1910), rub(3800))
    sale_id = changed[0]["sale_id"]
    sale = client.get(f"/api/sales/{sale_id}").json()
    assert [(a["received_at"], a["cost"]) for a in sale["allocations"]] == [
        ("2026-12-01", rub(800)),
        ("2026-12-02", rub(700)),
    ]


def test_sale_over_stock_is_rejected_and_nothing_changes(client):
    before = client.get("/api/dashboard").json()["kpi"]

    r = client.post(
        "/api/sales",
        json={
            "sold_at": "2026-12-07",
            "marketplace_id": 2,
            "product_id": 1,
            "qty": 2,
            "unit_price": "1500",
        },
    )
    assert r.status_code == 422
    assert "не хватает 1 шт." in r.json()["detail"]
    assert client.get("/api/dashboard").json()["kpi"] == before


def test_backdated_sale_cannot_take_stock_of_later_sale(client):
    """Продажа задним числом не может забрать товар, уже списанный на более позднюю продажу."""
    # На 04.12 Товара А 4 шт., хватает на саму продажу, но тогда продаже WB 06.12 не останется ни одной.
    r = client.post(
        "/api/sales",
        json={
            "sold_at": "2026-12-04",
            "marketplace_id": 1,
            "product_id": 1,
            "qty": 2,
            "unit_price": "1500",
        },
    )
    assert r.status_code == 422
    assert "06.12.2026 (Wildberries)" in r.json()["detail"]


def test_new_sale_with_expenses_updates_profit(client):
    r = client.post(
        "/api/sales",
        json={
            "sold_at": "2026-12-08",
            "marketplace_id": 2,
            "product_id": 2,
            "qty": 1,
            "unit_price": "1300",
            "commission": "130",
            "logistics": "60",
            "advertising": "0",
        },
    )
    assert r.status_code == 201
    body = r.json()
    assert (body["sale_cost"], body["sale_profit"]) == (rub(600), rub(1300 - 600 - 190))
    k = client.get("/api/dashboard").json()["kpi"]
    assert (k["revenue"], k["profit"], k["stock_value"]) == (rub(8200), rub(1610 + 510), rub(2200))


def test_period_filter_and_stock_at_period_end(client):
    d = client.get("/api/dashboard", params={"date_from": "2026-12-06", "date_to": "2026-12-06"}).json()
    assert (d["kpi"]["revenue"], d["kpi"]["profit"]) == (rub(1500), rub(200))
    # На конец 06.12: Товар А 1 шт. по 1000, Товар Б 5 шт. по 600 (продажа Б только 07.12).
    assert d["kpi"]["stock_value"] == rub(1000 + 3000)


def test_reset_returns_task_data(client):
    client.post("/api/purchases", json={"product_id": 1, "received_at": "2026-12-02", "qty": 1, "unit_price": "700"})
    assert client.post("/api/reset", json={}).status_code == 200
    d = client.get("/api/dashboard").json()
    assert d["kpi"]["profit"] == rub(1610)
    assert all(lot["source"] == "seed" for lot in d["stock"]["lots"])


def test_invalid_input_is_rejected(client):
    r = client.post("/api/purchases", json={"product_id": 1, "received_at": "2026-12-02", "qty": 0, "unit_price": "-5"})
    assert r.status_code == 422
    r = client.post("/api/purchases", json={"product_id": 99, "received_at": "2026-12-02", "qty": 1, "unit_price": "5"})
    assert r.status_code == 422
