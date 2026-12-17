-- =====================================================================
-- EXPIM: целевая схема БД (PostgreSQL 16)
-- Задание 1. Товарный учёт + финансовая аналитика, FIFO, Ozon и WB.
--
-- Схемы разделяют зоны ответственности модулей:
--   core        справочники (товары, площадки, склады, контрагенты)
--   integration всё, что пришло из внешних API, в сыром виде + журнал загрузок
--   inventory   поступления, партии, продажи, возвраты, FIFO-списания
--   finance     финансовые операции (расходы, удержания, выплаты)
--   reporting   представления и витрины для дашбордов
--   platform    события (outbox), очередь пересчётов, закрытие периодов
--
-- Деньги: numeric(14,2), точная десятичная арифметика, без float.
-- Время: timestamptz; «бизнес-дата» для отчётов считается в Europe/Moscow.
-- Прототип (SQLite) реализует подмножество этой схемы с теми же именами.
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS integration;
CREATE SCHEMA IF NOT EXISTS inventory;
CREATE SCHEMA IF NOT EXISTS finance;
CREATE SCHEMA IF NOT EXISTS reporting;
CREATE SCHEMA IF NOT EXISTS platform;

-- ---------------------------------------------------------------------
-- core: справочники
-- ---------------------------------------------------------------------

CREATE TABLE core.marketplaces (
    id          smallint PRIMARY KEY,
    code        text NOT NULL UNIQUE,              -- 'ozon', 'wb'
    name        text NOT NULL
);

-- Внутренний товар компании: одна сущность независимо от площадок.
CREATE TABLE core.products (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku         text NOT NULL UNIQUE,              -- внутренний артикул
    name        text NOT NULL,
    is_active   boolean NOT NULL DEFAULT true,
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- Карточка товара на площадке. Решает «разные ID на разных маркетплейсах»:
-- Ozon: offer_id / sku / product_id; WB: nmID / артикул продавца / баркод.
CREATE TABLE core.marketplace_listings (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id      bigint NOT NULL REFERENCES core.products(id),
    marketplace_id  smallint NOT NULL REFERENCES core.marketplaces(id),
    account_id      bigint,                        -- кабинет продавца (FK ниже)
    external_id     text NOT NULL,                 -- основной ID на площадке (Ozon sku, WB nmID)
    external_offer  text,                          -- артикул продавца на площадке
    barcode         text,
    is_active       boolean NOT NULL DEFAULT true,
    UNIQUE (marketplace_id, external_id)
);
CREATE INDEX ON core.marketplace_listings (product_id);

CREATE TABLE core.suppliers (
    id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name    text NOT NULL,
    inn     text
);

CREATE TABLE core.warehouses (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code            text NOT NULL UNIQUE,
    name            text NOT NULL,
    kind            text NOT NULL CHECK (kind IN ('own', 'fbo', 'fbs', 'transit')),
    marketplace_id  smallint REFERENCES core.marketplaces(id)
);

-- ---------------------------------------------------------------------
-- integration: сырые данные и журнал синхронизаций
-- ---------------------------------------------------------------------

-- Кабинет продавца на площадке. Ключи API хранятся в секрет-хранилище,
-- в БД только ссылка на них.
CREATE TABLE integration.accounts (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_id  smallint NOT NULL REFERENCES core.marketplaces(id),
    name            text NOT NULL,
    secret_ref      text NOT NULL,                 -- например 'vault:ozon/main'
    is_active       boolean NOT NULL DEFAULT true
);
ALTER TABLE core.marketplace_listings
    ADD FOREIGN KEY (account_id) REFERENCES integration.accounts(id);

-- Один запуск загрузки: какой эндпоинт, за какой период, чем закончился.
-- Основа контроля полноты: видно пропущенные окна и ошибки.
CREATE TABLE integration.sync_runs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id      bigint NOT NULL REFERENCES integration.accounts(id),
    stream          text NOT NULL,                 -- 'ozon.finance.transactions', 'wb.report.detail'
    period_from     timestamptz NOT NULL,
    period_to       timestamptz NOT NULL,
    started_at      timestamptz NOT NULL DEFAULT now(),
    finished_at     timestamptz,
    status          text NOT NULL CHECK (status IN ('running', 'ok', 'partial', 'failed')),
    rows_fetched    int NOT NULL DEFAULT 0,
    rows_changed    int NOT NULL DEFAULT 0,
    error           text
);
CREATE INDEX ON integration.sync_runs (account_id, stream, period_to DESC);

-- Сырые записи «как пришло». Повторно полученная та же запись не дублируется
-- (одинаковый hash), изменённая задним числом сохраняется новой ревизией.
CREATE TABLE integration.raw_records (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sync_run_id     bigint NOT NULL REFERENCES integration.sync_runs(id),
    stream          text NOT NULL,
    external_id     text NOT NULL,                 -- ID операции на площадке (posting_number, srid, operation_id)
    payload         jsonb NOT NULL,
    payload_hash    text NOT NULL,                 -- sha256 нормализованного payload
    fetched_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (stream, external_id, payload_hash)
);
CREATE INDEX ON integration.raw_records (stream, external_id, fetched_at DESC);

-- ---------------------------------------------------------------------
-- inventory: поступления, партии, продажи, возвраты, FIFO
-- ---------------------------------------------------------------------

-- Документ поступления (приход от поставщика).
CREATE TABLE inventory.purchases (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    supplier_id     bigint REFERENCES core.suppliers(id),
    doc_number      text,
    received_at     timestamptz NOT NULL,
    warehouse_id    bigint REFERENCES core.warehouses(id),
    created_at      timestamptz NOT NULL DEFAULT now()
);

-- Строка поступления = партия (лот) для FIFO.
-- Один товар может приходить много раз по разной цене: каждая строка отдельная партия.
CREATE TABLE inventory.purchase_items (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    purchase_id     bigint NOT NULL REFERENCES inventory.purchases(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    qty             int NOT NULL CHECK (qty > 0),
    unit_cost       numeric(14,2) NOT NULL CHECK (unit_cost >= 0),   -- цена закупки
    extra_cost      numeric(14,2) NOT NULL DEFAULT 0,                -- доставка, таможня и пр., распределённые на партию
    received_at     timestamptz NOT NULL                             -- дублирует документ: ключ сортировки FIFO
);
CREATE INDEX ON inventory.purchase_items (product_id, received_at, id);

-- Продажа (строка реализации на площадке).
CREATE TABLE inventory.sales (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_id  smallint NOT NULL REFERENCES core.marketplaces(id),
    account_id      bigint REFERENCES integration.accounts(id),
    listing_id      bigint REFERENCES core.marketplace_listings(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    external_id     text,                          -- NULL для ручного ввода
    sold_at         timestamptz NOT NULL,
    qty             int NOT NULL CHECK (qty > 0),
    unit_price      numeric(14,2) NOT NULL,        -- цена продажи покупателю
    revenue         numeric(14,2) GENERATED ALWAYS AS (qty * unit_price) STORED,
    source          text NOT NULL DEFAULT 'api' CHECK (source IN ('api', 'manual', 'import')),
    revision        int NOT NULL DEFAULT 1,        -- растёт, когда площадка меняет запись задним числом
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (marketplace_id, external_id)           -- идемпотентность: повтор не создаёт дубль
);
CREATE INDEX ON inventory.sales (product_id, sold_at, id);
CREATE INDEX ON inventory.sales (sold_at);

-- Возврат покупателя. restock = товар вернулся годным и снова в остатке.
CREATE TABLE inventory.returns (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_id         bigint NOT NULL REFERENCES inventory.sales(id),
    external_id     text,
    returned_at     timestamptz NOT NULL,
    qty             int NOT NULL CHECK (qty > 0),
    refund_amount   numeric(14,2) NOT NULL,
    restock         boolean NOT NULL DEFAULT true
);
CREATE INDEX ON inventory.returns (sale_id);

-- Результат FIFO: какая партия и в каком количестве списана на продажу.
-- Производные данные: не редактируются руками, пересобираются пересчётом.
-- Отрицательный qty = возврат в ту же партию по исходной себестоимости.
CREATE TABLE inventory.fifo_allocations (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_id             bigint NOT NULL REFERENCES inventory.sales(id) ON DELETE CASCADE,
    return_id           bigint REFERENCES inventory.returns(id) ON DELETE CASCADE,
    purchase_item_id    bigint NOT NULL REFERENCES inventory.purchase_items(id),
    qty                 int NOT NULL CHECK (qty <> 0),
    unit_cost           numeric(14,2) NOT NULL,    -- unit_cost + extra_cost/qty партии на момент расчёта
    cost_amount         numeric(14,2) GENERATED ALWAYS AS (qty * unit_cost) STORED,
    calc_run_id         bigint NOT NULL            -- какой пересчёт создал строку (аудит)
);
CREATE INDEX ON inventory.fifo_allocations (sale_id);
CREATE INDEX ON inventory.fifo_allocations (purchase_item_id);

-- ---------------------------------------------------------------------
-- finance: деньги
-- ---------------------------------------------------------------------

-- Любая денежная операция площадки или компании. Расход со знаком минус.
-- Привязка к продаже/товару необязательна: реклама или хранение часто
-- приходят общей суммой и распределяются отдельным правилом.
CREATE TABLE finance.operations (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_id  smallint REFERENCES core.marketplaces(id),
    account_id      bigint REFERENCES integration.accounts(id),
    op_type         text NOT NULL CHECK (op_type IN (
                        'commission', 'logistics', 'advertising', 'storage', 'acquiring',
                        'penalty', 'compensation', 'payout', 'other')),
    amount          numeric(14,2) NOT NULL,        -- < 0 расход, > 0 доход/компенсация
    occurred_at     timestamptz NOT NULL,
    sale_id         bigint REFERENCES inventory.sales(id),
    product_id      bigint REFERENCES core.products(id),
    external_id     text,
    source          text NOT NULL DEFAULT 'api',
    revision        int NOT NULL DEFAULT 1,
    UNIQUE (marketplace_id, external_id, op_type)
);
CREATE INDEX ON finance.operations (occurred_at);
CREATE INDEX ON finance.operations (sale_id);
CREATE INDEX ON finance.operations (product_id, occurred_at);

-- ---------------------------------------------------------------------
-- platform: события, пересчёты, закрытые периоды
-- ---------------------------------------------------------------------

-- Transactional outbox: событие пишется в той же транзакции, что и данные,
-- и доставляется подписчикам (другим модулям, n8n, ИИ-агентам) асинхронно.
CREATE TABLE platform.outbox (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type      text NOT NULL,                 -- 'PurchaseReceived', 'SaleRecorded', 'DataRevised'
    aggregate       text NOT NULL,
    aggregate_id    bigint NOT NULL,
    payload         jsonb NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    published_at    timestamptz
);
CREATE INDEX ON platform.outbox (published_at) WHERE published_at IS NULL;

-- Запрос на пересчёт FIFO: товар и дата, с которой история изменилась.
-- Несколько запросов по одному товару схлопываются в самую раннюю дату.
CREATE TABLE platform.recalc_requests (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id      bigint NOT NULL REFERENCES core.products(id),
    from_date       timestamptz NOT NULL,
    reason          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    processed_at    timestamptz
);

-- Закрытый период: правки задним числом в нём не меняют сданную отчётность,
-- а попадают корректировкой в текущий период.
CREATE TABLE platform.period_locks (
    period_month    date PRIMARY KEY,              -- первое число месяца
    locked_at       timestamptz NOT NULL DEFAULT now(),
    locked_by       text NOT NULL
);

-- ---------------------------------------------------------------------
-- reporting: P&L по каждой продаже, из него собираются все срезы
-- ---------------------------------------------------------------------

CREATE VIEW reporting.sale_pnl AS
SELECT
    s.id                                    AS sale_id,
    s.sold_at,
    m.code                                  AS marketplace,
    p.sku,
    p.name                                  AS product_name,
    s.qty - COALESCE(r.qty, 0)              AS qty,
    s.revenue - COALESCE(r.refunds, 0)      AS revenue,      -- выручка за вычетом возвратов
    COALESCE(a.cogs, 0)                     AS cogs,         -- возвраты уже вычтены отрицательными аллокациями
    COALESCE(f.commission, 0)               AS commission,
    COALESCE(f.logistics, 0)                AS logistics,
    COALESCE(f.advertising, 0)              AS advertising,
    COALESCE(f.other, 0)                    AS other_expenses,
    s.revenue - COALESCE(r.refunds, 0) - COALESCE(a.cogs, 0)
        - COALESCE(f.commission, 0) - COALESCE(f.logistics, 0)
        - COALESCE(f.advertising, 0) - COALESCE(f.other, 0) AS profit
FROM inventory.sales s
JOIN core.marketplaces m ON m.id = s.marketplace_id
JOIN core.products p     ON p.id = s.product_id
LEFT JOIN (
    SELECT sale_id, SUM(qty) AS qty, SUM(refund_amount) AS refunds
    FROM inventory.returns
    GROUP BY sale_id
) r ON r.sale_id = s.id
LEFT JOIN (
    SELECT sale_id, SUM(cost_amount) AS cogs
    FROM inventory.fifo_allocations
    GROUP BY sale_id
) a ON a.sale_id = s.id
LEFT JOIN (
    SELECT sale_id,
           -SUM(amount) FILTER (WHERE op_type = 'commission')  AS commission,
           -SUM(amount) FILTER (WHERE op_type = 'logistics')   AS logistics,
           -SUM(amount) FILTER (WHERE op_type = 'advertising') AS advertising,
           -SUM(amount) FILTER (WHERE op_type NOT IN ('commission', 'logistics', 'advertising', 'payout')) AS other
    FROM finance.operations
    WHERE sale_id IS NOT NULL
    GROUP BY sale_id
) f ON f.sale_id = s.id;

-- Дневная витрина для быстрых дашбордов на больших объёмах.
-- Обновляется после загрузок и пересчётов: REFRESH MATERIALIZED VIEW CONCURRENTLY.
CREATE MATERIALIZED VIEW reporting.daily_pnl AS
SELECT
    (sold_at AT TIME ZONE 'Europe/Moscow')::date AS day,
    marketplace,
    sku,
    SUM(qty)            AS qty,
    SUM(revenue)        AS revenue,
    SUM(cogs)           AS cogs,
    SUM(commission)     AS commission,
    SUM(logistics)      AS logistics,
    SUM(advertising)    AS advertising,
    SUM(other_expenses) AS other_expenses,
    SUM(profit)         AS profit
FROM reporting.sale_pnl
GROUP BY 1, 2, 3;
CREATE UNIQUE INDEX ON reporting.daily_pnl (day, marketplace, sku);
