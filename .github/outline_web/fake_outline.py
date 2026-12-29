"""Поддельный сервер Outline для проверки страницы: отвечает так же, как настоящий 1.13.0. fake_outline.py порт сертификат ключ"""
import json, ssl, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEYS = [{"id": str(i), "name": n, "password": "p", "port": 443, "method": "chacha20-ietf-poly1305", "accessUrl": f"ss://YTpi{i}@127.0.0.1:443/?outline=1"}
        for i, n in enumerate(("Мой телефон", "Ноутбук"))]
INFO = {"name": "Проверка", "serverId": "test", "metricsEnabled": False, "createdTimestampMs": 1767000000000, "version": "1.13.0",
        "portForNewAccessKeys": 443, "hostnameForAccessKeys": "127.0.0.1"}
BW = {"current": {"data": {"bytes": 0}, "timestamp": None}, "peak": {"data": {"bytes": 0}, "timestamp": None}}
STATS = {"server": {"tunnelTime": {"seconds": 0}, "dataTransferred": {"bytes": 0}, "bandwidth": BW, "locations": []}, "accessKeys": []}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def out(self, code, data=None):
        b = json.dumps(data).encode() if data is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if code != 204:
            self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path.partition("?")[0]
        if not path.startswith("/secret-path/"):
            return self.out(404, {})
        path = path[len("/secret-path"):].rstrip("/")
        if self.command == "GET":
            return self.out(200, {"/server": INFO, "/access-keys": {"accessKeys": KEYS}, "/experimental/server/metrics": STATS,
                                  "/metrics/transfer": {"bytesTransferredByUserId": {}}}.get(path, {}))
        if (self.command, path) == ("POST", "/access-keys"):
            KEYS.append({**KEYS[0], "id": str(len(KEYS) + 10), "name": ""})
            return self.out(201, KEYS[-1])
        if self.command == "DELETE" and path.startswith("/access-keys/"):
            KEYS[:] = [k for k in KEYS if k["id"] != path.split("/")[2]]
        if (self.command, path) == ("PUT", "/name"):
            INFO["name"] = json.loads(body)["name"]
        self.out(204)

    do_GET = do_POST = do_PUT = do_DELETE = any


s = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
c = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
c.load_cert_chain(sys.argv[2], sys.argv[3])
s.socket = c.wrap_socket(s.socket, server_side=True)
s.serve_forever()
