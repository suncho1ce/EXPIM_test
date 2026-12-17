-- Из каких партий списана продажа.
SELECT a.purchase_id, pu.received_at, pu.qty AS lot_qty, pu.amount AS lot_amount, a.qty, a.cost
FROM fifo_allocations a
JOIN purchases pu ON pu.id = a.purchase_id
WHERE a.sale_id = :sale_id
ORDER BY pu.received_at, pu.id;
