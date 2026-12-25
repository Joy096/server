#!/usr/bin/env python3
"""Миры Minecraft Bedrock для minecraft_bedrock.sh: распаковать файл .mcworld, собрать его из копии,
перенести вещи игрока с планшета. Нужен только стандартный Python.

  unpack АРХИВ ПАПКА      распаковать мир в новую папку, напечатать его параметры (JSON)
  players МИР             отпечатки записей игроков (JSON), чтобы потом узнать, кто заходил
  bind МИР ОТПЕЧАТКИ      отдать запись владельца планшета игроку, который зашёл после снятия отпечатков
  pack КОПИЯ.zip          собрать .mcworld из копии скрипта и вывести его в stdout

Одиночная игра хранит владельца мира под ключом «~local_player», а сервер ищет игрока по учётной записи:
«player_server_<номер>», номер появляется при первом входе (ошибка BDS-5121). bind кладёт первую запись на место второй.
Мир при players и bind должен быть закрыт (сервер остановлен).
"""
import hashlib, json, os, re, shutil, struct, sys, tarfile, tempfile, zipfile, zlib

LOCAL = b"~local_player"
SERVER = b"player_server_"
BLOCK = 32768


def fail(text):
    sys.exit("❌ " + text)


# --- База мира (LevelDB). Читаются только нужные блоки, поэтому размер мира не важен ---

def varint(b, p):
    r = s = 0
    while True:
        c = b[p]
        p += 1
        r |= (c & 127) << s
        s += 7
        if c < 128:
            return r, p


def to_varint(n):
    out = bytearray()
    while n > 127:
        out.append(n & 127 | 128)
        n >>= 7
    out.append(n)
    return bytes(out)


def chunk(b, p):
    n, p = varint(b, p)
    return b[p:p + n], p + n


def crc_table():
    for i in range(256):
        for _ in range(8):
            i = i >> 1 ^ (0x82F63B78 if i & 1 else 0)
        yield i


CRC = list(crc_table())


def crc(data):
    c = 0xFFFFFFFF
    for x in data:
        c = CRC[(c ^ x) & 255] ^ c >> 8
    c ^= 0xFFFFFFFF
    return (c >> 15 | c << 17) + 0xA282EAD8 & 0xFFFFFFFF


def log_records(path):
    """Записи журнала LevelDB. Оборванный хвост пропускается, как и в самой игре."""
    with open(path, "rb") as f:
        data = f.read()
    p, part = 0, b""
    while p + 7 <= len(data):
        left = BLOCK - p % BLOCK
        size, kind = struct.unpack_from("<HB", data, p + 4)
        if left < 7 or not kind:
            p += left
            continue
        body = data[p + 7:p + 7 + size]
        if len(body) < size:
            return
        p += 7 + size
        part = body if kind in (1, 2) else part + body
        if kind in (1, 4):
            yield part


def write_log(path, record):
    out, first = bytearray(), True
    while True:
        left = BLOCK - len(out) % BLOCK
        if left < 7:
            out += bytes(left)
            continue
        body, record = record[:left - 7], record[left - 7:]
        kind = (1 if first else 4) if not record else (2 if first else 3)
        out += struct.pack("<IHB", crc(bytes([kind]) + body), len(body), kind) + body
        first = False
        if not record:
            break
    with open(path, "xb") as f:
        f.write(out)
        f.flush()
        os.fsync(f.fileno())


class Table:
    def __init__(self, path):
        self.f = open(path, "rb")
        self.f.seek(-48, 2)
        foot = self.f.read(48)
        if foot[-8:] != bytes.fromhex("57fb808b247547db"):
            raise ValueError("файл базы повреждён")
        p = varint(foot, varint(foot, 0)[1])[1]
        at, p = varint(foot, p)
        self.index = list(self.block(at, varint(foot, p)[0]))

    def block(self, at, size):
        self.f.seek(at)
        raw = self.f.read(size + 1)
        raw, kind = raw[:-1], raw[-1]
        if kind in (2, 4):
            raw = zlib.decompress(raw, 15 if kind == 2 else -15)
        elif kind:
            raise ValueError(f"неизвестное сжатие {kind}")
        end = len(raw) - 4 - 4 * struct.unpack("<I", raw[-4:])[0]
        p, key = 0, b""
        while p < end:
            same, p = varint(raw, p)
            new, p = varint(raw, p)
            size, p = varint(raw, p)
            key = key[:same] + raw[p:p + new]
            p += new
            yield key, raw[p:p + size]
            p += size

    def scan(self, prefix):
        for last, where in self.index:
            if last[:-8] < prefix:
                continue
            at, p = varint(where, 0)
            for key, val in self.block(at, varint(where, p)[0]):
                if key[:-8].startswith(prefix):
                    yield key[:-8], int.from_bytes(key[-8:], "little"), val
                elif key[:-8] > prefix:
                    return


class World:
    def __init__(self, path):
        self.db = os.path.join(path, "db")
        with open(os.path.join(self.db, "CURRENT")) as f:
            manifest = f.read().strip()
        if not re.fullmatch(r"MANIFEST-\d+", manifest):
            raise ValueError("файл CURRENT повреждён")
        self.files, self.next, self.seq, log, prev = {}, 0, 0, 0, 0
        for r in log_records(os.path.join(self.db, manifest)):
            p = 0
            while p < len(r):
                tag, p = varint(r, p)
                if tag == 1:
                    _, p = chunk(r, p)
                elif tag in (2, 3, 4, 9):
                    n, p = varint(r, p)
                    if tag == 2:
                        log = n
                    elif tag == 3:
                        self.next = n
                    elif tag == 4:
                        self.seq = max(self.seq, n)
                    else:
                        prev = n
                elif tag == 5:
                    _, p = varint(r, p)
                    _, p = chunk(r, p)
                elif tag == 6:
                    _, p = varint(r, p)
                    n, p = varint(r, p)
                    self.files.pop(n, None)
                elif tag == 7:
                    _, p = varint(r, p)
                    n, p = varint(r, p)
                    _, p = varint(r, p)
                    low, p = chunk(r, p)
                    high, p = chunk(r, p)
                    self.files[n] = low[:-8], high[:-8]
                else:
                    raise ValueError(f"неизвестная запись {tag} в списке файлов")
        if not self.next:
            raise ValueError("список файлов базы пуст")
        self.numbers = {int(m[1]): x for x in os.listdir(self.db) if (m := re.fullmatch(r"(\d+)\.(?:log|ldb|sst)", x))}
        self.logs = []
        for n in sorted(n for n, x in self.numbers.items() if x.endswith(".log") and (n >= log or n == prev)):
            for r in log_records(os.path.join(self.db, self.numbers[n])):
                seq, count = struct.unpack_from("<QI", r)
                p = 12
                for i in range(count):
                    kind = r[p]
                    key, p = chunk(r, p + 1)
                    val, p = chunk(r, p) if kind else (b"", p)
                    if key.startswith((LOCAL, SERVER)):
                        self.logs.append((key, seq + i << 8 | kind, val))
                self.seq = max(self.seq, seq + count - 1)

    def scan(self, prefix):
        """Все живые записи с ключом на prefix: побеждает последняя, удалённые не возвращаются."""
        found = {}

        def put(key, tag, val):
            if key not in found or found[key][0] < tag:
                found[key] = tag, val

        for n, (low, high) in self.files.items():
            if high >= prefix and low[:len(prefix)] <= prefix:
                t = Table(os.path.join(self.db, self.numbers[n]))
                with t.f:
                    for x in t.scan(prefix):
                        put(*x)
        for x in self.logs:
            if x[0].startswith(prefix):
                put(*x)
        return {k: v for k, (tag, v) in found.items() if tag & 255}

    def write(self, puts, deletes):
        """Изменения ложатся отдельным новым журналом: прежние файлы не меняются, игра подхватит его при запуске."""
        batch = struct.pack("<QI", self.seq + 1, len(puts) + len(deletes))
        for k, v in puts.items():
            batch += b"\1" + to_varint(len(k)) + k + to_varint(len(v)) + v
        for k in deletes:
            batch += b"\0" + to_varint(len(k)) + k
        n = max([self.next, *self.numbers]) + 1
        path = os.path.join(self.db, f"{n:06d}.log")
        write_log(path, batch)
        st = os.stat(self.db)
        os.chown(path, st.st_uid, st.st_gid)


def prints(world):
    return {k.decode("latin-1"): hashlib.sha256(v).hexdigest() for k, v in world.scan(SERVER).items()}


def bind(path, before):
    world = World(path)
    local = world.scan(LOCAL).get(LOCAL)
    if not local:
        fail("В мире нет вещей с планшета: возможно, они уже перенесены.")
    came = [k for k, v in prints(world).items() if before.get(k) != v]
    if len(came) != 1:
        fail("Игрок ещё не заходил на сервер." if not came else "На сервер зашли сразу несколько игроков, не понять, чьи вещи.")
    world.write({came[0].encode("latin-1"): local}, [LOCAL])
    if World(path).scan(SERVER).get(came[0].encode("latin-1")) != local:
        fail("Запись вещей не прошла проверку.")


# --- Параметры мира (level.dat) ---

def nbt(b, p, kind):
    if kind in (1, 2, 3, 4, 5, 6):
        fmt = "<" + "bhiqfd"[kind - 1]
        return struct.unpack_from(fmt, b, p)[0], p + struct.calcsize(fmt)
    if kind == 8:
        n = struct.unpack_from("<H", b, p)[0]
        return b[p + 2:p + 2 + n].decode("utf-8", "replace"), p + 2 + n
    if kind in (7, 11, 12):
        n = struct.unpack_from("<i", b, p)[0]
        return None, p + 4 + n * {7: 1, 11: 4, 12: 8}[kind]
    if kind == 9:
        sub, n = struct.unpack_from("<bi", b, p)
        p, out = p + 5, []
        for _ in range(n if sub else 0):
            v, p = nbt(b, p, sub)
            out.append(v)
        return out, p
    if kind == 10:
        out = {}
        while b[p]:
            sub = b[p]
            name, p = nbt(b, p + 1, 8)
            out[name], p = nbt(b, p, sub)
        return out, p + 1
    raise ValueError("файл level.dat повреждён")


def info(path):
    with open(os.path.join(path, "level.dat"), "rb") as f:
        b = f.read()[8:]
    d = nbt(b, nbt(b, 1, 8)[1], 10)[0]
    ver = d.get("lastOpenedWithVersion") or []
    return {
        "name": re.sub(r"§.|[\x00-\x1f;]", "", str(d.get("LevelName", "")))[:60].strip(),
        "version": ".".join(str(x) for x in ver[:3]),
        "gamemode": {1: "creative", 2: "adventure"}.get(d.get("GameType"), "survival"),
        "difficulty": {0: "peaceful", 1: "easy", 3: "hard"}.get(d.get("Difficulty"), "normal"),
        "cheats": "true" if d.get("commandsEnabled") else "false",
        "local": bool(World(path).scan(LOCAL)),
    }


# --- Файлы мира ---

def members(path):
    """Обычные файлы архива zip или tar: (имя, размер, открыть)."""
    if zipfile.is_zipfile(path):
        z = zipfile.ZipFile(path)
        return [(x.filename, x.file_size, lambda x=x: z.open(x)) for x in z.infolist() if not x.is_dir()]
    with open(path, "rb") as f:
        if f.read(262)[257:] != b"ustar":
            fail("Это не файл мира: нужен .mcworld, .zip или папка мира.")
    t = tarfile.open(path, "r:")
    return [(x.name, x.size, lambda x=x: t.extractfile(x)) for x in t if x.isreg()]


def unpack(path, dest):
    files = members(path)
    names = {x[0].replace("\\", "/") for x in files}
    # Мир может лежать в корне архива или в папке внутри него
    roots = sorted((n[:-9] for n in names if (n == "level.dat" or n.endswith("/level.dat")) and n[:-9] + "db/CURRENT" in names),
                   key=lambda n: n.count("/"))
    if not roots:
        fail("Это не мир Minecraft Bedrock: в файле нет level.dat и папки db.")
    if len(roots) > 1 and roots[0].count("/") == roots[1].count("/"):
        fail("В файле несколько миров. Нужен один.")
    root = roots[0]
    files = [(n.replace("\\", "/")[len(root):], s, o) for n, s, o in files if n.replace("\\", "/").startswith(root)]
    os.makedirs(dest)
    if len(files) > 50000 or sum(x[1] for x in files) > shutil.disk_usage(dest).free - 2 ** 30:
        fail("Мир слишком большой: на сервере не хватит места.")
    for name, size, opener in files:
        parts = name.split("/")
        if any(x in ("", ".", "..") or "\0" in x for x in parts):
            fail("В архиве недопустимые имена файлов.")
        target = os.path.join(dest, *parts)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with opener() as src, open(target, "xb") as out:
            left = size
            while data := src.read(min(left, 2 ** 20)):
                out.write(data)
                left -= len(data)
        if left:
            fail("Файл мира загружен не полностью или повреждён.")
    return info(dest)


def pack(path):
    with zipfile.ZipFile(path) as z, tempfile.TemporaryFile(dir=os.path.dirname(path)) as tmp:
        roots = sorted(x[:-9] for x in z.namelist() if re.search(r"(^|/)worlds/[^/]+/level\.dat$", x))
        if not roots:
            fail("В копии нет мира.")
        with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as out:
            for x in z.infolist():
                if x.filename.startswith(roots[0]) and not x.is_dir():
                    with z.open(x) as src, out.open(x.filename[len(roots[0]):], "w", force_zip64=False) as dst:
                        shutil.copyfileobj(src, dst, 2 ** 20)
        tmp.seek(0)
        shutil.copyfileobj(tmp, sys.stdout.buffer, 2 ** 20)


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    try:
        if cmd == "unpack":
            print(json.dumps(unpack(*args), ensure_ascii=False))
        elif cmd == "players":
            print(json.dumps(prints(World(args[0]))))
        elif cmd == "bind":
            with open(args[1], encoding="utf-8") as f:
                bind(args[0], json.load(f))
        elif cmd == "pack":
            pack(args[0])
        else:
            fail("Неизвестная команда.")
    except (OSError, ValueError, KeyError, IndexError, struct.error, zlib.error, zipfile.BadZipFile, tarfile.TarError, EOFError, RuntimeError, NotImplementedError) as e:
        print(f"Подробности: {type(e).__name__}: {e}", file=sys.stderr)
        fail("Файл мира повреждён или не читается.")


if __name__ == "__main__":
    main()
