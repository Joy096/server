# Расширение Chrome «Торрент на сервер» (версия 1.2.1, 23.12.2026)

Добавляет торрент в qBittorrent правой кнопкой мыши по ссылке (magnet или .torrent). Просьба Vitalii; ставится вручную папкой («Режим разработчика» → «Загрузить распакованное расширение»), автообновление и отдельный репозиторий решено не делать.

**Где лежит:** `chrome_torrent.zip` в корне репозитория `Joy096/server` (внутри папка `torrent-na-server` с файлами и иконками). Постоянная ссылка: https://github.com/Joy096/server/raw/refs/heads/main/chrome_torrent.zip (её показывает `qbittorrent.sh`, пункт 7).

**Как выпускать обновление (правило Vitalii):** распаковать `chrome_torrent.zip`, внести правки, поднять `version` в `manifest.json`, упаковать обратно с той же папкой `torrent-na-server` внутри и заменить файл **под тем же именем**, чтобы ссылка не менялась; обновить исходники в этом файле. Имя папки не менять: от пути зависит идентификатор расширения и сохранённые настройки.

- Меню: скачать и на роутер / скачать без NAS / добавить без запуска (на роутер) / без запуска (без NAS). Категория «без NAS» та же, что `NAS_SKIP_CAT` в `qbittorrent.sh`: при переименовании менять в обоих местах.
- `.torrent` скачивает браузер (с входом на сайт), файл уходит в `/api/v2/torrents/add`; повтор замечается по хешу. Параметры `stopped` (v5) и `paused` (v4) отправляются оба.
- Защита qBittorrent от подделки запросов (Origin) не отключается: расширение убирает Origin/Referer только у своих запросов к серверу (declarativeNetRequest).
- Проверка пароля идёт без текущей сессии (иначе qBittorrent отвечает «Ok.» на любой пароль). После неверного пароля расширение больше не пробует входить, пока настройки не исправят.
- Права: доступ к серверу и к другому сайту Chrome спрашивает при первом использовании; к текущей странице доступ даёт сам клик (activeTab).
- Проверено в настоящем Chromium с qBittorrent 4.6.3 по HTTP реальными кликами. Не проверено: qBittorrent 5.1 и HTTPS вживую (по исходникам 5.1.4 и 5.2.0 совместимо).

- **1.1.0:** клик по значку открывает окно `popup.html`: список торрентов, загрузка (процент, скорость, осталось), передача на роутер, итог. Обновляется раз в 1,5 с. Ход передачи сервер пишет во временную метку торрента `NAS: 45% · 6.6 МБ/с` (до 23.12.2026 без скорости) / `NAS: роутер недоступен` / `NAS: ошибка, будет повтор` (`MARK` в `qbittorrent.sh`; формат менять в обоих местах). После передачи торрент исчезает из qBittorrent, поэтому «✓ Передан на роутер» показывается, только если расширение хотя бы раз видело эту передачу. Имя берётся из `content_path` (имя из magnet бывает адресом трекера). Настройки теперь по кнопке в окне.

- **1.2.0:** живой значок (`icon.js`) и слежение в фоне (`watch.js`). Бирюзовая стрелка вниз: загрузка на сервер; оранжевая вбок: передача на роутер; зелёная галочка 4 с: готово; красный «!»: ошибка или роутер недоступен. Если идёт и загрузка, и передача, показывается загрузка. Проценты на значке включаются в настройках (`percent`, по умолчанию да), без них процент в подсказке при наведении.
  - Запросы к серверу: раз в 2 с, пока есть движение; раз в минуту (будильник `watch`), если торрент ждёт раздающих или роутер недоступен; иначе запросов нет. Слежение начинается при добавлении через расширение, при открытии окна и при запуске Chrome. После добавления 20 с следит в любом случае: торрент появляется в списке не сразу.
  - Торрент без раздающих анимируется только первые 3 минуты. Отметки «✓ Передан»: последние 5, не дольше суток, до перезапуска Chrome; кнопка «Очистить» убирает их сразу.
  - Кнопку удаления торрента («корзину») Vitalii пока решил не делать.
  - Проверено в Chromium с настоящим qBittorrent 4.6.3 и FTPS-сервером: весь путь торрента, оба вида значка, добавление через меню, повтор, недоступный роутер.

- **1.2.1 (23.12.2026):** в окне рядом с процентом передачи на роутер скорость («6,6 МБ/с · 5,7 ГБ»). Понимает и прежнюю метку без скорости. Версия 1.2.0 с новой меткой сервера показывает передачу красным, как ошибку (сама передача идёт), поэтому расширение нужно обновить.

Иконки: белая стрелка вниз над лотком на скруглённом квадрате #0f766e (16, 32, 48, 128 px).

## manifest.json

```json
{
  "manifest_version": 3,
  "name": "Торрент на сервер",
  "version": "1.2.1",
  "description": "Добавляет торрент на ваш сервер qBittorrent через правую кнопку мыши: с запуском или без, на роутер или «без NAS».",
  "minimum_chrome_version": "116",
  "icons": {
    "16": "icons/16.png",
    "32": "icons/32.png",
    "48": "icons/48.png",
    "128": "icons/128.png"
  },
  "action": {
    "default_title": "Торрент на сервер",
    "default_popup": "popup.html"
  },
  "background": {
    "service_worker": "background.js",
    "type": "module"
  },
  "options_ui": {
    "page": "options.html",
    "open_in_tab": true
  },
  "permissions": [
    "contextMenus",
    "storage",
    "notifications",
    "activeTab",
    "declarativeNetRequestWithHostAccess",
    "alarms"
  ],
  "optional_host_permissions": [
    "https://*/*",
    "http://*/*"
  ]
}
```

## background.js

```js
// «Торрент на сервер»: пункты в меню правой кнопки мыши на ссылках
import { SKIP_CATEGORY, UserError, addTorrent, getSettings } from "./api.js";
import { parseMagnet, parseTorrent } from "./torrent.js";
import { flash } from "./icon.js";
import { watch, watchNew } from "./watch.js";

const ACTIONS = {
  "nas-start":  { title: "▶ Скачать и на роутер",                      category: "",            stopped: false, done: "Скачивается, потом уйдёт на роутер" },
  "keep-start": { title: "▶ Скачать, оставить на сервере (без NAS)",   category: SKIP_CATEGORY, stopped: false, done: "Скачивается, останется на сервере" },
  "nas-stop":   { title: "⏸ Добавить без запуска, потом на роутер",    category: "",            stopped: true,  done: "Добавлен без запуска, потом уйдёт на роутер" },
  "keep-stop":  { title: "⏸ Добавить без запуска (без NAS)",           category: SKIP_CATEGORY, stopped: true,  done: "Добавлен без запуска, останется на сервере" }
};
const MAX_SIZE = 50 * 1024 * 1024;

chrome.runtime.onInstalled.addListener(async ({ reason }) => {
  await chrome.contextMenus.removeAll();
  chrome.contextMenus.create({ id: "root", title: "Торрент на сервер", contexts: ["link"] });
  for (const [id, a] of Object.entries(ACTIONS)) {
    if (id === "nas-stop") chrome.contextMenus.create({ id: "sep", parentId: "root", type: "separator", contexts: ["link"] });
    chrome.contextMenus.create({ id, parentId: "root", title: a.title, contexts: ["link"] });
  }
  if (reason === "install") chrome.runtime.openOptionsPage(); else watch();
});

chrome.notifications.onClicked.addListener(async (id) => {
  chrome.notifications.clear(id);
  const { url } = await chrome.storage.local.get("url");
  if (url) chrome.tabs.create({ url }); else chrome.runtime.openOptionsPage();
});

chrome.contextMenus.onClicked.addListener((info, tab) => {
  const action = ACTIONS[info.menuItemId];
  if (!action || !info.linkUrl) return;
  // К открытой странице доступ даёт сам клик. Если файл лежит на другом сайте, Chrome один раз спросит разрешение
  // (запрос возможен только сразу после клика, поэтому он стоит здесь, до любых ожиданий).
  let access = Promise.resolve(true);
  if (/^https?:/i.test(info.linkUrl) && new URL(info.linkUrl).origin !== originOf(tab?.url)) {
    access = chrome.permissions.request({ origins: [new URL(info.linkUrl).origin.replace(/:\d+$/, "") + "/*"] });
  }
  handle(action, info.linkUrl, access);
});

function originOf(url) {
  try { return new URL(url).origin; } catch { return ""; }
}

async function handle(action, link, access) {
  try {
    const settings = await getSettings();
    let torrent;
    if (/^magnet:/i.test(link)) {
      torrent = parseMagnet(link);
    } else if (/^https?:/i.test(link)) {
      if (!await access) throw new UserError("Без доступа к этому сайту скачать торрент-файл нельзя.");
      torrent = await download(link);
    } else {
      throw new UserError("Это не magnet-ссылка и не ссылка на торрент-файл.");
    }
    await addTorrent(settings, torrent, action);
    notify(action.done, torrent.name || "Название появится в qBittorrent после получения данных.");
    watchNew();
  } catch (e) {
    flash("bad", 5000);
    notify("Торрент не добавлен", e instanceof UserError ? e.message : "Неожиданная ошибка: " + e.message);
  }
}

// .torrent скачивает браузер с вашим входом на сайт: сервер туда войти не может
async function download(link) {
  let bytes;
  try {
    const r = await fetch(link, { credentials: "include", signal: AbortSignal.timeout(25000) });
    if (!r.ok) throw new UserError(`Сайт не отдал торрент-файл (ошибка ${r.status}).`);
    if (Number(r.headers.get("content-length")) > MAX_SIZE) throw new UserError("Это не торрент-файл: он слишком большой.");
    bytes = new Uint8Array(await r.arrayBuffer());
  } catch (e) {
    if (e instanceof UserError) throw e;
    throw new UserError("Не удалось скачать торрент-файл с сайта. Попробуйте magnet-ссылку.");
  }
  const torrent = await parseTorrent(bytes);
  if (!torrent) throw new UserError("По ссылке открывается страница, а не торрент-файл. Нажмите правой кнопкой на саму кнопку скачивания; возможно, нужно войти на сайт.");
  return torrent;
}

function notify(title, message) {
  chrome.notifications.create({ type: "basic", iconUrl: chrome.runtime.getURL("icons/128.png"), title, message });
}
```

## watch.js

```js
// Слежение за торрентами в фоне. Часто (раз в 2 с), пока что-то качается или передаётся; раз в минуту, если торрент
// ждёт раздающих или роутер недоступен; когда следить не за чем, запросов к серверу нет совсем.
import { UserError, call, getSettings } from "./api.js";
import { describe, title } from "./status.js";
import { flash, setIcon } from "./icon.js";

const DAY = 24 * 3600 * 1000;
let running = null, timer = null, until = 0;

chrome.runtime.onStartup.addListener(watch);
chrome.alarms.onAlarm.addListener(watch);
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (message.type === "status") tick().then(reply);
  else if (message.type === "clear") Promise.resolve(running).then(() => chrome.storage.session.set({ gone: [] })).then(() => reply(true));
  else return;
  return true;   // ответ придёт позже
});

export function watch() { tick(); }

// Торрент только что отправлен: в списке qBittorrent он появляется не сразу, поэтому 20 секунд следим в любом случае
export function watchNew() { until = Date.now() + 20000; tick(); }

function tick() {
  running ??= check().finally(() => { running = null; });
  return running;
}

function plan(mode) {
  clearTimeout(timer);
  // Будильник поднимет фоновую часть, если Chrome её усыпит
  if (mode === "stop") chrome.alarms.clear("watch");
  else chrome.alarms.create("watch", { periodInMinutes: 1 });
  if (mode === "fast") timer = setTimeout(tick, 2000);
}

async function check() {
  try {
    const s = await getSettings();
    const r = await call(s, "/api/v2/torrents/info?sort=added_on&reverse=true&limit=50");
    if (!r.ok) throw new UserError(`qBittorrent ответил ошибкой ${r.status}.`);
    const raw = await r.json();
    const torrents = raw.map(t => ({ hash: t.hash, name: title(t), size: t.size, ...describe(t) }));
    const gone = await remember(raw, torrents);
    showOnIcon(raw, torrents);
    return { torrents, gone };
  } catch (e) {
    const known = e instanceof UserError;
    const stop = known && /логин|Сначала/.test(e.message);
    setIcon("idle", undefined, known ? e.message : undefined);
    plan(stop || !(await chrome.alarms.get("watch")) ? "stop" : "slow");
    const { gone = [] } = await chrome.storage.session.get("gone");
    return { torrents: [], gone, error: known ? e.message : "Ошибка: " + e.message, stop };
  }
}

// После отправки торрент сразу исчезает из qBittorrent. Если перед этим он передавался на роутер, значит, ушёл туда:
// сервер удаляет торрент только после проверки всех файлов.
async function remember(raw, torrents) {
  const { seen = {}, gone = [] } = await chrome.storage.session.get(["seen", "gone"]);
  const now = {};
  let finished = false;
  torrents.forEach((t, i) => {
    now[t.hash] = { name: t.name, size: t.size, kind: t.kind };
    // Скачался и остаётся на сервере: это тоже «готово»
    if (seen[t.hash]?.kind === "load" && raw[i].progress === 1 && t.stays) finished = true;
  });
  for (const [hash, t] of Object.entries(seen)) {
    if (now[hash] || t.kind !== "nas") continue;
    gone.unshift({ name: t.name, size: t.size, at: Date.now() });
    finished = true;
  }
  const recent = gone.filter(g => Date.now() - g.at < DAY).slice(0, 5);
  await chrome.storage.session.set({ seen: now, gone: recent });
  if (finished) flash("done", 4000);
  return recent;
}

function showOnIcon(raw, torrents) {
  // Торрент без раздающих может ждать днями: анимируем только первые 3 минуты
  const waiting = (t) => Date.now() / 1000 - t.added_on < 180;
  const load = raw.filter((t, i) => torrents[i].kind === "load" && (/^(downloading|forcedDL)$/.test(t.state) || waiting(t)));
  const nas = torrents.find(t => t.kind === "nas");
  const bad = torrents.find(t => t.kind === "bad");
  if (load.length) {
    const size = load.reduce((n, t) => n + Math.max(t.size, 0), 0);
    const percent = size ? Math.floor(load.reduce((n, t) => n + Math.max(t.size, 0) * t.progress, 0) / size * 100) : undefined;
    setIcon("load", percent, "Скачивается на сервер" + (percent === undefined ? "" : ` ${percent}%`));
  } else if (nas) setIcon("nas", nas.percent, `Передаётся на роутер ${nas.percent}%`);
  else if (bad) setIcon("bad", undefined, `${bad.name}: ${bad.label}`);
  else setIcon("idle");

  if (Date.now() < until || load.length || nas || torrents.some(t => t.soon)) plan("fast");
  else plan(bad || raw.some(t => t.progress < 1 && !/^(paused|stopped)/.test(t.state)) ? "slow" : "stop");
}
```

## icon.js

```js
// Живой значок в панели Chrome: загрузка на сервер, передача на роутер, готово, ошибка
const COLORS = { load: "#0f766e", nas: "#c2570c", done: "#15803d", bad: "#b91c1c" };
const BADGE = { load: "#0b4f4a", nas: "#7c2d12" };
const FRAME = 120, LOOP = 1500;   // мс: шаг и длина одного движения
const TITLE = "Торрент на сервер";

function draw(kind, p, size) {
  const c = new OffscreenCanvas(size, size).getContext("2d");
  c.scale(size, size);
  c.fillStyle = COLORS[kind];
  c.beginPath(); c.roundRect(.03, .03, .94, .94, .22); c.fill(); c.clip();
  c.fillStyle = c.strokeStyle = "#fff";
  c.lineCap = c.lineJoin = "round";
  const bar = (...r) => { c.beginPath(); c.roundRect(...r); c.fill(); };
  const move = -.3 + 1.3 * (p < .5 ? 2 * p * p : 1 - (2 - 2 * p) ** 2 / 2);
  const arrow = () => {
    bar(-.055, -.24, .11, .28, .03);
    c.beginPath(); c.moveTo(-.21, 0); c.lineTo(.21, 0); c.lineTo(0, .22); c.closePath(); c.fill();
  };
  if (kind === "load") {
    bar(.2, .74, .6, .11, .055);
    c.beginPath(); c.rect(0, 0, 1, .7); c.clip();
    c.translate(.5, move); arrow();
  } else if (kind === "nas") {
    bar(.74, .2, .11, .6, .055);
    c.beginPath(); c.rect(0, 0, .7, 1); c.clip();
    c.translate(move, .5); c.rotate(-Math.PI / 2); arrow();
  } else if (kind === "done") {
    const a = Math.min(1, p / .4), b = Math.max(0, (p - .4) / .6);
    c.lineWidth = .12; c.beginPath(); c.moveTo(.27, .53); c.lineTo(.27 + .17 * a, .53 + .16 * a);
    if (b) c.lineTo(.44 + .31 * b, .69 - .35 * b);
    c.stroke();
  } else {
    bar(.43, .2, .14, .38, .07);
    c.beginPath(); c.arc(.5, .73, .08, 0, 7); c.fill();
  }
  return c.getImageData(0, 0, size, size);
}

let state = { kind: "" }, flashed = null, timer = null, started = 0, showPercent = true;

chrome.storage.local.get("percent").then(s => { showPercent = s.percent !== false; badge(); });
chrome.storage.onChanged.addListener((changes, area) => {
  if (area === "local" && changes.percent) { showPercent = changes.percent.newValue !== false; badge(); }
});

function badge() {
  const { kind, percent } = flashed ?? state;
  const text = showPercent && BADGE[kind] && percent !== undefined ? percent + "%" : "";
  chrome.action.setBadgeText({ text });
  if (text) {
    chrome.action.setBadgeBackgroundColor({ color: BADGE[kind] });
    chrome.action.setBadgeTextColor({ color: "#ffffff" });
  }
}

function render() {
  clearTimeout(timer);
  const { kind } = flashed ?? state;
  if (kind === "idle" || !kind) {
    chrome.action.setIcon({ path: { 16: "icons/16.png", 32: "icons/32.png" } });
    return;
  }
  const t = Date.now() - started;
  const p = kind === "done" ? Math.min(1, t / 600) : (t % LOOP) / LOOP;
  chrome.action.setIcon({ imageData: { 16: draw(kind, p, 16), 32: draw(kind, p, 32) } });
  if (kind === "load" || kind === "nas" || (kind === "done" && p < 1)) timer = setTimeout(render, FRAME);
}

function restart(before) {
  badge();
  if ((flashed ?? state).kind !== before) { started = Date.now(); render(); }
}

// kind: idle | load | nas | bad; label - подсказка при наведении
export function setIcon(kind, percent, label) {
  const before = (flashed ?? state).kind;
  state = { kind, percent };
  chrome.action.setTitle({ title: label ? `${TITLE}\n${label}` : TITLE });
  restart(before);
}

// Ненадолго показать «готово» или ошибку, потом вернуть текущее состояние
export function flash(kind, ms) {
  const before = (flashed ?? state).kind, mine = { kind };
  flashed = mine;
  restart(before);
  setTimeout(() => { if (flashed === mine) { flashed = null; restart(kind); } }, ms);
}
```

## status.js

```js
// Состояние торрента словами: общее для окна и значка.
// Ход передачи на роутер сервер (qbittorrent-nas.py) пишет во временную метку торрента: «NAS: 45% · 6.6 МБ/с».
import { SKIP_CATEGORY } from "./api.js";
import { realName } from "./torrent.js";

export function size(n) {
  for (const [unit, k] of [["ГБ", 2 ** 30], ["МБ", 2 ** 20], ["КБ", 2 ** 10]]) {
    if (n >= k) return (n / k).toFixed(1).replace(".", ",") + " " + unit;
  }
  return n + " Б";
}

function left(sec) {
  if (sec >= 8640000 || sec < 0) return "";   // qBittorrent так обозначает «неизвестно»
  if (sec < 60) return "меньше минуты";
  if (sec < 3600) return Math.round(sec / 60) + " мин";
  return Math.floor(sec / 3600) + " ч " + Math.round(sec % 3600 / 60) + " мин";
}

// Имя, как на флешке: папка или файл. Имя торрента из magnet-ссылки бывает адресом трекера
export function title(t) {
  const trim = (p) => (p || "").replace(/[\\/]+$/, "");
  const path = trim(t.content_path);
  if (path && path !== trim(t.save_path) && path !== trim(t.download_path)) return path.split(/[\\/]/).pop().replace(/\.!qB$/, "");
  return realName(t.name) || "Название пока неизвестно";
}

// → { kind, label, right, percent, stays: остаётся на сервере, soon: вот-вот уйдёт на роутер }
export function describe(t) {
  const tags = (t.tags || "").split(",").map(s => s.trim());
  const nas = tags.find(s => s.startsWith("NAS: "))?.slice(5);
  const percent = Math.floor(t.progress * 100);
  const st = t.state;

  if (nas) {
    const p = /^(\d+)%(?: · (.+))?$/.exec(nas);
    if (p) return { kind: "nas", label: `На роутер ${p[1]}%`, right: [p[2]?.replace(".", ","), size(t.size)].filter(Boolean).join(" · "), percent: Number(p[1]) };
    return { kind: "bad", label: "На роутер: " + nas, right: size(t.size) };
  }
  if (st === "error" || st === "missingFiles") return { kind: "bad", label: st === "error" ? "Ошибка" : "Нет файлов на сервере", right: "" };
  if (st === "moving") return { kind: "idle", label: "Перемещается", right: size(t.size) };
  if (st.startsWith("checking")) return { kind: "idle", label: "Проверяется", right: size(t.size), percent };
  if (t.progress < 1) {
    if (/metaDL/i.test(st)) return { kind: "load", label: "Получаю данные о торренте", right: `пиров: ${t.num_leechs + t.num_seeds}` };
    if (st === "pausedDL" || st === "stoppedDL") return { kind: "idle", label: `Не запущен, ${percent}%`, right: size(t.size), percent };
    if (st === "queuedDL") return { kind: "idle", label: `В очереди, ${percent}%`, right: size(t.size), percent };
    if (st === "stalledDL") return { kind: "load", label: `Ждёт раздающих, ${percent}%`, right: size(t.size), percent };
    return { kind: "load", label: `Скачивается ${percent}%`, right: [size(t.dlspeed) + "/с", left(t.eta)].filter(Boolean).join(" · "), percent };
  }
  if (tags.includes("nas-sent")) return { kind: "ok", label: "На флешке роутера, копия на сервере", right: size(t.size) };
  if (t.category === SKIP_CATEGORY || tags.includes("nas-skip")) return { kind: "ok", label: "Скачан, остаётся на сервере", right: size(t.size), stays: true };
  // Отправка начинается сразу; если за 15 минут не началась, она, возможно, выключена
  const fresh = Date.now() / 1000 - t.completion_on < 900;
  return { kind: "ok", label: fresh ? "Скачан, ждёт отправки на роутер" : "Скачан", right: size(t.size), soon: fresh };
}
```

## api.js

```js
// Связь с qBittorrent (веб-API). Логин и пароль берутся из настроек расширения и уходят только на ваш сервер.

export const SKIP_CATEGORY = "без NAS";   // та же категория, что в qbittorrent.sh (NAS_SKIP_CAT)

export class UserError extends Error {}

export function normalizeUrl(text) {
  let s = text.trim();
  if (!s) throw new UserError("Введите адрес qBittorrent.");
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(s)) s = "https://" + s;
  let u;
  try { u = new URL(s); } catch { throw new UserError("Адрес записан неверно. Пример: https://мой-домен:8080"); }
  if (u.protocol !== "https:" && u.protocol !== "http:") throw new UserError("Адрес должен начинаться с https:// или http://");
  return u.origin + u.pathname.replace(/\/+$/, "");
}

export function originPattern(url) {
  const u = new URL(url);
  return `${u.protocol}//${u.hostname}/*`;
}

export async function getSettings() {
  const s = await chrome.storage.local.get(["url", "user", "pass"]);
  if (!s.url) throw new UserError("Сначала укажите адрес сервера, логин и пароль: нажмите «Настройки» в окне расширения.");
  return s;
}

// qBittorrent отклоняет запросы с чужим заголовком Origin (защита от подделки запросов). Расширение убирает
// этот заголовок только у СВОИХ запросов и только к вашему серверу; защиту в qBittorrent отключать не нужно.
export async function setHeaderRule(url) {
  await chrome.declarativeNetRequest.updateDynamicRules({
    removeRuleIds: [1],
    addRules: [{
      id: 1,
      condition: {
        urlFilter: "|" + new URL(url).origin + "/",
        initiatorDomains: [chrome.runtime.id],
        resourceTypes: ["xmlhttprequest"]
      },
      action: {
        type: "modifyHeaders",
        requestHeaders: [{ header: "origin", operation: "remove" }, { header: "referer", operation: "remove" }]
      }
    }]
  });
}

async function send(s, path, options = {}) {
  try {
    return await fetch(s.url + path, { credentials: "include", cache: "no-store", signal: AbortSignal.timeout(20000), ...options });
  } catch (e) {
    if (e.name === "TimeoutError") throw new UserError("Сервер не ответил за 20 секунд.");
    throw new UserError("Нет связи с сервером. Проверьте адрес и порт, работает ли qBittorrent и действует ли сертификат.");
  }
}

class WrongPassword extends UserError {}

// credentials: "omit" - проверка пароля без текущей сессии: вошедшему в браузере qBittorrent ответил бы «Ok.» на любой пароль
export async function login(s, credentials = "include") {
  const r = await send(s, "/api/v2/auth/login", {
    method: "POST",
    credentials,
    body: new URLSearchParams({ username: s.user, password: s.pass })
  });
  const text = (await r.text()).trim();
  if (r.status === 403) throw new UserError("qBittorrent временно заблокировал вход (слишком много неверных попыток). Подождите час.");
  if (r.status === 401 || text === "Fails.") throw new WrongPassword("Неверный логин или пароль. Исправьте их в настройках расширения.");
  if (!r.ok || (text !== "Ok." && text !== "")) throw new UserError("По этому адресу отвечает не qBittorrent. Проверьте адрес и порт.");
}

// Запрос с автоматическим входом, если сессия закончилась
export async function call(s, path, options) {
  let r = await send(s, path, options);
  if (r.status === 401 || r.status === 403) {
    if ((await chrome.storage.local.get("badLogin")).badLogin) throw new UserError("Неверный логин или пароль. Исправьте их в настройках расширения.");
    try {
      await login(s);
    } catch (e) {
      // Больше не пробуем с этим паролем: после 5 неверных входов qBittorrent блокирует адрес
      if (e instanceof WrongPassword) await chrome.storage.local.set({ badLogin: true });
      throw e;
    }
    r = await send(s, path, options);
    if (r.status === 401 || r.status === 403) throw new UserError("qBittorrent отклонил запрос. Проверьте адрес: он должен быть таким же, как в браузере.");
  }
  return r;
}

async function hasTorrent(s, hash) {
  if (!hash) return false;
  const r = await call(s, "/api/v2/torrents/info?hashes=" + hash);
  return r.ok && (await r.json()).length > 0;
}

// torrent: { magnet } или { file: Uint8Array }, плюс name и hash (если известны)
export async function addTorrent(s, torrent, { category, stopped }) {
  if (await hasTorrent(s, torrent.hash)) throw new UserError("Этот торрент уже есть на сервере.");
  const form = new FormData();
  if (torrent.magnet) form.set("urls", torrent.magnet);
  else form.set("torrents", new Blob([torrent.file], { type: "application/x-bittorrent" }), "file.torrent");
  if (category) form.set("category", category);
  form.set("stopped", String(stopped));   // qBittorrent 5
  form.set("paused", String(stopped));    // qBittorrent 4
  const r = await call(s, "/api/v2/torrents/add", { method: "POST", body: form });
  const text = (await r.text()).trim();
  if (r.status === 415) throw new UserError("qBittorrent считает этот торрент-файл повреждённым.");
  if (!r.ok || text === "Fails.") throw new UserError("qBittorrent не принял торрент (возможно, он уже добавлен).");
}
```

## torrent.js

```js
// Разбор magnet-ссылок и .torrent-файлов: имя и хеш (чтобы показать название и заметить повтор)

export function parseMagnet(link) {
  const p = new URLSearchParams(link.slice(link.indexOf("?") + 1));
  const hash = p.getAll("xt").map(x => /^urn:btih:([0-9a-f]{40})$/i.exec(x)?.[1]).find(Boolean);
  return { magnet: link, name: realName(p.get("dn")), hash: hash?.toLowerCase() };
}

// Некоторые трекеры пишут в magnet-ссылку вместо названия свой адрес (site.info): такое имя не показываем
export function realName(name) {
  return !name || /^(www\.)?[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,6}$/.test(name) && !/\.(mkv|avi|mp4|iso|zip|rar|exe|apk|pdf|epub|mp3|flac)$/i.test(name) ? "" : name;
}

// Возвращает null, если это не торрент-файл
export async function parseTorrent(bytes) {
  const utf8 = new TextDecoder();
  let pos = 0, info = null, name = "";

  const string = () => {
    let colon = pos;
    while (bytes[colon] >= 48 && bytes[colon] <= 57) colon++;
    if (colon === pos || bytes[colon] !== 58) throw new Error("bencode");
    const len = Number(utf8.decode(bytes.subarray(pos, colon)));
    pos = colon + 1 + len;
    if (pos > bytes.length) throw new Error("bencode");
    return bytes.subarray(colon + 1, pos);
  };
  const value = (depth, inInfo) => {
    const c = bytes[pos];
    if (depth > 50 || c === undefined) throw new Error("bencode");
    if (c === 105) {                       // i...e
      pos = bytes.indexOf(101, pos) + 1;
      if (pos === 0) throw new Error("bencode");
    } else if (c === 108) {                // l...e
      for (pos++; bytes[pos] !== 101;) value(depth + 1, false);
      pos++;
    } else if (c === 100) {                // d...e
      for (pos++; bytes[pos] !== 101;) {
        const key = utf8.decode(string());
        const start = pos;
        if (inInfo && (key === "name" || key === "name.utf-8") && bytes[pos] >= 48 && bytes[pos] <= 57) name = utf8.decode(string());
        else value(depth + 1, depth === 0 && key === "info");
        if (depth === 0 && key === "info") info = bytes.subarray(start, pos);
      }
      pos++;
    } else string();
  };

  try {
    if (bytes[0] !== 100) return null;
    value(0, false);
  } catch { return null; }
  if (!info) return null;
  const sha1 = new Uint8Array(await crypto.subtle.digest("SHA-1", info));
  return { file: bytes, name, hash: Array.from(sha1, b => b.toString(16).padStart(2, "0")).join("") };
}
```

## popup.html

```html
<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<title>Торрент на сервер</title>
<link rel="stylesheet" href="popup.css">
</head>
<body>
<header>
  <h1>Торренты</h1>
  <button type="button" id="open">qBittorrent</button>
  <button type="button" id="settings">Настройки</button>
</header>
<p id="message" role="status">Загружаю…</p>
<ul id="list"></ul>
<section id="history" hidden>
  <div class="bar-title"><h2>Уже на роутере</h2><button type="button" id="clear">Очистить</button></div>
  <ul id="gone"></ul>
</section>
<script type="module" src="popup.js"></script>
</body>
</html>
```

## popup.css

```css
:root { color-scheme: light dark; --bg: #f4f6f5; --card: #fff; --text: #17211d; --muted: #56635d; --line: #d5dcd8; --track: #dfe6e2; --load: #0f766e; --nas: #c2570c; --ok: #15803d; --bad: #b91c1c; }
@media (prefers-color-scheme: dark) { :root { --bg: #131917; --card: #1c2421; --text: #e8eeeb; --muted: #a3b1ab; --line: #323e39; --track: #33403a; --load: #2dd4bf; --nas: #fb923c; --ok: #4ade80; --bad: #fca5a5; } }
* { box-sizing: border-box; }
body { width: 380px; margin: 0; padding: 12px; background: var(--bg); color: var(--text); font: 14px/1.4 system-ui, sans-serif; }
header { display: flex; align-items: center; gap: 6px; margin-bottom: 10px; }
h1 { flex: 1; margin: 0; font-size: 16px; }
button { font: inherit; font-size: 13px; padding: 5px 9px; color: inherit; background: transparent; border: 1px solid var(--line); border-radius: 7px; cursor: pointer; }
:focus-visible { outline: 2px solid var(--load); outline-offset: 2px; }
#message { margin: 0; padding: 14px 4px; color: var(--muted); }
#message:empty { display: none; }
#message.bad { color: var(--bad); }
ul { list-style: none; margin: 0; padding: 0; display: grid; gap: 8px; }
li { padding: 10px 12px; background: var(--card); border: 1px solid var(--line); border-radius: 10px; }
.name { font-weight: 600; overflow: hidden; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow-wrap: anywhere; }
.bar { height: 6px; margin: 8px 0 6px; border-radius: 3px; background: var(--track); overflow: hidden; }
.bar i { display: block; height: 100%; border-radius: 3px; background: var(--load); transition: width .4s; }
.nas .bar i { background: var(--nas); }
.state { display: flex; justify-content: space-between; gap: 10px; color: var(--muted); font-variant-numeric: tabular-nums; }
.state b { font-weight: 600; color: var(--load); }
.nas .state b { color: var(--nas); }
.ok .state b { color: var(--ok); }
.bad .state b { color: var(--bad); }
.idle .state b { color: var(--muted); }
.state span { white-space: nowrap; }
@media (prefers-reduced-motion: reduce) { .bar i { transition: none; } }
.bar-title { display: flex; align-items: center; justify-content: space-between; margin: 14px 0 8px; }
h2 { margin: 0; font-size: 14px; }
[hidden] { display: none; }
```

## popup.js

```js
// Окно по клику на значок. Данные готовит фоновая часть (watch.js), здесь только показ.
import { size } from "./status.js";

const $ = (id) => document.getElementById(id);

$("settings").addEventListener("click", () => chrome.runtime.openOptionsPage());
$("open").addEventListener("click", async () => {
  const { url } = await chrome.storage.local.get("url");
  if (url) chrome.tabs.create({ url }); else chrome.runtime.openOptionsPage();
});
$("clear").addEventListener("click", async () => {
  await chrome.runtime.sendMessage({ type: "clear" });
  show({ torrents: last, gone: [] });
});

function row(name, d) {
  const li = document.createElement("li");
  li.className = d.kind;
  const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text) e.textContent = text; return e; };
  const head = el("div", "name", name);
  head.title = name;
  li.append(head);
  if (d.percent !== undefined) {
    const bar = el("div", "bar"), fill = el("i");
    fill.style.width = d.percent + "%";
    bar.append(fill);
    li.append(bar);
  }
  const state = el("div", "state");
  state.append(el("b", "", d.label), el("span", "", d.right));
  li.append(state);
  return li;
}

let last = [];

function show({ torrents, gone, error }) {
  last = torrents;
  $("list").replaceChildren(...torrents.map(t => row(t.name, t)));
  $("gone").replaceChildren(...gone.map(g => row(g.name, { kind: "ok", label: "✓ Передан на роутер", right: size(g.size) })));
  $("history").hidden = !gone.length;
  $("message").className = error ? "bad" : "";
  $("message").textContent = error || (torrents.length + gone.length ? "" : "Сейчас ничего не скачивается.");
}

(async function loop() {
  const data = await chrome.runtime.sendMessage({ type: "status" });
  show(data);
  if (!data.stop) setTimeout(loop, 1500);
})();
```

## options.html

```html
<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width">
<title>Торрент на сервер: настройки</title>
<link rel="stylesheet" href="options.css">
</head>
<body>
<main>
  <header><img src="icons/48.png" alt="" width="40" height="40"><h1>Торрент на сервер</h1></header>
  <form id="form">
    <label for="url">Адрес qBittorrent</label>
    <input id="url" type="text" inputmode="url" placeholder="https://мой-домен:8080" autocomplete="off" spellcheck="false" required>
    <p class="hint">Тот же адрес, по которому вы открываете qBittorrent в браузере. На сервере его показывает qbittorrent.sh, <span class="nb">пункт 3 → 5</span>.</p>
    <p class="warn" id="http" hidden>Адрес без https: логин и пароль пойдут по сети открытым текстом. Включить HTTPS: qbittorrent.sh, <span class="nb">пункт 3 → 7</span>.</p>
    <label for="user">Логин</label>
    <input id="user" type="text" autocomplete="off" spellcheck="false" required>
    <label for="pass">Пароль</label>
    <div class="row"><input id="pass" type="password" autocomplete="off" required><button type="button" id="show">Показать</button></div>
    <p class="hint">Хранится только в этом Chrome, без шифрования, и отправляется только на ваш сервер.</p>
    <button id="save" type="submit">Проверить и сохранить</button>
    <p id="status" role="status"></p>
  </form>
  <section>
    <h2>Значок</h2>
    <label class="check"><input type="checkbox" id="percent"> Показывать проценты на значке</label>
    <p>Без галочки процент виден, если навести мышку на значок.</p>
  </section>
  <section>
    <h2>Как пользоваться</h2>
    <p>Правая кнопка мыши по magnet-ссылке или по ссылке на торрент-файл → «Торрент на сервер».</p>
    <p>Нажмите на значок расширения, чтобы увидеть, что скачивается и что передаётся на роутер.</p>
  </section>
</main>
<script type="module" src="options.js"></script>
</body>
</html>
```

## options.css

```css
:root { color-scheme: light dark; --bg: #f4f6f5; --card: #fff; --text: #17211d; --muted: #56635d; --line: #c9d2cd; --accent: #0f766e; --ok: #15803d; --bad: #b91c1c; --warn-bg: #fef3c7; --warn: #78350f; }
@media (prefers-color-scheme: dark) { :root { --bg: #131917; --card: #1c2421; --text: #e8eeeb; --muted: #a3b1ab; --line: #3b4843; --accent: #0f766e; --ok: #4ade80; --bad: #fca5a5; --warn-bg: #45330b; --warn: #fde68a; } }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--text); font: 16px/1.5 system-ui, sans-serif; }
main { max-width: 520px; margin: 40px auto; padding: 0 16px; }
header { display: flex; align-items: center; gap: 12px; margin-bottom: 20px; }
h1 { font-size: 24px; margin: 0; }
h2 { font-size: 17px; margin: 28px 0 4px; }
section p { margin: 0; color: var(--muted); }
form { background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 20px; }
label { display: block; font-weight: 600; margin: 16px 0 6px; }
label:first-child { margin-top: 0; }
input { width: 100%; padding: 10px 12px; font: inherit; color: inherit; background: var(--bg); border: 1px solid var(--line); border-radius: 8px; }
:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
.row { display: flex; gap: 8px; }
button { font: inherit; padding: 10px 14px; border-radius: 8px; border: 1px solid var(--line); background: transparent; color: inherit; cursor: pointer; }
#save { width: 100%; margin-top: 20px; background: var(--accent); border-color: var(--accent); color: #fff; font-weight: 600; }
#save:disabled { opacity: .6; cursor: wait; }
.hint { margin: 6px 0 0; font-size: 14px; color: var(--muted); }
.warn { margin: 10px 0 0; padding: 10px 12px; font-size: 14px; border-radius: 8px; background: var(--warn-bg); color: var(--warn); }
#status { margin: 14px 0 0; font-weight: 600; }
#status:empty { display: none; }
#status.ok { color: var(--ok); }
#status.bad { color: var(--bad); }
.nb { white-space: nowrap; }
.check { display: flex; align-items: center; gap: 10px; margin: 6px 0; cursor: pointer; }
.check input { width: 18px; height: 18px; accent-color: var(--accent); }
```

## options.js

```js
import { UserError, call, login, normalizeUrl, originPattern, setHeaderRule } from "./api.js";

const $ = (id) => document.getElementById(id);
const saved = await chrome.storage.local.get(["url", "user", "pass"]);
$("url").value = saved.url ?? "";
$("user").value = saved.user ?? "";
$("pass").value = saved.pass ?? "";

const checkHttp = () => { $("http").hidden = !/^\s*http:\/\//i.test($("url").value); };
$("url").addEventListener("input", checkHttp);
checkHttp();

$("show").addEventListener("click", () => {
  const hidden = $("pass").type === "password";
  $("pass").type = hidden ? "text" : "password";
  $("show").textContent = hidden ? "Скрыть" : "Показать";
});

// Сохраняется сразу, без проверки подключения
$("percent").checked = (await chrome.storage.local.get("percent")).percent !== false;
$("percent").addEventListener("change", () => chrome.storage.local.set({ percent: $("percent").checked }));

function status(text, kind = "") {
  $("status").textContent = text;
  $("status").className = kind;
}

$("form").addEventListener("submit", async (event) => {
  event.preventDefault();
  $("save").disabled = true;
  status("Проверяю…");
  try {
    const s = { url: normalizeUrl($("url").value), user: $("user").value.trim(), pass: $("pass").value };
    if (!await chrome.permissions.request({ origins: [originPattern(s.url)] })) throw new UserError("Без доступа к вашему серверу расширение работать не сможет.");
    await setHeaderRule(s.url);
    await login(s, "omit");
    await chrome.storage.local.set({ badLogin: false });
    const version = (await (await call(s, "/api/v2/app/version")).text()).trim();
    await chrome.storage.local.set(s);
    $("url").value = s.url;
    checkHttp();
    status(`Готово. Связь есть, qBittorrent ${version}. Настройки сохранены.`, "ok");
  } catch (e) {
    // Правило для заголовков возвращаем к рабочему адресу, если он был
    const { url } = await chrome.storage.local.get("url");
    if (url) await setHeaderRule(url).catch(() => {});
    status(e instanceof UserError ? e.message : "Ошибка: " + e.message, "bad");
  } finally {
    $("save").disabled = false;
  }
});
```
