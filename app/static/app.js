"use strict";

// ---------- Утилиты ----------

const $ = (sel, root = document) => root.querySelector(sel);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

const moneyFmt = new Intl.NumberFormat("ru-RU", { minimumFractionDigits: 0, maximumFractionDigits: 2 });
function rub(kop) {
  const v = moneyFmt.format(Math.abs(kop) / 100) + " ₽";
  return kop < 0 ? "−" + v : v;
}
const pct = (m) => (m === null || m === undefined ? "—" : moneyFmt.format(m) + "%");
const dShort = (iso) => `${iso.slice(8, 10)}.${iso.slice(5, 7)}`;
const dFull = (iso) => `${iso.slice(8, 10)}.${iso.slice(5, 7)}.${iso.slice(0, 4)}`;
const isoAdd = (iso, days) => {
  const d = new Date(iso + "T00:00:00Z");
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
};
const MONTHS = ["январь", "февраль", "март", "апрель", "май", "июнь", "июль", "август", "сентябрь", "октябрь", "ноябрь", "декабрь"];
function plural(n, one, few, many) {
  const m10 = n % 10, m100 = n % 100;
  if (m10 === 1 && m100 !== 11) return one;
  if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return few;
  return many;
}
const OP_NAMES = { commission: "Комиссия", logistics: "Логистика", advertising: "Реклама" };

function marginClass(m) {
  if (m === null || m === undefined) return "m-ok";
  if (m < 0) return "m-bad";
  if (m < 15) return "m-warn";
  if (m < 25) return "m-ok";
  return "m-good";
}
const badge = (m) => `<span class="badge ${marginClass(m)}">${pct(m)}</span>`;

async function api(path, options = {}) {
  const res = await fetch(path, {
    ...options,
    headers: { "Content-Type": "application/json", ...(options.headers || {}) },
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) {
    let msg = body.detail;
    if (Array.isArray(msg)) msg = msg.map((e) => `${(e.loc || []).slice(-1)[0]}: ${e.msg}`).join("; ");
    throw new Error(msg || `Ошибка ${res.status}`);
  }
  return body;
}

// ---------- Состояние ----------

const state = {
  refs: { products: [], marketplaces: [] },
  data: null,
  from: null,
  to: null,
  preset: "month",
  prevKpi: null, // KPI до последнего изменения, для показа «было → стало»
  flashSales: new Set(),
  flashPurchase: null,
  tab: "sales",
};

// ---------- Период ----------

function presetRange(name, bounds) {
  const max = bounds.max;
  if (name === "all") return [bounds.min, max];
  if (name === "week") return [isoAdd(max, -6), max];
  const start = max.slice(0, 8) + "01";
  const next = new Date(Date.UTC(+max.slice(0, 4), +max.slice(5, 7), 1));
  return [start, isoAdd(next.toISOString().slice(0, 10), -1)];
}

function renderPresets(bounds) {
  const month = MONTHS[+bounds.max.slice(5, 7) - 1];
  const items = [
    ["month", `${month[0].toUpperCase() + month.slice(1)} ${bounds.max.slice(0, 4)}`],
    ["week", "Последние 7 дней"],
    ["all", "Всё время"],
  ];
  $("#presets").innerHTML = items
    .map(([k, label]) => `<button class="chip ${state.preset === k ? "active" : ""}" data-preset="${k}">${label}</button>`)
    .join("");
}

$("#presets").addEventListener("click", (e) => {
  const btn = e.target.closest("[data-preset]");
  if (!btn) return;
  state.preset = btn.dataset.preset;
  state.prevKpi = null; // «было → стало» имеет смысл только для того же периода
  [state.from, state.to] = presetRange(state.preset, state.data.bounds);
  load();
});

for (const id of ["dateFrom", "dateTo"]) {
  $("#" + id).addEventListener("change", () => {
    const from = $("#dateFrom").value;
    const to = $("#dateTo").value;
    if (!from || !to || from > to) return;
    state.preset = "custom";
    state.prevKpi = null;
    state.from = from;
    state.to = to;
    load();
  });
}

// ---------- Загрузка ----------

async function load() {
  const q = state.from ? `?date_from=${state.from}&date_to=${state.to}` : "";
  let data = await api("/api/dashboard" + q);
  if (!state.from && data.bounds.max) {
    [state.from, state.to] = presetRange(state.preset, data.bounds);
    data = await api(`/api/dashboard?date_from=${state.from}&date_to=${state.to}`);
  }
  state.data = data;
  $("#dateFrom").value = data.period.from;
  $("#dateTo").value = data.period.to;
  renderPresets(data.bounds);
  renderKpis(data.kpi);
  renderBars($("#byProduct"), data.by_product, "product_id");
  renderBars($("#byMarketplace"), data.by_marketplace, "marketplace_id");
  renderMatrix(data);
  renderExpenses(data);
  renderStock(data.stock);
  renderSalesTable(data.sales);
  renderPurchasesTable(data.stock.lots);
  state.flashSales.clear();
  state.flashPurchase = null;
}

// ---------- KPI ----------

function delta(key, value) {
  if (!state.prevKpi) return "";
  const before = state.prevKpi[key];
  if (before === value || before === undefined) return "";
  const diff = value - before;
  const text = key === "margin" ? `${diff > 0 ? "+" : "−"}${moneyFmt.format(Math.abs(diff))} п.п.` : `${diff > 0 ? "+" : "−"}${rub(Math.abs(diff))}`;
  // Для затрат рост плохо, для прибыли хорошо.
  const good = ["cost", "expenses"].includes(key) ? diff < 0 : diff > 0;
  return ` <span class="delta ${good ? "up" : "down"}">${text}</span>`;
}

function renderKpis(k) {
  const expShare = k.revenue ? pct(Math.round((k.expenses * 1000) / k.revenue) / 10) : "—";
  const tiles = [
    { key: "profit", hero: true, label: "Прибыль", value: rub(k.profit), note: `маржа ${pct(k.margin)}` },
    { key: "revenue", label: "Выручка", value: rub(k.revenue), note: `${k.sales_count} ${plural(k.sales_count, "продажа", "продажи", "продаж")}, ${k.qty} шт.` },
    { key: "cost", label: "Себестоимость (FIFO)", value: rub(k.cost), note: `валовая прибыль ${rub(k.gross_profit)}` },
    { key: "expenses", label: "Расходы площадок", value: rub(k.expenses), note: `${expShare} выручки` },
    { key: "margin", label: "Маржинальность", value: pct(k.margin), note: "прибыль / выручка" },
    { key: "stock", label: "В товарных остатках", value: rub(k.stock_value), note: `${k.stock_qty} шт. на ${dShort(state.data.period.to)}` },
  ];
  $("#kpis").innerHTML = tiles
    .map((t) => {
      const raw = t.key === "stock" ? k.stock_value : k[t.key];
      return `<button class="kpi ${t.hero ? "hero" : ""}" data-metric="${t.key}">
        <span class="kpi-label">${t.label}</span>
        <span class="kpi-value">${t.value}</span>
        <span class="kpi-note">${t.note}${delta(t.key === "stock" ? "stock_value" : t.key, raw)}</span>
      </button>`;
    })
    .join("");
}

$("#kpis").addEventListener("click", (e) => {
  const tile = e.target.closest("[data-metric]");
  if (!tile) return;
  const metric = tile.dataset.metric;
  if (metric === "stock") openDrawer(() => stockView(null));
  else openDrawer(() => salesView({}, metric === "margin" ? "profit" : metric));
});

// ---------- Прибыль по товарам и площадкам ----------

function renderBars(root, rows, key) {
  if (!rows.length) {
    root.innerHTML = `<div class="empty">Нет продаж за период</div>`;
    return;
  }
  const max = Math.max(...rows.map((r) => Math.abs(r.profit)), 1);
  root.innerHTML = `<div class="bars">${rows
    .map(
      (r) => `<div class="bar-row" data-key="${key}" data-id="${r.id}">
        <span class="bar-name" title="${esc(r.name)}">${esc(r.name)}</span>
        <span class="bar-track"><span class="bar-fill ${r.profit < 0 ? "neg" : ""}" style="width:${(Math.abs(r.profit) / max) * 100}%"></span></span>
        <span class="bar-val"><b>${rub(r.profit)}</b> ${badge(r.margin)}</span>
        <span class="bar-sub">выручка ${rub(r.revenue)} · себестоимость ${rub(r.cost)} · расходы ${rub(r.expenses)} · ${r.qty} шт.</span>
      </div>`
    )
    .join("")}</div>`;
}

for (const id of ["byProduct", "byMarketplace"]) {
  $("#" + id).addEventListener("click", (e) => {
    const row = e.target.closest("[data-key]");
    if (row) openDrawer(() => salesView({ [row.dataset.key]: +row.dataset.id }, "profit"));
  });
}

// ---------- Матрица товар × площадка ----------

function renderMatrix(d) {
  const mps = state.refs.marketplaces;
  const products = state.refs.products;
  const cell = (c) =>
    c
      ? `<div class="cell-main">${rub(c.profit)} ${badge(c.margin)}</div><div class="cell-sub">выручка ${rub(c.revenue)} · ${c.qty} шт.</div>`
      : `<span class="muted small">нет продаж</span>`;
  const find = (p, m) => d.matrix.find((c) => c.product_id === p && c.marketplace_id === m);
  const byP = Object.fromEntries(d.by_product.map((r) => [r.id, r]));
  const byM = Object.fromEntries(d.by_marketplace.map((r) => [r.id, r]));
  const k = d.kpi;
  $("#matrix").innerHTML = `<table class="matrix">
    <thead><tr><th>Товар</th>${mps.map((m) => `<th>${esc(m.name)}</th>`).join("")}<th>Итого</th></tr></thead>
    <tbody>${products
      .map(
        (p) => `<tr><td><b>${esc(p.name)}</b><div class="cell-sub">${esc(p.sku)}</div></td>
        ${mps.map((m) => `<td class="cell" data-p="${p.id}" data-m="${m.id}">${cell(find(p.id, m.id))}</td>`).join("")}
        <td class="cell" data-p="${p.id}">${cell(byP[p.id])}</td></tr>`
      )
      .join("")}</tbody>
    <tfoot><tr><td>Итого</td>${mps.map((m) => `<td class="cell" data-m="${m.id}">${cell(byM[m.id])}</td>`).join("")}
      <td class="cell" data-all="1">${k.sales_count ? cell(k) : cell(null)}</td></tr></tfoot>
  </table>`;
}

$("#matrix").addEventListener("click", (e) => {
  const td = e.target.closest("td.cell");
  if (!td) return;
  const filter = {};
  if (td.dataset.p) filter.product_id = +td.dataset.p;
  if (td.dataset.m) filter.marketplace_id = +td.dataset.m;
  openDrawer(() => salesView(filter, "profit"));
});

// ---------- Расходы ----------

function renderExpenses(d) {
  const rows = d.by_marketplace;
  if (!rows.length) {
    $("#expenses").innerHTML = `<div class="empty">Нет продаж за период</div>`;
    return;
  }
  const max = Math.max(...rows.map((r) => r.expenses), 1);
  const seg = (v, cls) => `<span style="width:${(v / max) * 100}%;background:var(--c-${cls})" title="${OP_NAMES[cls]}: ${rub(v)}"></span>`;
  const k = d.kpi;
  const share = (v) => (k.expenses ? Math.round((v * 100) / k.expenses) : 0);
  $("#expenses").innerHTML =
    rows
      .slice()
      .sort((a, b) => b.expenses - a.expenses)
      .map(
        (r) => `<div class="exp-row" data-id="${r.id}">
        <div class="exp-top"><b>${esc(r.name)}</b><span class="num"><b>${rub(r.expenses)}</b> <span class="muted small">${pct(r.expense_share)} выручки</span></span></div>
        <div class="stack">${seg(r.commission, "commission")}${seg(r.logistics, "logistics")}${seg(r.advertising, "advertising")}</div>
        <div class="muted small">комиссия ${rub(r.commission)} · логистика ${rub(r.logistics)} · реклама ${rub(r.advertising)}</div>
      </div>`
      )
      .join("") +
    `<div class="legend">
      <span><i style="background:var(--c-commission)"></i>Комиссия ${rub(k.commission)} (${share(k.commission)}%)</span>
      <span><i style="background:var(--c-logistics)"></i>Логистика ${rub(k.logistics)} (${share(k.logistics)}%)</span>
      <span><i style="background:var(--c-advertising)"></i>Реклама ${rub(k.advertising)} (${share(k.advertising)}%)</span>
    </div>`;
}

$("#expenses").addEventListener("click", (e) => {
  const row = e.target.closest(".exp-row");
  if (row) openDrawer(() => salesView({ marketplace_id: +row.dataset.id }, "expenses"));
});

// ---------- Остатки ----------

function lotLabel(l) {
  return `${l.remaining_qty} шт. × ${rub(l.amount / l.qty)} · от ${dShort(l.received_at)}`;
}

function renderStock(s) {
  $("#stockDate").textContent = `на конец ${dFull(s.date)}, оценка по FIFO`;
  $("#stock").innerHTML =
    s.by_product
      .map(
        (p) => `<div class="stock-row" data-id="${p.product_id}">
        <div><div class="stock-name">${esc(p.product)}</div>
          <div class="lots">${p.lots.length ? p.lots.map((l) => `<span class="lot">${lotLabel(l)}</span>`).join("") : `<span class="muted small">нет на складе</span>`}</div></div>
        <div class="num" style="text-align:right"><b>${rub(p.value)}</b><div class="muted small">${p.qty} шт.</div></div>
      </div>`
      )
      .join("") + `<div class="stock-total"><span>Всего в остатках</span><span class="num">${rub(s.total_value)} · ${s.total_qty} шт.</span></div>`;
}

$("#stock").addEventListener("click", (e) => {
  const row = e.target.closest(".stock-row");
  if (row) openDrawer(() => stockView(+row.dataset.id));
});

// ---------- Таблицы продаж и поступлений ----------

function salesTable(lines, highlight) {
  if (!lines.length) return `<div class="empty">Нет продаж за период</div>`;
  const sum = (f) => lines.reduce((a, l) => a + l[f], 0);
  const hl = (f) => (highlight === f ? ' style="background:#f3f8fa;font-weight:600"' : "");
  const revenue = sum("revenue");
  const profit = sum("profit");
  return `<table>
    <thead><tr><th>Дата</th><th>Площадка</th><th>Товар</th><th class="r">Кол-во</th><th class="r">Выручка</th>
      <th class="r">Себестоимость</th><th class="r">Расходы МП</th><th class="r">Прибыль</th><th class="r">Маржа</th></tr></thead>
    <tbody>${lines
      .map(
        (l) => `<tr class="clickable ${state.flashSales.has(l.sale_id) ? "flash" : ""}" data-sale="${l.sale_id}">
        <td class="num">${dFull(l.sold_at)}</td><td>${esc(l.marketplace)}</td>
        <td>${esc(l.product)}${l.source === "manual" ? '<span class="tag">добавлено</span>' : ""}</td>
        <td class="r num">${l.qty}</td><td class="r num"${hl("revenue")}>${rub(l.revenue)}</td><td class="r num"${hl("cost")}>${rub(l.cost)}</td>
        <td class="r num"${hl("expenses")}>${rub(l.expenses)}</td><td class="r num"${hl("profit")}><b>${rub(l.profit)}</b></td><td class="r">${badge(l.margin)}</td>
      </tr>`
      )
      .join("")}</tbody>
    <tfoot><tr><td colspan="3">Итого</td><td class="r num">${sum("qty")}</td><td class="r num">${rub(revenue)}</td>
      <td class="r num">${rub(sum("cost"))}</td><td class="r num">${rub(sum("expenses"))}</td><td class="r num">${rub(profit)}</td>
      <td class="r">${badge(revenue ? Math.round((profit * 1000) / revenue) / 10 : null)}</td></tr></tfoot>
  </table>`;
}

function renderSalesTable(lines) {
  $("#tabSales").innerHTML = salesTable(lines);
}

function renderPurchasesTable(lots) {
  if (!lots.length) {
    $("#tabPurchases").innerHTML = `<div class="empty">Нет поступлений до конца периода</div>`;
    return;
  }
  $("#tabPurchases").innerHTML = `<table>
    <thead><tr><th>Дата</th><th>Товар</th><th class="r">Кол-во</th><th class="r">Цена за шт.</th><th class="r">Сумма партии</th>
      <th class="r">Списано</th><th class="r">Остаток</th><th class="r">Остаток, ₽</th></tr></thead>
    <tbody>${lots
      .map(
        (l) => `<tr class="clickable ${state.flashPurchase === l.purchase_id ? "flash" : ""}" data-product="${l.product_id}">
        <td class="num">${dFull(l.received_at)}</td><td>${esc(l.product)}${l.source === "manual" ? '<span class="tag">добавлено</span>' : ""}</td>
        <td class="r num">${l.qty}</td><td class="r num">${rub(l.amount / l.qty)}</td><td class="r num">${rub(l.amount)}</td>
        <td class="r num">${l.sold_qty}</td><td class="r num">${l.remaining_qty}</td><td class="r num"><b>${rub(l.remaining_value)}</b></td>
      </tr>`
      )
      .join("")}</tbody>
  </table>
  <p class="muted small">Партии, поступившие до конца периода. «Списано»: продано по FIFO до конца периода.</p>`;
}

$("#tabSales").addEventListener("click", (e) => {
  const tr = e.target.closest("[data-sale]");
  if (tr) openDrawer(() => saleView(+tr.dataset.sale));
});
$("#tabPurchases").addEventListener("click", (e) => {
  const tr = e.target.closest("[data-product]");
  if (tr) openDrawer(() => stockView(+tr.dataset.product));
});

document.querySelector(".tabs").addEventListener("click", (e) => {
  const tab = e.target.closest("[data-tab]");
  if (!tab) return;
  state.tab = tab.dataset.tab;
  document.querySelectorAll(".tab").forEach((t) => t.classList.toggle("active", t === tab));
  $("#tabSales").hidden = state.tab !== "sales";
  $("#tabPurchases").hidden = state.tab !== "purchases";
});

// ---------- Детализация (боковая панель) ----------

const drawer = { stack: [] };

async function openDrawer(view, push = false) {
  if (!push) drawer.stack = [];
  drawer.stack.push(view);
  $("#drawer").classList.add("open");
  $("#drawer").setAttribute("aria-hidden", "false");
  $("#drawerBody").innerHTML = `<p class="muted">Загрузка…</p>`;
  try {
    const { title, html } = await view();
    $("#drawerTitle").textContent = title;
    const back = drawer.stack.length > 1 ? `<p><a href="#" id="drawerBack">← назад</a></p>` : "";
    $("#drawerBody").innerHTML = back + html;
  } catch (err) {
    $("#drawerBody").innerHTML = `<p class="form-error">${esc(err.message)}</p>`;
  }
  $("#drawerClose").focus();
}

function closeDrawer() {
  $("#drawer").classList.remove("open");
  $("#drawer").setAttribute("aria-hidden", "true");
  drawer.stack = [];
}

$("#drawerClose").addEventListener("click", closeDrawer);
$("#drawer").addEventListener("click", (e) => {
  if (e.target.id === "drawer") closeDrawer();
  if (e.target.id === "drawerBack") {
    e.preventDefault();
    drawer.stack.pop();
    const prev = drawer.stack.pop();
    openDrawer(prev, true);
  }
  const tr = e.target.closest("#drawerBody [data-sale]");
  if (tr) openDrawer(() => saleView(+tr.dataset.sale), true);
});
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && $("#drawer").classList.contains("open")) closeDrawer();
});

const METRIC_TEXT = {
  revenue: ["Выручка: из каких продаж", "Выручка = сумма продаж за период (количество × цена)."],
  cost: ["Себестоимость по FIFO: из каких продаж", "Каждая продажа списывает самые ранние партии, поступившие не позже её даты. Нажмите на продажу, чтобы увидеть партии."],
  expenses: ["Расходы площадок: из каких продаж", "Расходы = комиссия + логистика + реклама по каждой продаже."],
  profit: ["Прибыль: из каких продаж", "Прибыль = выручка − себестоимость по FIFO − расходы площадки. Нажмите на продажу, чтобы увидеть расчёт."],
};

async function salesView(filter, metric) {
  const params = new URLSearchParams({ date_from: state.from, date_to: state.to });
  for (const [k, v] of Object.entries(filter)) params.set(k, v);
  const lines = await api("/api/sales?" + params);
  const [title, text] = METRIC_TEXT[metric] || METRIC_TEXT.profit;
  const names = [];
  if (filter.product_id) names.push(state.refs.products.find((p) => p.id === filter.product_id)?.name);
  if (filter.marketplace_id) names.push(state.refs.marketplaces.find((m) => m.id === filter.marketplace_id)?.name);
  const scope = `${names.length ? names.map(esc).join(" · ") + ", " : ""}с ${dFull(state.from)} по ${dFull(state.to)}`;
  return {
    title,
    html: `<div class="formula">${text}</div><p class="muted small">${scope}</p><div class="table-wrap">${salesTable(lines, metric)}</div>`,
  };
}

async function saleView(id) {
  const s = await api(`/api/sales/${id}`);
  const ops = Object.fromEntries(s.operations.map((o) => [o.op_type, -o.amount]));
  const lots = s.allocations
    .map(
      (a) => `<tr class="sub"><td>${a.qty} шт. из партии от ${dFull(a.received_at)} (${a.lot_qty} шт. по ${rub(a.lot_amount / a.lot_qty)})</td><td class="r num">${rub(a.cost)}</td></tr>`
    )
    .join("");
  const opRow = (k) => `<tr><td>− ${OP_NAMES[k]}</td><td class="r num">${rub(ops[k] || 0)}</td></tr>`;
  return {
    title: `Продажа ${dFull(s.sold_at)} · ${s.marketplace}`,
    html: `<p><b>${esc(s.product)}</b>, ${s.qty} шт. по ${rub(s.revenue / s.qty)}${s.source === "manual" ? '<span class="tag">добавлено</span>' : ""}</p>
      <table class="calc">
        <tr><td>Выручка (${s.qty} × ${rub(s.revenue / s.qty)})</td><td class="r num">${rub(s.revenue)}</td></tr>
        <tr><td>− Себестоимость по FIFO</td><td class="r num">${rub(s.cost)}</td></tr>
        ${lots}
        ${opRow("commission")}${opRow("logistics")}${opRow("advertising")}
        <tr class="total"><td>Прибыль · маржа ${pct(s.margin)}</td><td class="r num">${rub(s.profit)}</td></tr>
      </table>
      <div class="section-title">Как посчитана себестоимость</div>
      <p class="muted small">FIFO: продажа забирает единицы из самой ранней партии с остатком, поступившей не позже ${dFull(s.sold_at)}. Если поступление добавят задним числом, списание пересчитается.</p>`,
  };
}

async function stockView(productId) {
  const s = state.data.stock;
  const lots = s.lots.filter((l) => (productId ? l.product_id === productId : true));
  const product = productId ? s.by_product.find((p) => p.product_id === productId) : null;
  const total = product ? product.value : s.total_value;
  return {
    title: product ? `Остатки: ${product.product}` : "Деньги в товарных остатках",
    html: `<div class="formula">Остаток партии в деньгах = стоимость партии − себестоимость единиц, уже списанных продажами по FIFO. Итого на конец ${dFull(s.date)}: <b>${rub(total)}</b>.</div>
      <div class="table-wrap"><table>
        <thead><tr><th>Партия</th><th>Товар</th><th class="r">Пришло</th><th class="r">Списано</th><th class="r">Осталось</th><th class="r">Остаток, ₽</th></tr></thead>
        <tbody>${lots
          .map(
            (l) => `<tr><td class="num">${dFull(l.received_at)}<div class="cell-sub">${rub(l.amount / l.qty)} за шт.</div></td><td>${esc(l.product)}</td>
            <td class="r num">${l.qty}</td><td class="r num">${l.sold_qty}</td><td class="r num">${l.remaining_qty}</td><td class="r num"><b>${rub(l.remaining_value)}</b></td></tr>`
          )
          .join("")}</tbody>
        <tfoot><tr><td colspan="5">Итого</td><td class="r num">${rub(total)}</td></tr></tfoot>
      </table></div>`,
  };
}

// ---------- Формы добавления ----------

function fillSelect(select, items) {
  select.innerHTML = items.map((i) => `<option value="${i.id}">${esc(i.name)}</option>`).join("");
}

function setupDialog(dialog) {
  dialog.querySelector("[data-close]").addEventListener("click", () => dialog.close());
}

function openForm(dialog, values = {}) {
  const form = dialog.querySelector("form");
  form.reset();
  for (const [k, v] of Object.entries(values)) form.elements[k].value = v;
  dialog.querySelector("[data-error]").hidden = true;
  dialog.showModal();
  form.dispatchEvent(new Event("input"));
}

const purchaseDialog = $("#purchaseDialog");
const saleDialog = $("#saleDialog");
setupDialog(purchaseDialog);
setupDialog(saleDialog);

$("#addPurchase").addEventListener("click", () => openForm(purchaseDialog, { received_at: state.data.bounds.max }));
$("#addSale").addEventListener("click", () => openForm(saleDialog, { sold_at: state.data.bounds.max }));
$("#tryExample").addEventListener("click", () =>
  openForm(purchaseDialog, { product_id: 1, received_at: "2026-12-02", qty: 1, unit_price: 700 })
);

$("#purchaseForm").addEventListener("input", (e) => {
  const f = e.currentTarget.elements;
  const sum = Math.round(+f.unit_price.value * 100) * (+f.qty.value || 0);
  $("[data-hint]", purchaseDialog).textContent = sum > 0 ? `Сумма партии: ${rub(sum)}` : "";
});

let stockHintTimer;
$("#saleForm").addEventListener("input", (e) => {
  const f = e.currentTarget.elements;
  const revenue = Math.round(+f.unit_price.value * 100) * (+f.qty.value || 0);
  const hint = $("[data-hint]", saleDialog);
  const base = revenue > 0 ? `Выручка: ${rub(revenue)}.` : "";
  hint.textContent = base;
  clearTimeout(stockHintTimer);
  if (!f.sold_at.value) return;
  stockHintTimer = setTimeout(async () => {
    try {
      const s = await api(`/api/stock?date_to=${f.sold_at.value}`);
      const p = s.by_product.find((x) => x.product_id === +f.product_id.value);
      hint.textContent = `${base} На складе на конец ${dFull(f.sold_at.value)}: ${p ? p.qty : 0} шт.`.trim();
    } catch {
      /* подсказка необязательна */
    }
  }, 250);
});

async function submitForm(e, dialog, url, toBody, onDone) {
  e.preventDefault();
  const form = e.currentTarget;
  const btn = form.querySelector("[type=submit]");
  const err = dialog.querySelector("[data-error]");
  err.hidden = true;
  btn.disabled = true;
  try {
    const result = await api(url, { method: "POST", body: JSON.stringify(toBody(form.elements)) });
    dialog.close();
    state.prevKpi = { ...state.data.kpi };
    await onDone(result, form.elements);
  } catch (ex) {
    err.textContent = ex.message;
    err.hidden = false;
  } finally {
    btn.disabled = false;
  }
}

function changesList(changed) {
  if (!changed.length) return "";
  return `<p>Пересчитана себестоимость продаж, которые раньше списывали другие партии:</p><ul>${changed
    .map(
      (c) => `<li>${dFull(c.sold_at)} · ${esc(c.marketplace)} · ${esc(c.product)} × ${c.qty}: себестоимость ${rub(c.cost_before)} → <b>${rub(c.cost_after)}</b>, прибыль ${rub(c.profit_before)} → <b>${rub(c.profit_after)}</b></li>`
    )
    .join("")}</ul>`;
}

function periodNote(day) {
  return day < state.from || day > state.to
    ? `<p class="muted small">Дата ${dFull(day)} вне выбранного периода: расширьте период, чтобы увидеть запись в таблицах.</p>`
    : "";
}

function kpiChange() {
  const before = state.prevKpi.profit;
  const after = state.data.kpi.profit;
  return before === after
    ? `<p>Прибыль за выбранный период не изменилась: ${rub(after)}.</p>`
    : `<p>Прибыль за выбранный период: ${rub(before)} → <b>${rub(after)}</b>.</p>`;
}

function showBanner(html, isError = false) {
  const b = $("#banner");
  b.className = "banner" + (isError ? " error" : "");
  b.innerHTML = `<button class="icon-btn banner-close" aria-label="Скрыть">×</button>${html}`;
  b.hidden = false;
  b.scrollIntoView({ behavior: "smooth", block: "nearest" });
}
$("#banner").addEventListener("click", (e) => {
  if (e.target.closest(".banner-close")) $("#banner").hidden = true;
});

$("#purchaseForm").addEventListener("submit", (e) =>
  submitForm(
    e,
    purchaseDialog,
    "/api/purchases",
    (f) => ({ product_id: +f.product_id.value, received_at: f.received_at.value, qty: +f.qty.value, unit_price: f.unit_price.value }),
    async (r, f) => {
      r.changed_sales.forEach((c) => state.flashSales.add(c.sale_id));
      state.flashPurchase = r.purchase_id;
      await load();
      showBanner(`<h3>Поступление добавлено: ${esc(r.product)}, ${f.qty.value} шт. по ${rub(Math.round(+f.unit_price.value * 100))} от ${dFull(f.received_at.value)}</h3>
        ${r.changed_sales.length ? changesList(r.changed_sales) : "<p>Себестоимость прошлых продаж не изменилась: партия пошла в остаток.</p>"}
        <p>Остаток «${esc(r.product)}» в деньгах: ${rub(r.stock_value_before)} → <b>${rub(r.stock_value_after)}</b>.</p>
        ${kpiChange()}${periodNote(f.received_at.value)}`);
    }
  )
);

$("#saleForm").addEventListener("submit", (e) =>
  submitForm(
    e,
    saleDialog,
    "/api/sales",
    (f) => ({
      sold_at: f.sold_at.value,
      marketplace_id: +f.marketplace_id.value,
      product_id: +f.product_id.value,
      qty: +f.qty.value,
      unit_price: f.unit_price.value,
      commission: f.commission.value || "0",
      logistics: f.logistics.value || "0",
      advertising: f.advertising.value || "0",
    }),
    async (r, f) => {
      state.flashSales.add(r.sale_id);
      r.changed_sales.forEach((c) => state.flashSales.add(c.sale_id));
      await load();
      showBanner(`<h3>Продажа добавлена: ${esc(r.product)}, ${f.qty.value} шт. от ${dFull(f.sold_at.value)}</h3>
        <p>Себестоимость по FIFO: <b>${rub(r.sale_cost)}</b>, прибыль: <b>${rub(r.sale_profit)}</b>.</p>
        ${changesList(r.changed_sales)}
        <p>Остаток «${esc(r.product)}» в деньгах: ${rub(r.stock_value_before)} → <b>${rub(r.stock_value_after)}</b>.</p>
        ${kpiChange()}${periodNote(f.sold_at.value)}`);
    }
  )
);

$("#resetDemo").addEventListener("click", async () => {
  if (!confirm("Вернуть тестовые данные из задания? Добавленные записи удалятся.")) return;
  try {
    await api("/api/reset", { method: "POST" });
    state.prevKpi = null;
    state.from = null;
    state.preset = "month";
    $("#banner").hidden = true;
    await load();
  } catch (ex) {
    showBanner(`<p>${esc(ex.message)}</p>`, true);
  }
});

// ---------- Старт ----------

(async function init() {
  try {
    state.refs = await api("/api/references");
    fillSelect(purchaseDialog.querySelector("[name=product_id]"), state.refs.products);
    fillSelect(saleDialog.querySelector("[name=product_id]"), state.refs.products);
    fillSelect(saleDialog.querySelector("[name=marketplace_id]"), state.refs.marketplaces);
    await load();
  } catch (ex) {
    showBanner(`<p>Не удалось загрузить данные: ${esc(ex.message)}</p>`, true);
  }
})();
