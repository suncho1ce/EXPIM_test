"""HTTP API и раздача интерфейса."""

from __future__ import annotations

import sqlite3
import time
from collections import defaultdict, deque
from collections.abc import Iterator
from contextlib import asynccontextmanager
from datetime import date
from decimal import Decimal
from pathlib import Path
from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field, field_validator

from app import db, reports, services

STATIC_DIR = Path(__file__).parent / "static"
MIN_DATE, MAX_DATE = date(2020, 1, 1), date(2030, 12, 31)


@asynccontextmanager
async def lifespan(_: FastAPI):
    conn = db.connect()
    try:
        db.ensure_ready(conn)
    finally:
        conn.close()
    yield


app = FastAPI(title="EXPIM: управленческая аналитика", version="1.0", lifespan=lifespan)
app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")


def get_conn() -> Iterator[sqlite3.Connection]:
    conn = db.connect()
    try:
        yield conn
    finally:
        conn.close()


Conn = Annotated[sqlite3.Connection, Depends(get_conn)]

# --- Ограничение частоты изменений: публичное демо без входа -----------------------------

WRITE_LIMIT, WRITE_WINDOW = 30, 60.0  # не больше 30 изменений в минуту с одного адреса
_writes: dict[str, deque[float]] = defaultdict(deque)


@app.middleware("http")
async def limit_writes(request: Request, call_next):
    if request.method == "POST":
        now = time.monotonic()
        key = request.client.host if request.client else "?"
        if len(_writes) > 10_000:  # не даём словарю расти бесконечно
            _writes.clear()
        hits = _writes[key]
        while hits and now - hits[0] > WRITE_WINDOW:
            hits.popleft()
        if len(hits) >= WRITE_LIMIT:
            return JSONResponse({"detail": "Слишком много изменений подряд, подождите минуту."}, status_code=429)
        hits.append(now)
    return await call_next(request)


@app.exception_handler(services.DomainError)
async def domain_error(_: Request, exc: services.DomainError):
    return JSONResponse({"detail": str(exc)}, status_code=422)


# --- Модели ввода -------------------------------------------------------------------------

Money = Annotated[Decimal, Field(ge=0, le=Decimal("10000000"), decimal_places=2)]
Price = Annotated[Decimal, Field(gt=0, le=Decimal("10000000"), decimal_places=2)]
Qty = Annotated[int, Field(gt=0, le=10000)]


def kopecks(rub: Decimal) -> int:
    return int(rub * 100)


def _check_date(value: date) -> date:
    if not MIN_DATE <= value <= MAX_DATE:
        raise ValueError(f"дата должна быть между {MIN_DATE} и {MAX_DATE}")
    return value


class PurchaseIn(BaseModel):
    product_id: int
    received_at: date
    qty: Qty
    unit_price: Price

    _date = field_validator("received_at")(_check_date)


class SaleIn(BaseModel):
    sold_at: date
    marketplace_id: int
    product_id: int
    qty: Qty
    unit_price: Price
    commission: Money = Decimal(0)
    logistics: Money = Decimal(0)
    advertising: Money = Decimal(0)

    _date = field_validator("sold_at")(_check_date)


# --- Маршруты -----------------------------------------------------------------------------


def _period(conn: sqlite3.Connection, date_from: date | None, date_to: date | None) -> tuple[str, str]:
    bounds = reports.data_bounds(conn)
    start = date_from.isoformat() if date_from else (bounds["min"] or MIN_DATE.isoformat())
    end = date_to.isoformat() if date_to else (bounds["max"] or MAX_DATE.isoformat())
    if start > end:
        raise HTTPException(422, "Начало периода позже конца")
    return start, end


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(STATIC_DIR / "index.html")


@app.get("/health")
def health(conn: Conn):
    conn.execute("SELECT 1 FROM products LIMIT 1").fetchone()
    return {"status": "ok"}


@app.get("/api/references")
def get_references(conn: Conn):
    return reports.references(conn)


@app.get("/api/dashboard")
def get_dashboard(conn: Conn, date_from: date | None = None, date_to: date | None = None):
    start, end = _period(conn, date_from, date_to)
    return reports.dashboard(conn, start, end)


@app.get("/api/sales")
def get_sales(
    conn: Conn,
    date_from: date | None = None,
    date_to: date | None = None,
    product_id: int | None = None,
    marketplace_id: int | None = None,
):
    start, end = _period(conn, date_from, date_to)
    return reports.sales_lines(conn, start, end, product_id, marketplace_id)


@app.get("/api/sales/{sale_id}")
def get_sale(conn: Conn, sale_id: int):
    detail = reports.sale_detail(conn, sale_id)
    if detail is None:
        raise HTTPException(404, "Продажа не найдена")
    return detail


@app.get("/api/stock")
def get_stock(conn: Conn, date_to: Annotated[date | None, Query()] = None):
    _, end = _period(conn, None, date_to)
    return reports.stock(conn, end)


@app.post("/api/purchases", status_code=201)
def post_purchase(conn: Conn, body: PurchaseIn):
    return services.add_purchase(
        conn, body.product_id, body.received_at.isoformat(), body.qty, kopecks(body.unit_price)
    )


@app.post("/api/sales", status_code=201)
def post_sale(conn: Conn, body: SaleIn):
    return services.add_sale(
        conn,
        sold_at=body.sold_at.isoformat(),
        marketplace_id=body.marketplace_id,
        product_id=body.product_id,
        qty=body.qty,
        unit_price=kopecks(body.unit_price),
        commission=kopecks(body.commission),
        logistics=kopecks(body.logistics),
        advertising=kopecks(body.advertising),
    )


@app.post("/api/reset")
def post_reset(conn: Conn):
    with db.write_lock:
        db.seed(conn)
    return {"status": "ok"}
