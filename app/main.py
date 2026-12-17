"""HTTP API и раздача интерфейса.

Приложение рассчитано на один процесс (`--workers 1`): блокировка записи и ограничитель
частоты живут в памяти процесса. Для нескольких процессов их нужно вынести в базу или Redis.
"""

from __future__ import annotations

import logging
import sqlite3
import time
from collections import OrderedDict, deque
from collections.abc import Iterator
from contextlib import asynccontextmanager
from datetime import date
from decimal import Decimal
from pathlib import Path
from typing import Annotated, Literal

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field, field_validator, model_validator

from app import db, reports, services

STATIC_DIR = Path(__file__).parent / "static"
MIN_DATE, MAX_DATE = date(2020, 1, 1), date(2030, 12, 31)
log = logging.getLogger("expim")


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
    """Соединение для изменений: транзакцию открывает слой services."""
    conn = db.connect()
    try:
        yield conn
    finally:
        conn.close()


def get_read_conn() -> Iterator[sqlite3.Connection]:
    """Соединение для отчётов: все запросы одного ответа читают один снимок базы."""
    conn = db.connect()
    try:
        with db.snapshot(conn):
            yield conn
    finally:
        conn.close()


Conn = Annotated[sqlite3.Connection, Depends(get_conn)]
ReadConn = Annotated[sqlite3.Connection, Depends(get_read_conn)]

# --- Защита публичного демо без входа -----------------------------------------------------
#
# Изменения ограничены по частоте с одного адреса, сброс данных строже. Адрес клиента берётся
# из X-Forwarded-For только от Caddy (см. deploy/), напрямую приложение наружу не открыто.
# POST принимает только application/json: простая HTML-форма с чужого сайта так отправить
# не может, это закрывает CSRF без токенов. Размер тела ограничен в Caddy.

LIMITS = {"write": (30, 60.0), "reset": (5, 60.0)}  # (запросов, за сколько секунд)
MAX_TRACKED_CLIENTS = 10_000
_hits: OrderedDict[tuple[str, str], deque[float]] = OrderedDict()


def _rate_limited(client: str, bucket: str) -> float | None:
    """Возвращает, через сколько секунд можно повторить, или None, если запрос разрешён."""
    limit, window = LIMITS[bucket]
    now = time.monotonic()
    key = (client, bucket)
    hits = _hits.setdefault(key, deque())
    _hits.move_to_end(key)
    while hits and now - hits[0] > window:
        hits.popleft()
    if len(hits) >= limit:
        return window - (now - hits[0])
    hits.append(now)
    while len(_hits) > MAX_TRACKED_CLIENTS:  # вытесняем давно не появлявшихся, а не сбрасываем всех
        _hits.popitem(last=False)
    return None


@app.middleware("http")
async def protect_writes(request: Request, call_next):
    if request.method == "POST":
        if request.headers.get("content-type", "").split(";")[0].strip() != "application/json":
            return JSONResponse({"detail": "Ожидается JSON (Content-Type: application/json)"}, status_code=415)
        bucket = "reset" if request.url.path == "/api/reset" else "write"
        retry = _rate_limited(request.client.host if request.client else "?", bucket)
        if retry is not None:
            return JSONResponse(
                {"detail": "Слишком много изменений подряд, подождите минуту."},
                status_code=429,
                headers={"Retry-After": str(int(retry) + 1)},
            )
    return await call_next(request)


@app.exception_handler(services.DomainError)
async def domain_error(_: Request, exc: services.DomainError):
    return JSONResponse({"detail": str(exc)}, status_code=422)


@app.exception_handler(sqlite3.Error)
async def database_error(_: Request, exc: sqlite3.Error):
    log.exception("Ошибка базы данных", exc_info=exc)
    return JSONResponse({"detail": "База данных временно недоступна, повторите запрос."}, status_code=503)


# --- Модели ввода -------------------------------------------------------------------------

Money = Annotated[Decimal, Field(ge=0, le=Decimal("10000000"), decimal_places=2)]
Price = Annotated[Decimal, Field(gt=0, le=Decimal("10000000"), decimal_places=2)]
Qty = Annotated[int, Field(gt=0, le=10000)]


def kopecks(rub: Decimal) -> int:
    return int(rub * 100)


def _check_date(value: date) -> date:
    if not MIN_DATE <= value <= MAX_DATE:
        raise ValueError(f"дата должна быть между {MIN_DATE:%d.%m.%Y} и {MAX_DATE:%d.%m.%Y}")
    return value


class PurchaseIn(BaseModel):
    """Партия задаётся ценой за штуку (как в задании) или суммой партии, если она не делится на штуки."""

    product_id: int
    received_at: date
    qty: Qty
    unit_price: Price | None = None
    amount: Price | None = None

    _date = field_validator("received_at")(_check_date)

    @model_validator(mode="after")
    def _one_price(self):
        if (self.unit_price is None) == (self.amount is None):
            raise ValueError("укажите цену за штуку или сумму партии")
        return self

    def amount_kopecks(self) -> int:
        return kopecks(self.amount) if self.amount is not None else self.qty * kopecks(self.unit_price)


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
    """Недостающая граница берётся из данных, но не так, чтобы период стал пустым."""
    bounds = reports.data_bounds(conn)
    if date_from and date_to and date_from > date_to:
        raise HTTPException(422, "Начало периода позже конца")
    end = date_to.isoformat() if date_to else (bounds["max"] or MAX_DATE.isoformat())
    start = date_from.isoformat() if date_from else min(bounds["min"] or MIN_DATE.isoformat(), end)
    return start, max(start, end)


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(STATIC_DIR / "index.html", headers={"Cache-Control": "no-cache"})


@app.get("/health")
def health(conn: ReadConn):
    products = conn.execute("SELECT COUNT(*) FROM products").fetchone()[0]
    if not products:
        raise HTTPException(503, "Справочник товаров пуст")
    return {"status": "ok"}


@app.get("/api/references")
def get_references(conn: ReadConn):
    return {**reports.references(conn), "bounds": reports.data_bounds(conn)}


@app.get("/api/dashboard")
def get_dashboard(conn: ReadConn, date_from: date | None = None, date_to: date | None = None):
    start, end = _period(conn, date_from, date_to)
    return reports.dashboard(conn, start, end)


@app.get("/api/sales")
def get_sales(
    conn: ReadConn,
    date_from: date | None = None,
    date_to: date | None = None,
    product_id: int | None = None,
    marketplace_id: int | None = None,
):
    start, end = _period(conn, date_from, date_to)
    return reports.sales_report(conn, start, end, product_id=product_id, marketplace_id=marketplace_id)


@app.get("/api/sales/{sale_id}")
def get_sale(conn: ReadConn, sale_id: int):
    detail = reports.sale_detail(conn, sale_id)
    if detail is None:
        raise HTTPException(404, "Продажа не найдена")
    return detail


@app.get("/api/stock")
def get_stock(conn: ReadConn, date_to: date | None = None):
    """Остатки на конец дня. До первого поступления остатки просто нулевые, это не ошибка."""
    end = date_to.isoformat() if date_to else (reports.data_bounds(conn)["max"] or MAX_DATE.isoformat())
    return reports.stock(conn, end)


@app.get("/api/export/{kind}.csv")
def export_csv(
    conn: ReadConn, kind: Literal["sales", "lots"], date_from: date | None = None, date_to: date | None = None
):
    """Выгрузка для Excel: продажи с расчётом прибыли за период или партии с остатком на конец периода."""
    start, end = _period(conn, date_from, date_to)
    body = reports.sales_csv(conn, start, end) if kind == "sales" else reports.lots_csv(conn, end)
    filename = f"expim_{kind}_{start}_{end}.csv"
    return Response(
        body.encode("utf-8"),
        media_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@app.get("/favicon.ico", include_in_schema=False)
def favicon():
    return FileResponse(STATIC_DIR / "favicon.svg", media_type="image/svg+xml")


@app.post("/api/purchases", status_code=201)
def post_purchase(conn: Conn, body: PurchaseIn):
    return services.add_purchase(conn, body.product_id, body.received_at.isoformat(), body.qty, body.amount_kopecks())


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
