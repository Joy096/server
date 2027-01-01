#!/usr/bin/env python3
"""Веб-страница с состоянием сервера: процессор, память, диск, сеть, программы и проверка скорости (Speedtest).

Ставится и настраивается скриптом monitoring.sh. Работает от отдельного пользователя без прав,
ничего на сервере не меняет. Нужен только стандартный Python (подпись отпечатка проверяет openssl).
"""
import base64, glob, gzip, hashlib, hmac, http.client, http.cookies, json, os, re, secrets, signal, socket, ssl, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF = os.environ.get("MONITORING_CONF", "/etc/monitoring")
STATE = os.environ.get("STATE_DIRECTORY", "/var/lib/monitoring")
PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")
SPEEDTEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "speedtest")   # программа Ookla, её ставит monitoring.sh
SESSION = 30 * 86400      # вход помнится 30 дней
STEP, DAY = 300, 86400    # история: точка раз в 5 минут, хранится сутки


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def load(path, default):
    try:
        return json.loads(read(path))
    except (OSError, ValueError):
        return default


def save(path, data):
    fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
    os.replace(path + ".new", path)


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def unb64(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


# --- Программы из общего меню main.sh: на странице они всегда первые ---
# Название, какие службы к ней относятся, по каким файлам видно, что она установлена.
# Новая программа в main.sh со своей службой: добавить строку сюда.
UNITS = "/etc/systemd/system/"
LAMPA_SITE = "/etc/nginx/sites-enabled/lampa"
APPS = [(name, re.compile(units), [x if x.startswith("/") else UNITS + x + ".service" for x in marks]) for name, units, *marks in (
    ("Web сервер", "server-monitoring", "server-monitoring"),
    ("Oracle: поиск сервера", "oracle-arm-retry", "oracle-arm-retry"),
    ("Keepalive", "keepalive", "keepalive"),
    ("TorrServer", "torrserver.*", "torrserver"),
    ("qBittorrent", "qbittorrent.*", "qbittorrent"),
    ("Jackett", "jackett.*", "jackett"),
    ("Lampa Sync", "lampa-sync", "lampa-sync"),
    ("Lampa (с nginx)", "lampa.*", LAMPA_SITE),
    ("3X-UI", "x-ui", "x-ui"),
    ("Hysteria 2", "hysteria-server", "hysteria-server"),
    ("RustDesk", "rustdesk.*", "rustdesk-hbbs"),
    ("AdGuard Home", "(?i:adguard-?home)", "snap.adguard-home.adguard-home", "AdGuardHome"),
    ("Красивые адреса (nginx)", "web-names", "web-names"),
    ("Outline Manager", "outline-web", "outline-web"),
    ("Minecraft", "bds|bds_.*|minecraft-.*", "minecraft-panel", "bds", "bds_*"),
)]
# Контейнеры Docker узнаются по команде запуска: имя контейнера без прав root не прочитать
CONTAINERS = (("FlareSolverr", "flaresolverr.py"), ("Byparr", "/app/.venv/bin/python main.py"), ("Outline VPN", "outline-ss-server"), ("Outline VPN", "app/main.js"))


# --- Состояние сервера ---

def net_bytes():
    """Принято и отправлено через настоящие сетевые карты (без VPN, Docker и lo, иначе трафик посчитался бы дважды)."""
    rx = tx = 0
    for line in read("/proc/net/dev").splitlines()[2:]:
        name, _, rest = line.partition(":")
        if os.path.exists(f"/sys/class/net/{name.strip()}/device"):
            v = rest.split()
            rx, tx = rx + int(v[0]), tx + int(v[8])
    return rx, tx


def cpu_times():
    """[(всего, простой)]: первая строка общая, дальше ядра."""
    out = []
    for line in read("/proc/stat").splitlines():
        if not line.startswith("cpu"):
            break
        t = [int(x) for x in line.split()[1:9]]
        out.append((sum(t), t[3] + t[4]))
    return out


def os_name():
    m = re.search(r'^PRETTY_NAME="?([^"\n]*)', read("/etc/os-release"), re.M)
    return re.sub(r"^(\S+ \d+\.\d+).*", r"\1", m[1]) if m else "Linux"


class Monitor:
    def __init__(self):
        self.file = os.path.join(STATE, "history.json")
        now = time.time()
        self.history = [p for p in load(self.file, []) if isinstance(p, list) and len(p) == 6 and now - DAY - 600 < p[0] <= now]
        self.host, self.os, self.cores_n = socket.gethostname(), os_name(), os.cpu_count() or 1
        self.seen, self.now, self.sums, self.procs = 0, {}, None, (0, {}, [])
        self.boxes = {}
        self.lock, self.wake = threading.Lock(), threading.Event()
        self.prev = (time.monotonic(), cpu_times(), net_bytes())
        time.sleep(0.3)
        self.sample()

    def naming(self):
        """Имя сервера из консоли Oracle, как в адресе от ssl.sh. Переименовали: обновится за 10 минут. Не Oracle: остаётся имя системы."""
        while True:
            name = ""
            try:
                c = http.client.HTTPConnection("169.254.169.254", timeout=3)
                try:
                    c.request("GET", "/opc/v2/instance/displayName", headers={"Authorization": "Bearer Oracle"})
                    r = c.getresponse()
                    if r.status == 200:
                        name = r.read(1000).decode("utf-8", "ignore").strip()[:60]
                finally:
                    c.close()
            except (OSError, http.client.HTTPException):
                pass
            if name:
                self.host = name
            time.sleep(600 if name else 60)

    def sample(self):
        at, cpu, net = time.monotonic(), cpu_times(), net_bytes()
        at0, cpu0, net0 = self.prev
        dt = max(0.05, at - at0)
        self.prev = at, cpu, net
        load_ = [round(max(0, min(100, 100 * (1 - (i - i0) / (t - t0)))), 1) if t > t0 else 0 for (t, i), (t0, i0) in zip(cpu, cpu0)]
        m = {k: int(v.split()[0]) for k, v in (x.split(":") for x in read("/proc/meminfo").splitlines())}
        d = os.statvfs("/")
        used, total = (d.f_blocks - d.f_bfree) * d.f_frsize, (d.f_blocks - d.f_bfree + d.f_bavail) * d.f_frsize
        ram = m["MemTotal"] - m.get("MemAvailable", m["MemFree"])
        down, up = (max(0, a - b) * 8 / dt / 1e6 for a, b in zip(net, net0))
        self.now = {
            "cpu": load_[0], "cores": load_[1:], "ram": round(100 * ram / m["MemTotal"], 1), "ram_used": ram * 1024, "ram_total": m["MemTotal"] * 1024,
            "swap_used": (m["SwapTotal"] - m["SwapFree"]) * 1024, "swap_total": m["SwapTotal"] * 1024,
            "disk": round(100 * used / max(1, total), 1), "disk_used": used, "disk_total": total,
            "down": round(down, 2), "up": round(up, 2), "load": float(read("/proc/loadavg").split()[0]),
            "uptime": int(float(read("/proc/uptime").split()[0]))}
        self.keep(dt)

    def keep(self, dt):
        """Среднее за 5 минут уходит в историю."""
        slot, n = int(time.time() // STEP), self.now
        row = [n["cpu"], n["ram"], n["disk"], n["down"], n["up"]]
        if self.sums and self.sums[0] != slot:
            old, weight, total = self.sums
            with self.lock:
                self.history.append([old * STEP + STEP // 2] + [round(x / weight, 2) for x in total])
                self.history = [p for p in self.history if time.time() - DAY - 600 < p[0] <= time.time()]
            try:
                save(self.file, self.history)
            except OSError as e:
                print(f"История не сохранена: {e}", flush=True)
            self.sums = None
        _, weight, total = self.sums or (slot, 0, [0] * 5)
        self.sums = slot, weight + dt, [a + b * dt for a, b in zip(total, row)]

    def run(self):
        while True:
            # Пока страницу никто не смотрит, замеры редкие: сервер почти не нагружается
            self.wake.wait(2 if time.monotonic() - self.seen < 10 else 10)
            self.wake.clear()
            try:
                self.sample()
            except (OSError, ValueError, KeyError) as e:
                print(f"Замер не удался: {e}", flush=True)

    def programs(self):
        """Кто занимает процессор и память: [название, ЦП, память (None = не запущена), из main.sh ли она].

        Процессы одной программы складываются. Считается, только когда страница открыта."""
        with self.lock:
            at0, old, result = self.procs
            now = time.monotonic()
            if result and now - at0 < 1.8:
                return result
            tick, page, cur, sums = os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE"), {}, {}
            lampa = os.path.lexists(LAMPA_SITE)
            own = {name for name, _, marks in APPS if any(map(glob.glob, marks))}
            for pid in filter(str.isdigit, os.listdir("/proc")):
                try:
                    stat = read(f"/proc/{pid}/stat")
                    m = read(f"/proc/{pid}/statm").split()
                    group = read(f"/proc/{pid}/cgroup")
                except OSError:
                    continue
                f = stat[stat.rindex(")") + 2:].split()
                mem = max(0, int(m[1]) - int(m[2])) * page
                if not mem:
                    continue
                key, used = (pid, f[19]), int(f[11]) + int(f[12])
                cur[key] = used
                unit = self.unit(group)
                name = "Lampa (с nginx)" if unit == "nginx" and lampa else next((n for n, units, _ in APPS if unit and units.fullmatch(unit)), unit)
                if not unit and (box := self.container(group, pid)):
                    name = box
                if name != unit:
                    own.add(name)
                name = name or stat[stat.index("(") + 1:stat.rindex(")")]
                s = sums.setdefault(name, [0, 0])
                s[0] += max(0, used - old.get(key, used))
                s[1] += mem
            span = max(0.5, now - at0) * tick * self.cores_n / 100
            rows = [[n, round(min(100, c / span), 1) if old else None, mem, n in own] for n, (c, mem) in sums.items()]
            rows += [[n, None, None, True] for n in own if n not in sums]
            rows.sort(key=lambda r: (-(r[2] or 0), r[0]))
            other = [r for r in rows if not r[3]]
            top = [r for r in rows if r[3]] + other[:5]
            top += [r for r in sorted(other, key=lambda r: -(r[1] or 0))[:5] if r not in top]
            self.procs = now, cur, top
            return top

    def container(self, group, pid):
        """Название программы, если процесс работает в её контейнере Docker."""
        m = re.search(r"docker[-/]([0-9a-f]{64})", group)
        if not m:
            return None
        if m[1] not in self.boxes:
            try:
                cmd = read(f"/proc/{pid}/cmdline").replace("\0", " ")
            except OSError:
                return None
            name = next((n for n, mark in CONTAINERS if mark in cmd), None)
            if not name:
                return None
            self.boxes[m[1]] = name
        return self.boxes[m[1]]

    @staticmethod
    def unit(group):
        m = re.search(r"/system\.slice/(?:[^/\n]+\.slice/)*([^/\n]+)\.service", group)
        if not m:
            return None
        name = re.sub(r"\\x([0-9a-f]{2})", lambda x: chr(int(x[1], 16)), m[1])
        # snap.adguard-home.adguard-home -> adguard-home; name@экземпляр -> name
        return name.split(".")[1] if name.startswith("snap.") and name.count(".") > 1 else name.split("@")[0]

    def state(self):
        idle, self.seen = time.monotonic() - self.seen > 10, time.monotonic()
        if idle:
            self.wake.set()
        return {**self.now, "host": self.host, "os": self.os, "time": int(time.time()), "programs": self.programs()}


# --- Скорость интернета (Speedtest от Ookla) ---

class Speed:
    """Одна проверка за раз, только по кнопке. Последние 50 результатов хранятся в speed.json."""
    # Службы защиты VPN из torrserver.sh и qbittorrent.sh: по ним видно, что VPN настроен. Таблицы их маршрутов: 100 и 101
    VPN = [UNITS + "torrserver-killswitch.service", UNITS + "qbittorrent-killswitch.service"]

    def __init__(self):
        self.file = os.path.join(STATE, "speed.json")
        self.lock, self.near = threading.Lock(), (0, [])
        self.history = load(self.file, [])
        self.now, self.running, self.fail = None, False, ""
        self.proc, self.halt = None, False   # программа Ookla, пока идёт проверка, и нажат ли «Стоп»
        self.ended, self.way = {False: -1e9, True: -1e9}, False   # когда закончилась прошлая проверка: напрямую и через VPN

    def command(self, *args):
        # Без HOME программа Ookla падает; там же она хранит согласие с лицензией
        return subprocess.Popen([SPEEDTEST, "--accept-license", "--accept-gdpr", *args], env={"HOME": STATE, "LANG": "C.UTF-8"},
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")

    @staticmethod
    def tunnel():
        """Имя туннеля WireGuard, через который ходят TorrServer и qBittorrent, или пустая строка, если он не поднят."""
        for table in ("100", "101"):
            try:
                out = subprocess.run(["ip", "-4", "route", "show", "table", table], capture_output=True, text=True, timeout=5).stdout
            except (OSError, subprocess.SubprocessError):
                return ""
            m = re.search(r"^default dev (\S+)", out, re.M)
            if m:
                return m[1]
        return ""

    def state(self):
        with self.lock:
            return {"ready": os.access(SPEEDTEST, os.X_OK), "vpn": any(map(os.path.exists, self.VPN)), "running": self.running, "now": self.now,
                    "error": self.fail if time.monotonic() - self.ended[self.way] < 600 else "", "errvpn": self.way, "history": self.history}

    def start(self, server, vpn=False):
        """Запустить проверку. Возвращает текст ошибки или пустую строку."""
        if not os.access(SPEEDTEST, os.X_OK):
            return "Программа Speedtest не установлена. На сервере откройте main.sh, пункт 3: она поставится сама."
        via = self.tunnel() if vpn else ""
        if vpn and not via:
            return "VPN сейчас не работает, проверять нечего. Проверьте его на сервере: torrserver.sh или qbittorrent.sh, пункт 4 → 1."
        with self.lock:
            left = 60 - (time.monotonic() - self.ended[vpn])
            if self.running:
                return "Проверка уже идёт."
            if left > 0:
                return f"Следующую проверку можно начать через {int(left) + 1} с."
            self.running, self.fail, self.way = True, "", vpn
            self.proc, self.halt = None, False
            self.now = {"vpn": vpn, "via": via, "phase": "start", "isp": "", "server": None, "ping": None, "down": [], "up": []}
        threading.Thread(target=self.run, args=(server, via), daemon=True).start()
        return ""

    def stop(self):
        with self.lock:
            if self.running:
                self.halt = True
                if self.proc:
                    self.proc.kill()

    @staticmethod
    def received(via):
        return int(read(f"/sys/class/net/{via}/statistics/rx_bytes"))

    def run(self, server, via):
        result, problem, p, timer = None, "", None, None
        try:
            # --interface привязывает соединения к туннелю: пропадёт туннель, программа выдаст ошибку, а не пойдёт напрямую
            before = self.received(via) if via else 0
            p = self.command("--format=jsonl", "--progress=yes", "--progress-update-interval=250", *(["--server-id", server] if server else []), *(["--interface", via] if via else []))
            with self.lock:
                self.proc = p
                if self.halt:   # «Стоп» нажали раньше, чем программа запустилась
                    p.kill()
            timer = threading.Timer(120, p.kill)
            timer.start()
            for line in p.stdout:
                try:
                    d = json.loads(line)
                    kind = d["type"]
                    if kind == "result":
                        result = self.result(d)
                    elif kind == "log" and d.get("level") == "error":
                        problem = str(d.get("message", ""))
                    else:
                        self.step(kind, d)
                except (ValueError, KeyError, TypeError):
                    problem = line.strip() or problem
            p.wait()
            # Скачанное обязано пройти через туннель, иначе это не скорость VPN
            if result and via and self.received(via) - before < result["got"] * .8:
                result, problem = None, "данные прошли мимо VPN"
        except (OSError, ValueError) as e:
            result, problem = None, str(e)
        finally:
            if timer:
                timer.cancel()
            if p and p.poll() is None:
                p.kill()
        with self.lock:
            if result:
                del result["got"]
                self.history = [result, *self.history][:50]
                try:
                    save(self.file, self.history)
                except OSError as e:
                    print(f"Не удалось сохранить проверку скорости: {e}", flush=True)
            elif not self.halt:
                self.fail = ("Проверка через VPN не удалась: VPN или сервер для проверки не ответил. " if via else "Проверка не удалась. ") + ("Этот сервер не ответил, выберите другой или «Автоматически»." if server else "Попробуйте ещё раз через минуту.")
                print(f"Проверка скорости не удалась: {problem[:300]}", flush=True)
            # После «Стоп» паузы нет: можно сразу начать с другим сервером
            self.running, self.now, self.proc, self.ended[self.way] = False, None, None, time.monotonic() if result or not self.halt else -1e9

    @staticmethod
    def server(d):
        return {"id": str(d["id"]), "name": str(d["name"]), "city": str(d["location"]), "country": str(d.get("country", ""))}

    def step(self, kind, d):
        with self.lock:
            now = self.now
            if kind == "testStart":
                now.update(isp=str(d.get("isp", "")), server=self.server(d["server"]), phase="ping")
            elif kind == "ping":
                now.update(phase="ping", ping=round(d["ping"]["latency"], 1))
            elif kind in ("download", "upload"):
                key = "down" if kind == "download" else "up"
                now["phase"] = key
                # Доля пройденного и скорость в Мбит/с; bandwidth программа даёт в байтах в секунду
                now[key].append([round(d[kind]["progress"], 3), round(d[kind]["bandwidth"] * 8e-6, 1)])

    def result(self, d):
        with self.lock:
            graph, vpn, via = {k: self.now[k] for k in ("down", "up")}, self.now["vpn"], self.now["via"]
            # График нужен только последней проверке, отдельно напрямую и через VPN
            self.history = [{k: v for k, v in x.items() if k != "graph" or x.get("vpn", False) != vpn} for x in self.history]
        return {"time": int(time.time()), "vpn": vpn, "via": via, "got": d["download"]["bytes"], "isp": str(d.get("isp", "")), "server": self.server(d["server"]), "ping": round(d["ping"]["latency"], 1),
                "down": round(d["download"]["bandwidth"] * 8e-6, 1), "up": round(d["upload"]["bandwidth"] * 8e-6, 1),
                "loss": d.get("packetLoss"), "bytes": d["download"]["bytes"] + d["upload"]["bytes"], "graph": graph}

    def nearest(self):
        """Ближайшие серверы от самой программы Ookla, список помним 10 минут."""
        at, near = self.near
        if near and time.monotonic() - at < 600:
            return near
        try:
            p = self.command("--servers", "--format=json")
            try:
                out = p.communicate(timeout=20)[0]
            finally:
                p.kill()
            line = next(x for x in out.splitlines() if x.startswith("{") and '"servers"' in x)
            near = [self.server(x) for x in json.loads(line)["servers"]]
            self.near = time.monotonic(), near
        except (OSError, ValueError, KeyError, TypeError, StopIteration, subprocess.SubprocessError) as e:
            print(f"Программа Speedtest не дала список серверов: {e!r}", flush=True)
        return near


# Поиск серверов по миру. Серверу сайт Speedtest отказывает (403), поэтому спрашивает браузер. Сайт отдаёт ответ
# только скриптом, и чужой скрипт работает в отдельном окошке-песочнице: ни страницы, ни входа ему не видно.
FINDER_CSP = "default-src 'none'; script-src 'unsafe-inline' https://www.speedtest.net; frame-ancestors 'self'; sandbox allow-scripts"
FINDER = """<!DOCTYPE html><meta charset="utf-8"><script>
const say=x=>parent.postMessage(x,'*');let got=0;
function found(x){got=1;say(x)}
const s=document.createElement('script');s.onload=()=>got||say(null);s.onerror=()=>say(null);
s.src='https://www.speedtest.net/api/js/servers?engine=js&https_functional=true&limit=50&callback=found&search='+location.hash.slice(1);
document.head.append(s)</script>"""


# --- Вход ---

def scrypt(password, salt):
    return hashlib.scrypt(password.encode(), salt=salt, n=2 ** 14, r=8, p=1, dklen=32)


def set_password(name, password):
    if not re.fullmatch(r"[\w.-]{1,32}", name):
        return "В логине можно буквы, цифры, точку, _ и -, до 32 знаков, без пробелов."
    if len(password) < 8:
        return "Пароль короче 8 знаков."
    salt = secrets.token_bytes(16)
    save(os.path.join(CONF, "user.json"), {"name": name, "hash": salt.hex() + ":" + scrypt(password, salt).hex()})


class Auth:
    """Один логин с паролем и любое число отпечатков (ключей доступа).

    Сессии нигде не хранятся: cookie подписан ключом, в подпись входит хэш пароля,
    поэтому смена пароля сразу закрывает старые входы."""

    def __init__(self):
        self.secret = read(os.path.join(CONF, "secret")).strip().encode()
        user = load(os.path.join(CONF, "user.json"), None) or sys.exit("Не задан логин: запустите monitoring.sh")
        self.name, self.hash = user["name"], user["hash"]
        self.file = os.path.join(STATE, "passkeys.json")
        self.lock, self.fails, self.used = threading.Lock(), {}, {}
        self.keys = load(self.file, [])

    def sign(self, *parts):
        return hmac.new(self.secret, "|".join(map(str, (*parts, self.hash))).encode(), hashlib.sha256).hexdigest()

    def token(self):
        exp = int(time.time()) + SESSION
        return f"{exp}.{self.sign('session', exp)}"

    def valid(self, token):
        exp, _, sig = token.partition(".")
        return exp.isdecimal() and hmac.compare_digest(sig.encode(), self.sign("session", exp).encode()) and int(exp) > time.time()

    def wait(self, ip):
        return max(0, int(self.fails.get(ip, (0, 0))[1] - time.time()))

    def login(self, ip, name, password):
        # По одному: проверка пароля занимает 16 МБ памяти
        with self.lock:
            if self.wait(ip):
                return False
            salt, good = self.hash.split(":")
            same = hmac.compare_digest(name.encode(), self.name.encode())
            if hmac.compare_digest(scrypt(password[:200], bytes.fromhex(salt)).hex(), good) and same:
                self.fails.pop(ip, None)
                return True
            now = time.time()
            if len(self.fails) > 5000:
                self.fails = {k: v for k, v in self.fails.items() if v[1] > now}
            n = self.fails.get(ip, (0, 0))[0] + 1
            self.fails[ip] = (n, now + min(3600, 60 * 2 ** (n - 5)) if n >= 5 else 0)
            return False

    # Отпечаток (WebAuthn). Одноразовое задание подписано сервером, живёт 2 минуты и второй раз не принимается

    def challenge(self, kind):
        body = f"{int(time.time()) + 120}.{secrets.token_hex(8)}"
        return b64(f"{body}.{self.sign(kind, body)}".encode())

    def spend(self, kind, value):
        body, _, sig = unb64(value).decode().rpartition(".")
        if not hmac.compare_digest(sig.encode(), self.sign(kind, body).encode()):
            raise ValueError("чужое задание")
        exp, now = int(body.split(".")[0]), time.time()
        with self.lock:
            self.used = {k: v for k, v in self.used.items() if v > now}
            if exp < now or body in self.used:
                raise ValueError("задание устарело")
            self.used[body] = exp

    def check(self, kind, d, conf):
        """Общая часть проверки: наш адрес, наше задание, палец действительно приложен. Возвращает подписанные данные."""
        client, auth = unb64(d["client"]), unb64(d["auth"])
        c = json.loads(client)
        if c["type"] != ("webauthn.create" if kind == "add" else "webauthn.get") or c["origin"] != conf["origin"] or c.get("crossOrigin"):
            raise ValueError("чужой адрес")
        if len(auth) < 37 or auth[:32] != hashlib.sha256(conf["domain"].encode()).digest() or auth[32] & 5 != 5:
            raise ValueError("отпечаток не подтверждён")
        self.spend(kind, c["challenge"])
        return auth + hashlib.sha256(client).digest()

    def add_key(self, d, conf):
        self.check("add", d, conf)
        key, alg, cred = unb64(d["key"]), d["alg"], d["id"]
        if alg not in (-7, -257) or not 60 < len(key) < 1200 or not re.fullmatch(r"[\w-]{16,1400}", cred):
            raise ValueError("неизвестный вид ключа")
        pem = "-----BEGIN PUBLIC KEY-----\n" + base64.encodebytes(key).decode() + "-----END PUBLIC KEY-----\n"
        if subprocess.run(["openssl", "pkey", "-pubin", "-noout"], input=pem.encode(), capture_output=True, timeout=10).returncode:
            raise ValueError("ключ не читается")
        with self.lock:
            if len(self.keys) >= 20 or any(k["id"] == cred for k in self.keys):
                raise ValueError("ключ уже добавлен или их слишком много")
            keys = [*self.keys, {"id": cred, "pem": pem, "site": conf["domain"], "name": str(d.get("name", ""))[:40] or "Устройство", "added": int(time.time())}]
            save(self.file, keys)
            self.keys = keys

    def del_key(self, cred):
        with self.lock:
            keys = [k for k in self.keys if k["id"] != cred]
            save(self.file, keys)
            self.keys = keys

    def use_key(self, d, conf):
        key = next((k for k in self.keys if k["id"] == d["id"]), None)
        if not key:
            raise ValueError("ключ не добавлен на этом сервере")
        signed, sig = self.check("get", d, conf), unb64(d["sig"])
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in (("pem", key["pem"].encode()), ("sig", sig)):
                with open(os.path.join(tmp, name), "wb") as f:
                    f.write(data)
            r = subprocess.run(["openssl", "dgst", "-sha256", "-verify", tmp + "/pem", "-signature", tmp + "/sig"], input=signed, capture_output=True, timeout=10)
        if r.returncode:
            raise ValueError("подпись не подходит")


# --- Страница ---

class Handler(BaseHTTPRequestHandler):
    protocol_version, timeout, server_version, sys_version = "HTTP/1.1", 30, "monitoring", ""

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
    def ip(self):
        return self.proxied("X-Real-IP") or self.client_address[0]

    @property
    def conf(self):
        # Отпечаток привязан к адресу, поэтому на красивом адресе проверяется он
        name = self.proxied("X-Site-Name")
        return {**self.server.conf, "domain": name, "origin": "https://" + name} if name else self.server.conf

    @property
    def secure(self):
        return isinstance(self.connection, ssl.SSLSocket) or bool(self.proxied("X-Site-Name"))

    def logged(self):
        try:
            c = http.cookies.SimpleCookie(self.headers.get("Cookie", "")).get(self.cookie_name)
        except http.cookies.CookieError:
            return False
        return bool(c) and self.server.auth.valid(c.value)

    def enter(self):
        self.json({"ok": True}, Set_Cookie=f"{self.cookie_name}={self.server.auth.token()}; Max-Age={SESSION}" + self.cookie)

    @property
    def cookie_name(self):
        # Имена разные: браузер не даёт http:// заменить cookie, полученную по https:// на том же адресе
        return "mon" if self.secure else "mon-http"

    @property
    def cookie(self):
        return "; Path=/; HttpOnly; SameSite=Strict" + ("; Secure" if self.secure else "")

    def do_GET(self):
        path, auth, conf = self.path.partition("?")[0], self.server.auth, self.conf
        if path == "/":
            zipped = "gzip" in self.headers.get("Accept-Encoding", "")
            return self.send(200, self.server.page_gz if zipped else self.server.page, "text/html", **({"Content_Encoding": "gzip"} if zipped else {}))
        if path == "/api/hello":
            # До входа видно только это: включён ли HTTPS и добавлен ли хоть один отпечаток
            return self.json({"logged": self.logged(), "domain": conf["domain"], "keys": any(k.get("site") == conf["domain"] for k in auth.keys), "challenge": auth.challenge("get")})
        if path == "/finder":
            return self.send(200, FINDER.encode(), "text/html", **{"Content-Security-Policy": FINDER_CSP})
        if not path.startswith("/api/"):
            return self.error("Нет такой страницы", 404)
        if not self.logged():
            return self.error("Нужно войти", 401)
        if path == "/api/state":
            return self.json(self.server.monitor.state())
        if path == "/api/history":
            with self.server.monitor.lock:
                return self.json(self.server.monitor.history)
        if path == "/api/speed":
            return self.json(self.server.speed.state())
        if path == "/api/speed/servers":
            return self.json(self.server.speed.nearest())
        if path == "/api/keys":
            return self.json({"user": auth.name, "uid": b64(hashlib.sha256(auth.secret).digest()[:16]), "challenge": auth.challenge("add"),
                              "keys": [{k: x.get(k, "") for k in ("id", "name", "added", "site")} for x in auth.keys]})
        self.error("Нет такой страницы", 404)

    def do_POST(self):
        # Заголовок X-Panel чужая страница поставить не может: защита от поддельных запросов
        size = self.headers.get("Content-Length", "")
        if self.headers.get("X-Panel") != "1" or not size.isdecimal() or int(size) > 16384:
            return self.error("Неверный запрос")
        try:
            d = json.loads(self.rfile.read(int(size)))
            if not isinstance(d, dict):
                raise ValueError
        except ValueError:
            return self.error("Неверный запрос")
        ip, auth, conf = self.ip, self.server.auth, self.conf
        if self.path == "/api/login":
            if auth.login(ip, str(d.get("user", "")).strip(), str(d.get("pass", ""))):
                print(f"Вход по паролю: {ip}", flush=True)
                return self.enter()
            wait = auth.wait(ip)
            print(f"Неверный пароль: {ip}", flush=True)
            return self.error(f"Слишком много попыток. Подождите {max(1, round(wait / 60))} мин." if wait else "Логин или пароль не подходят", 403)
        if self.path == "/api/logout":
            return self.json({"ok": True}, Set_Cookie=f"{self.cookie_name}=; Max-Age=0" + self.cookie)
        if self.path not in ("/api/key/login", "/api/key/add", "/api/key/del", "/api/speed/start", "/api/speed/stop"):
            return self.error("Нет такой страницы", 404)
        if self.path != "/api/key/login" and not self.logged():
            return self.error("Нужно войти", 401)
        if self.path == "/api/speed/stop":
            self.server.speed.stop()
            print(f"Проверка скорости остановлена: {ip}", flush=True)
            return self.json({"ok": True})
        if self.path == "/api/speed/start":
            server = str(d.get("server") or "")
            if server and not re.fullmatch(r"[0-9]{1,8}", server):
                return self.error("Неверный запрос")
            problem = self.server.speed.start(server, d.get("vpn") is True)
            if problem:
                return self.error(problem, 409)
            print(f"Проверка скорости{' через VPN' if d.get('vpn') is True else ''}: {ip}", flush=True)
            return self.json({"ok": True})
        if self.path == "/api/key/del":
            auth.del_key(d.get("id"))
            return self.json({"ok": True})
        if not (conf["domain"] and self.secure):
            return self.error("Вход по отпечатку работает только по HTTPS")
        try:
            if self.path == "/api/key/add":
                auth.add_key(d, conf)
                print(f"Добавлен отпечаток: {ip}", flush=True)
                return self.json({"ok": True})
            auth.use_key(d, conf)
        except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as e:
            print(f"Отпечаток не принят: {ip}: {e!r}", flush=True)
            return self.error("Отпечаток не подошёл. Обновите страницу и попробуйте ещё раз или войдите по паролю.", 403)
        print(f"Вход по отпечатку: {ip}", flush=True)
        self.enter()


class Server(ThreadingHTTPServer):
    daemon_threads, allow_reuse_address, request_queue_size = True, True, 32

    def __init__(self, conf):
        self.conf, self.auth, self.monitor, self.speed = conf, Auth(), Monitor(), Speed()
        # Отпечаток работает только на своём адресе. У добавленных до красивых адресов он не записан: это основной домен
        if conf["domain"] and any("site" not in k for k in self.auth.keys):
            self.auth.keys = [{"site": conf["domain"], **k} for k in self.auth.keys]
            save(self.auth.file, self.auth.keys)
        with open(PAGE, "rb") as f:
            self.page = f.read()
        self.page_gz = gzip.compress(self.page, 9)
        js = re.search(rb"<script>(.*?)</script>", self.page, re.S)[1]
        self.csp = ("default-src 'none'; connect-src 'self'; frame-src 'self'; img-src data:; font-src https://fonts.gstatic.com; "
                    "style-src 'unsafe-inline' https://fonts.googleapis.com; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; "
                    f"script-src 'sha256-{base64.b64encode(hashlib.sha256(js).digest()).decode()}'")
        self.tls, self.slots = None, threading.BoundedSemaphore(60)
        if conf["domain"]:
            self.tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            try:
                self.tls.load_cert_chain(os.path.join(CONF, "cert.pem"), os.path.join(CONF, "key.pem"))
            except OSError as e:
                if not conf["http"]:
                    sys.exit(f"HTTPS не работает, сертификат не читается: {e}. Включите http:// в monitoring.sh, пункт 3")
                self.tls = None
                print(f"HTTPS не работает, сертификат не читается: {e}", flush=True)
        super().__init__(("0.0.0.0", conf["port"]), Handler)

    def process_request(self, request, addr):
        if not self.slots.acquire(blocking=False):
            return self.shutdown_request(request)
        super().process_request(request, addr)

    def process_request_thread(self, request, addr):
        # Шифрование включается здесь, а не при приёме: медленный клиент не задержит остальных
        try:
            request.settimeout(20)
            if self.tls:
                if request.recv(1, socket.MSG_PEEK) == b"\x16":
                    request = self.tls.wrap_socket(request, server_side=True)
                elif not self.conf["http"]:
                    return  # HTTPS включён: на http:// не отвечаем совсем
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
    try:
        c = dict(x.split("=", 1) for x in read(os.path.join(CONF, "config")).split())
        port, domain = int(c["PORT"]), c.get("DOMAIN", "")
    except (OSError, ValueError, KeyError):
        sys.exit("Нет настроек: установите веб-сервер скриптом monitoring.sh")
    conf = {"port": port, "domain": domain, "http": c.get("HTTP") == "on", "origin": f"https://{domain}" + ("" if port == 443 else f":{port}")}
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    server = Server(conf)
    threading.Thread(target=server.monitor.run, daemon=True).start()
    threading.Thread(target=server.monitor.naming, daemon=True).start()
    print(f"Веб-сервер: порт {port}, {('https и http' if conf['http'] else 'https') if domain else 'http'}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
