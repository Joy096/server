#!/usr/bin/env python3
"""Outline Manager в браузере: вход по паролю или отпечатку и официальная страница Outline Manager.

Ставится и настраивается скриптом outline_vpn.sh (пункт 8). Страница собрана из официального кода без изменений
(.github/workflows/outline_web.yml). Адрес управления Outline остаётся на сервере: браузер обращается сюда,
а эта программа передаёт запрос в Outline и сверяет отпечаток его сертификата, как программа Outline Manager.
Нужен только стандартный Python (подпись отпечатка проверяет openssl). Вход устроен так же, как в monitoring.py.
"""
import base64, hashlib, hmac, http.client, http.cookies, json, os, re, secrets, signal, socket, ssl, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

CONF = os.environ.get("OUTLINE_WEB_CONF", "/etc/outline-web")
STATE = os.environ.get("STATE_DIRECTORY", "/var/lib/outline-web")
HERE = os.path.dirname(os.path.abspath(__file__))
SITE = os.path.join(HERE, "site")     # собранная страница Outline Manager
SESSION = 30 * 86400                  # вход помнится 30 дней
MIME = {"html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "json": "application/json", "css": "text/css", "svg": "image/svg+xml",
        "png": "image/png", "ico": "image/x-icon", "woff2": "font/woff2", "txt": "text/plain; charset=utf-8"}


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
        user = load(os.path.join(CONF, "user.json"), None) or sys.exit("Не задан логин: запустите outline_vpn.sh, пункт 8")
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


# --- Серверы Outline ---

def outline(server, method, path, body=None, kind=None):
    """Запрос в Outline. Сертификат у него самоподписанный, поэтому сверяется отпечаток, и только потом уходит адрес управления."""
    url = urlsplit(server["apiUrl"])
    c = http.client.HTTPSConnection(url.hostname, url.port, context=ssl._create_unverified_context(), timeout=30)
    try:
        c.connect()
        if not hmac.compare_digest(hashlib.sha256(c.sock.getpeercert(True)).hexdigest(), server["certSha256"].lower()):
            raise OSError("сертификат Outline не тот, что в строке apiUrl")
        c.request(method, url.path + path, body, {"Content-Type": kind} if kind else {})
        r = c.getresponse()
        return r.status, r.read(), r.getheader("Content-Type") or "text/plain"
    finally:
        c.close()


# --- Страница ---

# Выполняется до официальной программы: отдаёт ей список серверов и добавляет кнопку входа и отпечатков
BOOT = """(()=>{const ids=%s,urls=ids.map(i=>location.origin+'/api/'+i),L=localStorage;
L.setItem('manualServers',JSON.stringify(urls.map(apiUrl=>({apiUrl}))));
if(urls.length&&!urls.some(u=>L.getItem('lastDisplayedServer')==='manual:'+u))L.setItem('lastDisplayedServer','manual:'+urls[0]);
// Окна Outline Manager шире экрана телефона: показываем страницу чуть мельче
if(Math.min(screen.width,innerWidth)<520){const v=document.querySelector('meta[name=viewport]');if(v)v.content='width=520'}
// Вход закончился: на страницу входа
const f=window.fetch;window.fetch=async(...a)=>{const r=await f(...a);if(r.status===401)location.href='/_web/';return r};
// Если над таблицей ключей мало места, подсказка уезжает под левую панель: пока она видна, держим её справа, у «Поделиться»
customElements.whenDefined('outline-help-bubble').then(()=>{const P=customElements.get('outline-help-bubble').prototype,h=P.show;
if(h)P.show=function(...x){h.apply(this,x);const g=()=>{if(this.hasAttribute('hidden'))return clearInterval(t);this.refit();
const r=this.id==='getConnectedHelpBubble'&&this.positionTarget?.getBoundingClientRect(),c=this.style;if(!r||!r.width)return;
if(this.getBoundingClientRect().right<r.right-60){c.maxWidth=c.maxHeight='none';c.left=r.right-this.offsetWidth-20+'px';c.top=Math.max(0,r.top-this.offsetHeight-20)+'px'}},t=setInterval(g,300);g()}});
// В невысоком окне список серверов слева сжимался до нуля: пусть прокручивается вся панель
customElements.whenDefined('app-root').then(()=>{let n=0;const w=()=>{const s=document.querySelector('app-root')?.shadowRoot,c=s?.querySelector('#appDrawer')?.shadowRoot?.querySelector('#contentContainer');
if(!c)return ++n<100&&setTimeout(w,100);const e=document.createElement('style');e.textContent='#appDrawer .servers{flex:1 0 auto;scrollbar-width:none}';s.append(e);c.style.cssText+=';overflow-y:auto;scrollbar-width:thin;scrollbar-color:#5f6b70 transparent'};w()});
// Окно «Поделитесь доступом»: шрифт крупнее (просьба Vitalii)
customElements.whenDefined('outline-share-dialog').then(()=>{const P=customElements.get('outline-share-dialog').prototype,o=P.open;
if(o)P.open=function(...x){const r=this.shadowRoot;if(r&&!r.querySelector('#big')){const e=document.createElement('style');e.id='big';
e.textContent='#dialog-header h3{font-size:21px;line-height:28px}#dialog-header p{font-size:16px;line-height:23px;max-width:none}#selectableInviteText,#selectableAccessKey{font-size:16px;line-height:23px;scrollbar-width:thin}#selectableAccessKey pre{font-size:15px;margin:0;overflow-wrap:anywhere}paper-button{font-size:15px}#dialog{padding:0 24px}#dialog-header{margin-bottom:14px}.button-row{margin:14px 0}#selectableInviteText{flex:0 1 auto;min-height:80px}#selectableAccessKey{flex:none;padding:14px 18px}';
r.append(e)}return o.apply(this,x)}});
addEventListener('DOMContentLoaded',()=>{const a=document.createElement('a');a.href='/_web/#set';a.title='Вход и отпечатки';a.setAttribute('aria-label',a.title);
a.style.cssText='position:fixed;top:6px;right:6px;z-index:50;width:40px;height:40px;display:grid;place-items:center;color:#9aa5ab';
a.innerHTML='<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="8" r="4"/><path d="M4 21c0-4.4 3.6-7 8-7s8 2.6 8 7"/></svg>';document.body.append(a)})})()"""


class Handler(BaseHTTPRequestHandler):
    protocol_version, timeout, server_version, sys_version = "HTTP/1.1", 30, "outline-web", ""

    def log_message(self, *a):
        pass

    def send(self, code, body=b"", kind="application/json", **headers):
        self.send_response(code)
        if code not in (204, 304):
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
        for k, v in {"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "X-Frame-Options": "DENY", **headers}.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        if code not in (204, 304):
            self.wfile.write(body)

    def json(self, data, code=200, **headers):
        self.send(code, json.dumps(data, ensure_ascii=False).encode(), "application/json; charset=utf-8", **headers)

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
        return "outline" if self.secure else "outline-http"

    @property
    def cookie(self):
        return "; Path=/; HttpOnly; SameSite=Strict" + ("; Secure" if self.secure else "")

    def body(self):
        """Тело запроса или None, если запрос пришёл с чужой страницы или слишком большой."""
        size = self.headers.get("Content-Length") or "0"
        # Origin ставит сам браузер, чужая страница его не подделает. Соседние программы на других портах для cookie «свои», поэтому проверка нужна
        origin = self.headers.get("Origin", "")
        if origin.partition("://")[2] != self.headers.get("Host", "-") or not size.isdecimal() or int(size) > 65536 or self.headers.get("Transfer-Encoding"):
            return None
        return self.rfile.read(int(size))

    def do_GET(self):
        path, auth, conf = self.path.partition("?")[0], self.server.auth, self.conf
        if path == "/_web/":
            return self.send(200, self.server.login, "text/html; charset=utf-8", Content_Security_Policy=self.server.csp)
        if path == "/_web/hello":
            # До входа видно только это: включён ли HTTPS и добавлен ли хоть один отпечаток
            return self.json({"logged": self.logged(), "domain": conf["domain"], "keys": any(k.get("site") == conf["domain"] for k in auth.keys), "challenge": auth.challenge("get")})
        if not self.logged():
            if path == "/":
                return self.send(302, Location="/_web/")
            return self.error("Нужно войти", 401)
        if path == "/_web/keys":
            return self.json({"user": auth.name, "uid": b64(hashlib.sha256(auth.secret).digest()[:16]), "challenge": auth.challenge("add"),
                              "keys": [{k: x.get(k, "") for k in ("id", "name", "added", "site")} for x in auth.keys]})
        if path == "/_web/boot.js":
            return self.send(200, (BOOT % json.dumps(list(self.server.outlines))).encode(), MIME["js"])
        if path.startswith("/api/"):
            return self.proxy(None)
        self.static(path)

    def static(self, path):
        name = "index.html" if path == "/" else path.lstrip("/")
        file = os.path.realpath(os.path.join(SITE, name))
        if not file.startswith(os.path.realpath(SITE) + os.sep) or not os.path.isfile(file):
            return self.error("Нет такой страницы", 404)
        if name == "index.html":
            return self.send(200, self.server.page, MIME["html"])
        st = os.stat(file)
        tag = f'"{int(st.st_mtime)}-{st.st_size}"'
        cache = {"Cache_Control": "private, no-cache", "ETag": tag, "Vary": "Accept-Encoding"}
        if self.headers.get("If-None-Match") == tag:
            return self.send(304, **cache)
        if "gzip" in self.headers.get("Accept-Encoding", "") and os.path.isfile(file + ".gz"):
            file, cache["Content_Encoding"] = file + ".gz", "gzip"
        with open(file, "rb") as f:
            self.send(200, f.read(), MIME.get(name.rpartition(".")[2], "application/octet-stream"), **cache)

    def proxy(self, body):
        """/api/<код сервера>/... уходит в Outline этого сервера. Адрес управления браузер не видит."""
        m = re.fullmatch(r"/api/([0-9a-f]{12})(/[\w./?=&%-]*)", self.path)
        server = self.server.outlines.get(m[1]) if m else None
        if not server or ".." in self.path:
            return self.error("Нет такого сервера Outline", 404)
        try:
            code, data, kind = outline(server, self.command, m[2], body, self.headers.get("Content-Type"))
        except (OSError, http.client.HTTPException) as e:
            print(f"Outline не отвечает: {urlsplit(server['apiUrl']).hostname}: {e}", flush=True)
            return self.error("Outline не отвечает", 502)
        self.send(code, data, kind)

    def change(self):
        body = self.body()
        if body is None:
            return self.error("Неверный запрос")
        if not self.logged():
            return self.error("Нужно войти", 401)
        self.proxy(body)

    do_PUT = do_DELETE = change

    def do_POST(self):
        if self.path.startswith("/api/"):
            return self.change()
        try:
            d = json.loads(self.body() or b"")
            if not isinstance(d, dict):
                raise ValueError
        except ValueError:
            return self.error("Неверный запрос")
        ip, auth, conf = self.ip, self.server.auth, self.conf
        if self.path == "/_web/login":
            if auth.login(ip, str(d.get("user", "")).strip(), str(d.get("pass", ""))):
                print(f"Вход по паролю: {ip}", flush=True)
                return self.enter()
            wait = auth.wait(ip)
            print(f"Неверный пароль: {ip}", flush=True)
            return self.error(f"Слишком много попыток. Подождите {max(1, round(wait / 60))} мин." if wait else "Логин или пароль не подходят", 403)
        if self.path == "/_web/logout":
            return self.json({"ok": True}, Set_Cookie=f"{self.cookie_name}=; Max-Age=0" + self.cookie)
        if self.path not in ("/_web/key/login", "/_web/key/add", "/_web/key/del"):
            return self.error("Нет такой страницы", 404)
        if self.path != "/_web/key/login" and not self.logged():
            return self.error("Нужно войти", 401)
        if self.path == "/_web/key/del":
            auth.del_key(d.get("id"))
            return self.json({"ok": True})
        if not (conf["domain"] and self.secure):
            return self.error("Вход по отпечатку работает только по HTTPS")
        try:
            if self.path == "/_web/key/add":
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
        self.conf, self.auth = conf, Auth()
        # Код сервера в адресе: не раскрывает адрес управления и не меняется при перезапуске
        self.outlines = {hashlib.sha256(s["apiUrl"].encode()).hexdigest()[:12]: s for s in load(os.path.join(CONF, "servers.json"), [])}
        page = read(os.path.join(SITE, "index.html"))
        if "</head>" not in page:
            sys.exit("Страница Outline Manager повреждена: переустановите веб-версию (outline_vpn.sh, пункт 8)")
        self.page = page.replace("</head>", '<script src="/_web/boot.js"></script></head>', 1).encode()
        with open(os.path.join(HERE, "login.html"), "rb") as f:
            self.login = f.read()
        js = re.search(rb"<script>(.*?)</script>", self.login, re.S)[1]
        self.csp = ("default-src 'none'; connect-src 'self'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; "
                    f"script-src 'sha256-{base64.b64encode(hashlib.sha256(js).digest()).decode()}'")
        self.tls, self.slots = None, threading.BoundedSemaphore(60)
        if conf["domain"]:
            self.tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            try:
                self.tls.load_cert_chain(os.path.join(CONF, "cert.pem"), os.path.join(CONF, "key.pem"))
            except OSError as e:
                if not conf["http"]:
                    sys.exit(f"HTTPS не работает, сертификат не читается: {e}. Включите http:// в outline_vpn.sh, пункт 8")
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
        sys.exit("Нет настроек: установите веб-версию скриптом outline_vpn.sh, пункт 8")
    conf = {"port": port, "domain": domain, "http": c.get("HTTP") == "on", "origin": f"https://{domain}" + ("" if port == 443 else f":{port}")}
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    server = Server(conf)
    print(f"Outline Manager: порт {port}, {('https и http' if conf['http'] else 'https') if domain else 'http'}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
