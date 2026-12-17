-- =====================================================================
-- Дымовая проверка схемы на тестовых данных задания.
-- Запуск: scripts/check_schema.sh (поднимает postgres:16 в Docker).
-- FIFO-аллокации вставлены так, как их записал бы движок пересчёта.
-- Ожидаемые значения посчитаны вручную и совпали со слепым пересчётом Gemini.
-- =====================================================================
\set ON_ERROR_STOP on
SET app.actor = 'smoke-test';

INSERT INTO core.legal_entities (name) VALUES ('ООО Тест');                         -- id 1
INSERT INTO core.marketplaces VALUES (1, 'ozon', 'Ozon'), (2, 'wb', 'Wildberries');
INSERT INTO core.seller_accounts (legal_entity_id, marketplace_id, name, secret_ref)
VALUES (1, 1, 'Ozon основной', 'vault:ozon/main'), (1, 2, 'WB основной', 'vault:wb/main');   -- 1 ozon, 2 wb
INSERT INTO core.products (sku, name) VALUES ('A', 'Товар А'), ('B', 'Товар Б');   -- 1 A, 2 B

INSERT INTO inventory.purchases (legal_entity_id, received_at, created_by) VALUES
    (1, '2026-12-01 10:00+03', 'smoke'), (1, '2026-12-03 10:00+03', 'smoke'), (1, '2026-12-04 10:00+03', 'smoke');
INSERT INTO inventory.purchase_items (purchase_id, product_id, qty, amount) VALUES
    (1, 1, 1, 800), (2, 1, 3, 3000), (3, 2, 5, 3000);                               -- лоты 1, 2, 3

INSERT INTO inventory.sales (account_id, product_id, external_id, sold_at, qty, revenue, source, created_by) VALUES
    (1, 1, 'OZ-1', '2026-12-05 12:00+03', 2, 3000, 'api', 'smoke'),
    (2, 1, 'WB-1', '2026-12-06 12:00+03', 1, 1500, 'api', 'smoke'),
    (1, 2, 'OZ-2', '2026-12-07 12:00+03', 2, 2400, 'api', 'smoke');

INSERT INTO finance.operations (legal_entity_id, account_id, op_type, amount, occurred_at, sale_id, external_id, source, created_by) VALUES
    (1, 1, 'commission', -300, '2026-12-05 12:00+03', 1, 'oz-op-1', 'api', 'smoke'),
    (1, 1, 'logistics',  -100, '2026-12-05 12:00+03', 1, 'oz-op-2', 'api', 'smoke'),
    (1, 1, 'advertising',-150, '2026-12-05 12:00+03', 1, 'oz-op-3', 'api', 'smoke'),
    (1, 2, 'commission', -150, '2026-12-06 12:00+03', 2, 'wb-op-1', 'api', 'smoke'),
    (1, 2, 'logistics',   -50, '2026-12-06 12:00+03', 2, 'wb-op-2', 'api', 'smoke'),
    (1, 2, 'advertising',-100, '2026-12-06 12:00+03', 2, 'wb-op-3', 'api', 'smoke'),
    (1, 1, 'commission', -240, '2026-12-07 12:00+03', 3, 'oz-op-4', 'api', 'smoke'),
    (1, 1, 'logistics',  -120, '2026-12-07 12:00+03', 3, 'oz-op-5', 'api', 'smoke'),
    (1, 1, 'advertising', -80, '2026-12-07 12:00+03', 3, 'oz-op-6', 'api', 'smoke');

INSERT INTO inventory.calc_runs (legal_entity_id, product_id, from_date, reason, status)
VALUES (1, 1, '2026-12-01', 'smoke', 'ok'), (1, 2, '2026-12-01', 'smoke', 'ok');
INSERT INTO inventory.fifo_allocations (calc_run_id, product_id, movement_type, sale_id, purchase_item_id, occurred_at, qty, cost_amount) VALUES
    (1, 1, 'sale', 1, 1, '2026-12-05 12:00+03', 1,  800),
    (1, 1, 'sale', 1, 2, '2026-12-05 12:00+03', 1, 1000),
    (1, 1, 'sale', 2, 2, '2026-12-06 12:00+03', 1, 1000),
    (2, 2, 'sale', 3, 3, '2026-12-07 12:00+03', 2, 1200);

-- 1. P&L периода совпадает с эталоном: 6900 / 4000 / 1290 / 1610.
DO $$
DECLARE v record;
BEGIN
    SELECT SUM(amount) FILTER (WHERE line = 'revenue') AS revenue,
           SUM(amount) FILTER (WHERE line = 'cogs')    AS cogs,
           SUM(amount) FILTER (WHERE line NOT IN ('revenue', 'cogs')) AS expenses
    INTO v FROM reporting.period_pnl_events;
    ASSERT v.revenue = 6900,  format('revenue %s', v.revenue);
    ASSERT v.cogs = 4000,     format('cogs %s', v.cogs);
    ASSERT v.expenses = 1290, format('expenses %s', v.expenses);
    ASSERT v.revenue - v.cogs - v.expenses = 1610, 'profit';
    RAISE NOTICE 'OK period_pnl: revenue % cogs % expenses % profit %', v.revenue, v.cogs, v.expenses, v.revenue - v.cogs - v.expenses;
END $$;

-- 2. Юнит-экономика продаж: прибыль по строкам 650 / 200 / 760.
DO $$
BEGIN
    ASSERT (SELECT array_agg(profit ORDER BY sale_id) FROM reporting.sale_pnl) = ARRAY[650, 200, 760]::numeric[],
        'sale_pnl profit';
    RAISE NOTICE 'OK sale_pnl: 650 / 200 / 760';
END $$;

-- 3. Остатки: А 1 шт. на 1000, Б 3 шт. на 1800, итого 2800.
DO $$
BEGIN
    ASSERT (SELECT SUM(value_left) FROM reporting.stock_valuation) = 2800, 'stock value';
    ASSERT (SELECT SUM(qty_left) FROM reporting.stock_valuation) = 4, 'stock qty';
    RAISE NOTICE 'OK stock_valuation: 4 шт. на 2800';
END $$;

-- 4. Идемпотентность: повтор той же строки площадки отклоняется.
DO $$
BEGIN
    BEGIN
        INSERT INTO inventory.sales (account_id, product_id, external_id, sold_at, qty, revenue, source, created_by)
        VALUES (1, 1, 'OZ-1', '2026-12-05 12:00+03', 2, 3000, 'api', 'smoke');
        RAISE EXCEPTION 'дубль прошёл';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'OK идемпотентность: дубль OZ-1 отклонён';
    END;
END $$;

-- 5. Знак расхода проверяется: комиссия с плюсом не пройдёт.
DO $$
BEGIN
    BEGIN
        INSERT INTO finance.operations (legal_entity_id, account_id, op_type, amount, occurred_at, external_id, source, created_by)
        VALUES (1, 1, 'commission', 300, now(), 'bad-sign', 'api', 'smoke');
        RAISE EXCEPTION 'расход с плюсом прошёл';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'OK знак расхода проверяется';
    END;
END $$;

-- 6. Возвратов не больше, чем продано.
DO $$
BEGIN
    BEGIN
        INSERT INTO inventory.returns (sale_id, account_id, returned_at, qty, refund_amount, source, created_by)
        VALUES (2, 2, '2026-12-10 12:00+03', 2, 3000, 'manual', 'smoke');
        SET CONSTRAINTS ALL IMMEDIATE;
        RAISE EXCEPTION 'лишний возврат прошёл';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'OK возврат больше продажи отклонён';
    END;
END $$;

-- 7. Возврат в другом месяце уменьшает выручку своего месяца, а не месяца продажи.
INSERT INTO inventory.returns (sale_id, account_id, returned_at, qty, refund_amount, source, created_by)
VALUES (2, 2, '2027-01-10 12:00+03', 1, 1500, 'manual', 'smoke');
INSERT INTO inventory.calc_runs (legal_entity_id, product_id, from_date, reason, status)
VALUES (1, 1, '2027-01-10', 'return', 'ok');
INSERT INTO inventory.fifo_allocations (calc_run_id, product_id, movement_type, sale_id, return_id, purchase_item_id, occurred_at, qty, cost_amount)
VALUES ((SELECT max(id) FROM inventory.calc_runs), 1, 'return', 2,
        (SELECT max(id) FROM inventory.returns), 2, '2027-01-10 12:00+03', -1, -1000);
DO $$
BEGIN
    ASSERT (SELECT SUM(amount) FROM reporting.period_pnl_events
            WHERE line = 'revenue' AND occurred_at < '2027-01-01') = 6900, 'декабрь не изменился';
    ASSERT (SELECT SUM(amount) FROM reporting.period_pnl_events
            WHERE line = 'revenue' AND occurred_at >= '2027-01-01') = -1500, 'январь: минус возврат';
    ASSERT (SELECT SUM(value_left) FROM reporting.stock_valuation) = 3800, 'товар вернулся в остаток';
    RAISE NOTICE 'OK возврат в январе: декабрь 6900 без изменений, январь -1500, остаток 3800';
END $$;

-- 8. Закрытый период: правка декабря после закрытия отклоняется.
INSERT INTO platform.period_locks (legal_entity_id, period_month, locked_by) VALUES (1, '2026-12-01', 'smoke');
DO $$
BEGIN
    BEGIN
        UPDATE inventory.sales SET revenue = 2900 WHERE id = 1;
        RAISE EXCEPTION 'правка закрытого периода прошла';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'OK закрытый период защищён';
    END;
END $$;

-- 9. Нераспределённый расход кабинета (хранение) попадает в итог компании.
INSERT INTO finance.operations (legal_entity_id, account_id, op_type, amount, occurred_at, external_id, source, created_by)
VALUES (1, 1, 'storage', -90, '2027-01-15 00:00+03', 'oz-storage-1', 'api', 'smoke');
DO $$
BEGIN
    ASSERT (SELECT SUM(amount) FROM reporting.period_pnl_events
            WHERE line = 'storage' AND product_id IS NULL) = 90, 'хранение без товара в отчёте';
    RAISE NOTICE 'OK нераспределённое хранение 90 учтено в P&L';
END $$;

-- 10. Аудит записывает изменения с автором.
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM platform.audit_log WHERE actor = 'smoke-test') > 0, 'audit';
    RAISE NOTICE 'OK аудит: % записей', (SELECT count(*) FROM platform.audit_log);
END $$;

-- 11. Роль только на чтение видит витрины, но не сырые таблицы.
SET ROLE expim_reader;
SELECT count(*) AS reader_sees_reporting FROM reporting.sale_pnl;
DO $$
BEGIN
    BEGIN
        PERFORM 1 FROM core.seller_accounts;
        RAISE EXCEPTION 'reader видит секреты';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'OK reader не видит core.seller_accounts';
    END;
END $$;
RESET ROLE;
