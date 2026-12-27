#!/bin/bash
# qbittorrent.sh - qBittorrent-nox + WireGuard VPN + kill-switch для Ubuntu (Oracle Cloud)
#
# Схема та же, что в torrserver.sh для TorrServer: через VPN идёт ТОЛЬКО трафик пользователя
# "qbittorrent" (policy routing по UID). SSH, apt и всё остальное ходит напрямую.
#   - ответы веб-интерфейса qBittorrent (порт 8080 по умолчанию) идут напрямую к вам;
#   - kill-switch: если VPN упал, у пользователя qbittorrent нет сети вообще.
#
# Два сценария, скрипт определяет их сам:
#   1) На сервере уже есть WireGuard-конфиг (например, от torrserver.sh для TorrServer):
#      qBittorrent подключается к ТОМУ ЖЕ туннелю, второй VPN-ключ не нужен.
#      Конфиг не пересоздаётся, к нему добавляются две строки PostUp/PreDown.
#      TorrServer при этом продолжает работать как раньше.
#   2) Чистый сервер: скрипт спросит провайдера, примет ваш WireGuard-конфиг и настроит всё с нуля.
#
# У qBittorrent свои номера таблицы маршрутизации (101) и правил (91/101/111),
# поэтому он не пересекается с TorrServer (100 и 90/100/110).
#
# Дополнительно: создание .torrent из файла или папки и запуск раздачи.
#
# HTTPS для веб-интерфейса включает скрипт ssl.sh (пункты 1 и 2): он кладёт сертификат в /etc/qbittorrent-cert
# и прописывает его в qBittorrent. Этот скрипт сам определяет, что HTTPS включён, и ходит в веб-интерфейс
# по https://127.0.0.1 (с curl -k). На работу через VPN HTTPS не влияет.

export DEBIAN_FRONTEND=noninteractive

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}❌ Этот скрипт должен выполняться с правами root!${NC}"
    exit 1
fi

QB_USER="qbittorrent"
QB_SVC="qbittorrent"
QB_HOME="/home/${QB_USER}"
DL_DIR="${QB_HOME}/Downloads"
TORRENT_DIR="${QB_HOME}/torrent_files"
QB_CONF="${QB_HOME}/.config/qBittorrent/qBittorrent.conf"
QB_UNIT="/etc/systemd/system/${QB_SVC}.service"

TABLE=101
PRIO_SPORT=91
PRIO_ROUTE=101
PRIO_KILL=111
KS_SCRIPT="/usr/local/sbin/qbittorrent-ks.sh"
VPN_SCRIPT="/usr/local/sbin/qbittorrent-vpn.sh"
KS_UNIT="/etc/systemd/system/qbittorrent-killswitch.service"
NETWORKD_CONF="/etc/systemd/networkd.conf.d/vpn-scripts-killswitch.conf"   # общий с torrserver.sh
DROPIN_DIR="/etc/systemd/system/${QB_SVC}.service.d"
DROPIN="${DROPIN_DIR}/vpn.conf"

CRED_FILE="/etc/qbittorrent-credentials"
TRACKERS_FILE="/etc/qbittorrent-trackers.txt"
QB_CERT_DIR="/etc/qbittorrent-cert"      # сертификат для HTTPS веб-интерфейса (создаёт ssl.sh)
SSL_SCRIPT_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/ssl.sh"   # пункт 3 → 7 меню
STATE_FILE="/etc/qbittorrent-vpn.state"
CHROME_EXT_URL="https://github.com/Joy096/server/raw/refs/heads/main/chrome_torrent.zip"   # расширение для Chrome, пункт 7 (ссылка постоянная, файл заменяется)
UPD_SCRIPT="/usr/local/sbin/qbittorrent-update.sh"   # автообновление qBittorrent: создаётся на сервере, запускается из cron
UPD_LOG="/var/log/qbittorrent-update.log"
UPD_LAST="/var/lib/qbittorrent-update.last"          # версия пакета, на которую обновлялись в последний раз (чтобы не повторять неудачное обновление каждую ночь)
UPD_MARK="# QBITTORRENT_AUTOUPDATE"                  # метка строки в crontab root
UPD_CRON="40 2 * * *"                                # 2:40 по времени сервера; другие задачи: TorrServer 2:20, Lampa 3:00, система 4:00, копия AdGuard 4:20
NAS_SCRIPT="/usr/local/sbin/qbittorrent-nas.py"       # отправка завершённых торрентов на NAS (FRITZ!Box) по FTPS, меню: пункт 6
NAS_SVC="qbittorrent-nas"
NAS_TIMER="qbittorrent-nas.timer"
NAS_CONF="/etc/qbittorrent-nas.conf"                 # настройки подключения (JSON, права 600, есть пароль)
NAS_LOG="/var/log/qbittorrent-nas.log"
NAS_LOCK="/var/lock/qbittorrent-nas.lock"
NAS_STATE="/var/lib/qbittorrent-nas.state"
NAS_QUEUE="/var/lib/qbittorrent-nas/new"             # только для очистки: использовалось прежней версией (категория nas)
NAS_DONEQ="/var/lib/qbittorrent-nas/done"            # сюда qBittorrent кладёт пустой файл, когда торрент скачан
NAS_DONE_PATH="qbittorrent-nas-done.path"            # systemd следит за этой папкой и сразу запускает отправку
NAS_PATH="qbittorrent-nas-new.path"                  # то же
NAS_BOT_SVC="qbittorrent-nas-bot.service"            # меню бота Telegram (статус, включить/выключить, «Не беспокоить»)
NAS_BOT="/var/lib/qbittorrent-nas/bot.json"          # что выбрано кнопками бота
NAS_SKIP_CAT="без NAS"                               # торренты этой категории на роутер не отправляются
TS_STATE="/etc/torrserver-vpn.state"     # состояние torrserver.sh (чтобы подхватить название провайдера)
DEFAULT_WEB_PORT=8080

# Состояние между запусками
VPN_LABEL=""       # название провайдера (для сообщений)
VPN_NAME=""        # имя WireGuard-интерфейса и конфига
VPN_SHARED=""      # 1, если подключились к уже существующему конфигу (его создали не мы)
WEB_PORT="$DEFAULT_WEB_PORT"
# Что создал скрипт (чтобы удаление вернуло систему к состоянию "до установки"):
PKGS_ADDED=""      # пакеты, которых не было в системе
UFW_RULES=""       # правила UFW, которых не было (через пробел, например "8080/tcp")
USER_CREATED=""    # 1, если пользователя qbittorrent создали мы

CONF_NAME="vpn"
CONF=""
WG_SVC=""

apply_vpn_vars() {
    CONF_NAME="${VPN_NAME:-vpn}"
    CONF="/etc/wireguard/${CONF_NAME}.conf"
    WG_SVC="wg-quick@${CONF_NAME}"
}

load_state() {
    # shellcheck disable=SC1090
    [[ -f "$STATE_FILE" ]] && source "$STATE_FILE"
    apply_vpn_vars
}

save_state() {
    {
        echo "VPN_LABEL=$(printf '%q' "$VPN_LABEL")"
        echo "VPN_NAME=$(printf '%q' "$VPN_NAME")"
        echo "VPN_SHARED=$(printf '%q' "$VPN_SHARED")"
        echo "WEB_PORT=$(printf '%q' "$WEB_PORT")"
        echo "PKGS_ADDED=$(printf '%q' "$PKGS_ADDED")"
        echo "UFW_RULES=$(printf '%q' "$UFW_RULES")"
        echo "USER_CREATED=$(printf '%q' "$USER_CREATED")"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}

load_state

# ---------------------------------------------------------------- ОБЩИЕ ФУНКЦИИ

yn() { local a; read -rp "$1 (y/n): " a; [[ "$a" == "y" || "$a" == "Y" ]]; }

pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

# apt install с запоминанием пакетов, которых раньше в системе не было (для удаления)
apt_install_tracked() {
    local pkg
    local watch=("$@")
    local newly=()
    [[ " $* " == *" wireguard "* ]] && watch+=("wireguard-tools")

    for pkg in "${watch[@]}"; do
        pkg_installed "$pkg" || newly+=("$pkg")
    done

    apt-get update && apt-get install -y "$@" || return 1

    for pkg in "${newly[@]}"; do
        if pkg_installed "$pkg" && [[ " $PKGS_ADDED " != *" $pkg "* ]]; then
            PKGS_ADDED="${PKGS_ADDED:+$PKGS_ADDED }$pkg"
        fi
    done
    save_state
}

# Открывает порт в UFW; запоминает правило, только если его раньше не было
ufw_allow_tracked() {
    local rule="$1"
    command -v ufw &>/dev/null || { echo -e "${YELLOW}ufw не установлен, порт ${rule} не открываю.${NC}"; return; }
    if ! ufw show added 2>/dev/null | grep -qxF "ufw allow ${rule}"; then
        [[ " $UFW_RULES " != *" $rule "* ]] && UFW_RULES="${UFW_RULES:+$UFW_RULES }$rule"
        save_state
    fi
    ufw allow "$rule"
}

# Внешний IP. Аргументы (необязательно) - команда-обёртка, например: runuser -u qbittorrent --
get_ip() {
    local url ip
    for url in https://icanhazip.com https://api.ipify.org https://ifconfig.me; do
        ip=$("$@" curl -4 -s --connect-timeout 10 "$url" 2>/dev/null | tr -d ' \n\r')
        if [[ -n "$ip" ]]; then
            echo "$ip"
            return
        fi
    done
}

# Ядро и iproute2 должны уметь правила по UID, протоколу и порту
check_kernel_support() {
    if ip rule add priority 9999 ipproto tcp sport 65000 lookup main 2>/dev/null; then
        ip rule del priority 9999 2>/dev/null
        if ip rule add priority 9999 uidrange 65000-65000 lookup main 2>/dev/null; then
            ip rule del priority 9999 2>/dev/null
            return 0
        fi
    fi
    echo -e "${RED}❌ Ядро или iproute2 не поддерживает ip rule с ipproto/sport/uidrange. Схема работать не будет.${NC}"
    echo "   Проверьте: uname -r; ip -V"
    return 1
}

ensure_user() {
    if ! id -u "$QB_USER" &>/dev/null; then
        useradd -r -m -d "$QB_HOME" -s /usr/sbin/nologin "$QB_USER" && { USER_CREATED=1; save_state; }
    fi
    mkdir -p "$DL_DIR" "$TORRENT_DIR"
    chown "$QB_USER:$QB_USER" "$QB_HOME" "$DL_DIR" "$TORRENT_DIR"
}

# Порт веб-интерфейса: из конфига qBittorrent, потом из состояния, по умолчанию 8080
detect_port() {
    local p
    p=$(grep -oP '^WebUI\\Port=\K[0-9]+' "$QB_CONF" 2>/dev/null | head -n 1)
    [[ -n "$p" ]] && WEB_PORT="$p"
    [[ -z "$WEB_PORT" ]] && WEB_PORT="$DEFAULT_WEB_PORT"
}

# Протокол веб-интерфейса по настройкам: https, если в конфиге qBittorrent включён HTTPS (его включает ssl.sh)
web_scheme() {
    local en
    en=$(grep -oiP '^WebUI\\HTTPS\\Enabled=\K\w+' "$QB_CONF" 2>/dev/null | head -n 1)
    if [[ "${en,,}" == "true" ]]; then echo https; else echo http; fi
}

# Адрес веб-интерфейса для запросов с самого сервера. Запросы к нему делаются с curl -k:
# сертификат выписан на ваш домен, а не на 127.0.0.1, поэтому проверку имени нужно пропускать.
web_base() {
    local s
    detect_port
    s=$(web_scheme)
    if [[ "$s" == "https" ]] \
        && ! curl -sk -o /dev/null --max-time 3 "https://127.0.0.1:${WEB_PORT}/" 2>/dev/null \
        && curl -s -o /dev/null --max-time 3 "http://127.0.0.1:${WEB_PORT}/" 2>/dev/null; then
        s=http   # HTTPS включён в настройках, но не поднялся (например, не прочитался сертификат): отвечает HTTP
    fi
    echo "${s}://127.0.0.1:${WEB_PORT}"
}

vpn_configured() { [[ -n "$VPN_NAME" && -f "$CONF" ]]; }

# Конфиг общий, если его создали не мы или к нему подключён TorrServer
wg_shared() {
    [[ "$VPN_SHARED" == "1" ]] && return 0
    [[ -f "$CONF" ]] && grep -q 'torrserver-vpn\.sh' "$CONF" 2>/dev/null
}

qb_installed() { [[ -f "$QB_UNIT" ]]; }

# Ключ в секции [Preferences] файла qBittorrent.conf (старая строка заменяется).
# Ключ передаётся как в файле, с одним обратным слэшем: set_pref 'WebUI\Port' 8080
set_pref() {
    local key="$1" val="$2" f="${3:-$QB_CONF}"
    mkdir -p "$(dirname "$f")"
    [[ -f "$f" ]] || : > "$f"
    grep -q '^\[Preferences\]' "$f" || printf '\n[Preferences]\n' >> "$f"
    KEY="$key" VAL="$val" awk '
        BEGIN { prefix = ENVIRON["KEY"] "=" }
        index($0, prefix) == 1 { next }
        { print }
        /^\[Preferences\]/ { print ENVIRON["KEY"] "=" ENVIRON["VAL"] }
    ' "$f" > "${f}.tmp" && cat "${f}.tmp" > "$f"
    rm -f "${f}.tmp"
}

# Привязка qBittorrent к интерфейсу VPN (Tools -> Options -> Advanced -> Network interface).
# Менять файл можно только при остановленной службе: qBittorrent перезаписывает его при выходе.
# Эти ключи лежат в секции [BitTorrent], а не в [Preferences].
set_bt_key() {
    local key="$1" val="$2" f="$QB_CONF"
    mkdir -p "$(dirname "$f")"
    [[ -f "$f" ]] || : > "$f"
    grep -q '^\[BitTorrent\]' "$f" || printf '\n[BitTorrent]\n' >> "$f"
    KEY="$key" VAL="$val" awk '
        BEGIN { prefix = ENVIRON["KEY"] "="; insec = 0 }
        /^\[/ { insec = ($0 == "[BitTorrent]") }
        insec && index($0, prefix) == 1 { next }
        { print }
        $0 == "[BitTorrent]" { print ENVIRON["KEY"] "=" ENVIRON["VAL"] }
    ' "$f" > "${f}.tmp" && cat "${f}.tmp" > "$f"
    rm -f "${f}.tmp"
}
set_qb_interface() {
    [[ -n "$1" ]] || return 0
    set_bt_key 'Session\Interface' "$1"
    set_bt_key 'Session\InterfaceName' "$1"
}
clear_qb_interface() {
    [[ -f "$QB_CONF" ]] && sed -i '/^Session\\Interface=/d; /^Session\\InterfaceName=/d' "$QB_CONF"
    return 0
}

# Хеш пароля веб-интерфейса в формате qBittorrent: PBKDF2-HMAC-SHA512, 100000 итераций, соль 16 байт
qb_hash() {
    printf '%s' "$1" | python3 -c '
import sys, os, hashlib, base64
pw = sys.stdin.buffer.read()
salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha512", pw, salt, 100000, 64)
print(base64.b64encode(salt).decode() + ":" + base64.b64encode(dk).decode())
'
}

# Записывает логин и пароль в конфиг qBittorrent (служба в это время должна быть остановлена)
write_webui_credentials() {
    local user="$1" pass="$2" h
    h=$(qb_hash "$pass") || return 1
    set_pref 'WebUI\Username' "$user"
    set_pref 'WebUI\Password_PBKDF2' "\"@ByteArray(${h})\""
    chown -R "$QB_USER:$QB_USER" "${QB_HOME}/.config"
    chmod 600 "$QB_CONF"
}

save_credentials() {
    ( umask 077; printf '%s:%s\n' "$1" "$2" > "$CRED_FILE" )
}

# Вход в API. Печатает путь к файлу cookie или ничего при ошибке.
# Внимание: после 5 неверных входов qBittorrent банит адрес на час, поэтому пароль берём только из файла.
api_login() {
    [[ -f "$CRED_FILE" ]] || return 1
    detect_port
    local user pass jar res
    user=$(cut -d: -f1 "$CRED_FILE")
    pass=$(cut -d: -f2- "$CRED_FILE")
    jar=$(mktemp)
    res=$(curl -sk -c "$jar" --max-time 8 --data-urlencode "username=${user}" --data-urlencode "password=${pass}" \
        "$(web_base)/api/v2/auth/login")
    if [[ "$res" == "Ok." ]]; then
        echo "$jar"
    else
        rm -f "$jar"
        return 1
    fi
}

wait_for_web() {
    local i code
    detect_port
    echo -n "Жду запуска веб-интерфейса"
    for i in $(seq 1 40); do
        code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "$(web_base)/" 2>/dev/null)
        [[ "$code" == "200" ]] && { echo; return 0; }
        echo -n "."; sleep 1
    done
    echo
    return 1
}

# ---------------------------------------------------------------- VPN-ПРОВАЙДЕР

sanitize_iface() {
    local s
    s=$(echo "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_-]+/-/g; s/^-+//; s/-+$//' | cut -c1-15 | sed -E 's/-+$//')
    echo "${s:-vpn}"
}

validate_wg_conf() {
    local f="$1" item label regex answer
    local missing=()
    local checks=(
        "[Interface]|^\[Interface\]"
        "PrivateKey|^[[:space:]]*PrivateKey[[:space:]]*="
        "Address|^[[:space:]]*Address[[:space:]]*="
        "[Peer]|^\[Peer\]"
        "PublicKey|^[[:space:]]*PublicKey[[:space:]]*="
        "Endpoint|^[[:space:]]*Endpoint[[:space:]]*="
        "AllowedIPs|^[[:space:]]*AllowedIPs[[:space:]]*="
    )
    for item in "${checks[@]}"; do
        label="${item%%|*}"
        regex="${item#*|}"
        grep -qiE "$regex" "$f" || missing+=("$label")
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo -e "${RED}❌ Это не похоже на конфиг WireGuard. Не хватает: ${missing[*]}${NC}"
        return 1
    fi

    if ! grep -iE '^[[:space:]]*AllowedIPs' "$f" | grep -q '0\.0\.0\.0/0'; then
        echo -e "${YELLOW}⚠️ В AllowedIPs нет 0.0.0.0/0: через такой туннель пойдёт не весь трафик qBittorrent.${NC}"
        echo "   Обычно у VPN-провайдера там должно быть 0.0.0.0/0 (или 0.0.0.0/0, ::/0)."
        yn "Всё равно продолжить?" || return 1
    fi
    return 0
}

# Правка СВОЕГО (только что вставленного) wg-конфига под нашу схему, так же как в torrserver.sh.
# Строки, относящиеся к TorrServer (torrserver-vpn.sh), не трогаем.
fix_vpn_config() {
    local conf_file="$1"

    sed -i 's/\r$//' "$conf_file"

    # Бэкап исходного конфига провайдера (один раз, до первой правки)
    if ! grep -q "$VPN_SCRIPT" "$conf_file"; then
        cp -a "$conf_file" "${conf_file}.bak.$(date +%Y%m%d-%H%M%S)"
        chmod 600 "${conf_file}".bak.* 2>/dev/null
    fi

    sed -i -E '/torrserver-vpn\.sh/!{/^[[:space:]]*(Table|PostUp|PreUp|PreDown|PostDown|DNS|SaveConfig)[[:space:]]*=/Id}' "$conf_file"

    local tmp_file
    tmp_file=$(mktemp)
    awk -v up="PostUp = ${VPN_SCRIPT} up %i" -v down="PreDown = ${VPN_SCRIPT} down %i" '
        /^[[:space:]]*Address[[:space:]]*=/ {
            line = $0
            sub(/^[^=]*=/, "", line)
            n = split(line, parts, ",")
            out = ""
            for (i = 1; i <= n; i++) {
                gsub(/^[ \t\r]+|[ \t\r]+$/, "", parts[i])
                if (parts[i] != "" && parts[i] !~ /:/) out = out (out == "" ? "" : ", ") parts[i]
            }
            if (out != "") print "Address = " out; else print $0
            next
        }
        { print }
        /^\[Interface\]/ && !done { print "Table = off"; print up; print down; done = 1 }
    ' "$conf_file" > "$tmp_file" && cat "$tmp_file" > "$conf_file"
    rm -f "$tmp_file"

    if ! grep -qiE '^[[:space:]]*PersistentKeepalive[[:space:]]*=' "$conf_file"; then
        sed -i '0,/^\[Peer\]/s//[Peer]\nPersistentKeepalive = 25/' "$conf_file"
    fi

    chmod 600 "$conf_file"
}

# Подключение к УЖЕ настроенному конфигу (например, от torrserver.sh): добавляем только наши строки.
join_wg_conf() {
    local conf_file="$1"

    if ! grep -qiE '^[[:space:]]*Table[[:space:]]*=[[:space:]]*off' "$conf_file"; then
        echo -e "${RED}❌ В ${conf_file} нет строки «Table = off».${NC}"
        echo "   Через такой конфиг wg-quick завернёт ВЕСЬ трафик сервера в VPN, включая SSH. Подключаться к нему нельзя."
        echo "   Выберите «добавить отдельный конфиг» или настройте этот конфиг скриптом torrserver.sh."
        return 1
    fi

    if grep -qF "$VPN_SCRIPT" "$conf_file"; then
        return 0
    fi

    cp -a "$conf_file" "${conf_file}.qb-bak.$(date +%Y%m%d-%H%M%S)"
    chmod 600 "${conf_file}".qb-bak.* 2>/dev/null

    local tmp_file
    tmp_file=$(mktemp)
    awk -v up="PostUp = ${VPN_SCRIPT} up %i" -v down="PreDown = ${VPN_SCRIPT} down %i" '
        { print }
        /^\[Interface\]/ && !done { print up; print down; done = 1 }
    ' "$conf_file" > "$tmp_file" && cat "$tmp_file" > "$conf_file"
    rm -f "$tmp_file"
    chmod 600 "$conf_file"
}

# Название провайдера для общего конфига: берём из состояния TorrServer, если оно есть
guess_label() {
    local name="$1" label=""
    if [[ -f "$TS_STATE" ]]; then
        label=$( ( source "$TS_STATE" 2>/dev/null; [[ "$VPN_NAME" == "$name" ]] && echo "$VPN_LABEL" ) )
    fi
    echo "${label:-$name}"
}

ask_vpn_provider() {
    local label iface
    echo -e "\n${YELLOW}=== VPN-провайдер ===${NC}"
    read -rp "Название VPN-провайдера (например: ClearVPN, Mullvad, ProtonVPN): " label
    [[ -z "$label" ]] && label="VPN"

    iface=$(sanitize_iface "$label")
    # Не должно совпадать с существующим интерфейсом или конфигом (в том числе чужим)
    if { ip link show dev "$iface" &>/dev/null && ! wg show "$iface" &>/dev/null; } || [[ -f "/etc/wireguard/${iface}.conf" ]]; then
        iface="$(echo "$iface" | cut -c1-12)-qb"
    fi

    VPN_LABEL="$label"
    VPN_NAME="$iface"
    VPN_SHARED=""
    apply_vpn_vars
    save_state
    echo -e "${GREEN}Провайдер: ${VPN_LABEL}. Интерфейс и конфиг: ${CONF_NAME} (${CONF})${NC}"
}

# ---------------------------------------------------------------- МАРШРУТИЗАЦИЯ И KILL-SWITCH

# Ubuntu 26.04 и новее: у wg-quick есть профиль AppArmor (/etc/apparmor.d/wg-quick), он запрещает запускать из PostUp/PreDown
# программы, которых нет в его списке. Без разрешения туннель не поднимается: "qbittorrent-vpn.sh: Permission denied", status=126.
# Проверка по самому профилю, а не по версии Ubuntu: нет профиля (Ubuntu 24.04 и старше) - ничего не делаем.
# В /etc/apparmor.d/local/wg-quick добавляется одна строка только для нашего файла; чужие строки не трогаются.
AA_PROFILE="/etc/apparmor.d/wg-quick"
AA_LOCAL="/etc/apparmor.d/local/wg-quick"

apparmor_allow_vpn_script() {
    [[ -f "$AA_PROFILE" ]] || return 0
    local rule="${VPN_SCRIPT} Ux,"
    if ! grep -qE '^[[:space:]]*include if exists <local/wg-quick>' "$AA_PROFILE"; then
        echo -e "${YELLOW}⚠️ На сервере есть профиль AppArmor для wg-quick, но без подключения local/wg-quick: разрешение для ${VPN_SCRIPT} добавить не могу.${NC}"
        echo "   Если туннель не поднимется (Permission denied в journalctl -u ${WG_SVC}), пришлите вывод: grep -n include ${AA_PROFILE}"
        return 0
    fi
    grep -qxF "$rule" "$AA_LOCAL" 2>/dev/null && return 0
    mkdir -p "$(dirname "$AA_LOCAL")"
    echo "$rule" >> "$AA_LOCAL"
    if command -v apparmor_parser &>/dev/null && apparmor_parser -r "$AA_PROFILE" 2>/dev/null; then
        echo -e "${GREEN}ℹ️ AppArmor (Ubuntu 26.04+): wg-quick разрешено запускать ${VPN_SCRIPT}.${NC}"
    else
        echo -e "${YELLOW}⚠️ Разрешение для ${VPN_SCRIPT} записано в ${AA_LOCAL}, но перезагрузить профиль не удалось. Выполните: apparmor_parser -r ${AA_PROFILE}${NC}"
    fi
}

# Убирает только свою строку (при отвязке от VPN и удалении)
apparmor_remove_vpn_script() {
    local rule="${VPN_SCRIPT} Ux,"
    grep -qxF "$rule" "$AA_LOCAL" 2>/dev/null || return 0
    grep -vxF "$rule" "$AA_LOCAL" > "${AA_LOCAL}.tmp"   # код 1 здесь не ошибка: наша строка была последней
    [[ -f "${AA_LOCAL}.tmp" ]] && cat "${AA_LOCAL}.tmp" > "$AA_LOCAL"
    rm -f "${AA_LOCAL}.tmp"
    [[ -f "$AA_PROFILE" ]] && command -v apparmor_parser &>/dev/null && apparmor_parser -r "$AA_PROFILE" 2>/dev/null
    return 0
}

# Второй замок kill-switch работает через nftables
ensure_nft() {
    command -v nft &>/dev/null && return 0
    apt_install_tracked nftables
    hash -r
    command -v nft &>/dev/null && return 0
    echo -e "${RED}❌ Не удалось установить пакет nftables: без него защита не включается. Проверьте интернет и повторите.${NC}"
    return 1
}

# systemd-networkd при своём перезапуске (например, при обновлении системы) удаляет чужие правила маршрутизации,
# то есть и kill-switch. Запрещаем ему это. Файл общий для torrserver.sh и qbittorrent.sh; читается при следующем запуске networkd.
networkd_keep_rules() {
    mkdir -p "$(dirname "$NETWORKD_CONF")"
    printf '# Создано torrserver.sh / qbittorrent.sh: не удалять правила kill-switch\n[Network]\nManageForeignRoutingPolicyRules=no\n' > "$NETWORKD_CONF"
    chmod 644 "$NETWORKD_CONF"
}

networkd_keep_rules_remove() {
    [[ -e "/etc/systemd/system/torrserver-killswitch.service" ]] && return 0   # файл ещё нужен torrserver
    rm -f "$NETWORKD_CONF"
}

install_routing_helpers() {
    detect_port
    networkd_keep_rules

    cat > "$KS_SCRIPT" <<'KSEOF'
#!/bin/bash
# up|down|fw. Ответы веб-интерфейса qBittorrent с порта PORT идут обычным маршрутом,
# любой другой трафик пользователя qbittorrent запрещён, пока нет правила через VPN.
U=$(id -u qbittorrent) || exit 1
PORT=__PORT__
clean() {
    for p in __PSPORT__ __PKILL__; do
        while ip -4 rule del priority $p 2>/dev/null; do :; done
        while ip -6 rule del priority $p 2>/dev/null; do :; done
    done
}
# Второй замок: файрвол nftables. Не зависит от правил маршрутизации: даже если они пропадут, пользователь qbittorrent
# может выходить только в сам сервер (lo), в туннель VPN и отвечать с портов веб-интерфейса.
# Имя туннеля: аргумент $1, а если его нет, из файла состояния. Нет имени - закрыто всё.
# Метка 0x5650: зашифрованные пакеты самого WireGuard. Ядро считает их пакетами того же пользователя, без этой строки
# замок отрезал бы и VPN. Метку ставит туннель (wg set ... fwmark), обычная программа поставить её не может.
firewall() {
    local ifc="${1:-$(grep -oP '^VPN_NAME=\K[a-zA-Z0-9_-]+' "/etc/qbittorrent-vpn.state" 2>/dev/null)}"
    nft -f - <<NFTEOF
table inet qbittorrent_ks
delete table inet qbittorrent_ks
table inet qbittorrent_ks {
    chain out {
        type filter hook output priority 0; policy accept;
        meta skuid $U jump lock
    }
    chain lock {
        oifname "lo" accept
        ${ifc:+oifname "$ifc" accept}
        meta mark 0x5650 meta l4proto udp accept
        tcp sport { $PORT } accept
        counter reject with icmpx type admin-prohibited
    }
}
NFTEOF
}
case "$1" in
    up)
        firewall || exit 1   # сначала файрвол, потом правила: без щели между ними
        clean
        ip -4 rule add priority __PSPORT__ ipproto tcp sport "$PORT" lookup main || exit 1
        ip -4 rule add priority __PKILL__ uidrange "$U-$U" prohibit || exit 1
        ip -6 rule add priority __PSPORT__ ipproto tcp sport "$PORT" lookup main 2>/dev/null
        ip -6 rule add priority __PKILL__ uidrange "$U-$U" prohibit 2>/dev/null
        ;;
    fw) firewall "$2" || exit 1 ;;   # вызывает qbittorrent-vpn.sh при подъёме туннеля: имя туннеля могло смениться
    down) clean; nft delete table inet qbittorrent_ks 2>/dev/null ;;
    *) exit 1 ;;
esac
exit 0
KSEOF
    sed -i -e "s/__PORT__/${WEB_PORT}/" -e "s/__PSPORT__/${PRIO_SPORT}/g" -e "s/__PKILL__/${PRIO_KILL}/g" "$KS_SCRIPT"

    cat > "$VPN_SCRIPT" <<'VPNEOF'
#!/bin/bash
# up|down <интерфейс>
U=$(id -u qbittorrent) || exit 1
TABLE=__TABLE__
case "$1" in
    up)
        wg set "$2" fwmark 0x5650
        /usr/local/sbin/qbittorrent-ks.sh fw "$2"
        ip route replace default dev "$2" table "$TABLE" || exit 1
        while ip -4 rule del priority __PROUTE__ 2>/dev/null; do :; done
        ip -4 rule add priority __PROUTE__ uidrange "$U-$U" lookup "$TABLE" || exit 1
        # Туннель поднялся заново (перезапуск VPN): перезапускаем qBittorrent, чтобы он сам переподключился.
        # Если служба не запущена (загрузка системы), команда ничего не делает.
        systemctl try-restart --no-block qbittorrent.service >/dev/null 2>&1
        ;;
    down)
        while ip -4 rule del priority __PROUTE__ 2>/dev/null; do :; done
        ip route flush table "$TABLE" 2>/dev/null
        ;;
    *) exit 1 ;;
esac
exit 0
VPNEOF
    sed -i -e "s/__TABLE__/${TABLE}/" -e "s/__PROUTE__/${PRIO_ROUTE}/g" "$VPN_SCRIPT"
    chmod 755 "$KS_SCRIPT" "$VPN_SCRIPT"
    apparmor_allow_vpn_script

    cat > "$KS_UNIT" <<UNITEOF
[Unit]
Description=qBittorrent kill-switch (запрет трафика мимо VPN)
Before=${QB_SVC}.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${KS_SCRIPT} up
ExecStop=${KS_SCRIPT} down

[Install]
WantedBy=multi-user.target
UNITEOF

    systemctl daemon-reload
    systemctl enable qbittorrent-killswitch &>/dev/null
    systemctl restart qbittorrent-killswitch
}

# Зависимость службы qBittorrent от kill-switch и WireGuard (через drop-in)
fix_systemd_dropin() {
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN" <<DROPEOF
[Unit]
Requires=qbittorrent-killswitch.service
Wants=${WG_SVC}.service
After=qbittorrent-killswitch.service ${WG_SVC}.service network-online.target
DROPEOF
    systemctl daemon-reload
}

# ---------------------------------------------------------------- VPN: ПОДКЛЮЧЕНИЕ

setup_vpn() {
    echo -e "\n${YELLOW}=== VPN для qBittorrent ===${NC}"
    apt_install_tracked wireguard curl ufw iproute2 python3 || return 1
    check_kernel_support || return 1
    ensure_nft || return 1

    ensure_user
    install_routing_helpers

    # Уже подключались: просто перенастроить
    if vpn_configured; then
        echo -e "${GREEN}Текущий VPN: ${VPN_LABEL:-?} (интерфейс ${CONF_NAME})$(wg_shared && echo ', общий конфиг')${NC}"
        if ! yn "Заменить VPN-конфиг или сменить провайдера?"; then
            reapply_vpn
            return $?
        fi
        remove_vpn_parts_for_replace
    fi

    # Есть ли уже WireGuard-конфиги на сервере
    local confs=() f n
    for f in /etc/wireguard/*.conf; do
        [[ -f "$f" ]] || continue
        n=$(basename "$f" .conf)
        confs+=("$n")
    done

    local choice="2" pick=""
    if [[ ${#confs[@]} -gt 0 ]]; then
        echo -e "\nНа сервере уже есть WireGuard-конфиг(и):"
        local i=1
        for n in "${confs[@]}"; do
            echo "   ${i}. ${n}  $(grep -q 'torrserver-vpn\.sh' "/etc/wireguard/${n}.conf" 2>/dev/null && echo '(используется TorrServer)')"
            i=$((i + 1))
        done
        echo
        echo "1. Использовать существующий туннель (второй VPN-ключ не нужен)"
        echo "2. Добавить отдельный конфиг для qBittorrent"
        read -rp "Выберите [1-2, Enter = 1]: " choice
        [[ "$choice" != "2" ]] && choice="1"
        if [[ "$choice" == "1" ]]; then
            if [[ ${#confs[@]} -eq 1 ]]; then
                pick="${confs[0]}"
            else
                read -rp "Номер конфига [1-${#confs[@]}]: " i
                if [[ ! "$i" =~ ^[0-9]+$ ]] || (( i < 1 || i > ${#confs[@]} )); then
                    echo -e "${RED}Неверный номер.${NC}"
                    return 1
                fi
                pick="${confs[$((i - 1))]}"
            fi
        fi
    fi

    if [[ "$choice" == "1" ]]; then
        VPN_NAME="$pick"
        VPN_LABEL=$(guess_label "$pick")
        VPN_SHARED=1
        apply_vpn_vars
        join_wg_conf "$CONF" || { VPN_NAME=""; VPN_LABEL=""; VPN_SHARED=""; apply_vpn_vars; return 1; }
        save_state
        activate_shared_tunnel
        return $?
    fi

    # Отдельный конфиг (чистый сервер или второй туннель)
    ask_vpn_provider
    echo -e "\n${YELLOW}Вставьте содержимое .conf файла WireGuard от ${VPN_LABEL} и нажмите ENTER, затем Ctrl+D:${NC}"
    mkdir -p /etc/wireguard
    ( umask 077; cat > "$CONF" )

    if [[ ! -s "$CONF" ]]; then
        echo -e "${RED}❌ Файл конфигурации пуст.${NC}"
        rm -f "$CONF"
        VPN_NAME=""; VPN_LABEL=""; apply_vpn_vars; save_state
        return 1
    fi

    sed -i 's/\r$//' "$CONF"
    if ! validate_wg_conf "$CONF"; then
        echo -e "${RED}Конфиг не принят и удалён. Запустите пункт 2 → 1 и вставьте конфиг заново.${NC}"
        rm -f "$CONF"
        VPN_NAME=""; VPN_LABEL=""; apply_vpn_vars; save_state
        return 1
    fi

    fix_vpn_config "$CONF"
    # Метка: конфиг создан скриптом, его можно удалить, когда он больше никому не нужен
    grep -q 'vpn-scripts-managed' "$CONF" || sed -i '1i # vpn-scripts-managed' "$CONF"
    [[ -f "$DROPIN" ]] && fix_systemd_dropin

    systemctl restart "$WG_SVC"
    systemctl enable "$WG_SVC" &>/dev/null

    if wg show "$CONF_NAME" &>/dev/null; then
        echo -e "${GREEN}✅ WireGuard (${VPN_LABEL}, интерфейс ${CONF_NAME}) запущен!${NC}"
    else
        echo -e "${RED}❌ Ошибка запуска WireGuard. Смотрите: journalctl -u ${WG_SVC} -n 30${NC}"
        return 1
    fi
}

# Общий туннель: добавленные строки PostUp сработают при следующем старте, поэтому включаем маршрут сразу,
# не перезапуская туннель (TorrServer при этом не страдает).
activate_shared_tunnel() {
    if wg show "$CONF_NAME" &>/dev/null; then
        "$VPN_SCRIPT" up "$CONF_NAME" && echo -e "${GREEN}✅ qBittorrent подключён к туннелю ${CONF_NAME} (${VPN_LABEL}); перезапуск туннеля не потребовался.${NC}"
    else
        systemctl enable --now "$WG_SVC" &>/dev/null
        if wg show "$CONF_NAME" &>/dev/null; then
            echo -e "${GREEN}✅ Туннель ${CONF_NAME} (${VPN_LABEL}) был выключен, я его запустил.${NC}"
        else
            echo -e "${RED}❌ Не удалось поднять туннель. Смотрите: journalctl -u ${WG_SVC} -n 30${NC}"
            return 1
        fi
    fi
    [[ -f "$DROPIN" ]] && fix_systemd_dropin
    return 0
}

# Повторное применение без замены конфига
reapply_vpn() {
    if wg_shared; then
        join_wg_conf "$CONF" || return 1
        activate_shared_tunnel
    else
        fix_vpn_config "$CONF"
        systemctl restart "$WG_SVC"
        systemctl enable "$WG_SVC" &>/dev/null
    fi
}

# Подготовка к замене VPN: старое подключение убираем (общий конфиг остаётся другому скрипту)
remove_vpn_parts_for_replace() {
    if qb_installed && grep -q 'Session\\Interface=' "$QB_CONF" 2>/dev/null; then
        # Имя интерфейса сменится: старую привязку снимаем (новая ставится пунктом 2 → 2)
        systemctl stop "$QB_SVC" 2>/dev/null
        clear_qb_interface
        systemctl start "$QB_SVC" 2>/dev/null
    fi
    if wg_shared; then
        [[ -x "$VPN_SCRIPT" ]] && "$VPN_SCRIPT" down "$CONF_NAME" 2>/dev/null
        [[ -f "$CONF" ]] && sed -i '\#qbittorrent-vpn\.sh#d' "$CONF"
    fi
    remove_vpn_parts
    save_state
}

# ---------------------------------------------------------------- УСТАНОВКА QBITTORRENT

ask_web_settings() {
    local in
    WEB_PORT_NEW=""; WEB_USER_NEW=""; WEB_PASS_NEW=""
    while true; do
        read -rp "Порт веб-интерфейса [${DEFAULT_WEB_PORT}]: " in
        in="${in:-$DEFAULT_WEB_PORT}"
        if [[ ! "$in" =~ ^[0-9]+$ ]] || (( in < 1024 || in > 65535 )); then
            echo -e "${RED}Порт должен быть числом от 1024 до 65535. Попробуйте ещё раз.${NC}"
        elif ss -ltn 2>/dev/null | grep -q ":${in} " && ! { qb_installed && [[ "$in" == "$WEB_PORT" ]]; }; then
            echo -e "${RED}Порт ${in} уже занят другой программой. Выберите другой.${NC}"
        else
            WEB_PORT_NEW="$in"
            break
        fi
    done
    read -rp "Логин веб-интерфейса [admin]: " WEB_USER_NEW
    WEB_USER_NEW="${WEB_USER_NEW:-admin}"
    while true; do
        read -rp "Пароль веб-интерфейса (минимум 8 символов): " in
        if (( ${#in} < 8 )); then
            echo -e "${RED}Слишком короткий: ${#in} симв., нужно минимум 8. Попробуйте ещё раз.${NC}"
        else
            WEB_PASS_NEW="$in"
            break
        fi
    done
}

write_qb_unit() {
    cat > "$QB_UNIT" <<UNITEOF
[Unit]
Description=qBittorrent-nox
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${QB_USER}
Group=${QB_USER}
ExecStart=/usr/bin/qbittorrent-nox --webui-port=${WEB_PORT}
Restart=always
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNITEOF
    systemctl daemon-reload
}

# Общая часть установки (режимы с VPN и без)
install_qbittorrent_core() {
    apt_install_tracked qbittorrent-nox mktorrent curl ufw python3 || return 1
    ensure_user

    systemctl stop "$QB_SVC" 2>/dev/null

    if [[ -f "$QB_CONF" ]]; then
        echo -e "${YELLOW}Найден прежний конфиг qBittorrent: логин и пароль сохраняются.${NC}"
        detect_port
        read -rp "Порт веб-интерфейса [${WEB_PORT}]: " in
        [[ "$in" =~ ^[0-9]+$ ]] && (( in >= 1024 && in <= 65535 )) && WEB_PORT="$in"
        set_pref 'WebUI\Port' "$WEB_PORT"
        chown -R "$QB_USER:$QB_USER" "${QB_HOME}/.config"
    else
        ask_web_settings
        WEB_PORT="$WEB_PORT_NEW"
        mkdir -p "$(dirname "$QB_CONF")"
        printf '[LegalNotice]\nAccepted=true\n' > "$QB_CONF"
        set_pref 'WebUI\Port' "$WEB_PORT"
        set_pref 'Downloads\SavePath' "$DL_DIR"
        write_webui_credentials "$WEB_USER_NEW" "$WEB_PASS_NEW" || { echo -e "${RED}Не удалось записать пароль.${NC}"; return 1; }
        save_credentials "$WEB_USER_NEW" "$WEB_PASS_NEW"
    fi
    save_state

    write_qb_unit
    systemctl enable "$QB_SVC" &>/dev/null
    systemctl restart "$QB_SVC"

    ufw_allow_tracked "${WEB_PORT}/tcp"

    if wait_for_web; then
        echo -e "${GREEN}✅ qBittorrent запущен.${NC}"
    else
        echo -e "${RED}❌ Веб-интерфейс не ответил. Смотрите: journalctl -u ${QB_SVC} -n 30${NC}"
        return 1
    fi
}

# Привязка qBittorrent к VPN: kill-switch, drop-in, перезапуск службы
fix_qbit_binding() {
    if ! vpn_configured; then
        echo -e "${RED}❌ VPN не настроен. Сначала выполните пункт 2 → 1: иначе kill-switch оставит qBittorrent без сети.${NC}"
        return 1
    fi
    if ! qb_installed; then
        echo -e "${RED}❌ qBittorrent не установлен (пункт 1).${NC}"
        return 1
    fi
    ensure_nft || return 1
    systemctl stop "$QB_SVC" 2>/dev/null
    ensure_user
    install_routing_helpers
    fix_systemd_dropin
    set_qb_interface "$CONF_NAME"
    systemctl start "$QB_SVC"
    echo -e "${GREEN}✅ qBittorrent работает от пользователя '${QB_USER}', весь его трафик идёт только через VPN ${VPN_LABEL:-$CONF_NAME} (kill-switch активен).${NC}"
}

setup_full() {
    echo -e "\n${YELLOW}=== Полная установка: VPN + kill-switch + qBittorrent ===${NC}"
    setup_vpn || return 1
    echo -e "\n${YELLOW}=== Установка qBittorrent ===${NC}"
    install_qbittorrent_core || return 1
    fix_qbit_binding || return 1
    echo -e "${YELLOW}Не забудьте открыть порт ${WEB_PORT}/tcp в Security List / NSG в консоли Oracle Cloud.${NC}"
    enable_autoupdate
    show_address
}

setup_qbit_only() {
    echo -e "\n${YELLOW}=== Установка только qBittorrent (без VPN) ===${NC}"
    echo -e "${YELLOW}⚠️ Без VPN весь P2P-трафик идёт с реального IP сервера Oracle.${NC}"
    echo "   Жалобы правообладателей на такой IP могут привести к блокировке аккаунта Oracle."
    echo "   VPN можно подключить позже: пункт 2 → 1 (добавить VPN-конфиг), затем пункт 2 → 2 (включить защиту)."
    yn "Продолжить установку без VPN?" || return

    install_qbittorrent_core || return 1

    # Без VPN входящий порт для пиров нужен: открываем его
    local jar lp
    if jar=$(api_login); then
        lp=$(curl -sk -b "$jar" "$(web_base)/api/v2/app/preferences" | grep -oP '"listen_port":\K[0-9]+')
        rm -f "$jar"
        if [[ -n "$lp" ]]; then
            ufw_allow_tracked "${lp}/tcp"
            ufw_allow_tracked "${lp}/udp"
        fi
    fi
    echo -e "${YELLOW}Не забудьте открыть порт ${WEB_PORT}/tcp (и порт для пиров) в Security List / NSG в консоли Oracle Cloud.${NC}"
    enable_autoupdate
    show_address
}

# ---------------------------------------------------------------- ВЕБ-ИНТЕРФЕЙС

# Адрес без порта, если его включил ssl.sh (служба web-names), иначе пусто
pretty_url() { grep -qxs "$1" /etc/web-names/names && echo "https://$1.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; }

# Когда включены адреса без портов, ssl.sh закрывает порт программы. На время входа по http:// он нужен: $1 = open или close, $2 = порт
wn_port() {
    local r wn=/etc/web-names/closed
    for r in "$2/tcp" "$2"; do
        grep -qxFs "ufw $r" "$wn" || continue
        if [[ "$1" == open ]]; then ufw allow "$r" >/dev/null 2>&1; else ufw --force delete allow "$r" >/dev/null 2>&1; fi
    done
    grep -qxFs "ipt $2" "$wn" && /usr/local/lib/web-names/web-names.sh ipt "$1" "$2"
    return 0
}
# nginx узнаёт, что программа перешла с https на http или обратно
wn_renew() { [[ -x /usr/local/lib/web-names/web-names.sh && -s /etc/web-names/names ]] && /usr/local/lib/web-names/web-names.sh renew >/dev/null 2>&1; return 0; }

# HTTPS настроен через ssl.sh, но сейчас открыт запасной вход по http:// (порт у них общий, поэтому работает что-то одно)
http_open() { [[ -s "${QB_CERT_DIR}/domain" && "$(web_scheme)" == http ]]; }

qb_set_https() {  # true или false. Конфиг меняется только при остановленной службе
    local was=0
    systemctl is-active --quiet "$QB_SVC" && was=1
    systemctl stop "$QB_SVC"
    set_pref 'WebUI\HTTPS\Enabled' "$1"
    (( was )) && systemctl start "$QB_SVC"
    return 0
}

# Пункт 3 → 10. ssl.sh включает HTTPS обратно сам при выпуске, продлении и синхронизации сертификата
toggle_http() {
    qb_need_installed || return
    local i to=false s=http
    detect_port
    if [[ ! -s "${QB_CERT_DIR}/domain" ]]; then
        echo "HTTPS выключен, поэтому веб-интерфейс и так открывается по http://. После включения HTTPS (пункт 3 → 7) http:// закроется сам."
        return
    fi
    systemctl is-active --quiet "$QB_SVC" || { echo -e "${RED}qBittorrent остановлен. Сначала запустите его: пункт 3 → 1.${NC}"; return; }
    http_open && { to=true; s=https; }
    echo "Перезапускаю qBittorrent, загрузки прервутся на несколько секунд..."
    qb_set_https "$to"
    for i in $(seq 1 40); do
        [[ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "${s}://127.0.0.1:${WEB_PORT}/" 2>/dev/null)" == 200 ]] && break
        sleep 1
    done
    if [[ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "${s}://127.0.0.1:${WEB_PORT}/" 2>/dev/null)" != 200 ]]; then
        if [[ "$to" == true ]]; then qb_set_https false; else qb_set_https true; fi
        wn_renew
        echo -e "${RED}❌ Веб-интерфейс не ответил, прежние настройки возвращены. Журнал: journalctl -u ${QB_SVC} -n 30${NC}"
        return 1
    fi
    if [[ "$to" == false ]]; then
        wn_port open "$WEB_PORT"; wn_renew
        echo -e "${GREEN}✅ Вход по http:// открыт:${NC} http://$(get_ip):${WEB_PORT}"
        if [[ -n "$(pretty_url qbit)" ]]; then echo "   Адрес $(pretty_url qbit) тоже работает."
        else echo "   Порт общий, поэтому адрес https:// с этим портом пока не открывается (в том числе в расширении для Chrome)."; fi
        echo "   Если страница не открывается, откройте порт ${WEB_PORT} (TCP) в Security List Oracle."
        echo -e "${YELLOW}   По http:// пароль передаётся без шифрования. Когда закончите, закройте вход этим же пунктом 3 → 10.${NC}"
    else
        wn_port close "$WEB_PORT"; wn_renew
        echo -e "${GREEN}✅ Вход по http:// закрыт, HTTPS включён.${NC}"
        show_address
    fi
}

show_address() {
    qb_installed || { echo -e "${RED}qBittorrent не установлен.${NC}"; return; }
    detect_port
    local ip user base scheme dom
    ip=$(get_ip)
    user=$(cut -d: -f1 "$CRED_FILE" 2>/dev/null)
    base=$(web_base); scheme="${base%%://*}"
    echo -e "\n${YELLOW}=== Веб-интерфейс qBittorrent ===${NC}"
    if [[ "$scheme" == "https" ]]; then
        dom=$(cat "${QB_CERT_DIR}/domain" 2>/dev/null)
        if [[ -n "$(pretty_url qbit)" ]]; then
            echo "Адрес:  $(pretty_url qbit)"
        else
            echo "Адрес:  https://${dom:-ВАШ_ДОМЕН}:${WEB_PORT}"
            echo "        (заходите по домену из сертификата; по IP https://${ip:-IP_СЕРВЕРА}:${WEB_PORT} тоже откроется, но браузер покажет предупреждение)"
        fi
    else
        echo "Адрес:  http://${ip:-IP_СЕРВЕРА}:${WEB_PORT}"
    fi
    echo "Логин:  ${user:-неизвестен}"
    echo "Пароль: хранится в ${CRED_FILE} (смотреть: sudo cat ${CRED_FILE})"
}

change_password() {
    qb_installed || { echo -e "${RED}qBittorrent не установлен.${NC}"; return 1; }
    local user pass in
    user=$(cut -d: -f1 "$CRED_FILE" 2>/dev/null)
    read -rp "Логин [${user:-admin}]: " in
    user="${in:-${user:-admin}}"
    while true; do
        read -rp "Новый пароль (минимум 8 символов): " pass
        (( ${#pass} >= 8 )) && break
        echo -e "${RED}Слишком короткий: ${#pass} симв., нужно минимум 8. Попробуйте ещё раз.${NC}"
    done

    # Служба останавливается: qBittorrent перезаписывает конфиг при выходе, поэтому правим файл без неё
    systemctl stop "$QB_SVC" 2>/dev/null
    write_webui_credentials "$user" "$pass" || { systemctl start "$QB_SVC"; echo -e "${RED}Не удалось изменить пароль.${NC}"; return 1; }
    save_credentials "$user" "$pass"
    systemctl start "$QB_SVC"

    if wait_for_web && jar=$(api_login); then
        rm -f "$jar"
        echo -e "${GREEN}✅ Логин и пароль изменены, вход проверен.${NC}"
    else
        echo -e "${YELLOW}⚠️ Пароль записан, но автопроверка входа не прошла: попробуйте войти в браузере.${NC}"
    fi
}

# ---------------------------------------------------------------- СОЗДАНИЕ ТОРРЕНТА

ensure_trackers_file() {
    if [[ ! -s "$TRACKERS_FILE" ]]; then
        cat > "$TRACKERS_FILE" <<'TREOF'
# Трекеры для новых торрентов (по одному в строке, строки с # игнорируются).
# Файл можно редактировать: /etc/qbittorrent-trackers.txt
udp://tracker.opentrackr.org:1337/announce
udp://open.stealth.si:80/announce
udp://tracker.torrent.eu.org:451/announce
udp://exodus.desync.com:6969/announce
udp://tracker.opentrackers.org:8080/announce
TREOF
    fi
}

create_torrent() {
    qb_installed || { echo -e "${RED}qBittorrent не установлен.${NC}"; return 1; }
    systemctl is-active --quiet "$QB_SVC" || { echo -e "${RED}Служба qBittorrent не запущена.${NC}"; return 1; }
    command -v mktorrent &>/dev/null || apt_install_tracked mktorrent || return 1

    echo -e "\n${YELLOW}=== Создание торрента и раздача ===${NC}"
    echo "Укажите файл или папку на сервере. Она будет ПЕРЕМЕЩЕНА в ${DL_DIR}."
    local src
    read -e -rp "Путь к файлу или папке: " src
    src="${src/#\~/$HOME}"
    src="${src%/}"
    if [[ -z "$src" || ! -e "$src" ]]; then
        echo -e "${RED}Путь не найден.${NC}"
        return 1
    fi

    local base dest n=1
    base=$(basename "$src")
    dest="${DL_DIR}/${base}"
    while [[ -e "$dest" ]]; do
        dest="${DL_DIR}/${base}_${n}"
        n=$((n + 1))
    done
    if [[ "$dest" != "${DL_DIR}/${base}" ]]; then
        echo -e "${YELLOW}Имя занято, использую ${dest}${NC}"
    fi

    ensure_trackers_file
    local trackers=() line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        trackers+=("-a" "$line")
    done < "$TRACKERS_FILE"
    if [[ ${#trackers[@]} -eq 0 ]]; then
        echo -e "${RED}В ${TRACKERS_FILE} нет ни одного трекера.${NC}"
        return 1
    fi

    local priv=""
    yn "Сделать торрент приватным (без DHT/PEX)?" && priv="-p"

    mv -- "$src" "$dest" || { echo -e "${RED}Не удалось переместить.${NC}"; return 1; }
    chown -R "$QB_USER:$QB_USER" "$dest"
    if [[ -d "$dest" ]]; then
        find "$dest" -type d -exec chmod 755 {} +
        find "$dest" -type f -exec chmod 644 {} +
    else
        chmod 644 "$dest"
    fi

    local tfile="${TORRENT_DIR}/$(basename "$dest").torrent"
    # shellcheck disable=SC2086
    if ! mktorrent "${trackers[@]}" $priv -o "$tfile" "$dest" >/dev/null; then
        echo -e "${RED}mktorrent завершился с ошибкой.${NC}"
        return 1
    fi
    chown "$QB_USER:$QB_USER" "$tfile"
    echo -e "${GREEN}✅ Торрент создан: ${tfile}${NC}"

    if [[ -n "$priv" ]]; then
        mkdir -p /root/torrents
        cp "$tfile" /root/torrents/
        echo "   Копия приватного торрента: /root/torrents/$(basename "$tfile")"
    fi

    local jar res
    if ! jar=$(api_login); then
        echo -e "${YELLOW}⚠️ Не удалось войти в qBittorrent (проверьте пункт 3 → 6). Добавьте файл ${tfile} в интерфейсе вручную, папка данных: ${DL_DIR}.${NC}"
        return 1
    fi
    local attempt
    for attempt in 1 2 3; do
        res=$(curl -sk -b "$jar" --max-time 60 \
            -F "torrents=@${tfile}" -F "savepath=${DL_DIR}" -F "skip_checking=true" -F "tags=nas-skip" \
            "$(web_base)/api/v2/torrents/add")
        [[ "$res" == "Ok." ]] && break
        sleep 3
    done
    rm -f "$jar"
    if [[ "$res" == "Ok." ]]; then
        echo -e "${GREEN}✅ Торрент добавлен в qBittorrent, раздача началась.${NC}"
        echo "   Файл .torrent для публикации: ${tfile} (скачать: scp)"
    else
        echo -e "${RED}qBittorrent не принял торрент (ответ: ${res:-пусто}).${NC}"
    fi
}

# ---------------------------------------------------------------- ПРОВЕРКИ

check_status() {
    echo -e "\n${YELLOW}=== Статус qBittorrent ===${NC}"
    if ! qb_installed; then
        echo -e "${RED}qBittorrent не установлен.${NC}"
        return
    fi
    detect_port
    echo "Служба:       $(systemctl is-active "$QB_SVC") (автозапуск: $(systemctl is-enabled "$QB_SVC" 2>/dev/null))"
    echo "Веб-порт:     ${WEB_PORT}  $(ss -ltn 2>/dev/null | grep -q ":${WEB_PORT} " && echo '(слушает)' || echo '(НЕ слушает)')"
    local qb_base
    qb_base=$(web_base)
    echo "Веб локально: $(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "${qb_base}/") (200 - ок), протокол: ${qb_base%%://*}"
    if [[ "$(web_scheme)" == "https" ]]; then
        echo "HTTPS:        включён (сертификат: ${QB_CERT_DIR})"
    else
        echo "HTTPS:        выключен (включается скриптом ssl.sh)"
    fi
    if [[ -f "$DROPIN" ]]; then
        echo "Привязка к VPN: да (${VPN_LABEL:-$CONF_NAME}, интерфейс ${CONF_NAME})"
    else
        echo -e "Привязка к VPN: ${YELLOW}нет${NC}"
    fi

    if vpn_configured; then
        echo -e "\n--- WireGuard ${CONF_NAME} ---"
        if wg show "$CONF_NAME" &>/dev/null; then
            wg show "$CONF_NAME" | head -n 12
            local main_ip vpn_ip
            main_ip=$(get_ip)
            vpn_ip=$(get_ip runuser -u "$QB_USER" --)
            echo -e "Прямой IP сервера:       ${GREEN}${main_ip:-не доступен}${NC}"
            echo -e "IP qBittorrent (VPN):    ${GREEN}${vpn_ip:-не доступен}${NC}"
        else
            echo -e "${RED}Интерфейс ${CONF_NAME} не активен.${NC}"
        fi
    fi
}

check_safety() {
    echo -e "\n${YELLOW}=== Комплексная проверка безопасности qBittorrent ===${NC}"

    if ! qb_installed; then
        echo -e "${RED}qBittorrent не установлен.${NC}"
        return
    fi
    if ! vpn_configured || [[ ! -f "$DROPIN" ]]; then
        echo -e "${YELLOW}qBittorrent не привязан к VPN: его трафик идёт с реального IP сервера.${NC}"
        echo "Подключить VPN: пункт 2 → 1, затем пункт 2 → 2."
        return
    fi

    detect_port
    local errors=0 uid
    uid=$(id -u "$QB_USER" 2>/dev/null)

    # 1. WireGuard и рукопожатие
    if wg show "$CONF_NAME" &>/dev/null; then
        echo -e "${GREEN}[OK] WireGuard интерфейс ${CONF_NAME} (${VPN_LABEL:-VPN}) активен.${NC}"
        local hs now
        hs=$(wg show "$CONF_NAME" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n 1)
        now=$(date +%s)
        if [[ -n "$hs" && "$hs" -gt 0 && $((now - hs)) -lt 300 ]]; then
            echo -e "${GREEN}[OK] Рукопожатие с VPN-сервером свежее.${NC}"
        else
            echo -e "${RED}[FAIL] Нет свежего рукопожатия с VPN-сервером.${NC}"
            errors=$((errors + 1))
        fi
    else
        echo -e "${RED}[FAIL] WireGuard интерфейс ${CONF_NAME} не активен!${NC}"
        errors=$((errors + 1))
    fi

    # 2. Служба работает от нужного пользователя
    if systemctl is-active --quiet "$QB_SVC"; then
        local pid owner
        pid=$(systemctl show -p MainPID --value "$QB_SVC")
        owner=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ')
        if [[ "$owner" == "$QB_USER" ]]; then
            echo -e "${GREEN}[OK] qBittorrent запущен от пользователя ${QB_USER}.${NC}"
        else
            echo -e "${RED}[FAIL] qBittorrent запущен от '${owner:-?}', а не от ${QB_USER}!${NC}"
            errors=$((errors + 1))
        fi
    else
        echo -e "${RED}[FAIL] Служба qBittorrent не запущена.${NC}"
        errors=$((errors + 1))
    fi

    # 3. Правила маршрутизации и kill-switch
    if [[ -n "$uid" ]] && ip -4 rule show | grep -q "uidrange ${uid}-${uid} lookup ${TABLE}"; then
        echo -e "${GREEN}[OK] Трафик пользователя ${QB_USER} направлен в таблицу ${TABLE} (VPN).${NC}"
    else
        echo -e "${RED}[FAIL] Нет правила маршрутизации пользователя ${QB_USER} через VPN!${NC}"
        errors=$((errors + 1))
    fi

    if [[ -n "$uid" ]] && ip -4 rule show | grep -q "uidrange ${uid}-${uid} prohibit"; then
        echo -e "${GREEN}[OK] Kill-switch активен (мимо VPN у qBittorrent нет сети).${NC}"
    else
        echo -e "${RED}[FAIL] Kill-switch не активен!${NC}"
        errors=$((errors + 1))
    fi

    # Второй замок: файрвол и запрет systemd-networkd удалять правила
    if nft list table inet qbittorrent_ks 2>/dev/null | grep -q "oifname \"${CONF_NAME}\" accept"; then
        echo -e "${GREEN}[OK] Второй замок (файрвол) активен: выход только через ${CONF_NAME}.${NC}"
    else
        echo -e "${RED}[FAIL] Второй замок (файрвол) не активен! (исправит автоматическое исправление или пункт 4 → 2)${NC}"
        errors=$((errors + 1))
    fi
    if [[ -f "$NETWORKD_CONF" ]]; then
        echo -e "${GREEN}[OK] Сетевой службе Ubuntu запрещено удалять правила защиты.${NC}"
    else
        echo -e "${RED}[FAIL] Сетевая служба Ubuntu может удалить правила защиты: нет файла ${NETWORKD_CONF}.${NC}"
        errors=$((errors + 1))
    fi

    if ip -4 rule show | grep -q "sport ${WEB_PORT} lookup main"; then
        echo -e "${GREEN}[OK] Ответы веб-интерфейса (порт ${WEB_PORT}) идут напрямую.${NC}"
    else
        echo -e "${RED}[FAIL] Нет правила для ответов веб-интерфейса (порт ${WEB_PORT})!${NC}"
        errors=$((errors + 1))
    fi

    if ip route show table "$TABLE" 2>/dev/null | grep -q "default dev ${CONF_NAME}"; then
        echo -e "${GREEN}[OK] Маршрут по умолчанию в таблице ${TABLE} идёт в ${CONF_NAME}.${NC}"
    else
        echo -e "${RED}[FAIL] В таблице ${TABLE} нет маршрута через ${CONF_NAME}!${NC}"
        errors=$((errors + 1))
    fi

    # 4. Разделение IP
    echo -e "\nПроверка внешних IP (до 30 секунд)..."
    local main_ip vpn_ip
    main_ip=$(get_ip)
    vpn_ip=$(get_ip runuser -u "$QB_USER" --)
    if [[ -n "$main_ip" && -n "$vpn_ip" && "$main_ip" != "$vpn_ip" ]]; then
        echo -e "${GREEN}[OK] Разделение IP работает корректно:${NC}"
        echo -e "     • Основной IP сервера (SSH): $main_ip"
        echo -e "     • IP qBittorrent (VPN):      $vpn_ip"
    else
        echo -e "${RED}[FAIL] Ошибка разделения IP! (сервер: ${main_ip:-нет}, qBittorrent: ${vpn_ip:-нет})${NC}"
        errors=$((errors + 1))
    fi

    # 5. Веб-интерфейс отвечает локально
    local code web
    web=$(web_base)
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "${web}/")
    if [[ "$code" == "200" ]]; then
        echo -e "${GREEN}[OK] Веб-интерфейс qBittorrent отвечает (${web%%://*}, порт ${WEB_PORT}).${NC}"
    else
        echo -e "${RED}[FAIL] Веб-интерфейс qBittorrent не отвечает (код: ${code:-нет ответа}).${NC}"
        errors=$((errors + 1))
    fi

    echo -e "\n--------------------------------------------------"
    if [[ $errors -eq 0 ]]; then
        echo -e "${GREEN}РЕЗУЛЬТАТ: Настройка БЕЗОПАСНА.${NC}"
        echo -e "--------------------------------------------------"
    else
        echo -e "${RED}РЕЗУЛЬТАТ: Обнаружено проблем: $errors.${NC}"
        echo -e "--------------------------------------------------"
        if yn "Запустить автоматическое исправление?"; then
            auto_fix
            check_safety
        fi
    fi
}

# ---------------------------------------------------------------- ИСПРАВЛЕНИЕ И ОТКАТ

auto_fix() {
    echo -e "\n${YELLOW}🛠️ [АВТО-ИСПРАВЛЕНИЕ] Пересборка правил маршрутизации и служб...${NC}"
    if ! vpn_configured; then
        echo -e "${RED}⚠️ VPN не настроен (нет конфига ${CONF}). Запустите пункт 2 → 1.${NC}"
        return
    fi
    check_kernel_support || return
    ensure_nft || return
    ensure_user
    install_routing_helpers
    reapply_vpn
    fix_qbit_binding
    echo -e "${GREEN}✅ Восстановление завершено!${NC}\n"
}

# Убирает привязку к VPN: kill-switch, правила, drop-in, скрипты.
# Общий туннель остаётся работать (им может пользоваться TorrServer), свой собственный выключается.
remove_routing_parts() {
    local p
    systemctl stop "$QB_SVC" 2>/dev/null
    clear_qb_interface   # без VPN привязка к интерфейсу туннеля оставила бы qBittorrent без сети
    if [[ -n "$VPN_NAME" ]]; then
        if wg_shared; then
            [[ -x "$VPN_SCRIPT" ]] && "$VPN_SCRIPT" down "$CONF_NAME" 2>/dev/null
            [[ -f "$CONF" ]] && sed -i '\#qbittorrent-vpn\.sh#d' "$CONF"
        else
            systemctl stop "$WG_SVC" 2>/dev/null
            systemctl disable "$WG_SVC" &>/dev/null
        fi
    fi
    systemctl disable --now qbittorrent-killswitch 2>/dev/null
    rm -f "$KS_UNIT" "$DROPIN" "$KS_SCRIPT" "$VPN_SCRIPT"
    apparmor_remove_vpn_script
    networkd_keep_rules_remove
    nft delete table inet qbittorrent_ks 2>/dev/null
    rmdir "$DROPIN_DIR" 2>/dev/null

    # Страховка: убираем только свои правила (91/101/111) и свою таблицу
    for p in "$PRIO_SPORT" "$PRIO_ROUTE" "$PRIO_KILL"; do
        while ip -4 rule del priority "$p" 2>/dev/null; do :; done
        while ip -6 rule del priority "$p" 2>/dev/null; do :; done
    done
    ip route flush table "$TABLE" 2>/dev/null

    systemctl daemon-reload
    systemctl reset-failed qbittorrent-killswitch 2>/dev/null
}

restore_conf_backup() {
    wg_shared && return 0
    local last_bak
    last_bak=$(ls -1t "${CONF}".bak.* 2>/dev/null | head -n 1)
    if [[ -n "$last_bak" ]]; then
        cp -a "$last_bak" "$CONF" && echo -e "${GREEN}Конфиг WireGuard восстановлен из $last_bak${NC}"
    else
        echo -e "${YELLOW}Бэкап конфига не найден, конфиг WireGuard не тронут.${NC}"
    fi
}

revert_routing() {
    echo -e "\n${YELLOW}↩️ Откат: qBittorrent снова ходит через обычный интерфейс (без VPN)${NC}"
    if ! yn "Точно откатить? Трафик qBittorrent пойдёт с IP сервера Oracle."; then
        return
    fi
    remove_routing_parts
    restore_conf_backup
    systemctl start "$QB_SVC" 2>/dev/null
    echo -e "${GREEN}✅ Откат выполнен.${NC}"
}

# ---------------------------------------------------------------- УДАЛЕНИЕ
# Удаляется только то, что создал этот скрипт (учёт ведётся в ${STATE_FILE}):
# чужие пакеты, чужие правила UFW, чужие учётные записи и общий WireGuard-конфиг не трогаются.

routing_present() { [[ -e "$KS_UNIT" || -e "$DROPIN" || -e "$KS_SCRIPT" || -e "$VPN_SCRIPT" ]]; }
user_present()    { [[ -n "$USER_CREATED" ]] && id -u "$QB_USER" &>/dev/null; }
home_present()    { [[ -d "$QB_HOME" ]]; }
vpn_present()     { [[ -n "$VPN_NAME" ]] && { [[ -f "$CONF" ]] || compgen -G "${CONF}.bak.*" >/dev/null; }; }

ufw_rules_present() {
    local r out=""
    command -v ufw &>/dev/null || { echo ""; return; }
    for r in $UFW_RULES; do
        ufw show added 2>/dev/null | grep -qxF "ufw allow ${r}" && out="${out:+$out }$r"
    done
    echo "$out"
}

pkgs_present() {
    local pkg out=""
    for pkg in $PKGS_ADDED; do pkg_installed "$pkg" && out="${out:+$out }$pkg"; done
    echo "$out"
}

# Конфиг WireGuard: общий не трогаем (только наши строки, они уже убраны), свой удаляем
remove_vpn_parts() {
    local other=0 marker=0
    grep -q 'torrserver-vpn\.sh' "$CONF" 2>/dev/null && other=1
    grep -q 'vpn-scripts-managed' "$CONF" 2>/dev/null && marker=1

    if (( other )); then
        # Конфигом пользуется TorrServer: оставляем. Если создали его мы, ставим метку,
        # чтобы TorrServer смог удалить конфиг, когда будет удаляться последним.
        [[ "$VPN_SHARED" != "1" && $marker -eq 0 && -f "$CONF" ]] && sed -i '1i # vpn-scripts-managed' "$CONF"
        echo -e "${YELLOW}Туннель ${CONF_NAME} используется TorrServer: конфиг и туннель оставляю, убираю только свои строки.${NC}"
    elif [[ "$VPN_SHARED" == "1" && $marker -eq 0 ]]; then
        # Конфиг не наш (ваш собственный): трогать его и туннель нельзя
        echo -e "${YELLOW}Конфиг ${CONF_NAME} создан не скриптом: оставляю его и туннель как есть, убираю только свои строки.${NC}"
    else
        systemctl stop "$WG_SVC" 2>/dev/null
        systemctl disable "$WG_SVC" &>/dev/null
        if ip -d link show "$CONF_NAME" 2>/dev/null | grep -q wireguard; then
            ip link del "$CONF_NAME" 2>/dev/null
        fi
        rm -f "$CONF" "${CONF}".bak.*
        systemctl reset-failed "$WG_SVC" 2>/dev/null
    fi
    rm -f "${CONF}".qb-bak.* 2>/dev/null
    VPN_LABEL=""; VPN_NAME=""; VPN_SHARED=""
    apply_vpn_vars
}

remove_qbit_service() {
    systemctl stop "$QB_SVC" 2>/dev/null
    systemctl disable "$QB_SVC" &>/dev/null
    rm -f "$QB_UNIT"
    rm -rf "$DROPIN_DIR"
    systemctl daemon-reload
    systemctl reset-failed "$QB_SVC" 2>/dev/null
    rm -f "$CRED_FILE"
    rm -rf "$QB_CERT_DIR"   # копия сертификата для HTTPS (её создаёт ssl.sh)
    remove_autoupdate
}

remove_user_and_home() {
    pkill -u "$QB_USER" 2>/dev/null
    userdel -r "$QB_USER" 2>/dev/null
    getent group "$QB_USER" >/dev/null 2>&1 && groupdel "$QB_USER" 2>/dev/null
    # Если пользователя создали не мы, домашнюю папку не трогаем
    USER_CREATED=""
}

uninstall_menu() {
    echo -e "\n${YELLOW}🗑️ [УДАЛЕНИЕ] Что удалить?${NC}"

    local has_r=0 has_v=0 has_s=0 has_h=0 has_u=0 has_au=0 has_nas=0 ufw_now pkgs_now
    routing_present && has_r=1
    vpn_present     && has_v=1
    qb_installed    && has_s=1
    user_present    && has_u=1
    autoupdate_present && has_au=1
    nas_present && has_nas=1
    # Домашняя папка имеет смысл как отдельный пункт, только если пользователя создали мы
    (( has_u )) && home_present && has_h=1
    ufw_now=$(ufw_rules_present)
    pkgs_now=$(pkgs_present)
    if [[ -n "$pkgs_now" && -f "$TS_STATE" ]]; then
        # TorrServer (torrserver.sh) использует те же системные пакеты: их не трогаем
        local kept="" removable="" pk
        for pk in $pkgs_now; do
            case " wireguard wireguard-tools curl ufw jq iproute2 python3 cron nftables " in
                *" $pk "*) kept="${kept:+$kept }$pk" ;;
                *) removable="${removable:+$removable }$pk" ;;
            esac
        done
        if [[ -n "$kept" ]]; then
            echo -e "${YELLOW}На сервере установлен TorrServer (torrserver.sh): общие пакеты (${kept}) не удаляю, чтобы не сломать его.${NC}"
        fi
        pkgs_now="$removable"
    fi

    if (( has_r + has_v + has_s + has_u + has_au + has_nas == 0 )) && [[ -z "$ufw_now" && -z "$pkgs_now" ]]; then
        echo -e "${GREEN}Скрипт ничего не нашёл: удалять нечего.${NC}"
        rm -f "$STATE_FILE"
        return
    fi

    echo "Найдено то, что создал скрипт:"
    (( has_r )) && echo "  • привязка qBittorrent к VPN (kill-switch, правила маршрутизации, drop-in)"
    (( has_v )) && { wg_shared \
        && echo "  • подключение к общему WireGuard-конфигу ${CONF_NAME} (сам конфиг останется)" \
        || echo "  • WireGuard: ${VPN_LABEL:-$VPN_NAME} (${CONF} и резервные копии)"; }
    (( has_s )) && echo "  • служба qBittorrent (пакет остаётся до удаления пакетов)"
    (( has_u )) && echo "  • пользователь ${QB_USER} и его папка ${QB_HOME} (скачанные файлы, .torrent, настройки)"
    (( has_au )) && echo "  • автообновление qBittorrent (задача cron, файл ${UPD_SCRIPT}, журнал)"
    (( has_nas )) && echo "  • отправка на NAS (таймер, файл ${NAS_SCRIPT}, настройки с паролем роутера, журнал)"
    [[ -n "$ufw_now" ]] && echo "  • правила UFW: ${ufw_now}"
    [[ -n "$pkgs_now" ]] && echo "  • пакеты, поставленные скриптом: ${pkgs_now}"
    echo
    echo "1. Всё: вернуть систему к состоянию до установки"
    echo "2. Только VPN (привязка и подключение); qBittorrent останется и будет работать напрямую"
    echo "3. Только qBittorrent (служба, пользователь, данные, правила UFW, пакеты); VPN будет отвязан"
    echo "4. Выбрать по компонентам"
    echo "0. Отмена"
    local sc
    read -rp "Выберите [0-4]: " sc

    local d_r=0 d_v=0 d_s=0 d_u=0 d_f=0 d_p=0 d_au=0 d_nas=0
    case "$sc" in
        1) d_r=$has_r; d_v=$has_v; d_s=$has_s; d_u=$has_u; d_au=$has_au; d_nas=$has_nas; [[ -n "$ufw_now" ]] && d_f=1; [[ -n "$pkgs_now" ]] && d_p=1 ;;
        2) d_r=$has_r; d_v=$has_v ;;
        3) d_r=$has_r; d_s=$has_s; d_u=$has_u; d_au=$has_au; d_nas=$has_nas; [[ -n "$ufw_now" ]] && d_f=1
           [[ " $pkgs_now " == *" qbittorrent-nox "* || " $pkgs_now " == *" mktorrent "* ]] && d_p=1 ;;
        4)
            (( has_r )) && yn "Убрать привязку к VPN (kill-switch, правила)?" && d_r=1
            (( has_v )) && yn "Убрать VPN (WireGuard-конфиг или подключение к общему)?" && d_v=1
            (( has_s )) && yn "Удалить службу qBittorrent?" && d_s=1
            (( has_u )) && yn "Удалить пользователя ${QB_USER} и ВСЕ его файлы (${QB_HOME}), включая скачанное?" && d_u=1
            (( has_au )) && yn "Убрать автообновление qBittorrent (задача cron, файл, журнал)?" && d_au=1
            (( has_nas )) && yn "Убрать отправку на NAS (таймер, файл, настройки с паролем, журнал)?" && d_nas=1
            [[ -n "$ufw_now" ]] && yn "Удалить правила UFW (${ufw_now})?" && d_f=1
            [[ -n "$pkgs_now" ]] && yn "Удалить пакеты (${pkgs_now})?" && d_p=1
            ;;
        *) echo "Отменено."; return ;;
    esac

    # Зависимости: чтобы ничего не осталось "висеть" в сломанном состоянии
    local extra=()
    if (( d_v && has_r && !d_r )); then d_r=1; extra+=("привязка к VPN (нужна для отключения VPN)"); fi
    if (( d_s && has_r && !d_r )); then d_r=1; extra+=("привязка к VPN (встроена в службу)"); fi
    if (( d_u && has_s && !d_s )); then d_s=1; extra+=("служба qBittorrent (работает от ${QB_USER})"); fi
    if (( d_u && has_r && !d_r )); then d_r=1; extra+=("привязка к VPN (правила завязаны на пользователя ${QB_USER})"); fi
    if (( d_p )) && [[ " $pkgs_now " == *" qbittorrent-nox "* ]] && (( has_s && !d_s )); then
        d_s=1; extra+=("служба qBittorrent (пакет qbittorrent-nox будет удалён)")
        (( has_r && !d_r )) && { d_r=1; extra+=("привязка к VPN"); }
    fi
    if (( d_p )) && [[ " $pkgs_now " == *" wireguard "* || " $pkgs_now " == *" wireguard-tools "* ]]; then
        if (( has_v && !d_v )); then d_v=1; extra+=("VPN (пакеты wireguard будут удалены)"); fi
        if (( has_r && !d_r )); then d_r=1; extra+=("привязка к VPN (пакеты wireguard будут удалены)"); fi
    fi

    if (( d_s && has_nas && !d_nas )); then d_nas=1; extra+=("отправка на NAS (она работает через qBittorrent)"); fi
    if (( d_s && has_au && !d_au )); then d_au=1; extra+=("автообновление (оно относится к qBittorrent)"); fi
    if (( d_p && has_au && !d_au )) && [[ " $pkgs_now " == *" qbittorrent-nox "* || " $pkgs_now " == *" curl "* || " $pkgs_now " == *" cron "* ]]; then
        d_au=1; extra+=("автообновление qBittorrent (ему нужны удаляемые пакеты)")
    fi

    if (( d_r + d_v + d_s + d_u + d_f + d_p + d_au + d_nas == 0 )); then echo "Ничего не выбрано."; return; fi

    echo -e "\n${YELLOW}Будет выполнено:${NC}"
    (( d_r )) && echo "  ✗ привязка к VPN: kill-switch, правила, drop-in, скрипты"
    (( d_v )) && { wg_shared && echo "  ✗ подключение к общему туннелю (сам конфиг и туннель остаются)" || echo "  ✗ WireGuard: остановка туннеля, удаление ${CONF}"; }
    (( d_r && !d_v && has_v )) && ! wg_shared && echo "  ↩ конфиг WireGuard вернётся к исходному виду, туннель будет выключен"
    (( d_s )) && echo "  ✗ служба qBittorrent"
    (( d_au )) && echo "  ✗ автообновление qBittorrent: задача cron, файл, журнал"
    (( d_nas )) && echo "  ✗ отправка на NAS: таймер, файл, настройки, журнал (файлы на роутере остаются)"
    (( d_u )) && echo "  ✗ пользователь ${QB_USER} и папка ${QB_HOME} (скачанное, .torrent, настройки)"
    (( d_f )) && echo "  ✗ правила UFW: ${ufw_now}"
    (( d_p )) && echo "  ✗ пакеты: ${pkgs_now}"
    if (( d_r && !d_s && has_s )); then
        echo -e "  ${YELLOW}⚠ qBittorrent продолжит работать, но с обычного IP сервера Oracle (без VPN)${NC}"
    fi
    if (( ${#extra[@]} )); then
        echo -e "${YELLOW}Дополнительно из-за зависимостей:${NC}"
        printf '  + %s\n' "${extra[@]}"
    fi
    if (( d_u )) && [[ -d "$DL_DIR" ]]; then
        echo -e "\n${YELLOW}В ${DL_DIR} лежат скачанные и раздаваемые файлы ($(du -sh "$DL_DIR" 2>/dev/null | cut -f1)). Они будут удалены.${NC}"
    fi
    echo
    yn "Подтвердите удаление" || { echo "Отменено."; return; }

    local was_shared=0
    wg_shared && was_shared=1

    # Порядок важен: привязка, VPN, служба, UFW, пользователь, пакеты
    if (( d_r )); then echo "→ убираю привязку к VPN..."; remove_routing_parts; fi
    if (( d_v )); then
        echo "→ убираю VPN..."; remove_vpn_parts
    elif (( d_r && has_v )); then
        restore_conf_backup
    fi
    (( d_au )) && { echo "→ убираю автообновление qBittorrent..."; remove_autoupdate; }
    (( d_nas )) && { echo "→ убираю отправку на NAS..."; remove_nas; }
    if (( d_s )); then
        echo "→ удаляю службу qBittorrent..."; remove_qbit_service
    elif (( d_r && has_s )); then
        echo "→ запускаю qBittorrent без VPN..."; systemctl start "$QB_SVC" 2>/dev/null
    fi
    if (( d_f )); then
        echo "→ удаляю правила UFW..."
        local r
        for r in $ufw_now; do
            ufw --force delete allow "$r" >/dev/null 2>&1
        done
    fi
    if (( d_u )); then echo "→ удаляю пользователя ${QB_USER} и его папку..."; remove_user_and_home; fi
    if (( d_p )); then
        echo "→ удаляю пакеты..."
        # shellcheck disable=SC2086
        apt-get purge -y $pkgs_now
        echo -e "${YELLOW}autoremove может затронуть и пакеты, не связанные со скриптом. Список:${NC}"
        apt-get -s autoremove --purge 2>/dev/null | grep '^Remove' | sed 's/^Remove /  - /' | head -n 30
        yn "Выполнить autoremove?" && apt-get autoremove --purge -y
    fi

    # Приводим учёт в порядок
    PKGS_ADDED=$(pkgs_present)
    pkg_installed ufw || UFW_RULES=""
    UFW_RULES=$(ufw_rules_present)
    id -u "$QB_USER" &>/dev/null || USER_CREATED=""

    if [[ -z "$VPN_NAME" ]] && ! qb_installed && ! routing_present && ! autoupdate_present && ! nas_present \
        && [[ -z "$PKGS_ADDED" && -z "$UFW_RULES" && -z "$USER_CREATED" ]]; then
        rm -f "$STATE_FILE"
        echo -e "\n${GREEN}✅ Всё удалено. Система возвращена к состоянию до установки.${NC}"
    else
        save_state
        echo -e "\n${GREEN}✅ Выбранное удалено. Оставшееся можно удалить повторно через этот же пункт.${NC}"
    fi

    echo -e "${YELLOW}Не забудьте вручную:${NC}"
    (( d_f || d_s )) && echo "  • закрыть порт ${WEB_PORT} в Oracle Cloud (Security List / NSG), если открывали"
    (( d_v && !was_shared )) && echo "  • отозвать (удалить) ключ/устройство в кабинете VPN-провайдера"
    [[ -d /root/torrents ]] && echo "  • копии приватных торрентов в /root/torrents скрипт не удаляет"
}

# ---------------------------------------------------------------- АВТООБНОВЛЕНИЕ QBITTORRENT
# qBittorrent ставится пакетом qbittorrent-nox из репозитория Ubuntu и сам не обновляется. Скрипт создаёт на сервере файл
# ${UPD_SCRIPT} и задачу в cron (ежедневно ночью). Файл смотрит, появилась ли в репозитории Ubuntu новая версия пакета,
# и если да, ставит её через apt и перезапускает службу. Если после этого веб-интерфейс не ответил, пробует вернуть
# прежнюю версию. Привязка к VPN (drop-in) и настройки qBittorrent не затрагиваются.
# Версия берётся только из репозитория Ubuntu: новее, чем там, она не станет.

# Создаёт файл автообновления по пути $1 (из интернета он не скачивается)
write_qb_updater() {
    local target="$1"
    mkdir -p "$(dirname "$UPD_LAST")"
    cat > "$target" <<'UPDEOF'
#!/bin/bash
# Автообновление qBittorrent. Создан скриптом qbittorrent.sh, запускается cron раз в сутки ночью.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
SVC="__SVC__"
LOG="__LOG__"
LAST="__LAST__"
CONF="__CONF__"
PKG="qbittorrent-nox"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
trim_log() { [ -f "$LOG" ] && tail -n 200 "$LOG" > "$LOG.tmp" && cat "$LOG.tmp" > "$LOG"; rm -f "$LOG.tmp"; }

exec 9>/var/lock/qbittorrent-update.lock
flock -n 9 || { log "Уже идёт другое обновление, выхожу."; exit 0; }
trap trim_log EXIT

APT=(apt-get -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold -y)

CUR=$(dpkg-query -W -f='${Version}' "$PKG" 2>/dev/null)
if [ -z "$CUR" ]; then
    log "Пакет ${PKG} не установлен, пропускаю."
    exit 0
fi

if ! "${APT[@]}" -qq update >/dev/null 2>&1; then
    log "Не удалось обновить список пакетов (apt update). Попробую в следующий раз."
    exit 0
fi
CAND=$(apt-cache policy "$PKG" 2>/dev/null | awk '/Candidate:/ {print $2}')
LASTV=$(cat "$LAST" 2>/dev/null)
if [ -z "$CAND" ] || [ "$CAND" = "(none)" ] || [ "$CAND" = "$CUR" ]; then
    log "Обновление не нужно: установлена ${CUR}."
    exit 0
fi
if [ "$CAND" = "$LASTV" ]; then
    log "Версию ${CAND} уже пробовали (обновление не удалось), повторять не буду. Дождусь следующей."
    exit 0
fi

WAS_ACTIVE=0
systemctl is-active --quiet "$SVC" && WAS_ACTIVE=1

web_ok() {
    local port code s
    port=$(grep -oP '^WebUI\\Port=\K[0-9]+' "$CONF" 2>/dev/null | head -n 1)
    port=${port:-8080}
    for s in https http; do
        code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "${s}://127.0.0.1:${port}/" 2>/dev/null)
        [ "$code" = "200" ] && return 0
    done
    return 1
}

log "В репозитории Ubuntu вышла версия ${CAND} (сейчас: ${CUR}). Обновляю ${PKG}..."
if ! "${APT[@]}" install --only-upgrade "$PKG" >>"$LOG" 2>&1; then
    log "❌ apt не смог обновить пакет. Смотрите журнал выше. Попробую в следующий раз."
    exit 1
fi
NEW=$(dpkg-query -W -f='${Version}' "$PKG" 2>/dev/null)
if [ "$NEW" = "$CUR" ]; then
    log "Версия не изменилась (${CUR}), пропускаю."
    exit 0
fi

# Служба перезапускается, только если работала до обновления (остановленную не запускаем)
if [ "$WAS_ACTIVE" = "1" ]; then
    systemctl restart "$SVC"
    sleep 15
    if systemctl is-active --quiet "$SVC" && web_ok; then
        echo "$CAND" > "$LAST"
        log "✅ Обновлено до ${NEW}, qBittorrent работает."
        exit 0
    fi
    log "❌ После обновления qBittorrent не ответил. Пробую вернуть версию ${CUR}..."
    systemctl stop "$SVC"
    if "${APT[@]}" install --allow-downgrades "${PKG}=${CUR}" >>"$LOG" 2>&1; then
        systemctl start "$SVC"
        echo "$CAND" > "$LAST"
        log "Прежняя версия ${CUR} возвращена. Версию ${CAND} повторять не буду, дождусь следующей."
    else
        systemctl start "$SVC"
        echo "$CAND" > "$LAST"
        log "⚠️ Вернуть ${CUR} не удалось (в репозитории её уже может не быть). Смотрите: journalctl -u ${SVC} -n 30"
    fi
    exit 1
fi
echo "$CAND" > "$LAST"
log "✅ Обновлено до ${NEW}. Служба была остановлена, я её не запускал."
UPDEOF
    sed -i "s|__SVC__|${QB_SVC}|; s|__LOG__|${UPD_LOG}|; s|__LAST__|${UPD_LAST}|; s|__CONF__|${QB_CONF}|" "$target"
    chmod 755 "$target"
}

# Автообновление включено: есть файл или задача cron
autoupdate_present() {
    [[ -f "$UPD_SCRIPT" ]] && return 0
    command -v crontab &>/dev/null && crontab -l 2>/dev/null | grep -qF "$UPD_MARK"
}

enable_autoupdate() {
    qb_need_installed || return 1
    command -v curl &>/dev/null || apt_install_tracked curl || return 1
    command -v crontab &>/dev/null || apt_install_tracked cron || return 1
    if ! write_qb_updater "$UPD_SCRIPT"; then
        echo -e "${RED}❌ Не удалось создать ${UPD_SCRIPT}.${NC}"
        return 1
    fi
    if ! ( crontab -l 2>/dev/null | grep -vF "$UPD_MARK"; echo "${UPD_CRON} ${UPD_SCRIPT} >/dev/null 2>&1 ${UPD_MARK}" ) | crontab -; then
        echo -e "${RED}❌ Не удалось добавить задачу в cron.${NC}"
        return 1
    fi
    systemctl enable --now cron &>/dev/null
    echo -e "${GREEN}✅ Автообновление включено: каждую ночь в 2:40 (по времени сервера) скрипт проверяет, вышла ли новая версия qBittorrent в репозитории Ubuntu.${NC}"
    echo "   Журнал: ${UPD_LOG}. Проверить прямо сейчас: пункт 3 → 8."
}

# Убирает задачу cron, файл автообновления, журнал и служебные файлы (повторный вызов безопасен)
remove_autoupdate() {
    if command -v crontab &>/dev/null && crontab -l 2>/dev/null | grep -qF "$UPD_MARK"; then
        crontab -l 2>/dev/null | grep -vF "$UPD_MARK" | crontab -
    fi
    rm -f "$UPD_SCRIPT" "$UPD_LOG" "$UPD_LAST" /var/lock/qbittorrent-update.lock
}

disable_autoupdate() {
    remove_autoupdate
    echo -e "${GREEN}✅ Автообновление выключено. Обновить вручную: пункт 3 → 8. Включить снова: пункт 3 → 9.${NC}"
}

# Обновление прямо сейчас (файл создаётся временно, автообновление при этом не включается)
run_update_now() {
    qb_need_installed || return
    command -v curl &>/dev/null || apt_install_tracked curl || return 1
    echo -e "\n${YELLOW}=== Обновление qBittorrent ===${NC}"
    echo "Проверяю, есть ли в репозитории Ubuntu новая версия. Если есть, qBittorrent на минуту перезапустится."
    local tmp
    tmp=$(mktemp /tmp/qb-update.XXXXXX) || { echo -e "${RED}Не удалось создать временный файл.${NC}"; return 1; }
    write_qb_updater "$tmp"
    bash "$tmp"
    rm -f "$tmp"
    # Если автообновление не включали, журнал и служебные файлы не оставляем
    autoupdate_present || rm -f "$UPD_LOG" /var/lock/qbittorrent-update.lock
}

# ---------------------------------------------------------------- ПЕРЕХОД В ssl.sh

# Скачивает ssl.sh (выпуск и установка сертификата) и запускает его. После выхода из него вы вернётесь в это меню.
run_ssl_script() {
    echo -e "\n${YELLOW}=== Сертификат для HTTPS: переход в ssl.sh ===${NC}"
    command -v curl &>/dev/null || apt_install_tracked curl || return 1
    local tmp
    tmp=$(mktemp /tmp/ssl.XXXXXX.sh) || { echo -e "${RED}Не удалось создать временный файл.${NC}"; return 1; }
    echo "Скачиваю ssl.sh: ${SSL_SCRIPT_URL}"
    if ! curl -fsSL --max-time 30 "$SSL_SCRIPT_URL" -o "$tmp" 2>/dev/null || [[ ! -s "$tmp" ]] || ! head -n 1 "$tmp" | grep -q '^#!.*bash'; then
        echo -e "${RED}❌ Не удалось скачать ssl.sh (нет интернета, неверная ссылка или файл не скрипт).${NC}"
        rm -f "$tmp"
        return 1
    fi
    echo -e "${GREEN}✅ Скачан. Запускаю (выход из ssl.sh: пункт 0, потом вы вернётесь сюда).${NC}\n"
    bash "$tmp"
    rm -f "$tmp"
    echo -e "\n${GREEN}Вы вернулись в меню qBittorrent.${NC} Адрес веб-интерфейса и протокол: пункт 3 → 5; статус: пункт 3 → 3."
}

# ---------------------------------------------------------------- ОТПРАВКА НА NAS (FRITZ!Box, FTPS)
# Завершённые торренты (кроме категории «без NAS») сами переезжают с сервера на флешку в роутере FRITZ!Box (NAS) по FTPS.
# Скрипт создаёт на сервере файл ${NAS_SCRIPT} (python3) и запускает его, как только торрент скачан. Файл спрашивает у qBittorrent
# (через локальный веб-API) список готовых торрентов, загружает файлы на роутер (шифруются и вход, и передача),
# проверяет размер и только потом удаляет торрент и файлы с сервера (если так настроено).
# Сам qBittorrent к роутеру и домашней сети не подключается, VPN и kill-switch не затрагиваются.
# Файл работает от root и делает только исходящее соединение FTPS на адрес роутера (MyFRITZ).
# Когда запускается: qBittorrent после загрузки торрента выполняет touch ${NAS_DONEQ}/%K («Run external program on torrent
# finished»), systemd (qbittorrent-nas-done.path) сразу запускает отправку. Таймер раз в 10 минут нужен для повторов
# (роутер был недоступен, оборвалась связь). Если сигнал настроить не удалось, таймер работает раз в 2 минуты.
# Что отправляется: все торренты, добавленные после настройки, кроме категории «без NAS» (её создаёт скрипт) и своих
# торрентов из пункта 3 → 4 (метка nas-skip). Торренты, которые были до настройки, не трогаются.

# Создаёт файл отправщика по пути $1 (из интернета он не скачивается)
write_nas_sender() {
    local target="$1"
    cat > "$target" <<'NASEOF'
#!/usr/bin/env python3
# Отправка завершённых торрентов qBittorrent на FRITZ!Box (NAS) по FTPS.
# Создан скриптом qbittorrent.sh. Запускается таймером systemd (qbittorrent-nas.timer) от root.
#
# Как работает:
#   1. Берёт у qBittorrent (через локальный веб-API) завершённые торренты, кроме категории «без NAS».
#   2. Подключается к роутеру по FTPS (шифруется и вход, и передача файлов). Сертификат проверяется
#      либо обычным способом, либо по запомненному отпечатку (pin). Без шифрования скрипт НЕ работает.
#   3. Загружает файлы во временное имя *.part, сверяет размер и только потом переименовывает.
#   4. Когда все файлы торрента на месте: ставит метку nas-sent и (если включено) удаляет торрент с файлами с сервера.
# Сам qBittorrent ни к роутеру, ни к домашней сети не подключается: все сетевые действия делает этот файл.
#
# Не отправляются: категория «без NAS», метка nas-skip (свои торренты из пункта 3 → 4) и всё, что добавлено до настройки.
#
# Параметры: (без параметров) | --force | --bot | --tg-test | --test | --fingerprint | --ls [папка] | --dirs [папка] | --queue | --setup-qb [--replace-finish] | --unsetup-qb

import sys, os, html, json, datetime, ssl, ftplib, time, fcntl, hashlib, socket, re, subprocess
import urllib.request, urllib.parse, urllib.error, http.cookiejar

CONF = "__CONF__"
CRED = "__CRED__"
QBCONF = "__QBCONF__"
LOG = "__LOG__"
LOCK = "__LOCK__"
STATE = "__STATE__"
QUEUE = "__QUEUE__"
AUTORUN = "/usr/bin/touch " + QUEUE + "/%K"   # команда прежней версии «при добавлении торрента»: только чтобы её убрать
DONEQ = "__DONEQ__"
BOT = "__BOT__"            # что выбрано кнопками бота: off, quiet; и служебное: id, offset, menu
TIMER = "__TIMER__"
FINISH = "/usr/bin/touch " + DONEQ + "/%K"    # что qBittorrent запускает, когда торрент скачан

TAG = "nas-sent"
MARK = "NAS: "             # начало временной метки хода отправки: «NAS: 45% · 6.6 МБ/с», «NAS: роутер недоступен». Без запятых: qBittorrent делит по ним метки
TAG_AUTO = "nas-auto"     # метка прежней версии: только чтобы её убрать
SKIP_CAT = "__SKIPCAT__"  # категория «не отправлять»
TAG_SKIP = "nas-skip"     # не трогать (свои торренты из пункта 3 → 4)
DONE_STATES = {"uploading", "stalledUP", "pausedUP", "stoppedUP", "queuedUP", "forcedUP"}
CONNECT_BACKOFF = 600   # после неудачного подключения к роутеру следующая попытка через 10 минут
LOGIN_BACKOFF = 3600    # после отказа во входе в qBittorrent ждём час (qBittorrent банит адрес после 5 неверных входов)


class CertError(Exception):
    pass


def log(msg):
    line = "[%s] %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg)
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def trim_log():
    try:
        with open(LOG, encoding="utf-8") as f:
            lines = f.readlines()
        if len(lines) > 200:
            with open(LOG, "w", encoding="utf-8") as f:
                f.writelines(lines[-200:])
    except OSError:
        pass


def load_conf():
    try:
        with open(CONF, encoding="utf-8") as f:
            c = json.load(f)
    except (OSError, ValueError):
        return None
    c.setdefault("port", 21)
    c.setdefault("dir", "/")
    c.setdefault("delete", True)
    c.setdefault("pin", "")
    c.setdefault("since", 0)
    c.setdefault("tg_token", "")
    c.setdefault("tg_chat", "")
    return c


# ---------------------------------------------------------------- Telegram

DOWN_ALERT_AFTER = 3600   # о недоступном роутере пишем, только если он недоступен дольше часа


def human_time(sec):
    sec = int(round(sec))
    if sec < 60:
        return "%d с" % max(sec, 1)
    if sec < 3600:
        return "%d мин %d с" % (sec // 60, sec % 60)
    return "%d ч %d мин" % (sec // 3600, sec % 3600 // 60)


def human_size(n):
    for unit, k in (("ГБ", 1 << 30), ("МБ", 1 << 20), ("КБ", 1 << 10)):
        if n >= k:
            return ("%.1f %s" % (n / k, unit)).replace(".", ",")
    return "%d Б" % n


def bot_load():
    """Настройки из меню бота. Читаются заново перед каждым сообщением: кнопка действует и посреди долгой отправки."""
    try:
        with open(BOT, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def bot_save(b):
    os.makedirs(os.path.dirname(BOT), exist_ok=True)
    with open(BOT + ".tmp", "w", encoding="utf-8") as f:
        json.dump(b, f)
    os.replace(BOT + ".tmp", BOT)


def night_now():
    """23:00-08:00 по Берлину, как в боте Lampa."""
    try:
        from zoneinfo import ZoneInfo
        h = datetime.datetime.now(ZoneInfo("Europe/Berlin")).hour
    except Exception:
        h = time.localtime().tm_hour
    return h >= 23 or h < 8


def tg_api(token, method, params, timeout=15):
    data = urllib.parse.urlencode(params).encode()
    with urllib.request.urlopen("https://api.telegram.org/bot%s/%s" % (token, method), data=data, timeout=timeout) as r:
        return json.loads(r.read().decode())


def tg_send(c, text, as_html=False, answer=False, keyboard=None):
    """True - отправлено; False - Telegram не настроен, уведомления выключены в боте или ошибка (пишется в журнал).
    answer=True - ответ на действие пользователя: отправляется, даже если уведомления выключены."""
    if not c or not c.get("tg_token") or not c.get("tg_chat"):
        return False
    b = bot_load()
    if b.get("off") and not answer:
        return False
    params = {"chat_id": c["tg_chat"], "text": text, "disable_web_page_preview": "true"}
    if as_html:
        params["parse_mode"] = "HTML"
    if b.get("quiet") and not answer and night_now():
        params["disable_notification"] = "true"
    if keyboard:
        params["reply_markup"] = json.dumps(keyboard)
    try:
        return tg_api(c["tg_token"], "sendMessage", params).get("ok") is True
    except Exception as e:
        log("Telegram: сообщение не отправлено (%s)." % str(e).replace(c["tg_token"], "***"))
        return False


def saved_text(c, t):
    """HTML: имя в <code>, иначе Telegram превращает имена вида site.info в ссылки."""
    folder = c["dir"].strip("/")
    lines = ["✅ Сохранено на флешке роутера", "", "📦 <code>%s</code>" % html.escape(t["name"], quote=False), "",
             "💾 %s · 📄 файлов: %d" % (human_size(t.get("_size", 0)), t.get("_files", 0))]
    if folder:   # файлы в корне флешки: папку не показываем
        lines.append("📁 Папка: " + html.escape(folder, quote=False))
    lines.append("🗑 С сервера удалено" if c.get("delete", True) else "🖥 Копия осталась на сервере")
    return "\n".join(lines)


def tg_alert(c, st, kind, text):
    """Сообщение о проблеме - один раз, пока проблема та же."""
    if st.get("tg_alert") == kind:
        return
    if tg_send(c, text):
        st["tg_alert"] = kind


def tg_resolved(c, st):
    """Проблема ушла: если о ней писали, сообщаем, что всё снова работает."""
    kind = st.pop("tg_alert", None)
    st.pop("down_since", None)
    if kind:
        tg_send(c, "✅ Отправка на роутер снова работает.")


def load_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(st):
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        with open(STATE, "w", encoding="utf-8") as f:
            json.dump(st, f)
    except OSError:
        pass


# ---------------------------------------------------------------- qBittorrent API

class QB:
    def __init__(self):
        port = 8080
        https = False
        try:
            with open(QBCONF, encoding="utf-8", errors="replace") as f:
                for line in f:
                    m = re.match(r"^WebUI\\Port=(\d+)", line)
                    if m:
                        port = int(m.group(1))
                    m = re.match(r"^WebUI\\HTTPS\\Enabled=(\w+)", line, re.I)
                    if m:
                        https = m.group(1).lower() == "true"
        except OSError:
            pass
        self.port = port
        self.schemes = ["https", "http"] if https else ["http"]
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE   # сертификат выписан на домен, а не на 127.0.0.1
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.jar), urllib.request.HTTPSHandler(context=ctx))
        self.base = None

    def _req(self, base, path, data=None):
        body = urllib.parse.urlencode(data).encode() if data is not None else None
        req = urllib.request.Request(base + path, data=body)
        with self.opener.open(req, timeout=20) as r:
            return r.read().decode("utf-8", "replace")

    def login(self):
        """True - вошли; False - qBittorrent не принял пароль; None - qBittorrent не отвечает."""
        try:
            with open(CRED, encoding="utf-8") as f:
                user, _, pw = f.read().strip().partition(":")
        except OSError:
            return False
        for s in self.schemes:
            base = "%s://127.0.0.1:%d" % (s, self.port)
            try:
                res = self._req(base, "/api/v2/auth/login", {"username": user, "password": pw})
            except (urllib.error.URLError, OSError, ValueError):
                continue
            if res.strip() == "Ok.":
                self.base = base
                return True
            return False
        return None

    def call(self, path, data=None):
        try:
            return self._req(self.base, path, data)
        except urllib.error.HTTPError as e:
            # Сессия могла закончиться за время долгой отправки: входим ещё раз
            if e.code not in (401, 403) or self.login() is not True:
                raise
            return self._req(self.base, path, data)

    def files(self, hash_):
        return json.loads(self.call("/api/v2/torrents/files?" + urllib.parse.urlencode({"hash": hash_})))

    def torrents(self, hashes=None):
        q = "?" + urllib.parse.urlencode({"hashes": hashes}) if hashes else ""
        return json.loads(self.call("/api/v2/torrents/info" + q))

    def prefs(self):
        return json.loads(self.call("/api/v2/app/preferences"))

    def set_prefs(self, d):
        self.call("/api/v2/app/setPreferences", {"json": json.dumps(d)})


def tags_of(t):
    return [x.strip() for x in (t.get("tags") or "").split(",") if x.strip()]


def clear_marks(qb):
    """Убирает метки хода отправки («NAS: 45% · 6.6 МБ/с»)."""
    old = [x for x in json.loads(qb.call("/api/v2/torrents/tags")) if x.startswith(MARK)]
    if old:
        qb.call("/api/v2/torrents/deleteTags", {"tags": ",".join(old)})


class Progress:
    """Ход отправки торрента: временная метка в qBittorrent (её показывают веб-интерфейс и расширение Chrome)."""

    def __init__(self, qb, hash_, total=0):
        self.qb, self.hash, self.total = qb, hash_, total
        self.done, self.mark, self.last = 0, None, 0
        self.sent, self.samples = 0, [(time.time(), 0)]   # для скорости: сколько передано к этому времени

    def set(self, text):
        mark = MARK + text if text else None
        if mark == self.mark:
            return
        try:   # метка - только показ, из-за неё отправка сорваться не должна
            if mark:
                self.qb.call("/api/v2/torrents/addTags", {"hashes": self.hash, "tags": mark})
            if self.mark:
                self.qb.call("/api/v2/torrents/deleteTags", {"tags": self.mark})
        except Exception:
            pass
        self.mark = mark

    def add(self, n, sent=True):
        """sent=False - эта часть уже была на роутере: в проценте учитывается, в скорости нет."""
        self.done += n
        if sent:
            self.sent += n
        now = time.time()
        if now - self.last >= 2:
            self.last = now
            # Скорость за последние 10 секунд
            self.samples = [s for s in self.samples if now - s[0] <= 10] or self.samples[-1:]
            t0, b0 = self.samples[0]
            self.samples.append((now, self.sent))
            speed = (self.sent - b0) / (now - t0) if now > t0 else 0
            text = "%d%%" % (min(self.done, self.total) * 100 // max(self.total, 1))
            if speed >= 1:
                text += " · %s/с" % human_size(speed).replace(",", ".")
            self.set(text)


def clear_queue(path):
    """Удаляет файлы-сигналы. True, если они были."""
    found = False
    try:
        for n in os.listdir(path):
            found = True
            try:
                os.remove(os.path.join(path, n))
            except OSError:
                pass
    except OSError:
        pass
    return found


def skipped(t):
    return t.get("category") == SKIP_CAT or TAG_SKIP in tags_of(t)


def ready_torrents(qb, c):
    out = []
    for t in qb.torrents():
        if skipped(t) or TAG in tags_of(t) or t.get("added_on", 0) < c["since"]:
            continue
        if t.get("progress", 0) < 1 or t.get("state") not in DONE_STATES:
            continue
        out.append(t)
    return out


def save_conf(c):
    with open(CONF, "w", encoding="utf-8") as f:   # права 600 у файла сохраняются
        json.dump(c, f, ensure_ascii=False)


def prepare(qb, c):
    """Создаёт категорию «без NAS» и один раз переводит настройки прежней версии, где отправлялась категория nas."""
    cats = json.loads(qb.call("/api/v2/torrents/categories"))
    if SKIP_CAT not in cats:
        qb.call("/api/v2/torrents/createCategory", {"category": SKIP_CAT, "savePath": ""})
    if c.get("skip_category") == SKIP_CAT:
        return
    old = c.get("category")
    if old:
        # Что раньше не отправлялось (категорию сняли или выбрали другую), не должно отправиться и теперь
        for t in qb.torrents():
            tags, cat = tags_of(t), t.get("category")
            if cat == old:
                c["since"] = min(c["since"], t.get("added_on", 0))
            elif not skipped(t) and (cat or TAG_AUTO in tags or t.get("added_on", 0) < c["since"]):
                qb.call("/api/v2/torrents/addTags", {"hashes": t["hash"], "tags": TAG_SKIP})
        qb.call("/api/v2/torrents/removeCategories", {"categories": old})
        qb.call("/api/v2/torrents/deleteTags", {"tags": TAG_AUTO})
        if qb.prefs().get("autorun_on_torrent_added_program") == AUTORUN:
            qb.set_prefs({"autorun_on_torrent_added_enabled": False, "autorun_on_torrent_added_program": ""})
        log("Теперь отправляются все новые торренты, кроме категории «%s». Категория «%s» больше не нужна и удалена." % (SKIP_CAT, old))
    c.pop("category", None)
    c["skip_category"] = SKIP_CAT
    save_conf(c)


# ---------------------------------------------------------------- FTPS

def cert_pin(der):
    return hashlib.sha256(der).hexdigest()


def ftps_connect(c, verify_override=None):
    """Подключение по FTPS. Шифрование обязательно. Пароль отправляется только после проверки сертификата."""
    ctx = ssl.create_default_context()
    pin = c.get("pin") or ""
    if pin or verify_override is False:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    ftp = ftplib.FTP_TLS(context=ctx, timeout=60)
    try:
        ftp.connect(c["host"], int(c["port"]))
        ftp.auth()                       # AUTH TLS: дальше всё шифруется
    except ssl.SSLCertVerificationError as e:
        try:
            ftp.close()
        except Exception:
            pass
        raise CertError(str(e))
    if pin:
        der = ftp.sock.getpeercert(binary_form=True)
        if not der or cert_pin(der) != pin.lower():
            ftp.close()
            raise CertError("сертификат роутера не совпал с запомненным отпечатком (его могли подменить или он обновился)")
    ftp.login(c["user"], c["password"])
    ftp.prot_p()                         # шифрование передачи файлов
    ftp.voidcmd("TYPE I")
    return ftp


class Conn:
    def __init__(self, c):
        self.c = c
        self.ftp = ftps_connect(c)

    def alive(self):
        try:
            self.ftp.voidcmd("NOOP")
            return True
        except Exception:
            return False

    def ensure(self):
        if not self.alive():
            try:
                self.ftp.close()
            except Exception:
                pass
            self.ftp = ftps_connect(self.c)

    def close(self):
        try:
            self.ftp.quit()
        except Exception:
            try:
                self.ftp.close()
            except Exception:
                pass


def ensure_dir(ftp, path):
    ftp.cwd("/")
    for part in [p for p in path.split("/") if p]:
        try:
            ftp.cwd(part)
        except ftplib.error_perm:
            ftp.mkd(part)
            ftp.cwd(part)


def remote_size(ftp, name):
    try:
        return ftp.size(name)
    except ftplib.error_perm:
        return None


def upload_file(conn, local, remote_dir, name, progress):
    """Возвращает 'есть' (уже было) или 'загружен'. Бросает исключение при ошибке."""
    size = os.path.getsize(local)
    ftp = conn.ftp
    ensure_dir(ftp, remote_dir)
    rs = remote_size(ftp, name)
    if rs == size:
        progress.add(size, sent=False)
        return "есть"
    if rs is not None:
        ftp.delete(name)                 # на роутере файл другого размера (старый или битый)
    part = name + ".part"
    ps = remote_size(ftp, part) or 0
    if ps > size:
        ftp.delete(part)
        ps = 0
    progress.add(ps, sent=False)
    if ps < size:
        with open(local, "rb") as f:
            if ps:
                f.seek(ps)
            ftp.storbinary("STOR " + part, f, 262144, rest=ps if ps else None, callback=lambda b: progress.add(len(b)))
    # управляющее соединение за время долгой передачи могло закрыться
    conn.ensure()
    ftp = conn.ftp
    ensure_dir(ftp, remote_dir)
    if remote_size(ftp, part) != size:
        raise RuntimeError("после загрузки размер на роутере не совпал: %s" % name)
    ftp.rename(part, name)
    if remote_size(ftp, name) != size:
        raise RuntimeError("после переименования размер на роутере не совпал: %s" % name)
    return "загружен"


def files_of(qb, t):
    """Файлы торрента: список (путь на сервере, путь внутри торрента). Список даёт qBittorrent: content_path не годится,
    у торрента из нескольких файлов без общей папки он указывает на ВСЮ папку загрузок."""
    res = []
    for f in qb.files(t["hash"]):
        if f.get("priority") == 0:
            continue   # файл снят с загрузки
        p = os.path.join(t["save_path"], f["name"])
        if os.path.islink(p) or not os.path.isfile(p) or os.path.getsize(p) != f["size"]:
            raise RuntimeError("на сервере нет файла или он неполный: %s" % f["name"])
        res.append((p, f["name"]))
    return res


def real_name(t, files):
    """Имя, как на флешке: папка или файл. Имя торрента из magnet-ссылки бывает любым (например, адрес трекера)."""
    roots = {rel.split("/")[0] for _, rel in files}
    return roots.pop() if len(roots) == 1 else t["name"]


def send_torrent(qb, conn, c, t, progress):
    files = files_of(qb, t)
    if not files:
        log("Торрент «%s»: нет файлов для отправки, пропускаю." % t["name"])
        return False
    total = sum(os.path.getsize(p) for p, _ in files)
    t["_size"], t["_files"] = total, len(files)
    t["name"] = real_name(t, files)
    progress.total = total
    progress.set("0%")
    log("Отправляю «%s»: файлов %d, %s." % (t["name"], len(files), human_size(total)))
    base_dir = c["dir"].rstrip("/")
    start, sent, sent_size = time.time(), 0, 0
    for i, (local, rel) in enumerate(files):
        rdir = base_dir + "/" + os.path.dirname(rel) if os.path.dirname(rel) else (base_dir or "/")
        try:
            if upload_file(conn, local, rdir, os.path.basename(rel), progress) == "загружен":
                sent += 1
                sent_size += os.path.getsize(local)
        except Exception:
            log("  Готово файлов: %d из %d, остановка на файле: %s" % (i, len(files), rel))
            raise
    skip = len(files) - sent
    log("  Загружено файлов: %d, %s за %s%s." % (sent, human_size(sent_size), human_time(time.time() - start),
        ", уже были на роутере: %d" % skip if skip else ""))
    return True


def mark_all(qb, torrents, text):
    for t in torrents:
        Progress(qb, t["hash"]).set(text)


def run(force=False, signaled=False):
    c = load_conf()
    if not c:
        return 0
    st = load_state()
    now = time.time()
    if not force and now < st.get("login_ban_until", 0):
        return 0
    qb = QB()
    ok = qb.login()
    if ok is None:
        return 0                          # qBittorrent остановлен: ничего не делаем
    if ok is False:
        st["login_ban_until"] = now + LOGIN_BACKOFF
        save_state(st)
        log("qBittorrent не принял логин и пароль из %s (пароль меняли в веб-интерфейсе?). Следующая попытка через час. "
            "Исправить: пункт 3 → 6 в qbittorrent.sh." % CRED)
        tg_alert(c, st, "qblogin", "⚠️ Отправка на роутер остановлена: qBittorrent не принимает сохранённый пароль "
                 "(его меняли в веб-интерфейсе?).\nИсправить: qbittorrent.sh → пункт 3 → 6.")
        save_state(st)
        return 1
    st.pop("login_ban_until", None)
    try:
        prepare(qb, c)
        ready = ready_torrents(qb, c)
        if signaled and not ready:
            time.sleep(10)   # торрент только что скачан: qBittorrent может ещё перемещать или проверять файлы
            ready = ready_torrents(qb, c)
    except (urllib.error.URLError, OSError, ValueError) as e:
        log("Не удалось получить список торрентов: %s" % e)
        return 1
    if ready and not force and now < st.get("connect_retry_at", 0):
        save_state(st)
        return 0
    try:
        clear_marks(qb)   # остатки прерванной отправки
    except (urllib.error.URLError, OSError, ValueError):
        pass
    if not ready:
        save_state(st)
        return 0
    try:
        conn = Conn(c)
    except CertError as e:
        mark_all(qb, ready, "роутер не принял вход")
        log("❌ Сертификат роутера не принят: %s. Отправка остановлена. Исправить: пункт 6 → 1." % e)
        tg_alert(c, st, "cert", "⚠️ Отправка на роутер остановлена: сертификат роутера не совпал с сохранённым.\n"
                 "Если вы его не меняли (сброс роутера, новый сертификат), это может быть подмена: пароль не отправлен.\n"
                 "Проверить и принять заново: qbittorrent.sh → пункт 6 → 1.")
        st["connect_retry_at"] = now + CONNECT_BACKOFF
        save_state(st)
        return 1
    except ftplib.error_perm as e:
        mark_all(qb, ready, "роутер не принял вход")
        log("❌ Роутер не принял логин или пароль (%s). Исправить: пункт 6 → 1. Повторю через 10 минут." % e)
        tg_alert(c, st, "ftplogin", "⚠️ Отправка на роутер остановлена: роутер не принимает логин или пароль пользователя "
                 "%s.\nПроверьте пользователя в роутере (System → FRITZ!Box Users) и qbittorrent.sh → пункт 6 → 1." % c["user"])
        st["connect_retry_at"] = now + CONNECT_BACKOFF
        save_state(st)
        return 1
    except (OSError, ftplib.Error, EOFError) as e:
        mark_all(qb, ready, "роутер недоступен")
        log("Роутер недоступен (%s). Торрентов в очереди: %d. Повторю через 10 минут." % (e, len(ready)))
        st.setdefault("down_since", now)
        if now - st["down_since"] >= DOWN_ALERT_AFTER:
            tg_alert(c, st, "down", "⚠️ Роутер недоступен уже больше часа, ждут отправки: %d.\n"
                     "Проверьте интернет дома. Когда роутер появится, отправка продолжится сама." % len(ready))
        st["connect_retry_at"] = now + CONNECT_BACKOFF
        save_state(st)
        return 1
    st.pop("connect_retry_at", None)
    tg_resolved(c, st)
    save_state(st)
    errors = 0
    try:
        for t in ready:
            progress = Progress(qb, t["hash"])
            try:
                if not send_torrent(qb, conn, c, t, progress):
                    errors += 1
                    continue
            except (OSError, ftplib.Error, EOFError, RuntimeError, ValueError, KeyError) as e:
                progress.set("ошибка, будет повтор")
                log("❌ Ошибка при отправке «%s»: %s. Попробую в следующий раз." % (t["name"], e))
                errors += 1
                try:
                    conn.ensure()
                except Exception:
                    break
                continue
            try:
                qb.call("/api/v2/torrents/addTags", {"hashes": t["hash"], "tags": TAG})
                progress.set(None)
                now_t = qb.torrents(t["hash"])
                if now_t and skipped(now_t[0]):
                    log("«%s» отправлен на роутер, но за это время ему выбрали «%s»: с сервера не удаляю." % (t["name"], SKIP_CAT))
                    continue
                if c.get("delete", True):
                    qb.call("/api/v2/torrents/delete", {"hashes": t["hash"], "deleteFiles": "true"})
                    log("✅ «%s» отправлен на роутер, торрент и файлы удалены с сервера." % t["name"])
                else:
                    log("✅ «%s» отправлен на роутер (копия на сервере оставлена)." % t["name"])
                tg_send(c, saved_text(c, t), as_html=True)
            except (urllib.error.URLError, OSError) as e:
                log("⚠️ «%s» отправлен, но qBittorrent не принял команду (%s)." % (t["name"], e))
                errors += 1
    finally:
        conn.close()
    return 1 if errors else 0


# ---------------------------------------------------------------- служебные команды для меню

def cmd_test():
    c = load_conf()
    if not c:
        print("Настройки отправки не найдены.")
        return 1
    try:
        conn = Conn(c)
    except CertError as e:
        print("CERT_ERROR: %s" % e)
        return 2
    except ftplib.error_perm as e:
        print("Роутер отказал во входе: %s. Проверьте логин и пароль." % e)
        return 1
    except (OSError, ftplib.Error, EOFError) as e:
        print("Не удалось подключиться к %s:%s: %s" % (c["host"], c["port"], e))
        return 1
    try:
        ftp = conn.ftp
        ensure_dir(ftp, c["dir"])
        tmp = os.path.join("/tmp", ".qbnas-test")
        data = b"qbnas test\n"
        name = ".qbnas-test"
        import io
        ftp.storbinary("STOR " + name, io.BytesIO(data))
        ok = remote_size(ftp, name) == len(data)
        ftp.delete(name)
        if not ok:
            print("Файл записался, но размер не совпал.")
            return 1
    except (OSError, ftplib.Error, EOFError) as e:
        print("Подключение есть, но запись в папку %s не удалась: %s" % (c["dir"], e))
        return 1
    finally:
        conn.close()
    print("OK: подключение по FTPS, вход и запись в %s работают." % c["dir"])
    return 0


def cmd_fingerprint():
    c = load_conf()
    if not c:
        return 1
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ftp = ftplib.FTP_TLS(context=ctx, timeout=30)
    try:
        ftp.connect(c["host"], int(c["port"]))
        ftp.auth()
        der = ftp.sock.getpeercert(binary_form=True)
    except (OSError, ftplib.Error, EOFError) as e:
        print("Не удалось получить сертификат: %s" % e)
        return 1
    finally:
        try:
            ftp.close()
        except Exception:
            pass
    pin = cert_pin(der)
    print("PIN=%s" % pin)
    sha1 = hashlib.sha1(der).hexdigest().upper()
    print("SHA1=%s" % ":".join(sha1[i:i + 2] for i in range(0, len(sha1), 2)))
    try:
        pem = ssl.DER_cert_to_PEM_cert(der)
        out = subprocess.run(["openssl", "x509", "-noout", "-subject", "-issuer", "-dates"],
                             input=pem, capture_output=True, text=True, timeout=10).stdout
        print(out.strip())
    except Exception:
        pass
    return 0


def cmd_ls():
    """Показывает, что роутер отдаёт по FTP в указанной папке (помогает выбрать папку для торрентов)."""
    c = load_conf()
    if not c:
        return 1
    path = sys.argv[2] if len(sys.argv) > 2 else "/"
    try:
        conn = Conn(c)
    except CertError as e:
        print("CERT_ERROR: %s" % e)
        return 2
    except ftplib.error_perm as e:
        print("Роутер не принял логин или пароль: %s" % e)
        return 1
    except (OSError, ftplib.Error, EOFError) as e:
        print("Не удалось подключиться к %s:%s: %s" % (c["host"], c["port"], e))
        return 1
    try:
        conn.ftp.cwd(path)
        lines = []
        conn.ftp.retrlines("LIST", lines.append)
        for ln in lines[:40]:
            print(ln)
        if not lines:
            print("(пусто)")
    except (OSError, ftplib.Error, EOFError) as e:
        print("Не удалось открыть %s: %s" % (path, e))
        return 1
    finally:
        conn.close()
    return 0


def cmd_dirs():
    """Имена вложенных папок, по одному в строке (для окна выбора папки)."""
    c = load_conf()
    if not c:
        return 1
    path = sys.argv[2] if len(sys.argv) > 2 else "/"
    conn = None
    try:
        conn = Conn(c)
        conn.ftp.cwd(path)
        lines = []
        conn.ftp.retrlines("LIST", lines.append)
    except (CertError, OSError, ftplib.Error, EOFError, ValueError) as e:
        print("Не удалось открыть папку %s: %s" % (path, e))
        return 1
    finally:
        if conn:
            conn.close()
    names = []
    for ln in lines:
        p = ln.split(None, 8)
        if ln.startswith("d") and len(p) == 9 and p[8] not in (".", "..", "System Volume Information"):
            names.append(p[8])
    for n in sorted(names, key=str.lower):
        print(n)
    return 0


def cmd_queue():
    c = load_conf()
    if not c:
        print("-1")
        return 1
    qb = QB()
    if qb.login() is not True:
        print("-1")
        return 1
    try:
        prepare(qb, c)
        n = len(ready_torrents(qb, c))
    except Exception:
        print("-1")
        return 1
    print(n)
    return 0


def qb_login_or_print():
    qb = QB()
    if qb.login() is not True:
        print("qBittorrent не отвечает или не принял пароль.")
        return None
    return qb


def cmd_tg_test():
    c = load_conf()
    ok = tg_send(c, "✅ Отправка на NAS: уведомления работают. Сюда будут приходить сообщения о торрентах, "
                    "сохранённых на флешке роутера, и о проблемах с отправкой.", answer=True)
    print("OK" if ok else "FAIL")
    return 0 if ok else 1


# ---------------------------------------------------------------- меню бота (служба qbittorrent-nas-bot, параметр --bot)

BTN_STATUS, BTN_SETTINGS = "📊 Статус", "⚙️ Настройки"
MENU = {"keyboard": [[{"text": BTN_STATUS}, {"text": BTN_SETTINGS}]], "resize_keyboard": True}


def bot_settings_text(b):
    return ("⚙️ Настройки\n\n🔔 Уведомления: %s\n🌙 Не беспокоить: %s\n\n"
            "Уведомления выключены: бот молчит, а торренты на роутер отправляются как обычно.\n"
            "Не беспокоить: с 23:00 до 08:00 (по Берлину) сообщения приходят без звука."
            % ("выключены" if b.get("off") else "включены", "включено" if b.get("quiet") else "выключено"))


def bot_settings_kb(b):
    off, quiet = bool(b.get("off")), bool(b.get("quiet"))
    return {"inline_keyboard": [
        [{"text": "🔔 Включить уведомления" if off else "🔕 Выключить уведомления", "callback_data": "off:%d" % (not off)}],
        [{"text": "🌙 Не беспокоить (23:00–08:00) " + ("✅" if quiet else "⬜"), "callback_data": "quiet:%d" % (not quiet)}]]}


def bot_status_text(c, b):
    st = load_state()
    on = subprocess.run(["systemctl", "is-enabled", "--quiet", TIMER], stderr=subprocess.DEVNULL).returncode == 0
    lines = ["📊 Статус", "", "📤 Автоотправка на роутер: " + ("включена" if on else "выключена (включить: qbittorrent.sh → пункт 6 → 2)")]
    ok, ready = False, []
    if time.time() >= st.get("login_ban_until", 0):   # после отказа во входе не стучимся: qBittorrent банит адрес
        try:
            qb = QB()
            ok = qb.login()
            if ok:
                ready = ready_torrents(qb, c)
        except Exception:
            ok = None
    if ok:
        lines.append("📦 Ждут отправки: %d" % len(ready))
        for t in ready[:5]:
            mark = "".join(" · " + x[len(MARK):].replace(".", ",") for x in tags_of(t) if x.startswith(MARK))
            lines.append("  • <code>%s</code>%s" % (html.escape(t["name"], quote=False), html.escape(mark, quote=False)))
        if len(ready) > 5:
            lines.append("  и ещё %d" % (len(ready) - 5))
    else:
        lines.append("⚠️ qBittorrent не отвечает" if ok is None else "⚠️ qBittorrent не принимает сохранённый пароль (qbittorrent.sh → пункт 3 → 6)")
    if st.get("connect_retry_at", 0) > time.time():
        lines.append("⚠️ К роутеру подключиться не удалось, скоро повторю")
    lines += ["", "🔔 Уведомления: " + ("выключены" if b.get("off") else "включены"),
              "🌙 Не беспокоить: " + ("включено" if b.get("quiet") else "выключено")]
    return "\n".join(lines)


def bot_update(c, b, u):
    cb = u.get("callback_query") or {}
    msg = cb.get("message") or u.get("message") or {}
    if str((msg.get("chat") or {}).get("id", "")) != str(c["tg_chat"]):
        return   # отвечаем только в своём чате
    if cb:
        key, _, val = (cb.get("data") or "").partition(":")
        if key in ("off", "quiet") and val in ("0", "1"):
            b[key] = val == "1"
            bot_save(b)
        for method, params in (
                ("answerCallbackQuery", {"callback_query_id": cb.get("id", "")}),
                ("editMessageText", {"chat_id": c["tg_chat"], "message_id": msg.get("message_id", ""),
                                     "text": bot_settings_text(b), "reply_markup": json.dumps(bot_settings_kb(b))})):
            try:
                tg_api(c["tg_token"], method, params)
            except Exception:
                pass   # старая кнопка или двойное нажатие («message is not modified»): выбор уже сохранён
        return
    text = (msg.get("text") or "").strip()
    cmd = text.split("@")[0]
    if cmd in ("/start", "/menu"):
        tg_send(c, "✅ Меню бота включено", answer=True, keyboard=MENU)
    elif text == BTN_STATUS or cmd == "/status":
        tg_send(c, bot_status_text(c, b), as_html=True, answer=True)
    elif text == BTN_SETTINGS or cmd == "/settings":
        tg_send(c, bot_settings_text(b), answer=True, keyboard=bot_settings_kb(b))


def cmd_bot():
    c = load_conf()
    if not c or not c["tg_token"] or not c["tg_chat"]:
        return 0
    token, b, complained = c["tg_token"], bot_load(), False
    while True:
        try:
            if b.get("id") != token.split(":")[0]:   # первый запуск или другой бот: старые сообщения пропускаем
                old = tg_api(token, "getUpdates", {"offset": -1, "timeout": 0})["result"]
                b.update({"id": token.split(":")[0], "offset": old[-1]["update_id"] + 1 if old else 0, "menu": 0})
                bot_save(b)
            if not b.get("menu"):
                tg_send(c, "✅ Меню бота включено", answer=True, keyboard=MENU)   # не дошло - меню покажет /start
                b["menu"] = 1
                bot_save(b)
            res = tg_api(token, "getUpdates", {"offset": b["offset"], "timeout": 50,
                                               "allowed_updates": '["message","callback_query"]'}, timeout=70)["result"]
            complained = False
        except Exception as e:
            if isinstance(e, urllib.error.HTTPError) and not complained:
                log("Меню бота: Telegram ответил ошибкой %d%s." % (e.code, " (этого бота слушает ещё одна программа)" if e.code == 409 else ""))
                complained = True
            time.sleep(60 if complained else 10)
            continue
        for u in res:
            b["offset"] = u["update_id"] + 1
            bot_save(b)   # до обработки: сообщение, на котором случилась ошибка, не повторяется бесконечно
            try:
                bot_update(c, b, u)
            except Exception as e:
                log("Меню бота: ошибка (%s)." % str(e).replace(token, "***"))


def setup_finish(qb, p, c):
    """Сигнал «торрент скачан». Возвращает OK, FAILED или CONFLICT:чужая программа; результат запоминает в настройках."""
    cur = p.get("autorun_program", "") or ""
    if p.get("autorun_enabled") and cur and cur != FINISH and "--replace-finish" not in sys.argv:
        res = "CONFLICT:%s" % cur
    else:
        qb.set_prefs({"autorun_enabled": True, "autorun_program": FINISH})
        p = qb.prefs()
        res = "OK" if p.get("autorun_enabled") and p.get("autorun_program") == FINISH else "FAILED"
    c["finish"] = res == "OK"
    save_conf(c)
    return res


def cmd_setup_qb():
    """Категория «без NAS» и сигнал после загрузки. Печатает строки KEY=значение для qbittorrent.sh."""
    c = load_conf()
    if not c:
        return 1
    qb = qb_login_or_print()
    if not qb:
        return 1
    try:
        prepare(qb, c)
        print("CATEGORY=OK")
        p = qb.prefs()
        print("SAVEPATH=%s" % p.get("save_path", ""))
        print("FINISH=%s" % setup_finish(qb, p, c))
        return 0
    except Exception as e:
        print("Ошибка настройки qBittorrent: %s" % e)
        return 1


def cmd_unsetup_qb():
    """Выключает свои команды «при добавлении» и «после загрузки» (чужие программы не трогает). Категорию не удаляет."""
    qb = qb_login_or_print()
    if not qb:
        return 1
    try:
        clear_marks(qb)
        p = qb.prefs()
        off = {}
        if p.get("autorun_on_torrent_added_program") == AUTORUN:
            off.update({"autorun_on_torrent_added_enabled": False, "autorun_on_torrent_added_program": ""})
        if p.get("autorun_program") == FINISH:
            off.update({"autorun_enabled": False, "autorun_program": ""})
        if off:
            qb.set_prefs(off)
            print("AUTORUN=REMOVED")
        else:
            print("AUTORUN=NOT_OURS")
        return 0
    except Exception as e:
        print("Ошибка: %s" % e)
        return 1


def main():
    args = sys.argv[1:]
    if args and args[0] == "--test":
        return cmd_test()
    if args and args[0] == "--fingerprint":
        return cmd_fingerprint()
    if args and args[0] == "--ls":
        return cmd_ls()
    if args and args[0] == "--dirs":
        return cmd_dirs()
    if args and args[0] == "--queue":
        return cmd_queue()
    if args and args[0] == "--setup-qb":
        return cmd_setup_qb()
    if args and args[0] == "--unsetup-qb":
        return cmd_unsetup_qb()
    if args and args[0] == "--tg-test":
        return cmd_tg_test()
    if args and args[0] == "--bot":
        return cmd_bot()
    lock = open(LOCK, "w")
    force = "--force" in args
    try:
        # Служба дожидается конца чужой отправки (чтобы сигнал не пропал), запуск из меню не ждёт
        fcntl.flock(lock, fcntl.LOCK_EX | (fcntl.LOCK_NB if force else 0))
    except OSError:
        print("Уже идёт другая отправка, выхожу.")
        return 0
    try:
        return run(force=force, signaled=clear_queue(DONEQ))
    finally:
        trim_log()


if __name__ == "__main__":
    sys.exit(main())
NASEOF
    sed -i "s|__CONF__|${NAS_CONF}|; s|__CRED__|${CRED_FILE}|; s|__QBCONF__|${QB_CONF}|; s|__LOG__|${NAS_LOG}|; s|__LOCK__|${NAS_LOCK}|; s|__STATE__|${NAS_STATE}|; s|__QUEUE__|${NAS_QUEUE}|; s|__DONEQ__|${NAS_DONEQ}|; s|__BOT__|${NAS_BOT}|; s|__TIMER__|${NAS_TIMER}|; s|__SKIPCAT__|${NAS_SKIP_CAT}|" "$target"
    chmod 755 "$target"
}

nas_configured() { [[ -f "$NAS_CONF" ]]; }
nas_timer_on()   { systemctl is-enabled --quiet "$NAS_TIMER" 2>/dev/null; }
nas_present()    { nas_configured || [[ -f "$NAS_SCRIPT" || -f "/etc/systemd/system/${NAS_TIMER}" || -f "/etc/systemd/system/${NAS_PATH}" ]]; }

# Значение из конфига (пароль не выводится нигде, кроме записи в файл)
nas_get() {
    [[ -f "$NAS_CONF" ]] || return 1
    python3 -I -c 'import json,sys
c=json.load(open(sys.argv[1],encoding="utf-8"))
v=c.get(sys.argv[2],"")
print("yes" if v is True else "no" if v is False else v)' "$NAS_CONF" "$1" 2>/dev/null
}

# Запись конфига: значения берутся из переменных окружения NAS_IN_*, остальные поля (Telegram, категория, сигнал) сохраняются
nas_write_conf() {
    ( umask 077
      python3 -I -c 'import json,os,sys
e=os.environ.get
p=sys.argv[1]
c=json.load(open(p,encoding="utf-8")) if os.path.exists(p) else {}
c.update({"host":e("NAS_IN_HOST"),"port":int(e("NAS_IN_PORT")),"user":e("NAS_IN_USER"),"password":e("NAS_IN_PASS"),
   "dir":e("NAS_IN_DIR"),"delete":e("NAS_IN_DEL")=="yes","pin":e("NAS_IN_PIN",""),"since":int(e("NAS_IN_SINCE","0") or 0)})
json.dump(c,open(sys.argv[1],"w",encoding="utf-8"),ensure_ascii=False)' "$NAS_CONF" ) || return 1
    chmod 600 "$NAS_CONF"
}

nas_need_ready() {
    qb_need_installed || return 1
    command -v python3 &>/dev/null || apt_install_tracked python3 || return 1
    command -v openssl &>/dev/null || apt_install_tracked openssl || return 1
    return 0
}

write_nas_units() {
    write_nas_sender "$NAS_SCRIPT"
    # Остатки прежней версии (назначение категории nas при добавлении торрента)
    systemctl disable --now "$NAS_PATH" &>/dev/null
    rm -f "/etc/systemd/system/${NAS_PATH}" "/etc/systemd/system/${NAS_SVC}-new.service" "${NAS_LOCK}.assign"
    rm -rf "$NAS_QUEUE"
    # Папка-сигнал: сюда qBittorrent (от пользователя qbittorrent) кладёт пустой файл, когда торрент скачан
    mkdir -p "$NAS_DONEQ"
    chown "$QB_USER:$QB_USER" "$NAS_DONEQ" 2>/dev/null
    chmod 750 "$NAS_DONEQ"
    local every="2min"
    [[ "$(nas_get finish)" == "yes" ]] && every="10min"   # есть сигнал «скачан»: таймер нужен только для повторов
    cat > "/etc/systemd/system/${NAS_DONE_PATH}" <<EOF
[Unit]
Description=Следит за скачанными торрентами qBittorrent (сразу запускает отправку на NAS)

[Path]
DirectoryNotEmpty=${NAS_DONEQ}
Unit=${NAS_SVC}.service

[Install]
WantedBy=paths.target
EOF
    cat > "/etc/systemd/system/${NAS_SVC}.service" <<EOF
[Unit]
Description=Отправка завершённых торрентов qBittorrent на NAS (FRITZ!Box, FTPS)
After=network-online.target ${QB_SVC}.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 ${NAS_SCRIPT}
Nice=10
EOF
    cat > "/etc/systemd/system/${NAS_TIMER}" <<EOF
[Unit]
Description=Периодическая отправка торрентов на NAS

[Timer]
OnBootSec=3min
OnUnitInactiveSec=${every}
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
}

# Бот отправки на NAS - тот же, что у Lampa? Одного бота может слушать только одна программа, меню там уже занято
nas_bot_shared() {
    local tok; tok=$(nas_get tg_token)
    [[ -n "$tok" && -f /etc/lampa-notify.conf ]] && grep -qF -- "$tok" /etc/lampa-notify.conf
}

# Служба меню бота: включает или убирает её по текущим настройкам Telegram (повторный вызов безопасен)
nas_bot_sync() {
    if [[ -z "$(nas_get tg_token)" ]] || nas_bot_shared; then
        nas_bot_remove
        return
    fi
    cat > "/etc/systemd/system/${NAS_BOT_SVC}" <<EOF
[Unit]
Description=Меню бота Telegram для отправки торрентов на NAS
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/python3 ${NAS_SCRIPT} --bot
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$NAS_BOT_SVC" &>/dev/null
    systemctl restart "$NAS_BOT_SVC" &>/dev/null
}

nas_bot_remove() {
    rm -f "$NAS_BOT" "${NAS_BOT}.tmp"
    [[ -f "/etc/systemd/system/${NAS_BOT_SVC}" ]] || return 0
    systemctl disable --now "$NAS_BOT_SVC" &>/dev/null
    rm -f "/etc/systemd/system/${NAS_BOT_SVC}" "$NAS_BOT" "${NAS_BOT}.tmp"
    systemctl daemon-reload
}

nas_enable() {
    nas_configured || { echo -e "${RED}Сначала настройте подключение: пункт 6 → 1.${NC}"; return 1; }
    nas_need_ready || return 1
    write_nas_sender "$NAS_SCRIPT"
    # Настройки сделаны прежней версией скрипта: добавляем сигнал «скачан» (чужую программу не заменяем)
    [[ "$(nas_get finish)" == "yes" ]] || python3 "$NAS_SCRIPT" --setup-qb &>/dev/null
    write_nas_units
    systemctl enable --now "$NAS_TIMER" "$NAS_DONE_PATH" &>/dev/null
    if nas_timer_on; then
        echo -e "${GREEN}✅ Автоотправка включена.${NC}"
        if [[ "$(nas_get finish)" == "yes" ]]; then
            echo "   Торрент скачался - qBittorrent подаёт сигнал, и отправка начинается сразу."
            echo "   Если роутер недоступен, скрипт повторяет попытку каждые 10 минут."
        else
            echo "   Скрипт каждые 2 минуты проверяет, нет ли скачанных торрентов."
        fi
        echo "   Журнал: пункт 6 → 5. Отправить прямо сейчас: пункт 6 → 4."
    else
        echo -e "${RED}❌ Не удалось включить таймер ${NAS_TIMER}.${NC}"
        return 1
    fi
}

nas_disable() {
    systemctl disable --now "$NAS_TIMER" "$NAS_PATH" "$NAS_DONE_PATH" &>/dev/null
    echo -e "${GREEN}✅ Автоотправка выключена (настройки подключения сохранены). Включить снова: пункт 6 → 2.${NC}"
    echo "   Пока она выключена, скачанное остаётся на сервере."
}

# Полное удаление: таймер, файлы, настройки, журнал (повторный вызов безопасен)
remove_nas() {
    systemctl disable --now "$NAS_TIMER" "$NAS_PATH" "$NAS_DONE_PATH" &>/dev/null
    systemctl stop "${NAS_SVC}.service" "${NAS_SVC}-new.service" &>/dev/null
    nas_bot_remove
    # Убираем из qBittorrent свою команду «после загрузки» (чужую не трогаем). Категория «без NAS» остаётся.
    if [[ -f "$NAS_SCRIPT" ]] && systemctl is-active --quiet "$QB_SVC"; then
        if [[ "$(python3 "$NAS_SCRIPT" --unsetup-qb 2>/dev/null)" == "AUTORUN=REMOVED" ]]; then
            echo "   В qBittorrent убрана команда после загрузки торрента (категория «${NAS_SKIP_CAT}» осталась, удалить можно в веб-интерфейсе)."
        fi
    elif [[ -f "$NAS_SCRIPT" ]]; then
        echo -e "   ${YELLOW}qBittorrent остановлен: в его настройках (Tools → Options → Downloads → Run external program) осталась команда touch ${NAS_DONEQ}/%K, уберите её вручную.${NC}"
    fi
    rm -f "/etc/systemd/system/${NAS_SVC}.service" "/etc/systemd/system/${NAS_TIMER}" \
          "/etc/systemd/system/${NAS_SVC}-new.service" "/etc/systemd/system/${NAS_PATH}" "/etc/systemd/system/${NAS_DONE_PATH}" \
          "$NAS_SCRIPT" "$NAS_CONF" "$NAS_LOG" "$NAS_STATE" "$NAS_LOCK" "${NAS_LOCK}.assign"
    rm -rf "$NAS_QUEUE" "$NAS_DONEQ"
    rmdir "$(dirname "$NAS_QUEUE")" 2>/dev/null
    systemctl daemon-reload
}

nas_ask() {  # nas_ask "вопрос" "значение по умолчанию" -> ответ в $REPLY
    local a
    read -rp "$1${2:+ [Enter = $2]}: " a
    REPLY="${a:-$2}"
}

nas_pause() { local _; echo; read -rp "  ↵ Готово? Enter - дальше (выйти: Ctrl+C) " _; }
nas_line()  { echo -e "${YELLOW}  ────────────────────────────────────────────────────────────${NC}"; }
nas_step()  { echo; nas_line; echo -e "${YELLOW}   Шаг $1 из 5 · $2${NC}"; nas_line; }
nas_where() { echo -e "  Где:  ${GREEN}$1${NC}"; }
nas_on()    { echo -e "    ${GREEN}✓${NC} $1"; }
nas_off()   { echo -e "    ${RED}✗${NC} $1"; }
nas_note()  { echo -e "  ${YELLOW}!${NC} $1"; }
nas_input() { echo; echo -e "  ${GREEN}▸ Введите${NC}"; }

# Пошаговая настройка роутера с вводом данных прямо в нужном шаге (названия как в FRITZ!OS 8.50, английский интерфейс).
# show=1 - показывать инструкции; show=0 - только спросить данные (повторная настройка).
# Заполняет переменные вызывающей функции: user pass host port
nas_wizard() {
    local show="$1"
    if (( show )); then
        nas_step 1 "Флешка"
        nas_where "Home Network → USB/Storage → Overview of Devices"
        echo
        nas_on "флешка есть в списке (USB storage media)"
        nas_on "NAS storage function: enabled"
        echo
        nas_note "Файловая система: значок (i) рядом со свободным местом или свойства диска на компьютере."
        echo "    FAT32 - файлы больше 4 ГБ не запишутся. Нужна exFAT или NTFS."
        nas_note "Отдельная папка не нужна: папку выберете в конце из списка (или впишете новую)."
        nas_pause

        nas_step 2 "FTP для флешки"
        nas_where "Home Network → USB/Storage → Home Network Sharing"
        echo
        nas_on "Access via FTP"
        echo
        echo "  Сохранить: Apply"
        nas_pause

        nas_step 3 "Пользователь для сервера"
        nas_where "System → FRITZ!Box Users → Add User (или откройте уже созданного)"
        echo
        echo "  Включить:"
        nas_on "User account enabled"
        nas_on "Access to NAS contents → Individual settings"
        nas_on "Access from the internet allowed"
        echo
        echo "  Выключить:"
        nas_off "FRITZ!Box Settings"
        nas_off "Voice messages, faxes, FRITZ!App Fon and call list"
        nas_off "Smart Home"
        nas_off "VPN enabled"
        echo
        echo "  Доступ к флешке:"
        echo "    Configure Access Rights → External storage → отметьте флешку → Apply"
        echo "    в столбце Right должно быть: Read and write access"
        echo
        echo "  Пароль: длинный (16+ символов) и уникальный."
        echo "  Сохранить: Apply (роутер может попросить подтверждение кнопкой или телефоном)"
    fi
    nas_input
    nas_ask "    Имя пользователя" "${cur_user:-ampere}"; user="$REPLY"
    [[ -n "$user" ]] || { echo "  Пользователь не указан, отмена."; return 1; }
    read -rp "    Пароль${cur_user:+ [Enter = прежний]}: " pass
    if [[ -z "$pass" ]]; then
        pass=$(nas_get password)
        [[ -n "$pass" ]] || { echo "  Пароль не указан, отмена."; return 1; }
    fi

    if (( show )); then
        nas_step 4 "MyFRITZ! (постоянный адрес роутера)"
        nas_where "Internet → MyFRITZ! Account"
        echo
        nas_on "MyFRITZ! enabled for this FRITZ!Box"
        nas_on "зелёная строка: Your FRITZ!Box is registered with MyFRITZ!"
        echo
        nas_note "Если не зарегистрирован: введите почту и подтвердите письмо."
        nas_pause

        nas_step 5 "Доступ к флешке из интернета (FTPS)"
        nas_where "Internet → Permit Access → FRITZ!Box Services"
        echo
        nas_on "Internet access to your storage media via FTP/FTPS enabled"
        nas_on "Allow only secure FTP connections (FTPS)"
        echo "    TCP Port for FTP/FTPS: оставьте как есть"
        echo
        echo "  Сохранить: Apply"
        echo
        nas_note "Ниже в «FTP address of your FRITZ!Box» должна быть строка с обычным IPv4 (ftps://84.x.x.x:...)."
        echo "    Если там только IPv6 [2003:...], сервер не достучится: остановитесь и напишите в чат."
        echo
        echo "  Скопируйте первую строку оттуда (значок справа): ftps://xxxxxx.myfritz.net:ПОРТ"
    fi
    nas_input
    nas_ask "    FTP address" "${cur_host:+ftps://${cur_host}:${cur_port}}"; host="$REPLY"
    host="${host#*://}"; host="${host%%/*}"; host="${host// /}"
    [[ -n "$host" ]] || { echo "  Адрес не указан, отмена."; return 1; }
    if [[ "$host" =~ ^([^:\[]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
    else
        nas_ask "    Порт (TCP Port for FTP/FTPS)" "${cur_port:-21}"; port="$REPLY"
    fi
    [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || { echo -e "  ${RED}Порт должен быть числом 1-65535.${NC}"; return 1; }
    return 0
}

# Сохраняет настройки из переменных вызывающей функции (host port user pass dir del pin since)
nas_save() {
    NAS_IN_HOST="$host" NAS_IN_PORT="$port" NAS_IN_USER="$user" NAS_IN_PASS="$pass" NAS_IN_DIR="$dir" \
        NAS_IN_DEL="$del" NAS_IN_PIN="$pin" NAS_IN_SINCE="$since" nas_write_conf \
        || { echo -e "${RED}❌ Не удалось записать ${NAS_CONF}.${NC}"; return 1; }
}

# Подключение к роутеру с проверкой сертификата; при самоподписанном сертификате предлагает запомнить отпечаток.
# Результат: код в NAS_OUT_RC, вывод в NAS_OUT.
nas_connect_check() {
    local a fp newpin sha1 subj
    NAS_OUT=$(python3 "$NAS_SCRIPT" "$@" 2>&1); NAS_OUT_RC=$?
    (( NAS_OUT_RC == 2 )) || return 0
    fp=$(python3 "$NAS_SCRIPT" --fingerprint 2>&1)
    newpin=$(echo "$fp" | sed -n 's/^PIN=//p' | head -n 1)
    if [[ -z "$newpin" ]]; then
        echo -e "  ${RED}❌ Не удалось получить сертификат роутера:${NC} $fp"
        NAS_OUT_RC=1; return 1
    fi
    sha1=$(echo "$fp" | sed -n 's/^SHA1=//p')
    subj=$(echo "$fp" | sed -n 's/^subject= *CN *= *//p')
    echo
    nas_line
    echo -e "${YELLOW}   Сертификат роутера${NC}"
    nas_line
    echo "  Сертификат самоподписанный (у FRITZ!Box это нормально)."
    echo "  Можно запомнить его: тогда пароль будет уходить только на роутер с этим сертификатом."
    echo
    [[ -n "$subj" ]] && echo "  Выдан для:  $subj"
    echo -e "  SHA-1:      ${GREEN}${sha1}${NC}"
    echo
    echo "  Сверьте с роутером:"
    nas_where "Internet → Permit Access → FRITZ!Box Services → внизу Certificate"
    echo "  Совпадает - отвечайте y. Не совпадает - n."
    echo
    read -rp "  Доверять этому сертификату? [y/N, Enter = N (нет)]: " a
    if [[ "$a" != "y" && "$a" != "Y" ]]; then
        echo "  Отпечаток не сохранён, подключение не настроено."
        NAS_OUT_RC=1; return 1
    fi
    pin="$newpin"
    nas_save || return 1
    NAS_OUT=$(python3 "$NAS_SCRIPT" "$@" 2>&1); NAS_OUT_RC=$?
}

# Можно ли показать окно whiptail: настоящий терминал нормального размера и сама программа (при отсутствии ставится)
nas_ui_ok() {
    local rows cols
    [[ -t 0 && -t 1 && -t 2 && -n "$TERM" && "$TERM" != "dumb" ]] || return 1
    read -r rows cols < <(stty size 2>/dev/null)
    (( ${rows:-0} >= 16 && ${cols:-0} >= 40 )) || return 1
    command -v whiptail &>/dev/null && return 0
    echo "  Ставлю whiptail (окна для выбора папки)..."
    apt_install_tracked whiptail &>/dev/null
    command -v whiptail &>/dev/null
}

# Окно whiptail. Аргументы как у whiptail, ответ в UI_OUT. Возврат: 0 = выбрано, 1 = «Отмена», 255 = Esc или окно не открылось
nas_ui() {
    UI_OUT=$(LC_ALL=C.UTF-8 whiptail --title "Папка на флешке роутера" "$@" 3>&1 1>&2 2>&3)
}

# Проводник по флешке: стрелки и Enter. Результат в dir вызывающей функции.
# Возврат: 0 = выбрано, 1 = отмена, 2 = окно недоступно или закрыто по Esc (тогда выбор по номеру)
nas_browse_dir() {
    local path="${cur_dir:-/}" out rc rows cols w h lh items name i dirs msg="" where
    path="/${path#/}"; [[ "$path" != "/" ]] && path="${path%/}"
    while true; do
        echo "  Читаю папку ${path}..."
        if ! out=$(python3 "$NAS_SCRIPT" --dirs "$path" 2>&1); then
            # Корень не открылся: окно не поможет. Другая папка (её удалили, нет прав): возвращаемся в корень
            [[ "$path" == "/" ]] && { echo -e "  ${RED}${out}${NC}"; return 2; }
            msg="Папка ${path} не открылась, показываю корень."
            path="/"
            continue
        fi
        dirs=(); [[ -n "$out" ]] && mapfile -t dirs <<< "$out"
        items=(here "[ Класть файлы сюда ]")
        [[ "$path" != "/" ]] && items+=(up "[ Назад ]")
        for i in "${!dirs[@]}"; do items+=("$i" "  ${dirs[$i]}/"); done
        items+=(new "[ Создать здесь новую папку ]")

        read -r rows cols < <(stty size 2>/dev/null)
        w=$(( cols - 4 )); (( w > 70 )) && w=70
        lh=$(( ${#items[@]} / 2 )); (( lh > rows - 12 )) && lh=$(( rows - 12 ))
        h=$(( lh + 10 ))
        if [[ "$path" == "/" ]]; then where="прямо на флешке"; else where="$path"; fi
        nas_ui --notags --ok-button "Выбрать" --cancel-button "Отмена" \
            --menu "${msg:+$msg
}Вы здесь: ${where}
Стрелки - выбор, Enter - открыть" "$h" "$w" "$lh" "${items[@]}"
        rc=$?; msg=""
        (( rc == 1 )) && return 1
        (( rc == 0 )) || return 2
        case "$UI_OUT" in
            here) dir="$path"; return 0 ;;
            up)   path="${path%/*}"; path="${path:-/}" ;;
            new)
                nas_ui --ok-button "Создать" --cancel-button "Назад" \
                    --inputbox "Имя новой папки (${where}):" 10 "$w" "Torrents" || continue
                name="${UI_OUT#"${UI_OUT%%[![:space:]]*}"}"; name="${name%"${name##*[![:space:]]}"}"
                if [[ -z "$name" || "$name" == "." || "$name" == ".." || "$name" == *[\\/:*?\"\<\>\|]* ]]; then
                    msg="Такое имя не подходит: нужны символы кроме \\ / : * ? \" < > |"
                    continue
                fi
                dir="${path%/}/${name}"; return 0 ;;
            *) path="${path%/}/${dirs[$UI_OUT]}" ;;
        esac
    done
}

# Выбор папки: окно со стрелками, а если оно недоступно, список с номерами
nas_pick_dir() {
    local rc
    if nas_ui_ok; then
        nas_browse_dir; rc=$?
        (( rc == 1 )) && { echo "  Выбор папки отменён, настройка не закончена. Повторить: пункт 6 → 1."; return 1; }
        (( rc == 0 )) && { nas_show_dir; return 0; }
    fi
    nas_pick_dir_list "$1"
}

nas_show_dir() {
    if [[ "$dir" == "/" ]]; then
        echo -e "  Файлы будут класться: ${GREEN}прямо на флешку${NC}"
    else
        echo -e "  Файлы будут класться: ${GREEN}в папку ${dir#/} на флешке${NC}"
    fi
}

# Запасной вариант без окна: выбор по списку корня FTP (вывод --ls /). Результат в dir вызывающей функции.
nas_pick_dir_list() {
    local listing="$1" dirs=() nfiles i a def=0 defname
    mapfile -t dirs < <(echo "$listing" | awk '$1 ~ /^d/ { for (i = 0; i < 8; i++) sub(/^[^ ]+ +/, ""); print }' \
        | grep -vx 'System Volume Information')
    nfiles=$(echo "$listing" | grep -c '^-')
    echo
    nas_line
    echo -e "${YELLOW}   Куда класть файлы на флешке${NC}"
    nas_line
    echo "  Сейчас на флешке:"
    for i in "${!dirs[@]}"; do
        echo "    📁 ${dirs[$i]}"
    done
    (( nfiles > 0 )) && echo "    📄 файлов: ${nfiles}"
    (( ${#dirs[@]} + nfiles == 0 )) && echo "    (пусто)"
    echo
    echo "  Куда класть скачанное:"
    echo "    0) прямо на флешку, рядом с тем, что там уже лежит"
    for i in "${!dirs[@]}"; do
        echo "    $((i + 1))) в папку ${dirs[$i]}"
    done
    echo "    или впишите имя новой папки, например Torrents: скрипт создаст её на флешке"
    # Если в корне только одна папка и нет файлов, это сама флешка (доступ Full access): предлагаем её
    if (( ${#dirs[@]} == 1 && nfiles == 0 )); then def=1; fi
    defname="$def"
    if [[ -n "$cur_dir" ]]; then
        def="$cur_dir"
        if [[ "$cur_dir" == "/" ]]; then defname="0, прямо на флешку"; else defname="папка ${cur_dir#/}"; fi
    fi
    echo
    read -rp "  Номер или имя папки [Enter = ${defname}]: " a
    a="${a:-$def}"
    if [[ "$a" =~ ^[0-9]+$ ]]; then
        if (( a == 0 )); then
            dir="/"
        elif (( a >= 1 && a <= ${#dirs[@]} )); then
            dir="/${dirs[$((a - 1))]}"
        else
            echo -e "  ${RED}Нет такого номера.${NC}"; return 1
        fi
    else
        dir="$a"
        [[ "$dir" == /* ]] || dir="/$dir"
    fi
    nas_show_dir
}

# Пункт 6 → 1: пошаговая настройка роутера, подключение, проверка, категория «без NAS» и сигнал в qBittorrent
nas_setup() {
    nas_need_ready || return 1
    if ! systemctl is-active --quiet "$QB_SVC"; then
        echo -e "${RED}qBittorrent не запущен: запустите его (пункт 3 → 1) и повторите.${NC}"
        return 1
    fi
    local cur_host cur_port cur_user cur_dir cur_del a show=1
    cur_host=$(nas_get host); cur_port=$(nas_get port); cur_user=$(nas_get user)
    cur_dir=$(nas_get dir); cur_del=$(nas_get delete)
    echo
    nas_line
    echo -e "${YELLOW}   Отправка на NAS: настройка FRITZ!Box${NC}"
    nas_line
    echo "  Скачанные торренты будут сами уходить на флешку в роутере."
    echo "  Связь шифруется (FTPS): и пароль, и файлы."
    echo "  Дальше 5 шагов. В каждом: где в роутере, что включить, и там же ввод нужных данных."
    if nas_configured; then
        echo
        read -rp "  Показать инструкции для роутера? [y/N, Enter = N (только изменить данные)]: " a
        [[ "$a" == "y" || "$a" == "Y" ]] || show=0
    fi

    local host port user pass dir del pin since
    nas_wizard "$show" || return 1
    dir="${cur_dir:-/}"
    del="yes"; [[ "$cur_del" == "no" ]] && del="no"
    pin=$(nas_get pin)
    [[ "$host" != "$cur_host" || "$port" != "$cur_port" ]] && pin=""
    since=$(nas_get since); [[ "$since" =~ ^[0-9]+$ && "$since" != 0 ]] || since=$(date +%s)
    nas_save || return 1
    write_nas_sender "$NAS_SCRIPT"

    echo
    echo "  Подключаюсь к ${host}:${port} по FTPS..."
    nas_connect_check --ls / || return 1
    if (( NAS_OUT_RC != 0 )); then
        echo -e "  ${RED}❌ ${NAS_OUT}${NC}"
        echo "  Проверьте адрес, пароль, «Access from the internet allowed» (шаг 3) и шаг 5. Потом снова пункт 6 → 1."
        return 1
    fi
    echo -e "  ${GREEN}✅ Вход выполнен.${NC}"
    nas_pick_dir "$NAS_OUT" || return 1

    echo
    read -rp "  Удалять торрент и файлы с сервера после отправки? [Y/n, Enter = $([[ $del == yes ]] && echo 'Y (да)' || echo 'N (нет)')]: " a
    case "$a" in n|N) del=no ;; y|Y) del=yes ;; esac
    nas_save || return 1

    echo
    echo "  Проверяю запись в ${dir}..."
    nas_connect_check --test || return 1
    if (( NAS_OUT_RC != 0 )); then
        echo -e "  ${RED}❌ ${NAS_OUT}${NC}"
        echo "  Проверьте папку и права пользователя (шаг 3: Read and write access). Потом снова пункт 6 → 1."
        return 1
    fi
    echo -e "  ${GREEN}✅ Запись на роутер работает.${NC}"

    nas_setup_qb
    nas_tg_setup

    echo
    if nas_timer_on; then
        write_nas_units
        systemctl enable "$NAS_DONE_PATH" &>/dev/null
        systemctl restart "$NAS_TIMER" "$NAS_DONE_PATH" &>/dev/null
        echo -e "  ${GREEN}Автоотправка уже была включена, новые настройки применены.${NC}"
    else
        read -rp "  Включить автоотправку сейчас? [Y/n, Enter = Y (да)]: " a
        [[ "$a" == "n" || "$a" == "N" ]] || nas_enable
    fi
}

# Категория «без NAS» и сигнал «торрент скачан» в qBittorrent
nas_setup_qb() {
    local out a cur savepath
    echo
    nas_line
    echo -e "${YELLOW}   Что отправлять на роутер${NC}"
    nas_line
    out=$(python3 "$NAS_SCRIPT" --setup-qb 2>&1)
    [[ "$out" == *"CATEGORY=OK"* ]] || { echo -e "  ${RED}❌ Не удалось настроить qBittorrent:${NC} $out"; return 1; }
    if [[ "$out" == *"FINISH=CONFLICT:"* ]]; then
        cur=$(echo "$out" | sed -n 's/^FINISH=CONFLICT://p')
        echo -e "  ${YELLOW}В qBittorrent уже задана другая программа «после загрузки торрента»:${NC}"
        echo "    ${cur}"
        echo "  Если её заменить, отправка будет начинаться сразу. Если оставить, скрипт будет проверять каждые 2 минуты."
        read -rp "  Заменить? [y/N, Enter = N (нет, оставить)]: " a
        [[ "$a" == "y" || "$a" == "Y" ]] && python3 "$NAS_SCRIPT" --setup-qb --replace-finish &>/dev/null
        echo
    fi
    savepath=$(echo "$out" | sed -n 's/^SAVEPATH=//p')
    echo "  При добавлении торрента смотрите на поле «Категория»:"
    echo
    if [[ "$(nas_get delete)" == "yes" ]]; then
        nas_on "пусто или другая → скачается, уйдёт на роутер и удалится с сервера"
    else
        nas_on "пусто или другая → скачается и уйдёт на роутер (копия останется на сервере)"
    fi
    nas_off "${NAS_SKIP_CAT}          → останется на сервере"
    echo
    echo "  Передумали? Категорию можно поменять, пока торрент качается:"
    echo "    правая кнопка мыши по торренту → Категория"
    nas_note "Не удаляйте и не переименовывайте категорию «${NAS_SKIP_CAT}»: её торренты уйдут на роутер."
    echo
    [[ -n "$savepath" ]] && echo "  Папка загрузок qBittorrent: ${savepath}"
    echo "  Не трогаются: торренты, добавленные раньше, и свои из пункта 3 → 4."
}

# Настройки прежней версии (отправлялась категория nas): переводим при входе в меню, без вопросов
nas_upgrade() {
    nas_configured || return 0
    # Файл отправщика на сервере отличается от того, что в этом скрипте: ставим новый (настройки не меняются)
    local tmp fresh=0
    if [[ -f "$NAS_SCRIPT" ]] && tmp=$(mktemp "${NAS_SCRIPT}.XXXXXX"); then
        write_nas_sender "$tmp"
        if cmp -s "$tmp" "$NAS_SCRIPT"; then rm -f "$tmp"; else mv -f "$tmp" "$NAS_SCRIPT"; fresh=1; echo -e "\n${GREEN}✅ Программа отправки на NAS обновлена.${NC}"; fi
    fi
    # Меню бота: добавляем тем, у кого его ещё нет, и перезапускаем с новым кодом
    if [[ -n "$(nas_get tg_token)" ]] && { (( fresh )) || nas_bot_shared || ! systemctl is-active --quiet "$NAS_BOT_SVC"; }; then
        nas_bot_sync
    fi
    [[ -z "$(nas_get skip_category)" ]] || return 0
    systemctl is-active --quiet "$QB_SVC" || return 0
    echo -e "\nОбновляю настройки отправки на NAS до новой версии..."
    write_nas_sender "$NAS_SCRIPT"
    python3 "$NAS_SCRIPT" --setup-qb &>/dev/null
    if [[ -z "$(nas_get skip_category)" ]]; then
        echo -e "${RED}❌ Не получилось: qBittorrent не отвечает или не принял пароль (пункт 3 → 6).${NC}"
        return 1
    fi
    if nas_timer_on; then
        write_nas_units
        systemctl enable "$NAS_DONE_PATH" &>/dev/null
        systemctl restart "$NAS_TIMER" "$NAS_DONE_PATH" &>/dev/null
    fi
    echo -e "${GREEN}✅ Готово.${NC} Теперь на роутер уходят все новые торренты, кроме категории «${NAS_SKIP_CAT}»."
    echo "   Категория «nas» больше не нужна и удалена."
}

# ---------------------------------------------------------------- Telegram для отправки на NAS

# Сохраняет только поля Telegram в настройках (остальное не трогает): nas_set_tg ТОКЕН ЧАТ
nas_set_tg() {
    python3 -I -c 'import json,sys
p=sys.argv[1]; c=json.load(open(p,encoding="utf-8"))
c["tg_token"]=sys.argv[2]; c["tg_chat"]=sys.argv[3]
json.dump(c,open(p,"w",encoding="utf-8"),ensure_ascii=False)' "$NAS_CONF" "$1" "$2" && chmod 600 "$NAS_CONF"
}

# Имя бота по токену (пусто, если токен не подошёл)
nas_tg_botname() {
    curl -s --max-time 15 "https://api.telegram.org/bot$1/getMe" 2>/dev/null \
        | python3 -I -c 'import json,sys
try:
    d=json.load(sys.stdin); print(d["result"]["username"] if d.get("ok") else "")
except Exception: print("")' 2>/dev/null
}

# Боты, уже настроенные на этом сервере другими скриптами: строки «токен|чат|откуда»
nas_tg_found() {
    local f src tok chat seen=""
    for f in /etc/oracle-arm.conf:oracle.sh /etc/lampa-notify.conf:lampa.sh; do
        src="${f#*:}"; f="${f%%:*}"
        [[ -f "$f" ]] || continue
        tok=$(bash -c 'source "$1" 2>/dev/null; printf %s "$TG_TOKEN"' _ "$f")
        chat=$(bash -c 'source "$1" 2>/dev/null; printf %s "$TG_CHAT"' _ "$f")
        [[ -n "$tok" && -n "$chat" ]] || continue
        [[ " $seen " == *" $tok "* ]] && continue
        seen="$seen $tok"
        echo "${tok}|${chat}|${src}"
    done
}

# Новый бот через BotFather. Заполняет tok и chat вызывающей функции. Возврат 1 = отмена.
nas_tg_new_bot() {
    local info="" bot="" attempt ups _
    nas_line; echo -e "${YELLOW}   Telegram · шаг 1 из 2 · Новый бот${NC}"; nas_line
    echo "  1. В Telegram найдите @BotFather (с синей галочкой) → Start"
    echo "  2. Отправьте ему: /newbot"
    echo "  3. Имя бота: любое, например  Флешка роутера"
    echo "  4. Адрес бота: уникальный, в конце bot, например  vitalii_nas_bot"
    echo "  5. Он пришлёт токен вида  123456789:AAH-xxxxxxxx  → нажмите на него, он скопируется"
    echo
    nas_note "Токен никому не показывайте: с ним можно управлять ботом."
    nas_input
    for attempt in 1 2 3; do
        read -rp "    Токен бота [Enter = отмена]: " tok
        tok="${tok// /}"
        [[ -n "$tok" ]] || { echo "  Отменено."; return 1; }
        bot=$(nas_tg_botname "$tok")
        [[ -n "$bot" ]] && { echo -e "  ${GREEN}✅ Бот @${bot}${NC}"; break; }
        echo -e "  ${RED}Токен не подошёл (${attempt}/3). Скопируйте его целиком, вместе с двоеточием.${NC}"
        tok=""
    done
    [[ -n "$tok" ]] || return 1

    echo
    nas_line; echo -e "${YELLOW}   Telegram · шаг 2 из 2 · Напишите боту${NC}"; nas_line
    echo "  Бот не может написать первым, поэтому сначала пишете вы:"
    echo -e "  Откройте  ${GREEN}t.me/${bot}${NC}  → Start → отправьте любое сообщение, например: привет"
    nas_pause
    for attempt in 1 2 3; do
        ups=$(curl -s --max-time 15 "https://api.telegram.org/bot${tok}/getUpdates" 2>/dev/null)
        chat=$(printf '%s' "$ups" | python3 -I -c 'import json,sys
try:
    r=[u["message"]["chat"]["id"] for u in json.load(sys.stdin).get("result",[]) if "message" in u]
    print(r[-1] if r else "")
except Exception: print("")' 2>/dev/null)
        [[ -n "$chat" ]] && break
        echo -e "  ${YELLOW}Сообщение боту не найдено (${attempt}/3). Напишите именно @${bot}, не BotFather.${NC}"
        read -rp "  Напишите ещё раз и нажмите Enter (или введите chat id числом): " chat
        [[ "$chat" =~ ^-?[0-9]+$ ]] && break
        chat=""
    done
    [[ -n "$chat" ]] || { echo -e "  ${RED}Не удалось узнать chat id. Уведомления не включены.${NC}"; return 1; }
    return 0
}

# Настройка уведомлений (в конце пункта 6 → 1 и пункт 6 → 7)
nas_tg_setup() {
    nas_tg_dialog
    local rc=$?
    nas_configured || return $rc
    nas_bot_sync
    if nas_bot_shared; then
        nas_note "Это бот от Lampa, меню в нём занято Lampa. Чтобы было и меню отправки, подключите отдельного бота: пункт 6 → 7."
    elif [[ -n "$(nas_get tg_token)" ]]; then
        echo "  В боте есть меню: 📊 Статус и ⚙️ Настройки (включить или выключить уведомления, «Не беспокоить»)."
    fi
    return $rc
}

nas_tg_dialog() {
    nas_configured || { echo -e "${RED}Сначала настройте подключение: пункт 6 → 1.${NC}"; return 1; }
    [[ -f "$NAS_SCRIPT" ]] || write_nas_sender "$NAS_SCRIPT"
    local cur_tok cur_chat cur_bot a tok="" chat="" found=() i line
    cur_tok=$(nas_get tg_token); cur_chat=$(nas_get tg_chat)
    echo
    nas_line
    echo -e "${YELLOW}   Уведомления в Telegram${NC}"
    nas_line
    echo "  Бот напишет, когда торрент сохранится на флешке роутера,"
    echo "  и если отправка остановится (пароль, сертификат, роутер недоступен больше часа)."
    echo
    if [[ -n "$cur_tok" && -n "$cur_chat" ]]; then
        cur_bot=$(nas_tg_botname "$cur_tok")
        echo -e "  Сейчас: $(nas_tg_state), бот @${cur_bot:-?}"
        echo
        echo "  1) Оставить и отправить проверочное сообщение"
        echo "  2) Подключить другого бота"
        echo "  3) Выключить уведомления"
        read -rp "  Выберите [1-3, Enter = 1]: " a
        case "${a:-1}" in
            1) if [[ "$(python3 "$NAS_SCRIPT" --tg-test 2>/dev/null)" == "OK" ]]; then
                   echo -e "  ${GREEN}✅ Проверочное сообщение отправлено.${NC}"
               else
                   echo -e "  ${RED}❌ Не отправилось. Проверьте, что бот не заблокирован, или подключите другого (пункт 6 → 7).${NC}"
               fi
               return 0 ;;
            2) systemctl stop "$NAS_BOT_SVC" &>/dev/null ;;   # иначе служба меню перехватит сообщение новому боту, если он тот же
            3) nas_set_tg "" ""; echo -e "  ${GREEN}Уведомления выключены.${NC} Включить: пункт 6 → 7."; return 0 ;;
            *) echo "  Неверный выбор."; return 1 ;;
        esac
    else
        read -rp "  Включить уведомления? [Y/n, Enter = Y (да)]: " a
        [[ "$a" == "n" || "$a" == "N" ]] && { echo "  Пропущено. Включить позже: пункт 6 → 7."; return 0; }
    fi

    mapfile -t found < <(nas_tg_found)
    if (( ${#found[@]} )); then
        echo
        echo "  На сервере уже есть бот, можно взять его:"
        for i in "${!found[@]}"; do
            line="${found[$i]}"
            echo "  $((i + 1))) @$(nas_tg_botname "${line%%|*}") (из ${line##*|})"
        done
        echo "  $(( ${#found[@]} + 1 ))) Создать нового бота"
        read -rp "  Выберите [Enter = 1]: " a
        a="${a:-1}"
        if [[ "$a" =~ ^[0-9]+$ ]] && (( a >= 1 && a <= ${#found[@]} )); then
            line="${found[$((a - 1))]}"
            tok="${line%%|*}"; line="${line#*|}"; chat="${line%%|*}"
        fi
    fi
    if [[ -z "$tok" ]]; then
        echo
        nas_tg_new_bot || return 1
    fi

    rm -f "$NAS_BOT"   # подключён бот: выбор кнопок начинается с чистого листа
    nas_set_tg "$tok" "$chat" || { echo -e "  ${RED}❌ Не удалось сохранить настройки.${NC}"; return 1; }
    echo
    echo "  Отправляю проверочное сообщение..."
    if [[ "$(python3 "$NAS_SCRIPT" --tg-test 2>/dev/null)" != "OK" ]]; then
        echo -e "  ${RED}❌ Telegram не принял сообщение (чаще всего боту не нажали Start). Уведомления выключены.${NC}"
        echo "  Повторить: пункт 6 → 7."
        nas_set_tg "" ""
        return 1
    fi
    read -rp "  Сообщение пришло в Telegram? [Y/n, Enter = Y (да)]: " a
    if [[ "$a" == "n" || "$a" == "N" ]]; then
        nas_set_tg "" ""
        echo -e "  ${YELLOW}Уведомления выключены.${NC} Проверьте, что бот не заблокирован, и повторите: пункт 6 → 7."
        return 1
    fi
    echo -e "  ${GREEN}✅ Уведомления включены.${NC}"
}

# Включены ли уведомления (их можно выключить кнопкой в самом боте)
nas_tg_state() {
    if grep -q '"off": true' "$NAS_BOT" 2>/dev/null; then
        echo "${YELLOW}выключены в боте${NC} (включить: в боте ⚙️ Настройки)"
    else
        echo "${GREEN}включены${NC}"
    fi
}

nas_status() {
    echo -e "\n${YELLOW}=== Статус отправки на NAS ===${NC}"
    if ! nas_configured; then
        echo -e "${YELLOW}Не настроено. Настроить: пункт 6 → 1.${NC}"
        return
    fi
    echo "Роутер:      $(nas_get host):$(nas_get port), пользователь $(nas_get user)"
    echo "Папка:       $(nas_get dir)"
    echo "Отправляем:  все новые торренты, кроме категории «${NAS_SKIP_CAT}»"
    echo "Удалять с сервера после отправки: $(nas_get delete | sed 's/yes/да/; s/no/нет/')"
    if [[ -n "$(nas_get pin)" ]]; then echo "Сертификат:  по сохранённому отпечатку"; else echo "Сертификат:  обычная проверка"; fi
    if [[ -n "$(nas_get tg_token)" ]]; then echo -e "Telegram:    уведомления $(nas_tg_state)"; else echo "Telegram:    выключен (включить: пункт 6 → 7)"; fi
    if nas_timer_on; then
        echo -e "Автоотправка: ${GREEN}включена${NC}"
    else
        echo -e "Автоотправка: ${YELLOW}выключена${NC} (включить: пункт 6 → 2)"
    fi
    if [[ -f "$NAS_SCRIPT" ]] && systemctl is-active --quiet "$QB_SVC"; then
        local q; q=$(python3 "$NAS_SCRIPT" --queue 2>/dev/null)
        if [[ "$q" =~ ^[0-9]+$ ]]; then echo "Ждут отправки: ${q}"; else echo "Ждут отправки: узнать не удалось (проверьте логин qBittorrent)"; fi
    fi
    if [[ -f "$NAS_LOG" ]]; then
        echo "--- последние записи журнала ---"
        tail -n 8 "$NAS_LOG"
    fi
}

nas_run_now() {
    nas_configured || { echo -e "${RED}Сначала настройте подключение: пункт 6 → 1.${NC}"; return 1; }
    nas_need_ready || return 1
    [[ -f "$NAS_SCRIPT" ]] || write_nas_sender "$NAS_SCRIPT"
    echo -e "\n${YELLOW}=== Отправка на NAS сейчас ===${NC}"
    python3 "$NAS_SCRIPT" --force
    echo -e "${GREEN}Готово (если вывода нет, готовых торрентов нет).${NC}"
}

nas_log() {
    if [[ -f "$NAS_LOG" ]]; then tail -n 50 "$NAS_LOG"; else echo "Журнала пока нет."; fi
}

nas_remove_ask() {
    nas_present || { echo "Настроек отправки на NAS нет."; return; }
    yn "Удалить настройки, таймер и журнал отправки на NAS (торренты и файлы на роутере не затрагиваются)?" || { echo "Отменено."; return; }
    remove_nas
    echo -e "${GREEN}✅ Отправка на NAS удалена.${NC}"
}

nas_menu() {
    local c
    nas_upgrade
    while true; do
        echo -e "\n${YELLOW}=== Отправка на NAS (FRITZ!Box, FTPS) ===${NC}"
        echo "1. Настроить: пошаговая инструкция для роутера и подключение"
        if nas_timer_on; then
            echo "2. Выключить автоотправку"
        else
            echo "2. Включить автоотправку"
        fi
        echo "3. Статус (настройки, очередь, последние записи журнала)"
        echo "4. Отправить готовые торренты прямо сейчас"
        echo "5. Журнал отправки"
        echo "6. Удалить настройки отправки на NAS"
        echo "7. Уведомления в Telegram"
        echo "0. Назад"
        read -rp "Выберите [0-7]: " c || return
        case "$c" in
            1) nas_setup ;;
            2) if nas_timer_on; then nas_disable; else nas_enable; fi ;;
            3) nas_status ;;
            4) nas_run_now ;;
            5) nas_log ;;
            6) nas_remove_ask ;;
            7) nas_tg_setup ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

# ---------------------------------------------------------------- МЕНЮ

# Вопрос в конце полной установки: сразу настроить HTTPS (через ssl.sh, как пункт 3 → 7)
ask_https() {
    [[ "$(web_scheme)" == "https" ]] && return 0
    detect_port
    local a
    echo -e "\n${YELLOW}=== HTTPS для веб-интерфейса ===${NC}"
    echo "Нужен домен, который указывает на этот сервер, и открытый порт ${WEB_PORT}/tcp в Oracle Cloud (Security List / NSG)."
    read -rp "Настроить HTTPS сейчас? [Y/n, Enter = Y (да)]: " a
    if [[ "$a" == "n" || "$a" == "N" ]]; then
        echo "Пропущено. Настроить позже: пункт 3 → 7."
    else
        run_ssl_script
    fi
}

# Шапка: состояние qBittorrent, VPN и HTTPS и подсказка, что делать дальше
print_home() {
    local qb vpn https http="-" au nas hint tun prot dom
    detect_port
    if ! qb_installed; then
        qb="${YELLOW}не установлен${NC}"
    elif systemctl is-active --quiet "$QB_SVC"; then
        qb="${GREEN}работает${NC} (порт ${WEB_PORT})"
    else
        qb="${RED}остановлен${NC} (порт ${WEB_PORT})"
    fi
    if vpn_configured; then
        if wg show "$CONF_NAME" &>/dev/null; then tun="${GREEN}туннель активен${NC}"; else tun="${RED}туннель не активен${NC}"; fi
        if [[ -f "$DROPIN" ]]; then prot="${GREEN}защита включена${NC}"; else prot="${YELLOW}защита выключена (qBittorrent идёт напрямую)${NC}"; fi
        vpn="${VPN_LABEL:-$CONF_NAME} (${CONF_NAME})$(wg_shared && echo ', общий'): ${tun}, ${prot}"
    else
        vpn="${YELLOW}не настроен${NC}"
    fi
    if ! qb_installed; then
        https="-"
    elif [[ "$(web_scheme)" == "https" ]]; then
        dom=$(cat "${QB_CERT_DIR}/domain" 2>/dev/null)
        https=$(pretty_url qbit); https="${GREEN}включён${NC} (${https:-https://${dom:-домен}:${WEB_PORT}})"
    else
        https="${YELLOW}выключен${NC} (включить: пункт 3 → 7)"
        http_open && https="${YELLOW}выключен на время входа по http://${NC}"
        http_open && [[ -n "$(pretty_url qbit)" ]] && https="${GREEN}включён${NC} ($(pretty_url qbit))"
    fi
    if qb_installed; then
        if [[ "$(web_scheme)" == https ]]; then http="${GREEN}закрыт${NC} (открыть: пункт 3 → 10)"
        elif http_open; then http="${YELLOW}открыт${NC} (порт ${WEB_PORT}, без шифрования; закрыть: пункт 3 → 10)"
        else http="${YELLOW}открыт${NC} (порт ${WEB_PORT}; закроется сам, когда включите HTTPS)"; fi
    fi
    if ! qb_installed; then
        au="-"
    elif autoupdate_present; then
        au="${GREEN}включено${NC} (ежедневно в 2:40 по времени сервера)"
    else
        au="${YELLOW}выключено${NC} (включить: пункт 3 → 9)"
    fi
    if ! nas_present; then
        nas="${YELLOW}не настроена${NC} (настроить: пункт 6 → 1)"
    elif nas_timer_on; then
        nas="${GREEN}включена${NC} (все новые торренты, кроме «${NAS_SKIP_CAT}» → $(nas_get host))"
    else
        nas="${YELLOW}выключена${NC} (включить: пункт 6 → 2)"
    fi
    if ! qb_installed; then
        hint="пункт 1 (установка)."
    elif ! vpn_configured; then
        hint="пункт 2 → 1 (добавить VPN-конфиг), затем пункт 2 → 2 (включить защиту)."
    elif [[ ! -f "$DROPIN" ]]; then
        hint="пункт 2 → 2 (включить защиту: qBittorrent только через VPN)."
    elif ! wg show "$CONF_NAME" &>/dev/null; then
        hint="туннель не активен: пункт 4 (проверка безопасности)."
    else
        hint="всё настроено, проверить безопасность можно в пункте 4."
    fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   qBittorrent + WireGuard VPN (Oracle)${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "qBittorrent:    ${qb}"
    echo -e "VPN:            ${vpn}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Автообновление: ${au}"
    echo -e "Отправка на NAS: ${nas}"
    echo -e "Следующий шаг:  ${hint}"
    echo -e "${YELLOW}==================================================${NC}"
}

# Статус VPN: интерфейс, рукопожатие, привязка и внешние IP
check_vpn() {
    echo -e "\n${YELLOW}=== Статус VPN${VPN_LABEL:+ (${VPN_LABEL})} ===${NC}"
    if ! vpn_configured; then
        echo -e "${YELLOW}VPN не настроен. Подключить: пункт 2 → 1.${NC}"
        return
    fi
    if wg show "$CONF_NAME" &>/dev/null; then
        wg show "$CONF_NAME" | head -n 12
        if [[ -f "$DROPIN" ]]; then
            echo -e "\nЗащита (привязка qBittorrent к VPN): ${GREEN}включена${NC}"
        else
            echo -e "\nЗащита (привязка qBittorrent к VPN): ${YELLOW}выключена, включить: пункт 2 → 2${NC}"
        fi
        echo -e "--- Тест IP-адресов ---"
        local main_ip vpn_ip
        main_ip=$(get_ip)
        vpn_ip=$(get_ip runuser -u "$QB_USER" --)
        echo -e "Прямой IP сервера (Oracle/SSH):         ${GREEN}${main_ip:-не доступен}${NC}"
        echo -e "IP qBittorrent (через ${VPN_LABEL:-VPN}):  ${GREEN}${vpn_ip:-не доступен}${NC}"
    else
        echo -e "${RED}❌ Интерфейс ${CONF_NAME} не активен! Пункт 4 (проверка безопасности) предложит исправить.${NC}"
    fi
}

# Запуск, остановка и перезапуск службы qBittorrent (привязка к VPN и настройки при этом сохраняются)
qb_need_installed() {
    qb_installed && return 0
    echo -e "${RED}qBittorrent не установлен. Установка: пункт 1.${NC}"
    return 1
}
qb_start() {
    qb_need_installed || return
    systemctl start "$QB_SVC"
    sleep 1
    if systemctl is-active --quiet "$QB_SVC"; then
        if wait_for_web; then
            echo -e "${GREEN}✅ qBittorrent запущен, веб-интерфейс отвечает.${NC}"
        else
            echo -e "${YELLOW}⚠️ Служба запущена, но веб-интерфейс пока не ответил. Проверьте позже: пункт 3 → 3.${NC}"
        fi
    else
        echo -e "${RED}❌ qBittorrent не запустился. Смотрите: journalctl -u ${QB_SVC} -n 30${NC}"
    fi
}
qb_stop() {
    qb_need_installed || return
    systemctl stop "$QB_SVC"
    echo -e "${GREEN}✅ qBittorrent остановлен (до следующего запуска или перезагрузки сервера он не работает).${NC}"
}
qb_restart() {
    qb_need_installed || return
    systemctl restart "$QB_SVC"
    sleep 1
    if systemctl is-active --quiet "$QB_SVC"; then
        if wait_for_web; then
            echo -e "${GREEN}✅ qBittorrent перезапущен, веб-интерфейс отвечает.${NC}"
        else
            echo -e "${YELLOW}⚠️ Служба перезапущена, но веб-интерфейс пока не ответил. Проверьте позже: пункт 3 → 3.${NC}"
        fi
    else
        echo -e "${RED}❌ qBittorrent не запустился после перезапуска. Смотрите: journalctl -u ${QB_SVC} -n 30${NC}"
    fi
}

# Пункт 7: расширение «Торрент на сервер» для Chrome (ставится на компьютер, на сервере ничего не меняет)
chrome_ext_info() {
    echo
    nas_line
    echo -e "${YELLOW}   Расширение для Chrome «Торрент на сервер»${NC}"
    nas_line
    echo "  Правая кнопка мыши по magnet-ссылке или торрент-файлу на любом сайте,"
    echo "  и торрент сразу на сервере: с запуском или без, на роутер или «${NAS_SKIP_CAT}»."
    echo
    echo "  Скачать (откройте на компьютере):"
    echo -e "  ${GREEN}${CHROME_EXT_URL}${NC}"
    echo
    echo -e "${YELLOW}  Установка${NC}"
    echo "    1. Распакуйте архив в постоянное место, например в «Документы»."
    echo "       Папку потом не удаляйте и не переносите: Chrome запускает расширение из неё."
    echo -e "    2. Откройте в Chrome  ${GREEN}chrome://extensions${NC}  и справа вверху включите «Режим разработчика»."
    echo "    3. Нажмите «Загрузить распакованное расширение» и выберите папку torrent-na-server."
    echo "    4. Откроются настройки: введите адрес, логин и пароль qBittorrent (они ниже)."
    echo "    5. Нажмите «Проверить и сохранить» и разрешите доступ к серверу."
    echo
    echo -e "${YELLOW}  Как пользоваться${NC}"
    echo "    Правая кнопка мыши по ссылке → «Торрент на сервер» → нужный вариант."
    echo "    Нажмите на значок расширения: видно, что скачивается и что передаётся на роутер."
    echo
    echo -e "${YELLOW}  Как обновить${NC}"
    echo "    1. Скачайте архив по той же ссылке и распакуйте в ту же папку с заменой файлов."
    echo "    2. На странице chrome://extensions нажмите у расширения круглую стрелку."
    echo "       Адрес и пароль сохранятся."
    echo
    nas_note "Только для компьютера: в Chrome на телефоне расширения не работают."
    nas_note "Пароль хранится в Chrome без шифрования: на чужой компьютер не ставьте."
    if qb_installed; then
        [[ "$(web_scheme)" == "https" ]] || nas_note "HTTPS выключен: пароль пойдёт по сети открытым текстом. Включить: пункт 3 → 7."
        show_address
    fi
}

install_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== Установка ===${NC}"
        echo "1. Полная установка (VPN + защита + qBittorrent)"
        echo "2. Только qBittorrent (без VPN)"
        echo "0. Назад"
        read -rp "Выберите [0-2]: " c || return
        case "$c" in
            1) setup_full && { ask_https; check_safety; } ;;
            2) setup_qbit_only ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

vpn_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== VPN (WireGuard) ===${NC}"
        echo "1. Добавить или сменить VPN-конфиг WireGuard (общий туннель или свой конфиг)"
        echo "2. Включить защиту: qBittorrent только через VPN (если VPN упадёт, сети у него не будет)"
        echo "3. Выключить защиту: qBittorrent напрямую, без VPN"
        echo "4. Статус VPN (интерфейс и IP)"
        echo "0. Назад"
        read -rp "Выберите [0-4]: " c || return
        case "$c" in
            1) setup_vpn ;;
            2) fix_qbit_binding ;;
            3) revert_routing ;;
            4) check_vpn ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

qbit_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== qBittorrent ===${NC}"
        if systemctl is-active --quiet "$QB_SVC"; then
            echo "1. Остановить qBittorrent"
        else
            echo "1. Запустить qBittorrent"
        fi
        echo "2. Перезапустить qBittorrent"
        echo "3. Статус qBittorrent (служба, веб-интерфейс, HTTPS, VPN)"
        echo "4. Создать торрент из файла/папки и начать раздачу"
        echo "5. Показать адрес и логин веб-интерфейса"
        echo "6. Сменить логин/пароль веб-интерфейса"
        echo "7. Сертификат HTTPS: перейти в скрипт ssl.sh (выпуск и установка)"
        echo "8. Обновить qBittorrent сейчас (проверить новую версию и установить)"
        if autoupdate_present; then
            echo "9. Выключить автообновление qBittorrent (сейчас: каждую ночь в 2:40 по времени сервера)"
        else
            echo "9. Включить автообновление qBittorrent (каждую ночь в 2:40 по времени сервера)"
        fi
        if [[ "$(web_scheme)" == https ]]; then echo "10. Вход по http://: закрыт (открыть, если HTTPS сломался)"
        elif http_open; then echo "10. Вход по http://: открыт (закрыть)"
        else echo "10. Вход по http://: открыт (закроется сам, когда включите HTTPS)"; fi
        echo "0. Назад"
        read -rp "Выберите [0-10]: " c || return
        case "$c" in
            1) if systemctl is-active --quiet "$QB_SVC"; then qb_stop; else qb_start; fi ;;
            2) qb_restart ;;
            3) check_status ;;
            4) create_torrent ;;
            5) show_address ;;
            6) change_password ;;
            7) run_ssl_script ;;
            8) run_update_now ;;
            9) if autoupdate_present; then disable_autoupdate; else enable_autoupdate; fi ;;
            10) toggle_http ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

safety_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== Проверка безопасности ===${NC}"
        echo "1. Проверка безопасности (маршруты, IP, привязка; при проблемах предложит исправить)"
        echo "2. Принудительно пересоздать правила и привязку (если проверка не помогла)"
        echo "0. Назад"
        read -rp "Выберите [0-2]: " c || return
        case "$c" in
            1) check_safety ;;
            2) auto_fix ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

while true; do
    print_home
    echo "1. Установка (полная или только qBittorrent)"
    echo "2. VPN (WireGuard: конфиг, защита, статус)"
    echo "3. qBittorrent (запуск, торренты, доступ, HTTPS, обновление)"
    echo "4. Проверка безопасности"
    echo "5. Удаление (вернуть систему к состоянию до установки)"
    echo "6. Отправка на NAS (FRITZ!Box, FTPS): готовые торренты на флешку в роутере"
    echo "7. Расширение для Chrome: добавлять торренты правой кнопкой мыши"
    echo "0. Выход"
    read -rp "Выберите действие [0-7]: " choice || exit 0

    case $choice in
        1) install_menu ;;
        2) vpn_menu ;;
        3) qbit_menu ;;
        4) safety_menu ;;
        5) uninstall_menu ;;
        6) nas_menu ;;
        7) chrome_ext_info ;;
        0) echo "Выход."; exit 0 ;;
        *) echo -e "${RED}Неверный пункт меню.${NC}" ;;
    esac
done
