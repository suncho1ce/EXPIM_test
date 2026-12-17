// Скриншоты для README: снимаются с запущенного приложения на тестовых данных.
// Запуск: npm i --no-save playwright-core && node scripts/screenshots.mjs http://localhost:8000 docs/screenshots
// Нужен установленный Chrome (путь в CHROME_PATH). Скрипт сбрасывает демо в начале и в конце.
import { chromium } from "playwright-core";

const BASE = process.argv[2];
const OUT = process.argv[3];
const browser = await chromium.launch({ executablePath: process.env.CHROME_PATH || "C:/Program Files/Google/Chrome/Application/chrome.exe" });
const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 1, locale: "ru-RU" });
const page = await ctx.newPage();
const reset = () => page.request.post(BASE + "/api/reset", { data: {} });
const settle = () => page.waitForTimeout(700);

await reset();
await page.goto(BASE + "/"); await settle();
await page.screenshot({ path: `${OUT}/01-overview.png` });

await page.locator("#matrix-card").scrollIntoViewIfNeeded();
await page.evaluate(() => window.scrollTo(0, document.getElementById("matrix-card").offsetTop - 80)); await settle();
await page.screenshot({ path: `${OUT}/02-matrix-expenses-stock.png` });

await page.goto(BASE + "/#detail-profit"); await settle();
await page.screenshot({ path: `${OUT}/03-detail-profit.png` });

await page.goto(BASE + "/#sale-1"); await settle();
await page.screenshot({ path: `${OUT}/04-sale-fifo.png` });

await page.goto(BASE + "/"); await settle();
await page.click("#tryExample"); await settle();
await page.screenshot({ path: `${OUT}/05-backdated-purchase-form.png` });
await page.click("#purchaseForm [type=submit]"); await page.waitForTimeout(1200);
await page.evaluate(() => window.scrollTo(0, 0)); await settle();
await page.screenshot({ path: `${OUT}/06-recalculated.png` });

await reset();
await page.goto(BASE + "/"); await settle();
await page.click("#addSale"); await settle();
await page.fill("#saleForm [name=qty]", "3");
await page.fill("#saleForm [name=unit_price]", "1500");
await page.click("#saleForm [type=submit]"); await page.waitForTimeout(800);
await page.screenshot({ path: `${OUT}/07-oversell-rejected.png` });

await page.goto(BASE + "/#sales"); await settle();
await page.screenshot({ path: `${OUT}/08-sales-table.png` });

const mobile = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, isMobile: true, locale: "ru-RU" });
const m = await mobile.newPage();
await m.goto(BASE + "/"); await m.waitForTimeout(800);
await m.screenshot({ path: `${OUT}/09-mobile.png` });

await reset();
await browser.close();
console.log("done");
