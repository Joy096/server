#!/usr/bin/env python3
"""Синхронизация Lampa между устройствами (ставит lampa.sh, пункт 7; описание: lampa.md).

Хранит записи «ключ, время изменения, значение» и отдаёт новые другим устройствам. Побеждает более поздняя.
Пускает только устройства, подключённые по коду. Только стандартная библиотека.
"""
import codecs
import csv
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import socket
import sqlite3
import ssl
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF = os.environ.get("LAMPA_SYNC_CONF", "/etc/lampa-sync")
STATE = os.environ.get("LAMPA_SYNC_STATE", "/var/lib/lampa-sync")
CERTS = os.environ.get("LAMPA_SYNC_CERTS", "/root/my_cert")
NAMES = os.environ.get("LAMPA_SYNC_NAMES", "/etc/web-names")
USER = SVC = "lampa-sync"
CODE_TTL = 300              # сколько секунд живёт код подключения
MAX_BODY, MAX_PUT, MAX_GET = 2_000_000, 500, 500
MAX_RECORDS, MAX_VALUE, MAX_DEVICES = 20000, 8000, 20
MODELS_URL = "https://storage.googleapis.com/play_public/supported_devices.csv"     # список моделей Android от Google
PLAIN_RE = re.compile(r"(Телефон|Телевизор|Телевізор|Планшет|Компьютер|Комп’ютер)( \d+)?")       # имя по умолчанию
KEY_RE = re.compile(r"[a-z]{1,8}:[^\x00-\x1f]{1,200}")


# --- Настройки ---

def read(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


def config():
    c = dict(x.split("=", 1) for x in read(f"{CONF}/config").split() if "=" in x)
    return {k: c.get(k, "") for k in ("PORT", "DOMAIN", "CERT_DIR", "HTTP")}


def save_config(c):
    with open(f"{CONF}/config.new", "w") as f:
        f.write("".join(f"{k}={v}\n" for k, v in c.items()))
    os.chmod(f"{CONF}/config.new", 0o644)
    os.replace(f"{CONF}/config.new", f"{CONF}/config")


# --- Данные ---

class Store:
    """Соединение на один запрос: служба и команды из меню работают с одним файлом."""

    def __enter__(self):
        self.db = sqlite3.connect(f"{STATE}/data.db", timeout=10, isolation_level=None)
        self.db.executescript(
            "CREATE TABLE IF NOT EXISTS devices(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, key TEXT UNIQUE, added INT, seen INT, via INT);"
            "CREATE TABLE IF NOT EXISTS records(k TEXT PRIMARY KEY, t INT, v TEXT, rev INT, dev INT);"
            "CREATE INDEX IF NOT EXISTS records_rev ON records(rev);"
            "CREATE TABLE IF NOT EXISTS codes(code TEXT PRIMARY KEY, until INT);")
        self.db.execute("BEGIN IMMEDIATE")
        # Появились позже: вид (tv, phone...), модель, имя: 0 = ещё не искали, 1 = готово, 2 = не нашли
        have = {r[1] for r in self.db.execute("PRAGMA table_info(devices)")}
        for c, kind in (("kind", "TEXT DEFAULT ''"), ("model", "TEXT DEFAULT ''"), ("named", "INT DEFAULT 0")):
            if c not in have:
                self.db.execute(f"ALTER TABLE devices ADD COLUMN {c} {kind}")
        return self.db

    def __exit__(self, kind, *a):
        self.db.execute("ROLLBACK" if kind else "COMMIT")
        self.db.close()


def digest(key):
    return hashlib.sha256(str(key).encode()).hexdigest()


def new_code(db):
    """Действует только последний выданный код."""
    code = f"{secrets.randbelow(1000000):06d}"
    db.execute("DELETE FROM codes")
    db.execute("INSERT INTO codes VALUES(?,?)", (code, int(time.time()) + CODE_TTL))
    return code


def clean(text):
    return " ".join(re.sub(r"[\x00-\x1f|<>]", " ", str(text or "")).split())[:40]


def free_name(db, name, dev=0):
    """Такое имя уже есть у другого устройства: добавляем номер."""
    used, base, n = {x for x, in db.execute("SELECT name FROM devices WHERE id<>?", (dev,))}, name, 2
    while name in used:
        name, n = f"{base} {n}", n + 1
    return name


def market_name(model):
    """Модель из браузера (2107113SG) → название из магазина (Xiaomi 11T Pro). Пусто: в списке нет или подходит нескольким."""
    found, same = set(), set()
    with urllib.request.urlopen(MODELS_URL, timeout=30) as r:
        for row in csv.reader(recode(r)):
            if len(row) == 4 and row[3] == model:
                found.add((row[0], row[1]))
            elif len(row) == 4 and row[1].lower() == model.lower():
                same.add((row[0], row[1]))      # прошивка сама сообщает понятное название
    found = found or same
    brands = {b for b, _ in found}
    if len(brands) != 1:
        return ""
    brand = brands.pop()
    name = found.pop()[1] if len(found) == 1 else model       # у TCL десятки телевизоров с одной моделью «Smart TV Pro»
    return name if name.lower().startswith(brand.lower()) else f"{brand} {name}"


def recode(src):
    """Список в UTF-16 на 5 МБ: читаем частями, целиком в память не берём."""
    dec, tail = codecs.getincrementaldecoder("utf-16")(), ""
    while chunk := src.read(65536):
        *lines, tail = (tail + dec.decode(chunk)).split("\n")
        yield from lines
    yield tail


def add_device(db, name):
    name = free_name(db, clean(name) or "Lampa")
    key, now = secrets.token_urlsafe(32), int(time.time())
    dev = db.execute("INSERT INTO devices(name,key,added,seen,via) VALUES(?,?,?,?,0)", (name, digest(key), now, now)).lastrowid
    return dev, name, key


def sync(db, dev, d):
    now = int(time.time() * 1000)
    # Часы устройства могут отставать или спешить: сравниваем по времени сервера
    off = now - int(d.get("now") or now)
    off = off if abs(off) > 60000 else 0
    rev = db.execute("SELECT COALESCE(MAX(rev),0) FROM records").fetchone()[0]
    since, put, stale, wrote = int(d.get("since") or 0), d.get("put") or [], [], False
    if not isinstance(put, list) or len(put) > MAX_PUT:
        raise ValueError("put")
    if since > rev:         # данные на сервере начаты заново
        since = 0
    for k, t, v in put:
        v = json.dumps(v, ensure_ascii=False, separators=(",", ":"))
        if not isinstance(k, str) or not KEY_RE.fullmatch(k) or len(v) > MAX_VALUE:
            continue
        t = max(1, min(int(t or 0) + off if t else 1, now))
        was = db.execute("SELECT t, v FROM records WHERE k=?", (k,)).fetchone()
        if was and was[0] >= t:
            if was[1] != v:
                stale.append(k)     # на сервере новее: вернём устройству
            continue
        rev, wrote = rev + 1, True
        db.execute("REPLACE INTO records VALUES(?,?,?,?,?)", (k, t, v, rev, dev))
    if wrote:
        db.execute("DELETE FROM records WHERE k IN (SELECT k FROM records ORDER BY t DESC LIMIT -1 OFFSET ?)", (MAX_RECORDS,))
    sql = "SELECT r.k, r.t, r.v, r.rev, r.dev, COALESCE(d.name,'') FROM records r LEFT JOIN devices d ON d.id=r.dev WHERE "
    rows = db.execute(sql + "r.rev>? ORDER BY r.rev LIMIT ?", (since, MAX_GET)).fetchall()
    more = len(rows) == MAX_GET
    last = rows[-1][3] if more else rev
    rows = [r for r in rows if r[4] != dev]
    have = {r[0] for r in rows}
    for k in stale:
        if k not in have:
            rows += db.execute(sql + "r.k=?", (k,)).fetchall()
    return {"rev": last, "more": more, "get": [[k, t - off, json.loads(v), name, dev] for k, t, v, _, dev, name in rows]}


# --- Сервер ---

class Handler(BaseHTTPRequestHandler):
    server_version, sys_version = "web", ""

    def log_message(self, *a):
        pass

    def reply(self, data, code=200):
        body = data.encode() if isinstance(data, str) else json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", ("text/plain" if isinstance(data, str) else "application/json") + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def route(self):
        """Как пришёл запрос: 0 = http снаружи, 1 = https, 2 = красивый адрес (nginx на этом же сервере), 3 = с самого сервера."""
        if isinstance(self.connection, ssl.SSLSocket):
            return 1
        if self.client_address[0] != "127.0.0.1":
            return 0
        site = self.headers.get("X-Site-Name", "")
        if re.fullmatch(r"[a-z0-9.-]{4,253}", site):
            self.server.pretty = "https://" + site
            return 2
        return 3

    def ip(self):
        ip = self.client_address[0]
        return self.headers.get("X-Real-IP") or ip if ip == "127.0.0.1" else ip

    def do_GET(self):
        if self.route() == 0 and self.server.closed():
            return
        self.reply("Синхронизация работает" if self.path == "/" else "", 200 if self.path == "/" else 404)

    def do_POST(self):
        via, closed = self.route(), self.server.closed()
        try:
            size = int(self.headers.get("Content-Length") or 0)
            if not 0 < size <= MAX_BODY:
                return self.reply({"error": "size"}, 413)
            d = json.loads(self.rfile.read(size))
            if not isinstance(d, dict):
                raise ValueError("body")
            with Store() as db:
                if self.path == "/pair":
                    return None if via == 0 and closed else self.reply(*self.pair(db, d))
                row = db.execute("SELECT id, name FROM devices WHERE key=?", (digest(d.get("key")),)).fetchone()
                if via == 0 and closed:
                    # http:// закрыт: подключённому устройству отвечаем только новым адресом
                    return self.reply({"error": "moved", "url": self.server.url()}) if row else None
                if not row:
                    return self.reply({"error": "key"}, 403)
                db.execute("UPDATE devices SET seen=?, via=? WHERE id=?", (int(time.time()), via if via < 3 else 0, row[0]))
                out = self.act(db, row, d)
            if out is None:
                return self.reply({"error": "path"}, 404)
            out["url"] = "" if self.server.conf["HTTP"] == "on" else self.server.url()
            self.reply(out)
        except (ValueError, TypeError, OverflowError, RecursionError):
            self.reply({"error": "data"}, 400)
        except sqlite3.Error as e:
            print(f"База данных: {e}", flush=True)
            self.reply({"error": "db"}, 500)

    def act(self, db, me, d):
        if self.path == "/sync":
            self.about(db, me[0], d.get("me"))
            out = sync(db, me[0], d)
            out["names"] = {i: [n, k] for i, n, k in db.execute("SELECT id,name,kind FROM devices")}
            return out
        if self.path == "/code":
            print(f"Код для нового устройства запросило: {me[1]}", flush=True)
            return {"code": new_code(db), "ttl": CODE_TTL}
        if self.path == "/devices":
            return {"now": int(time.time()), "list": [{"id": i, "name": n, "seen": s, "me": i == me[0]} for i, n, s in db.execute("SELECT id,name,seen FROM devices ORDER BY seen DESC")]}
        if self.path == "/rename":
            dev, name = int(d.get("id") or 0), clean(d.get("name"))
            if not name:
                raise ValueError("name")
            db.execute("UPDATE devices SET name=?, named=1 WHERE id=?", (free_name(db, name, dev), dev))
            return {"ok": 1}
        if self.path == "/unlink":
            dev = int(d.get("id") or me[0])
            db.execute("DELETE FROM devices WHERE id=?", (dev,))
            print(f"Отключено устройство {dev}, это сделало: {me[1]}", flush=True)
            return {"ok": 1}

    def about(self, db, dev, me):
        """Вид и модель устройства. Своего имени у него нет: название модели ищем в фоне, в списке Google."""
        if not isinstance(me, list) or len(me) != 3:
            return
        kind, model, own = (clean(x) for x in me)
        was = db.execute("SELECT kind, model, named FROM devices WHERE id=?", (dev,)).fetchone()
        if was[:2] != (kind, model):
            db.execute("UPDATE devices SET kind=?, model=? WHERE id=?", (kind, model, dev))
        if was[2]:
            return
        if own:
            db.execute("UPDATE devices SET name=?, named=1 WHERE id=?", (free_name(db, own, dev), dev))
        elif model and self.server.looked.get(dev, 0) < time.time() - 3600:
            self.server.looked[dev] = time.time()
            threading.Thread(target=self.server.look, args=(dev, model), daemon=True).start()

    def pair(self, db, d):
        """Код из 6 цифр: 5 ошибок с одного адреса или 20 всего, и код больше не действует."""
        ip, now, tries = self.ip(), int(time.time()), self.server.tries
        with self.server.lock:
            for k in [k for k, (_, until) in tries.items() if until < now]:
                del tries[k]
            if tries.get(ip, (0,))[0] >= 5:
                return {"error": "wait"}, 429
            row = db.execute("SELECT 1 FROM codes WHERE code=? AND until>?", (str(d.get("code")), now)).fetchone()
            if not row:
                for k in (ip, "all"):
                    tries[k] = (tries.get(k, (0,))[0] + 1, now + CODE_TTL)
                if tries["all"][0] >= 20:
                    db.execute("DELETE FROM codes")
                    del tries["all"]
                print(f"Неверный код с адреса {ip}", flush=True)
                return {"error": "code"}, 403
            tries.pop(ip, None)
        if db.execute("SELECT COUNT(*) FROM devices").fetchone()[0] >= MAX_DEVICES:
            return {"error": "many"}, 403
        db.execute("DELETE FROM codes")
        dev, name, key = add_device(db, d.get("name") or "")
        print(f"Подключено устройство {dev}: {name}, адрес {ip}", flush=True)
        return {"id": dev, "name": name, "key": key}, 200


class Server(ThreadingHTTPServer):
    daemon_threads, request_queue_size = True, 32

    def __init__(self, conf):
        self.conf, self.tries, self.lock, self.looked = conf, {}, threading.Lock(), {}
        with Store() as db:
            for dev, name, named in db.execute("SELECT id, name, named FROM devices WHERE named>0").fetchall():
                if named == 2 or PLAIN_RE.fullmatch(name):
                    db.execute("UPDATE devices SET named=0 WHERE id=?", (dev,))
        self.pretty, self.tls, self.slots = read(f"{CONF}/pretty").strip(), None, threading.BoundedSemaphore(40)
        if conf["DOMAIN"]:
            self.tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            try:
                self.tls.load_cert_chain(f"{CONF}/cert.pem", f"{CONF}/key.pem")
            except (OSError, ssl.SSLError) as e:
                self.tls = None
                print(f"HTTPS не работает, сертификат не читается: {e}", flush=True)
        super().__init__(("0.0.0.0", int(conf["PORT"])), Handler)

    def look(self, dev, model):
        try:
            name = market_name(model)
            with Store() as db:
                # Не нашли: остаётся «Телефон», снова попробуем после перезапуска
                row = db.execute("SELECT name FROM devices WHERE id=? AND named=0", (dev,)).fetchone()
                if row:
                    db.execute("UPDATE devices SET name=?, named=? WHERE id=?", (free_name(db, name, dev) if name else row[0], 1 if name else 2, dev))
            print(f"Устройство {dev}: модель {model}, название: {name or 'нет в списке'}", flush=True)
        except (OSError, ValueError, csv.Error, sqlite3.Error) as e:
            print(f"Не удалось узнать название модели: {e}", flush=True)

    def url(self):
        return self.pretty or (f"https://{self.conf['DOMAIN']}:{self.conf['PORT']}" if self.conf["DOMAIN"] else "")

    def closed(self):
        return bool(self.url()) and self.conf["HTTP"] != "on"

    def process_request(self, request, addr):
        if not self.slots.acquire(blocking=False):
            return self.shutdown_request(request)
        super().process_request(request, addr)

    def process_request_thread(self, request, addr):
        # Шифрование включается здесь, а не при приёме: медленный клиент не задержит остальных
        try:
            request.settimeout(20)
            if self.tls and request.recv(1, socket.MSG_PEEK) == b"\x16":
                request = self.tls.wrap_socket(request, server_side=True)
            self.finish_request(request, addr)
        except OSError:
            pass
        finally:
            self.shutdown_request(request)
            self.slots.release()


# --- Команды: их вызывают lampa.sh, ssl.sh и сама служба ---

def prepare():
    """От root перед запуском службы: копия сертификата (папка /root службе недоступна) и красивый адрес."""
    c, gid = config(), 0
    try:
        gid = __import__("grp").getgrnam(USER).gr_gid
    except KeyError:
        pass
    src = f"{CERTS}/{c['CERT_DIR']}"
    for a, b in (("fullchain.pem", "cert.pem"), ("private.key", "key.pem")):
        if not c["DOMAIN"]:
            if os.path.exists(f"{CONF}/{b}"):
                os.remove(f"{CONF}/{b}")
        elif os.path.getsize(f"{src}/{a}") if os.path.exists(f"{src}/{a}") else 0:
            fd = os.open(f"{CONF}/{b}.new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
            with os.fdopen(fd, "wb") as f, open(f"{src}/{a}", "rb") as s:
                shutil.copyfileobj(s, f)
            os.chown(f"{CONF}/{b}.new", 0, gid)
            os.replace(f"{CONF}/{b}.new", f"{CONF}/{b}")
    domain = re.search(r"^DOMAIN=(\S+)$", read(f"{NAMES}/config"), re.M)
    on = domain and "sync" in read(f"{NAMES}/names").split()
    with open(f"{CONF}/pretty", "w") as f:
        f.write(f"https://sync.{domain[1]}" if on else "")
    os.chmod(f"{CONF}/pretty", 0o644)


def answers(c):
    """Служба отвечает: по https, если он включён, иначе по http."""
    scheme, ctx = ("https", ssl._create_unverified_context()) if c["DOMAIN"] else ("http", None)
    web = urllib.request.build_opener(urllib.request.ProxyHandler({}), *([urllib.request.HTTPSHandler(context=ctx)] if ctx else []))
    for _ in range(10):
        time.sleep(0.5)
        try:
            return web.open(f"{scheme}://127.0.0.1:{c['PORT']}/", timeout=5).status == 200
        except OSError:
            pass
    return False


def restart(c):
    subprocess.run(["systemctl", "reset-failed", SVC], stderr=subprocess.DEVNULL)
    subprocess.run(["systemctl", "restart", SVC])
    return answers(c)


def set_https(domain):
    """ssl.sh: при выпуске, каждом продлении и удалении сертификатов."""
    old = config()
    if not old["PORT"] or domain == "off" and not old["DOMAIN"]:
        return 0
    if domain == "off":
        new = {**old, "DOMAIN": "", "CERT_DIR": "", "HTTP": ""}
    else:
        if not re.fullmatch(r"[A-Za-z0-9.-]+", domain) or not all(os.path.exists(f"{CERTS}/{domain}/{x}") for x in ("fullchain.pem", "private.key")):
            print(f"❌ Lampa Sync: нет сертификата для домена '{domain}'.")
            return 1
        new = {**old, "DOMAIN": domain, "CERT_DIR": domain, "HTTP": ""}
    save_config(new)
    if restart(new):
        url = read(f"{CONF}/pretty") or f"https://{domain}:{new['PORT']}"
        print(f"✅ Lampa Sync: HTTPS включён, адрес {url}" if new["DOMAIN"] else "✅ Lampa Sync: HTTPS выключен")
        return 0
    save_config(old)
    restart(old)
    print("❌ Lampa Sync: служба не ответила по HTTPS, прежние настройки возвращены.")
    return 1


def ago(sec):
    sec = int(time.time()) - sec
    for size, name in ((86400, "дн"), (3600, "ч"), (60, "мин")):
        if sec >= size:
            return f"{sec // size} {name} назад"
    return "только что"


def command(name, arg):
    with Store() as db:
        if name == "--code":
            print(new_code(db))
        elif name == "--devices":
            for i, n, seen, via in db.execute("SELECT id,name,seen,via FROM devices ORDER BY id"):
                print(f"{i}|{n}|{ago(seen)}|{('http', 'https', 'https')[via]}")
        elif name == "--count":
            print("|".join(str(db.execute(f"SELECT COUNT(*) FROM {x}").fetchone()[0]) for x in ("devices", "records")))
        elif name == "--unlink":
            return 0 if db.execute("DELETE FROM devices WHERE id=?", (arg,)).rowcount else 1
        elif name == "--pending":
            # Кто ещё не перешёл на нынешний адрес https: пока такие есть, порт закрывать рано
            best = 2 if read(f"{CONF}/pretty").strip() else 1 if config()["DOMAIN"] else 0
            for n, in db.execute("SELECT name FROM devices WHERE via<?", (best,)):
                print(n)
        else:
            return 2
    return 0


def main():
    cmd, arg = (sys.argv + ["", ""])[1:3]
    if cmd == "--prepare":
        return prepare()
    if cmd == "--https":
        return set_https(arg)
    if cmd:
        return command(cmd, arg)
    conf = config()
    if not conf["PORT"]:
        return "Нет настроек: установите синхронизацию скриптом lampa.sh, пункт 7"
    with Store():
        pass
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    server = Server(conf)
    print(f"Синхронизация Lampa: порт {conf['PORT']}, {'https' if server.closed() else 'http'}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
