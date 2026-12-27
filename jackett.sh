#!/bin/bash
# =====================================================================
#  Jackett: установка, настройка и удаление (Ubuntu, x86_64 и ARM64)
#  Запуск:  sudo bash jackett.sh
#
#  Что делает:
#    - ставит последнюю версию Jackett в /opt/Jackett и службу jackett.service;
#    - служба работает НЕ от root, а от обычного пользователя (ubuntu), конфиг в ~/.config/Jackett;
#    - включает External access и Allow CORS, задаёт API key (свой или случайный) и пароль панели;
#    - открывает порт 9117 в UFW;
#    - HTTPS включает скрипт ssl.sh (пункт 1 или 2): Jackett сам HTTPS не умеет, поэтому ssl.sh ставит перед ним
#      nginx (порт 9118) и закрывает обычный HTTP снаружи; этот скрипт такой режим понимает и не ломает;
#      пункт 2 → 6 меню скачивает ssl.sh и запускает его, после выхода из него вы возвращаетесь сюда;
#      последним шагом полной установки скрипт сам предлагает включить HTTPS (Enter = да, n = позже);
#    - ставит Byparr (или FlareSolverr, на выбор; в Docker, только на localhost) для трекеров с защитой Cloudflare
#      и подключает его к Jackett (лечит ошибку "Challenge detected but FlareSolverr is not configured");
#      при нехватке памяти предлагает создать swap-файл;
#    - каждую ночь обновляет Byparr/FlareSolverr (таймер jackett-solver-update); если новая версия хуже, возвращает
#      прежнюю (включается само, выключить: пункт 4 → 4);
#    - сохраняет и восстанавливает папку Indexers;
#    - добавляет индексер «RuTor (Lampa)»: у rutor нет категорий, и Lampa (она ищет по категориям Фильмы/Сериалы)
#      не видит его раздач; свой вариант описания rutor даёт им категории (добавляется при установке);
#    - каждые 45 минут сам опрашивает трекеры в фоне (таймер jackett-warmup), чтобы в Lampa работал режим
#      «Опрашивать трекеры: Только доступные» и сломанный трекер не тормозил поиск (пункт 2 → 7);
#    - удаляет всё и возвращает систему к состоянию до установки.
#
#  Логины и пароли трекеров в скрипте НЕ хранятся: их вводят в веб-интерфейсе Jackett
#  (или они приезжают вместе с папкой Indexers при восстановлении).
# =====================================================================

export DEBIAN_FRONTEND=noninteractive

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Запустите от root: sudo bash $0${NC}"
    exit 1
fi

APP_DIR="/opt/Jackett"
SVC="jackett"
UNIT="/etc/systemd/system/jackett.service"
STATE_FILE="/etc/jackett-setup.state"
DEFAULT_PORT=9117
SSL_SCRIPT_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/ssl.sh"   # пункт 2 → 6 меню

# --- Учёт того, что создал скрипт (нужен для полного удаления) ---
JK_USER=""          # пользователь, от которого работает Jackett
USER_CREATED=""     # 1, если пользователя создал скрипт
FS_CONTAINER=""     # 1, если контейнер FlareSolverr создал скрипт
FS_IMAGE_NEW=""     # 1, если образ FlareSolverr скачал скрипт (его не было в Docker до этого)
PKGS_ADDED=""       # пакеты, которых не было до установки
UFW_RULE=""         # правило UFW, добавленное скриптом (например "allow 9117/tcp")
FS_ENGINE=""        # flaresolverr | byparr (пусто = ещё не выбран, тогда byparr)
SWAP_CREATED=""     # путь к swap-файлу, который создал скрипт (пусто, если swap создан не им)

WARMUP_OFF=""       # 1, если фоновую проверку трекеров выключили в меню (тогда переустановка её не включает)
FSU_OFF=""          # 1, если автообновление обходчика выключили в меню (тогда скрипт сам его не включает)

load_state() { [[ -f "$STATE_FILE" ]] && source "$STATE_FILE"; }
save_state() {
    {
        echo "JK_USER=$(printf '%q' "$JK_USER")"
        echo "USER_CREATED=$(printf '%q' "$USER_CREATED")"
        echo "PKGS_ADDED=$(printf '%q' "$PKGS_ADDED")"
        echo "UFW_RULE=$(printf '%q' "$UFW_RULE")"
        echo "FS_CONTAINER=$(printf '%q' "$FS_CONTAINER")"
        echo "FS_IMAGE_NEW=$(printf '%q' "$FS_IMAGE_NEW")"
        echo "SWAP_CREATED=$(printf '%q' "$SWAP_CREATED")"
        echo "FS_ENGINE=$(printf '%q' "$FS_ENGINE")"
        echo "WARMUP_OFF=$(printf '%q' "$WARMUP_OFF")"
        echo "FSU_OFF=$(printf '%q' "$FSU_OFF")"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}
load_state

# ---------------------------------------------------------------- ВСПОМОГАТЕЛЬНОЕ

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

apt_install_tracked() {
    local pkg newly=()
    for pkg in "$@"; do pkg_installed "$pkg" || newly+=("$pkg"); done
    apt-get update && apt-get install -y "$@" || return 1
    for pkg in "${newly[@]}"; do
        if pkg_installed "$pkg" && [[ " $PKGS_ADDED " != *" $pkg "* ]]; then
            PKGS_ADDED="${PKGS_ADDED:+$PKGS_ADDED }$pkg"
        fi
    done
    save_state
}

yn() { local a; read -rp "$1 (y/n): " a; [[ "$a" == "y" || "$a" == "Y" ]]; }

installed() { [[ -d "$APP_DIR" || -f "$UNIT" ]]; }

user_home() { getent passwd "$1" | cut -d: -f6; }

cfg_dir() { echo "$(user_home "$JK_USER")/.config/Jackett"; }
cfg_file() { echo "$(cfg_dir)/ServerConfig.json"; }

get_port() {
    local p=""
    [[ -f "$(cfg_file)" ]] && p=$(jq -r '.Port // empty' "$(cfg_file)" 2>/dev/null)
    echo "${p:-$DEFAULT_PORT}"
}

# HTTPS для Jackett включает ssl.sh: Jackett сам HTTPS не умеет, поэтому ssl.sh ставит перед ним nginx
# (HTTPS на порту 9118 -> Jackett на 127.0.0.1:9117) и закрывает обычный HTTP снаружи.
TLS_DIR="/etc/jackett-cert"
TLS_UNIT="/etc/systemd/system/jackett-tls.service"
https_active() { [[ -f "${TLS_DIR}/domain" && -f "$TLS_UNIT" ]]; }
https_url() {
    local tp
    # Адрес без порта, если его включил ssl.sh (служба web-names)
    if grep -qxs jackett /etc/web-names/names; then echo "https://jackett.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; return; fi
    tp=$(awk '$1=="listen"{print $2; exit}' "${TLS_DIR}/nginx.conf" 2>/dev/null)
    [[ -n "$tp" ]] || tp=$(awk '$1=="accept"{print $3; exit}' "${TLS_DIR}/stunnel.conf" 2>/dev/null)   # прежняя версия, до nginx
    echo "https://$(cat "${TLS_DIR}/domain" 2>/dev/null):${tp:-9118}"
}

# Вход по http:// при включённом HTTPS: открыт, если Jackett принимает подключения снаружи (External access)
http_open() { [[ "$(jq -r '.AllowExternal' "$(cfg_file)" 2>/dev/null)" == "true" ]]; }

get_ip() {
    local ip svc
    for svc in https://icanhazip.com https://api.ipify.org https://ifconfig.me; do
        ip=$(curl -4 -s --max-time 5 "$svc" 2>/dev/null | tr -d '[:space:]')
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return; }
    done
    echo "IP_СЕРВЕРА"
}

# Правка ServerConfig.json: передаются аргументы jq (фильтр и --arg ...)
edit_config() {
    local cfg tmp
    cfg=$(cfg_file)
    tmp=$(mktemp) || return 1
    if jq "$@" "$cfg" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        cat "$tmp" > "$cfg"      # cat сохраняет владельца и права файла
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    echo -e "${RED}Не удалось изменить ${cfg} (файл повреждён?).${NC}"
    return 1
}

wait_for_config() {
    local i
    echo -n "Жду первого запуска Jackett (создаётся конфиг)"
    for i in $(seq 1 45); do
        [[ -s "$(cfg_file)" ]] && { echo; return 0; }
        echo -n "."; sleep 1
    done
    echo
    return 1
}

gen_api_key() { tr -dc 'a-z0-9' < /dev/urandom | head -c 32; }

# ---------------------------------------------------------------- ПОЛЬЗОВАТЕЛЬ

choose_user() {
    # Уже выбранный при прошлой установке пользователь
    if [[ -n "$JK_USER" ]] && id -u "$JK_USER" &>/dev/null; then return 0; fi

    local candidate=""
    if [[ -n "$SUDO_USER" && "$SUDO_USER" != "root" ]]; then
        candidate="$SUDO_USER"
    elif id -u ubuntu &>/dev/null; then
        candidate="ubuntu"
    fi

    # Без вопросов: ubuntu (или тот, кто вызвал sudo); если таких нет, создаётся пользователь jackett
    JK_USER="${candidate:-jackett}"
    echo "Служба Jackett будет работать от пользователя: ${JK_USER}"

    if ! id -u "$JK_USER" &>/dev/null; then
        echo "Пользователя ${JK_USER} нет, создаю (с домашней папкой, без пароля)."
        useradd -m -s /bin/bash "$JK_USER" || { JK_USER=""; return 1; }
        USER_CREATED=1
    fi
    save_state
}

# ---------------------------------------------------------------- UFW

open_port() {
    local port="$1" rule="allow ${port}/tcp"
    command -v ufw &>/dev/null || { echo -e "${YELLOW}ufw не установлен, порт не открываю.${NC}"; return; }
    # Запоминаем правило, только если его раньше не было
    if ! ufw show added 2>/dev/null | grep -qxF "ufw ${rule}"; then
        UFW_RULE="$rule"
        save_state
    fi
    ufw allow "${port}/tcp"
}

# ---------------------------------------------------------------- УСТАНОВКА

latest_tag() {
    local url
    url=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/Jackett/Jackett/releases/latest 2>/dev/null)
    echo "${url##*/}"
}

install_jackett() {
    echo -e "\n${YELLOW}📦 [УСТАНОВКА JACKETT]${NC}"

    local arch file
    case "$(uname -m)" in
        x86_64)  file="Jackett.Binaries.LinuxAMDx64.tar.gz" ;;
        aarch64) file="Jackett.Binaries.LinuxARM64.tar.gz" ;;
        *) echo -e "${RED}Архитектура $(uname -m) не поддерживается этим скриптом.${NC}"; return 1 ;;
    esac

    if installed; then
        echo -e "${YELLOW}Jackett уже установлен.${NC} Переустановка обновит программу, настройки и Indexers сохранятся."
        yn "Продолжить?" || return
    fi

    choose_user || return 1
    apt_install_tracked curl jq tar ufw || return 1

    local tag
    tag=$(latest_tag)
    if [[ -z "$tag" || "$tag" == "latest" ]]; then
        echo -e "${RED}Не удалось узнать последнюю версию на GitHub.${NC}"
        return 1
    fi
    echo "Последняя версия: ${tag}"

    local tmp
    tmp=$(mktemp -d) || return 1
    echo "Скачиваю ${file}..."
    if ! curl -fL --retry 3 -o "${tmp}/${file}" "https://github.com/Jackett/Jackett/releases/download/${tag}/${file}"; then
        echo -e "${RED}Не удалось скачать архив.${NC}"; rm -rf "$tmp"; return 1
    fi
    if ! tar -tzf "${tmp}/${file}" &>/dev/null; then
        echo -e "${RED}Архив повреждён.${NC}"; rm -rf "$tmp"; return 1
    fi

    systemctl stop "$SVC" 2>/dev/null
    rm -rf "$APP_DIR"
    tar -xzf "${tmp}/${file}" -C /opt || { echo -e "${RED}Не удалось распаковать.${NC}"; rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"

    if [[ ! -x "${APP_DIR}/jackett" ]]; then
        echo -e "${RED}После распаковки нет ${APP_DIR}/jackett.${NC}"
        return 1
    fi

    # Установщик Jackett берёт пользователя службы из владельца файлов
    chown -R "${JK_USER}:${JK_USER}" "$APP_DIR"
    ( cd "$APP_DIR" && ./install_service_systemd.sh ) || { echo -e "${RED}install_service_systemd.sh завершился с ошибкой.${NC}"; return 1; }

    if ! wait_for_config; then
        echo -e "${RED}Конфиг не появился. Смотрите: journalctl -u ${SVC} -n 50${NC}"
        return 1
    fi

    configure_basic || echo -e "${YELLOW}Настройку можно повторить позже: пункт 2 → 4.${NC}"
    if https_active; then
        echo -e "${YELLOW}HTTPS уже включён (ssl.sh): обычный порт Jackett снаружи закрыт, в UFW его не открываю.${NC}"
    else
        open_port "$(get_port)"
    fi
    install_flaresolverr auto || echo -e "${YELLOW}${FS_LABEL} не установлен. Повторить можно позже: пункт 4 → 1.${NC}"
    fix_rutor_lampa || echo -e "${YELLOW}«${RL_NAME}» не добавлен. Повторить можно, запустив установку (пункт 1) ещё раз: настройки Jackett сохранятся.${NC}"
    offer_https
    if [[ -n "$WARMUP_OFF" ]]; then
        echo -e "${YELLOW}Фоновая проверка трекеров выключена вами раньше, не включаю. Включить: пункт 2 → 7.${NC}"
    else
        warmup_enable || echo -e "${YELLOW}Фоновая проверка трекеров не включена. Повторить: пункт 2 → 7.${NC}"
    fi
    show_summary
}

# ---------------------------------------------------------------- НАСТРОЙКА

# Хеш пароля панели Jackett: SHA-512 от (пароль + API key) в кодировке UTF-16LE, hex в нижнем регистре.
# Поэтому при смене API key пароль нужно задавать заново (скрипт всегда спрашивает оба).
hash_admin_password() {
    printf '%s' "${1}${2}" | iconv -f UTF-8 -t UTF-16LE | sha512sum | cut -d' ' -f1
}

ask_api_key() {
    local in
    while true; do
        read -rp "API key: свой (8-64 символа a-z, A-Z, 0-9) или Enter, чтобы сгенерировать: " in
        if [[ -z "$in" ]]; then
            API_KEY=$(gen_api_key)
            return
        elif (( ${#in} < 8 )); then
            echo -e "${RED}Слишком короткий: ${#in} симв., нужно минимум 8. Попробуйте ещё раз.${NC}"
        elif (( ${#in} > 64 )); then
            echo -e "${RED}Слишком длинный: ${#in} симв., максимум 64. Попробуйте ещё раз.${NC}"
        elif [[ ! "$in" =~ ^[A-Za-z0-9]+$ ]]; then
            echo -e "${RED}Допустимы только латинские буквы и цифры (без пробелов и символов). Попробуйте ещё раз.${NC}"
        else
            API_KEY="$in"
            return
        fi
    done
}

ask_admin_password() {
    local p1
    while true; do
        read -rp "Пароль для входа в панель Jackett (минимум 8 символов): " p1
        if (( ${#p1} < 8 )); then
            echo -e "${RED}Слишком короткий: ${#p1} симв., нужно минимум 8. Попробуйте ещё раз.${NC}"
            continue
        fi
        ADMIN_PASSWORD="$p1"
        return
    done
}

# Проверка: после установки пароля без входа панель закрыта, а с паролем открывается.
verify_login() {
    local pw="$1" port jar code_anon code_auth i
    port=$(get_port)
    jar=$(mktemp)
    for i in $(seq 1 30); do
        curl -s -o /dev/null --max-time 3 "http://127.0.0.1:${port}/UI/Dashboard" && break
        sleep 1
    done
    code_anon=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://127.0.0.1:${port}/UI/Dashboard")
    curl -s -o /dev/null --max-time 8 -c "$jar" --data-urlencode "password=${pw}" "http://127.0.0.1:${port}/UI/Dashboard"
    code_auth=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -b "$jar" "http://127.0.0.1:${port}/UI/Dashboard")
    rm -f "$jar"
    if [[ "$code_anon" != "200" && "$code_auth" == "200" ]]; then
        echo -e "${GREEN}✅ Проверка входа: без пароля панель закрыта, с паролем открывается.${NC}"
        return 0
    fi
    echo -e "${YELLOW}⚠️ Автопроверка входа не подтвердилась (без пароля: ${code_anon}, с паролем: ${code_auth}).${NC}"
    echo "   Откройте панель в браузере и войдите. Если пароль не подошёл, запустите пункт 2 → 4 ещё раз:"
    echo "   он перезапишет API key и пароль, заблокироваться насовсем нельзя."
    return 1
}

# Задаёт API key, пароль панели, External access и CORS одним действием.
configure_basic() {
    local key pw hash ext=true
    installed || { echo -e "${RED}Jackett не установлен.${NC}"; return 1; }
    [[ -f "$(cfg_file)" ]] || { echo -e "${RED}Нет $(cfg_file). Запустите службу один раз.${NC}"; return 1; }
    https_active && ! http_open && ext=false     # вход по http:// закрыт: таким и остаётся

    echo -e "\n${YELLOW}⚙️ [НАСТРОЙКА] API key, пароль панели, External access, Allow CORS${NC}"
    ask_api_key;        key="$API_KEY"
    ask_admin_password; pw="$ADMIN_PASSWORD"
    hash=$(hash_admin_password "$pw" "$key")

    systemctl stop "$SVC" 2>/dev/null
    edit_config --arg k "$key" --arg h "$hash" --argjson e "$ext" \
        '.APIKey=$k | .AdminPassword=$h | .AllowExternal=$e | .AllowCORS=true' \
        || { systemctl start "$SVC"; return 1; }
    systemctl start "$SVC"

    echo -e "${GREEN}✅ Готово.${NC}"
    echo "   API key:         ${key}"
    echo "   Пароль панели:   задан"
    if [[ "$ext" == "true" ]]; then
        echo "   External access: включён, Allow CORS: включён."
        echo "   (если потом включить HTTPS, ssl.sh выключит External access и закроет порт ${DEFAULT_PORT} снаружи: так и задумано)"
    else
        echo "   External access: выключен (вход снаружи только по HTTPS: $(https_url)), Allow CORS: включён."
    fi
    verify_login "$pw"
    unset ADMIN_PASSWORD pw
}

show_summary() {
    local ip port
    ip=$(get_ip); port=$(get_port)
    sleep 2
    echo
    echo -e "${GREEN}✅ Jackett установлен.${NC} Служба: $(systemctl is-active "$SVC")"
    if https_active; then
        echo "   Адрес:   $(https_url)  (HTTPS включён$(http_open || echo ", обычный HTTP снаружи закрыт"))"
    else
        echo "   Адрес:   http://${ip}:${port}"
    fi
    echo "   Конфиг:  $(cfg_file)"
    # Итоговые настройки читаются заново: шаг HTTPS (ssl.sh) мог их изменить после настройки в начале установки
    local cfg ext bind cors ufwp
    cfg=$(cfg_file)
    ext=$(jq -r '.AllowExternal' "$cfg" 2>/dev/null)
    bind=$(jq -r '.LocalBindAddress // empty' "$cfg" 2>/dev/null)
    cors=$(jq -r '.AllowCORS' "$cfg" 2>/dev/null)
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -qE "^${port}(/tcp)?[[:space:]].*ALLOW"; then ufwp="открыт"; else ufwp="закрыт"; fi
    echo
    echo "   Итоговые настройки (после всех шагов установки):"
    if [[ "$ext" == "true" ]]; then
        echo "   External access: включён, Allow CORS: $([[ "$cors" == "true" ]] && echo включён || echo выключен)"
    else
        echo "   External access: выключен${bind:+ (Jackett слушает только ${bind})}, Allow CORS: $([[ "$cors" == "true" ]] && echo включён || echo выключен)"
    fi
    echo "   Порт ${port} в UFW: ${ufwp}"
    if https_active && [[ "$ext" != "true" ]]; then
        echo "   Снаружи Jackett доступен только по HTTPS; программы на самом сервере ходят на http://127.0.0.1:${port}."
    fi
    echo
    echo "   Войдите с паролем, который вы только что задали, и добавьте трекеры (Add indexer)."
    echo "   Логины/пароли трекеров вводятся в панели, либо восстановите папку Indexers (пункт 3 → 1)."
    if https_active; then
        echo "   В Oracle Cloud порт HTTPS должен быть открыт в Security List (или в NSG), а порт ${port}/tcp можно закрыть."
    else
        echo "   В Oracle Cloud откройте порт ${port}/tcp в Security List (или в NSG)."
        echo "   HTTPS: пункт 2 → 6 откроет ssl.sh (там пункт 1 выпускает сертификат, пункт 2 ставит уже выпущенный): Jackett получит адрес https://домен:9118."
    fi
}

# ---------------------------------------------------------------- INDEXERS

backup_indexers() {
    installed || { echo -e "${RED}Jackett не установлен.${NC}"; return 1; }
    local src dest
    src="$(cfg_dir)/Indexers"
    [[ -d "$src" ]] || { echo -e "${RED}Папки ${src} нет: не добавлено ни одного трекера.${NC}"; return 1; }
    dest="/root/jackett-indexers-$(date +%Y%m%d-%H%M%S).tar.gz"
    ( umask 077; tar -czf "$dest" -C "$(cfg_dir)" Indexers ) || { echo -e "${RED}Не удалось создать архив.${NC}"; return 1; }
    chmod 600 "$dest"
    echo -e "${GREEN}✅ Indexers сохранены: ${dest}${NC}"
    echo -e "${YELLOW}В архиве логины и cookie ваших трекеров: храните его как пароль.${NC}"
    BACKUP_PATH="$dest"
}

restore_indexers() {
    installed || { echo -e "${RED}Jackett не установлен.${NC}"; return 1; }
    echo -e "\n${YELLOW}📥 [ВОССТАНОВЛЕНИЕ INDEXERS]${NC}"
    echo "Загрузите папку Indexers (или её архив .tar.gz / .zip) на сервер, например через scp или WinSCP,"
    echo "и укажите путь к ней. Текущая папка Indexers будет заменена."
    local path tmp src
    read -rp "Путь к папке или архиву: " path
    path="${path/#\~/$HOME}"
    [[ -e "$path" ]] || { echo -e "${RED}Путь не найден.${NC}"; return 1; }

    tmp=$(mktemp -d)
    if [[ -d "$path" ]]; then
        src="$path"
    elif [[ "$path" == *.zip ]]; then
        apt_install_tracked unzip || return 1
        unzip -q "$path" -d "$tmp" || { echo -e "${RED}Не удалось распаковать zip.${NC}"; rm -rf "$tmp"; return 1; }
        src="$tmp"
    else
        tar -xzf "$path" -C "$tmp" 2>/dev/null || { echo -e "${RED}Не удалось распаковать архив.${NC}"; rm -rf "$tmp"; return 1; }
        src="$tmp"
    fi

    # Папка может лежать на уровень глубже (Indexers/...)
    [[ -d "${src}/Indexers" ]] && src="${src}/Indexers"
    if ! ls "$src"/*.json &>/dev/null; then
        echo -e "${RED}В ${src} нет файлов *.json: это не папка Indexers.${NC}"
        rm -rf "$tmp"; return 1
    fi

    systemctl stop "$SVC" 2>/dev/null
    mkdir -p "$(cfg_dir)"
    rm -rf "$(cfg_dir)/Indexers"
    cp -a "$src" "$(cfg_dir)/Indexers"
    chown -R "${JK_USER}:${JK_USER}" "$(cfg_dir)"
    chmod -R go-rwx "$(cfg_dir)/Indexers"
    # Если в копии был «RuTor (Lampa)», его описание лежит вне папки Indexers: создаём заново (служба пока остановлена)
    if [[ -f "$(cfg_dir)/Indexers/${RL_ID}.json" ]] && rl_make_definition; then
        echo "→ описание «${RL_NAME}» создано заново."
    fi
    rm -rf "$tmp"
    systemctl start "$SVC"
    echo -e "${GREEN}✅ Indexers восстановлены ($(ls "$(cfg_dir)/Indexers"/*.json | wc -l) шт.), служба перезапущена.${NC}"
}

# ---------------------------------------------------------------- RUTOR ДЛЯ LAMPA
# Lampa всегда просит у Jackett фильмы (категория 2000) или сериалы (5000), а rutor не показывает категории,
# поэтому Jackett присваивает всем его раздачам категорию 8000 (Other), и при поиске из Lampa они отсекаются.
# Скрипт делает свой вариант описания rutor (id rutorlampa): тем же раздачам задаются категории «Фильмы» и «Сериалы».
# Встроенный rutor не трогается (Jackett пропускает описание с уже занятым id, поэтому нужен новый id).
RL_ID="rutorlampa"
RL_NAME="RuTor (Lampa)"

# Папки, откуда Jackett читает описания трекеров (он пишет их в журнал при запуске: «Loading Cardigann indexers from: ...»)
jk_defs_dirs() {
    local log line d
    log="$(cfg_dir)/log.txt"
    [[ -f "$log" ]] || return 0
    line=$(grep -a 'Loading Cardigann indexers from:' "$log" 2>/dev/null | tail -n 1)
    [[ -n "$line" ]] || return 0
    line="${line##*Loading Cardigann indexers from:}"
    while IFS= read -r d; do
        d=$(echo "$d" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's#/*$##')
        [[ -n "$d" ]] && echo "$d"
    done < <(echo "$line" | tr ',' '\n')
}

# Папка для своих описаний: первая из списка, что лежит в домашней папке пользователя службы. Jackett читает свои описания
# не из ~/.config/Jackett, а из ~/.config/cardigann/definitions (так записано в его журнале), её же берём, если журнала ещё нет.
jk_defs_dir() {
    local d home
    home=$(user_home "$JK_USER")
    while IFS= read -r d; do
        [[ "$d" == "${home}"/* ]] && { echo "$d"; return 0; }
    done < <(jk_defs_dirs)
    echo "${home}/.config/cardigann/definitions"
}

# Где лежит встроенное описание rutor
rl_find_source() {
    local d
    while IFS= read -r d; do
        [[ -f "${d}/rutor.yml" ]] && { echo "${d}/rutor.yml"; return 0; }
    done < <(jk_defs_dirs; echo "${APP_DIR}/Definitions")
    return 1
}

# Создаёт файл описания «RuTor (Lampa)»: копия встроенного rutor с новым id и категориями Movies + TV вместо Other.
# Одна и та же категория сайта (3) сопоставляется сразу двум категориям Torznab: в коде Jackett MapTrackerCatToNewznab
# возвращает все совпадения, и раздача получает обе (2000 и 5000). У второй строки нет desc: так Jackett не создаёт
# вторую «собственную» категорию с тем же номером 100003.
# Копия берётся заново при каждом запуске, поэтому актуальные адреса сайта подтягиваются вместе с обновлением Jackett.
rl_make_definition() {
    local src dir out tmp
    src=$(rl_find_source) || { echo -e "${RED}Не нашёл встроенное описание rutor (rutor.yml) в папках Jackett.${NC}"; return 1; }
    dir=$(jk_defs_dir); out="${dir}/${RL_ID}.yml"
    tmp=$(mktemp) || return 1
    sed -E \
        -e "s/^id:[[:space:]]*rutor[[:space:]]*\$/id: ${RL_ID}/" \
        -e "s/^name:.*/name: ${RL_NAME}/" \
        -e 's/^description:.*/description: "RuTor (вариант для Lampa): раздачи получают категории Фильмы и Сериалы"/' \
        -e 's/^([[:space:]]*-[[:space:]]*)\{[[:space:]]*id:[[:space:]]*3,[[:space:]]*cat:[[:space:]]*Other,[[:space:]]*desc:[[:space:]]*"Other"[[:space:]]*\}[[:space:]]*$/\1{id: 3, cat: Movies, desc: "RuTor"}\n\1{id: 3, cat: TV}/' \
        "$src" > "$tmp"
    if ! grep -qE '^[[:space:]]+text:[[:space:]]*3[[:space:]]*$' "$tmp"; then
        echo -e "${YELLOW}В описании rutor больше нет фиксированной категории (text: 3): похоже, rutor стал отдавать категории сам, и исправление не нужно.${NC}"
        rm -f "$tmp"; return 1
    fi
    if ! grep -qx "id: ${RL_ID}" "$tmp" || ! grep -qF '{id: 3, cat: Movies, desc: "RuTor"}' "$tmp" || ! grep -qF '{id: 3, cat: TV}' "$tmp"; then
        echo -e "${RED}Формат встроенного описания rutor изменился (${src}): автоматически исправить не получилось. Ничего не изменено.${NC}"
        rm -f "$tmp"; return 1
    fi
    mkdir -p "$dir" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$out"; rm -f "$tmp"
    chmod 644 "$out"
    chown "${JK_USER}:${JK_USER}" "$(dirname "$dir")" "$dir" "$out" 2>/dev/null
    # Прежняя версия скрипта клала описание в ~/.config/Jackett/cardigann, а Jackett оттуда ничего не читает: убираем
    if [[ "$out" != "$(cfg_dir)/cardigann/${RL_ID}.yml" && -f "$(cfg_dir)/cardigann/${RL_ID}.yml" ]]; then
        rm -f "$(cfg_dir)/cardigann/${RL_ID}.yml"
        rmdir "$(cfg_dir)/cardigann" 2>/dev/null
    fi
    return 0
}

# Настройка индексера: файл Indexers/rutorlampa.json, ровно такой же, какой Jackett сам пишет при добавлении в панели
# (API панели при заданном пароле не принимает API key, поэтому файл надёжнее). Jackett читает его при запуске.
# За основу берутся настройки уже добавленного rutor (адрес сайта и др.), иначе первый адрес из описания.
# Служба на время записи должна быть остановлена (это делает вызывающая функция).
rl_write_config_file() {
    local idx f src link tmp
    idx="$(cfg_dir)/Indexers"; f="${idx}/${RL_ID}.json"
    tmp=$(mktemp) || return 1
    if [[ -s "${idx}/rutor.json" ]] && jq -e 'type=="array"' "${idx}/rutor.json" &>/dev/null; then
        cp "${idx}/rutor.json" "$tmp"
    else
        src=$(rl_find_source)
        link=$(awk '/^links:/{f=1;next} f&&/^[[:space:]]*-/{sub(/^[[:space:]]*-[[:space:]]*/,""); sub(/[[:space:]]*#.*$/,""); print; exit}' "${src:-/dev/null}" 2>/dev/null)
        jq -n --arg s "${link:-https://rutor.info/}" '[{id:"sitelink",type:"inputstring",name:"Site Link",value:$s}]' > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mkdir -p "$idx"
    cat "$tmp" > "$f"; rm -f "$tmp"
    chown "${JK_USER}:${JK_USER}" "$idx" "$f" 2>/dev/null
    chmod 600 "$f"
}

# Пробный поиск «Matrix» в «RuTor (Lampa)»: печатает «число результатов|текст ошибки индексера»
# (или «?|», если Jackett ещё не загрузил индексер). Аргументы: API key, категория (пусто = без категории)
rl_count() {
    local key="$1" cat="$2" out extra=()
    [[ -n "$cat" ]] && extra=(--data-urlencode "Category[]=${cat}")
    out=$(curl -sG --max-time 75 "http://127.0.0.1:$(get_port)/api/v2.0/indexers/${RL_ID}/results" \
        --data-urlencode "apikey=${key}" --data-urlencode "Query=Matrix" "${extra[@]}" 2>/dev/null)
    jq -r 'if (.Indexers | type) == "array" and (.Indexers | length) > 0
           then ((.Results | length | tostring) + "|" + ((.Indexers[0].Error // "") | tostring))
           else "?|" end' <<< "$out" 2>/dev/null || echo "?|"
}

fix_rutor_lampa() {
    local key log probs i n_all n_mov n_tv err _x
    jk_need_installed || return 1
    echo -e "\n${YELLOW}🎯 [${RL_NAME}] rutor с категориями «Фильмы» и «Сериалы»${NC}"
    echo "Lampa ищет по категориям, а rutor их не отдаёт, поэтому его раздачи в Lampa пропадают."
    echo "Создаю свой вариант «${RL_NAME}» и добавляю его в Jackett (Jackett будет перезапущен, около 15 секунд)."
    key=$(jq -r '.APIKey // empty' "$(cfg_file)" 2>/dev/null)
    [[ -n "$key" ]] || { echo -e "${RED}Не нашёл API key в $(cfg_file).${NC}"; return 1; }

    # Служба останавливается на время записи файлов: Jackett читает описания и настройки при запуске
    systemctl stop "$SVC" 2>/dev/null
    if ! rl_make_definition; then systemctl start "$SVC" 2>/dev/null; return 1; fi
    echo "✓ Описание создано: $(jk_defs_dir)/${RL_ID}.yml"
    if [[ -f "$(cfg_dir)/Indexers/${RL_ID}.json" ]]; then
        echo "✓ «${RL_NAME}» уже был добавлен в Jackett, настройки оставлены как есть."
    elif rl_write_config_file; then
        echo "✓ «${RL_NAME}» добавлен в Jackett (файл $(cfg_dir)/Indexers/${RL_ID}.json)."
    else
        echo -e "${RED}Не удалось записать настройку «${RL_NAME}».${NC}"
        systemctl start "$SVC" 2>/dev/null; return 1
    fi
    systemctl start "$SVC" 2>/dev/null; sleep 1
    if ! wait_for_panel; then
        echo -e "${RED}Панель Jackett не ответила после запуска. Смотрите: journalctl -u ${SVC} -n 30${NC}"
        return 1
    fi

    # Принял ли Jackett описание: ищем в журнале (с последнего запуска) жалобы на него
    log="$(cfg_dir)/log.txt"
    probs=$(tac "$log" 2>/dev/null | awk '/Loading Cardigann indexers from:/{print; exit} {print}' | tac | grep -a "${RL_ID}" | grep -aiE 'Ignoring definition|Error while parsing|Removing old configuration' | tail -n 3)
    if [[ -n "$probs" ]]; then
        echo -e "${RED}Jackett не принял описание:${NC}"
        echo "$probs" | sed 's/^/   /'
        return 1
    fi

    echo "Проверяю поиск «Matrix» в «${RL_NAME}» (может занять до минуты)..."
    for i in $(seq 1 10); do
        IFS='|' read -r n_all err <<< "$(rl_count "$key" "")"
        [[ "$n_all" != "?" ]] && break
        sleep 3        # индексеры после запуска Jackett загружаются не сразу
    done
    IFS='|' read -r n_mov _x <<< "$(rl_count "$key" 2000)"
    IFS='|' read -r n_tv _x <<< "$(rl_count "$key" 5000)"
    echo "   без категории:    ${n_all}"
    echo "   Фильмы (2000):    ${n_mov}"
    echo "   Сериалы (5000):   ${n_tv}"
    if [[ "$n_all" =~ ^[0-9]+$ && "$n_mov" =~ ^[0-9]+$ && "$n_tv" =~ ^[0-9]+$ ]] && (( n_all > 0 && n_mov > 0 && n_tv > 0 )); then
        echo -e "${GREEN}✅ Готово: «${RL_NAME}» отдаёт раздачи и для фильмов, и для сериалов. В Lampa ничего менять не нужно.${NC}"
        echo "   Старый «RuTor» остаётся в списке: для Lampa от него пользы нет (его раздачи без категории), при желании удалите его в панели."
        echo "   Rutor не отличает фильмы от сериалов, поэтому иногда в фильмах мелькнёт сериал и наоборот."
        echo "   Описание копируется из встроенного rutor: если у rutor сменится адрес, повторите установку (пункт 1)."
        return 0
    fi
    if [[ "$n_all" == "?" ]]; then
        echo -e "${YELLOW}⚠️ Jackett не отдал «${RL_NAME}» в поиске. Подождите минуту и повторите установку (пункт 1); если не помогло, пришлите это сообщение и журнал: tail -n 40 $(cfg_dir)/log.txt${NC}"
        return 1
    fi
    if (( n_all > 0 )); then
        echo -e "${YELLOW}⚠️ Индексер добавлен и ищет, но с категориями результатов нет: категории не сработали. Пришлите это сообщение целиком.${NC}"
        return 1
    fi
    echo -e "${YELLOW}⚠️ «${RL_NAME}» добавлен, но поиск ничего не вернул${err:+ (ошибка индексера: ${err})}.${NC}"
    echo "   Скорее всего, сайт rutor сейчас не отвечает с этого сервера. В панели Jackett в настройках «${RL_NAME}» можно выбрать другой адрес сайта (Site Link)."
    return 0
}

# ---------------------------------------------------------------- ФОНОВАЯ ПРОВЕРКА ТРЕКЕРОВ
# В режиме Lampa «Опрашивать трекеры: Только доступные» спрашиваются только трекеры с отметкой «доступен» (status:healthy).
# Отметка ставится после удачного поиска и живёт 70 минут (2 × CacheTtl Jackett); если отметок нет ни у кого,
# Jackett отвечает 404, и Lampa пишет «Парсер не отвечает». Таймер каждые 45 минут делает поиск по всем трекерам,
# и отметки не истекают. Чаще 35 минут нет смысла: Jackett ответит из кеша и отметку не продлит.
# Служба запускается и вместе с Jackett (WantedBy=jackett.service): после его перезапуска отметки сбрасываются.
WU_BIN="/usr/local/bin/jackett-warmup"
WU_SVC="/etc/systemd/system/jackett-warmup.service"
WU_TIMER="/etc/systemd/system/jackett-warmup.timer"

warmup_active() { [[ -f "$WU_TIMER" ]] && systemctl is-active --quiet jackett-warmup.timer; }

warmup_enable() {
    jk_need_installed || return 1
    [[ -f "$(cfg_file)" ]] || { echo -e "${RED}Нет $(cfg_file).${NC}"; return 1; }
    cat > "$WU_BIN" <<'WARMUP'
#!/bin/bash
# Создан jackett.sh: один поиск по всем трекерам, чтобы рабочие оставались «доступными» (status:healthy)
cfg="$1"
key=$(jq -r '.APIKey // empty' "$cfg" 2>/dev/null)
port=$(jq -r '.Port // 9117' "$cfg" 2>/dev/null)
[[ -n "$key" ]] || { echo "Не нашёл API key в ${cfg}"; exit 0; }
systemctl is-active --quiet jackett || { echo "Jackett остановлен, проверка пропущена"; exit 0; }
# Сразу после запуска Jackett отвечает не сразу и трекеры загружает не сразу: до 12 попыток через 10 секунд
for ((i = 1; i <= 12; i++)); do
    # Ключ передаётся через stdin, чтобы не был виден в списке процессов
    out=$(printf 'url = "http://127.0.0.1:%s/api/v2.0/indexers/all/results?apikey=%s&Query=1080p"\n' "$port" "$key" | curl -s --max-time 300 -K -)
    res=$(jq -r 'select((.Indexers | type) == "array")
        | "Отвечают: " + ([.Indexers[] | select(.Status == 2) | .Name] | join(", ") | if . == "" then "никто" else . end)
        + ". Не отвечают: " + ([.Indexers[] | select(.Status != 2) | .Name // "?"] | join(", ") | if . == "" then "нет таких" else . end)' <<< "$out" 2>/dev/null)
    [[ -n "$res" ]] && { echo "$res"; exit 0; }
    sleep 10
done
echo "Jackett не ответил на поиск (или не добавлено ни одного трекера)"
exit 0
WARMUP
    chmod 755 "$WU_BIN"
    cat > "$WU_SVC" <<EOF
[Unit]
Description=Jackett: фоновая проверка трекеров
After=jackett.service

[Service]
Type=oneshot
User=${JK_USER}
ExecStart=${WU_BIN} $(cfg_file)
SyslogIdentifier=jackett-warmup
TimeoutStartSec=15min
Nice=10

[Install]
WantedBy=jackett.service
EOF
    cat > "$WU_TIMER" <<EOF
[Unit]
Description=Jackett: проверка трекеров каждые 45 минут

[Timer]
OnActiveSec=1min
OnUnitActiveSec=45min
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable jackett-warmup.service &>/dev/null
    systemctl enable jackett-warmup.timer &>/dev/null
    if ! systemctl restart jackett-warmup.timer; then
        echo -e "${RED}Не удалось запустить таймер. Смотрите: systemctl status jackett-warmup.timer${NC}"
        return 1
    fi
    systemctl start --no-block jackett-warmup.service 2>/dev/null     # первая проверка сразу, в фоне
    WARMUP_OFF=""; save_state
    echo -e "${GREEN}✅ Фоновая проверка трекеров включена: сейчас и потом каждые 45 минут.${NC}"
    echo "   В Lampa выберите: Настройки → Парсер → «Опрашивать трекеры» → «Только доступные»."
    echo "   Первая проверка идёт в фоне до пары минут, итог виден в пункте 2 → 3."
}

warmup_remove() {
    systemctl disable --now jackett-warmup.timer &>/dev/null
    systemctl stop jackett-warmup.service &>/dev/null
    systemctl disable jackett-warmup.service &>/dev/null
    rm -f "$WU_TIMER" "$WU_SVC" "$WU_BIN"
    systemctl daemon-reload
}

warmup_disable() {
    warmup_remove
    WARMUP_OFF=1; save_state
    echo -e "${GREEN}✅ Фоновая проверка трекеров выключена.${NC}"
    echo -e "${YELLOW}   В Lampa верните: Настройки → Парсер → «Опрашивать трекеры» → «Все», иначе после простоя будет «Парсер не отвечает».${NC}"
}

# ---------------------------------------------------------------- FLARESOLVERR
# FlareSolverr решает защиту Cloudflare для трекеров, с которыми Jackett сам не справляется.
# Работает в Docker, порт открыт только на 127.0.0.1 (наружу не торчит, это небезопасно).

FS_PORT=8191
FS_URL="http://127.0.0.1:${FS_PORT}"
# Сколько Jackett ждёт обходчик (мс; по умолчанию в Jackett 55000). Больше не нужно: весь запрос Jackett обрывает через 100 с.
FS_MAX_TIMEOUT=90000
SWAP_NEEDED_MB=2000
# Обход Cloudflare: Byparr (браузер Camoufox, по умолчанию) или FlareSolverr (Chrome), API у них одинаковый.
# Работает один из них: оба слушают один порт 8191.
set_engine() {
    case "$1" in
        flaresolverr)
            FS_ENGINE="flaresolverr"; FS_LABEL="FlareSolverr"; FS_NAME="flaresolverr"
            FS_IMAGE="ghcr.io/flaresolverr/flaresolverr:latest"; SWAP_NEEDED_MB=2800
            FS_RUN_EXTRA=(-e LOG_LEVEL=info) ;;
        *)
            FS_ENGINE="byparr"; FS_LABEL="Byparr"; FS_NAME="byparr"
            FS_IMAGE="ghcr.io/thephaseless/byparr:latest"; SWAP_NEEDED_MB=2000
            FS_RUN_EXTRA=(--shm-size=512m) ;;
    esac
}
# Движок не записан, но контейнер flaresolverr уже есть (старая версия скрипта или поставлен вручную): работаем с ним
if [[ -z "$FS_ENGINE" ]] && command -v docker &>/dev/null \
        && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx flaresolverr; then
    FS_ENGINE="flaresolverr"
fi
set_engine "$FS_ENGINE"

# Движок ответил и готов к работе
fs_ready() {
    if [[ "$FS_ENGINE" == "byparr" ]]; then
        [[ "$(curl -s -o /dev/null -L -w '%{http_code}' --max-time 3 "${FS_URL}/docs" 2>/dev/null)" == "200" ]]
    else
        curl -s --max-time 3 "${FS_URL}/" 2>/dev/null | grep -qi 'ready'
    fi
}

fs_container_exists() {
    command -v docker &>/dev/null && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$FS_NAME"
}

# Прописывает (или очищает, если передана пустая строка) адрес обходчика в настройках Jackett.
# Вместе с адресом поднимает лимит ожидания до FS_MAX_TIMEOUT (если уже стоит больше, не трогает).
set_jackett_flaresolverr() {
    local url="$1"
    [[ -f "$(cfg_file)" ]] || { echo -e "${YELLOW}Конфиг Jackett не найден, адрес ${FS_LABEL} не прописан.${NC}"; return 1; }
    systemctl stop "$SVC" 2>/dev/null
    edit_config --arg u "$url" --argjson t "$FS_MAX_TIMEOUT" \
        '.FlareSolverrUrl=$u | if $u != "" and (.FlareSolverrMaxTimeout // 0) < $t then .FlareSolverrMaxTimeout=$t else . end'
    local rc=$?
    systemctl start "$SVC" 2>/dev/null
    return $rc
}

ram_mb()  { awk '/MemTotal/  {printf "%d", $2/1024}' /proc/meminfo; }
swap_mb() { awk '/SwapTotal/ {printf "%d", $2/1024}' /proc/meminfo; }

# Браузеру нужно около 1.5-2 ГБ: если RAM + swap меньше порога (FlareSolverr ~2.8 ГБ, Byparr ~2 ГБ), предлагаем создать swap-файл.
# Возвращает 0, если памяти достаточно или swap создан; 1, если отказались или не получилось.
ensure_swap() {
    local ram swap total size f free_mb
    ram=$(ram_mb); swap=$(swap_mb); total=$((ram + swap))
    if (( total >= SWAP_NEEDED_MB )); then return 0; fi

    echo -e "${YELLOW}Память: RAM ${ram} МБ + swap ${swap} МБ = ${total} МБ.${NC}"
    echo "Для браузера (${FS_LABEL}) нужно не меньше ~$((SWAP_NEEDED_MB / 1000)) ГБ вместе со swap, иначе браузер падает"
    echo "(ошибки «chrome not reachable», «Connection reset by peer»)."

    if (( ram < 1500 )); then size=2048; else size=1024; fi
    f="/swapfile"
    [[ -e "$f" ]] && f="/swapfile.jackett"
    if [[ -e "$f" ]]; then
        echo -e "${RED}Файлы /swapfile и ${f} уже существуют, но swap мал или выключен. Создайте swap вручную.${NC}"
        return 1
    fi

    free_mb=$(df -m --output=avail / 2>/dev/null | tail -n 1 | tr -d ' ')
    if [[ -n "$free_mb" ]] && (( free_mb < size + 3000 )); then
        echo -e "${RED}На диске свободно ${free_mb} МБ: не хватит на swap ${size} МБ и образ ${FS_LABEL}.${NC}"
        return 1
    fi

    yn "Создать swap-файл ${size} МБ (${f})?" || return 1

    echo "Создаю swap ${size} МБ..."
    if ! fallocate -l "${size}M" "$f" 2>/dev/null; then
        dd if=/dev/zero of="$f" bs=1M count="$size" status=none 2>/dev/null
    fi
    chmod 600 "$f"
    if ! mkswap "$f" >/dev/null 2>&1 || ! swapon "$f" 2>/dev/null; then
        echo -e "${RED}Не удалось включить swap.${NC}"
        swapoff "$f" 2>/dev/null; rm -f "$f"
        return 1
    fi
    grep -qF "$f none swap" /etc/fstab 2>/dev/null || echo "$f none swap sw 0 0" >> /etc/fstab
    SWAP_CREATED="$f"
    save_state
    echo -e "${GREEN}✅ Swap включён и будет подключаться при загрузке: RAM ${ram} МБ + swap $(swap_mb) МБ.${NC}"
    return 0
}

# Убирает swap-файл, который создал скрипт
remove_swap() {
    local f="$SWAP_CREATED"
    [[ -n "$f" ]] || return 0
    if [[ -f "$f" ]]; then
        if ! swapoff "$f" 2>/dev/null; then
            if swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "$f"; then
                echo -e "${YELLOW}Не удалось выключить swap (мало свободной памяти): файл ${f} оставляю. Повторите удаление позже.${NC}"
                return 1
            fi
        fi
        rm -f "$f"
    fi
    sed -i "\#^${f} none swap#d" /etc/fstab 2>/dev/null
    SWAP_CREATED=""
    return 0
}

# Анализ сервера: показывает ресурсы и рекомендацию (решение остаётся за пользователем).
# Рекомендуем всегда Byparr: 22.12.2026 на Ampere он прошёл проверку RuTracker и Kinozal за 20 с, а FlareSolverr 3.5.2 не смог и за 90.
analyze_system() {
    local ram swap cpu arch free_mb
    ram=$(ram_mb); swap=$(swap_mb); cpu=$(nproc 2>/dev/null || echo 1); arch=$(uname -m)
    free_mb=$(df -m --output=avail / 2>/dev/null | tail -n 1 | tr -d ' ')

    echo -e "\n${YELLOW}Анализ сервера:${NC}"
    echo "  Процессор: ${cpu} ядр., архитектура ${arch}"
    echo "  Память:    RAM ${ram} МБ + swap ${swap} МБ"
    echo "  Диск:      свободно ${free_mb:-?} МБ"

    echo -e "  ${GREEN}Рекомендую: Byparr${NC} (проходит проверку Cloudflare у RuTracker и Kinozal, где FlareSolverr не справился, и легче по памяти)."

    (( ram + swap < 2000 )) && echo -e "  ${YELLOW}⚠ RAM + swap меньше 2 ГБ: без swap браузер будет падать (скрипт предложит создать его).${NC}"
    (( cpu < 2 )) && echo -e "  ${YELLOW}⚠ Слабый процессор (${cpu} ядро): проверка Cloudflare может не уложиться в $((FS_MAX_TIMEOUT / 1000)) секунд, которые ждёт Jackett.${NC}"
    [[ -n "$free_mb" ]] && (( free_mb < 4000 )) && echo -e "  ${YELLOW}⚠ Свободно меньше 4 ГБ: образ (около 1 ГБ) и swap могут не поместиться.${NC}"
    return 0
}

# Выбор движка. При смене старый контейнер (если его создал скрипт) удаляется.
choose_engine() {
    local cur="" c def="byparr"
    analyze_system
    fs_container_exists && cur="$FS_LABEL"

    # По умолчанию: уже установленный движок, иначе Byparr
    [[ -n "$cur" ]] && def="$FS_ENGINE"

    echo -e "\nЧто использовать для обхода Cloudflare?${cur:+ (сейчас стоит: ${cur})}"
    echo "1. FlareSolverr: классический вариант (Chrome), нужно ~1.5-2 ГБ памяти"
    echo "2. Byparr (рекомендую): замена FlareSolverr с тем же API (браузер Camoufox), легче по памяти"
    read -rp "Выберите [1-2, Enter = $([[ "$def" == "byparr" ]] && echo 2 || echo 1)]: " c
    case "$c" in
        1) c="flaresolverr" ;;
        2) c="byparr" ;;
        *) c="$def" ;;
    esac
    [[ "$c" == "$FS_ENGINE" ]] && return 0

    if fs_container_exists; then
        if [[ -z "$FS_CONTAINER" ]]; then
            echo -e "${RED}Контейнер ${FS_NAME} создан не этим скриптом: не буду его удалять. Оставляю ${FS_LABEL}.${NC}"
            return 0
        fi
        echo "→ удаляю ${FS_LABEL} (контейнер${FS_IMAGE_NEW:+ и образ}) перед установкой нового..."
        remove_flaresolverr
    fi
    set_engine "$c"
    save_state
    return 0
}

install_flaresolverr() {
    local mode="$1"
    installed || { echo -e "${RED}Jackett не установлен.${NC}"; return 1; }
    echo -e "\n${YELLOW}🛡️ [CLOUDFLARE] Обход защиты Cloudflare для трекеров${NC}"
    if [[ "$mode" != "auto" ]]; then
        choose_engine
    elif ! fs_container_exists; then
        set_engine byparr      # при установке без вопросов ставим рекомендованный
    fi

    local pre_exists=0 swap_before="$SWAP_CREATED"
    fs_container_exists && pre_exists=1
    if (( $(ram_mb) < 1500 )) && [[ "$mode" == "auto" ]]; then
        echo -e "${YELLOW}Оперативной памяти $(ram_mb) МБ. ${FS_LABEL} запускает браузер, ему нужно от 1.5-2 ГБ.${NC}"
        echo "Пропускаю. Если ошибка «Challenge detected» появится, запустите пункт 4 → 1: он предложит добавить swap."
        return 0
    fi
    if (( $(ram_mb) + $(swap_mb) < SWAP_NEEDED_MB )); then
        if ! ensure_swap; then
            yn "Памяти мало. Всё равно установить ${FS_LABEL}?" || return 0
        fi
    fi

    command -v apt-get &>/dev/null || return 1
    if ! command -v docker &>/dev/null; then
        echo "Docker не найден, ставлю docker.io из репозитория Ubuntu..."
        apt_install_tracked docker.io || return 1
    fi
    systemctl enable --now docker &>/dev/null
    if ! docker info &>/dev/null; then
        echo -e "${RED}Docker не отвечает. Смотрите: systemctl status docker${NC}"
        return 1
    fi

    if fs_container_exists && [[ -z "$FS_CONTAINER" ]]; then
        echo -e "${YELLOW}Контейнер ${FS_NAME} уже есть и создан не этим скриптом: использую его как есть.${NC}"
    else
        if ! fs_container_exists && ss -ltn 2>/dev/null | grep -q ":${FS_PORT} "; then
            echo -e "${RED}Порт ${FS_PORT} уже занят другой программой.${NC}"
            return 1
        fi
        # Образ: запоминаем, если его не было до нас
        if ! docker image inspect "$FS_IMAGE" &>/dev/null; then
            FS_IMAGE_NEW=1
            save_state
        fi
        echo "Скачиваю образ ${FS_LABEL} (это может занять пару минут)..."
        if ! docker pull "$FS_IMAGE"; then
            echo -e "${RED}Не удалось скачать образ.${NC}"
            return 1
        fi
        local old_img
        old_img=$(docker inspect -f '{{.Image}}' "$FS_NAME" 2>/dev/null)
        docker rm -f "$FS_NAME" "${FS_NAME}-old" &>/dev/null
        if ! docker run -d --name "$FS_NAME" --restart unless-stopped \
                -p "127.0.0.1:${FS_PORT}:${FS_PORT}" "${FS_RUN_EXTRA[@]}" "$FS_IMAGE" >/dev/null; then
            echo -e "${RED}Не удалось запустить контейнер.${NC}"
            return 1
        fi
        FS_CONTAINER=1
        save_state
        # Образ прежней версии больше не нужен (около 1 ГБ на диске)
        if [[ -n "$FS_IMAGE_NEW" && -n "$old_img" && "$old_img" != "$(docker inspect -f '{{.Image}}' "$FS_NAME" 2>/dev/null)" ]]; then
            docker rmi "$old_img" &>/dev/null
        fi
        rm -f "${FSU_DIR:?}/bad"
        [[ -z "$FSU_OFF" ]] && fsu_enable && echo -e "${GREEN}✅ Автообновление ${FS_LABEL} включено: каждую ночь, с откатом, если новая версия хуже.${NC}"
    fi

    # Контейнер уже был (и мог падать из-за нехватки памяти), а swap только что создан: перезапускаем
    if (( pre_exists )) && [[ "$SWAP_CREATED" != "$swap_before" ]]; then
        docker restart "$FS_NAME" &>/dev/null
    fi

    echo -n "Жду запуска ${FS_LABEL}"
    local i ok=0
    for i in $(seq 1 180); do
        if fs_ready; then ok=1; break; fi
        echo -n "."; sleep 1
    done
    echo
    if (( ! ok )); then
        echo -e "${YELLOW}${FS_LABEL} за 3 минуты не ответил (на слабом сервере первый запуск бывает долгим).${NC}"
        echo "   Проверьте позже: docker logs ${FS_NAME}"
    fi

    if set_jackett_flaresolverr "$FS_URL"; then
        if (( ok )); then
            echo -e "${GREEN}✅ ${FS_LABEL} работает (${FS_URL}) и подключён к Jackett.${NC}"
        else
            echo -e "${YELLOW}${FS_LABEL} подключён к Jackett (${FS_URL}), но пока не отвечает: подождите пару минут.${NC}"
        fi
        echo "   Jackett после перезапуска может открыться не сразу (до минуты)."
        echo "   Затем в панели повторите добавление/обновление трекера."
        if [[ "$FS_ENGINE" == "byparr" ]]; then
            echo "   Если Jackett пишет «The cookies provided by FlareSolverr are not valid»"
            echo "   или трекер не добавляется, попробуйте FlareSolverr (пункт 4 → 1, там выбор 1)."
        fi
    else
        echo -e "${YELLOW}В настройках Jackett (внизу страницы) впишите вручную: FlareSolverr API URL = ${FS_URL}, FlareSolverr Max Timeout (ms) = ${FS_MAX_TIMEOUT} (поля называются так же и для Byparr)${NC}"
    fi
}

# ---- Автообновление обходчика
# Cloudflare часто меняет проверку, поэтому каждую ночь смотрим, не вышла ли новая версия образа. Если вышла: прежний контейнер
# не удаляется, а откладывается (<имя>-old), новый проверяется на RuTracker. Не справился, а прежний справлялся: возвращаем прежний.
FSU_BIN="/usr/local/bin/jackett-solver-update"
FSU_SVC="/etc/systemd/system/jackett-solver-update.service"
FSU_TIMER="/etc/systemd/system/jackett-solver-update.timer"
FSU_DIR="/var/lib/jackett-solver-update"     # last - итог последней проверки, updated - дата обновления, bad - неудачный образ

fsu_active() { [[ -f "$FSU_TIMER" ]] && systemctl is-active --quiet jackett-solver-update.timer; }

# Включает автообновление или обновляет его код на сервере. Вызывается при установке обходчика и при каждом запуске
# этого скрипта (если не выключили в пункте 4 → 4); если всё уже на месте, ничего не делает.
fsu_enable() {
    [[ -n "$FS_CONTAINER" ]] && fs_container_exists || return 1      # чужой контейнер не обновляем
    local tmp
    tmp=$(mktemp) || return 1
    mkdir -p "$FSU_DIR"
    {
        echo '#!/bin/bash'
        echo '# Создан jackett.sh: обновление обходчика Cloudflare с проверкой и откатом'
        printf 'NAME=%q\nLABEL=%q\nIMAGE=%q\nPORT=%q\nDIR=%q\nRM_OLD=%q\n' "$FS_NAME" "$FS_LABEL" "$FS_IMAGE" "$FS_PORT" "$FSU_DIR" "$FS_IMAGE_NEW"
        printf 'RUN_EXTRA=('; printf '%q ' "${FS_RUN_EXTRA[@]}"; echo ')'
        cat <<'FSU'
OLD="${NAME}-old"
TEST_URL='https://rutracker.org/forum/tracker.php?nm=1080p'

finish() { echo "$1"; echo "$(date '+%d.%m.%Y %H:%M'): $1" > "${DIR}/last"; exit 0; }
exists() { docker inspect "$1" &>/dev/null; }
image_of() { docker inspect -f '{{.Image}}' "$1" 2>/dev/null; }

# Обходчик запустился и отвечает (до 3 минут)
ready() {
    local i
    for ((i = 1; i <= 60; i++)); do
        if [[ "$NAME" == "byparr" ]]; then
            [[ "$(curl -s -o /dev/null -L -w '%{http_code}' --max-time 3 "http://127.0.0.1:${PORT}/docs")" == "200" ]] && return 0
        else
            curl -s --max-time 3 "http://127.0.0.1:${PORT}/" | grep -qi 'ready' && return 0
        fi
        sleep 3
    done
    return 1
}

# Обходчик проходит проверку Cloudflare (до 3 попыток)
solves() {
    local i
    for ((i = 1; i <= 3; i++)); do
        curl -s --max-time 110 -X POST "http://127.0.0.1:${PORT}/v1" -H 'Content-Type: application/json' \
            -d "{\"cmd\":\"request.get\",\"url\":\"${TEST_URL}\",\"maxTimeout\":90000}" \
            | jq -e '.status == "ok"' &>/dev/null && return 0
        (( i < 3 )) && sleep 30
    done
    return 1
}

# Возвращает отложенный контейнер
restore_old() {
    docker rm -f "$NAME" &>/dev/null
    docker rename "$OLD" "$NAME" && docker start "$NAME" >/dev/null
}

docker info &>/dev/null || finish "Docker не отвечает, проверка пропущена"
# Прошлое обновление прервалось (например, перезагрузкой): возвращаем прежнюю версию
exists "$OLD" && { echo "Прошлое обновление не закончилось, возвращаю прежнюю версию"; restore_old; }
exists "$NAME" || finish "Контейнер ${NAME} не найден"
[[ "$(docker inspect -f '{{.State.Running}}' "$NAME")" == "true" ]] || finish "${LABEL} остановлен, проверка пропущена"

free_mb=$(df -m --output=avail "$(docker info -f '{{.DockerRootDir}}')" 2>/dev/null | tail -n 1 | tr -d ' ')
[[ -n "$free_mb" ]] && (( free_mb < 4000 )) && finish "Свободно ${free_mb} МБ на диске, нужно 4000: не обновляю"

docker pull -q "$IMAGE" >/dev/null || finish "Не удалось проверить новую версию (нет связи с ghcr.io?)"
cur=$(image_of "$NAME")
new=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null)
bad=$(cat "${DIR}/bad" 2>/dev/null)
[[ -n "$new" && -n "$cur" ]] || finish "Не удалось определить версию образа"
[[ "$new" == "$cur" ]] && finish "Новой версии нет"
[[ "$new" == "$bad" ]] && finish "Последняя версия не подошла раньше, жду следующую"
if [[ -n "$bad" ]]; then docker rmi "$bad" &>/dev/null; rm -f "${DIR:?}/bad"; fi

echo "Вышла новая версия ${LABEL}, обновляю"
old_ok=0; solves && old_ok=1
docker stop "$NAME" >/dev/null
docker rename "$NAME" "$OLD" || { docker start "$NAME" >/dev/null; finish "Не удалось отложить прежний контейнер, не обновляю"; }

why=""
if ! docker run -d --name "$NAME" --restart unless-stopped -p "127.0.0.1:${PORT}:${PORT}" "${RUN_EXTRA[@]}" "$IMAGE" >/dev/null; then
    why="не запустилась"
elif ! ready; then
    why="не отвечает"
elif ! solves && (( old_ok )); then
    why="не проходит проверку Cloudflare"
fi

if [[ -n "$why" ]]; then
    if restore_old; then
        echo "$new" > "${DIR}/bad"
        finish "Новая версия ${why}, возвращена прежняя"
    fi
    finish "Новая версия ${why}, прежнюю вернуть не удалось: переустановите обходчик (jackett.sh, пункт 4 → 1)"
fi

docker rm -f "$OLD" &>/dev/null
[[ -n "$RM_OLD" ]] && docker rmi "$cur" &>/dev/null
date '+%d.%m.%Y %H:%M' > "${DIR}/updated"
finish "${LABEL} обновлён"
FSU
    } > "$tmp"
    if fsu_active && cmp -s "$tmp" "$FSU_BIN"; then rm -f "$tmp"; return 0; fi
    # Заменяем файл целиком (mv), чтобы не испортить обновление, если оно идёт прямо сейчас
    chmod 755 "$tmp"
    mv -f "$tmp" "$FSU_BIN" || return 1
    cat > "$FSU_SVC" <<EOF
[Unit]
Description=Jackett: обновление обходчика Cloudflare
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${FSU_BIN}
SyslogIdentifier=jackett-solver-update
TimeoutStartSec=60min
Nice=10
EOF
    cat > "$FSU_TIMER" <<EOF
[Unit]
Description=Jackett: обновление обходчика Cloudflare каждую ночь

[Timer]
OnCalendar=*-*-* 04:10:00
RandomizedDelaySec=30min

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable jackett-solver-update.timer &>/dev/null
    if ! systemctl restart jackett-solver-update.timer; then
        echo -e "${RED}Не удалось запустить таймер. Смотрите: systemctl status jackett-solver-update.timer${NC}"
        return 1
    fi
}

fsu_stop() {
    systemctl disable --now jackett-solver-update.timer &>/dev/null
    systemctl stop jackett-solver-update.service &>/dev/null
    rm -f "${FSU_TIMER:?}" "${FSU_SVC:?}" "${FSU_BIN:?}"
    systemctl daemon-reload
}

fsu_remove() {
    fsu_stop
    rm -f "${FSU_DIR:?}/last" "${FSU_DIR:?}/updated" "${FSU_DIR:?}/bad"
    rmdir "$FSU_DIR" 2>/dev/null
}

# Пункт 4 → 4: выключает автообновление или включает его снова
fsu_toggle() {
    fs_need_installed || return
    if fsu_active; then
        # Посреди обновления не выключаем: прежний контейнер отложен, его некому будет вернуть
        if [[ "$(systemctl is-active jackett-solver-update.service 2>/dev/null)" == "activating" ]]; then
            echo -e "${YELLOW}Прямо сейчас идёт проверка или обновление ${FS_LABEL}. Повторите через 10-15 минут.${NC}"
            return
        fi
        fsu_stop     # папку с итогами оставляем: там записано, какая версия не подошла
        FSU_OFF=1; save_state
        echo -e "${GREEN}✅ Автообновление ${FS_LABEL} выключено.${NC} Обновить вручную: пункт 4 → 1."
    elif [[ -z "$FS_CONTAINER" ]]; then
        echo -e "${YELLOW}Контейнер ${FS_NAME} создан не этим скриптом: автообновление для него не включаю.${NC}"
    elif fsu_enable; then
        FSU_OFF=""; save_state
        echo -e "${GREEN}✅ Автообновление ${FS_LABEL} включено: каждую ночь, с откатом, если новая версия хуже.${NC}"
    fi
}

remove_flaresolverr() {
    local img=""
    fsu_remove
    if command -v docker &>/dev/null; then
        img=$(docker inspect -f '{{.Image}}' "$FS_NAME" 2>/dev/null)
        docker rm -f "$FS_NAME" "${FS_NAME}-old" &>/dev/null
        if [[ -n "$FS_IMAGE_NEW" ]]; then
            docker rmi "$FS_IMAGE" &>/dev/null
            [[ -n "$img" ]] && docker rmi "$img" &>/dev/null     # после отката контейнер работает на прежнем образе
        fi
    fi
    # Если в Jackett прописан наш адрес, очищаем его
    if [[ -f "$(cfg_file 2>/dev/null)" ]] && [[ "$(jq -r '.FlareSolverrUrl // empty' "$(cfg_file)" 2>/dev/null)" == "$FS_URL" ]]; then
        if installed; then set_jackett_flaresolverr ""; else edit_config --arg u "" '.FlareSolverrUrl=$u'; fi
    fi
    FS_CONTAINER=""
    FS_IMAGE_NEW=""
}

# ---------------------------------------------------------------- СТАТУС

show_status() {
    installed || { echo -e "${RED}Jackett не установлен.${NC}"; return; }
    local port cfg code k rule
    port=$(get_port); cfg=$(cfg_file)
    # Подписи выровнены вручную до 16 символов, чтобы значения шли ровной колонкой
    echo -e "\n${YELLOW}📊 [СТАТУС JACKETT]${NC}"
    echo "Служба:         $(systemctl is-active "$SVC") (автозапуск: $(systemctl is-enabled "$SVC" 2>/dev/null))"
    echo "Пользователь:   ${JK_USER:-неизвестен}"
    echo "Порт:           ${port}  $(ss -ltn 2>/dev/null | grep -q ":${port} " && echo '(слушает)' || echo '(НЕ слушает)')"
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${port}/UI/Dashboard")
    echo "HTTP локально:  ${code} (200/302 - панель отвечает)"
    if [[ -f "$cfg" ]]; then
        k=$(jq -r '.APIKey // empty' "$cfg")
        echo "API key:        ${k:-не задан}"
        echo "External:       $(jq -r '.AllowExternal' "$cfg"),  CORS: $(jq -r '.AllowCORS' "$cfg")"
        if https_active; then
            echo "HTTPS:          включён, $(https_url) (служба jackett-tls: $(systemctl is-active jackett-tls))"
        else
            echo "HTTPS:          нет (пункт 2 → 6 откроет ssl.sh: там пункт 1 выпускает сертификат, пункт 2 ставит уже выпущенный)"
        fi
        if [[ -z "$(jq -r '.AdminPassword // empty' "$cfg")" ]]; then
            echo -e "Пароль панели:  ${RED}НЕ задан!${NC}"
        else
            echo "Пароль панели:  задан"
        fi
        echo "Indexers:       $(ls "$(cfg_dir)/Indexers"/*.json 2>/dev/null | wc -l) шт."
    fi
    if warmup_active; then
        echo "Фон. проверка:  включена, каждые 45 минут"
        k=$(journalctl -t jackett-warmup -o cat -n 1 --no-pager 2>/dev/null)
        echo "                последняя: ${k:-ещё не завершилась}"
    else
        echo "Фон. проверка:  выключена (включить: пункт 2 → 7)"
    fi
    if command -v docker &>/dev/null && fs_container_exists; then
        echo "Cloudflare:     ${FS_LABEL}: $(docker inspect -f '{{.State.Status}}' "$FS_NAME" 2>/dev/null), адрес в Jackett: $(jq -r '.FlareSolverrUrl // "не задан"' "$cfg" 2>/dev/null)"
    else
        echo "Cloudflare:     FlareSolverr/Byparr не установлен"
    fi
    echo "Память:         RAM $(ram_mb) МБ, swap $(swap_mb) МБ"
    # Правила UFW для порта: каждое с новой строки, лишние пробелы убраны
    rule=$(ufw status 2>/dev/null | grep -E "${port}" | tr -s ' ' | head -n 4)
    if [[ -z "$rule" ]]; then
        echo "UFW:            правил для порта ${port} нет"
    else
        echo "UFW:            $(echo "$rule" | head -n 1)"
        echo "$rule" | tail -n +2 | sed 's/^/                /'
    fi
}

# ---------------------------------------------------------------- УДАЛЕНИЕ

# Какие программы на сервере используют nginx, кроме HTTPS-прокси Jackett (он удаляется сейчас).
# Печатает по строке «  • что именно» на каждую найденную программу; если таких нет, не печатает ничего.
nginx_other_users() {
    local f n found=0 pkgs
    if [[ -e /etc/nginx/sites-available/lampa || -e /etc/nginx/sites-enabled/lampa ]]; then
        echo "  • Lampa (сайт /etc/nginx/sites-enabled/lampa)"; found=1
    fi
    if [[ -f /etc/systemd/system/web-names.service ]]; then
        echo "  • красивые адреса программ (служба web-names, ssl.sh)"; found=1
    fi
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [[ -e "$f" ]] || continue
        n=$(basename "$f")
        case "$n" in default|lampa) continue ;; esac
        echo "  • другой сайт nginx: $f"; found=1
    done
    pkgs=$(apt-cache rdepends --installed nginx 2>/dev/null | awk '/^  /{gsub(/[| ]/,""); print}' | grep -Ev '^(lib)?nginx' | sort -u | tr '\n' ' ')
    if [[ -n "${pkgs// /}" ]]; then
        echo "  • пакеты, которым нужен nginx: ${pkgs}"; found=1
    fi
    if (( ! found )) && systemctl is-active --quiet nginx 2>/dev/null; then
        echo "  • стандартная служба nginx запущена (возможно, её использует другая программа)"
    fi
}

# Удаляет пакет nginx. Если им пользуются другие программы, показывает какие, предупреждает и спрашивает подтверждение
# (Enter = нет). Возвращает 0, если пакет удалён, и 1, если оставлен.
purge_nginx_checked() {
    local others a
    others=$(nginx_other_users)
    if [[ -n "$others" ]]; then
        echo -e "${YELLOW}⚠️ Пакет nginx нужен и другим программам на этом сервере:${NC}"
        echo "$others"
        echo "   Если удалить пакет, эти программы перестанут работать."
        read -rp "Всё равно удалить пакет nginx? [y/N, Enter = N (нет, оставить)]: " a
        if [[ "$a" != "y" && "$a" != "Y" ]]; then
            echo "   Пакет nginx оставлен."
            return 1
        fi
    fi
    apt-get purge -y 'nginx*' >/dev/null 2>&1
    return 0
}

# Какие программы на сервере используют Docker, кроме нашего контейнера обхода Cloudflare (если его создал этот скрипт).
# Печатает по строке «  • что именно» на каждую найденную программу; если таких нет, не печатает ничего.
docker_other_users() {
    local found=0 line unit u pkgs ours="" ours_img="" all_imgs used_imgs
    [[ -n "$FS_CONTAINER" ]] && { ours="$FS_NAME"; ours_img="$FS_IMAGE"; }
    if command -v docker &>/dev/null; then
        if timeout 15 docker info &>/dev/null; then
            while IFS= read -r line; do
                [[ -n "$line" ]] && { echo "  • контейнер: ${line}"; found=1; }
            done < <(docker ps -a --format '{{.Names}}|{{.Image}} ({{.Status}})' 2>/dev/null | awk -F'|' -v o="$ours" '$1!=o {print $1" - образ "$2}')
            # Образы, которыми не пользуется ни один контейнер (кроме нашего образа), тоже чьи-то
            used_imgs=$(docker ps -a --format '{{.Image}}' 2>/dev/null)
            while IFS= read -r line; do
                [[ -z "$line" || "$line" == "<none>:<none>" || "$line" == "$ours_img" ]] && continue
                grep -qxF "$line" <<< "$used_imgs" && continue
                echo "  • образ Docker без контейнера: ${line}"; found=1
            done < <(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | head -n 10)
            line=$(docker volume ls -q 2>/dev/null | wc -l)
            (( line > 0 )) && { echo "  • тома Docker: ${line} шт. (docker volume ls)"; found=1; }
        elif [[ -n "$(ls -A /var/lib/docker/containers 2>/dev/null)" ]]; then
            echo "  • в /var/lib/docker есть контейнеры (служба Docker остановлена, подробности недоступны)"; found=1
        fi
    fi
    if (( ! found )); then
        [[ -d /opt/outline ]] && { echo "  • Outline VPN (папка /opt/outline)"; found=1; }
        [[ -d /opt/rustdesk-server ]] && { echo "  • старая установка RustDesk через Docker (папка /opt/rustdesk-server)"; found=1; }
    fi
    for unit in /etc/systemd/system/*.service; do
        [[ -f "$unit" ]] || continue
        grep -qE '^(After|Requires|Wants|BindsTo)=.*docker\.service' "$unit" 2>/dev/null || continue
        u=$(basename "$unit")
        echo "  • служба systemd ${u} зависит от Docker"; found=1
    done
    pkgs=$(apt-cache rdepends --installed --no-recommends --no-suggests docker.io 2>/dev/null | awk '/^  /{gsub(/[| ]/,""); print}' | grep -vx 'docker.io' | sort -u | tr '\n' ' ')
    if [[ -n "${pkgs// /}" ]]; then
        echo "  • пакеты, которым нужен Docker: ${pkgs}"; found=1
    fi
}

# Спрашивает про удаление пакета docker.io, если им пользуются другие программы: показывает какие, предупреждает и ждёт
# подтверждения (Enter = нет). Возвращает 0, если пакет можно удалять, и 1, если его нужно оставить.
confirm_docker_purge() {
    local others a
    others=$(docker_other_users)
    [[ -z "$others" ]] && return 0
    echo -e "${YELLOW}⚠️ Docker нужен и другим программам на этом сервере:${NC}"
    echo "$others"
    echo "   Если удалить пакет docker.io, эти программы перестанут работать (контейнеры и образы тоже могут пропасть)."
    read -rp "Всё равно удалить пакет docker.io? [y/N, Enter = N (нет, оставить)]: " a
    if [[ "$a" != "y" && "$a" != "Y" ]]; then
        echo "   Пакет docker.io оставлен."
        return 1
    fi
    return 0
}

# Убирает HTTPS-прокси Jackett (nginx), который поставил ssl.sh.
# Если Jackett остаётся (keep_app=1), возвращает ему прежние настройки и правило UFW: обычный HTTP снова работает.
remove_https_proxy() {
    local keep_app="$1" prev_ext prev_url uport cport was=0
    systemctl stop jackett-tls 2>/dev/null
    systemctl disable jackett-tls &>/dev/null
    rm -f "$TLS_UNIT"
    systemctl daemon-reload

    if (( keep_app )) && [[ -f "$(cfg_file 2>/dev/null)" && -f "${TLS_DIR}/prev_allow_external" ]]; then
        prev_ext=$(cat "${TLS_DIR}/prev_allow_external" 2>/dev/null)
        [[ "$prev_ext" == "false" ]] || prev_ext=true
        prev_url=$(cat "${TLS_DIR}/prev_base_url" 2>/dev/null)
        systemctl is-active --quiet "$SVC" && was=1
        systemctl stop "$SVC" 2>/dev/null
        edit_config --argjson e "$prev_ext" --arg u "$prev_url" '.AllowExternal=$e | .BaseUrlOverride=$u'
        (( was )) && systemctl start "$SVC" 2>/dev/null
        echo "   Jackett снова работает по обычному HTTP (AllowExternal=${prev_ext})."
    fi

    if command -v ufw &>/dev/null; then
        uport=$(cat "${TLS_DIR}/ufw_port" 2>/dev/null)
        [[ -n "$uport" ]] && ufw --force delete allow "${uport}/tcp" >/dev/null 2>&1
        cport=$(cat "${TLS_DIR}/ufw_closed_port" 2>/dev/null)
        if [[ -n "$cport" ]] && (( keep_app )); then
            ufw allow "${cport}/tcp" >/dev/null 2>&1
            echo "   Правило UFW для порта ${cport}/tcp возвращено. В Oracle Security List откройте его вручную, если нужен доступ по HTTP."
        fi
    fi

    # Пакеты nginx и stunnel4 (его ставила прежняя версия ssl.sh) удаляем только если их поставил ssl.sh (он оставил отметку)
    [[ -f "${TLS_DIR}/pkg_nginx_added" ]] && purge_nginx_checked
    [[ -f "${TLS_DIR}/pkg_stunnel_added" ]] && apt-get purge -y stunnel4 >/dev/null 2>&1
    rm -rf "$TLS_DIR"
}

uninstall_jackett() {
    echo -e "\n${YELLOW}🗑️ [УДАЛЕНИЕ JACKETT]${NC}"
    local has_app=0 has_cfg=0 has_ufw=0 has_user=0 has_fs=0 has_swap=0 has_tls=0 pkgs=""
    local pkg tls_others docker_others
    installed && has_app=1
    [[ -n "$JK_USER" ]] && [[ -d "$(cfg_dir)" ]] && has_cfg=1
    [[ -n "$UFW_RULE" ]] && command -v ufw &>/dev/null && ufw show added 2>/dev/null | grep -qxF "ufw ${UFW_RULE}" && has_ufw=1
    [[ -n "$USER_CREATED" && -n "$JK_USER" ]] && id -u "$JK_USER" &>/dev/null && has_user=1
    [[ -n "$FS_CONTAINER" ]] && fs_container_exists && has_fs=1
    [[ -n "$SWAP_CREATED" && -f "$SWAP_CREATED" ]] && has_swap=1
    [[ -d "$TLS_DIR" || -f "$TLS_UNIT" ]] && has_tls=1
    for pkg in $PKGS_ADDED; do pkg_installed "$pkg" && pkgs="${pkgs:+$pkgs }$pkg"; done

    if (( has_app + has_cfg + has_ufw + has_user + has_fs + has_swap + has_tls == 0 )) && [[ -z "$pkgs" ]]; then
        echo -e "${GREEN}Удалять нечего.${NC}"
        rm -f "$STATE_FILE"
        return
    fi

    echo "Найдено:"
    (( has_app ))  && echo "  • программа и служба: ${APP_DIR}, ${UNIT}$([[ -f "$WU_TIMER" ]] && echo ' (и фоновая проверка трекеров)')"
    (( has_cfg ))  && echo "  • настройки и Indexers: $(cfg_dir)"
    (( has_fs ))   && echo "  • ${FS_LABEL}: контейнер ${FS_NAME}$([[ -n "$FS_IMAGE_NEW" ]] && echo ' и его образ')"
    (( has_ufw ))  && echo "  • правило UFW: ${UFW_RULE}"
    (( has_swap )) && echo "  • swap-файл ${SWAP_CREATED} (создан скриптом)"
    (( has_tls ))  && echo "  • HTTPS-прокси (nginx, служба jackett-tls, сертификат в ${TLS_DIR}; поставлен через ssl.sh)"
    if (( has_tls )) && [[ -f "${TLS_DIR}/pkg_nginx_added" ]]; then
        tls_others=$(nginx_other_users)
        if [[ -n "$tls_others" ]]; then
            echo -e "    ${YELLOW}⚠️ Пакет nginx (его поставил ssl.sh) нужен и другим программам:${NC}"
            echo "$tls_others" | sed 's/^/  /'
            echo "    Пакет будет удалён только после отдельного подтверждения."
        fi
    fi
    (( has_user )) && echo "  • пользователь ${JK_USER} (создан скриптом) вместе с домашней папкой"
    [[ -n "$pkgs" ]] && echo "  • пакеты, поставленные скриптом: ${pkgs}"
    if [[ " $pkgs " == *" docker.io "* ]]; then
        docker_others=$(docker_other_users)
        if [[ -n "$docker_others" ]]; then
            echo -e "    ${YELLOW}⚠️ Пакет docker.io (его поставил этот скрипт) нужен и другим программам:${NC}"
            echo "$docker_others" | sed 's/^/  /'
            echo "    Пакет будет удалён только после отдельного подтверждения."
        fi
    fi
    echo
    echo "1. Всё: вернуть систему к состоянию до установки"
    echo "2. Выбрать по компонентам"
    echo "0. Отмена"
    local sc
    read -rp "Выберите [0-2]: " sc

    local d_app=0 d_cfg=0 d_ufw=0 d_user=0 d_pkg=0 d_fs=0 d_swap=0 d_tls=0
    case "$sc" in
        1) d_app=$has_app; d_cfg=$has_cfg; d_ufw=$has_ufw; d_user=$has_user; d_fs=$has_fs; d_swap=$has_swap; d_tls=$has_tls; [[ -n "$pkgs" ]] && d_pkg=1 ;;
        2)
            (( has_app ))  && yn "Удалить программу и службу Jackett?" && d_app=1
            (( has_cfg ))  && yn "Удалить настройки и Indexers ($(cfg_dir))?" && d_cfg=1
            (( has_fs ))   && yn "Удалить ${FS_LABEL} (контейнер${FS_IMAGE_NEW:+ и образ})?" && d_fs=1
            (( has_ufw ))  && yn "Удалить правило UFW (${UFW_RULE})?" && d_ufw=1
            (( has_swap )) && yn "Удалить swap-файл ${SWAP_CREATED}?" && d_swap=1
            (( has_tls ))  && yn "Удалить HTTPS-прокси Jackett (nginx)? Если Jackett остаётся, он вернётся на обычный HTTP" && d_tls=1
            (( has_user )) && yn "Удалить пользователя ${JK_USER} и его домашнюю папку?" && d_user=1
            [[ -n "$pkgs" ]] && yn "Удалить пакеты (${pkgs})?" && d_pkg=1
            ;;
        *) echo "Отменено."; return ;;
    esac

    # Зависимости
    local extra=()
    if (( d_user && has_app && !d_app )); then d_app=1; extra+=("программа и служба (работают от ${JK_USER})"); fi
    if (( d_user && has_cfg && !d_cfg )); then d_cfg=1; extra+=("настройки (лежат в домашней папке ${JK_USER})"); fi

    if (( d_pkg && has_fs && !d_fs )) && [[ " $pkgs " == *" docker.io "* ]]; then d_fs=1; extra+=("${FS_LABEL} (пакет docker.io будет удалён)"); fi
    if (( d_app && has_tls && !d_tls )); then d_tls=1; extra+=("HTTPS-прокси (он работает только вместе с Jackett)"); fi

    if (( d_app + d_cfg + d_ufw + d_user + d_pkg + d_fs + d_swap + d_tls == 0 )); then echo "Ничего не выбрано."; return; fi

    echo -e "\n${YELLOW}Будет удалено:${NC}"
    (( d_app ))  && echo "  ✗ программа и служба"
    (( d_cfg ))  && echo "  ✗ настройки и Indexers"
    (( d_fs ))   && echo "  ✗ ${FS_LABEL} (контейнер${FS_IMAGE_NEW:+ и образ})"
    (( d_ufw ))  && echo "  ✗ правило UFW"
    (( d_swap )) && echo "  ✗ swap-файл ${SWAP_CREATED}"
    (( d_tls ))  && echo "  ✗ HTTPS-прокси (nginx)"
    (( d_user )) && echo "  ✗ пользователь ${JK_USER}"
    (( d_pkg ))  && echo "  ✗ пакеты: ${pkgs}"
    if (( ${#extra[@]} )); then
        echo -e "${YELLOW}Дополнительно из-за зависимостей:${NC}"
        printf '  + %s\n' "${extra[@]}"
    fi

    if (( d_cfg )) && [[ -d "$(cfg_dir)/Indexers" ]]; then
        echo -e "\n${YELLOW}В Indexers хранятся логины/cookie трекеров.${NC}"
        yn "Сохранить резервную копию в /root перед удалением?" && backup_indexers
    fi

    echo
    yn "Подтвердите удаление" || { echo "Отменено."; return; }

    if (( d_fs )); then
        echo "→ удаляю ${FS_LABEL}..."
        remove_flaresolverr
        FSU_OFF=""
    fi
    if (( d_tls )); then
        echo "→ удаляю HTTPS-прокси..."
        # Jackett остаётся, только если не удаляются ни программа, ни настройки: тогда ему возвращаем обычный HTTP
        remove_https_proxy $(( (d_app || d_cfg) ? 0 : 1 ))
    fi
    if (( d_app )); then
        echo "→ удаляю программу и службу..."
        warmup_remove
        WARMUP_OFF=""
        systemctl stop "$SVC" 2>/dev/null
        systemctl disable "$SVC" &>/dev/null
        rm -f "$UNIT"
        rm -rf "$APP_DIR"
        systemctl daemon-reload
        systemctl reset-failed "$SVC" 2>/dev/null
    fi
    if (( d_cfg )); then
        echo "→ удаляю настройки..."
        systemctl stop "$SVC" 2>/dev/null
        rm -rf "$(cfg_dir)"
    fi
    if (( d_ufw )); then
        echo "→ удаляю правило UFW..."
        # shellcheck disable=SC2086
        ufw --force delete $UFW_RULE >/dev/null 2>&1
        UFW_RULE=""
    fi
    if (( d_swap )); then
        echo "→ удаляю swap-файл..."
        remove_swap
    fi
    if (( d_user )); then
        echo "→ удаляю пользователя ${JK_USER}..."
        pkill -u "$JK_USER" 2>/dev/null
        userdel -r "$JK_USER" 2>/dev/null
        USER_CREATED=""
        JK_USER=""
    fi
    if (( d_pkg )); then
        echo "→ удаляю пакеты..."
        # docker.io удаляем только если он не нужен другим программам (или вы подтвердили)
        if [[ " $pkgs " == *" docker.io "* ]] && ! confirm_docker_purge; then
            pkgs=" $pkgs "; pkgs="${pkgs/ docker.io / }"; pkgs="${pkgs# }"; pkgs="${pkgs% }"
        fi
        if [[ -n "$pkgs" ]]; then
            # shellcheck disable=SC2086
            apt-get purge -y $pkgs
            echo -e "${YELLOW}autoremove может затронуть и пакеты, не связанные со скриптом. Список:${NC}"
            apt-get -s autoremove --purge 2>/dev/null | grep '^Remove' | sed 's/^Remove /  - /' | head -n 30
            yn "Выполнить autoremove?" && apt-get autoremove --purge -y
        fi
        local left=""
        for pkg in $PKGS_ADDED; do pkg_installed "$pkg" && left="${left:+$left }$pkg"; done
        PKGS_ADDED="$left"
    fi
    pkg_installed ufw || UFW_RULE=""
    # Правило UFW могли удалить вручную или через ssl.sh (когда HTTPS закрыл обычный порт)
    if [[ -n "$UFW_RULE" ]] && ! { command -v ufw &>/dev/null && ufw show added 2>/dev/null | grep -qxF "ufw ${UFW_RULE}"; }; then UFW_RULE=""; fi
    # Контейнер могли удалить вручную
    fs_container_exists || FS_CONTAINER=""

    if ! installed && [[ -z "$PKGS_ADDED" && -z "$UFW_RULE" && -z "$USER_CREATED" && -z "$FS_CONTAINER" && -z "$SWAP_CREATED" ]] && { [[ -z "$JK_USER" ]] || [[ ! -d "$(cfg_dir)" ]]; }; then
        rm -f "$STATE_FILE"
        echo -e "\n${GREEN}✅ Всё удалено. Система возвращена к состоянию до установки.${NC}"
    else
        save_state
        echo -e "\n${GREEN}✅ Выбранное удалено. Остальное можно удалить повторно через этот же пункт.${NC}"
    fi
    echo -e "${YELLOW}Не забудьте закрыть порт ${DEFAULT_PORT} в Oracle Security List, если открывали.${NC}"
}

# ---------------------------------------------------------------- ПЕРЕХОД В ssl.sh

# Скачивает ssl.sh (выпуск и установка сертификата) и запускает его. После выхода из него вы вернётесь в это меню.
run_ssl_script() {
    echo -e "\n${YELLOW}=== Сертификат для HTTPS: переход в ssl.sh ===${NC}"
    if ! installed; then
        echo -e "${YELLOW}Jackett ещё не установлен (пункт 1): ssl.sh выпустит сертификат, но HTTPS для Jackett включится только после установки.${NC}"
        echo "   После установки Jackett запустите пункт 2 → 6 ещё раз и выберите в ssl.sh пункт 2."
    fi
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
    echo -e "\n${GREEN}Вы вернулись в меню Jackett.${NC} Адрес и протокол: пункт 2 → 5; статус: пункт 2 → 3."
    if https_active; then
        echo -e "${GREEN}HTTPS для Jackett включён: $(https_url)${NC}"
        echo "   В Oracle Cloud (Security List / NSG) порт HTTPS должен быть открыт, а порт Jackett ${DEFAULT_PORT}/tcp можно закрыть."
    fi
}

# Последний шаг установки: предлагает сразу включить HTTPS (откроется ssl.sh, там нужен ваш домен).
# Любой ответ, кроме n, открывает ssl.sh; ошибка или отказ установку не прерывают.
offer_https() {
    local a
    if https_active; then
        echo -e "\n${GREEN}HTTPS уже включён: $(https_url)${NC}"
        return 0
    fi
    echo -e "\n${YELLOW}🔒 [HTTPS] Последний шаг: включить HTTPS для Jackett${NC}"
    echo "Понадобится ваш домен: сертификат выпускается скриптом ssl.sh (он откроется прямо отсюда)."
    read -rp "Включить HTTPS сейчас? [Y/n, Enter = Y (да, открыть ssl.sh)]: " a || a="n"
    case "$a" in
        n|N) echo "Пропускаю. Включить позже: пункт 2 → 6."; return 0 ;;
    esac
    run_ssl_script || true
    if ! https_active; then
        echo -e "${YELLOW}HTTPS пока не включён. Повторить можно в любой момент: пункт 2 → 6.${NC}"
    fi
    return 0
}

# ---------------------------------------------------------------- МЕНЮ

# Шапка: состояние Jackett, HTTPS (со ссылкой) и обходчика Cloudflare и подсказка, что делать дальше
print_home() {
    local jk https http="-" cf wu au="-" hint port cfg n pw
    if ! installed; then
        jk="${YELLOW}не установлен${NC}"; https="-"; cf="-"; wu="-"
    else
        if warmup_active; then
            wu="${GREEN}включена${NC} (трекеры, каждые 45 минут)"
        else
            wu="${YELLOW}выключена${NC} (включить: пункт 2 → 7)"
        fi
        port=$(get_port); cfg=$(cfg_file)
        if systemctl is-active --quiet "$SVC"; then
            jk="${GREEN}работает${NC} (порт ${port})"
        else
            jk="${RED}остановлен${NC} (порт ${port})"
        fi
        if https_active; then
            if systemctl is-active --quiet jackett-tls; then
                https="${GREEN}включён${NC} ($(https_url))"
            else
                https="${RED}включён, но не отвечает${NC} ($(https_url); служба jackett-tls не запущена)"
            fi
        else
            https="${YELLOW}выключен${NC} (включить: пункт 2 → 6)"
        fi
        if ! https_active; then http="${YELLOW}открыт${NC} (порт ${port}; закроется сам, когда включите HTTPS)"
        elif http_open; then http="${YELLOW}открыт${NC} (порт ${port}, без шифрования; закрыть: пункт 2 → 8)"
        else http="${GREEN}закрыт${NC} (открыть: пункт 2 → 8)"; fi
        if command -v docker &>/dev/null && fs_container_exists; then
            if [[ "$(docker inspect -f '{{.State.Running}}' "$FS_NAME" 2>/dev/null)" == "true" ]]; then
                cf="${GREEN}${FS_LABEL} работает${NC}"
            else
                cf="${YELLOW}${FS_LABEL} остановлен${NC}"
            fi
            if fsu_active; then
                au="${GREEN}включено${NC} (${FS_LABEL}, каждую ночь)"
            else
                au="${YELLOW}выключено${NC} (включить: пункт 4 → 4)"
            fi
        else
            cf="${YELLOW}не установлен${NC} (нужен для трекеров с защитой Cloudflare: пункт 4 → 1)"
        fi
    fi

    if ! installed; then
        hint="пункт 1 (установка)."
    elif ! systemctl is-active --quiet "$SVC"; then
        hint="Jackett остановлен: пункт 2 → 1 (запустить)."
    else
        pw=""; n=0
        if [[ -f "$cfg" ]] && command -v jq &>/dev/null; then
            pw=$(jq -r '.AdminPassword // empty' "$cfg" 2>/dev/null)
            n=$(ls "$(cfg_dir)/Indexers"/*.json 2>/dev/null | wc -l)
            if [[ -z "$pw" ]]; then
                hint="пункт 2 → 4 (задать пароль панели и API key)."
            elif (( n == 0 )); then
                hint="добавить трекеры в панели Jackett (Add indexer) или пункт 3 → 1 (восстановить Indexers)."
            fi
        fi
        if [[ -z "$hint" ]]; then
            if ! https_active; then
                hint="по желанию HTTPS: пункт 2 → 6."
            elif ! systemctl is-active --quiet jackett-tls; then
                hint="HTTPS не отвечает: смотрите journalctl -u jackett-tls -n 30 или переустановите HTTPS: пункт 2 → 6."
            else
                hint="всё настроено, статус: пункт 2 → 3."
            fi
        fi
    fi

    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   Jackett (Oracle)${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "Jackett:        ${jk}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Cloudflare:     ${cf}"
    echo -e "Автообновление: ${au}"
    echo -e "Фон. проверка:  ${wu}"
    echo -e "Следующий шаг:  ${hint}"
    echo -e "${YELLOW}==================================================${NC}"
}

jk_need_installed() {
    installed && return 0
    echo -e "${RED}Jackett не установлен. Установка: пункт 1.${NC}"
    return 1
}

# Ждёт, пока панель Jackett начнёт отвечать (после запуска или перезапуска)
wait_for_panel() {
    local i code port
    port=$(get_port)
    echo -n "Жду запуска панели Jackett"
    for i in $(seq 1 40); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/UI/Dashboard" 2>/dev/null)
        [[ -n "$code" && "$code" != "000" ]] && { echo; return 0; }
        echo -n "."; sleep 1
    done
    echo
    return 1
}

jk_start() {
    jk_need_installed || return
    systemctl start "$SVC"
    sleep 1
    if systemctl is-active --quiet "$SVC"; then
        if wait_for_panel; then
            echo -e "${GREEN}✅ Jackett запущен, панель отвечает.${NC}"
        else
            echo -e "${YELLOW}⚠️ Служба запущена, но панель пока не ответила. Проверьте позже: пункт 2 → 3.${NC}"
        fi
    else
        echo -e "${RED}❌ Jackett не запустился. Смотрите: journalctl -u ${SVC} -n 30${NC}"
    fi
}

jk_stop() {
    jk_need_installed || return
    systemctl stop "$SVC"
    echo -e "${GREEN}✅ Jackett остановлен (до следующего запуска или перезагрузки сервера он не работает).${NC}"
    if https_active; then
        echo "   HTTPS-адрес пока будет отвечать ошибкой 502: за ним нет Jackett. Запуск: пункт 2 → 1."
    fi
}

jk_restart() {
    jk_need_installed || return
    systemctl restart "$SVC"
    sleep 1
    if systemctl is-active --quiet "$SVC"; then
        if wait_for_panel; then
            echo -e "${GREEN}✅ Jackett перезапущен, панель отвечает.${NC}"
        else
            echo -e "${YELLOW}⚠️ Служба перезапущена, но панель пока не ответила. Проверьте позже: пункт 2 → 3.${NC}"
        fi
    else
        echo -e "${RED}❌ Jackett не запустился после перезапуска. Смотрите: journalctl -u ${SVC} -n 30${NC}"
    fi
}

# Пункт 2 → 8. Вход по http:// при включённом HTTPS: запасной, на случай если HTTPS сломался.
# ssl.sh закрывает его сам при выпуске, продлении и синхронизации сертификата
toggle_http() {
    jk_need_installed || return
    local port was=0 to=true cfg
    port=$(get_port); cfg=$(cfg_file)
    if ! https_active; then
        echo "HTTPS выключен, поэтому Jackett и так открывается по http://. После включения HTTPS (пункт 2 → 6) http:// закроется сам."
        return
    fi
    http_open && to=false
    if [[ "$to" == "true" && -z "$(jq -r '.AdminPassword // empty' "$cfg" 2>/dev/null)" ]]; then
        echo -e "${RED}У панели нет пароля: открывать её в интернет нельзя. Сначала задайте пароль: пункт 2 → 4.${NC}"
        return
    fi
    if [[ "$to" == "false" ]] && ! curl -sk -o /dev/null --max-time 5 "https://127.0.0.1:$(awk '$1=="listen"{print $2; exit}' "${TLS_DIR}/nginx.conf" 2>/dev/null)/"; then
        echo -e "${RED}HTTPS сейчас не отвечает, поэтому http:// оставлен: иначе панель не откроется совсем. Починить: пункт 2 → 6.${NC}"
        return
    fi
    systemctl is-active --quiet "$SVC" && was=1
    systemctl stop "$SVC" 2>/dev/null      # Jackett перезаписывает настройки при выходе
    edit_config --argjson e "$to" '.AllowExternal=$e' || { (( was )) && systemctl start "$SVC"; return 1; }
    if command -v ufw &>/dev/null; then
        if [[ "$to" == "true" ]]; then ufw allow "${port}/tcp" >/dev/null 2>&1; else ufw --force delete allow "${port}/tcp" >/dev/null 2>&1; fi
    fi
    if (( was )); then
        systemctl start "$SVC"
        wait_for_panel || echo -e "${YELLOW}⚠️ Панель пока не ответила. Проверьте позже: пункт 2 → 3.${NC}"
    fi
    if [[ "$to" == "true" ]]; then
        echo -e "${GREEN}✅ Вход по http:// открыт:${NC} http://$(get_ip):${port}"
        echo "   Если страница не открывается, откройте порт ${port} (TCP) в Security List Oracle."
        echo -e "${YELLOW}   По http:// пароль передаётся без шифрования. Когда закончите, закройте вход этим же пунктом 2 → 8.${NC}"
    else
        echo -e "${GREEN}✅ Вход по http:// закрыт.${NC} Адрес: $(https_url)"
    fi
}

# Адрес панели и API key (для Lampa, TorrServer и других программ)
show_address() {
    jk_need_installed || return
    local port cfg ip k base
    port=$(get_port); cfg=$(cfg_file)
    echo -e "\n${YELLOW}=== Адрес и API key Jackett ===${NC}"
    if https_active; then
        base=$(https_url)
        echo "Адрес панели:  ${base}"
        if http_open; then echo "Запасной вход: http://$(get_ip):${port} (без шифрования; закрыть: пункт 2 → 8)"; fi
        echo "   (программы на самом сервере ходят по http://127.0.0.1:${port})"
    else
        ip=$(get_ip)
        base="http://${ip}:${port}"
        echo "Адрес панели:  ${base}"
    fi
    if [[ -f "$cfg" ]] && command -v jq &>/dev/null; then
        k=$(jq -r '.APIKey // empty' "$cfg" 2>/dev/null)
        echo "API key:       ${k:-не задан}"
        echo -e "${YELLOW}   Никому не показывайте API key: с ним можно искать через ваш Jackett.${NC}"
    else
        echo "API key:       конфиг не найден ($(cfg_file))"
    fi
    echo "Torznab-адрес: ${base}/api/v2.0/indexers/all/results/torznab/"
    echo "   (его вписывают в Lampa, TorrServer и другие программы; API key вводится в отдельное поле)"
    echo "Пароль панели: не хранится в открытом виде; сменить: пункт 2 → 4."
}

# ---- Обход Cloudflare (FlareSolverr / Byparr)

fs_need_installed() {
    if command -v docker &>/dev/null && fs_container_exists; then return 0; fi
    echo -e "${RED}FlareSolverr/Byparr не установлен. Установка: пункт 4 → 1.${NC}"
    return 1
}

fs_start() {
    fs_need_installed || return
    local i
    docker start "$FS_NAME" >/dev/null 2>&1 || { echo -e "${RED}❌ Не удалось запустить контейнер ${FS_NAME}. Смотрите: docker logs ${FS_NAME}${NC}"; return; }
    echo -n "Жду запуска ${FS_LABEL} (может занять до 1.5 минут)"
    for i in $(seq 1 45); do
        fs_ready && { echo; echo -e "${GREEN}✅ ${FS_LABEL} запущен и отвечает (${FS_URL}).${NC}"; return; }
        echo -n "."; sleep 2
    done
    echo
    echo -e "${YELLOW}⚠️ Контейнер запущен, но ${FS_LABEL} пока не ответил. Подождите пару минут и проверьте: пункт 4 → 3.${NC}"
}

fs_stop() {
    fs_need_installed || return
    docker stop "$FS_NAME" >/dev/null 2>&1
    echo -e "${GREEN}✅ ${FS_LABEL} остановлен (освобождена память).${NC}"
    echo "   Трекеры с защитой Cloudflare пока работать не будут; трекеры без неё работают как раньше."
    echo "   После перезагрузки сервера он сам не запустится. Включить: пункт 4 → 2."
}

fs_status() {
    echo -e "\n${YELLOW}📊 [СТАТУС ОБХОДЧИКА CLOUDFLARE]${NC}"
    if ! { command -v docker &>/dev/null && fs_container_exists; }; then
        echo -e "${YELLOW}FlareSolverr/Byparr не установлен (пункт 4 → 1).${NC}"
        return
    fi
    local running health cfg url
    running=$(docker inspect -f '{{.State.Running}}' "$FS_NAME" 2>/dev/null)
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$FS_NAME" 2>/dev/null)
    echo "Движок:      ${FS_LABEL}"
    echo "Контейнер:   ${FS_NAME}, $([[ "$running" == "true" ]] && echo 'запущен' || echo 'остановлен') (здоровье: ${health:--})"
    if [[ "$running" == "true" ]]; then
        if fs_ready; then
            echo -e "Ответ:       ${GREEN}отвечает${NC} (${FS_URL})"
        else
            echo -e "Ответ:       ${RED}не отвечает${NC} (после запуска может понадобиться до 1.5 минут)"
        fi
        echo "Память:      $(timeout 10 docker stats --no-stream --format '{{.MemUsage}} ({{.MemPerc}})' "$FS_NAME" 2>/dev/null || echo 'нет данных')"
    fi
    cfg=$(cfg_file)
    if [[ -f "$cfg" ]] && command -v jq &>/dev/null; then
        url=$(jq -r '.FlareSolverrUrl // empty' "$cfg" 2>/dev/null)
        echo "Адрес в Jackett: ${url:-не задан}"
    fi
    echo "Сервер:      RAM $(ram_mb) МБ, swap $(swap_mb) МБ"
    if fsu_active; then
        echo "Обновление:  автоматически, каждую ночь"
        echo "             проверка:  $(cat "${FSU_DIR}/last" 2>/dev/null || echo 'ещё не было')"
        [[ -s "${FSU_DIR}/updated" ]] && echo "             обновлён:  $(cat "${FSU_DIR}/updated")"
    else
        echo "Обновление:  автоматическое выключено (включить: пункт 4 → 4)"
    fi
}

# ---- Подменю

jackett_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== Jackett ===${NC}"
        if systemctl is-active --quiet "$SVC"; then
            echo "1. Остановить Jackett"
        else
            echo "1. Запустить Jackett"
        fi
        echo "2. Перезапустить Jackett"
        echo "3. Статус Jackett (служба, порт, HTTPS, Indexers, память)"
        echo "4. Настроить: API key, пароль панели, External access, CORS"
        echo "5. Показать адрес и API key"
        echo "6. HTTPS: включить или обновить (откроется ssl.sh)"
        if warmup_active; then
            echo "7. Выключить фоновую проверку трекеров"
        else
            echo "7. Включить фоновую проверку трекеров (для Lampa: «Только доступные»)"
        fi
        if ! https_active; then echo "8. Вход по http://: открыт (закроется сам, когда включите HTTPS)"
        elif http_open; then echo "8. Вход по http://: открыт (закрыть)"
        else echo "8. Вход по http://: закрыт (открыть, если HTTPS сломался)"; fi
        echo "0. Назад"
        read -rp "Выберите [0-8]: " c || return
        case "$c" in
            1) if systemctl is-active --quiet "$SVC"; then jk_stop; else jk_start; fi ;;
            2) jk_restart ;;
            3) show_status ;;
            4) configure_basic ;;
            5) show_address ;;
            6) run_ssl_script ;;
            7) if warmup_active; then warmup_disable; else warmup_enable; fi ;;
            8) toggle_http ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

indexers_menu() {
    local c
    while true; do
        echo -e "\n${YELLOW}=== Indexers (трекеры) ===${NC}"
        echo "1. Восстановить папку Indexers (из папки или архива)"
        echo "2. Сохранить Indexers в архив (резервная копия)"
        echo "0. Назад"
        read -rp "Выберите [0-2]: " c || return
        case "$c" in
            1) restore_indexers ;;
            2) backup_indexers ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

cloudflare_menu() {
    local c running have max
    while true; do
        echo -e "\n${YELLOW}=== Обход Cloudflare (FlareSolverr / Byparr) ===${NC}"
        # Пункты 2-4 показываются только когда FlareSolverr или Byparr уже установлен (контейнер есть)
        have=0; running=""
        if command -v docker &>/dev/null && fs_container_exists; then
            have=1
            running=$(docker inspect -f '{{.State.Running}}' "$FS_NAME" 2>/dev/null)
        fi
        echo "1. Установить / сменить FlareSolverr или Byparr (ошибка \"Challenge detected\")"
        if (( have )); then
            if [[ "$running" == "true" ]]; then
                echo "2. Остановить ${FS_LABEL} (освободить память)"
            else
                echo "2. Запустить ${FS_LABEL}"
            fi
            echo "3. Статус обходчика (контейнер, ответ, память, обновление)"
            if fsu_active; then
                echo "4. Выключить автообновление ${FS_LABEL}"
            else
                echo "4. Включить автообновление ${FS_LABEL} (каждую ночь, с откатом)"
            fi
            max=4
        else
            max=1
        fi
        echo "0. Назад"
        read -rp "Выберите [0-${max}]: " c || return
        # Скрытые пункты 2-4 без установки не работают: считаются неверными
        if (( ! have )) && [[ "$c" == [2-4] ]]; then c="x"; fi
        case "$c" in
            1) install_flaresolverr ;;
            2) if [[ "$running" == "true" ]]; then fs_stop; else fs_start; fi ;;
            3) fs_status ;;
            4) fsu_toggle ;;
            0|"") return ;;
            *) echo -e "${RED}Неверный пункт.${NC}" ;;
        esac
    done
}

# Обходчик уже стоит (например, от прежней версии скрипта): автообновление включается само, если его не выключали
[[ -n "$FSU_OFF" ]] || fsu_enable

while true; do
    print_home
    echo "1. Установка (Jackett, обход Cloudflare, RuTor для Lampa, HTTPS)"
    echo "2. Jackett (запуск, статус, настройка, HTTPS)"
    echo "3. Indexers (восстановить, сохранить)"
    echo "4. Обход Cloudflare (FlareSolverr / Byparr)"
    echo "5. Удаление (вернуть систему к состоянию до установки)"
    echo "0. Выход"
    read -rp "Выберите действие [0-5]: " choice || exit 0

    case $choice in
        1) install_jackett ;;
        2) jackett_menu ;;
        3) indexers_menu ;;
        4) cloudflare_menu ;;
        5) uninstall_jackett ;;
        0) echo "Выход."; exit 0 ;;
        *) echo -e "${RED}Неверный пункт меню.${NC}" ;;
    esac
done
