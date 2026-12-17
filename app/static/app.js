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
// Метка площадки в фирменном цвете (цвет по коду площадки из справочника).
function mpCode(id) {
  return state.refs.marketplaces.find((m) => m.id === id)?.code || "";
}
const mpTag = (id, name) => `<span class="mp mp-${esc(mpCode(id))}">${esc(name)}</span>`;

const OP_NAMES = { commission: "Комиссия", logistics: "Логистика", advertising: "Реклама" };

function marginClass(m) {
  if (m === null || m === undefined) return "m-ok";
  if (m < 0) return "m-bad";
  if (m < 15) return "m-warn";
  if (m < 25) return "m-ok";
  return "m-good";
}
const badge = (m) => `<span class="badge ${marginClass(m)}">${pct(m)}</span>`;

const FIELD_NAMES = {
  received_at: "Дата поступления", sold_at: "Дата продажи", qty: "Количество", unit_price: "Цена",
  amount: "Сумма партии", commission: "Комиссия", logistics: "Логистика", advertising: "Реклама",
};
function validationMessage(e) {
  const field = FIELD_NAMES[(e.loc || []).slice(-1)[0]];
  const text = String(e.msg || "").replace(/^Value error, /, "");
  return field ? `${field}: ${text}` : text;
}

async function api(path, options = {}) {
  const res = await fetch(path, {
    ...options,
    headers: { "Content-Type": "application/json", ...(options.headers || {}) },
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) {
    let msg = body.detail;
    if (Array.isArray(msg)) msg = msg.map(validationMessage).join("; ");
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
  preset: "month", // month | week | all | custom
  prevKpi: null, // KPI до последнего изменения, для показа «было → стало»
  flashSales: new Set(),
  flashPurchase: null,
  tab: "sales",
};

// ---------- Период ----------
//
// «Месяц» и «7 дней» отсчитываются от последней продажи и фиксируют даты. «Всё время» не
// передаёт даты, сервер сам берёт границы данных, поэтому период расширяется вместе с данными.

function presetRange(name, bounds) {
  const anchor = bounds.sales_max || bounds.max;
  if (name === "all") return [bounds.min, bounds.max];
  if (name === "week") return [isoAdd(anchor, -6), anchor];
  const start = anchor.slice(0, 8) + "01";
  const next = new Date(Date.UTC(+anchor.slice(0, 4), +anchor.slice(5, 7), 1));
  return [start, isoAdd(next.toISOString().slice(0, 10), -1)];
}

function isActivePreset(name, bounds) {
  if (name === "all") return state.preset === "all";
  const [from, to] = presetRange(name, bounds);
  return state.preset !== "all" && from === state.from && to === state.to;
}

function renderPresets(bounds) {
  const anchor = bounds.sales_max || bounds.max;
  const month = MONTHS[+anchor.slice(5, 7) - 1];
  const items = [
    ["month", `${month[0].toUpperCase() + month.slice(1)} ${anchor.slice(0, 4)}`],
    ["week", "Последние 7 дней"],
    ["all", "Всё время"],
  ];
  $("#presets").innerHTML = items
    .map(([k, label]) => `<button class="chip ${isActivePreset(k, bounds) ? "active" : ""}" data-preset="${k}">${label}</button>`)
    .join("");
}

function setPreset(name, bounds) {
  state.preset = name;
  if (name !== "all") [state.from, state.to] = presetRange(name, bounds);
}

$("#presets").addEventListener("click", (e) => {
  const btn = e.target.closest("[data-preset]");
  if (!btn || !state.data) return;
  setPreset(btn.dataset.preset, state.data.bounds);
  state.prevKpi = null; // «было → стало» имеет смысл только для того же периода
  reload();
});

for (const id of ["dateFrom", "dateTo"]) {
  $("#" + id).addEventListener("change", () => {
    const from = $("#dateFrom").value;
    const to = $("#dateTo").value;
    if (!from || !to) return;
    if (from > to) {
      showBanner("<p>Начало периода позже конца. Поправьте даты.</p>", true);
      return;
    }
    state.preset = "custom";
    state.prevKpi = null;
    state.from = from;
    state.to = to;
    reload();
  });
}

// ---------- Загрузка ----------

let loadSeq = 0; // при быстрых переключениях периода рисуем только ответ на последний запрос

async function load() {
  const seq = ++loadSeq;
  const q = state.preset === "all" ? "" : `?date_from=${state.from}&date_to=${state.to}`;
  const data = await api("/api/dashboard" + q);
  if (seq !== loadSeq) return;
  state.data = data;
  state.from = data.period.from;
  state.to = data.period.to;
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

// load() с сообщением об ошибке: при сбое возвращаем на экран период, данные которого показаны.
async function reload() {
  try {
    await load();
  } catch (ex) {
    if (state.data) {
      state.from = state.data.period.from;
      state.to = state.data.period.to;
      $("#dateFrom").value = state.from;
      $("#dateTo").value = state.to;
    }
    showBanner(`<p>Не удалось обновить данные: ${esc(ex.message)}</p>`, true);
  }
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
  const tiles = [
    { key: "profit", hero: true, label: "Прибыль", value: rub(k.profit), note: `маржа ${pct(k.margin)}` },
    { key: "revenue", label: "Выручка", value: rub(k.revenue), note: `${k.sales_count} ${plural(k.sales_count, "продажа", "продажи", "продаж")}, ${k.qty} шт.` },
    { key: "cost", label: "Себестоимость (FIFO)", value: rub(k.cost), note: `валовая прибыль ${rub(k.gross_profit)}` },
    { key: "expenses", label: "Расходы площадок", value: rub(k.expenses), note: `${pct(k.expense_share)} выручки` },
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
        <span class="bar-name" title="${esc(r.name)}">${key === "marketplace_id" ? mpTag(r.id, r.name) : esc(r.name)}</span>
        <span class="bar-track"><span class="bar-fill ${r.profit < 0 ? "neg" : key === "marketplace_id" ? "mp-" + esc(mpCode(r.id)) : ""}" style="width:${(Math.abs(r.profit) / max) * 100}%"></span></span>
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
    <thead><tr><th>Товар</th>${mps.map((m) => `<th>${mpTag(m.id, m.name)}</th>`).join("")}<th>Итого</th></tr></thead>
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
        <div class="exp-top">${mpTag(r.id, r.name)}<span class="num"><b>${rub(r.expenses)}</b> <span class="muted small">${pct(r.expense_share)} выручки</span></span></div>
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

// Итоги и проценты приходят с сервера: интерфейс ничего не пересчитывает сам,
// поэтому итог таблицы всегда совпадает с плиткой KPI.
function salesTable({ lines, totals: t }, highlight) {
  if (!lines.length) return `<div class="empty">Нет продаж за период</div>`;
  const hl = (f) => (highlight === f ? ' style="background:#f3f8fa;font-weight:600"' : "");
  return `<table>
    <thead><tr><th>Дата</th><th>Площадка</th><th>Товар</th><th class="r">Кол-во</th><th class="r">Выручка</th>
      <th class="r">Себестоимость</th><th class="r">Расходы МП</th><th class="r">Прибыль</th><th class="r">Маржа</th></tr></thead>
    <tbody>${lines
      .map(
        (l) => `<tr class="clickable ${state.flashSales.has(l.sale_id) ? "flash" : ""}" data-sale="${l.sale_id}">
        <td class="num">${dFull(l.sold_at)}</td><td>${mpTag(l.marketplace_id, l.marketplace)}</td>
        <td>${esc(l.product)}${l.source === "manual" ? '<span class="tag">добавлено</span>' : ""}</td>
        <td class="r num">${l.qty}</td><td class="r num"${hl("revenue")}>${rub(l.revenue)}</td><td class="r num"${hl("cost")}>${rub(l.cost)}</td>
        <td class="r num"${hl("expenses")}>${rub(l.expenses)}</td><td class="r num"${hl("profit")}><b>${rub(l.profit)}</b></td><td class="r">${badge(l.margin)}</td>
      </tr>`
      )
      .join("")}</tbody>
    <tfoot><tr><td colspan="3">Итого</td><td class="r num">${t.qty}</td><td class="r num">${rub(t.revenue)}</td>
      <td class="r num">${rub(t.cost)}</td><td class="r num">${rub(t.expenses)}</td><td class="r num">${rub(t.profit)}</td>
      <td class="r">${badge(t.margin)}</td></tr></tfoot>
  </table>`;
}

function renderSalesTable(report) {
  $("#tabSales").innerHTML = salesTable(report);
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
        <td class="num">${dFull(l.received_at)}${l.received_at < state.from ? '<span class="tag before" title="Партия пришла раньше начала периода, но ещё формирует остаток">до периода</span>' : ""}</td>
        <td>${esc(l.product)}${l.source === "manual" ? '<span class="tag">добавлено</span>' : ""}</td>
        <td class="r num">${l.qty}</td><td class="r num">${rub(l.amount / l.qty)}</td><td class="r num">${rub(l.amount)}</td>
        <td class="r num">${l.sold_qty}</td><td class="r num">${l.remaining_qty}</td><td class="r num"><b>${rub(l.remaining_value)}</b></td>
      </tr>`
      )
      .join("")}</tbody>
  </table>
  <p class="muted small">Все партии, из которых складывается остаток на конец периода, включая поступившие раньше его начала. «Списано»: продано по FIFO до конца периода.</p>`;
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
  showTab(tab.dataset.tab);
});

$("#exportCsv").addEventListener("click", () => {
  if (!state.data) return;
  const kind = state.tab === "purchases" ? "lots" : "sales";
  const a = document.createElement("a");
  a.href = `/api/export/${kind}.csv?date_from=${state.from}&date_to=${state.to}`;
  a.download = "";
  document.body.append(a);
  a.click();
  a.remove();
});

function showTab(name) {
  state.tab = name;
  document.querySelectorAll(".tab").forEach((t) => t.classList.toggle("active", t.dataset.tab === name));
  $("#tabSales").hidden = name !== "sales";
  $("#tabPurchases").hidden = name !== "purchases";
}

// ---------- Детализация (боковая панель) ----------

const drawer = { stack: [], seq: 0 };

async function openDrawer(view, push = false) {
  if (!push) drawer.stack = [];
  drawer.stack.push(view);
  const seq = ++drawer.seq; // ответ на устаревший клик или после закрытия панели не рисуем
  $("#drawer").classList.add("open");
  $("#drawer").setAttribute("aria-hidden", "false");
  $("#drawerTitle").textContent = "";
  $("#drawerBody").innerHTML = `<p class="muted">Загрузка…</p>`;
  $("#drawerClose").focus();
  let content;
  try {
    const { title, html } = await view();
    const back = drawer.stack.length > 1 ? `<p><a href="#" id="drawerBack">← назад</a></p>` : "";
    content = { title, html: back + html };
  } catch (err) {
    content = { title: "Ошибка", html: `<p class="form-error">${esc(err.message)}</p>` };
  }
  if (seq !== drawer.seq) return;
  $("#drawerTitle").textContent = content.title;
  $("#drawerBody").innerHTML = content.html;
}

function closeDrawer() {
  drawer.seq++;
  // Ссылка на детализацию отработала: убираем её из адреса, чтобы обновление страницы не открывало панель снова.
  if (/^#(detail-|sale-)/.test(location.hash)) history.replaceState(null, "", location.pathname + location.search);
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
  const report = await api("/api/sales?" + params);
  const [title, text] = METRIC_TEXT[metric] || METRIC_TEXT.profit;
  const names = [];
  if (filter.product_id) names.push(state.refs.products.find((p) => p.id === filter.product_id)?.name);
  if (filter.marketplace_id) names.push(state.refs.marketplaces.find((m) => m.id === filter.marketplace_id)?.name);
  const scope = `${names.length ? names.map(esc).join(" · ") + ", " : ""}с ${dFull(state.from)} по ${dFull(state.to)}`;
  return {
    title,
    html: `<div class="formula">${text}</div><p class="muted small">${scope}</p><div class="table-wrap">${salesTable(report, metric)}</div>`,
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

const lastSaleDate = () => state.data.bounds.sales_max || state.data.bounds.max;
$("#addPurchase").addEventListener("click", () => state.data && openForm(purchaseDialog, { received_at: lastSaleDate() }));
$("#addSale").addEventListener("click", () => state.data && openForm(saleDialog, { sold_at: lastSaleDate() }));
$("#tryExample").addEventListener(
  "click",
  () => state.data && openForm(purchaseDialog, { product_id: 1, received_at: "2026-12-02", qty: 1, unit_price: 700 })
);

$("#purchaseForm").addEventListener("input", (e) => {
  const f = e.currentTarget.elements;
  const sum = Math.round(+f.unit_price.value * 100) * (+f.qty.value || 0);
  $("[data-hint]", purchaseDialog).textContent = sum > 0 ? `Сумма партии: ${rub(sum)}` : "";
});

let stockHintTimer;
let stockHintSeq = 0;
$("#saleForm").addEventListener("input", (e) => {
  const f = e.currentTarget.elements;
  const revenue = Math.round(+f.unit_price.value * 100) * (+f.qty.value || 0);
  const hint = $("[data-hint]", saleDialog);
  const base = revenue > 0 ? `Выручка: ${rub(revenue)}.` : "";
  const seq = ++stockHintSeq; // поздний ответ на старые дату или товар не перезапишет подсказку
  hint.textContent = base;
  clearTimeout(stockHintTimer);
  const day = f.sold_at.value;
  const productId = +f.product_id.value;
  if (!day) return;
  stockHintTimer = setTimeout(async () => {
    try {
      const s = await api(`/api/stock?date_to=${day}`);
      if (seq !== stockHintSeq) return;
      const p = s.by_product.find((x) => x.product_id === productId);
      hint.textContent = `${base} На складе на конец ${dFull(day)}: ${p ? p.qty : 0} шт.`.trim();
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
  let result;
  try {
    result = await api(url, { method: "POST", body: JSON.stringify(toBody(form.elements)) });
  } catch (ex) {
    // Запись не прошла: ошибка остаётся в форме, введённые данные не теряются.
    err.textContent = ex.message;
    err.hidden = false;
    btn.disabled = false;
    return;
  }
  btn.disabled = false;
  dialog.close();
  state.prevKpi = { ...state.data.kpi };
  try {
    await onDone(result, form.elements);
  } catch (ex) {
    // Запись сохранена, но экран не обновился: говорим об этом явно, а не молча показываем старые цифры.
    showBanner(`<p>Запись сохранена, но обновить экран не удалось: ${esc(ex.message)}. Обновите страницу.</p>`, true);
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
    await api("/api/reset", { method: "POST", body: "{}" });
    state.prevKpi = null;
    state.refs = await api("/api/references");
    setPreset("month", state.refs.bounds);
    $("#banner").hidden = true;
    await load();
  } catch (ex) {
    showBanner(`<p>${esc(ex.message)}</p>`, true);
  }
});

// ---------- Ссылки на блоки (для README и проверяющих) ----------
//
// #products, #marketplaces, #matrix, #expenses, #stock, #sales, #purchases: прокрутить к блоку;
// #detail-profit (revenue, cost, expenses, stock): открыть детализацию показателя;
// #sale-1: открыть расчёт продажи; #example: открыть пример поступления задним числом.

const SECTIONS = {
  kpi: "kpis", products: "products", marketplaces: "marketplaces", matrix: "matrix-card",
  expenses: "expenses-card", stock: "stock-card", sales: "operations", purchases: "operations",
};

function handleHash() {
  const h = decodeURIComponent(location.hash.slice(1));
  if (!h || !state.data) return;
  if (SECTIONS[h]) {
    if (h === "sales" || h === "purchases") showTab(h);
    document.getElementById(SECTIONS[h]).scrollIntoView({ block: "start" });
  } else if (h.startsWith("detail-")) {
    const metric = h.slice(7);
    if (metric === "stock") openDrawer(() => stockView(null));
    else if (METRIC_TEXT[metric]) openDrawer(() => salesView({}, metric));
  } else if (/^sale-\d+$/.test(h)) {
    openDrawer(() => saleView(+h.slice(5)));
  } else if (h === "example") {
    $("#tryExample").click();
  }
}
window.addEventListener("hashchange", handleHash);

// ---------- Старт ----------

(async function init() {
  try {
    state.refs = await api("/api/references");
    fillSelect(purchaseDialog.querySelector("[name=product_id]"), state.refs.products);
    fillSelect(saleDialog.querySelector("[name=product_id]"), state.refs.products);
    fillSelect(saleDialog.querySelector("[name=marketplace_id]"), state.refs.marketplaces);
    if (state.refs.bounds.max) setPreset("month", state.refs.bounds);
    else state.preset = "all";
    await load(); // один запрос дашборда: границы данных уже пришли со справочниками
    handleHash();
  } catch (ex) {
    showBanner(`<p>Не удалось загрузить данные: ${esc(ex.message)}</p>`, true);
  }
})();
