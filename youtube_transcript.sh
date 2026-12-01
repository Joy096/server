#!/bin/bash
# youtube_transcript.sh: сайт «YouTube → текст с таймкодами» (по готовым субтитрам видео, без ИИ).
#
# Запуск:
#   wget -O youtube_transcript.sh https://raw.githubusercontent.com/Joy096/server/refs/heads/main/youtube_transcript.sh && sudo bash youtube_transcript.sh
#
# Весь сайт (сервер на Python и страница) лежит внутри этого файла и ставится в /opt/yt-transcript.
# HTTPS сайт отдаёт сам, без nginx: сертификат берётся из /root/my_cert (его выпускает ssl.sh).

APP="yt-transcript"
DIR="/opt/$APP"
ENV_FILE="/etc/$APP.env"
UNIT="/etc/systemd/system/$APP.service"
CERT_ROOT="/root/my_cert"   # сюда ssl.sh кладёт сертификаты: /root/my_cert/<домен>/fullchain.pem и private.key
SSL_SCRIPT_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/ssl.sh"
DEFAULT_PORT=8000

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# Проверка запуска от root
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}❌ Ошибка: Этот скрипт должен выполняться от root!${NC}"
    echo "ℹ️ Пожалуйста, переключитесь на root ('su -' или 'sudo -i') и запустите заново."
    exit 1
fi

# ---------------------------------------------------------------- вспомогательные функции

# Значение настройки из /etc/yt-transcript.env (пусто, если нет)
kv() {
    [[ -f "$ENV_FILE" ]] && grep -m1 "^$1=" "$ENV_FILE" | cut -d= -f2-
    return 0
}

# Записывает настройку (заменяет строку или добавляет новую)
set_kv() {
    local tmp
    tmp=$(mktemp)
    [[ -f "$ENV_FILE" ]] || : > "$ENV_FILE"
    K="$1" V="$2" awk -F= 'BEGIN{k=ENVIRON["K"]; v=ENVIRON["V"]}
        $1==k {print k "=" v; f=1; next} {print}
        END {if (!f) print k "=" v}' "$ENV_FILE" > "$tmp"
    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"
    chmod 600 "$ENV_FILE"
}

# Записывает настройку, только если её ещё нет (повторная установка не затирает ваши значения)
ensure_kv() {
    grep -q "^$1=" "$ENV_FILE" 2>/dev/null || set_kv "$1" "$2"
}

# Вопрос с ответом y/N (Enter = нет)
ask_no() {
    local a
    read -rp "$1 [y/N, Enter = N (нет)]: " a || exit 0
    [[ "$a" =~ ^[YyДд]$ ]]
}

have_systemd() { [[ -d /run/systemd/system ]]; }
installed()    { [[ -f "$UNIT" ]]; }
is_active()    { have_systemd && systemctl is-active -q "$APP"; }
port_busy()    { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
pub_ip()       { curl -fsS -m 8 https://api.ipify.org 2>/dev/null; }
cert_ok()      { [[ -s "$CERT_ROOT/$1/fullchain.pem" && -s "$CERT_ROOT/$1/private.key" ]]; }

# Адрес сайта для локальных проверок: https, если сайт сейчас отвечает по HTTPS, иначе http
local_base() {
    local p d
    p=$(kv PORT); d=$(kv DOMAIN)
    if [[ -n "$d" ]] && curl -ks -o /dev/null -m 5 "https://127.0.0.1:$p/"; then
        echo "https://127.0.0.1:$p"
    else
        echo "http://127.0.0.1:$p"
    fi
}

# Адрес сайта для браузера
site_url() {
    local p d
    p=$(kv PORT); d=$(kv DOMAIN)
    if [[ -n "$d" ]] && cert_ok "$d"; then
        echo "https://$d:$p"
    else
        echo "http://$(pub_ip || echo IP-сервера):$p"
    fi
}

# Ждёт, пока сайт начнёт отвечать (до 25 секунд)
wait_up() {
    local i
    for i in $(seq 1 25); do
        curl -ks -o /dev/null -m 3 "$(local_base)/" && return 0
        sleep 1
    done
    return 1
}

# Проверяет, отдаёт ли YouTube субтитры этому серверу (тестовое видео)
youtube_check() {
    local code
    code=$(curl -ks -o /dev/null -w '%{http_code}' -m 45 "$(local_base)/api/transcript?url=dQw4w9WgXcQ&lang=en")
    case "$code" in
        200) echo -e "${GREEN}✅ YouTube отвечает, субтитры получены: всё работает.${NC}" ;;
        404) echo -e "${GREEN}✅ YouTube отвечает (у тестового видео нет нужных субтитров). Проверьте на своём видео.${NC}" ;;
        503) echo -e "${YELLOW}⚠️ YouTube блокирует IP этого сервера. Подключите прокси: пункт 3 меню.${NC}" ;;
        *)   echo -e "${YELLOW}⚠️ Тест YouTube вернул код ${code}. Подробности: journalctl -u $APP -n 30${NC}" ;;
    esac
}

# Открывает порт сайта на самом сервере и запоминает, если правило добавил этот скрипт.
# Порт в Security List / NSG Oracle Cloud нужно открыть вручную.
open_port() {
    local p="$1"
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        if ufw status | grep -qE "^${p}(/tcp)?[[:space:]]+ALLOW"; then
            echo "ℹ️ Порт $p уже открыт в ufw."
        elif ufw allow "${p}/tcp" >/dev/null 2>&1; then
            set_kv UFW_PORT "$p"
            echo "✅ Порт $p/tcp открыт в ufw."
        fi
    elif command -v iptables &>/dev/null && iptables -S INPUT 2>/dev/null | grep -Eq 'REJECT|-P INPUT DROP'; then
        if ! iptables -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null; then
            iptables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT && set_kv IPT_PORT "$p"
            command -v netfilter-persistent &>/dev/null && netfilter-persistent save >/dev/null 2>&1
            echo "✅ Порт $p/tcp открыт в iptables."
        fi
    fi
}

# Закрывает порт, только если его открывал этот скрипт
close_port() {
    local p
    p=$(kv UFW_PORT)
    if [[ -n "$p" ]] && command -v ufw &>/dev/null; then
        ufw delete allow "${p}/tcp" >/dev/null 2>&1 && echo "✅ Правило ufw для порта $p удалено."
    fi
    p=$(kv IPT_PORT)
    if [[ -n "$p" ]] && command -v iptables &>/dev/null; then
        iptables -D INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null
        command -v netfilter-persistent &>/dev/null && netfilter-persistent save >/dev/null 2>&1
        echo "✅ Правило iptables для порта $p удалено."
    fi
}

# ---------------------------------------------------------------- установка и обновление

install_site() {
    echo -e "\n${YELLOW}=== Установка или обновление сайта ===${NC}"
    command -v apt-get &>/dev/null || { echo -e "${RED}❌ Нужна Debian или Ubuntu (apt-get).${NC}"; return 1; }
    have_systemd || { echo -e "${RED}❌ Не найден systemd: служба не будет работать.${NC}"; return 1; }
    . /etc/os-release 2>/dev/null
    echo "ℹ️ Сервер: ${PRETTY_NAME:-?}, $(uname -m), ядер: $(nproc), память: $(free -m | awk '/^Mem:/{print $2}') МБ, свободно на диске: $(df -h / | awk 'NR==2{print $4}')"

    # Порт спрашиваем только при первой установке
    local port
    port=$(kv PORT)
    if [[ -z "$port" ]]; then
        while true; do
            read -rp "Порт сайта [Enter = $DEFAULT_PORT]: " port || return 1
            port=${port:-$DEFAULT_PORT}
            if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
                echo -e "${RED}❌ Введите число от 1024 до 65535.${NC}"; continue
            fi
            if port_busy "$port"; then
                echo -e "${RED}❌ Порт $port занят другой программой. Выберите другой.${NC}"; continue
            fi
            break
        done
    fi

    # Пакеты (ставим только недостающие; при удалении их не трогаем)
    local need=()
    command -v python3 &>/dev/null || need+=(python3)
    python3 -c 'import ensurepip, venv' 2>/dev/null || need+=(python3-venv)
    command -v curl &>/dev/null || need+=(curl)
    if [[ ${#need[@]} -gt 0 ]]; then
        echo "Ставлю пакеты: ${need[*]}"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq && apt-get install -y -qq "${need[@]}" || { echo -e "${RED}❌ Не удалось поставить пакеты.${NC}"; return 1; }
    fi

    echo "Копирую файлы сайта в $DIR..."
    mkdir -p "$DIR/static"
    cat > "$DIR/requirements.txt" <<'REQ_EOF'
fastapi
uvicorn
youtube-transcript-api>=1.2.5
REQ_EOF
    cat > "$DIR/app.py" <<'APP_EOF'
"""YouTube -> транскрипция из готовых субтитров (без ИИ, без Whisper)."""
from __future__ import annotations

import os
import re
import time
from collections import defaultdict, deque
from pathlib import Path

import requests
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse
from youtube_transcript_api import (
    AgeRestricted, InvalidVideoId, IpBlocked, NoTranscriptFound, RequestBlocked,
    TranscriptsDisabled, VideoUnavailable, VideoUnplayable, YouTubeTranscriptApi,
    YouTubeTranscriptApiException,
)
from youtube_transcript_api.proxies import GenericProxyConfig

DEFAULT_LANG = os.getenv("DEFAULT_LANG", "de")
PROXY_URL = os.getenv("PROXY_URL", "")  # http://user:pass@host:port, если YouTube блокирует IP сервера
RATE_PER_MIN = int(os.getenv("RATE_PER_MIN", "20"))
CACHE_TTL = 3600

api = YouTubeTranscriptApi(
    proxy_config=GenericProxyConfig(http_url=PROXY_URL, https_url=PROXY_URL) if PROXY_URL else None
)
app = FastAPI(title="YouTube transcript")

ID_RE = re.compile(r"(?:v=|youtu\.be/|/shorts/|/embed/|/live/|/v/)([\w-]{11})")
ERRORS = [  # (исключения, HTTP-код, сообщение)
    ((InvalidVideoId,), 400, "Не удалось распознать ссылку на видео."),
    ((TranscriptsDisabled,), 404, "У этого видео субтитры отключены или отсутствуют."),
    ((NoTranscriptFound,), 404, "Для этого видео нет субтитров на нужном языке."),
    ((AgeRestricted,), 403, "Видео с ограничением по возрасту: без входа в аккаунт субтитры недоступны."),
    ((VideoUnavailable, VideoUnplayable), 404, "Видео недоступно (удалено, закрыто или заблокировано в регионе)."),
    ((RequestBlocked, IpBlocked), 503, "YouTube заблокировал запросы с IP сервера. Нужен прокси (PROXY_URL)."),
]

_hits: dict[str, deque] = defaultdict(deque)
_cache: dict[tuple, tuple[float, dict]] = {}


def video_id(url: str) -> str:
    url = url.strip()
    if re.fullmatch(r"[\w-]{11}", url):
        return url
    m = ID_RE.search(url)
    if not m:
        raise HTTPException(400, ERRORS[0][2])
    return m.group(1)


def check_rate(ip: str) -> None:
    q, now = _hits[ip], time.time()
    while q and q[0] < now - 60:
        q.popleft()
    if len(q) >= RATE_PER_MIN:
        raise HTTPException(429, "Слишком много запросов, подождите минуту.")
    q.append(now)


def pick(transcripts: list, want: str):
    """Ручные субтитры нужного языка > автоматические нужного > любые ручные > любые автоматические."""
    base = want.split("-")[0]
    return min(transcripts, key=lambda t: (
        t.language_code != want, t.language_code.split("-")[0] != base, t.is_generated))


@app.get("/api/transcript")
def transcript(request: Request, url: str, lang: str = ""):
    check_rate(request.headers.get("x-real-ip") or (request.client.host if request.client else "?"))
    vid = video_id(url)
    key = (vid, lang)
    hit = _cache.get(key)
    if hit and time.time() - hit[0] < CACHE_TTL:
        return hit[1]
    try:
        available = list(api.list(vid))
        if not available:
            raise TranscriptsDisabled(vid)
        chosen = pick(available, lang or DEFAULT_LANG)
        segments = [
            {"start": round(s.start, 2), "dur": round(s.duration, 2), "text": " ".join(s.text.split())}
            for s in chosen.fetch()
        ]
    except HTTPException:
        raise
    except YouTubeTranscriptApiException as e:
        for classes, status, msg in ERRORS:
            if isinstance(e, classes):
                raise HTTPException(status, msg)
        raise HTTPException(502, "Не удалось получить субтитры от YouTube.")
    except requests.RequestException:
        raise HTTPException(502, "Не удалось связаться с YouTube. Проверьте интернет на сервере или прокси.")
    result = {
        "video_id": vid,
        "selected": chosen.language_code,
        "languages": [{"code": t.language_code, "name": t.language, "generated": t.is_generated} for t in available],
        "segments": segments,
    }
    if len(_cache) > 200:
        _cache.clear()
    _cache[key] = (time.time(), result)
    return result


@app.get("/")
def index():
    return FileResponse(Path(__file__).parent / "static" / "index.html")
APP_EOF
    cat > "$DIR/static/index.html" <<'HTML_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>YouTube → текст с таймкодами</title>
<link rel="icon" href="data:,">
<style>
  :root { --bg:#f6f7f9; --card:#fff; --text:#1c2024; --muted:#667085; --line:#e3e6ea; --accent:#2457d6; --accent-text:#fff; --err:#b42318; }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#14171a; --card:#1d2125; --text:#e8eaed; --muted:#98a2b3; --line:#2d3339; --accent:#6c93ff; --accent-text:#0b1020; --err:#ff8a80; }
  }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text); font:16px/1.6 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  main { max-width:760px; margin:0 auto; padding:24px 16px 64px; }
  h1 { font-size:1.4rem; margin:0 0 4px; }
  .sub { color:var(--muted); margin:0 0 20px; font-size:.95rem; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:12px; padding:16px; margin-bottom:16px; }
  form { display:flex; gap:8px; flex-wrap:wrap; }
  input[type=url] { flex:1 1 260px; padding:10px 12px; font:inherit; color:inherit; background:var(--bg); border:1px solid var(--line); border-radius:8px; }
  button, select { font:inherit; padding:10px 14px; border-radius:8px; border:1px solid var(--line); background:var(--card); color:var(--text); cursor:pointer; }
  button.primary { background:var(--accent); color:var(--accent-text); border-color:var(--accent); font-weight:600; }
  button:disabled { opacity:.55; cursor:default; }
  :focus-visible { outline:2px solid var(--accent); outline-offset:2px; }
  .opts { display:grid; grid-template-columns:repeat(auto-fit,minmax(220px,1fr)); gap:12px 20px; margin-top:14px; font-size:.92rem; }
  .opts label { display:flex; flex-direction:column; gap:2px; color:var(--muted); }
  .opts input[type=range] { width:100%; }
  .opts .check { flex-direction:row; align-items:center; gap:8px; color:var(--text); }
  .toolbar { display:flex; gap:8px; flex-wrap:wrap; align-items:center; margin-bottom:12px; }
  .toolbar .meta { color:var(--muted); font-size:.9rem; margin-right:auto; }
  .para { display:flex; gap:12px; padding:10px 0; border-top:1px solid var(--line); }
  .para:first-child { border-top:0; }
  .para a { flex:none; width:4.6em; font:.9rem/1.9 ui-monospace, SFMono-Regular, Menlo, monospace; color:var(--accent); text-decoration:none; }
  .para a:hover { text-decoration:underline; }
  .para p { margin:0; }
  .hide-time .para a { display:none; }
  #status { min-height:1.4em; margin:8px 0; }
  #status.error { color:var(--err); }
  [hidden] { display:none !important; }
</style>
</head>
<body>
<main>
  <h1>YouTube → текст с таймкодами</h1>
  <p class="sub">Берёт готовые субтитры видео и собирает их в абзацы. Если у видео субтитров нет, сайт скажет об этом.</p>

  <section class="card">
    <form id="form">
      <input id="url" type="url" required placeholder="Ссылка на YouTube-видео" aria-label="Ссылка на YouTube-видео" autocomplete="off">
      <select id="lang" aria-label="Язык субтитров" hidden></select>
      <button class="primary" id="go" type="submit">Получить</button>
    </form>
    <div class="opts">
      <label><span>Пауза для нового абзаца: <b id="gapVal">2</b> с</span>
        <input id="gap" type="range" min="0.5" max="6" step="0.5" value="2"></label>
      <label><span>Длина абзаца: около <b id="maxVal">400</b> знаков</span>
        <input id="max" type="range" min="150" max="1000" step="50" value="400"></label>
      <label class="check"><input id="showTime" type="checkbox" checked> Показывать время</label>
    </div>
  </section>

  <div id="status" role="status" aria-live="polite"></div>

  <section class="card" id="result" hidden>
    <div class="toolbar">
      <span class="meta" id="meta"></span>
      <button id="copy" type="button">Копировать</button>
      <button id="download" type="button">Скачать .txt</button>
    </div>
    <div id="paras"></div>
  </section>
</main>

<script>
const $ = id => document.getElementById(id);
let data = null, paras = [];

// <group>
// Склеивает строки субтитров в абзацы: новый абзац после паузы или когда набралась нужная длина.
// В автосубтитрах «длительность» строки часто тянется до следующей, поэтому конец строки
// оцениваем по длине текста (~11 знаков в секунду) и берём меньшее из двух значений.
function groupSegments(segs, gap, maxChars) {
  const out = [];
  let cur = null;
  for (const s of segs) {
    const text = (s.text || "").trim();
    if (!text) continue;
    const end = s.start + Math.min(s.dur, text.length * 0.09 + 0.8);
    if (cur) {
      const pause = s.start - cur.end;
      const len = cur.text.length;
      const sentenceEnd = /[.!?…]["»”')\]]?$/.test(cur.text);
      if (pause >= gap || (len >= maxChars && sentenceEnd) || len >= maxChars * 1.5) {
        out.push(cur);
        cur = null;
      }
    }
    if (cur) { cur.text += " " + text; cur.end = Math.max(cur.end, end); }
    else cur = { start: s.start, end, text };
  }
  if (cur) out.push(cur);
  return out;
}

function fmtTime(sec, withHours) {
  sec = Math.floor(sec);
  const h = Math.floor(sec / 3600), m = Math.floor(sec % 3600 / 60), s = sec % 60;
  const p = n => String(n).padStart(2, "0");
  return withHours ? `${h}:${p(m)}:${p(s)}` : `${p(m)}:${p(s)}`;
}
// </group>

function toText() {
  const hours = paras.length && paras[paras.length - 1].start >= 3600;
  return paras.map(p => ($("showTime").checked ? `[${fmtTime(p.start, hours)}] ` : "") + p.text).join("\n\n");
}

function render() {
  if (!data) return;
  paras = groupSegments(data.segments, +$("gap").value, +$("max").value);
  const hours = paras.length && paras[paras.length - 1].start >= 3600;
  const box = $("paras");
  box.replaceChildren();
  box.classList.toggle("hide-time", !$("showTime").checked);
  for (const p of paras) {
    const row = document.createElement("div");
    row.className = "para";
    const a = document.createElement("a");
    a.textContent = fmtTime(p.start, hours);
    a.href = `https://www.youtube.com/watch?v=${data.video_id}&t=${Math.floor(p.start)}s`;
    a.target = "_blank"; a.rel = "noopener";
    a.title = "Открыть видео с этого места";
    const t = document.createElement("p");
    t.textContent = p.text;
    row.append(a, t);
    box.append(row);
  }
  const sel = data.languages.find(l => l.code === data.selected);
  $("meta").textContent = `${sel ? sel.name : data.selected}${sel && sel.generated ? " (автоматические)" : ""} · абзацев: ${paras.length}`;
}

function setStatus(msg, isError) {
  $("status").textContent = msg;
  $("status").classList.toggle("error", !!isError);
}

async function load(lang) {
  $("go").disabled = true;
  setStatus("Загружаю субтитры…");
  try {
    const q = new URLSearchParams({ url: $("url").value, lang: lang || "" });
    const r = await fetch("/api/transcript?" + q);
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j.detail || `Ошибка сервера (${r.status})`);
    data = j;
    const sel = $("lang");
    sel.replaceChildren(...j.languages.map(l => {
      const o = new Option(`${l.name}${l.generated ? " (авто)" : ""}`, l.code);
      o.selected = l.code === j.selected;
      return o;
    }));
    sel.hidden = j.languages.length < 2;
    $("result").hidden = false;
    setStatus("");
    render();
  } catch (e) {
    $("result").hidden = true;
    data = null;
    setStatus(e.message, true);
  } finally {
    $("go").disabled = false;
  }
}

$("form").addEventListener("submit", e => { e.preventDefault(); load(""); });
$("lang").addEventListener("change", () => load($("lang").value));
for (const id of ["gap", "max"]) {
  $(id).addEventListener("input", () => {
    $(id === "gap" ? "gapVal" : "maxVal").textContent = $(id).value;
    render();
  });
}
$("showTime").addEventListener("change", render);

// Буфер обмена доступен только по HTTPS; по обычному HTTP используем запасной способ
async function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    try { await navigator.clipboard.writeText(text); return true; } catch {}
  }
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.cssText = "position:fixed;top:0;left:0;opacity:0";
  document.body.append(ta);
  ta.select();
  let ok = false;
  try { ok = document.execCommand("copy"); } catch {}
  ta.remove();
  return ok;
}
$("copy").addEventListener("click", async () => {
  if (await copyText(toText())) setStatus("Скопировано.");
  else setStatus("Не удалось скопировать: выделите текст вручную или нажмите «Скачать .txt».", true);
});
$("download").addEventListener("click", () => {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(new Blob([toText()], { type: "text/plain;charset=utf-8" }));
  a.download = `transcript-${data.video_id}.txt`;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
});
</script>
</body>
</html>
HTML_EOF
    # Запуск: HTTPS, если в настройках задан домен и сертификат на месте, иначе HTTP
    cat > "$DIR/run.sh" <<'RUN_EOF'
#!/bin/sh
args="--host ${HOST:-0.0.0.0} --port ${PORT:-8000}"
cert="${RUNTIME_DIRECTORY:-/run/yt-transcript}"
if [ -n "${DOMAIN:-}" ]; then
    if [ -s "$cert/fullchain.pem" ] && [ -s "$cert/private.key" ]; then
        args="$args --ssl-certfile $cert/fullchain.pem --ssl-keyfile $cert/private.key"
        echo "yt-transcript: HTTPS для $DOMAIN"
    else
        echo "yt-transcript: сертификат для $DOMAIN не найден, запускаю по HTTP" >&2
    fi
fi
exec /opt/yt-transcript/venv/bin/uvicorn app:app $args
RUN_EOF
    # Перед каждым запуском (от root) копирует сертификат туда, где его может прочитать служба
    cat > "$DIR/cert-sync.sh" <<'SYNC_EOF'
#!/bin/sh
[ -n "${DOMAIN:-}" ] || exit 0
case "$DOMAIN" in */*|*..*) exit 0 ;; esac
src="/root/my_cert/$DOMAIN"
dst="${RUNTIME_DIRECTORY:-/run/yt-transcript}"
if [ -s "$src/fullchain.pem" ] && [ -s "$src/private.key" ]; then
    cp "$src/fullchain.pem" "$src/private.key" "$dst/"
    chown --reference="$dst" "$dst/fullchain.pem" "$dst/private.key"
    chmod 600 "$dst/fullchain.pem" "$dst/private.key"
fi
exit 0
SYNC_EOF
    chmod 755 "$DIR/run.sh" "$DIR/cert-sync.sh"

    echo "Ставлю библиотеки Python (это может занять минуту)..."
    [[ -x "$DIR/venv/bin/pip" ]] || python3 -m venv "$DIR/venv" || { echo -e "${RED}❌ Не удалось создать окружение Python.${NC}"; return 1; }
    "$DIR/venv/bin/pip" install -q -U -r "$DIR/requirements.txt" || { echo -e "${RED}❌ Не удалось установить библиотеки.${NC}"; return 1; }

    # Настройки (то, что уже было задано, сохраняется)
    ensure_kv HOST "0.0.0.0"
    ensure_kv PORT "$port"
    ensure_kv DEFAULT_LANG "de"
    ensure_kv RATE_PER_MIN "20"
    ensure_kv DOMAIN ""
    ensure_kv PROXY_URL ""

    cat > "$UNIT" <<UNIT_EOF
[Unit]
Description=YouTube transcript site
After=network-online.target
Wants=network-online.target

[Service]
DynamicUser=yes
RuntimeDirectory=$APP
RuntimeDirectoryMode=0700
WorkingDirectory=$DIR
EnvironmentFile=$ENV_FILE
ExecStartPre=+$DIR/cert-sync.sh
ExecStart=$DIR/run.sh
Restart=always
RestartSec=3
RuntimeMaxSec=7d
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
    systemctl daemon-reload
    systemctl enable "$APP" >/dev/null 2>&1
    systemctl restart "$APP"

    open_port "$(kv PORT)"

    if wait_up; then
        echo -e "${GREEN}✅ Сайт запущен.${NC}"
        youtube_check
    else
        echo -e "${RED}❌ Сайт не отвечает. Смотрите: journalctl -u $APP -n 50${NC}"
        return 1
    fi
    echo ""
    echo -e "Адрес сайта: ${GREEN}$(site_url)${NC}"
    echo "ℹ️ Чтобы сайт открывался снаружи, откройте порт $(kv PORT)/tcp в Security List / NSG в консоли Oracle Cloud."
    echo "ℹ️ HTTPS включается в пункте 2 (нужен сертификат от ssl.sh); без него сайт работает по обычному HTTP."
}

# ---------------------------------------------------------------- HTTPS

https_menu() {
    installed || { echo -e "${YELLOW}⚠️ Сначала установите сайт (пункт 1).${NC}"; return; }
    while true; do
        local domains=() d i end cur
        cur=$(kv DOMAIN)
        for d in "$CERT_ROOT"/*/; do
            d=$(basename "$d")
            cert_ok "$d" && domains+=("$d")
        done
        echo -e "\n${YELLOW}=== HTTPS ===${NC}"
        if [[ -n "$cur" ]]; then echo "Сейчас: HTTPS включён для $cur"; else echo "Сейчас: обычный HTTP"; fi
        if [[ ${#domains[@]} -eq 0 ]]; then
            echo "Сертификатов в $CERT_ROOT пока нет. Их выпускает ssl.sh (пункт «SSL-сертификаты и HTTPS» общего меню)."
            ask_no "Запустить ssl.sh сейчас?" || return
            run_ssl_script
            continue
        fi
        echo "Доступные сертификаты:"
        i=1
        for d in "${domains[@]}"; do
            end=$(openssl x509 -enddate -noout -in "$CERT_ROOT/$d/fullchain.pem" 2>/dev/null | cut -d= -f2)
            echo "  $i. $d${end:+ (действует до: $end)}"
            i=$((i + 1))
        done
        echo "  $i. Выпустить новый сертификат (запустит ssl.sh)"
        echo "  0. Выключить HTTPS (вернуть обычный HTTP)"
        echo "  Enter. Назад"
        read -rp "Выберите: " c || exit 0
        if [[ -z "$c" ]]; then return; fi
        if [[ "$c" == "0" ]]; then
            set_kv DOMAIN ""
            systemctl restart "$APP"
            wait_up && echo -e "${GREEN}✅ HTTPS выключен. Адрес: $(site_url)${NC}"
        elif [[ "$c" =~ ^[0-9]+$ ]] && (( c == i )); then
            run_ssl_script
        elif [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c < i )); then
            d="${domains[$((c - 1))]}"
            set_kv DOMAIN "$d"
            systemctl restart "$APP"
            if curl -ks --retry 12 --retry-delay 1 --retry-connrefused -o /dev/null -m 5 "https://127.0.0.1:$(kv PORT)/"; then
                echo -e "${GREEN}✅ HTTPS включён.${NC} Адрес: $(site_url)"
                echo "ℹ️ Домен $d должен указывать на IP этого сервера; в адресе обязательно писать порт."
                echo "ℹ️ Сертификат подхватывается при каждом запуске службы (ночная перезагрузка, а также раз в 7 дней сама)."
            else
                echo -e "${RED}❌ По HTTPS сайт не ответил, возвращаю обычный HTTP.${NC}"
                set_kv DOMAIN ""
                systemctl restart "$APP"
                wait_up
            fi
        else
            echo -e "${RED}❌ Неверный пункт.${NC}"
        fi
    done
}

# Скачивает ssl.sh и запускает его; после выхода из него вы вернётесь в это меню
run_ssl_script() {
    local tmp
    tmp=$(mktemp /tmp/ssl.XXXXXX.sh) || return
    if curl -fsSL --max-time 30 "$SSL_SCRIPT_URL" -o "$tmp" && head -n 1 "$tmp" | grep -q '^#!.*bash'; then
        bash "$tmp"
    else
        echo -e "${RED}❌ Не удалось скачать ssl.sh с GitHub.${NC}"
    fi
    rm -f "$tmp"
}

# ---------------------------------------------------------------- прокси для YouTube

proxy_menu() {
    installed || { echo -e "${YELLOW}⚠️ Сначала установите сайт (пункт 1).${NC}"; return; }
    local cur new
    cur=$(kv PROXY_URL)
    echo -e "\n${YELLOW}=== Прокси для YouTube ===${NC}"
    echo "Нужен, только если YouTube блокирует IP сервера (пункт 4 покажет это)."
    if [[ -n "$cur" ]]; then echo "Сейчас: задан ($(echo "$cur" | sed -E 's#(://)[^@/]*@#\1***@#'))"; else echo "Сейчас: не задан"; fi
    echo "Формат: http://пользователь:пароль@адрес:порт"
    read -rp "Новый адрес прокси ('-' = убрать, Enter = без изменений): " new || exit 0
    [[ -z "$new" ]] && return
    if [[ "$new" == "-" ]]; then
        set_kv PROXY_URL ""
    elif [[ "$new" =~ ^https?://[^[:space:]]+$ ]]; then
        set_kv PROXY_URL "$new"
    else
        echo -e "${RED}❌ Адрес должен начинаться с http:// или https:// и не содержать пробелов.${NC}"
        return
    fi
    systemctl restart "$APP"
    wait_up && youtube_check
}

# ---------------------------------------------------------------- статус

status_site() {
    installed || { echo -e "${YELLOW}⚠️ Сайт не установлен (пункт 1).${NC}"; return; }
    echo -e "\n${YELLOW}=== Статус ===${NC}"
    systemctl status "$APP" --no-pager 2>/dev/null | head -n 5
    echo "Адрес: $(site_url)"
    echo "Порт в настройках: $(kv PORT), язык по умолчанию: $(kv DEFAULT_LANG), лимит: $(kv RATE_PER_MIN) запросов в минуту"
    if is_active && wait_up; then youtube_check; else echo -e "${RED}❌ Сайт не отвечает. Журнал: journalctl -u $APP -n 50${NC}"; fi
}

# ---------------------------------------------------------------- удаление

uninstall_site() {
    installed || [[ -d "$DIR" ]] || { echo -e "${YELLOW}⚠️ Сайт не установлен.${NC}"; return; }
    echo -e "\n${YELLOW}=== Удаление сайта ===${NC}"
    echo "Будут удалены: служба $APP, папка $DIR, настройки $ENV_FILE."
    echo "Не трогаю: сертификаты в $CERT_ROOT (они принадлежат ssl.sh) и пакеты python3 (ими могут пользоваться другие программы)."
    ask_no "Удалить сайт?" || { echo "Отменено."; return; }
    have_systemd && systemctl disable --now "$APP" >/dev/null 2>&1
    close_port
    rm -f "$UNIT"
    have_systemd && systemctl daemon-reload
    rm -rf "$DIR" "$ENV_FILE"
    echo -e "${GREEN}✅ Сайт удалён.${NC}"
}

# ---------------------------------------------------------------- меню

show_header() {
    echo -e "\n${YELLOW}=== YouTube: субтитры в текст с таймкодами ===${NC}"
    if installed; then
        if is_active; then echo -e "Сайт: ${GREEN}установлен, работает${NC}"; else echo -e "Сайт: ${RED}установлен, но не запущен${NC}"; fi
        echo "Адрес: $(site_url)"
        if [[ -n "$(kv DOMAIN)" ]]; then echo "HTTPS: включён ($(kv DOMAIN))"; else echo "HTTPS: выключен"; fi
        if [[ -n "$(kv PROXY_URL)" ]]; then echo "Прокси для YouTube: задан"; else echo "Прокси для YouTube: нет"; fi
    else
        echo "Сайт: не установлен. Следующий шаг: пункт 1."
    fi
}

while true; do
    show_header
    echo "1. Установить или обновить сайт"
    echo "2. HTTPS (сертификат из ssl.sh)"
    echo "3. Прокси для YouTube"
    echo "4. Проверка: статус и ответ YouTube"
    echo "5. Удалить сайт"
    echo "0. Выход"
    read -rp "Выберите пункт [0-5]: " choice || exit 0
    case "$choice" in
        1) install_site ;;
        2) https_menu ;;
        3) proxy_menu ;;
        4) status_site ;;
        5) uninstall_site ;;
        0) exit 0 ;;
        "") ;;
        *) echo -e "${RED}❌ Неверный пункт.${NC}" ;;
    esac
done
