"""Подключение к SQLite, создание схемы, тестовые данные и пересчёт FIFO."""

from __future__ import annotations

import os
import sqlite3
import threading
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

from app import fifo

APP_DIR = Path(__file__).parent
SCHEMA_SQL = (APP_DIR / "schema.sql").read_text(encoding="utf-8")

# Записи сериализуем: пересчёт FIFO читает и пишет несколько таблиц, гонки не нужны.
write_lock = threading.Lock()


def db_path() -> str:
    return os.environ.get("EXPIM_DB", str(APP_DIR.parent / "data" / "expim.db"))


def connect(path: str | None = None) -> sqlite3.Connection:
    path = path or db_path()
    if path != ":memory:":
        Path(path).parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path, isolation_level=None, check_same_thread=False, timeout=5)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 5000")  # первым: дальше любая команда может ждать блокировку
    conn.execute("PRAGMA foreign_keys = ON")
    return conn


@contextmanager
def transaction(conn: sqlite3.Connection) -> Iterator[sqlite3.Connection]:
    """Транзакция записи: блокировка на запись берётся сразу, а не при первом INSERT."""
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield conn
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise


@contextmanager
def snapshot(conn: sqlite3.Connection) -> Iterator[sqlite3.Connection]:
    """Транзакция чтения: все SELECT одного отчёта видят один и тот же снимок базы (WAL)."""
    conn.execute("BEGIN")
    try:
        yield conn
    finally:
        if conn.in_transaction:
            conn.execute("ROLLBACK")


# Тестовые данные из задания. Год в задании не указан, берём 2026.
SEED_PRODUCTS = [(1, "A-001", "Товар А"), (2, "B-001", "Товар Б")]
SEED_MARKETPLACES = [(1, "ozon", "Ozon"), (2, "wb", "Wildberries")]
SEED_PURCHASES = [  # (дата, товар, кол-во, цена за единицу в рублях)
    ("2026-12-01", 1, 1, 800),
    ("2026-12-03", 1, 3, 1000),
    ("2026-12-04", 2, 5, 600),
]
SEED_SALES = [  # (дата, площадка, товар, кол-во, цена за единицу, комиссия, логистика, реклама)
    ("2026-12-05", 1, 1, 2, 1500, 300, 100, 150),
    ("2026-12-06", 2, 1, 1, 1500, 150, 50, 100),
    ("2026-12-07", 1, 2, 2, 1200, 240, 120, 80),
]


def init_schema(conn: sqlite3.Connection) -> None:
    conn.executescript(SCHEMA_SQL)


def seed(conn: sqlite3.Connection) -> None:
    """Возвращает базу к тестовым данным из задания."""
    with transaction(conn):
        for table in ("fifo_allocations", "operations", "sales", "purchases", "marketplaces", "products"):
            conn.execute(f"DELETE FROM {table}")
        conn.executemany("INSERT INTO products (id, sku, name) VALUES (?, ?, ?)", SEED_PRODUCTS)
        conn.executemany("INSERT INTO marketplaces (id, code, name) VALUES (?, ?, ?)", SEED_MARKETPLACES)
        for received_at, product_id, qty, price in SEED_PURCHASES:
            conn.execute(
                "INSERT INTO purchases (product_id, received_at, qty, amount, source) VALUES (?, ?, ?, ?, 'seed')",
                (product_id, received_at, qty, qty * price * 100),
            )
        for sold_at, mp_id, product_id, qty, price, commission, logistics, ads in SEED_SALES:
            sale_id = conn.execute(
                "INSERT INTO sales (sold_at, marketplace_id, product_id, qty, revenue, source)"
                " VALUES (?, ?, ?, ?, ?, 'seed')",
                (sold_at, mp_id, product_id, qty, qty * price * 100),
            ).lastrowid
            insert_operations(conn, sale_id, commission * 100, logistics * 100, ads * 100)
        for (product_id,) in conn.execute("SELECT id FROM products").fetchall():
            recalc_product(conn, product_id)


def insert_operations(
    conn: sqlite3.Connection, sale_id: int, commission: int, logistics: int, advertising: int
) -> None:
    """Расходы площадки по продаже (в копейках, положительные) пишутся со знаком минус."""
    for op_type, value in (("commission", commission), ("logistics", logistics), ("advertising", advertising)):
        if value:
            conn.execute(
                "INSERT INTO operations (sale_id, op_type, amount) VALUES (?, ?, ?)",
                (sale_id, op_type, -value),
            )


def recalc_product(conn: sqlite3.Connection, product_id: int) -> None:
    """Пересобирает FIFO-списания товара с нуля. Вызывать внутри транзакции.

    В прототипе пересчёт идёт по всей истории товара: данных мало. В целевой схеме
    пересчёт идёт от даты изменения с блокировкой по товару (см. docs/ARCHITECTURE.md).
    Если товара не хватает, бросает fifo.Shortage, и вызывающий код откатывает транзакцию.
    """
    lots = [
        fifo.Lot(r["id"], r["received_at"], r["qty"], r["amount"])
        for r in conn.execute("SELECT id, received_at, qty, amount FROM purchases WHERE product_id = ?", (product_id,))
    ]
    sales = [
        fifo.SaleLine(r["id"], r["sold_at"], r["qty"])
        for r in conn.execute("SELECT id, sold_at, qty FROM sales WHERE product_id = ?", (product_id,))
    ]
    allocations = fifo.allocate(lots, sales)
    conn.execute(
        "DELETE FROM fifo_allocations WHERE sale_id IN (SELECT id FROM sales WHERE product_id = ?)",
        (product_id,),
    )
    conn.executemany(
        "INSERT INTO fifo_allocations (sale_id, purchase_id, qty, cost) VALUES (?, ?, ?, ?)",
        [(a.sale_id, a.lot_id, a.qty, a.cost) for a in allocations],
    )


def ensure_ready(conn: sqlite3.Connection) -> None:
    """Создаёт схему и при пустой базе загружает тестовые данные."""
    conn.execute("PRAGMA journal_mode = WAL")  # режим хранится в файле базы, достаточно один раз
    init_schema(conn)
    if conn.execute("SELECT COUNT(*) FROM products").fetchone()[0] == 0:
        seed(conn)
