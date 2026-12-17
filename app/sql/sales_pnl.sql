-- Продажи за период с юнит-экономикой каждой строки (детализация показателей).
SELECT sale_id, sold_at, marketplace_id, marketplace, product_id, product, qty,
       revenue, cost, commission, logistics, advertising, expenses, profit, source
FROM sale_pnl
WHERE sold_at BETWEEN :date_from AND :date_to
  AND (:product_id IS NULL OR product_id = :product_id)
  AND (:marketplace_id IS NULL OR marketplace_id = :marketplace_id)
ORDER BY sold_at, sale_id;
