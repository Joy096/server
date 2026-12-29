#!/bin/bash

# Получаем реальный путь к скрипту
SCRIPT_PATH=$(realpath "$0")

# Удаляем скрипт после завершения
trap 'rm -f "$SCRIPT_PATH"' EXIT

# Проверка на root
if [[ $EUID -ne 0 ]]; then
    echo "❌ Этот скрипт должен выполняться от root!"
    exit 1
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

# Функция для установки AdGuard Home
install_adguard() {
  echo ""
  echo "Обновление списка пакетов и установка обновлений..."
  export DEBIAN_FRONTEND=noninteractive
  apt update && apt upgrade -y && apt autoremove -y && apt clean

    echo ""
    echo "Проверяем, используется ли порт 53..."
    if lsof -i :53 | grep -q systemd-resolve; then
        echo "⚠️  Порт 53 занят systemd-resolve, выполняем настройки..." # Оставляем предупреждение ⚠️, так как оно несет смысловую нагрузку

        # Отключаем DNSStubListener и настраиваем systemd-resolved
        mkdir -p /etc/systemd/resolved.conf.d
        echo -e "[Resolve]\nDNS=127.0.0.1\nDNSStubListener=no" | tee /etc/systemd/resolved.conf.d/adguardhome.conf >/dev/null

        # Обновляем resolv.conf
        mv /etc/resolv.conf /etc/resolv.conf.backup
        ln -s /run/systemd/resolve/resolv.conf /etc/resolv.conf

        # Перезапускаем systemd-resolved
        systemctl reload-or-restart systemd-resolved
        echo "✅ Настройки systemd-resolved применены."
    else
        echo "✅ Порт 53 свободен, настройка systemd-resolved не требуется."
    fi

    # Устанавливаем AdGuard Home через Snap
    echo ""
    echo "Устанавливаем AdGuard Home..."
    snap install adguard-home
    if [[ ! -d /var/snap/adguard-home ]]; then echo "❌ AdGuard Home не установился. Сообщение об ошибке выше."; return; fi

    # Порты 53 и 784 не открываем: открытый DNS используют для атак, а 784 устарел
    echo ""
    echo "Настраиваем брандмауэр..."
    fw_open 853
    echo "✅ Порт 853 (DNS over TLS) открыт. Порт 53 снаружи не открываем."

    first_setup || return

    # Панель после мастера обычно на порту 80: пока нет HTTPS, без этого порта в неё не зайти
    local addr port added=0
    addr=$(http_addr); port="${addr##*:}"
    if ! https_on && [[ "$port" =~ ^[0-9]+$ && "$addr" != 127.* ]]; then
        [[ -z "$(fw_rules "$port")" ]] && added=1      # закроем потом, только если порт открыли мы
        fw_open "$port"
    fi
    if https_on; then
        echo "✅ HTTPS уже включён."
    else
        echo ""
        echo "Теперь нужно включить HTTPS: без него DNS over TLS и DNS over HTTPS не работают."
        echo "Понадобится домен, который ведёт на этот сервер."
        if ask_yes "Включить HTTPS сейчас?"; then run_ssl; fi
    fi
    # Порт 80 при адресах без портов нужен nginx
    if https_on && (( added )) && ! [[ "$port" == 80 && -n "$(pretty_url adguard)" ]]; then
        fw_close "$port"
        echo "✅ Временно открытый порт панели ${port} закрыт."
    fi
    close_wizard_port

    echo ""
    if https_on; then echo "✅ Установка завершена."
    else
        get_server_ip
        echo "⚠️ AdGuard Home установлен, но HTTPS не включён, поэтому DNS снаружи пока не работает. Включите HTTPS: пункт 3."
        echo "   Панель: http://${SERVER_IP}:${port}"
    fi
    dns_info
    offer_close_53 || oracle_hint
}

# Ждёт, пока Vitalii пройдёт мастер первой настройки в браузере. Файл настроек появляется только в конце мастера
first_setup() {
    local a
    [[ -f "$AGH_YAML" ]] && return 0
    fw_open 3000
    get_server_ip
    echo ""
    echo -e "${YELLOW}Первая настройка AdGuard Home (в браузере)${NC}"
    echo "1. Откройте страницу: http://${SERVER_IP}:3000"
    echo "   Если она не открывается, временно откройте порт 3000 (TCP) в консоли Oracle:"
    echo "   Networking → Virtual cloud networks → ваша сеть → Security → Security List → Add Ingress Rules:"
    echo "   Source CIDR 0.0.0.0/0, IP Protocol TCP, Destination Port Range 3000"
    echo "2. Нажмите кнопку начала настройки."
    echo "3. Веб-интерфейс: все интерфейсы, порт 80. Если страница пишет, что порт занят, укажите 3000."
    echo "   DNS-сервер: все интерфейсы, порт 53 (снаружи он останется закрытым)."
    echo "4. Придумайте логин и пароль."
    echo "5. Дойдите до последней страницы мастера и вернитесь сюда."
    echo ""
    while true; do
        if ! read -rp "Мастер пройден? [Enter = проверить и продолжить, 0 = прервать]: " a || [[ "$a" == 0 ]]; then
            echo "⚠️ Первая настройка не завершена, порт 3000 оставлен открытым. Чтобы продолжить, выберите пункт 1 ещё раз."
            return 1
        fi
        [[ -f "$AGH_YAML" ]] && break
        echo "❌ Мастер ещё не завершён: настройки не сохранены. Дойдите в браузере до последней страницы и нажмите Enter."
    done
    echo "✅ Первая настройка завершена."
}

# Функция для удаления AdGuard Home
uninstall_adguard() {
    local port
    echo ""
    echo "Удаляем AdGuard Home..."
    snap remove adguard-home
    echo "✅ AdGuard Home удалён."

    # Закрываем порты в UFW
    echo ""
    echo "Закрываем порты в брандмауэре..."
    for port in 3000 53 853 784; do fw_close "$port"; done
    echo "✅ Порты 3000, 53, 853 и 784 закрыты."
    echo "   Уберите правила для этих портов и в консоли Oracle (Security List), если они там есть."

    echo ""
    echo "Восстанавливаем настройки systemd-resolved..."
    rm -f /etc/systemd/resolved.conf.d/adguardhome.conf
    mv /etc/resolv.conf.backup /etc/resolv.conf 2>/dev/null
    systemctl reload-or-restart systemd-resolved
    echo "✅ Systemd-resolved восстановлен."

    # Автокопия и вспомогательный скрипт резервной копии (сами копии на Google Drive остаются)
    rm -f /etc/cron.d/adguard-backup /usr/local/sbin/adguard-backup.sh
}

# --- Резервная копия настроек на Google Drive ---
# Вспомогательный скрипт кладётся в отдельный файл: автокопия по расписанию (cron) запускается уже без этого меню
BACKUP_TOOL="/usr/local/sbin/adguard-backup.sh"

install_backup_tool() {
    if ! command -v python3 >/dev/null 2>&1; then
        echo "Устанавливаю python3..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1
    fi
    cat > "$BACKUP_TOOL" <<'ADGBACKUP_EOF'
#!/bin/bash
# AdGuard Home: резервная копия выбранных разделов настроек на Google Drive (через rclone).
# Файл создаёт и обновляет adguard_home.sh (меню «Резервная копия настроек»), вручную его править не нужно.
# Команды: backup [--quiet] | list | restore | setup | auto-on | auto-off | auto-toggle | auto-status

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin:${PATH}"

CONF="${AGH_CONF:-/var/snap/adguard-home/current/AdGuardHome.yaml}"
REMOTE="${AGH_REMOTE:-gdrive}"                    # имя remote в rclone (то же, что в minecraft_bedrock.sh)
REMOTE_DIR="${AGH_REMOTE_DIR:-adguard_backups}"   # папка на Google Drive
KEEP="${AGH_KEEP:-3}"                             # сколько копий хранить на Google Drive
WORK="${AGH_WORK:-/var/lib/adguard-backup}"
SAFETY="${AGH_SAFETY:-/root/AdGuardHome.before_restore.yaml}"   # копия текущих настроек перед восстановлением
CRON_FILE="${AGH_CRON_FILE:-/etc/cron.d/adguard-backup}"
LOG_FILE="${AGH_LOG:-/var/log/adguard-backup.log}"
SNAP_SVC="adguard-home"
QUIET=0

# Разделы настроек, которые попадают в копию (пароль, HTTPS, порты и DNS-серверы не сохраняются).
# Обработка файла настроек: только текстовые блоки по отступам, без сторонних модулей.
IFS= read -r -d '' PY_CODE <<'PYEOF'
import sys

HEADER = "# AdGuard Home: резервная копия выбранных разделов настроек (формат adguard-backup-v1)"

# (название, возможные родительские блоки, ключ); [None] = ключ верхнего уровня
ITEMS = [
    ("Списки блокировки", [None], "filters"),
    ("Списки разрешённых", [None], "whitelist_filters"),
    ("Пользовательские правила", [None], "user_rules"),
    ("Клиенты", ["clients"], "persistent"),
    ("Перезапись DNS", ["filtering", "dns"], "rewrites"),
    ("Заблокированные сервисы", ["filtering", "dns"], "blocked_services"),
    ("Безопасный поиск", ["filtering", "dns"], "safe_search"),
    ("Безопасный поиск", ["filtering", "dns"], "safesearch_enabled"),
    ("Родительский контроль", ["filtering", "dns"], "parental_enabled"),
    ("Безопасность просмотра", ["filtering", "dns"], "safebrowsing_enabled"),
]
LIST_KEYS = ("filters", "whitelist_filters", "user_rules")


def read_lines(path):
    with open(path, encoding="utf-8") as f:
        return f.read().split("\n")


def write_lines(path, lines):
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def ind(s):
    return len(s) - len(s.lstrip(" "))


def is_dash(s):
    t = s.strip()
    return t == "-" or t.startswith("- ")


def key_match(s, key, n):
    if ind(s) != n:
        return False
    t = s[n:]
    if not t.startswith(key + ":"):
        return False
    rest = t[len(key) + 1:]
    return rest == "" or rest[0] in " \t"


def block_end(lines, i, n):
    """Строка i - ключ на отступе n. Возвращает индекс после последней строки его значения."""
    dash_ok = lines[i].rstrip().endswith(":")
    j = i + 1
    last = i + 1
    while j < len(lines):
        s = lines[j]
        if s.strip() == "":
            j += 1
            continue
        k = ind(s)
        if k > n or (dash_ok and k == n and is_dash(s)):
            j += 1
            last = j
            continue
        break
    return last


def find_top(lines, key):
    for i, s in enumerate(lines):
        if key_match(s, key, 0):
            return i, block_end(lines, i, 0)
    return None


def child_indent(lines, pi, pe):
    for j in range(pi + 1, pe):
        s = lines[j]
        if s.strip() and not s.strip().startswith("#"):
            return ind(s)
    return None


def find_child(lines, parent, key):
    p = find_top(lines, parent)
    if not p:
        return None
    pi, pe = p
    c = child_indent(lines, pi, pe)
    if not c:
        return None
    for j in range(pi + 1, pe):
        if key_match(lines[j], key, c):
            return j, block_end(lines, j, c), c
    return None


def describe(blk):
    val = blk[0].split(":", 1)[1].strip()
    if val in ("true", "false"):
        return "включено" if val == "true" else "выключено"
    if val in ("[]", "{}", "null", "~", '""', "''"):
        return "пусто"
    if val:
        return "сохранено"
    dashes = [ind(s) for s in blk[1:] if is_dash(s)]
    if dashes:
        m = min(dashes)
        return "%d шт." % sum(1 for s in blk[1:] if is_dash(s) and ind(s) == m)
    return "сохранено"


def schema_of(lines):
    p = find_top(lines, "schema_version")
    if not p:
        return None
    return lines[p[0]].split(":", 1)[1].strip()


def cmd_extract(conf, out):
    lines = read_lines(conf)
    sv = find_top(lines, "schema_version")
    if not sv:
        print("в файле настроек нет schema_version, это не похоже на AdGuardHome.yaml")
        return 2
    top, groups, order, report = [], {}, [], []
    for human, parents, key in ITEMS:
        if parents == [None]:
            p = find_top(lines, key)
            if p:
                blk = lines[p[0]:p[1]]
                top.append(blk)
                report.append((human, blk))
            continue
        found = False
        for par in parents:
            r = find_child(lines, par, key)
            if r:
                blk = lines[r[0]:r[1]]
                if par not in groups:
                    groups[par] = []
                    order.append(par)
                groups[par].append(blk)
                report.append((human, blk))
                found = True
                break
        if not found and key == "persistent":
            p = find_top(lines, "clients")      # старый формат: clients - список на верхнем уровне
            if p:
                blk = lines[p[0]:p[1]]
                top.append(blk)
                report.append((human, blk))
    if not report:
        print("не нашёл ни одного нужного раздела в файле настроек")
        return 2
    res = [HEADER, lines[sv[0]]]
    for blk in top:
        res += blk
    for par in order:
        res.append(par + ":")
        for blk in groups[par]:
            res += blk
    res.append("")
    write_lines(out, res)
    for human, blk in report:
        print("  • %s: %s" % (human, describe(blk)))
    return 0


def split_fragment(fl):
    items = []
    i, n = 0, len(fl)
    while i < n:
        s = fl[i]
        if s.strip() == "" or s.startswith("#") or ind(s) != 0 or s.startswith("schema_version:"):
            i += 1
            continue
        key = s.split(":", 1)[0]
        e = block_end(fl, i, 0)
        blk = fl[i:e]
        val = s.split(":", 1)[1].strip()
        content = [x for x in blk[1:] if x.strip() and not x.strip().startswith("#")]
        is_group = (val == "" and content and not is_dash(content[0]) and key not in LIST_KEYS)
        if is_group:
            c = ind(content[0])
            j = 1
            while j < len(blk):
                t = blk[j]
                if t.strip() == "" or t.strip().startswith("#") or ind(t) != c:
                    j += 1
                    continue
                ck = t.strip().split(":", 1)[0]
                ce = block_end(blk, j, c)
                items.append((key, ck, blk[j:ce], c))
                j = ce
        else:
            items.append((None, key, blk, 0))
        i = e
    return items


def reindent(blk, delta):
    if delta == 0:
        return blk
    out = []
    for s in blk:
        if s.strip() == "":
            out.append(s)
        elif delta > 0:
            out.append(" " * delta + s)
        else:
            out.append(s[min(-delta, ind(s)):])
    return out


def insert_pos(cl):
    return len(cl) - 1 if cl and cl[-1] == "" else len(cl)


def check_header(fl):
    return bool(fl) and fl[0].startswith("# AdGuard Home: резервная копия")


def cmd_info(frag):
    fl = read_lines(frag)
    if not check_header(fl):
        print("это не файл резервной копии AdGuard Home")
        return 4
    items = split_fragment(fl)
    if not items:
        print("в копии нет разделов")
        return 4
    names = {k: h for h, _, k in ITEMS}
    names["clients"] = "Клиенты"
    for parent, key, blk, c in items:
        print("  • %s: %s" % (names.get(key, key), describe(blk)))
    return 0


def cmd_check(frag, conf):
    fs, cs = schema_of(read_lines(frag)), schema_of(read_lines(conf))
    if fs != cs:
        print("версия формата настроек в копии (%s) и на сервере (%s) разная" % (fs, cs))
        return 3
    return 0


def cmd_apply(frag, conf):
    fl, cl = read_lines(frag), read_lines(conf)
    if not check_header(fl):
        print("это не файл резервной копии AdGuard Home")
        return 4
    if schema_of(fl) != schema_of(cl):
        print("версия формата настроек в копии (%s) и на сервере (%s) разная" % (schema_of(fl), schema_of(cl)))
        return 3
    for parent, key, blk, c in split_fragment(fl):
        if parent is None:
            p = find_top(cl, key)
            if p:
                cl[p[0]:p[1]] = blk
            else:
                pos = insert_pos(cl)
                cl[pos:pos] = blk
            continue
        r = find_child(cl, parent, key)
        if r:
            cl[r[0]:r[1]] = reindent(blk, r[2] - c)
            continue
        p = find_top(cl, parent)
        if p:
            ct = child_indent(cl, p[0], p[1]) or c
            cl[p[1]:p[1]] = reindent(blk, ct - c)
        else:
            pos = insert_pos(cl)
            cl[pos:pos] = [parent + ":"] + blk
    write_lines(conf, cl)
    return 0


def main():
    a = sys.argv[1:]
    if not a:
        return 1
    if a[0] == "extract":
        return cmd_extract(a[1], a[2])
    if a[0] == "info":
        return cmd_info(a[1])
    if a[0] == "check":
        return cmd_check(a[1], a[2])
    if a[0] == "apply":
        return cmd_apply(a[1], a[2])
    return 1


sys.exit(main())
PYEOF

# --- Вывод сообщений ---
msg()  { [ "$QUIET" = 1 ] || echo -e "🔹 $*"; }
ok()   { [ "$QUIET" = 1 ] || echo -e "✅ $*"; }
warn() { [ "$QUIET" = 1 ] || echo -e "⚠️ $*"; }
err()  { echo -e "❌ $*" >&2; }
qlog() { [ "$QUIET" = 1 ] && echo "$(date '+%F %T') $*"; return 0; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "Нужны права root."
        exit 1
    fi
}

pyt() { python3 -I -c "$PY_CODE" "$@"; }

ensure_python() {
    command -v python3 >/dev/null 2>&1 && return 0
    msg "Устанавливаю python3..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1
    command -v python3 >/dev/null 2>&1
}

is_rclone_installed() { command -v rclone >/dev/null 2>&1; }
is_gdrive_configured() { is_rclone_installed && rclone listremotes 2>/dev/null | grep -qx "${REMOTE}:"; }

# Копии на Google Drive: имена по возрастанию (последняя строка = самая новая)
remote_files() {
    rclone lsf "${REMOTE}:${REMOTE_DIR}/" --files-only 2>/dev/null \
        | grep -E '^adguard_backup_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}_[0-9a-f]{8}\.yaml$' | sort
}

pretty_date() {
    sed -E 's/^adguard_backup_([0-9]{4})-([0-9]{2})-([0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2})_.*/\3.\2.\1 \4:\5:\6/' <<< "$1"
}

# --- Копия ---
rotate_backups() {
    local files count f
    files=$(remote_files)
    count=$(printf '%s\n' "$files" | grep -c .)
    if [ "$count" -gt "$KEEP" ]; then
        printf '%s\n' "$files" | head -n $((count - KEEP)) | while IFS= read -r f; do
            [ -n "$f" ] || continue
            if rclone deletefile "${REMOTE}:${REMOTE_DIR}/${f}" >/dev/null 2>&1; then
                msg "Удалена старая копия с Google Drive: $(pretty_date "$f")"
            fi
        done
    fi
}

do_backup() {
    local frag="${WORK}/backup.yaml" out rc hash newest name o now
    mkdir -p "$WORK" && chmod 700 "$WORK"
    out=$(pyt extract "$CONF" "$frag" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        err "Не удалось подготовить копию: ${out}"
        qlog "ошибка: не удалось подготовить копию: ${out}"
        return 1
    fi
    if [ "$QUIET" != 1 ]; then
        msg "В копию вошли разделы:"
        echo "$out"
    fi
    hash=$(sha256sum "$frag" | cut -c1-8)
    newest=$(remote_files | tail -n 1)
    if [ -n "$newest" ] && [[ "$newest" == *"_${hash}.yaml" ]]; then
        msg "Настройки не менялись с последней копии ($(pretty_date "$newest")), новая копия не нужна."
        qlog "без изменений, копия не нужна"
        return 0
    fi
    now="${AGH_NOW:-$(date +%F_%H-%M-%S)}"
    name="adguard_backup_${now}_${hash}.yaml"
    rclone mkdir "${REMOTE}:${REMOTE_DIR}" >/dev/null 2>&1
    if ! o=$(rclone copyto "$frag" "${REMOTE}:${REMOTE_DIR}/${name}" 2>&1); then
        err "Не удалось загрузить копию на Google Drive:"
        echo "$o" >&2
        qlog "ошибка загрузки на Google Drive"
        return 1
    fi
    ok "Копия загружена на Google Drive: ${REMOTE_DIR}/${name}"
    qlog "копия загружена: ${name}"
    rotate_backups
    return 0
}

cmd_backup() {
    need_root
    ensure_python || { err "Не удалось установить python3."; return 1; }
    if [ ! -f "$CONF" ]; then
        err "Не нашёл файл настроек AdGuard Home (${CONF}). Сначала установите AdGuard Home и пройдите первую настройку в браузере."
        qlog "ошибка: нет файла настроек"
        return 1
    fi
    if ! is_gdrive_configured; then
        if [ "$QUIET" = 1 ]; then
            qlog "ошибка: Google Drive не настроен"
            return 1
        fi
        local a
        read -rp "Google Drive ещё не подключён. Настроить сейчас? [Y/n, Enter = Y (да)]: " a
        case "$a" in n|N|н|Н) echo "Отменено."; return 1 ;; esac
        cmd_setup
        return $?
    fi
    do_backup
}

cmd_list() {
    need_root
    if ! is_gdrive_configured; then
        err "Google Drive не настроен. Выберите «Настроить Google Drive»."
        return 1
    fi
    local files f i=0
    files=$(remote_files | sort -r)
    if [ -z "$files" ]; then
        msg "Копий на Google Drive пока нет."
        return 0
    fi
    msg "Копии на Google Drive (папка ${REMOTE_DIR}), сверху самая новая:"
    while IFS= read -r f; do
        i=$((i + 1))
        echo "  ${i}. $(pretty_date "$f")"
    done <<< "$files"
}

wait_agh() {
    local i
    for i in $(seq 1 30); do
        if snap services "$SNAP_SVC" 2>/dev/null | awk 'NR>1{print $3}' | grep -qx 'active' \
            && ss -lnu 2>/dev/null | awk '$4 ~ /:53$/ {f=1} END{exit !f}'; then
            return 0
        fi
        sleep 1
    done
    return 1
}

cmd_restore() {
    need_root
    ensure_python || { err "Не удалось установить python3."; return 1; }
    if [ ! -f "$CONF" ]; then
        err "Не нашёл файл настроек AdGuard Home (${CONF}). Сначала установите AdGuard Home и пройдите первую настройку в браузере."
        return 1
    fi
    if ! is_gdrive_configured; then
        err "Google Drive не настроен. Выберите «Настроить Google Drive»."
        return 1
    fi
    local files f i=0 n pick name frag out rc a was=0
    files=$(remote_files | sort -r)
    if [ -z "$files" ]; then
        msg "Копий на Google Drive пока нет, восстанавливать нечего."
        return 0
    fi
    msg "Копии на Google Drive, сверху самая новая:"
    while IFS= read -r f; do
        i=$((i + 1))
        echo "  ${i}. $(pretty_date "$f")"
    done <<< "$files"
    n=$i
    read -rp "Номер копии [Enter = 1 (самая новая), 0 = отмена]: " pick
    pick=${pick:-1}
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || [ "$pick" -lt 1 ] || [ "$pick" -gt "$n" ]; then
        echo "Отменено."
        return 0
    fi
    name=$(printf '%s\n' "$files" | sed -n "${pick}p")
    mkdir -p "$WORK" && chmod 700 "$WORK"
    frag="${WORK}/restore.yaml"
    rm -f "$frag"
    if ! rclone copyto "${REMOTE}:${REMOTE_DIR}/${name}" "$frag" >/dev/null 2>&1 || [ ! -s "$frag" ]; then
        err "Не удалось скачать копию с Google Drive."
        return 1
    fi
    out=$(pyt info "$frag" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        err "Файл копии не подходит: ${out}"
        return 1
    fi
    msg "В копии от $(pretty_date "$name") есть разделы:"
    echo "$out"
    out=$(pyt check "$frag" "$CONF" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        err "Восстановление невозможно: ${out}. Ничего не изменено."
        return 1
    fi
    echo "   Эти разделы заменят такие же в текущих настройках. Пароль, HTTPS, порты и DNS-серверы не изменятся."
    read -rp "Восстановить? [y/N, Enter = N (нет)]: " a
    case "$a" in y|Y|д|Д) ;; *) echo "Отменено. Ничего не изменено."; return 0 ;; esac

    cat "$CONF" > "$SAFETY"
    chmod 600 "$SAFETY"
    msg "Текущие настройки сохранены на случай отката: ${SAFETY}"
    snap services "$SNAP_SVC" 2>/dev/null | awk 'NR>1{print $3}' | grep -qx 'active' && was=1
    snap stop "$SNAP_SVC" >/dev/null 2>&1
    out=$(pyt apply "$frag" "$CONF" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$SAFETY" > "$CONF"
        [ "$was" = 1 ] && snap start "$SNAP_SVC" >/dev/null 2>&1
        err "Не удалось применить копию: ${out}. Настройки возвращены как были."
        return 1
    fi
    if [ "$was" = 1 ]; then
        msg "Запускаю AdGuard Home..."
        snap start "$SNAP_SVC" >/dev/null 2>&1
        if ! wait_agh; then
            snap stop "$SNAP_SVC" >/dev/null 2>&1
            cat "$SAFETY" > "$CONF"
            snap start "$SNAP_SVC" >/dev/null 2>&1
            err "AdGuard Home не запустился с восстановленными настройками. Настройки возвращены как были (смотрите: snap logs ${SNAP_SVC} -n 30)."
            return 1
        fi
    fi
    ok "Настройки восстановлены из копии от $(pretty_date "$name")."
    if grep -qE '^[[:space:]]+- domain:' "$frag"; then
        echo "   В копии есть записи «Перезапись DNS»: если сервер или сеть новые, проверьте в них IP-адреса."
    fi
    return 0
}

# --- Google Drive (rclone) ---
install_rclone() {
    is_rclone_installed && return 0
    msg "Устанавливаю rclone..."
    if curl -s https://rclone.org/install.sh | bash >/dev/null 2>&1 && is_rclone_installed; then
        ok "rclone установлен."
        return 0
    fi
    err "Не удалось установить rclone."
    return 1
}

cmd_setup() {
    need_root
    ensure_python || { err "Не удалось установить python3."; return 1; }
    install_rclone || return 1
    local a token cfg_dir cfg_file tmp
    if is_gdrive_configured; then
        msg "Google Drive уже подключён (remote: ${REMOTE})."
        read -rp "Перенастроить подключение? [y/N, Enter = N (нет, оставить как есть)]: " a
        case "$a" in
            y|Y|д|Д) rclone config delete "$REMOTE" >/dev/null 2>&1 ;;
        esac
    fi
    if ! is_gdrive_configured; then
        echo ""
        echo "Нужно один раз войти в Google-аккаунт. Сервер без браузера, поэтому токен получаем на компьютере:"
        echo "  1. Скачайте rclone для своего компьютера: https://rclone.org/downloads/"
        echo "  2. Распакуйте архив, откройте терминал в этой папке."
        echo '  3. Выполните команду. Windows (PowerShell): .\rclone authorize "drive"   macOS/Linux: ./rclone authorize "drive"'
        echo "  4. В браузере войдите в Google-аккаунт и разрешите доступ (потом появится «Success!»)."
        echo "  5. В терминале появится строка между «Paste the following...» и «<---End paste»,"
        echo '     она начинается с { и заканчивается }. Скопируйте её.'
        echo ""
        read -rp "Нажмите Enter, когда токен скопирован..." a
        echo "Вставьте токен целиком:"
        read -r token
        if [ -z "$token" ] || [[ "$token" != \{* ]] || [[ "$token" != *access_token* ]]; then
            err "Это не похоже на токен (должна быть строка вида {\"access_token\":\"...\"}). Ничего не изменено."
            return 1
        fi
        cfg_dir="${HOME}/.config/rclone"
        cfg_file="${cfg_dir}/rclone.conf"
        mkdir -p "$cfg_dir"
        if [ -f "$cfg_file" ]; then
            tmp=$(mktemp)
            awk -v s="[${REMOTE}]" '/^\[/{skip=($0==s)} !skip{print}' "$cfg_file" > "$tmp" && cat "$tmp" > "$cfg_file"
            rm -f "$tmp"
        fi
        printf '\n[%s]\ntype = drive\ntoken = %s\n' "$REMOTE" "$token" >> "$cfg_file"
        chmod 600 "$cfg_file"
    fi
    msg "Проверяю подключение к Google Drive..."
    if ! rclone lsd "${REMOTE}:" >/dev/null 2>&1; then
        err "Не удалось подключиться к Google Drive. Проверьте токен и повторите настройку."
        return 1
    fi
    rclone mkdir "${REMOTE}:${REMOTE_DIR}" >/dev/null 2>&1
    ok "Google Drive подключён. Копии будут храниться в папке ${REMOTE_DIR} (последние ${KEEP})."

    if [ -f "$CONF" ]; then
        read -rp "Сделать первую копию сейчас? [Y/n, Enter = Y (да)]: " a
        case "$a" in n|N|н|Н) ;; *) do_backup ;; esac
    else
        warn "Файл настроек AdGuard Home ещё не создан (первая настройка в браузере не завершена), первую копию сделаем позже."
    fi

    if ! auto_enabled; then
        echo ""
        echo "Автоматическая копия делает то же самое каждую ночь (в 04:20 по времени сервера) без вашего участия."
        echo "Если настройки не менялись, новая копия не создаётся."
        read -rp "Включить автоматическую копию раз в сутки? [y/N, Enter = N (нет)]: " a
        case "$a" in y|Y|д|Д) cmd_auto_on ;; *) msg "Автокопия не включена. Включить можно позже в меню резервной копии." ;; esac
    fi
    return 0
}

# --- Автоматическая копия (cron) ---
auto_enabled() { [ -f "$CRON_FILE" ]; }

cmd_auto_on() {
    need_root
    if ! is_gdrive_configured; then
        err "Сначала подключите Google Drive (пункт «Настроить Google Drive»)."
        return 1
    fi
    if [ -z "${AGH_SKIP_CRON_SERVICE:-}" ]; then
        if ! command -v cron >/dev/null 2>&1 && ! [ -x /usr/sbin/cron ]; then
            msg "Устанавливаю cron..."
            DEBIAN_FRONTEND=noninteractive apt-get install -y cron >/dev/null 2>&1
        fi
        systemctl enable --now cron >/dev/null 2>&1
    fi
    cat > "$CRON_FILE" <<CRONEOF
# AdGuard Home: ежедневная резервная копия настроек на Google Drive
HOME=/root
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
20 4 * * * root ${AGH_SELF:-/usr/local/sbin/adguard-backup.sh} backup --quiet >> ${LOG_FILE} 2>&1
CRONEOF
    chmod 644 "$CRON_FILE"
    ok "Автокопия включена: каждую ночь в 04:20 (время сервера). Журнал: ${LOG_FILE}"
}

cmd_auto_off() {
    need_root
    rm -f "$CRON_FILE"
    ok "Автокопия выключена."
}

cmd_auto_status() {
    if auto_enabled; then echo "включена"; else echo "выключена"; fi
}

cmd_auto_toggle() {
    need_root
    local a
    if auto_enabled; then
        read -rp "Автокопия сейчас включена. Выключить? [y/N, Enter = N (нет, оставить включённой)]: " a
        case "$a" in y|Y|д|Д) cmd_auto_off ;; *) echo "Без изменений." ;; esac
    else
        read -rp "Автокопия сейчас выключена. Включить (каждую ночь в 04:20)? [y/N, Enter = N (нет)]: " a
        case "$a" in y|Y|д|Д) cmd_auto_on ;; *) echo "Без изменений." ;; esac
    fi
}

case "${1:-}" in
    backup)
        shift
        [ "${1:-}" = "--quiet" ] && QUIET=1
        if [ "$QUIET" = 1 ] && [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE")" -gt 300 ]; then
            tmp_log=$(mktemp); tail -n 200 "$LOG_FILE" > "$tmp_log"; cat "$tmp_log" > "$LOG_FILE"; rm -f "$tmp_log"
        fi
        cmd_backup ;;
    list)        cmd_list ;;
    restore)     cmd_restore ;;
    setup)       cmd_setup ;;
    auto-on)     cmd_auto_on ;;
    auto-off)    cmd_auto_off ;;
    auto-toggle) cmd_auto_toggle ;;
    auto-status) cmd_auto_status ;;
    *) echo "Использование: $0 backup [--quiet] | list | restore | setup | auto-on | auto-off | auto-toggle | auto-status"; exit 1 ;;
esac
ADGBACKUP_EOF
    chmod 755 "$BACKUP_TOOL"
}

backup_menu() {
    install_backup_tool || return
    while true; do
        echo ""
        echo "Резервная копия настроек AdGuard Home (Google Drive):"
        echo "   Сохраняются: списки блокировки, пользовательские правила, клиенты, перезапись DNS,"
        echo "   заблокированные сервисы, родительский контроль, безопасный поиск и безопасность просмотра."
        echo "   Пароль, HTTPS, порты и DNS-серверы в копию не попадают. Хранятся последние 3 копии."
        echo ""
        echo "1. Сделать копию сейчас (если Google Drive ещё не подключён, скрипт предложит настроить)"
        echo "2. Показать копии на Google Drive"
        echo "3. Восстановить настройки из копии"
        echo "4. Автокопия раз в сутки: $("$BACKUP_TOOL" auto-status) (включить/выключить)"
        echo "5. Настроить Google Drive"
        echo "0. Назад"
        echo ""
        read -rp "Введите номер пункта и нажмите Enter: " bchoice || break
        case $bchoice in
            1) "$BACKUP_TOOL" backup ;;
            2) "$BACKUP_TOOL" list ;;
            3) "$BACKUP_TOOL" restore ;;
            4) "$BACKUP_TOOL" auto-toggle ;;
            5) "$BACKUP_TOOL" setup ;;
            0) break ;;
            *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
        esac
    done
}

# Адрес без порта, если его включил ssl.sh (служба web-names), иначе пусто
pretty_url() { grep -qxs "$1" /etc/web-names/names && echo "https://$1.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; }

# Внешний IP, спрашиваем один раз за запуск
SERVER_IP=""
get_server_ip() {
    [[ -n "$SERVER_IP" ]] || SERVER_IP=$(curl -4 -s -m 5 https://api.ipify.org || curl -4 -s -m 5 https://ifconfig.me)
    SERVER_IP="${SERVER_IP:-IP_СЕРВЕРА}"
}

# --- Вход по http:// ---
# Когда включены адреса без портов (ssl.sh, служба web-names), страница доступна только внутри сервера, а наружу её отдаёт nginx по https://.
# Здесь http:// можно открыть как запасной вход. DNS работает на других портах, его это не касается.
AGH_YAML="/var/snap/adguard-home/current/AdGuardHome.yaml"
HTTP_OPEN_MARK="/var/snap/adguard-home/common/certs/http_open"      # по метке ssl.sh знает, что вернуть, когда закрывает http:// сам

http_addr() { awk '/^http:/{t=1;next} t&&/^[^[:space:]#]/{t=0} t&&$1=="address:"{gsub(/"/,"",$2); print $2; exit}' "$AGH_YAML" 2>/dev/null; }

tls_get() { awk -v k="$1:" '/^tls:/{t=1;next} t&&/^[^[:space:]#]/{t=0} t&&$1==k{gsub(/"/,"",$2); print $2; exit}' "$AGH_YAML" 2>/dev/null; }
port_busy() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q .; }
free_port() { local p=$1; while port_busy "$p"; do p=$((p + 1)); done; echo "$p"; }

# Адрес http:// $1, порт HTTPS $2, перенаправление с HTTP на HTTPS $3. AdGuard Home не ответил: возвращает прежние настройки, иначе пропал бы DNS
set_web() {
    local bak i port="${1##*:}" ok=0
    bak=$(mktemp); cat "$AGH_YAML" > "$bak"
    echo "Перезапускаю AdGuard Home, DNS прервётся на несколько секунд..."
    snap stop adguard-home >/dev/null 2>&1
    sed -i "/^http:/,/^[^[:space:]#]/ s|^\(  address: \).*|\1$1|; /^tls:/,/^[^[:space:]#]/ { s|^\(  port_https: \).*|\1$2|; s|^\(  force_https: \).*|\1$3| }" "$AGH_YAML"
    snap start adguard-home >/dev/null 2>&1
    for i in $(seq 1 30); do
        if curl -s -o /dev/null --max-time 3 "http://127.0.0.1:${port}/" && curl -sk -o /dev/null --max-time 3 "https://127.0.0.1:$2/"; then ok=1; break; fi
        sleep 1
    done
    if (( ! ok )); then
        snap stop adguard-home >/dev/null 2>&1; cat "$bak" > "$AGH_YAML"; snap start adguard-home >/dev/null 2>&1
        echo "❌ AdGuard Home не ответил, прежние настройки возвращены."
    fi
    rm -f "$bak"
    # nginx узнаёт новый порт страницы
    [[ -x /usr/local/lib/web-names/web-names.sh ]] && /usr/local/lib/web-names/web-names.sh renew
    (( ok ))
}

# Метка http_open: обычный порт http://, открытый порт, ufw (правило добавили мы) или -, прежнее перенаправление
toggle_http() {
    local addr port https tls orig opened rule force
    addr=$(http_addr); port="${addr##*:}"
    if [[ ! "$port" =~ ^[0-9]+$ ]]; then echo "❌ AdGuard Home не установлен или его первая настройка не завершена."; return; fi
    if ! grep -qs '^adguard ' /etc/web-names/moved; then
        echo "Закрыть http:// пока нельзя: страница стала бы недоступна снаружи совсем."
        echo "Сначала включите адреса без портов: пункт 3, откроется ssl.sh (там пункт 1 или 2). После этого http:// закроется сам."
        return
    fi
    read -r _ https _ < /etc/web-names/moved      # порт HTTPS, пока http:// закрыт
    if [[ "$addr" == 127.* ]]; then
        # На сетевых адресах порт 443 (и 80) у nginx, поэтому на время AdGuard Home берёт другие порты
        tls="$https"; [[ "$tls" == 443 ]] && tls=$(free_port 8443)
        opened="$port"
        ss -ltnH "sport = :${port}" 2>/dev/null | awk '{print $4}' | grep -qvE '^127\.' && opened=$(free_port 3000)
        force=$(tls_get force_https); force="${force:-false}"
        set_web "0.0.0.0:${opened}" "$tls" false || return
        rule="-"
        if command -v ufw >/dev/null 2>&1 && ! ufw show added 2>/dev/null | grep -qE "^ufw allow ${opened}(/tcp)?( |$)"; then
            ufw allow "${opened}/tcp" >/dev/null 2>&1 && rule=ufw
        fi
        mkdir -p "$(dirname "$HTTP_OPEN_MARK")"; echo "${port} ${opened} ${rule} ${force}" > "$HTTP_OPEN_MARK"
        get_server_ip
        echo "✅ Вход по http:// открыт: http://${SERVER_IP}:${opened}"
        echo "   Если страница не открывается, откройте порт ${opened} (TCP) в Security List Oracle."
        echo "⚠️ По http:// пароль передаётся без шифрования. Когда закончите, закройте вход этим же пунктом 5."
        echo "   Если забудете, его закроет ssl.sh: при синхронизации (пункт 2) или продлении сертификата."
        return
    fi
    read -r orig opened rule force < <(cat "$HTTP_OPEN_MARK" 2>/dev/null)
    set_web "127.0.0.1:${orig:-$port}" "$https" "${force:-$(tls_get force_https)}" || return
    [[ "$rule" == ufw ]] && ufw --force delete allow "${opened}/tcp" >/dev/null 2>&1
    rm -f "$HTTP_OPEN_MARK"
    echo "✅ Вход по http:// закрыт. Адрес: $(pretty_url adguard)"
}

# --- Фаервол и порт 53 ---
# Кроме UFW, проверяем iptables: в образах Ubuntu от Oracle там отдельные правила
IPT_DIR="/etc/iptables"

ask_yes() { local a; read -rp "$1 [Y/n, Enter = Y (да)]: " a || return 1; [[ ! "$a" =~ ^[NnНн] ]]; }

# Правила, которые открывают порт $1 для всех: «ufw правило», «iptables правило», «ip6tables правило».
# Правила для отдельных адресов и внутренних сетей (lo, Docker, WireGuard) не считаем
fw_rules() {
    local t
    command -v ufw >/dev/null 2>&1 && ufw show added 2>/dev/null | sed "s/ comment '.*//" \
        | grep -E '^ufw (allow|limit) ' | grep -vE ' from [0-9a-f]*[.:]| on (lo|docker|br-|wg|virbr)| out ' | grep -E "[ ,]$1([ ,/]|$)"
    for t in iptables ip6tables; do
        command -v "$t" >/dev/null 2>&1 && "$t" -S INPUT 2>/dev/null | ipt_filter "$1" | sed "s/^/$t /"
    done
}
ipt_filter() { grep -E '^-A INPUT .*-j ACCEPT' | grep -vE ' -s | -i (lo|docker|br-|wg|virbr)' | grep -E " --dports? ([0-9:]+,)*$1(,[0-9:]+)* "; }

# Открыть TCP-порт $1. Код 0: правило добавлено сейчас, 1: порт уже был открыт
fw_open() {
    local n tmp added=1 line="-A INPUT -p tcp -m tcp --dport $1 -j ACCEPT"
    if command -v ufw >/dev/null 2>&1 && ! ufw show added 2>/dev/null | grep -qE "^ufw allow $1(/tcp)?( |$)"; then
        ufw allow "$1/tcp" >/dev/null 2>&1 && added=0
    fi
    command -v iptables >/dev/null 2>&1 || return $added
    n=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
    if [[ -n "$n" ]] && ! iptables -C INPUT -p tcp --dport "$1" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT "$n" -p tcp --dport "$1" -j ACCEPT && added=0
        # Чтобы пережило перезагрузку: добавляем только свою строку
        if [[ -f "$IPT_DIR/rules.v4" ]] && tmp=$(mktemp); then
            awk -v l="$line" '$0==l {next} !d && /^-A INPUT .*-j (REJECT|DROP)/ {print l; d=1} {print}' "$IPT_DIR/rules.v4" > "$tmp" && cat "$tmp" > "$IPT_DIR/rules.v4"
            rm -f "$tmp"
        fi
    fi
    return $added
}

# Закрыть порт $1 (TCP и UDP). Правила сразу для нескольких портов не трогаем: вместе с ними закрылось бы лишнее
fw_close() {
    local tool rule f tmp
    while read -r tool rule; do
        [[ "$rule" == *[0-9],[0-9]* ]] && continue
        if [[ "$tool" == ufw ]]; then xargs ufw --force delete <<< "$rule" >/dev/null 2>&1
        else xargs "$tool" -D <<< "${rule#-A }" >/dev/null 2>&1; fi
    done < <(fw_rules "$1")
    for f in "$IPT_DIR/rules.v4" "$IPT_DIR/rules.v6"; do
        [[ -f "$f" ]] && tmp=$(mktemp) || continue
        ipt_filter "$1" < "$f" | grep -v -- '--dports' > "$tmp"
        if [[ -s "$tmp" ]]; then grep -vxFf "$tmp" "$f" > "$tmp.new"; cat "$tmp.new" > "$f"; fi
        rm -f "$tmp" "$tmp.new"
    done
}

# Есть ли на сервере запрет по умолчанию (включённый UFW или запрет в iptables)
fw_active() {
    LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' && return 0
    iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT DROP|^-A INPUT -j (REJECT|DROP)'
}

# Порт 3000 нужен только мастеру. Оставляем, если на нём панель без HTTPS, вход по http:// из пункта 5 или другая программа
close_wizard_port() {
    local port; port=$(http_addr); port="${port##*:}"
    [[ -f "$AGH_YAML" && ! -f "$HTTP_OPEN_MARK" && -n "$(fw_rules 3000)" ]] || return 0
    if [[ "$port" == 3000 ]]; then https_on || return 0; elif port_busy 3000; then return 0; fi
    fw_close 3000
    echo "✅ Порт 3000 закрыт: он был нужен только для первой настройки."
}

https_on() { [[ "$(tls_get enabled)" == true && -n "$(tls_get server_name)" && "$(tls_get port_https)" =~ ^[1-9] ]]; }

run_ssl() {
    echo ""
    echo "Сейчас откроется ssl.sh. Сертификата ещё нет: выберите там пункт 1. Уже выпущен: пункт 2."
    echo "Когда закончите, выберите там 0 (Выйти), и вы вернётесь сюда."
    wget -O ssl.sh https://raw.githubusercontent.com/Joy096/server/refs/heads/main/ssl.sh && bash ssl.sh
    if https_on; then fw_open 443; fi      # страница и DNS over HTTPS
}

# Как подключать устройства
dns_info() {
    local name="ваш домен" port=443
    if https_on; then
        name=$(tls_get server_name)
        grep -qs '^adguard ' /etc/web-names/moved || port=$(tls_get port_https)      # иначе снаружи 443 у nginx
    fi
    [[ "$port" == 443 ]] && port="" || port=":$port"
    echo ""
    echo -e "${YELLOW}Как подключить устройства${NC}"
    if [[ -n "$(fw_rules 53)" ]] || ! fw_active; then echo "DNS по IP-адресу использовать не нужно: открытый порт 53 опасен для сервера."
    else echo "AdGuard Home не работает как DNS по IP-адресу: порт 53 закрыт для защиты сервера."; fi
    echo "Используйте:"
    echo " • DNS over TLS (Android: «Частный DNS», имя: ${name})"
    echo " • DNS over HTTPS (https://${name}${port}/dns-query)"
    https_on || echo "Оба способа работают только после включения HTTPS (пункт 3)."
}

oracle_hint() {
    echo ""
    echo -e "${YELLOW}Проверьте порты в консоли Oracle${NC}"
    echo "Networking → Virtual cloud networks → ваша сеть → Security → Security List → Ingress Rules"
    echo " • удалите правила для порта 53 (TCP и UDP), а также 784 и 3000, если они есть"
    echo " • оставьте 853 (TCP) и 443 (TCP), если их нет, добавьте"
}

# Если порт 53 открыт для всех, предлагает закрыть. Без ответа «да» ничего не меняет.
# Код 0: закрыт сейчас (подсказка про консоль Oracle уже показана)
offer_close_53() {
    local left
    [[ -d /var/snap/adguard-home ]] || return 1
    if [[ -z "$(fw_rules 53)" ]]; then
        fw_active || echo -e "\n${RED}⚠️ Фаервол на сервере выключен, порт 53 ничем не закрыт.${NC} Включить: server_setup.sh (базовая настройка сервера)."
        return 1
    fi
    echo ""
    echo -e "${RED}⚠️ Порт 53 (DNS) открыт для всех.${NC}"
    echo "Открытый DNS используют для атак на других, и Oracle может заблокировать аккаунт."
    echo "Устройства, где DNS вписан по IP этого сервера, после закрытия перестанут открывать сайты. Проверьте до закрытия:"
    echo " • телефон: в «Частный DNS» указано имя сервера, а не «Автоматически»"
    echo " • FRITZ!Box: в полях обычных DNS-серверов нет IP этого сервера (если есть, замените, например, на 9.9.9.9)"
    echo " • ни на одном устройстве IP этого сервера не вписан как DNS"
    https_on || echo -e "${YELLOW}⚠️ HTTPS в AdGuard Home не включён: после закрытия DNS снаружи не будет работать совсем. Лучше сначала пункт 3.${NC}"
    [[ -n "$(fw_rules 784)" ]] && echo "Заодно закроется порт 784: он устарел."
    if ! ask_yes "Закрыть порт 53 снаружи?"; then
        echo "Порт 53 оставлен открытым. Закрыть позже: пункт 6."
        return 1
    fi
    fw_close 53; fw_close 784; close_wizard_port
    left=$(fw_rules 53)
    if [[ -n "$left" ]]; then
        echo -e "${RED}❌ Порт 53 ещё открыт. Эти правила уберите вручную (в них есть и другие порты):${NC}"
        echo "$left"
        return 1
    fi
    fw_active || echo -e "${RED}⚠️ Правила убраны, но фаервол на сервере выключен, поэтому порт 53 ничем не закрыт.${NC} Включить: server_setup.sh."
    fw_active && echo "✅ Порт 53 снаружи закрыт (UFW и iptables)."
    if getent ahostsv4 github.com >/dev/null 2>&1; then echo "✅ DNS внутри сервера работает."
    else echo "⚠️ Сам сервер сейчас не находит адреса сайтов. Проверьте службу: snap logs adguard-home -n 30"; fi
    get_server_ip
    echo ""
    echo "Проверка: с мобильного интернета (не через домашний Wi-Fi) выполните"
    echo "   nslookup google.com ${SERVER_IP}"
    echo "Ответа быть не должно. Затем проверьте, что сайты открываются на телефоне и дома через Wi-Fi."
    oracle_hint
}

# Шапка: состояние, адреса и HTTP по настройкам AdGuard Home
print_home() {
    local st="${YELLOW}не установлен${NC}" https="-" http="-" bk="-" dns="-" name port addr url hint="пункт 1 (установка)."
    if [[ -d /var/snap/adguard-home ]]; then
        if systemctl is-active --quiet snap.adguard-home.adguard-home; then st="${GREEN}работает${NC}"; else st="${RED}остановлен${NC}"; fi
        if [[ -x "$BACKUP_TOOL" ]]; then bk="$("$BACKUP_TOOL" auto-status) (настроить: пункт 4)"; else bk="${YELLOW}не настроена${NC} (настроить: пункт 4)"; fi
        # Пока первая настройка не завершена, файла нет, а страница открыта на порту 3000
        addr=$(http_addr); url=$(pretty_url adguard); name=$(tls_get server_name); port=$(tls_get port_https)
        if [[ -z "$url" && "$(tls_get enabled)" == true && -n "$name" && "${port:-0}" != 0 ]]; then
            url="https://${name}"; [[ "$port" == 443 ]] || url+=":${port}"
        fi
        if [[ -n "$url" ]]; then https="${GREEN}включён${NC} (${url})"; hint="всё настроено, откройте адрес в браузере."
        else https="${YELLOW}выключен${NC} (включить: пункт 3)"; hint="включить HTTPS: пункт 3."; fi
        if [[ "$addr" == 127.* ]]; then http="${GREEN}закрыт${NC} (открыть: пункт 5)"
        else
            get_server_ip; port="${addr##*:}"
            if fw_active && [[ -z "$(fw_rules "${port:-3000}")" ]]; then http="${GREEN}закрыт фаерволом${NC} (порт ${port:-3000})"
            else
                http="${YELLOW}открыт${NC} (http://${SERVER_IP}:${addr##*:}"; [[ -n "$addr" ]] || http+="3000"
                if grep -qs '^adguard ' /etc/web-names/moved; then http+=", без шифрования; закрыть: пункт 5)"; hint="закрыть вход по http://: пункт 5."
                else http+="; закроется сам с адресами без портов: пункт 3)"; fi
            fi
        fi
        if [[ -n "$(fw_rules 53)" ]]; then dns="${RED}открыт для всех${NC} (закрыть: пункт 6)"; hint="закрыть порт 53: пункт 6."
        elif fw_active; then dns="${GREEN}закрыт снаружи${NC}"
        else dns="${RED}не закрыт, фаервол выключен${NC} (подробнее: пункт 6)"; fi
    fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   AdGuard Home${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "AdGuard Home:   ${st}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Порт 53 (DNS):  ${dns}"
    echo -e "Автокопия:      ${bk}"
    echo -e "Следующий шаг:  ${hint}"
    echo -e "${YELLOW}==================================================${NC}"
}

# Меню
offer_close_53
while true; do
    print_home
    echo "1. Установка AdGuard Home"
    echo "2. Удаление AdGuard Home"
    echo "3. Установка сертификата для AdGuard Home"
    echo "4. Резервная копия настроек на Google Drive"
    case "$(http_addr)" in
        127.*) echo "5. Вход по http://: закрыт (открыть, если HTTPS сломался)" ;;
        ?*)    echo "5. Вход по http://: открыт (закрыть)" ;;
        *)     echo "5. Вход по http:// (открыть или закрыть)" ;;
    esac
    echo "6. Подключение устройств и порт 53"
    echo "0. Выход"
    read -rp "Выберите действие [0-6]: " choice || exit 0

    case $choice in
        1) install_adguard ;;
        2) uninstall_adguard ;;
        3) run_ssl; if https_on; then close_wizard_port; dns_info; fi ;;
        4) backup_menu ;;
        5) toggle_http ;;
        6) dns_info; offer_close_53 || oracle_hint ;;
        0) echo "Выход."; echo ""; exit ;;
        *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
    esac
done
