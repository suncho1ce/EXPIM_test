-- P&L за период в разрезе товар × площадка.
-- Основной отчётный запрос: из него же сворачиваются итоги по товарам, площадкам и KPI.
-- Себестоимость по FIFO берётся из fifo_allocations (через представление sale_pnl),
-- расходы площадки из operations. Период фильтруется по дате продажи.
SELECT
    product_id,
    product,
    marketplace_id,
    marketplace,
    COUNT(*)          AS sales_count,
    SUM(qty)          AS qty,
    SUM(revenue)      AS revenue,
    SUM(cost)         AS cost,
    SUM(commission)   AS commission,
    SUM(logistics)    AS logistics,
    SUM(advertising)  AS advertising,
    SUM(expenses)     AS expenses,
    SUM(profit)       AS profit
FROM sale_pnl
WHERE sold_at BETWEEN :date_from AND :date_to
GROUP BY product_id, product, marketplace_id, marketplace
ORDER BY product, marketplace;
