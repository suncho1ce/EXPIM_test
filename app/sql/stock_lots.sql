-- Партии и их остаток на конец дня :date_to.
-- Остаток в деньгах = сумма партии минус себестоимость, уже списанная продажами до этой даты,
-- поэтому сходится до копейки с FIFO-списаниями.
SELECT
    pu.id            AS purchase_id,
    pu.product_id,
    p.name           AS product,
    pu.received_at,
    pu.qty,
    pu.amount,
    pu.source,
    COALESCE(w.qty, 0)              AS sold_qty,
    pu.qty - COALESCE(w.qty, 0)     AS remaining_qty,
    pu.amount - COALESCE(w.cost, 0) AS remaining_value
FROM purchases pu
JOIN products p ON p.id = pu.product_id
LEFT JOIN (
    SELECT a.purchase_id, SUM(a.qty) AS qty, SUM(a.cost) AS cost
    FROM fifo_allocations a
    JOIN sales s ON s.id = a.sale_id
    WHERE s.sold_at <= :date_to
    GROUP BY a.purchase_id
) w ON w.purchase_id = pu.id
WHERE pu.received_at <= :date_to
ORDER BY p.name, pu.received_at, pu.id;
