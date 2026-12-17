-- =====================================================================
-- EXPIM: целевая схема БД (PostgreSQL 16)
-- Задание 1. Товарный учёт + финансовая аналитика, FIFO, Ozon и WB.
--
-- Версия 2: переработана по итогам перекрёстного ревью (docs/reviews/02_*).
--
-- Схемы = модули:
--   core        справочники: юрлица, кабинеты, товары, карточки, склады
--   integration сырые данные внешних API и журнал загрузок
--   inventory   поступления, партии, продажи, возвраты, списания, FIFO
--   finance     денежные операции и распределение косвенных расходов
--   reporting   представления для дашбордов, API и ИИ-агентов
--   platform    события (outbox), пересчёты, закрытые периоды, аудит
--
-- Принципы:
--   * деньги numeric, суммы строк первичны (цена единицы выводится);
--   * время timestamptz, бизнес-дата отчётов в Europe/Moscow;
--   * учётные документы не удаляются (отмена статусом), FK без CASCADE;
--   * ключи идемпотентности включают кабинет продавца (account_id);
--   * P&L собирается из событий по их собственным датам.
-- Прототип (SQLite) реализует подмножество этой схемы с теми же именами.
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS integration;
CREATE SCHEMA IF NOT EXISTS inventory;
CREATE SCHEMA IF NOT EXISTS finance;
CREATE SCHEMA IF NOT EXISTS reporting;
CREATE SCHEMA IF NOT EXISTS platform;

-- =====================================================================
-- core: справочники
-- =====================================================================

-- Юрлицо (ИП/ООО). Партии и деньги разных юрлиц не смешиваются.
CREATE TABLE core.legal_entities (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL,
    inn         text UNIQUE
);

CREATE TABLE core.marketplaces (
    id          smallint PRIMARY KEY,
    code        text NOT NULL UNIQUE,              -- 'ozon', 'wb'
    name        text NOT NULL
);

-- Кабинет продавца на площадке. Бизнес-сущность (принадлежит юрлицу),
-- поэтому в core. Ключи API в секрет-хранилище, здесь только ссылка.
CREATE TABLE core.seller_accounts (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    marketplace_id  smallint NOT NULL REFERENCES core.marketplaces(id),
    name            text NOT NULL,
    secret_ref      text NOT NULL,                 -- 'vault:ozon/main'
    is_active       boolean NOT NULL DEFAULT true
);

-- Внутренний товар компании (уровень SKU/размера, по которому ведутся партии).
CREATE TABLE core.products (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku         text NOT NULL UNIQUE,              -- внутренний артикул
    name        text NOT NULL,
    is_active   boolean NOT NULL DEFAULT true,
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- Карточка товара в кабинете площадки (уровень варианта: у WB размер = chrt_id).
CREATE TABLE core.marketplace_listings (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id      bigint NOT NULL REFERENCES core.products(id),
    account_id      bigint NOT NULL REFERENCES core.seller_accounts(id),
    title           text,
    is_active       boolean NOT NULL DEFAULT true
);
CREATE INDEX ON core.marketplace_listings (product_id);

-- Все идентификаторы карточки на площадке. Одна карточка = много ID:
-- Ozon: product_id, offer_id, sku (отдельно FBO/FBS); WB: nmID, chrt_id, баркод.
CREATE TABLE core.listing_identifiers (
    listing_id      bigint NOT NULL REFERENCES core.marketplace_listings(id),
    account_id      bigint NOT NULL REFERENCES core.seller_accounts(id),
    id_type         text NOT NULL CHECK (id_type IN (
                        'ozon_product_id', 'ozon_offer_id', 'ozon_sku_fbo', 'ozon_sku_fbs',
                        'wb_nm_id', 'wb_chrt_id', 'barcode', 'vendor_code')),
    value           text NOT NULL,
    PRIMARY KEY (account_id, id_type, value)
);
CREATE INDEX ON core.listing_identifiers (listing_id);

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
    marketplace_id  smallint REFERENCES core.marketplaces(id),
    CHECK ((kind = 'fbo') = (marketplace_id IS NOT NULL) OR kind = 'fbs')
);

-- =====================================================================
-- integration: сырые данные и журнал синхронизаций
-- =====================================================================

-- Один запуск загрузки окна дат. Основа контроля полноты.
CREATE TABLE integration.sync_runs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id      bigint NOT NULL REFERENCES core.seller_accounts(id),
    stream          text NOT NULL,                 -- 'ozon.finance.transactions', 'wb.report.detail'
    period_from     timestamptz NOT NULL,
    period_to       timestamptz NOT NULL,
    started_at      timestamptz NOT NULL DEFAULT now(),
    finished_at     timestamptz,
    status          text NOT NULL CHECK (status IN ('running', 'ok', 'partial', 'failed')),
    cursor_state    jsonb,                         -- чекпоинт пагинации (last rrd_id и т.п.) для дозагрузки
    rows_fetched    int NOT NULL DEFAULT 0 CHECK (rows_fetched >= 0),
    rows_changed    int NOT NULL DEFAULT 0 CHECK (rows_changed >= 0),
    control_totals  jsonb,                         -- итоги площадки за окно для сверки (выручка, удержания)
    error           text,                          -- без заголовков авторизации: маскируются до записи
    CHECK (period_to >= period_from)
);
CREATE INDEX ON integration.sync_runs (account_id, stream, period_to DESC);

-- Сырые записи «как пришло». Повтор той же записи не дублируется (hash),
-- изменённая площадкой запись сохраняется новой ревизией.
CREATE TABLE integration.raw_records (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id          bigint NOT NULL REFERENCES core.seller_accounts(id),
    sync_run_id         bigint NOT NULL REFERENCES integration.sync_runs(id),
    stream              text NOT NULL,
    external_id         text NOT NULL,             -- posting_number+строка, srid, rrd_id, operation_id
    payload             jsonb NOT NULL,
    payload_hash        text NOT NULL,             -- sha256 нормализованного payload
    fetched_at          timestamptz NOT NULL DEFAULT now(),
    processing_status   text NOT NULL DEFAULT 'pending'
                        CHECK (processing_status IN ('pending', 'done', 'unmapped', 'error')),
    processed_at        timestamptz,
    processing_error    text,
    UNIQUE (account_id, stream, external_id, payload_hash)
);
CREATE INDEX ON integration.raw_records (account_id, stream, external_id, fetched_at DESC);
CREATE INDEX ON integration.raw_records (sync_run_id);
-- Очередь на обработку и «без сопоставления» (дашборд показывает unmapped,
-- после ручной привязки карточки записи переобрабатываются).
CREATE INDEX ON integration.raw_records (processing_status, fetched_at)
    WHERE processing_status IN ('pending', 'unmapped', 'error');

-- Снимки остатков на складах площадок (сверка учётного остатка с фактическим).
CREATE TABLE integration.marketplace_stock_snapshots (
    account_id      bigint NOT NULL REFERENCES core.seller_accounts(id),
    listing_id      bigint NOT NULL REFERENCES core.marketplace_listings(id),
    warehouse_id    bigint NOT NULL REFERENCES core.warehouses(id),
    taken_at        timestamptz NOT NULL,
    qty             int NOT NULL CHECK (qty >= 0),
    PRIMARY KEY (account_id, listing_id, warehouse_id, taken_at)
);

-- =====================================================================
-- platform: служебное (нужно раньше остальных из-за триггеров)
-- =====================================================================

-- Закрытый месяц: события с датой внутри него запрещено создавать и менять.
-- Поздняя правка площадки проводится корректировкой текущим периодом.
CREATE TABLE platform.period_locks (
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    period_month    date NOT NULL CHECK (period_month = date_trunc('month', period_month)::date),
    locked_at       timestamptz NOT NULL DEFAULT now(),
    locked_by       text NOT NULL,
    PRIMARY KEY (legal_entity_id, period_month)
);

CREATE FUNCTION platform.assert_period_open(p_legal_entity bigint, p_at timestamptz)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM platform.period_locks
        WHERE legal_entity_id = p_legal_entity
          AND period_month = date_trunc('month', p_at AT TIME ZONE 'Europe/Moscow')::date
    ) THEN
        RAISE EXCEPTION 'Период % закрыт: проведите изменение корректировкой текущего периода',
            to_char(p_at AT TIME ZONE 'Europe/Moscow', 'YYYY-MM') USING ERRCODE = 'check_violation';
    END IF;
END $$;

-- Аудит ручных и системных изменений учётных данных.
CREATE TABLE platform.audit_log (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name  text NOT NULL,
    row_id      bigint NOT NULL,
    action      text NOT NULL CHECK (action IN ('insert', 'update', 'delete')),
    old_row     jsonb,
    new_row     jsonb,
    actor       text NOT NULL DEFAULT COALESCE(current_setting('app.actor', true), current_user),
    at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON platform.audit_log (table_name, row_id);

CREATE FUNCTION platform.audit_row() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO platform.audit_log (table_name, row_id, action, old_row, new_row)
    VALUES (TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
            COALESCE(NEW.id, OLD.id), lower(TG_OP),
            CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
            CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END);
    RETURN COALESCE(NEW, OLD);
END $$;

-- =====================================================================
-- inventory: поступления, партии, продажи, возвраты, списания, FIFO
-- =====================================================================

CREATE TABLE inventory.purchases (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    supplier_id     bigint REFERENCES core.suppliers(id),
    warehouse_id    bigint REFERENCES core.warehouses(id),
    doc_number      text,
    received_at     timestamptz NOT NULL,          -- ключ сортировки FIFO (только здесь, без дублей)
    created_by      text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON inventory.purchases (received_at, id);

-- Строка поступления = партия (лот) для FIFO.
CREATE TABLE inventory.purchase_items (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    purchase_id     bigint NOT NULL REFERENCES inventory.purchases(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    qty             int NOT NULL CHECK (qty > 0),
    amount          numeric(14,2) NOT NULL CHECK (amount >= 0)   -- сумма строки; цена = amount / qty
);
CREATE INDEX ON inventory.purchase_items (purchase_id);
CREATE INDEX ON inventory.purchase_items (product_id);

-- Дополнительные затраты партии (полная себестоимость): фрахт, пошлина,
-- маркировка. Каждый вид отдельной строкой, модули не перезаписывают друг друга.
CREATE TABLE inventory.purchase_item_costs (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    purchase_item_id    bigint NOT NULL REFERENCES inventory.purchase_items(id),
    cost_type           text NOT NULL,             -- 'freight', 'customs', 'marking', ...
    amount              numeric(14,2) NOT NULL CHECK (amount >= 0),
    source_ref          text                       -- документ-основание
);
CREATE INDEX ON inventory.purchase_item_costs (purchase_item_id);

-- Строка продажи. Ozon: одно отправление может содержать несколько товаров,
-- поэтому ключ = отправление + строка. Невыкуп/отмена = status, не возврат.
CREATE TABLE inventory.sales (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id          bigint NOT NULL REFERENCES core.seller_accounts(id),
    listing_id          bigint REFERENCES core.marketplace_listings(id),
    product_id          bigint NOT NULL REFERENCES core.products(id),
    warehouse_id        bigint REFERENCES core.warehouses(id),
    external_id         text,                      -- posting_number / srid; NULL для ручного ввода
    external_line_id    text NOT NULL DEFAULT '',  -- строка внутри отправления
    sold_at             timestamptz NOT NULL,
    qty                 int NOT NULL CHECK (qty > 0),
    revenue             numeric(14,2) NOT NULL CHECK (revenue >= 0),  -- сумма строки покупателю
    status              text NOT NULL DEFAULT 'delivered'
                        CHECK (status IN ('delivered', 'cancelled')),
    is_final            boolean NOT NULL DEFAULT false, -- true после финансового отчёта площадки
    source              text NOT NULL CHECK (source IN ('api', 'manual', 'import')),
    revision            int NOT NULL DEFAULT 1,
    created_by          text NOT NULL,
    updated_at          timestamptz NOT NULL DEFAULT now(),
    CHECK (source <> 'api' OR external_id IS NOT NULL)
);
-- Идемпотентность загрузки: повтор той же строки не создаёт дубль.
CREATE UNIQUE INDEX sales_external_uq ON inventory.sales (account_id, external_id, external_line_id)
    WHERE external_id IS NOT NULL;
CREATE INDEX ON inventory.sales (product_id, sold_at, id);
CREATE INDEX ON inventory.sales (sold_at);

-- Возврат покупателя после выкупа. restock = товар годный и вернулся в остаток.
CREATE TABLE inventory.returns (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_id         bigint NOT NULL REFERENCES inventory.sales(id),
    account_id      bigint NOT NULL REFERENCES core.seller_accounts(id),
    external_id     text,
    returned_at     timestamptz NOT NULL,
    qty             int NOT NULL CHECK (qty > 0),
    refund_amount   numeric(14,2) NOT NULL CHECK (refund_amount >= 0),
    restock         boolean NOT NULL DEFAULT true,
    warehouse_id    bigint REFERENCES core.warehouses(id),
    source          text NOT NULL CHECK (source IN ('api', 'manual', 'import')),
    created_by      text NOT NULL,
    CHECK (source <> 'api' OR external_id IS NOT NULL)
);
CREATE UNIQUE INDEX returns_external_uq ON inventory.returns (account_id, external_id)
    WHERE external_id IS NOT NULL;
CREATE INDEX ON inventory.returns (sale_id);

-- Нельзя вернуть больше, чем продано.
CREATE FUNCTION inventory.check_return_qty() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT COALESCE(SUM(r.qty), 0) FROM inventory.returns r WHERE r.sale_id = NEW.sale_id)
       > (SELECT s.qty FROM inventory.sales s WHERE s.id = NEW.sale_id) THEN
        RAISE EXCEPTION 'Возвратов по продаже % больше, чем продано', NEW.sale_id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER returns_qty_guard AFTER INSERT OR UPDATE ON inventory.returns
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION inventory.check_return_qty();

-- Списания без продажи: брак, недостача при инвентаризации, пересорт.
CREATE TABLE inventory.writeoffs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    warehouse_id    bigint REFERENCES core.warehouses(id),
    occurred_at     timestamptz NOT NULL,
    qty             int NOT NULL CHECK (qty > 0),
    reason          text NOT NULL,
    created_by      text NOT NULL
);

-- Запуск пересчёта FIFO: какой товар, с какой даты, почему, чем кончился.
CREATE TABLE inventory.calc_runs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    from_date       timestamptz NOT NULL,
    reason          text NOT NULL,
    started_at      timestamptz NOT NULL DEFAULT now(),
    finished_at     timestamptz,
    status          text NOT NULL CHECK (status IN ('running', 'ok', 'failed'))
);

-- Движение себестоимости по FIFO. Производные данные: пересобираются пересчётом.
-- qty > 0 списание (продажа, списание), qty < 0 возврат годного товара в ту же партию.
-- purchase_item_id IS NULL = дефицит: продали раньше, чем внесли поступление.
-- Себестоимость такой строки неизвестна, дашборд показывает предупреждение.
CREATE TABLE inventory.fifo_allocations (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    calc_run_id         bigint NOT NULL REFERENCES inventory.calc_runs(id),
    product_id          bigint NOT NULL REFERENCES core.products(id),
    movement_type       text NOT NULL CHECK (movement_type IN ('sale', 'return', 'writeoff')),
    sale_id             bigint REFERENCES inventory.sales(id),
    return_id           bigint REFERENCES inventory.returns(id),
    writeoff_id         bigint REFERENCES inventory.writeoffs(id),
    purchase_item_id    bigint REFERENCES inventory.purchase_items(id),
    occurred_at         timestamptz NOT NULL,      -- дата события: по ней строится P&L периода
    qty                 int NOT NULL CHECK (qty <> 0),
    cost_amount         numeric(14,2),             -- NULL только для дефицита
    CHECK (num_nonnulls(sale_id, writeoff_id) = 1 OR movement_type = 'return'),
    CHECK (movement_type <> 'return' OR (return_id IS NOT NULL AND sale_id IS NOT NULL AND qty < 0)),
    CHECK (movement_type = 'return' OR qty > 0),
    CHECK ((purchase_item_id IS NULL) = (cost_amount IS NULL)),
    CHECK (purchase_item_id IS NOT NULL OR movement_type = 'sale')
);
CREATE INDEX ON inventory.fifo_allocations (sale_id);
CREATE INDEX ON inventory.fifo_allocations (return_id);
CREATE INDEX ON inventory.fifo_allocations (purchase_item_id);
CREATE INDEX ON inventory.fifo_allocations (product_id, occurred_at);
CREATE INDEX ON inventory.fifo_allocations (calc_run_id);

-- =====================================================================
-- finance: деньги
-- =====================================================================

-- Денежная операция площадки или компании. Знак проверяется по типу.
-- external_id = уникальный ID транзакции площадки (Ozon operation_id,
-- WB rrd_id), а не ID заказа: у одного заказа бывает несколько операций одного типа.
CREATE TABLE finance.operations (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    account_id      bigint REFERENCES core.seller_accounts(id),  -- NULL для расходов вне площадок
    op_type         text NOT NULL CHECK (op_type IN (
                        'commission', 'logistics', 'return_logistics', 'advertising', 'storage',
                        'acquiring', 'penalty', 'compensation', 'payout', 'other')),
    amount          numeric(14,2) NOT NULL,        -- < 0 расход, > 0 доход/компенсация
    occurred_at     timestamptz NOT NULL,
    sale_id         bigint REFERENCES inventory.sales(id),
    product_id      bigint REFERENCES core.products(id),
    external_id     text,
    source          text NOT NULL CHECK (source IN ('api', 'manual', 'import')),
    revision        int NOT NULL DEFAULT 1,
    created_by      text NOT NULL,
    CHECK (source <> 'api' OR (external_id IS NOT NULL AND account_id IS NOT NULL)),
    CHECK (CASE
        WHEN op_type IN ('commission', 'logistics', 'return_logistics', 'advertising',
                         'storage', 'acquiring', 'penalty') THEN amount <= 0
        WHEN op_type = 'compensation' THEN amount >= 0
        ELSE true END)
);
CREATE UNIQUE INDEX operations_external_uq ON finance.operations (account_id, external_id)
    WHERE external_id IS NOT NULL;
CREATE INDEX ON finance.operations (occurred_at);
CREATE INDEX ON finance.operations (sale_id);
CREATE INDEX ON finance.operations (product_id, occurred_at);
CREATE INDEX ON finance.operations (occurred_at) WHERE sale_id IS NULL AND product_id IS NULL;

-- Распределение косвенных расходов (реклама кабинета, хранение) по товарам.
-- Правило (по выручке, по объёму, по остатку) задаётся в rule.
CREATE TABLE finance.expense_allocations (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    operation_id    bigint NOT NULL REFERENCES finance.operations(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    amount          numeric(14,2) NOT NULL,
    rule            text NOT NULL,                 -- 'by_revenue', 'by_volume', 'manual'
    allocated_at    timestamptz NOT NULL DEFAULT now(),
    UNIQUE (operation_id, product_id)
);

-- =====================================================================
-- Закрытые периоды и аудит на учётных таблицах
-- =====================================================================

CREATE FUNCTION platform.guard_closed_period() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_entity bigint;
    v_old    timestamptz;
    v_new    timestamptz;
BEGIN
    IF TG_TABLE_NAME = 'sales' THEN
        SELECT legal_entity_id INTO v_entity FROM core.seller_accounts
        WHERE id = COALESCE(NEW.account_id, OLD.account_id);
        v_old := OLD.sold_at;       v_new := NEW.sold_at;
    ELSIF TG_TABLE_NAME = 'returns' THEN
        SELECT legal_entity_id INTO v_entity FROM core.seller_accounts
        WHERE id = COALESCE(NEW.account_id, OLD.account_id);
        v_old := OLD.returned_at;   v_new := NEW.returned_at;
    ELSIF TG_TABLE_NAME = 'purchases' THEN
        v_entity := COALESCE(NEW.legal_entity_id, OLD.legal_entity_id);
        v_old := OLD.received_at;   v_new := NEW.received_at;
    ELSE  -- operations, writeoffs
        v_entity := COALESCE(NEW.legal_entity_id, OLD.legal_entity_id);
        v_old := OLD.occurred_at;   v_new := NEW.occurred_at;
    END IF;
    IF TG_OP <> 'INSERT' THEN PERFORM platform.assert_period_open(v_entity, v_old); END IF;
    IF TG_OP <> 'DELETE' THEN PERFORM platform.assert_period_open(v_entity, v_new); END IF;
    RETURN COALESCE(NEW, OLD);
END $$;

CREATE TRIGGER sales_period_guard BEFORE INSERT OR UPDATE OR DELETE ON inventory.sales
    FOR EACH ROW EXECUTE FUNCTION platform.guard_closed_period();
CREATE TRIGGER returns_period_guard BEFORE INSERT OR UPDATE OR DELETE ON inventory.returns
    FOR EACH ROW EXECUTE FUNCTION platform.guard_closed_period();
CREATE TRIGGER purchases_period_guard BEFORE INSERT OR UPDATE OR DELETE ON inventory.purchases
    FOR EACH ROW EXECUTE FUNCTION platform.guard_closed_period();
CREATE TRIGGER writeoffs_period_guard BEFORE INSERT OR UPDATE OR DELETE ON inventory.writeoffs
    FOR EACH ROW EXECUTE FUNCTION platform.guard_closed_period();
CREATE TRIGGER operations_period_guard BEFORE INSERT OR UPDATE OR DELETE ON finance.operations
    FOR EACH ROW EXECUTE FUNCTION platform.guard_closed_period();

CREATE TRIGGER sales_audit AFTER INSERT OR UPDATE OR DELETE ON inventory.sales
    FOR EACH ROW EXECUTE FUNCTION platform.audit_row();
CREATE TRIGGER purchases_audit AFTER INSERT OR UPDATE OR DELETE ON inventory.purchases
    FOR EACH ROW EXECUTE FUNCTION platform.audit_row();
CREATE TRIGGER purchase_items_audit AFTER INSERT OR UPDATE OR DELETE ON inventory.purchase_items
    FOR EACH ROW EXECUTE FUNCTION platform.audit_row();
CREATE TRIGGER operations_audit AFTER INSERT OR UPDATE OR DELETE ON finance.operations
    FOR EACH ROW EXECUTE FUNCTION platform.audit_row();

-- =====================================================================
-- platform: события и очередь пересчётов
-- =====================================================================

-- Transactional outbox: событие пишется в той же транзакции, что и данные.
-- Каждый подписчик хранит свою позицию, доставка с повторами.
CREATE TABLE platform.outbox (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type      text NOT NULL,                 -- 'PurchaseReceived', 'SaleRecorded', 'DataRevised'
    aggregate       text NOT NULL,
    aggregate_id    bigint NOT NULL,
    payload         jsonb NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE platform.outbox_consumers (
    consumer        text PRIMARY KEY,              -- 'fifo-recalc', 'n8n-webhook', 'ai-digest'
    last_event_id   bigint NOT NULL DEFAULT 0,
    attempts        int NOT NULL DEFAULT 0,
    next_retry_at   timestamptz,
    last_error      text
);

-- Запрос на пересчёт FIFO. При изменении даты события from_date = LEAST(старая, новая).
-- Воркер берёт товар под pg_advisory_xact_lock(product_id): пересчёты одного товара
-- не идут параллельно; запросы по одному товару схлопываются в самую раннюю дату.
CREATE TABLE platform.recalc_requests (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id bigint NOT NULL REFERENCES core.legal_entities(id),
    product_id      bigint NOT NULL REFERENCES core.products(id),
    from_date       timestamptz NOT NULL,
    reason          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    processed_at    timestamptz,
    calc_run_id     bigint REFERENCES inventory.calc_runs(id)
);
CREATE INDEX ON platform.recalc_requests (product_id, from_date) WHERE processed_at IS NULL;

-- =====================================================================
-- reporting: витрины. Внешние потребители (API, дашборды, ИИ) читают только отсюда.
-- =====================================================================

-- Юнит-экономика продажи (когортный взгляд): всё, что относится к продаже,
-- включая поздние возвраты и удержания, на одной строке.
CREATE VIEW reporting.sale_pnl AS
SELECT
    s.id                                            AS sale_id,
    s.sold_at,
    m.code                                          AS marketplace,
    p.sku,
    p.name                                          AS product_name,
    s.qty - COALESCE(r.qty, 0)                      AS qty,
    s.revenue - COALESCE(r.refunds, 0)              AS revenue,
    COALESCE(a.cogs, 0)                             AS cogs,
    COALESCE(a.shortage_qty, 0)                     AS shortage_qty,
    COALESCE(f.commission, 0)                       AS commission,
    COALESCE(f.logistics, 0)                        AS logistics,
    COALESCE(f.advertising, 0)                      AS advertising,
    COALESCE(f.other, 0)                            AS other_expenses,
    s.revenue - COALESCE(r.refunds, 0) - COALESCE(a.cogs, 0)
        - COALESCE(f.commission, 0) - COALESCE(f.logistics, 0)
        - COALESCE(f.advertising, 0) - COALESCE(f.other, 0)     AS profit
FROM inventory.sales s
JOIN core.seller_accounts acc ON acc.id = s.account_id
JOIN core.marketplaces m      ON m.id = acc.marketplace_id
JOIN core.products p          ON p.id = s.product_id
LEFT JOIN (
    SELECT sale_id, SUM(qty) AS qty, SUM(refund_amount) AS refunds
    FROM inventory.returns GROUP BY sale_id
) r ON r.sale_id = s.id
LEFT JOIN (
    SELECT sale_id,
           SUM(cost_amount)                                        AS cogs,
           SUM(qty) FILTER (WHERE purchase_item_id IS NULL)        AS shortage_qty
    FROM inventory.fifo_allocations GROUP BY sale_id
) a ON a.sale_id = s.id
LEFT JOIN (
    SELECT sale_id,
           -SUM(amount) FILTER (WHERE op_type = 'commission')                          AS commission,
           -SUM(amount) FILTER (WHERE op_type IN ('logistics', 'return_logistics'))     AS logistics,
           -SUM(amount) FILTER (WHERE op_type = 'advertising')                         AS advertising,
           -SUM(amount) FILTER (WHERE op_type NOT IN
                ('commission', 'logistics', 'return_logistics', 'advertising', 'payout')) AS other
    FROM finance.operations WHERE sale_id IS NOT NULL GROUP BY sale_id
) f ON f.sale_id = s.id
WHERE s.status = 'delivered';

-- P&L периода (взгляд собственника и бухгалтерии): каждое событие в своей дате.
-- Возврат в феврале уменьшает выручку февраля, а не января. Учитываются и
-- расходы без привязки к продаже: распределённые по товарам и нераспределённые.
CREATE VIEW reporting.period_pnl_events AS
-- выручка
SELECT acc.legal_entity_id, acc.marketplace_id, s.product_id, s.sold_at AS occurred_at,
       'revenue'::text AS line, s.revenue AS amount
FROM inventory.sales s JOIN core.seller_accounts acc ON acc.id = s.account_id
WHERE s.status = 'delivered'
UNION ALL
-- возвраты: минус выручка в дату возврата
SELECT acc.legal_entity_id, acc.marketplace_id, s.product_id, r.returned_at,
       'revenue', -r.refund_amount
FROM inventory.returns r
JOIN inventory.sales s ON s.id = r.sale_id
JOIN core.seller_accounts acc ON acc.id = r.account_id
UNION ALL
-- себестоимость: списания и возвраты в партии, каждое в своей дате
SELECT pu.legal_entity_id, acc.marketplace_id, fa.product_id, fa.occurred_at,
       CASE WHEN fa.movement_type = 'writeoff' THEN 'writeoff' ELSE 'cogs' END, fa.cost_amount
FROM inventory.fifo_allocations fa
JOIN inventory.purchase_items pi ON pi.id = fa.purchase_item_id
JOIN inventory.purchases pu      ON pu.id = pi.purchase_id
LEFT JOIN inventory.sales s      ON s.id = fa.sale_id
LEFT JOIN core.seller_accounts acc ON acc.id = s.account_id
UNION ALL
-- операции с товаром (напрямую или через продажу)
SELECT o.legal_entity_id, acc.marketplace_id, COALESCE(o.product_id, s.product_id), o.occurred_at,
       o.op_type, -o.amount
FROM finance.operations o
LEFT JOIN inventory.sales s         ON s.id = o.sale_id
LEFT JOIN core.seller_accounts acc  ON acc.id = o.account_id
WHERE o.op_type <> 'payout'
  AND (o.product_id IS NOT NULL OR o.sale_id IS NOT NULL)
UNION ALL
-- косвенные расходы, распределённые по товарам
SELECT o.legal_entity_id, acc.marketplace_id, ea.product_id, o.occurred_at,
       o.op_type, -ea.amount
FROM finance.expense_allocations ea
JOIN finance.operations o          ON o.id = ea.operation_id
LEFT JOIN core.seller_accounts acc ON acc.id = o.account_id
UNION ALL
-- косвенные расходы, ещё не распределённые: попадают в итог компании без товара
SELECT o.legal_entity_id, acc.marketplace_id, NULL::bigint, o.occurred_at,
       o.op_type, -o.amount
FROM finance.operations o
LEFT JOIN core.seller_accounts acc ON acc.id = o.account_id
WHERE o.op_type <> 'payout'
  AND o.product_id IS NULL AND o.sale_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM finance.expense_allocations ea WHERE ea.operation_id = o.id);

-- Стоимость остатков по партиям (сколько денег лежит в товаре).
CREATE VIEW reporting.stock_valuation AS
SELECT
    pu.legal_entity_id,
    pi.product_id,
    p.sku,
    pi.id                                                   AS purchase_item_id,
    pu.received_at,
    pi.qty - COALESCE(SUM(fa.qty), 0)                       AS qty_left,
    ROUND((pi.amount + COALESCE(c.extra, 0)) / pi.qty
          * (pi.qty - COALESCE(SUM(fa.qty), 0)), 2)        AS value_left
FROM inventory.purchase_items pi
JOIN inventory.purchases pu ON pu.id = pi.purchase_id
JOIN core.products p        ON p.id = pi.product_id
LEFT JOIN inventory.fifo_allocations fa ON fa.purchase_item_id = pi.id
LEFT JOIN (SELECT purchase_item_id, SUM(amount) AS extra
           FROM inventory.purchase_item_costs GROUP BY purchase_item_id) c
       ON c.purchase_item_id = pi.id
GROUP BY pu.legal_entity_id, pi.product_id, p.sku, pi.id, pu.received_at, c.extra
HAVING pi.qty - COALESCE(SUM(fa.qty), 0) > 0;

-- На больших объёмах вместо представлений используются инкрементальные
-- rollup-таблицы по дням (обновляются только затронутые day/product после
-- загрузки или пересчёта) и партиционирование по месяцам. См. ответы к заданию 3.

-- =====================================================================
-- Доступ. ИИ-агенты и внешние потребители видят только reporting.
-- =====================================================================

DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'expim_reader') THEN
        CREATE ROLE expim_reader NOLOGIN;
    END IF;
END $$;
GRANT USAGE ON SCHEMA reporting TO expim_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA reporting TO expim_reader;
-- Представления выполняются с правами владельца, поэтому reader не получает
-- доступа к сырым таблицам, секретам (secret_ref) и ИНН поставщиков.
