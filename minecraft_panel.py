#!/usr/bin/env python3
"""Веб-панель для minecraft_bedrock.sh: показывает страницу и передаёт команды скрипту.

Работает от отдельного пользователя без прав. Менять что-либо может только через
«sudo minecraft_bedrock.sh --panel ...» (разрешено в /etc/sudoers.d/minecraft-panel).
Ставится и настраивается из меню скрипта, пункт 4. Нужен только стандартный Python.
"""
import base64, gzip, hashlib, hmac, http.cookies, json, os, re, secrets, shutil, socket, ssl, subprocess, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF = os.environ.get("PANEL_CONF", "/etc/minecraft_panel")
STATE = os.environ.get("STATE_DIRECTORY", "/var/lib/minecraft_panel")
PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")
SESSION = 30 * 86400
READ = {"settings", "rules", "players", "backups", "console", "check"}
QUICK = {"set", "rule", "allow", "allowmode", "op", "kick", "schedule", "cmd", "moveoff"}
JOBS = {"start", "stop", "restart", "backup", "restore", "update", "create", "import"}


def load(name, default=None):
    try:
        with open(os.path.join(CONF, name), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


# --- Пользователи ---

def scrypt(password, salt):
    return hashlib.scrypt(password.encode(), salt=salt, n=2 ** 14, r=8, p=1, dklen=32)


def save_users(users):
    path = os.path.join(CONF, "users.json")
    fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(users, f, ensure_ascii=False)
    os.replace(path + ".new", path)


def set_password(name, password):
    if not re.fullmatch(r"[\w .-]{1,32}", name):
        return "В имени можно буквы, цифры, пробел, точку, _ и -, до 32 знаков."
    if len(password) < 8:
        return "Пароль короче 8 знаков."
    users, salt = load("users.json", {}), secrets.token_bytes(16)
    users[name] = salt.hex() + ":" + scrypt(password, salt).hex()
    save_users(users)


class Auth:
    """Пароли и вход. Сессии нигде не хранятся: cookie подписан ключом, в подпись входит
    хэш пароля, поэтому смена пароля или удаление пользователя сразу закрывает старые входы."""

    def __init__(self):
        with open(os.path.join(CONF, "secret"), "rb") as f:
            self.secret = f.read().strip()
        self.lock, self.fails = threading.Lock(), {}

    def sign(self, name, exp, stored):
        return hmac.new(self.secret, f"{name}|{exp}|{stored}".encode(), hashlib.sha256).hexdigest()

    def wait(self, ip):
        return max(0, int(self.fails.get(ip, (0, 0))[1] - time.time()))

    def login(self, ip, name, password):
        # По одному: проверка пароля занимает 16 МБ памяти
        with self.lock:
            if self.wait(ip):
                return None
            stored = load("users.json", {}).get(name)
            salt, good = (stored or "00:00").split(":")
            if hmac.compare_digest(scrypt(password[:200], bytes.fromhex(salt)).hex(), good) and stored:
                self.fails.pop(ip, None)
                exp = int(time.time()) + SESSION
                return base64.urlsafe_b64encode(f"{name}|{exp}|{self.sign(name, exp, stored)}".encode()).decode()
            now = time.time()
            if len(self.fails) > 5000:
                self.fails = {k: v for k, v in self.fails.items() if v[1] > now}
            n = self.fails.get(ip, (0, 0))[0] + 1
            self.fails[ip] = (n, now + min(3600, 60 * 2 ** (n - 5)) if n >= 5 else 0)
            return None

    def user(self, token):
        try:
            name, exp, sig = base64.urlsafe_b64decode(token).decode().rsplit("|", 2)
            stored = load("users.json", {})[name]
            ok = hmac.compare_digest(sig, self.sign(name, exp, stored)) and int(exp) > time.time()
            return name if ok else None
        except (ValueError, KeyError, TypeError):
            return None


# --- Скрипт ---

class Failed(Exception):
    pass


def why(text):
    """Последняя ошибка из вывода скрипта."""
    lines = [x.strip()[1:].strip() for x in text.splitlines() if x.strip().startswith("❌")]
    return lines[-1] if lines else "Не получилось. Подробности в журнале на сервере."


class Script:
    def __init__(self, path):
        self.cmd = ["sudo", "-n", path, "--panel"]
        self.slots, self.locks, self.cache = threading.BoundedSemaphore(4), {}, {}
        self.job, self.job_lock = None, threading.Lock()
        self.log, self.upload = os.path.join(STATE, "job.log"), os.path.join(STATE, "upload")
        self.uploading, self.packing = threading.Lock(), threading.Lock()

    def run(self, *args, timeout=60):
        if not self.slots.acquire(timeout=20):
            raise Failed("Сервер занят. Попробуйте через несколько секунд.")
        try:
            p = subprocess.Popen([*self.cmd, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                out, err = p.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                # Команду root отсюда не остановить: она закончится сама
                threading.Thread(target=p.communicate, daemon=True).start()
                raise Failed("Сервер долго не отвечает. Попробуйте ещё раз.") from None
        finally:
            self.slots.release()
        out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        if p.returncode:
            raise Failed(why(err + out))
        return out

    def cached(self, ttl, *args):
        """Ответ не старше ttl секунд; одинаковые запросы ждут один общий ответ."""
        with self.locks.setdefault(args, threading.Lock()):
            at, val = self.cache.get(args, (0, None))
            if time.monotonic() - at > ttl or not at:
                val = json.loads(self.run(*args) or "null")
                self.cache[args] = (time.monotonic(), val)
            return val

    def start(self, act, world, args):
        with self.job_lock:
            if self.job and self.job["running"]:
                raise Failed("Подождите: ещё выполняется предыдущее действие.")
            # Вывод идёт в файл: если панель перезапустится, бэкап или обновление продолжатся
            with open(self.log, "wb") as f:
                p = subprocess.Popen([*self.cmd, act, world or "-", *args], stdin=subprocess.DEVNULL, stdout=f, stderr=f)
            self.job = {"n": time.time_ns() // 10 ** 6, "act": act, "id": world, "running": True, "at": time.time()}
            threading.Thread(target=self.finish, args=(p, self.job), daemon=True).start()

    def finish(self, p, job):
        rc = p.wait()
        with open(self.log, encoding="utf-8", errors="replace") as f:
            text = f.read()
        self.cache.clear()
        job.update(ok=rc == 0, msg="" if rc == 0 else why(text), postponed="Обновление отложено" in text,
                   latest="Уже установлена последняя" in text, log=text[-6000:] if rc else "")
        job["running"] = False

    def players(self, world):
        """Игроки для главного экрана: опрос консоли идёт в фоне, страница его не ждёт."""
        at, val = self.cache.get(("players", world), (0, None))
        if time.monotonic() - at > 12 and not (self.job and self.job["running"]):
            lock = self.locks.setdefault(("players", world), threading.Lock())
            if not lock.locked():
                threading.Thread(target=self.quiet, args=(10, "players", world), daemon=True).start()
        return val

    def quiet(self, *args):
        try:
            self.cached(*args)
        except (Failed, ValueError):
            pass


class Load:
    """Загрузка процессора, память, диск."""

    def __init__(self):
        self.last, self.val, self.lock = None, 0, threading.Lock()

    def get(self):
        with open("/proc/stat") as f:
            t = [int(x) for x in f.readline().split()[1:9]]
        total, idle = sum(t), t[3] + t[4]
        with self.lock:
            if not self.last or total - self.last[0] >= 100:
                if self.last:
                    self.val = round(100 * (1 - (idle - self.last[1]) / (total - self.last[0])))
                self.last = total, idle
        with open("/proc/meminfo") as f:
            m = {k: int(v.split()[0]) for k, v in (x.split(":") for x in f)}
        d = os.statvfs("/")
        return {"cpu": max(0, min(100, self.val)), "ram": round(100 * (1 - m["MemAvailable"] / m["MemTotal"])),
                "disk": round(100 * (1 - d.f_bavail / max(1, d.f_blocks - d.f_bfree + d.f_bavail)))}


# --- Страница ---

class Handler(BaseHTTPRequestHandler):
    protocol_version, timeout, server_version, sys_version = "HTTP/1.1", 30, "panel", ""

    def log_message(self, *a):
        pass

    def send(self, code, body=b"", kind="application/json", **headers):
        self.send_response(code)
        self.send_header("Content-Type", kind + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for k, v in {"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
                     "Content-Security-Policy": self.server.csp, **headers}.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        self.wfile.write(body)

    def json(self, data, code=200, **headers):
        self.send(code, json.dumps(data, ensure_ascii=False).encode(), **headers)

    def error(self, text, code=400):
        # Тело запроса могло остаться непрочитанным
        self.close_connection = True
        self.json({"error": text}, code, Connection="close")

    def proxied(self, header):
        """Заголовок от nginx с этого же сервера (красивые адреса, ssl.sh). Посторонним его подставить нельзя."""
        return self.headers.get(header, "") if self.client_address[0] == "127.0.0.1" else ""

    @property
    def secure(self):
        return isinstance(self.connection, ssl.SSLSocket) or bool(self.proxied("X-Site-Name"))

    def user(self):
        try:
            c = http.cookies.SimpleCookie(self.headers.get("Cookie", "")).get("mcp")
        except http.cookies.CookieError:
            return None
        return self.server.auth.user(c.value) if c else None

    def to_https(self):
        # http = on: запасной вход по http:// открыт в minecraft_bedrock.sh, пункт 4, затем 8
        if not self.server.tls or self.secure or self.server.conf.get("http") == "on":
            return False
        host = f"{self.server.conf['domain']}:{self.server.server_port}"
        self.close_connection = True
        self.send(302, Location=f"https://{host}/", Connection="close")
        return True

    def do_GET(self):
        if self.to_https():
            return
        path, _, query = self.path.partition("?")
        if path == "/":
            zipped = "gzip" in self.headers.get("Accept-Encoding", "")
            body = self.server.page_gz if zipped else self.server.page
            return self.send(200, body, "text/html", **({"Content_Encoding": "gzip"} if zipped else {}))
        if not path.startswith("/api/"):
            return self.error("Нет такой страницы", 404)
        user = self.user()
        if not user:
            return self.error("Нужно войти", 401)
        if path == "/api/download":
            return self.download(dict(urllib.parse.parse_qsl(query)))
        world, s = query.removeprefix("id="), self.server.script
        if world and not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", world):
            return self.error("Такого мира нет")
        try:
            if path == "/api/state":
                worlds = s.cached(4, "list")
                w = next((w for w in worlds if w["id"] == world), worlds[0] if worlds else None)
                return self.json({"user": user, "worlds": worlds, "id": w and w["id"], "sys": self.server.load.get(), "job": s.job,
                                  "players": s.players(w["id"]) if w and w["on"] else None})
            what = path.removeprefix("/api/")
            if what not in READ or not world:
                return self.error("Нет такой страницы", 404)
            if what == "console":
                return self.json(s.run("console", world))
            return self.json(s.cached({"check": 600, "players": 5}.get(what, 0.5), what, world))
        except (Failed, ValueError) as e:
            self.error(str(e) if isinstance(e, Failed) else "Скрипт ответил непонятно. Обновите панель.", 409)

    def download(self, q):
        """Копия мира файлом .mcworld: его собирает скрипт, отсюда он только передаётся."""
        world, name, s = q.get("id", ""), q.get("file", ""), self.server.script
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", world) or not re.fullmatch(r"backup_[A-Za-z0-9_-]{1,100}\.zip", name):
            return self.error("Такой копии нет")
        if not s.packing.acquire(blocking=False):
            return self.error("Уже скачивается другая копия. Попробуйте чуть позже.", 409)
        try:
            p = subprocess.Popen([*s.cmd, "download", world, name], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            with p.stdout:
                data = p.stdout.read(2 ** 16)
                if not data:
                    return self.error("Не получилось собрать файл мира.", 409)
                self.close_connection = True
                self.send_response(200)
                for k, v in {"Content-Type": "application/octet-stream", "Content-Disposition": f'attachment; filename="{name[7:-4]}.mcworld"',
                             "Cache-Control": "no-store", "Connection": "close"}.items():
                    self.send_header(k, v)
                self.end_headers()
                while data:
                    self.wfile.write(data)
                    data = p.stdout.read(2 ** 16)
            p.wait()
        finally:
            s.packing.release()

    def receive(self):
        """Файл мира пишется на диск по частям, память не занимает."""
        size, s = int(self.headers["Content-Length"]), self.server.script
        if s.job and s.job["running"] or not s.uploading.acquire(blocking=False):
            return self.error("Подождите: ещё выполняется предыдущее действие.", 409)
        try:
            # Место нужно дважды: под файл и под распакованный мир
            if size * 3 > shutil.disk_usage(STATE).free - 2 ** 30:
                return self.error("На сервере не хватит места для этого мира.", 409)
            left = size
            try:
                with open(s.upload + ".new", "wb") as f:
                    while left and (data := self.rfile.read1(min(left, 2 ** 18))):
                        f.write(data)
                        left -= len(data)
                if left:
                    return self.error("Загрузка прервалась. Попробуйте ещё раз.")
                os.replace(s.upload + ".new", s.upload)
            finally:
                if left:
                    os.unlink(s.upload + ".new")
            self.json({"ok": True})
        finally:
            s.uploading.release()

    def do_POST(self):
        if self.to_https():
            return
        # Заголовок X-Panel чужая страница поставить не может: защита от поддельных запросов
        size = self.headers.get("Content-Length", "")
        if self.headers.get("X-Panel") != "1" or not size.isdecimal():
            return self.error("Неверный запрос")
        if self.path == "/api/upload":
            return self.receive() if self.user() else self.error("Нужно войти", 401)
        if int(size) > 65536:
            return self.error("Неверный запрос")
        try:
            d = json.loads(self.rfile.read(int(size)))
            if not isinstance(d, dict):
                raise ValueError
        except ValueError:
            return self.error("Неверный запрос")
        ip, auth = self.proxied("X-Real-IP") or self.client_address[0], self.server.auth
        cookie = "; Path=/; HttpOnly; SameSite=Strict" + ("; Secure" if self.secure else "")
        if self.path == "/api/login":
            token = auth.login(ip, str(d.get("user", "")).strip(), str(d.get("pass", "")))
            if token:
                return self.json({"ok": True}, Set_Cookie=f"mcp={token}; Max-Age={SESSION}{cookie}")
            wait = auth.wait(ip)
            return self.error(f"Слишком много попыток. Подождите {max(1, round(wait / 60))} мин." if wait else "Имя или пароль не подходят", 403)
        if self.path == "/api/logout":
            return self.json({"ok": True}, Set_Cookie="mcp=; Max-Age=0" + cookie)
        user = self.user()
        if not user:
            return self.error("Нужно войти", 401)
        act, world, args, s = d.get("act"), d.get("id") or "", d.get("args", []), self.server.script
        if self.path != "/api/do" or not isinstance(act, str) or act not in QUICK | JOBS or not isinstance(args, list) or len(args) > 300 \
                or not all(isinstance(x, str) and len(x) <= 500 and "\0" not in x for x in args) \
                or not (act == "create" or isinstance(world, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", world)):
            return self.error("Неверный запрос")
        print(f"{user} ({ip}): {act} {world} {' '.join(args)[:200]!r}", flush=True)
        try:
            if act in JOBS:
                s.start(act, world, args)
                return self.json({"ok": True})
            out = s.run(act, world, *args)
            s.cache.clear()
            self.json({"ok": True, "out": out})
        except Failed as e:
            self.error(str(e), 409)


class Server(ThreadingHTTPServer):
    daemon_threads, allow_reuse_address, request_queue_size = True, True, 32

    def __init__(self, conf):
        self.conf, self.auth, self.script, self.load = conf, Auth(), Script(conf["script"]), Load()
        with open(PAGE, "rb") as f:
            self.page = f.read()
        self.page_gz = gzip.compress(self.page, 9)
        js = re.search(rb"<script>(.*?)</script>", self.page, re.S)[1]
        self.csp = ("default-src 'none'; connect-src 'self'; img-src data:; font-src https://fonts.gstatic.com; "
                    "style-src 'unsafe-inline' https://fonts.googleapis.com; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; "
                    f"script-src 'sha256-{base64.b64encode(hashlib.sha256(js).digest()).decode()}'")
        self.tls, self.slots = None, threading.BoundedSemaphore(60)
        if conf.get("domain"):
            self.tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            self.tls.load_cert_chain(os.path.join(CONF, "cert.pem"), os.path.join(CONF, "key.pem"))
        super().__init__(("0.0.0.0", int(conf["port"])), Handler)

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


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--passwd":
        problem = set_password(sys.argv[2], sys.stdin.read())
        sys.exit("❌ " + problem if problem else 0)
    if len(sys.argv) == 3 and sys.argv[1] == "--deluser":
        users = load("users.json", {})
        users.pop(sys.argv[2], None)
        return save_users(users)
    conf = load("config.json") or sys.exit("Нет настроек панели: установите её из меню minecraft_bedrock.sh, пункт 4")
    print(f"Панель: порт {conf['port']}, {('https и http' if conf.get('http') == 'on' else 'https') if conf.get('domain') else 'http'}", flush=True)
    Server(conf).serve_forever()


if __name__ == "__main__":
    main()
