#!/bin/bash
# =====================================================================
#  monitoring: состояние сервера в браузере (процессор, память, диск, сеть, программы)
#  Запуск:  sudo bash monitoring.sh
#
#  Страница показывает данные и по кнопке проверяет скорость (Speedtest). Менять что-либо на сервере через неё нельзя.
#  Файлы страницы: monitoring.py и monitoring.html (скачиваются с GitHub). Описание: monitoring.md
#
#  Без меню:  --install          установить (вызывает server_setup.sh)
#             --https ДОМЕН|off  включить или выключить HTTPS (вызывает ssl.sh)
#             --cert             взять свежую копию сертификата (вызывает служба при запуске)
# =====================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Запустите от root: sudo bash $0${NC}"
    exit 1
fi

BASE_URL="${SERVER_BASE_URL:-https://raw.githubusercontent.com/Joy096/server/refs/heads/main}"
DIR="/usr/local/lib/monitoring"               # программа, страница и копия этого скрипта (её вызывает ssl.sh)
SELF="$DIR/monitoring.sh"
CONF="/etc/monitoring"                        # порт, домен, логин, копия сертификата
STATE="/var/lib/monitoring"                   # история за сутки и отпечатки
SVC="server-monitoring"
UNIT="/etc/systemd/system/${SVC}.service"
RUN_USER="srvmon"
CERTS="/root/my_cert"                         # сюда ssl.sh кладёт сертификаты
IPT_FILE="/etc/iptables/rules.v4"
DEFAULT_PORT=8095
SPEEDTEST_VERSION="1.2.0"
SPEEDTEST_URL="${SPEEDTEST_URL:-https://install.speedtest.net/app/cli}"

ok()   { echo -e "${GREEN}✅ $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; }
note() { echo -e "${YELLOW}$*${NC}"; }

installed() { [[ -f "$UNIT" && -f "$CONF/config" ]]; }
get() { sed -n "s/^$1=//p" "$CONF/config" 2>/dev/null | head -n 1; }
# Записать настройки целиком: порт, домен, папка сертификата, on = http:// открыт и при включённом HTTPS
put() { printf 'PORT=%s\nDOMAIN=%s\nCERT_DIR=%s\nHTTP=%s\n' "$1" "$2" "$3" "$4" > "$CONF/config.new" && chmod 644 "$CONF/config.new" && mv "$CONF/config.new" "$CONF/config"; }

state() {
    if ! installed; then echo "не установлен"
    elif systemctl is-active --quiet "$SVC"; then echo "работает ✅"; else echo "остановлен 🔴"; fi
}

http_open() { [[ "$(get HTTP)" == on ]]; }
# HTTPS отвечает, и срок сертификата не вышел
https_ok() {
    openssl x509 -in "$CONF/cert.pem" -noout -checkend 0 >/dev/null 2>&1 \
        && curl -sk -o /dev/null --max-time 10 "https://127.0.0.1:$(get PORT)/"
}

url() {
    local domain name; domain=$(get DOMAIN)
    # Адрес без порта, если его включил ssl.sh (служба web-names)
    name=$(grep -xsF "$(cat /etc/web-names/web_name 2>/dev/null || echo -)" /etc/web-names/names || grep -s '^monitor-' /etc/web-names/names)
    if [[ -n "$name" ]]; then echo "https://${name}.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"
    elif [[ -n "$domain" ]]; then echo "https://${domain}:$(get PORT)"; else http_url; fi
}

# Адрес http:// всегда с IP: работает, даже если сломался домен
http_url() {
    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$(curl -4 -s --max-time 5 https://api.ipify.org)
        [[ "$PUBLIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || PUBLIC_IP=$(hostname -I | cut -d' ' -f1)
        [ -n "$PUBLIC_IP" ] || PUBLIC_IP="IP_ВАШЕГО_СЕРВЕРА"
    fi
    echo "http://${PUBLIC_IP}:$(get PORT)"
}

port_busy() { ss -tlnH "sport = :$1" 2>/dev/null | grep -q .; }

# Порт в фаерволе: $1 = open или close, $2 = порт.
# Кроме UFW, правим iptables: в образах Ubuntu от Oracle там стоит свой запрет, и одного правила UFW мало
firewall() {
    local rule=(INPUT -p tcp --dport "$2" -j ACCEPT) line="-A INPUT -p tcp -m tcp --dport $2 -j ACCEPT" n tmp
    if command -v ufw >/dev/null; then
        if [[ "$1" == open ]]; then ufw allow "$2/tcp" comment "Web сервер" >/dev/null 2>&1; else ufw delete allow "$2/tcp" >/dev/null 2>&1; fi
    fi
    command -v iptables >/dev/null || return 0
    if [[ "$1" == open ]]; then
        n=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
        [[ -n "$n" ]] || return 0
        iptables -C "${rule[@]}" 2>/dev/null || iptables -I INPUT "$n" "${rule[@]:1}"
    else
        while iptables -C "${rule[@]}" 2>/dev/null; do iptables -D "${rule[@]}" || break; done
    fi
    # Чтобы пережило перезагрузку: меняем только свою строку
    [[ -f "$IPT_FILE" ]] || return 0
    tmp=$(mktemp) || return 1
    awk -v l="$line" -v m="$1" '$0==l {next} m=="open" && !d && /^-A INPUT .*-j (REJECT|DROP)/ {print l; d=1} {print}' "$IPT_FILE" > "$tmp" && cat "$tmp" > "$IPT_FILE"
    rm -f "$tmp"
}

# Когда включены адреса без портов, ssl.sh закрывает порт страницы. На время входа по http:// он нужен
wn_port() { if grep -qsE "^(ufw|ipt) $2(/tcp)?$" /etc/web-names/closed; then firewall "$1" "$2"; fi; }

# Скачать программу и страницу. Код 0: файлы на месте. LOADED=1: скачались, CHANGED=1: появилась новая версия
get_files() {
    local tmp; CHANGED=0; LOADED=0
    tmp=$(mktemp -d) || return 1
    if curl -fsSL --max-time 60 -o "$tmp/monitoring.py" "$BASE_URL/monitoring.py" \
        && curl -fsSL --max-time 60 -o "$tmp/index.html" "$BASE_URL/monitoring.html" \
        && python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), "monitoring", "exec")' "$tmp/monitoring.py" 2>/dev/null \
        && tail -n 1 "$tmp/index.html" | grep -q '</html>'; then
        LOADED=1
        if ! cmp -s "$tmp/monitoring.py" "$DIR/monitoring.py" || ! cmp -s "$tmp/index.html" "$DIR/index.html"; then
            install -d -m 755 "$DIR" && install -m 644 "$tmp/monitoring.py" "$tmp/index.html" "$DIR/" && CHANGED=1
        fi
    fi
    rm -rf "$tmp"
    [[ -f "$DIR/monitoring.py" && -f "$DIR/index.html" ]]
}

# Программа Speedtest от Ookla для раздела «Скорость». Без неё страница работает, только без проверки скорости
get_speedtest() {
    local tmp arch sum
    [[ -x "$DIR/speedtest" ]] && HOME=/tmp timeout 20 "$DIR/speedtest" --version 2>/dev/null | grep -qF "$SPEEDTEST_VERSION" && return 0
    arch=$(uname -m)
    # Контрольные суммы архивов версии 1.2.0; при смене SPEEDTEST_VERSION поменять и их
    case "$arch" in
        aarch64) sum=3953d231da3783e2bf8904b6dd72767c5c6e533e163d3742fd0437affa431bd3 ;;
        x86_64)  sum=5690596c54ff9bed63fa3732f818a05dbc2db19ad36ed68f21ca5f64d5cfeeb7 ;;
        *) note "Для процессора $arch программы Speedtest нет, раздел «Скорость» работать не будет."; return 1 ;;
    esac
    tmp=$(mktemp -d) || return 1
    if curl -fsSL --max-time 60 -o "$tmp/s.tgz" "$SPEEDTEST_URL/ookla-speedtest-${SPEEDTEST_VERSION}-linux-${arch}.tgz" \
        && echo "$sum  $tmp/s.tgz" | sha256sum -c --status \
        && tar -xzf "$tmp/s.tgz" -C "$tmp" --no-same-owner speedtest \
        && HOME="$tmp" timeout 20 "$tmp/speedtest" --version 2>/dev/null | grep -qF "$SPEEDTEST_VERSION"; then
        install -m 755 "$tmp/speedtest" "$DIR/speedtest.new" && mv "$DIR/speedtest.new" "$DIR/speedtest" && rm -rf "$tmp" && return 0
    fi
    rm -rf "$tmp"
    note "Не удалось скачать программу Speedtest, раздел «Скорость» пока не работает. Попробую снова при следующем открытии этого меню."
    return 1
}

# Копия скрипта на сервере: через неё ssl.sh включает HTTPS, а служба обновляет сертификат
save_self() {
    [[ -f "${BASH_SOURCE[0]}" ]] || return 1
    cmp -s "${BASH_SOURCE[0]}" "$SELF" && return 0
    install -d -m 755 "$DIR" && install -m 755 "${BASH_SOURCE[0]}" "$SELF.new" && mv "$SELF.new" "$SELF"
}

restart() {
    local i
    systemctl reset-failed "$SVC" 2>/dev/null   # иначе после нескольких перезапусков подряд systemd откажет
    systemctl restart "$SVC"
    for i in 1 2 3 4 5 6 7 8; do
        sleep 1
        port_busy "$(get PORT)" && systemctl is-active --quiet "$SVC" && return 0
    done
    err "Страница не запустилась. Последние строки журнала:"
    journalctl -u "$SVC" -n 10 --no-pager
    return 1
}

# Логин и пароль. Новый пароль закрывает все старые входы и удаляет отпечатки
ask_login() {
    local name pass i
    for i in 1 2 3 4 5; do
        read -rp "Логин [Enter = admin]: " name || return 1
        name="${name:-admin}"
        IFS= read -rp "Пароль, не короче 8 знаков: " pass || return 1
        if printf '%s' "$pass" | MONITORING_CONF="$CONF" python3 -I "$DIR/monitoring.py" --passwd "$name"; then
            chown root:"$RUN_USER" "$CONF/user.json"
            rm -f "$STATE/passkeys.json"
            return 0
        fi
    done
    return 1
}

write_unit() {
    cat > "$UNIT" <<UNIT_EOF
[Unit]
Description=Server monitoring web page
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
Group=$RUN_USER
StateDirectory=monitoring
StateDirectoryMode=0750
Environment=MONITORING_CONF=$CONF MALLOC_ARENA_MAX=1 MALLOC_TRIM_THRESHOLD_=65536
ExecStartPre=+/bin/bash $SELF --cert
ExecStart=/usr/bin/python3 -I $DIR/monitoring.py
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT_EOF
    systemctl daemon-reload
    systemctl enable "$SVC" >/dev/null 2>&1
}

show_address() {
    echo ""
    echo -e "${GREEN}==================================================${NC}"
    echo -e "${GREEN}  Состояние сервера в браузере:${NC}"
    echo -e "${GREEN}  $(url)${NC}"
    echo -e "${GREEN}==================================================${NC}"
    if [[ -z "$(get DOMAIN)" ]]; then
        echo "Сейчас адрес http://, без шифрования: не используйте здесь пароль от других сайтов."
        echo "HTTPS и вход по отпечатку включаются позже: main.sh, пункт 3 (Установка веб-сервера), затем пункт 2."
    fi
}

install_all() {
    local port need=()
    if installed; then
        echo "Веб-сервер уже установлен, обновляю. Логин и пароль прежние."
        save_self; get_files; get_speedtest; write_unit; firewall open "$(get PORT)"
        restart || return 1
        show_address; return 0
    fi
    for port in python3 openssl curl; do command -v "$port" >/dev/null || need+=("$port"); done
    if (( ${#need[@]} )); then
        echo "Ставлю: ${need[*]}..."
        apt-get update -qq </dev/null >/dev/null 2>&1; apt-get install -y "${need[@]}" </dev/null >/dev/null 2>&1 || { err "Не удалось установить: ${need[*]}."; return 1; }
    fi
    save_self || { err "Не удалось сохранить копию скрипта в $DIR."; return 1; }
    get_files || { err "Не удалось скачать файлы страницы. Проверьте интернет и попробуйте снова."; return 1; }
    get_speedtest
    port=$DEFAULT_PORT
    while port_busy "$port"; do port=$((port + 1)); done
    id "$RUN_USER" >/dev/null 2>&1 || useradd -r -M -d /nonexistent -s /usr/sbin/nologin "$RUN_USER" || return 1
    install -d -m 750 -g "$RUN_USER" "$CONF"
    (umask 077; head -c 32 /dev/urandom | base64 > "$CONF/secret")
    chown root:"$RUN_USER" "$CONF/secret"; chmod 640 "$CONF/secret"
    # Из server_setup.sh логин и пароль приходят готовыми, подсказка не нужна
    [ -t 0 ] && echo -e "\nПридумайте логин и пароль для входа на страницу."
    if ! ask_login; then
        remove_all quiet
        note "Веб-сервер не установлен: логин и пароль не заданы. Установить позже: main.sh, пункт 3 (Установка веб-сервера)."
        return 1
    fi
    put "$port" "" ""
    write_unit
    firewall open "$port"
    restart || return 1
    ok "Веб-сервер установлен."
    show_address
}

# Копия сертификата: папка /root странице недоступна
copy_cert() {
    local domain src; domain=$(get DOMAIN); src="$CERTS/$(get CERT_DIR)"
    if [[ -z "$domain" ]]; then rm -f "$CONF/cert.pem" "$CONF/key.pem"
    elif [[ -s "$src/fullchain.pem" && -s "$src/private.key" ]]; then
        install -m 640 -g "$RUN_USER" "$src/fullchain.pem" "$CONF/cert.pem"
        install -m 640 -g "$RUN_USER" "$src/private.key" "$CONF/key.pem"
    fi
}

# Вызывает ssl.sh при выпуске, каждом продлении, синхронизации и удалении сертификатов
set_https() {
    local d="$1" port old_domain old_dir old_http domain
    installed || return 0
    port=$(get PORT); old_domain=$(get DOMAIN); old_dir=$(get CERT_DIR); old_http=$(get HTTP)
    if [[ "$d" == off ]]; then
        [[ -n "$old_domain" ]] || return 0
        put "$port" "" ""
        restart && ok "Веб-сервер: HTTPS выключен, адрес $(url)"
        return
    fi
    if ! [[ "$d" =~ ^[A-Za-z0-9.-]+$ && -s "$CERTS/$d/fullchain.pem" && -s "$CERTS/$d/private.key" ]]; then err "Веб-сервер: нет сертификата для домена '$d'."; return 1; fi
    # Прежний адрес остаётся, если новый сертификат подходит и для него (отпечатки привязаны к адресу)
    domain="$d"
    if [[ -n "$old_domain" ]] && openssl x509 -in "$CERTS/$d/fullchain.pem" -noout -checkhost "$old_domain" 2>/dev/null | grep -q 'does match'; then domain="$old_domain"; fi
    put "$port" "$domain" "$d" "$old_http"
    if restart && curl -sk -o /dev/null --max-time 10 "https://127.0.0.1:${port}/"; then
        ok "Веб-сервер: HTTPS включён, адрес $(url)"
        # HTTPS снова в порядке: http:// больше не нужен
        if http_open && https_ok; then put "$port" "$domain" "$d"; wn_port close "$port"; restart && echo "Вход по http:// закрыт."; fi
        return 0
    fi
    put "$port" "$old_domain" "$old_dir" "$old_http"; restart
    err "Веб-сервер не ответил по HTTPS, прежние настройки возвращены."
    return 1
}

run_ssl() {
    local tmp
    echo "Сейчас откроется ssl.sh. Пункт 1 выпускает сертификат, пункт 2 ставит уже выпущенный. Пункт 0 вернёт сюда."
    tmp=$(mktemp) || return 1
    if curl -fsSL --max-time 30 -o "$tmp" "$BASE_URL/ssl.sh" && head -n 1 "$tmp" | grep -q '^#!.*bash'; then
        bash "$tmp"
        echo ""
        echo "Вы вернулись в меню веб-сервера. Адрес: $(url)"
        [[ -n "$(get DOMAIN)" ]] && echo "Чтобы входить по отпечатку: откройте этот адрес, войдите по паролю, нажмите значок настроек справа вверху и «Добавить это устройство»."
    else err "Не удалось скачать ssl.sh. Проверьте интернет и попробуйте снова."; fi
    rm -f "$tmp"
}

# Вход по http:// при включённом HTTPS: запасной, на случай если HTTPS сломался
toggle_http() {
    if [[ -z "$(get DOMAIN)" ]]; then
        echo "HTTPS выключен, поэтому страница и так открывается по http://. После включения HTTPS (пункт 2) http:// закроется сам."
        return 0
    fi
    if http_open; then
        if ! https_ok; then
            err "HTTPS сейчас не работает, поэтому http:// оставлен: иначе страница не откроется совсем."
            echo "Почините HTTPS: пункт 2, откроется ssl.sh. После этого http:// закроется сам."
            return 1
        fi
        put "$(get PORT)" "$(get DOMAIN)" "$(get CERT_DIR)"
        wn_port close "$(get PORT)"
        restart && ok "Вход по http:// закрыт. Адрес: $(url)"
        return
    fi
    put "$(get PORT)" "$(get DOMAIN)" "$(get CERT_DIR)" on
    restart || return 1
    wn_port open "$(get PORT)"
    ok "Вход по http:// открыт: $(http_url)"
    echo "Вход там по логину и паролю, отпечаток по http:// не работает."
    note "По http:// пароль идёт без шифрования. Когда почините HTTPS, закройте http:// этим же пунктом 3."
    echo "При выпуске или продлении сертификата через ssl.sh http:// закроется сам."
}

change_port() {
    local old new; old=$(get PORT)
    read -rp "Новый порт, от 1024 до 65535 [Enter = оставить $old]: " new
    [[ -z "$new" || "$new" == "$old" ]] && { echo "Порт прежний."; return 0; }
    if ! [[ "$new" =~ ^[1-9][0-9]{3,4}$ ]] || (( new < 1024 || new > 65535 )); then err "Нужно число от 1024 до 65535."; return 1; fi
    if port_busy "$new"; then err "Порт $new уже занят другой программой."; return 1; fi
    put "$new" "$(get DOMAIN)" "$(get CERT_DIR)" "$(get HTTP)"
    firewall close "$old"; firewall open "$new"
    restart && ok "Новый адрес: $(url)"
}

remove_all() {
    local port; port=$(get PORT)
    systemctl disable --now "$SVC" >/dev/null 2>&1
    [[ -n "$port" ]] && firewall close "$port"
    rm -f "$UNIT"; systemctl daemon-reload
    rm -rf "${DIR:?}" "${CONF:?}" "${STATE:?}"
    id "$RUN_USER" >/dev/null 2>&1 && userdel "$RUN_USER" 2>/dev/null
    [[ "$1" == quiet ]] || ok "Веб-сервер удалён. Другие программы не тронуты."
}

case "$1" in
    --install) install_all; exit ;;
    --https)   set_https "$2"; exit ;;
    --cert)    copy_cert; exit 0 ;;
esac

# При каждом запуске меню страница обновляется до свежей версии
if installed; then
    save_self
    get_files
    if (( CHANGED )); then write_unit; restart && ok "Страница обновлена до новой версии."
    elif (( LOADED )); then echo "Обновлений страницы нет. Если правку сделали только что, GitHub отдаёт её через 5 минут."
    else note "Не удалось проверить обновление страницы: GitHub не ответил. Страница работает в прежней версии."; fi
    get_speedtest
fi

# Предупреждение, если на сервере нет никакого запрета по умолчанию (ни UFW, ни iptables). Когда всё в порядке, молчит
fw_warn() {
    LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' && return 0
    iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT DROP|^-A INPUT -j (REJECT|DROP)' && return 0
    echo -e "${RED}⚠️ Фаервол на сервере выключен.${NC} Включить: server_setup.sh (базовая настройка сервера)."
}

# Шапка: состояние, HTTPS и HTTP
print_home() {
    local st="${YELLOW}не установлен${NC}" https="-" http="-" port hint="пункт 1 (установка)."
    if installed; then
        port=$(get PORT)
        if systemctl is-active --quiet "$SVC"; then st="${GREEN}работает${NC} (порт ${port})"; else st="${RED}остановлен${NC} (порт ${port})"; fi
        if [[ -z "$(get DOMAIN)" ]]; then
            https="${YELLOW}выключен${NC} (включить: пункт 2)"; http="${YELLOW}открыт${NC} ($(http_url); закроется сам, когда включите HTTPS)"
            hint="включить HTTPS: пункт 2."
        elif http_open; then
            https="${GREEN}включён${NC} ($(url))"; http="${YELLOW}открыт${NC} ($(http_url), без шифрования; закрыть: пункт 3)"
            hint="закрыть вход по http://: пункт 3."
        else
            https="${GREEN}включён${NC} ($(url))"; http="${GREEN}закрыт${NC} (открыть: пункт 3)"
            hint="всё настроено, откройте адрес в браузере."
        fi
        systemctl is-active --quiet "$SVC" || hint="веб-сервер остановлен: пункт 5 (перезапустить)."
    fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   Веб-сервер: состояние сервера в браузере${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "Веб-сервер:     ${st}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Следующий шаг:  ${hint}"
    fw_warn
    echo -e "${YELLOW}==================================================${NC}"
}

while true; do
    print_home
    if ! installed; then
        echo "Страница в браузере: процессор, память, диск, сеть, программы и проверка скорости. Менять сервер через неё нельзя."
        echo "1. Установить"
        echo "0. Выход"
        read -rp "Выберите пункт [0-1]: " choice || exit 0
        case "$choice" in
            1) install_all ;;
            0) exit 0 ;;
            *) err "Введите 0 или 1." ;;
        esac
        continue
    fi
    echo "1. Сменить логин и пароль"
    echo "2. HTTPS и вход по отпечатку: $([[ -n "$(get DOMAIN)" ]] && echo "HTTPS включён" || echo "HTTPS выключен") (откроет ssl.sh)"
    if [[ -z "$(get DOMAIN)" ]]; then echo "3. Вход по http://: открыт (закроется сам, когда включите HTTPS)"
    elif http_open; then echo "3. Вход по http://: открыт (закрыть)"
    else echo "3. Вход по http://: закрыт (открыть, если HTTPS сломался)"; fi
    echo "4. Сменить порт"
    echo "5. Перезапустить"
    echo "6. Журнал (входы и ошибки)"
    echo "7. Удалить веб-сервер"
    echo "0. Выход"
    read -rp "Выберите пункт [0-7]: " choice || exit 0
    case "$choice" in
        1) echo "Все устройства выйдут, отпечатки удалятся: их нужно будет добавить заново."
           ask_login && restart && ok "Логин и пароль сохранены." ;;
        2) run_ssl ;;
        3) toggle_http ;;
        4) change_port ;;
        5) restart && ok "Работает: $(url)" ;;
        6) journalctl -u "$SVC" -n 40 --no-pager ;;
        7) read -rp "Удалить веб-сервер? [y/N, Enter = N (нет)]: " a
           [[ "$a" == [yYдД] ]] && remove_all ;;
        0) exit 0 ;;
        *) err "Введите число от 0 до 7." ;;
    esac
done
