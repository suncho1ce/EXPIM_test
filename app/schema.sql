-- Схема прототипа (SQLite). Подмножество целевой схемы PostgreSQL (db/schema_postgres.sql)
-- с теми же сущностями. Деньги в копейках (INTEGER): точного десятичного типа в SQLite нет.

PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS products (
    id   INTEGER PRIMARY KEY,
    sku  TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS marketplaces (
    id   INTEGER PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,          -- ozon, wb
    name TEXT NOT NULL
);

-- Поступление = партия (лот) FIFO. Сумма строки первична, цена единицы выводится.
CREATE TABLE IF NOT EXISTS purchases (
    id          INTEGER PRIMARY KEY,
    product_id  INTEGER NOT NULL REFERENCES products(id),
    received_at TEXT    NOT NULL CHECK (date(received_at) = received_at),
    qty         INTEGER NOT NULL CHECK (qty > 0),
    amount      INTEGER NOT NULL CHECK (amount > 0),
    source      TEXT    NOT NULL DEFAULT 'manual' CHECK (source IN ('seed', 'manual')),
    created_at  TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS purchases_fifo_idx ON purchases (product_id, received_at, id);

-- Продажа: выручка = сумма строки.
CREATE TABLE IF NOT EXISTS sales (
    id             INTEGER PRIMARY KEY,
    sold_at        TEXT    NOT NULL CHECK (date(sold_at) = sold_at),
    marketplace_id INTEGER NOT NULL REFERENCES marketplaces(id),
    product_id     INTEGER NOT NULL REFERENCES products(id),
    qty            INTEGER NOT NULL CHECK (qty > 0),
    revenue        INTEGER NOT NULL CHECK (revenue >= 0),
    source         TEXT    NOT NULL DEFAULT 'manual' CHECK (source IN ('seed', 'manual')),
    created_at     TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS sales_fifo_idx ON sales (product_id, sold_at, id);
CREATE INDEX IF NOT EXISTS sales_date_idx ON sales (sold_at);

-- Финансовые операции площадки по продаже. Знак как в отчётах площадок: расход отрицательный.
CREATE TABLE IF NOT EXISTS operations (
    id      INTEGER PRIMARY KEY,
    sale_id INTEGER NOT NULL REFERENCES sales(id) ON DELETE CASCADE,
    op_type TEXT    NOT NULL CHECK (op_type IN ('commission', 'logistics', 'advertising')),
    amount  INTEGER NOT NULL CHECK (amount < 0),
    UNIQUE (sale_id, op_type)
);

-- Производные данные: какая продажа из какой партии списана. Пересобираются пересчётом FIFO.
CREATE TABLE IF NOT EXISTS fifo_allocations (
    id          INTEGER PRIMARY KEY,
    sale_id     INTEGER NOT NULL REFERENCES sales(id) ON DELETE CASCADE,
    purchase_id INTEGER NOT NULL REFERENCES purchases(id),
    qty         INTEGER NOT NULL CHECK (qty > 0),
    cost        INTEGER NOT NULL CHECK (cost >= 0)
);
CREATE INDEX IF NOT EXISTS fifo_allocations_sale_idx ON fifo_allocations (sale_id);
CREATE INDEX IF NOT EXISTS fifo_allocations_purchase_idx ON fifo_allocations (purchase_id);

-- Юнит-экономика продажи: основа всех отчётов. Расходы здесь положительными числами.
DROP VIEW IF EXISTS sale_pnl;
CREATE VIEW sale_pnl AS
SELECT
    s.id                                   AS sale_id,
    s.sold_at,
    s.marketplace_id,
    m.name                                 AS marketplace,
    s.product_id,
    p.name                                 AS product,
    s.qty,
    s.revenue,
    COALESCE(a.cost, 0)                    AS cost,
    COALESCE(o.commission, 0)              AS commission,
    COALESCE(o.logistics, 0)               AS logistics,
    COALESCE(o.advertising, 0)             AS advertising,
    COALESCE(o.expenses, 0)                AS expenses,
    s.revenue - COALESCE(a.cost, 0) - COALESCE(o.expenses, 0) AS profit,
    s.source
FROM sales s
JOIN products p     ON p.id = s.product_id
JOIN marketplaces m ON m.id = s.marketplace_id
LEFT JOIN (
    SELECT sale_id, SUM(cost) AS cost
    FROM fifo_allocations
    GROUP BY sale_id
) a ON a.sale_id = s.id
LEFT JOIN (
    SELECT sale_id,
           -SUM(CASE WHEN op_type = 'commission'  THEN amount ELSE 0 END) AS commission,
           -SUM(CASE WHEN op_type = 'logistics'   THEN amount ELSE 0 END) AS logistics,
           -SUM(CASE WHEN op_type = 'advertising' THEN amount ELSE 0 END) AS advertising,
           -SUM(amount)                                                   AS expenses
    FROM operations
    GROUP BY sale_id
) o ON o.sale_id = s.id;
