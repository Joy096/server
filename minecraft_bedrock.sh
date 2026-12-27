#!/bin/bash

#=============================================================================
# Скрипт для установки и управления серверами Minecraft Bedrock Edition
# Автоматизирует установку, настройку и управление серверами
# Работает в режиме управления несколькими серверами.
#=============================================================================

# --- Глобальные переменные/настройки ---

# Пользователь для запуска серверов
SERVER_USER="minecraft"

# Настройки резервного копирования (глобальные для всех серверов)
BACKUP_DIR="/opt/minecraft_bds_backups"
# Сколько копий хранить, решает detect_hw (KEEP_LAST, KEEP_DAYS, KEEP_WEEKS)
# Что попадает в копию: данные сервера без файлов самой игры
DATA_ITEMS=(worlds server.properties permissions.json allowlist.json whitelist.json valid_known_packs.json config
    behavior_packs resource_packs development_behavior_packs development_resource_packs world_templates)

# Настройки Google Drive (rclone)
RCLONE_REMOTE_NAME="gdrive"  # Имя remote в rclone config
GDRIVE_BACKUP_DIR="minecraft_bds_backups"  # Папка на Google Drive

# Настройки мультисерверного режима
SERVERS_CONFIG_DIR="/etc/minecraft_servers"
SERVERS_CONFIG_FILE="$SERVERS_CONFIG_DIR/servers.conf"
SERVERS_BASE_DIR="/opt/minecraft_servers" # Базовая директория для всех серверов

# Переменные для ТЕКУЩЕГО АКТИВНОГО СЕРВЕРА (загружаются из конфига)
ACTIVE_SERVER_ID=""         # ID активного сервера (например, "main")
DEFAULT_INSTALL_DIR=""      # Путь к папке активного сервера
SERVICE_NAME=""             # Имя systemd сервиса активного сервера
SERVICE_FILE=""             # Полный путь к файлу сервиса активного сервера
SERVER_PORT=""              # Порт активного сервера

# Служебные пути
SCRIPT_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/minecraft_bedrock.sh"
SELF_LOCAL="/usr/local/lib/minecraft_bedrock/minecraft_bedrock.sh"  # копия скрипта для cron и таймеров
STOP_HELPER="/usr/local/lib/minecraft_bedrock/stop.sh"              # корректная остановка (ExecStop)
UNIT_DIR="/etc/systemd/system"
STATE_DIR="/var/lib/minecraft_bedrock"
RUN_DIR="/run/minecraft_bedrock"                                    # ответы консоли сервера
LOCK_FILE="/run/minecraft_bedrock.lock"
PROPS_TEMPLATE="server.properties.default"                           # файл настроек из установленной версии игры
BOX64_CACHE_DIR="/var/cache/minecraft_box64"
IPTABLES_FILE="/etc/iptables/rules.v4"                              # правила, которые Oracle загружает при старте
SYSCTL_FILE="/etc/sysctl.d/99-minecraft-bedrock.conf"
WORLD_TOOL="/usr/local/lib/minecraft_bedrock/world.py"                # перенос миров с планшета
PANEL_DIR="/usr/local/lib/minecraft_bedrock/panel"                    # программа и страница веб-панели
PANEL_CONF="/etc/minecraft_panel"                                   # порт, пользователи, сертификат веб-панели
PANEL_USER="mcpanel"
PANEL_STATE="/var/lib/minecraft_panel"                              # загруженный файл мира, вывод заданий
PANEL_SERVICE="minecraft-panel.service"
PANEL_SUDOERS="/etc/sudoers.d/minecraft-panel"
TUNING_FILE="$SERVERS_CONFIG_DIR/tuning.conf"                       # профиль Box64 и отметки об оптимизации
HTTP_UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
LOW_PRIO=(nice -n 19 ionice -c 3)                                   # архивирование не должно мешать игре

# Состояние во время работы
AUTO_MODE=false     # true: запуск из cron или systemd, вопросы не задаются
LOCK_DEPTH=0
BDS_HOLD=false
BDS_HOLD_LIST=""
LAST_BACKUP_FILE=""
PUBLIC_IP=""
PUBLIC_IP_TRIED=""
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# --- Утилитарные функции ---

# Функция для вывода информационных сообщений
msg() {
    echo -e "🔹 $1"
}

# Функция для вывода предупреждений
warning() {
    echo -e "⚠️ $1"
}

# Функция для вывода ошибок и завершения скрипта
error() {
    echo -e "❌ $1" >&2
    # Не выходим из скрипта при ошибке внутри функции,
    # чтобы можно было обработать ее в вызывающем коде, если нужно.
    # Используйте 'return 1' в функциях и проверяйте '$?'
    # Для фатальных ошибок, где продолжение невозможно, можно оставить exit 1
    # или обрабатывать выше. Пока оставим вывод в stderr.
    # exit 1 # Раскомментируйте, если ошибка должна быть фатальной
}

# Проверка прав root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "❌ Этот скрипт нужно запускать с правами root (используйте sudo)." >&2
        exit 1 # Запуск без root - фатально
    fi
}

# --- Общие служебные функции ---

# Вопрос да/нет. $2 = Y или N: что означает Enter. В автоматическом режиме всегда «нет».
ask_yn() {
    local text="$1" def="${2:-N}" ans hint
    [ "$AUTO_MODE" = true ] && return 1
    if [ "$def" = "Y" ]; then hint="[Y/n, Enter = Y (да)]"; else hint="[y/N, Enter = N (нет)]"; fi
    read -r -p "$text $hint: " ans
    ans=${ans:-$def}
    [[ "$ans" =~ ^(Y|y|Д|д|yes|YES|да|Да|ДА)$ ]]
}

# ID всех серверов из конфигурации, по одному в строке
server_ids() {
    [ -f "$SERVERS_CONFIG_FILE" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$SERVERS_CONFIG_FILE" | cut -d':' -f1
}

# Блокировка: бэкап, обновление и восстановление не выполняются одновременно.
# $1 = сколько секунд ждать (0 = не ждать). Повторный вызов внутри той же операции разрешён.
acquire_lock() {
    if [ "$LOCK_DEPTH" -gt 0 ]; then LOCK_DEPTH=$((LOCK_DEPTH + 1)); return 0; fi
    exec 9>"$LOCK_FILE" || return 1
    if ! flock -w "${1:-0}" 9; then exec 9>&-; return 1; fi
    LOCK_DEPTH=1
}
release_lock() {
    [ "$LOCK_DEPTH" -gt 0 ] || return 0
    LOCK_DEPTH=$((LOCK_DEPTH - 1))
    if [ "$LOCK_DEPTH" -eq 0 ]; then exec 9>&-; fi
    return 0
}

# --- Определение железа и подбор настроек ---

# HW_CLASS: arm (Ampere), micro (x86, меньше 2 ГБ памяти), x86 (остальные)
detect_hw() {
    HW_ARCH=$(uname -m)
    HW_CPUS=$(nproc 2>/dev/null || echo 1)
    HW_RAM_MB=$(awk '/^MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
    case "$HW_ARCH" in
        aarch64|arm64) HW_CLASS="arm" ;;
        *) if [ "$HW_RAM_MB" -lt 2000 ]; then HW_CLASS="micro"; else HW_CLASS="x86"; fi ;;
    esac
    TUNE_TICK=4; TUNE_THREADS=$HW_CPUS; TUNE_IDLE=30; TUNE_PLAYERS=10; ZIP_LEVEL=6
    KEEP_LAST=3; KEEP_DAYS=7; KEEP_WEEKS=4
    if [ "$HW_CLASS" = "micro" ]; then
        TUNE_VIEW=8; TUNE_PLAYERS=5; TUNE_IDLE=15; ZIP_LEVEL=1; KEEP_DAYS=0; KEEP_WEEKS=0
    elif [ "$HW_RAM_MB" -ge 7000 ]; then
        TUNE_VIEW=16
    else
        TUNE_VIEW=12
    fi
}

hw_text() {
    local name
    case "$HW_CLASS" in
        arm) name="ARM (Ampere), игра идёт через Box64" ;;
        micro) name="x86 с малой памятью (Micro)" ;;
        *) name="x86" ;;
    esac
    echo "$name, ядер: $HW_CPUS, память: $HW_RAM_MB МБ"
}

backup_policy_text() {
    if [ "$KEEP_DAYS" -gt 0 ]; then
        echo "последние $KEEP_LAST, плюс по одной за $KEEP_DAYS дней и $KEEP_WEEKS недели"
    else
        echo "последние $KEEP_LAST"
    fi
}

# Сохранённые параметры оптимизации (файл КЛЮЧ=значение)
tune_get() { awk -F= -v k="$1" '$1==k {v=$2} END {print v}' "$TUNING_FILE" 2>/dev/null; }
tune_set() {
    local tmp
    [ -d "$SERVERS_CONFIG_DIR" ] || return 0
    tmp=$(mktemp) || return 1
    awk -F= -v k="$1" '$1!=k' "$TUNING_FILE" 2>/dev/null > "$tmp"
    [ -n "$2" ] && echo "$1=$2" >> "$tmp"
    cat "$tmp" > "$TUNING_FILE"; rm -f "${tmp:?}"
}

# Строки «параметр текущее новое» для активного сервера (только те, что меняются)
tuning_changes() {
    local f="$DEFAULT_INSTALL_DIR/server.properties" key new cur
    while read -r key new; do
        cur=$(get_property "$key" "$f" "")
        # Лимит игроков только уменьшаем: меньшее значение мог поставить сам владелец
        if [ "$key" = "max-players" ] && [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -le "$new" ]; then continue; fi
        [ "$cur" = "$new" ] || echo "$key ${cur:--} $new"
    done <<< "tick-distance $TUNE_TICK
view-distance $TUNE_VIEW
max-threads $TUNE_THREADS
max-players $TUNE_PLAYERS
player-idle-timeout $TUNE_IDLE"
}

apply_tuning() {
    local f="$DEFAULT_INSTALL_DIR/server.properties" key cur new
    [ -f "$f" ] || return 1
    while read -r key cur new; do
        [ -n "$key" ] && set_property "$key" "$new" "$f"
    done <<< "$(tuning_changes)"
    tune_set "SERVER_${ACTIVE_SERVER_ID}" "$HW_CLASS-$HW_CPUS"
}

# Подкачка: на Micro без неё игру может завершить система, на больших серверах это страховка
offer_swap() {
    local swap_mb free_mb f="/swapfile" size=2048
    swap_mb=$(awk '/^SwapTotal/ {printf "%d", $2/1024}' /proc/meminfo)
    if [ "$swap_mb" -gt 0 ]; then msg "Swap уже есть: $swap_mb МБ."; return 0; fi
    free_mb=$(df -Pm / | awk 'NR==2 {print $4}')
    if [ "$free_mb" -lt $((size + 3072)) ]; then warning "Swap не создан: на диске мало места ($free_mb МБ)."; return 1; fi
    [ -e "$f" ] && f="/swapfile.minecraft"
    [ -e "$f" ] && { warning "Файл $f уже есть, но swap выключен. Включите его вручную."; return 1; }
    ask_yn "Swap (подкачки) нет. Создать файл $size МБ ($f)?" Y || return 0
    if (umask 077; fallocate -l "${size}M" "$f" 2>/dev/null || dd if=/dev/zero of="$f" bs=1M count="$size" status=none) \
        && mkswap "$f" >/dev/null 2>&1 && swapon "$f" 2>/dev/null; then
        grep -qF "$f none swap" /etc/fstab || echo "$f none swap sw 0 0" >> /etc/fstab
        msg "✅ Swap включён."
        if [ "$HW_CLASS" != "micro" ]; then
            echo "vm.swappiness=10" > "$SYSCTL_FILE"; sysctl -q -p "$SYSCTL_FILE" 2>/dev/null
        fi
    else
        swapoff "$f" 2>/dev/null; rm -f "${f:?}"; warning "Не удалось включить swap."
    fi
    return 0
}

choose_box64_profile() {
    local cur choice p
    cur=$(tune_get BOX64_PROFILE); cur=${cur:-default}
    echo ""; echo "Профиль Box64 (сейчас: $cur):"
    echo "1. default: обычный, рекомендуется"
    echo "2. safe: медленнее, если сервер падает"
    echo "3. fast: быстрее, но рискованнее; сначала сделайте резервную копию"
    read -r -p "Ваш выбор [Enter = оставить $cur]: " choice
    case "$choice" in 1) p=default ;; 2) p=safe ;; 3) p=fast ;; *) return 0 ;; esac
    tune_set BOX64_PROFILE "$p"
    ensure_units
    msg "Профиль Box64: $p. Начнёт действовать после перезапуска сервера."
}

# Пункт меню «Оптимизация под этот сервер»
optimize_server() {
    if ! is_server_installed; then error "Сервер не установлен."; return 1; fi
    local changes key cur new
    msg "--- Оптимизация под этот сервер (ID: $ACTIVE_SERVER_ID) ---"
    msg "Определено: $(hw_text)"
    changes=$(tuning_changes)
    if [ -z "$changes" ]; then
        msg "✅ Настройки игры уже подходят этому серверу."
        tune_set "SERVER_${ACTIVE_SERVER_ID}" "$HW_CLASS-$HW_CPUS"
    else
        echo "   параметр: было → станет"
        while read -r key cur new; do echo "   $key: $cur → $new"; done <<< "$changes"
        if ask_yn "Применить?" Y; then
            apply_tuning && msg "✅ Настройки записаны."
            offer_restart
        else
            tune_set "SERVER_${ACTIVE_SERVER_ID}" "$HW_CLASS-$HW_CPUS"
            msg "Оставлено как было."
        fi
    fi
    offer_swap
    if [ "$HW_CLASS" = "arm" ] && [ "$1" != "short" ]; then choose_box64_profile; fi
    return 0
}

# При запуске меню: один раз предложить настройку серверам, которые ещё не настроены под это железо
offer_tuning() {
    local id keep="$ACTIVE_SERVER_ID" ids=()
    mapfile -t ids < <(server_ids)
    for id in "${ids[@]}"; do
        [ "$(tune_get "SERVER_$id")" = "$HW_CLASS-$HW_CPUS" ] && continue
        load_server_config "$id" >/dev/null && is_server_installed || continue
        optimize_server short
    done
    [ -n "$keep" ] && load_server_config "$keep" >/dev/null
    return 0
}

offer_restart() {
    systemctl is-active --quiet "$SERVICE_NAME" || return 0
    if ask_yn "Изменения вступят в силу после перезапуска. Перезапустить сервер сейчас? Игроков отключит" N; then restart_server; fi
}

# --- Копия скрипта на сервере и задания ---

# Задания cron и таймеры запускают копию скрипта с диска, а не скачивают его каждый раз.
valid_self() { [ -s "$1" ] && head -1 "$1" | grep -q '^#!/bin/bash' && tail -n 3 "$1" | grep -q '^exit 0' && bash -n "$1" 2>/dev/null; }

put_self_copy() {
    local tmp="${SELF_LOCAL}.new"
    mkdir -p "$(dirname "$SELF_LOCAL")" "$STATE_DIR"
    install -m 755 "$1" "$tmp" && mv -f "$tmp" "$SELF_LOCAL" && touch "$STATE_DIR/self_update"
}

# Раз в сутки (или если копии нет) взять свежую версию с GitHub
refresh_self_copy() {
    local tmp
    if [ -f "$SELF_LOCAL" ] && [ -n "$(find "$STATE_DIR/self_update" -mmin -1440 2>/dev/null)" ]; then return 0; fi
    mkdir -p "$STATE_DIR"; touch "$STATE_DIR/self_update"
    tmp=$(mktemp) || return 1
    if curl -fsSL --compressed --max-time 60 -o "$tmp" "$SCRIPT_URL" && valid_self "$tmp"; then put_self_copy "$tmp"; fi
    rm -f "${tmp:?}"
    world_tool refresh; panel_refresh
    [ -f "$SELF_LOCAL" ]
}

# При запуске меню: сохранить на диск ту версию, которую запустил владелец
install_self_copy() {
    if [ -f "${BASH_SOURCE[0]}" ] && valid_self "${BASH_SOURCE[0]}"; then
        cmp -s "${BASH_SOURCE[0]}" "$SELF_LOCAL" || { put_self_copy "${BASH_SOURCE[0]}" && { world_tool refresh; panel_refresh; }; }
    else
        refresh_self_copy
    fi
}

# Задания cron помечены в конце строки: «# метка». Сравниваем метку целиком, чтобы main не задевал main_2
cron_has() { crontab -l 2>/dev/null | awk -v m="# $1" 'length($0)>=length(m) && substr($0,length($0)-length(m)+1)==m {f=1} END {exit !f}'; }
cron_without() { crontab -l 2>/dev/null | awk -v m="# $1" '!(length($0)>=length(m) && substr($0,length($0)-length(m)+1)==m)'; }
cron_apply() { local new; new=$(cat); printf '%s\n' "$new" | crontab -; }
cron_remove() { cron_has "$1" || return 0; cron_without "$1" | cron_apply; }
cron_set() { { cron_without "$1"; echo "$2"; } | cron_apply; }

# Строка cron: $1 расписание, $2 аргументы скрипта, $3 журнал (новое сверху), $4 метка
cron_line() {
    echo "$1 tmp=\$(mktemp); /bin/bash $SELF_LOCAL $2 > \$tmp 2>&1; { cat \$tmp; cat $3 2>/dev/null || true; } > $3.new && mv $3.new $3; rm -f \$tmp # $4"
}

# Старые задания скачивали весь скрипт при каждом запуске. Переводим их на копию с диска
migrate_jobs() {
    [ -f "$SELF_LOCAL" ] || return 0
    local re="s#curl -Ls [^ ]*minecraft_bedrock\\.sh | bash -s -- #/bin/bash $SELF_LOCAL #" cur f reload=false
    cur=$(crontab -l 2>/dev/null)
    if grep -q 'curl -Ls [^ ]*minecraft_bedrock\.sh | bash -s --' <<< "$cur"; then
        sed "$re" <<< "$cur" | cron_apply && msg "Задания cron переведены на локальную копию скрипта."
    fi
    for f in "$UNIT_DIR"/minecraft-backup-timer@*.service; do
        if [ -f "$f" ] && grep -q 'curl -Ls' "$f"; then sed -i "$re" "$f"; reload=true; fi
    done
    # Прежний монитор журналов для Bedrock не работал
    for f in "$UNIT_DIR"/minecraft-backup-monitor@*.service; do
        [ -f "$f" ] || continue
        systemctl disable --now "$(basename "$f")" >/dev/null 2>&1
        rm -f "${f:?}"; reload=true
    done
    rm -f /usr/local/bin/mc-log-monitor.sh
    $reload && systemctl daemon-reload
    return 0
}

# Удалить все задания сервера с ID $1
remove_server_jobs() {
    cron_remove "minecraft_autoupdate_$1"
    cron_remove "minecraft_autobackup_$1"
    cron_remove "minecraft_emptybackup_$1"
    remove_backup_timer "$1"
    if [ -d "$STATE_DIR/move_$1" ]; then rm -rf "${STATE_DIR:?}/move_$1"; systemctl disable --now "minecraft-move@$1.service" >/dev/null 2>&1; fi
    tune_set "SERVER_$1" ""
}

# --- Консоль сервера ---

# Полное имя screen-сессии активного сервера. Короткое имя screen ищет по началу: bds_main совпало бы с bds_main_2
screen_target() {
    sudo -u "$SERVER_USER" screen -ls 2>/dev/null | awk '{print $1}' | grep -E "^[0-9]+\.${SERVICE_NAME%.service}$" | head -n 1 | grep .
}

# Команда screen для консоли активного сервера. -U: кириллица в командах
bds_screen() {
    local target
    target=$(screen_target) || return 1
    sudo -u "$SERVER_USER" screen -U -S "$target" -p 0 -X "$@"
}

# Отправить команду в консоль без ожидания ответа. Знаки \ ^ $ для screen особые, их экранируем
bds_send() { bds_screen stuff "$(sed 's/[\\^$]/\\&/g' <<< "$1")"$'\r'; }

# Включить запись консоли в файл в памяти (BDS_LOG). Повторный вызов ничего не меняет
bds_log_on() {
    BDS_LOG="$RUN_DIR/${SERVICE_NAME%.service}.log"
    systemctl is-active --quiet "$SERVICE_NAME" || return 1
    mkdir -p "$RUN_DIR" && chown "$SERVER_USER":"$SERVER_USER" "$RUN_DIR" && chmod 750 "$RUN_DIR"
    [ -f "$BDS_LOG" ] || install -o "$SERVER_USER" -g "$SERVER_USER" -m 640 /dev/null "$BDS_LOG" || return 1
    bds_screen logfile "$BDS_LOG" >/dev/null || return 1
    bds_screen logfile flush 1 >/dev/null; bds_screen log on >/dev/null
    # Журнал не растёт: оставляем последние 64 КБ
    if [ "$(stat -c%s "$BDS_LOG")" -gt 524288 ]; then
        local tail; tail=$(tail -c 65536 "$BDS_LOG"); printf '%s\n' "$tail" > "$BDS_LOG"
    fi
    return 0
}

# Отправить команду и напечатать ответ. $2 = что ждать (регулярное выражение), $3 = сколько секунд
bds_query() {
    local cmd="$1" re="$2" limit="${3:-6}" from i found=1
    bds_log_on || return 1
    from=$(($(stat -c%s "$BDS_LOG") + 1))
    bds_send "$cmd" || return 1
    for ((i = 0; i < limit * 2; i++)); do
        sleep 0.5
        if tail -c "+$from" "$BDS_LOG" | tr -d '\r' | grep -qiE "$re"; then found=0; sleep 1; break; fi
    done
    tail -c "+$from" "$BDS_LOG" | clean_console
    return $found
}

# Убрать управляющие знаки из вывода консоли
clean_console() { tr -d '\r' | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }

# Количество игроков: число или unknown, если консоль не ответила
get_player_count() {
    local out n
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then echo 0; return 0; fi
    out=$(bds_query "list" 'There are [0-9]+/[0-9]+ players') || { echo unknown; return 1; }
    n=$(sed -nE 's/.*There are ([0-9]+)\/.*/\1/p' <<< "$out" | tail -n 1)
    echo "${n:-unknown}"
}

# Попросить сервер придержать запись мира. Список файлов с размерами попадает в BDS_HOLD_LIST
bds_save_hold() {
    local out i
    BDS_HOLD_LIST=""
    screen_target >/dev/null || return 1
    BDS_HOLD=true
    bds_query "save hold" 'Saving|already|not been completed' 5 >/dev/null
    for ((i = 0; i < 20; i++)); do
        if out=$(bds_query "save query" '(/db/[^:,]+|level\.dat):[0-9]+' 3); then
            BDS_HOLD_LIST=$(grep -E '(/db/[^:,]+|level\.dat):[0-9]+' <<< "$out" | tail -n 1)
            return 0
        fi
        # Консоль совсем молчит: ждать дальше нет смысла
        if [ "$i" -ge 3 ] && ! grep -v 'save query' <<< "$out" | grep -qiE 'save|complete'; then break; fi
    done
    bds_save_resume
    return 1
}

bds_save_resume() {
    local i
    [ "$BDS_HOLD" = true ] || return 0
    BDS_HOLD=false
    for i in 1 2 3; do
        bds_query "save resume" 'resumed' 5 >/dev/null && return 0
        systemctl is-active --quiet "$SERVICE_NAME" || return 0
    done
    warning "Сервер не подтвердил «save resume». Если мир перестал сохраняться, перезапустите сервер."
    return 1
}

# --- Функции для работы с Google Drive (rclone) ---

# Проверка установлен ли rclone
is_rclone_installed() {
    command -v rclone &>/dev/null
}

# Проверка настроен ли remote для Google Drive
is_gdrive_configured() {
    if ! is_rclone_installed; then
        return 1
    fi
    rclone listremotes 2>/dev/null | grep -q "^${RCLONE_REMOTE_NAME}:"
}

# Установка rclone
install_rclone() {
    msg "Установка rclone..."
    
    if is_rclone_installed; then
        msg "rclone уже установлен: $(rclone version | head -1)"
        return 0
    fi
    
    # Установка через официальный скрипт
    if curl -s https://rclone.org/install.sh | sudo bash; then
        msg "✅ rclone успешно установлен!"
        return 0
    else
        error "Не удалось установить rclone"
        return 1
    fi
}

# Настройка Google Drive в rclone
setup_gdrive_rclone() {
    msg "--- Настройка Google Drive для резервных копий ---"
    
    # Проверяем/устанавливаем rclone
    if ! is_rclone_installed; then
        if ! install_rclone; then
            return 1
        fi
    fi
    
    # Проверяем, настроен ли уже
    if is_gdrive_configured; then
        msg "Google Drive уже настроен (remote: ${RCLONE_REMOTE_NAME})"
        read -p "Хотите перенастроить? (yes/no): " RECONFIGURE
        if [[ "$RECONFIGURE" != "yes" ]]; then
            return 0
        fi
        # Удаляем старый remote
        rclone config delete "$RCLONE_REMOTE_NAME" 2>/dev/null
    fi
    
    msg ""
    msg "Для настройки Google Drive нужно авторизоваться."
    msg "Есть два способа:"
    msg ""
    msg "1. Автоматический (если есть браузер на этом сервере)"
    msg "2. Ручной (если сервер без GUI - нужен браузер на другом ПК)"
    msg ""
    
    echo ""
    echo "Выберите способ авторизации:"
    echo "1. Автоматический (браузер на сервере)"
    echo "2. Ручной (браузер на другом ПК)"
    read -p "Ваш выбор [2]: " auth_choice
    auth_choice=${auth_choice:-2}
    
    if [[ "$auth_choice" == "1" ]]; then
        # Автоматическая авторизация
        msg "Запуск настройки rclone..."
        msg "Следуйте инструкциям в браузере."
        rclone config create "$RCLONE_REMOTE_NAME" drive
    else
        # Ручная авторизация для headless сервера
        msg ""
        msg "=== Инструкция для ручной авторизации ==="
        msg ""
        msg "1. Скачайте rclone для Windows:"
        msg "   https://rclone.org/downloads/"
        msg "   (выберите Windows - AMD64 - 64 Bit)"
        msg ""
        msg "2. Распакуйте архив в любую папку"
        msg ""
        msg "3. Откройте терминал (PowerShell) из этой папки:"
        msg "   ПКМ в папке → 'Открыть в Терминале'"
        msg ""
        msg "4. Выполните команду:"
        msg "   .\\\\rclone authorize \"drive\""
        msg ""
        msg "5. Авторизуйтесь в браузере (откроется автоматически)"
        msg "   В браузере появится 'Success!' — это нормально"
        msg ""
        msg "6. Вернитесь в терминал PowerShell — там появится токен:"
        msg "   Paste the following into your remote machine --->"
        msg "   {\"access_token\":\"...\",\"refresh_token\":\"...\"}"
        msg "   <---End paste"
        msg ""
        msg "7. Скопируйте токен из ТЕРМИНАЛА (строку от { до })"
        msg ""
        read -p "Нажмите Enter когда будете готовы ввести токен..."
        
        echo ""
        echo "Вставьте токен (строка вида {\"access_token\":\"...\",\"...\"}):"
        read -r gdrive_token
        
        if [ -z "$gdrive_token" ]; then
            error "Токен не введён"
            return 1
        fi
        
        # Создаём remote с токеном
        msg "Настройка Google Drive с указанным токеном..."
        
        # Создаём конфигурацию напрямую
        local config_dir="${HOME}/.config/rclone"
        local config_file="$config_dir/rclone.conf"
        mkdir -p "$config_dir"
        
        # Удаляем старую секцию если есть
        if [ -f "$config_file" ]; then
            # Создаём временный файл без секции gdrive
            sed -i "/^\[$RCLONE_REMOTE_NAME\]/,/^\[/{ /^\[/!d; /^\[$RCLONE_REMOTE_NAME\]/d }" "$config_file" 2>/dev/null || true
        fi
        
        # Добавляем новую конфигурацию
        cat >> "$config_file" << EOF

[$RCLONE_REMOTE_NAME]
type = drive
token = $gdrive_token
EOF
        
        msg "Конфигурация создана."
    fi
    
    # Проверяем подключение
    msg "Проверка подключения к Google Drive..."
    if rclone lsd "${RCLONE_REMOTE_NAME}:" &>/dev/null; then
        msg "✅ Google Drive успешно настроен!"
        
        # Создаём папку для бэкапов
        msg "Создание папки для резервных копий: ${GDRIVE_BACKUP_DIR}"
        rclone mkdir "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}" 2>/dev/null
        
        return 0
    else
        error "Не удалось подключиться к Google Drive"
        return 1
    fi
}

# Загрузка файла на Google Drive
upload_to_gdrive() {
    local local_file="$1"
    local remote_path="${2:-$GDRIVE_BACKUP_DIR}"
    
    if [ ! -f "$local_file" ]; then
        error "Файл не найден: $local_file"
        return 1
    fi
    
    if ! is_gdrive_configured; then
        error "Google Drive не настроен. Сначала выполните настройку."
        return 1
    fi
    
    local filename=$(basename "$local_file")
    local file_size=$(du -h "$local_file" | cut -f1)
    msg "Загрузка на Google Drive: $filename ($file_size)"
    msg "Путь: ${RCLONE_REMOTE_NAME}:${remote_path}/"
    
    # Выполняем загрузку с выводом ошибок
    local upload_output
    upload_output=$(rclone copy "$local_file" "${RCLONE_REMOTE_NAME}:${remote_path}/" --progress 2>&1)
    local upload_status=$?
    
    if [ $upload_status -eq 0 ]; then
        msg "✅ Файл загружен на Google Drive"
        return 0
    else
        error "Ошибка загрузки на Google Drive"
        echo "$upload_output" >&2
        return 1
    fi
}

# Скачивание файла с Google Drive
download_from_gdrive() {
    local remote_file="$1"
    local local_dir="$2"
    
    if ! is_gdrive_configured; then
        error "Google Drive не настроен."
        return 1
    fi
    
    msg "Скачивание с Google Drive: $remote_file"
    
    if rclone copy "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/${remote_file}" "$local_dir" --progress; then
        msg "✅ Файл скачан"
        return 0
    else
        error "Ошибка скачивания с Google Drive"
        return 1
    fi
}

# Список бэкапов на Google Drive
list_gdrive_backups() {
    local server_filter="$1"  # Опционально: фильтр по server_id
    
    if ! is_gdrive_configured; then
        error "Google Drive не настроен."
        return 1
    fi
    
    msg "--- Резервные копии на Google Drive ---"
    
    if [ -n "$server_filter" ]; then
        rclone ls "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/" 2>/dev/null | grep "backup_${server_filter}_" | sort -t_ -k3 -r
    else
        rclone ls "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/" 2>/dev/null | grep "backup_" | sort -t_ -k3 -r
    fi
}

rotate_gdrive_backups() {
    is_gdrive_configured || return 0
    local old=() f
    mapfile -t old < <(rclone lsf "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/" 2>/dev/null | backups_to_delete)
    for f in "${old[@]}"; do
        rclone deletefile "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/${f:?}" 2>/dev/null && msg "Удалён с Google Drive: $f"
    done
    return 0
}

# --- Функции автообновления ---

# Печатает ссылку на последнюю версию (официальный список загрузок Minecraft)
get_latest_bedrock_version_info() {
    local api="https://net-secondary.web.minecraft-services.net/api/v1.0/download/links" link
    link=$(curl -s -A "$HTTP_UA" --max-time 20 "$api" | jq -r '.result.links[]? | select(.downloadType == "serverBedrockLinux") | .downloadUrl' 2>/dev/null | head -n 1)
    if [ -z "$link" ]; then
        link=$(curl -s -A "$HTTP_UA" --max-time 20 "https://www.minecraft.net/en-us/download/server/bedrock" | grep -oE 'https://[^"]*bin-linux/bedrock-server-[0-9.]+\.zip' | head -n 1)
    fi
    # Программу берём только с серверов Minecraft
    [[ "$link" =~ ^https://([a-z0-9-]+\.)*(minecraft\.net|minecraft\.azureedge\.net)/.*bedrock-server-[0-9.]+\.zip$ ]] || return 1
    echo "$link"
}

# Ядро обновления. $1 = zip с новой версией, $2 = номер версии (необязательно).
# Пока новая версия не проверена и не распакована рядом, работающий сервер не трогаем.
perform_update_core() {
    if ! acquire_lock 1800; then error "Сейчас выполняется другая операция (бэкап или восстановление)."; return 1; fi
    local rc
    _perform_update "$1" "$2"; rc=$?
    release_lock
    return $rc
}

_perform_update() {
    local zip="$1" ver="$2" base new old item moved=() was_running=false players
    base=$(dirname "${DEFAULT_INSTALL_DIR:?}")
    new="$base/.new_${ACTIVE_SERVER_ID:?}"; old="$base/.old_${ACTIVE_SERVER_ID:?}"

    msg "--- Обновление сервера '$ACTIVE_SERVER_ID' ---"
    # Прошлое обновление оборвалось (например, отключением питания): миры могут лежать там
    if [ -d "$old" ] || [ -d "$new/worlds" ]; then
        error "Найдены следы прерванного обновления: $old или $new. Проверьте, что миры на месте в '$DEFAULT_INSTALL_DIR/worlds', и уберите эти папки."
        return 1
    fi
    if ! unzip -tq "$zip" bedrock_server >/dev/null 2>&1 || ! unzip -tq "$zip" >/dev/null 2>&1; then
        error "Архив новой версии повреждён или это не Bedrock Server. Сервер не тронут."; return 1
    fi

    if ! create_backup; then
        warning "Резервная копия перед обновлением не создана."
        ask_yn "Продолжить БЕЗ копии?" N || { error "Обновление отменено. Сервер не тронут."; return 1; }
    fi

    msg "Распаковка новой версии..."
    rm -rf "${new:?}"; mkdir "$new" || return 1
    if ! "${LOW_PRIO[@]}" unzip -oq "$zip" -d "$new"; then
        rm -rf "${new:?}"; error "Не удалось распаковать новую версию (возможно, мало места). Сервер не тронут."; return 1
    fi
    chmod +x "$new/bedrock_server"
    [ -f "$new/server.properties" ] && cp "$new/server.properties" "$new/$PROPS_TEMPLATE"

    if systemctl is-active --quiet "$SERVICE_NAME"; then
        was_running=true
        if [ "$AUTO_MODE" = true ]; then
            players=$(get_player_count)
            if [ "$players" != "0" ]; then rm -rf "${new:?}"; echo "Обновление отложено: игроков сейчас $players."; return 0; fi
        fi
        if ! stop_server; then rm -rf "${new:?}"; error "Не удалось остановить сервер. Обновление отменено."; return 1; fi
    fi

    # Паки из новой версии важнее старых стандартных, свои паки владельца добавляем
    for item in behavior_packs resource_packs development_behavior_packs development_resource_packs world_templates; do
        [ -d "$DEFAULT_INSTALL_DIR/$item" ] || continue
        if ! rsync -a --ignore-existing "$DEFAULT_INSTALL_DIR/$item/" "$new/$item/"; then
            rm -rf "${new:?}"; error "Не удалось перенести паки. Обновление отменено."
            $was_running && start_server; return 1
        fi
    done
    for item in worlds server.properties permissions.json allowlist.json whitelist.json valid_known_packs.json config; do
        [ -e "$DEFAULT_INSTALL_DIR/$item" ] || continue
        rm -rf "${new:?}/${item:?}"
        if mv "$DEFAULT_INSTALL_DIR/$item" "$new/$item"; then moved+=("$item"); continue; fi
        _update_rollback "$new" "${moved[@]}"; $was_running && start_server
        return 1
    done
    chown -R "$SERVER_USER":"$SERVER_USER" "$new"
    if ! mv "$DEFAULT_INSTALL_DIR" "$old"; then
        _update_rollback "$new" "${moved[@]}"; $was_running && start_server
        return 1
    fi
    if ! mv "$new" "$DEFAULT_INSTALL_DIR"; then
        mv "$old" "$DEFAULT_INSTALL_DIR"; _update_rollback "$new" "${moved[@]}"; $was_running && start_server
        return 1
    fi
    sync_properties "$old/$PROPS_TEMPLATE" "$DEFAULT_INSTALL_DIR"
    rm -rf "${old:?}"
    if [ -n "$ver" ]; then
        echo "$ver" > "$DEFAULT_INSTALL_DIR/version"; chown "$SERVER_USER":"$SERVER_USER" "$DEFAULT_INSTALL_DIR/version"
    fi

    if $was_running; then
        if ! start_server; then error "Версия обновлена, но сервер не запустился. Копия до обновления: ${LAST_BACKUP_FILE:-нет}"; return 1; fi
    else
        msg "Сервер был остановлен до обновления, поэтому не запускаю его."
    fi
    msg "✅ Обновление завершено${ver:+: версия $ver}."
}

_update_rollback() {
    local new="$1" item; shift
    for item in "$@"; do mv "$new/$item" "$DEFAULT_INSTALL_DIR/$item" || error "Не удалось вернуть '$item' из '$new'!"; done
    # Папку удаляем, только если миры точно вернулись
    if [ -d "$new/worlds" ]; then error "Миры остались в '$new/worlds'. Перенесите их вручную."; else rm -rf "${new:?}"; fi
    error "Обновление не удалось, прежняя версия возвращена."
}

# Ротация лог-файла (если больше 1MB — оставить первые 1000 строк, т.к. новые записи сверху)
rotate_log_if_needed() {
    local log_file="$1"
    local max_size=1048576  # 1MB в байтах
    local keep_lines=1000
    
    if [ -z "$log_file" ] || [ ! -f "$log_file" ]; then
        return 0
    fi
    
    local file_size=$(stat -c%s "$log_file" 2>/dev/null || echo 0)
    if [ "$file_size" -gt "$max_size" ]; then
        # Новые записи сверху, поэтому оставляем первые строки (head), а не последние
        head -n "$keep_lines" "$log_file" > "${log_file}.tmp" && mv "${log_file}.tmp" "$log_file"
        # Добавляем пометку о ротации в начало
        { echo "[$(date '+%Y-%m-%d %H:%M:%S')] === Log rotation: kept first ${keep_lines} lines ==="; cat "$log_file"; } > "${log_file}.tmp" && mv "${log_file}.tmp" "$log_file"
    fi
}

# Обновление с сайта Minecraft. В автоматическом режиме вопросов нет, при игроках онлайн откладывается
auto_update_server() {
    local current latest_url latest_version dir players rc
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi

    if [ "$AUTO_MODE" = true ]; then
        rotate_log_if_needed "/var/log/minecraft_update_${ACTIVE_SERVER_ID}.log"
    fi
    current=$(cat "$DEFAULT_INSTALL_DIR/version" 2>/dev/null || echo "неизвестна")
    msg "Проверка обновлений. Текущая версия: $current"
    if ! latest_url=$(get_latest_bedrock_version_info); then error "Не удалось узнать последнюю версию."; return 1; fi
    latest_version=$(basename "$latest_url" .zip); latest_version=${latest_version#bedrock-server-}
    msg "Последняя версия: $latest_version"
    if [ "$current" = "$latest_version" ]; then msg "✅ Уже установлена последняя версия."; return 0; fi

    if [ "$AUTO_MODE" = true ]; then
        players=$(get_player_count)
        if [ "$players" != "0" ]; then msg "Обновление отложено: игроков онлайн: $players."; return 0; fi
    else
        ask_yn "Обновить $current → $latest_version? Сервер ненадолго остановится" Y || { msg "Обновление отложено."; return 0; }
    fi

    dir=$(mktemp -d /var/tmp/bds_update.XXXXXX) || return 1
    msg "Скачивание..."
    if wget -q -U "$HTTP_UA" -O "$dir/server.zip" "$latest_url"; then
        perform_update_core "$dir/server.zip" "$latest_version"; rc=$?
    else
        error "Ошибка скачивания обновления."; rc=1
    fi
    rm -rf "${dir:?}"
    return $rc
}

# Проверка наличия установленного АКТИВНОГО сервера
is_server_installed() {
    # Проверяем, что директория активного сервера задана и существует
    if [ -z "$DEFAULT_INSTALL_DIR" ]; then
        # Если активный сервер не выбран, считаем, что он не установлен
        return 1
    fi
    if [ -d "$DEFAULT_INSTALL_DIR" ] && [ -f "$DEFAULT_INSTALL_DIR/bedrock_server" ]; then
        return 0 # Установлен
    else
        return 1 # Не установлен
    fi
}

# UFW включаем только с согласия и только после правила для SSH, иначе можно потерять доступ к серверу
offer_ufw() {
    local port ports
    ufw status | grep -q "Status: active" && return 0
    warning "Фаервол UFW выключен. После включения открытыми останутся только SSH и порты Minecraft; порты других программ (сайты, торренты) придётся открыть отдельно."
    ask_yn "Включить UFW?" N || return 0
    ports=$( { sshd -T 2>/dev/null | awk '$1=="port" {print $2}'; awk '{print $4}' <<< "${SSH_CONNECTION:-}"; echo 22; } | grep -E '^[0-9]+$' | sort -un)
    for port in $ports; do
        if ! ufw allow "$port/tcp" comment "SSH" >/dev/null; then error "Не удалось открыть порт SSH $port. UFW не включаю."; return 1; fi
    done
    ufw --force enable >/dev/null && msg "✅ UFW включён, порт SSH открыт."
}

# Установка необходимых зависимостей
install_dependencies() {
    # Проверяем наличие curl и jq (для автообновления)
    if ! command -v curl &> /dev/null || ! command -v jq &> /dev/null; then
        warning "Не найдены 'curl' или 'jq'. Попытка установить..."
        if sudo apt-get update -y > /dev/null 2>&1 && sudo apt-get install -y curl jq > /dev/null 2>&1; then
            msg "✅ curl и jq успешно установлены."
        else
            error "Не удалось установить curl/jq. Автообновление может не работать."
        fi
    fi

    # --- ARM Check (Always run this check on ARM) ---
    if [[ "$(uname -m)" == "aarch64" || "$(uname -m)" == "arm64" ]]; then
        if ! command -v box64 >/dev/null; then
            warning "⚠️ Обнаружена архитектура ARM. Для запуска сервера Minecraft Bedrock (x86_64) требуется эмулятор Box64."
            read -p "Установить Box64 автоматически? (yes/no): " INSTALL_BOX64
            if [[ "$INSTALL_BOX64" == "yes" ]]; then
                msg "Добавление репозитория Box64..."
                # Используем метод Ryan Fortner (рекомендуемый для Ubuntu/Debian)
                if sudo wget https://ryanfortner.github.io/box64-debs/box64.list -O /etc/apt/sources.list.d/box64.list; then
                    wget -qO- https://ryanfortner.github.io/box64-debs/KEY.gpg | sudo gpg --dearmor -o /etc/apt/trusted.gpg.d/box64.gpg
                    sudo apt-get update
                    msg "Установка Box64..."
                    if sudo apt-get install -y box64; then
                        msg "✅ Box64 успешно установлен."
                    else
                        error "Не удалось установить Box64 через apt."
                    fi
                else
                    error "Не удалось скачать список репозитория Box64."
                fi
            else
                warning "Box64 не установлен. Сервер не запустится."
            fi
        fi
    fi

    # Всё уже установлено
    if command -v unzip >/dev/null && command -v wget >/dev/null && command -v curl >/dev/null && command -v screen >/dev/null && command -v jq >/dev/null && command -v zip >/dev/null && command -v rsync >/dev/null && command -v crontab >/dev/null && command -v ufw >/dev/null && (command -v ss >/dev/null || command -v netstat >/dev/null); then
         return 0
    fi

    msg "Обновление списка пакетов..."
    # Подавляем вывод, проверяем код возврата
    if ! sudo apt-get update > /dev/null; then
        warning "Не удалось обновить список пакетов. Проверьте интернет-соединение."
    fi

    msg "Установка необходимых пакетов (unzip, wget, curl, screen, ufw, jq, zip, rsync, cron и другие)..."
    # Добавили zip для архива миграции и gpg для box64, net-tools для проверки подключений
    if ! sudo apt-get install -y unzip wget curl screen nano ufw jq zip gpg net-tools rsync cron > /dev/null; then
        # Используем error и exit, так как без зависимостей скрипт бесполезен
        error "Не удалось установить зависимости. Установите вручную: sudo apt install unzip wget curl screen nano ufw jq zip gpg net-tools rsync cron"
        exit 1
    fi

    offer_ufw
}

# Создание пользователя для запуска сервера (если еще не создан)
create_server_user() {
    if id "$SERVER_USER" &>/dev/null; then
        # Пользователь уже существует - молчим
        :
    else
        msg "Создание системного пользователя '$SERVER_USER' без домашней директории..."
        # Создаем системного пользователя (-r) без создания домашней директории (-M)
        # Используем /usr/sbin/nologin как оболочку для безопасности
        if ! sudo useradd -r -M -U -s /usr/sbin/nologin "$SERVER_USER"; then
            error "Не удалось создать пользователя '$SERVER_USER'."
            exit 1 # Критическая ошибка
        fi
        msg "Пользователь '$SERVER_USER' создан."
    fi
}

# Встроенный запрет в iptables (образы Ubuntu от Oracle): без этого порт закрыт даже при правиле в UFW
ipt_reject_line() { iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}'; }

# Правило iptables для порта $2: $1 = open или close, $3 = tcp или udp
ipt_port() {
    local rule=(INPUT -p "$3" --dport "$2" -j ACCEPT) line="-A INPUT -p $3 -m $3 --dport $2 -j ACCEPT" file="$IPTABLES_FILE" n tmp
    command -v iptables >/dev/null || return 0
    if [ "$1" = "open" ]; then
        n=$(ipt_reject_line); [ -n "$n" ] || return 0
        iptables -C "${rule[@]}" 2>/dev/null || iptables -I INPUT "$n" "${rule[@]:1}" || return 1
    else
        while iptables -C "${rule[@]}" 2>/dev/null; do iptables -D "${rule[@]}" || break; done
    fi
    # Чтобы пережило перезагрузку. Все правила целиком не сохраняем: туда попали бы и цепочки UFW
    [ -f "$file" ] || return 0
    tmp=$(mktemp) || return 1
    awk -v l="$line" -v m="$1" '$0==l {next} m=="open" && !d && /^-A INPUT .*-j (REJECT|DROP)/ {print l; d=1} {print}' "$file" > "$tmp" && cat "$tmp" > "$file"
    rm -f "${tmp:?}"
}

# Подключение начинается по TCP, сама игра идёт по UDP: нужны оба
open_firewall_port() {
    local port="$1" proto status
    [ -n "$port" ] || { warning "Внутренняя ошибка: порт не передан."; return 1; }
    status=$(ufw status 2>/dev/null)
    for proto in tcp udp; do
        if ! grep -qw "$port/$proto" <<< "$status"; then
            if ufw allow "$port/$proto" comment "Minecraft Bedrock Server ($port)" >/dev/null; then msg "UFW: открыт порт $port/$proto."
            else warning "Не удалось открыть порт $port/$proto в UFW."; fi
        fi
        ipt_port open "$port" "$proto" || warning "Не удалось открыть порт $port/$proto в iptables."
    done
    return 0
}

# Внешний адрес сервера (узнаём один раз за запуск). Результат: PUBLIC_IP, пусто = не удалось
detect_public_ip() {
    [ -z "$PUBLIC_IP_TRIED" ] || return 0
    PUBLIC_IP_TRIED=1
    PUBLIC_IP=$(curl -4 -s --max-time 5 https://api.ipify.org)
    [[ "$PUBLIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || PUBLIC_IP=""
}

# У Oracle сервер за NAT и своего внешнего адреса не знает: игре его нужно подсказать.
# Адрес, который владелец поставил сам, не меняем
set_public_ip() {
    local f="$DEFAULT_INSTALL_DIR/server.properties" cur
    grep -qE '^#? ?server-public-ip=' "$f" 2>/dev/null || return 0
    cur=$(sed -n 's/^server-public-ip=//p' "$f" | head -n 1)
    if [ -n "$cur" ] && [ "$cur" != "$(tune_get PUBLIC_IP)" ]; then return 0; fi
    detect_public_ip
    if [ -z "$PUBLIC_IP" ]; then [ -n "$cur" ] || warning "Не удалось узнать внешний адрес. Впишите его сами: настройки сервера, «Игроки и сеть», «Внешний адрес»."; return 0; fi
    if [ "$cur" = "$PUBLIC_IP" ] || hostname -I 2>/dev/null | grep -qwF "$PUBLIC_IP"; then return 0; fi
    set_property "server-public-ip" "$PUBLIC_IP" "$f" && tune_set PUBLIC_IP "$PUBLIC_IP" && msg "Внешний адрес для игроков: $PUBLIC_IP."
}

close_firewall_port() {
    local port="$1" proto status
    [ -n "$port" ] || { warning "Внутренняя ошибка: порт не передан."; return 1; }
    status=$(ufw status 2>/dev/null)
    for proto in tcp udp; do
        if grep -qw "$port/$proto" <<< "$status"; then ufw delete allow "$port/$proto" >/dev/null && msg "UFW: порт $port/$proto закрыт."; fi
        ipt_port close "$port" "$proto"
    done
    return 0
}

# Напечатать файл службы для папки $1 и имени службы $2 с учётом архитектуры
render_service() {
    local dir="$1" session="${2%.service}" run="./bedrock_server" env="" profile
    if [ "$HW_CLASS" = "arm" ]; then
        run="box64 ./bedrock_server"
        profile=$(tune_get BOX64_PROFILE)
        # У пользователя minecraft нет домашней папки, поэтому кэшу Box64 нужна своя
        env="Environment=BOX64_DYNACACHE=1
Environment=BOX64_DYNACACHE_FOLDER=$BOX64_CACHE_DIR
Environment=BOX64_PROFILE=${profile:-default}
Environment=BOX64_NOBANNER=1
"
    fi
    cat << UNIT
[Unit]
Description=Minecraft Bedrock Server ($2)
After=network-online.target
Wants=network-online.target

[Service]
User=$SERVER_USER
Group=$SERVER_USER
WorkingDirectory=$dir
${env}ExecStart=/usr/bin/screen -U -DmS $session bash -c 'LD_LIBRARY_PATH=. exec $run'
ExecStop=$STOP_HELPER $session
TimeoutStopSec=90
Restart=always
RestartSec=10
CPUWeight=500
IOWeight=500

[Install]
WantedBy=multi-user.target
UNIT
}

# Скрипт остановки: отправляет stop и ждёт, пока сервер сохранит мир и закроется.
# Без ожидания systemd завершил бы игру сразу после отправки команды.
write_stop_helper() {
    local tmp
    tmp=$(mktemp) || return 1
    cat > "$tmp" << 'HELPER'
#!/bin/bash
# Создан скриптом minecraft_bedrock.sh. $1 = имя screen-сессии; запускается systemd (ExecStop)
target=$(screen -ls 2>/dev/null | awk '{print $1}' | grep -E "^[0-9]+\.$1$" | head -n 1)
[ -n "$target" ] || exit 0
screen -S "$target" -p 0 -X stuff $'stop\r'
for _ in $(seq 1 80); do
    kill -0 "${target%%.*}" 2>/dev/null || exit 0
    sleep 1
done
exit 0
HELPER
    if ! cmp -s "$tmp" "$STOP_HELPER"; then install -D -m 755 "$tmp" "$STOP_HELPER"; fi
    rm -f "${tmp:?}"
    if [ "$HW_CLASS" = "arm" ]; then install -d -o "$SERVER_USER" -g "$SERVER_USER" -m 755 "$BOX64_CACHE_DIR"; fi
}

create_systemd_service() {
    local dir="$1" service="$2"
    if [ -z "$dir" ] || [ -z "$service" ]; then error "Внутренняя ошибка: папка или имя службы не переданы."; return 1; fi
    if [ "$HW_CLASS" = "arm" ] && ! command -v box64 >/dev/null; then
        warning "Это сервер ARM, но Box64 не установлен: без него игра не запустится."
    fi
    write_stop_helper || return 1
    if ! render_service "$dir" "$service" > "$UNIT_DIR/$service"; then error "Не удалось записать службу $service."; return 1; fi
    chmod 644 "$UNIT_DIR/$service"
    systemctl daemon-reload || { error "Не удалось перезагрузить systemd."; return 1; }
    systemctl enable "$service" >/dev/null 2>&1 || warning "Не удалось включить автозапуск '$service'."
    msg "Служба '$service' настроена, автозапуск включён."
}

# Обновить файлы служб, если они отличаются от нужных (старая версия или другая архитектура).
# Работающий сервер не перезапускается: параметры запуска подействуют при следующем старте.
ensure_units() {
    local id dir service changed=false
    while IFS=: read -r id _ _ dir service; do
        [[ -z "$id" || "$id" == \#* || -z "$service" ]] && continue
        [ -f "$UNIT_DIR/$service" ] || continue
        if ! cmp -s <(render_service "$dir" "$service") "$UNIT_DIR/$service"; then
            $changed || write_stop_helper
            render_service "$dir" "$service" > "$UNIT_DIR/$service"; changed=true
        fi
    done < "$SERVERS_CONFIG_FILE"
    if $changed; then systemctl daemon-reload; msg "Службы обновлены под этот сервер ($(hw_text))."; fi
    return 0
}

# --- ОПРЕДЕЛЕНИЕ Функции Мультисерверной Инициализации ---
init_multiserver() {
    msg "Инициализация/Проверка мультисерверного режима..."

    # Гарантируем наличие зависимостей и пользователя
    install_dependencies
    create_server_user

    # Создаем директории, если их нет (используем sudo)
    if [ ! -d "$SERVERS_CONFIG_DIR" ]; then
        msg "Создание директории конфигурации: $SERVERS_CONFIG_DIR"
        sudo mkdir -p "$SERVERS_CONFIG_DIR" || { error "Не удалось создать $SERVERS_CONFIG_DIR"; return 1; }
    fi
    if [ ! -d "$SERVERS_BASE_DIR" ]; then
        msg "Создание базовой директории серверов: $SERVERS_BASE_DIR"
        sudo mkdir -p "$SERVERS_BASE_DIR" || { error "Не удалось создать $SERVERS_BASE_DIR"; return 1; }
        # Устанавливаем владельца базовой папки серверов
        if ! sudo chown "$SERVER_USER":"$SERVER_USER" "$SERVERS_BASE_DIR"; then
             warning "Не удалось установить владельца для $SERVERS_BASE_DIR"
        fi
    fi

    # Проверяем/создаем конфигурационный файл
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then
        msg "Создание файла конфигурации $SERVERS_CONFIG_FILE"
        # Создаем файл и сразу пишем заголовки
        if ! echo -e "# Конфигурация серверов Minecraft Bedrock\n# Формат: SERVER_ID:NAME:PORT:INSTALL_DIR:SERVICE_NAME\n# Пример: main:Основной сервер:19132:/opt/minecraft_servers/main:bds_main.service" | sudo tee "$SERVERS_CONFIG_FILE" > /dev/null; then
             error "Не удалось создать файл конфигурации $SERVERS_CONFIG_FILE."; return 1;
        fi
        # Права на файл конфига обычно root:root или root:adm, оставляем как есть (644)
        sudo chmod 644 "$SERVERS_CONFIG_FILE"

        # --- Логика миграции существующего сервера из /opt/minecraft_bds ---
        local old_default_dir="/opt/minecraft_bds" # Стандартный путь одиночного сервера
        # Проверяем наличие старого сервера ТОЛЬКО если конфиг только что создан
        if [ -d "$old_default_dir" ] && [ -f "$old_default_dir/bedrock_server" ]; then
             warning "Обнаружен существующий сервер старого типа в '$old_default_dir'."
             read -p "Хотите МИГРИРОВАТЬ его в новую мультисерверную структуру? (yes/no): " MIGRATE_EXISTING
             if [[ "$MIGRATE_EXISTING" == "yes" ]]; then
                 # Получаем старые данные (порт, имя сервиса)
                 local old_service="bds.service" # Стандартное имя сервиса
                 local old_port=$(get_property "server-port" "$old_default_dir/server.properties" "19132") # Пробуем прочитать порт
                 local old_service_file="/etc/systemd/system/$old_service"

                 # Запрашиваем новые данные
                 local server_id server_name new_dir new_service new_port
                 read -p "Введите НОВЫЙ ID для этого сервера [main]: " server_id; server_id=${server_id:-"main"}
                 # Проверка ID на корректность и уникальность
                 if ! [[ "$server_id" =~ ^[a-zA-Z0-9_-]+$ ]]; then error "ID содержит недопустимые символы."; return 1; fi
                 if grep -q "^${server_id}:" "$SERVERS_CONFIG_FILE"; then error "ID '$server_id' уже используется."; return 1; fi

                 read -p "Введите имя для этого сервера [Основной]: " server_name; server_name=${server_name:-"Основной"}
                 read -p "Введите порт для этого сервера [$old_port]: " new_port; new_port=${new_port:-$old_port}
                  # Проверка порта
                 if ! [[ "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1024 ] || [ "$new_port" -gt 65535 ]; then error "Некорректный порт."; return 1; fi

                 new_dir="$SERVERS_BASE_DIR/$server_id"
                 new_service="bds_${server_id}.service"

                 msg "Начинаю миграцию сервера '$server_name' (ID: $server_id)..."
                 msg "Новая директория: $new_dir"
                 msg "Новый сервис: $new_service"
                 msg "Порт: $new_port"

                 # 1. Остановить старый сервис (если запущен)
                 if sudo systemctl is-active --quiet "$old_service"; then
                      msg "Остановка старого сервиса '$old_service'..."
                      if ! sudo systemctl stop "$old_service"; then warning "Не удалось остановить старый сервис."; fi
                      sleep 2
                 fi

                 # 2. Создать новую директорию
                 msg "Создание директории '$new_dir'..."
                 if ! sudo mkdir -p "$new_dir"; then error "Не удалось создать '$new_dir'"; return 1; fi

                 # 3. Переместить файлы
                 msg "Перемещение файлов из '$old_default_dir' в '$new_dir'..."
                 # Используем sudo mv -v для вывода перемещаемых файлов
                 if ! sudo mv -v "$old_default_dir"/* "$new_dir/"; then error "Не удалось переместить файлы сервера."; rm -rf "${new_dir:?}"; return 1; fi
                 # Удаляем старую пустую папку
                 if ! sudo rmdir "$old_default_dir"; then warning "Не удалось удалить старую пустую папку '$old_default_dir'"; fi

                 # 4. Установить владельца
                 msg "Установка владельца для '$new_dir'..."
                 if ! sudo chown -R "$SERVER_USER":"$SERVER_USER" "$new_dir"; then warning "Не удалось установить владельца."; fi

                 # 5. Отключить и удалить старый сервис
                 msg "Отключение и удаление старого сервиса '$old_service'..."
                 sudo systemctl disable "$old_service" 2>/dev/null
                 if [ -f "$old_service_file" ]; then sudo rm -f "$old_service_file"; else warning "Старый файл сервиса '$old_service_file' не найден."; fi
                 sudo systemctl daemon-reload # Перезагружаем конфиг после удаления

                 # 6. Создать новый сервис (используя ИСПРАВЛЕННУЮ функцию)
                 # create_systemd_service уже содержит нужные проверки и вызовы
                 if ! create_systemd_service "$new_dir" "$new_service"; then
                      error "Не удалось создать новый сервис '$new_service' для мигрированного сервера."
                      # Что делать дальше? Сервер перемещен, но сервис не создан.
                      # Возможно, стоит предложить пользователю исправить вручную.
                      return 1 # Прерываем инициализацию
                 fi

                 # 7. Добавить запись в конфиг
                 msg "Добавление записи в '$SERVERS_CONFIG_FILE'..."
                 if ! echo "${server_id}:${server_name}:${new_port}:${new_dir}:${new_service}" | sudo tee -a "$SERVERS_CONFIG_FILE" > /dev/null; then
                      error "Не удалось добавить запись в '$SERVERS_CONFIG_FILE'. Добавьте вручную!"
                      # Не прерываем, т.к. сервер почти готов
                 fi

                 # 8. Обновить глобальные переменные и сделать активным
                 if ! load_server_config "$server_id"; then error "Не удалось загрузить конфиг мигрированного сервера $server_id"; return 1; fi

                 msg "Миграция сервера '$server_name' завершена!"
                 msg "Сервер теперь активен. Вы можете запустить его через меню управления."
                 read -p "Нажмите Enter для продолжения..." DUMMY_VAR
                 # Миграция завершена, функция init_multiserver выполнила свою работу
                 return 0
             else
                 msg "Миграция отменена. Старый сервер в '$old_default_dir' остался нетронутым."
                 msg "Создайте новый сервер через опцию 1 или добавьте старый вручную в '$SERVERS_CONFIG_FILE'."
             fi
        fi
        # Если старого сервера не было или миграция отменена, конфиг остается пустым (только с комментариями)
    # else
        # msg "Найден конфигурационный файл: $SERVERS_CONFIG_FILE" # Это сообщение не нужно при каждом запуске
    fi

    # Если активный сервер еще не выбран (например, после создания пустого конфига или при обычном запуске без миграции)
    if [ -z "$ACTIVE_SERVER_ID" ]; then
        # Пытаемся загрузить первый сервер из конфига (игнорируя ошибки и комментарии)
        local first_id=$(grep -vE '^#|^$' "$SERVERS_CONFIG_FILE" | head -n 1 | cut -d':' -f1)
        if [ -n "$first_id" ]; then
            # Загружаем тихо, без сообщения об ошибке, если не получится
            # load_server_config вернет 1 при ошибке, но мы это не проверяем здесь,
            # т.к. главное меню покажет "активный не выбран" если что-то пошло не так.
            load_server_config "$first_id" > /dev/null 2>&1
        fi
        # Если first_id пуст (файл пустой или только комменты), ACTIVE_SERVER_ID тоже останется пустым
    fi

    # Устанавливаем флаг в любом случае, т.к. работаем только в этом режиме
    # msg "Мультисерверный режим активен." # Это сообщение не нужно при каждом запуске
    return 0
}

# --- Функции управления АКТИВНЫМ сервером ---

# Запуск активного сервера Minecraft
start_server() {
    msg "--- Запуск сервера (ID: $ACTIVE_SERVER_ID, Сервис: $SERVICE_NAME) ---"
    if ! is_server_installed; then
        error "Сервер (ID: $ACTIVE_SERVER_ID) не установлен в '$DEFAULT_INSTALL_DIR'."
        return 1
    fi

    # Проверяем включен ли сервис
    if ! sudo systemctl is-enabled "$SERVICE_NAME" &>/dev/null ; then
        warning "Сервис '$SERVICE_NAME' не включен для автозапуска. Включаю..."
        if ! sudo systemctl enable "$SERVICE_NAME"; then
            warning "Не удалось включить автозапуск сервиса $SERVICE_NAME."
            # Не прерываем, пробуем запустить
        fi
    fi

    # Проверяем, не запущен ли уже
    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        msg "Сервис '$SERVICE_NAME' уже запущен."
        return 0
    fi

    # --- FIX: Проверка занятости порта и очистка зависших процессов ---
    if [ -z "$SERVER_PORT" ]; then
         SERVER_PORT=$(get_property "server-port" "$DEFAULT_INSTALL_DIR/server.properties" "19132")
    fi
    
    msg "Проверка доступности порта $SERVER_PORT..."
    
    # Функция для получения PID процесса на порту
    get_port_pid() {
        local port=$1
        if command -v ss &>/dev/null; then
            sudo ss -tulnp | grep ":$port " | grep -o 'pid=[0-9]*' | cut -d'=' -f2 | head -n 1
        elif command -v netstat &>/dev/null; then
            sudo netstat -tulnp | grep ":$port " | awk '{print $NF}' | cut -d'/' -f1 | head -n 1
        elif command -v lsof &>/dev/null; then
            sudo lsof -i :$port -t | head -n 1
        else
            echo ""
        fi
    }

    local busy_pid=$(get_port_pid "$SERVER_PORT")

    if [ -n "$busy_pid" ]; then
        warning "Порт $SERVER_PORT занят процессом с PID $busy_pid."
        # Получаем имя процесса
        local proc_name=$(ps -p "$busy_pid" -o comm=)
        msg "Имя процесса: $proc_name"

        # Порт может держать другой наш сервер: его трогать нельзя
        local busy_unit=$(ps -p "$busy_pid" -o unit= | tr -d ' ')
        if [[ "$busy_unit" == bds_*.service ]] && [ "$busy_unit" != "$SERVICE_NAME" ]; then
            error "Порт $SERVER_PORT занят другим сервером Minecraft ($busy_unit). Измените порт одного из них."
            return 1
        fi
        if [ "$(ps -p "$busy_pid" -o user= | tr -d ' ')" = "$SERVER_USER" ]; then
             warning "Обнаружен зависший процесс сервера или screen (PID: $busy_pid). Принудительное завершение..."
             if sudo kill -9 "$busy_pid"; then
                 msg "Процесс $busy_pid успешно завершен."
                 sleep 2
             else
                 error "Не удалось завершить процесс $busy_pid. Запуск прерван."
                 return 1
             fi
        else
             error "Порт $SERVER_PORT занят сторонним процессом ($proc_name). Запуск невозможен."
             return 1
        fi
    else
        msg "Порт $SERVER_PORT свободен."
    fi
    # --- END FIX ---

    # Серверы, созданные до перехода игры на TCP, открывали только UDP
    if ufw status 2>/dev/null | grep -qw "$SERVER_PORT/udp" || [ -n "$(ipt_reject_line)" ]; then open_firewall_port "$SERVER_PORT"; fi
    set_public_ip

    # Запускаем
    msg "Запуск сервиса '$SERVICE_NAME'..."
    if ! sudo systemctl start "$SERVICE_NAME"; then
        error "Не удалось запустить сервис '$SERVICE_NAME'. Проверьте статус или логи (sudo journalctl -u $SERVICE_NAME)."
        return 1
    fi

    msg "Команда запуска отправлена. Проверяем статус через 5 секунд..."
    sleep 5
    check_status # Вызываем проверку статуса после запуска
    return $? # Возвращаем статус проверки
}

# Остановка активного сервера
stop_server() {
    msg "--- Остановка сервера (ID: $ACTIVE_SERVER_ID, Сервис: $SERVICE_NAME) ---"
    if ! is_server_installed; then
        # Если директории нет, то и останавливать нечего
        msg "Сервер (ID: $ACTIVE_SERVER_ID) не найден в '$DEFAULT_INSTALL_DIR'."
        return 1
    fi

    # Проверяем, активен ли сервис
    if ! sudo systemctl is-active --quiet "$SERVICE_NAME" ; then
        msg "Сервис '$SERVICE_NAME' уже остановлен."
        return 0
    fi

    # Останавливаем
    msg "Остановка сервиса '$SERVICE_NAME' (мир сохраняется, до 90 секунд)..."
    if ! sudo systemctl stop "$SERVICE_NAME"; then
        warning "Не удалось корректно остановить сервис '$SERVICE_NAME'. Возможно, потребуется ручное вмешательство."
        return 1 # Считаем ошибкой, если не остановился штатно
    fi

    msg "Сервис '$SERVICE_NAME' остановлен."
    return 0
}

# Перезапуск активного сервера
restart_server() {
    msg "--- Перезапуск сервера (ID: $ACTIVE_SERVER_ID, Сервис: $SERVICE_NAME) ---"
    
    # Используем последовательную остановку и запуск для гарантии очистки порта
    # stop_server корректно остановит сервис
    stop_server
    
    # Даем системе немного времени
    sleep 2
    
    # start_server теперь содержит проверку занятости порта и очистку зависших процессов
    start_server
    return $?
}

# Проверка статуса активного сервера
check_status() {
    msg "--- Статус сервера Minecraft Bedrock (ID: $ACTIVE_SERVER_ID) ---"
    # Проверяем, выбран ли активный сервер
    if [ -z "$ACTIVE_SERVER_ID" ]; then
        warning "Активный сервер не выбран."
        return 1
    fi

    if ! is_server_installed; then
        msg "Сервер (ID: $ACTIVE_SERVER_ID) не установлен в '$DEFAULT_INSTALL_DIR'."
        # Проверяем, существует ли файл сервиса, даже если сервер не установлен
        if sudo systemctl cat "$SERVICE_NAME" &>/dev/null ; then
            warning "Найден файл сервиса '$SERVICE_NAME', но файлы сервера отсутствуют!"
            sudo systemctl status "$SERVICE_NAME" --no-pager
        fi
        return 1
    fi

    msg "Директория сервера: $DEFAULT_INSTALL_DIR"
    msg "Имя сервиса: $SERVICE_NAME"
    msg "Проверка статуса сервиса '$SERVICE_NAME'..."
    # Выводим статус, не прерывая скрипт при ошибке
    sudo systemctl status "$SERVICE_NAME" --no-pager
    echo
    msg "Для подробного лога используйте: sudo journalctl -u $SERVICE_NAME -f"
    # Используем имя сервиса без .service для имени screen
    local screen_name=${SERVICE_NAME%.service}
    msg "Для входа в консоль сервера (если запущен): sudo -u $SERVER_USER screen -r $screen_name (Выход: Ctrl+A, затем D)"

    # Возвращаем 0, если сервис активен, иначе другой код
    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        return 0
    else
        return 1 # Или другой код, возвращаемый systemctl status
    fi
}

# --- Функции резервного копирования и восстановления (для активного сервера) ---

# Копия миров, настроек и паков. Файлы самой игры не копируются: их ставит обновление.
# Работающий сервер не останавливается. Путь к готовому архиву: LAST_BACKUP_FILE
create_backup() {
    LAST_BACKUP_FILE=""
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран для создания бэкапа."; return 1; fi
    if ! is_server_installed; then error "Сервер (ID: $ACTIVE_SERVER_ID) не установлен."; return 1; fi
    if ! acquire_lock 1800; then error "Сейчас выполняется другая операция (бэкап, обновление или восстановление)."; return 1; fi
    local rc
    # При прерывании обязательно вернуть серверу запись мира
    trap 'bds_save_resume; exit 130' INT TERM
    _create_backup; rc=$?
    trap - INT TERM
    release_lock
    [ "$rc" -eq 0 ] && rotate_backups
    return $rc
}

_create_backup() {
    local name stage items=() item size_kb need_kb free_kb stopped=false rc players part archive

    msg "--- Создание резервной копии сервера (ID: $ACTIVE_SERVER_ID) ---"
    for item in "${DATA_ITEMS[@]}"; do [ -e "$DEFAULT_INSTALL_DIR/$item" ] && items+=("$item"); done
    if [ ${#items[@]} -eq 0 ]; then error "Нечего копировать: в '$DEFAULT_INSTALL_DIR' нет миров и настроек."; return 1; fi
    if [ ! -d "$DEFAULT_INSTALL_DIR/worlds" ]; then warning "Папки worlds ещё нет: в копии будут только настройки."; fi
    if ! command -v zip &>/dev/null && ! apt-get install -y zip >/dev/null 2>&1; then error "Не удалось установить zip."; return 1; fi

    mkdir -p "$BACKUP_DIR" || { error "Не удалось создать $BACKUP_DIR."; return 1; }
    chown "$SERVER_USER":"$SERVER_USER" "$BACKUP_DIR"

    size_kb=$(cd "$DEFAULT_INSTALL_DIR" && du -skc "${items[@]}" 2>/dev/null | tail -n 1 | cut -f1)
    stage=$(backup_stage_dir "$size_kb")
    need_kb=$((size_kb + 102400)); [[ "$stage" == /dev/shm* ]] || need_kb=$((need_kb + size_kb))
    free_kb=$(df -Pk "$BACKUP_DIR" | awk 'NR==2 {print $4}')
    if [ "$free_kb" -lt "$need_kb" ]; then
        error "Мало места для копии: нужно до $((need_kb / 1024)) МБ, свободно $((free_kb / 1024)) МБ."
        return 1
    fi
    stage=$(mktemp -d "$stage/.bds_stage.XXXXXX") || { error "Не удалось создать временную папку."; return 1; }
    name="backup_${ACTIVE_SERVER_ID}_$(date +%Y-%m-%d_%H-%M-%S)"
    mkdir -p "$stage/$name"

    if systemctl is-active --quiet "$SERVICE_NAME"; then
        msg "Сервер работает: прошу его придержать запись мира (игроков не отключаю)..."
        if ! bds_save_hold; then
            players=$(get_player_count)
            warning "Сервер не подготовил мир к копированию (игроков: $players)."
            if { [ "$AUTO_MODE" = true ] && [ "$players" = "0" ]; } || ask_yn "Остановить сервер на время копирования?" N; then
                stop_server || { rm -rf "${stage:?}"; error "Не удалось остановить сервер. Копия не создана."; return 1; }
                stopped=true
            else
                rm -rf "${stage:?}"
                error "Копия не создана: копировать мир во время записи опасно, он может повредиться."
                return 1
            fi
        fi
    fi

    msg "Копирование файлов..."
    (cd "$DEFAULT_INSTALL_DIR" && rsync -a "${items[@]}" "$stage/$name/"); rc=$?
    bds_save_resume
    if $stopped; then start_server >/dev/null || warning "Сервер не запустился после копирования. Проверьте его состояние."; fi
    # Код 24: временный файл исчез во время копирования, это не ошибка
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
        rm -rf "${stage:?}"; error "Ошибка копирования файлов (rsync: $rc). Копия не создана."; return 1
    fi
    truncate_held_files "$stage/$name/worlds"

    [ -f "$DEFAULT_INSTALL_DIR/version" ] && cp "$DEFAULT_INSTALL_DIR/version" "$stage/$name/version_info"
    {
        echo "Backup created: $(date)"
        echo "Server ID: $ACTIVE_SERVER_ID"
        echo "Server Version: $(cat "$DEFAULT_INSTALL_DIR/version" 2>/dev/null || echo Unknown)"
        echo "Worlds only: false"
        echo "Format: data-v2"
    } > "$stage/$name/backup_info.txt"

    msg "Архивирование..."
    part="$BACKUP_DIR/.part_$name.zip"; archive="$BACKUP_DIR/$name.zip"
    find "${BACKUP_DIR:?}" -maxdepth 1 -type f -name '.part_backup_*.zip' -delete
    if (cd "$stage" && "${LOW_PRIO[@]}" zip -q -r "-$ZIP_LEVEL" "$part" "$name") && "${LOW_PRIO[@]}" unzip -tq "$part" >/dev/null 2>&1 && mv "$part" "$archive"; then
        rm -rf "${stage:?}"
    else
        rm -rf "${stage:?}" "${part:?}"; error "Не удалось создать архив резервной копии."; return 1
    fi
    chown "$SERVER_USER":"$SERVER_USER" "$archive"
    LAST_BACKUP_FILE="$archive"
    msg "✅ Резервная копия создана и проверена: $archive ($(du -h "$archive" | cut -f1))"
}

# Где собирать копию: в памяти, если её с запасом хватает, иначе на диске. $1 = размер в КБ
backup_stage_dir() {
    local mem shm
    if [ "$HW_CLASS" != "micro" ] && [ -d /dev/shm ]; then
        mem=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)
        shm=$(df -Pk /dev/shm | awk 'NR==2 {print $4}')
        if [ "$mem" -gt $(($1 + 2097152)) ] && [ "$shm" -gt $(($1 + 102400)) ]; then echo /dev/shm; return; fi
    fi
    echo "$BACKUP_DIR"
}

# «save query» называет длину каждого файла на момент удержания. Всё, что дописано позже, отрезаем
truncate_held_files() {
    local entry path size
    [ -n "$BDS_HOLD_LIST" ] && [ -d "$1" ] || return 0
    while IFS= read -r entry; do
        [[ "$entry" =~ ^(.+):([0-9]+)[[:space:]]*$ ]] || continue
        path="${BASH_REMATCH[1]}"; size="${BASH_REMATCH[2]}"
        [[ "$path" == *..* ]] && continue
        if [ -f "$1/$path" ] && [ "$(stat -c%s "$1/$path")" -gt "$size" ]; then truncate -s "$size" "$1/$path"; fi
    done <<< "$(sed -E 's/^\[[^]]*\] *//; s/, /\n/g' <<< "$BDS_HOLD_LIST")"
    BDS_HOLD_LIST=""
}

# Бэкап активного сервера в хранилище $1: local, gdrive или both
run_backup() {
    create_backup || return 1
    [ "$1" = "both" ] || [ "$1" = "gdrive" ] || return 0
    upload_to_gdrive "$LAST_BACKUP_FILE" || { warning "Копия осталась только на сервере: $LAST_BACKUP_FILE"; return 1; }
    rotate_gdrive_backups
    [ "$1" = "gdrive" ] && rm -f "${LAST_BACKUP_FILE:?}"
    return 0
}

# Бэкап всех серверов в хранилище $1
backup_all_servers() {
    local id keep="$ACTIVE_SERVER_ID" ok=0 failed=0 ids=()
    mapfile -t ids < <(server_ids)
    for id in "${ids[@]}"; do
        if load_server_config "$id" && run_backup "$1"; then ok=$((ok + 1)); else failed=$((failed + 1)); error "Бэкап сервера '$id' не удался."; fi
    done
    if [ -n "$keep" ]; then load_server_config "$keep" >/dev/null; fi
    msg "Бэкап всех серверов завершён. Успешно: $ok, ошибки: $failed."
    [ "$failed" -eq 0 ]
}

# Из списка имён (stdin) печатает лишние. Правило: последние KEEP_LAST, самая новая за каждый
# из KEEP_DAYS дней и каждую из KEEP_WEEKS недель. ID сравнивается целиком.
backups_to_delete() {
    local name sid day week keep
    local -A total days weeks seen
    while IFS=$'\t' read -r day _ sid name; do
        keep=false
        total[$sid]=$((${total[$sid]:-0} + 1))
        [ "${total[$sid]}" -le "$KEEP_LAST" ] && keep=true
        if [ -z "${seen["$sid/$day"]}" ]; then
            seen["$sid/$day"]=1; days[$sid]=$((${days[$sid]:-0} + 1))
            [ "${days[$sid]}" -le "$KEEP_DAYS" ] && keep=true
        fi
        week=$(date -d "$day" +%G-%V 2>/dev/null)
        if [ -z "${seen["$sid/w$week"]}" ]; then
            seen["$sid/w$week"]=1; weeks[$sid]=$((${weeks[$sid]:-0} + 1))
            [ "${weeks[$sid]}" -le "$KEEP_WEEKS" ] && keep=true
        fi
        $keep || echo "$name"
    done < <(sed -nE 's/^backup_(.+)_([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2}-[0-9]{2}-[0-9]{2})\.(zip|tar\.gz)$/\2\t\3\t\1\t&/p' | sort -r)
}

# Восстановить активный сервер из архива $1. Файлы игры не трогаются, порт сервера сохраняется
restore_from_archive() {
    if ! is_server_installed; then error "Сервер (ID: $ACTIVE_SERVER_ID) не установлен."; return 1; fi
    if ! acquire_lock 1800; then error "Сейчас выполняется другая операция (бэкап, обновление или восстановление)."; return 1; fi
    local rc
    _restore_from_archive "$1"; rc=$?
    release_lock
    return $rc
}

_restore_from_archive() {
    local file="$1" base tmp src="" d item safety moved=() ok=true ver
    base=$(dirname "${DEFAULT_INSTALL_DIR:?}")

    msg "Проверка архива (сервер пока работает)..."
    case "$file" in
        *.zip) unzip -tq "$file" >/dev/null 2>&1 ;;
        *.tar.gz) tar -tzf "$file" >/dev/null 2>&1 ;;
        *) error "Нужен архив .zip или .tar.gz."; return 1 ;;
    esac || { error "Архив повреждён. Сервер не тронут."; return 1; }
    tmp=$(mktemp -d "$base/.restore.XXXXXX") || { error "Не удалось создать временную папку."; return 1; }
    if ! case "$file" in *.zip) unzip -q -o "$file" -d "$tmp" ;; *) tar -xzf "$file" -C "$tmp" ;; esac; then
        rm -rf "${tmp:?}"; error "Не удалось распаковать архив (возможно, мало места). Сервер не тронут."; return 1
    fi

    # Данные лежат в корне архива или в одной папке внутри него
    for d in "$tmp" "$tmp"/*/; do
        d=${d%/}
        if [ -d "$d/worlds" ] || [ -f "$d/backup_info.txt" ] || [ -f "$d/server.properties" ]; then src="$d"; break; fi
    done
    # Старый формат «только миры»: миры лежат прямо в папке
    if [ -n "$src" ] && [ ! -d "$src/worlds" ] && grep -q "Worlds only: true" "$src/backup_info.txt" 2>/dev/null; then
        mkdir -p "$tmp/.w/worlds"
        find "$src" -mindepth 1 -maxdepth 1 -type d ! -name '.w' -exec mv -t "$tmp/.w/worlds" {} +
        src="$tmp/.w"
    fi
    if [ -z "$src" ] || [ -z "$(ls -A "$src/worlds" 2>/dev/null)" ]; then
        rm -rf "${tmp:?}"; error "В архиве нет миров (папка worlds). Сервер не тронут."; return 1
    fi
    ver=$(cat "$src/version_info" "$src/version" 2>/dev/null | head -n 1)
    msg "Версия игры в копии: ${ver:-неизвестна}, установлена: $(cat "$DEFAULT_INSTALL_DIR/version" 2>/dev/null || echo неизвестна)."

    if ! stop_server; then rm -rf "${tmp:?}"; error "Не удалось остановить сервер. Восстановление прервано."; return 1; fi
    move_cancel

    # Текущие данные не удаляем, а откладываем: их можно вернуть
    safety="$base/.before_restore_${ACTIVE_SERVER_ID:?}"
    rm -rf "${safety:?}"; mkdir "$safety"
    for item in worlds server.properties permissions.json allowlist.json whitelist.json config; do
        [ -e "$src/$item" ] || continue
        if [ -e "$DEFAULT_INSTALL_DIR/$item" ]; then mv "$DEFAULT_INSTALL_DIR/$item" "$safety/" || { ok=false; break; }; fi
        moved+=("$item")
        mv "$src/$item" "$DEFAULT_INSTALL_DIR/" || { ok=false; break; }
    done
    if ! $ok; then
        for item in "${moved[@]}"; do
            rm -rf "${DEFAULT_INSTALL_DIR:?}/${item:?}"
            [ -e "$safety/$item" ] && mv "$safety/$item" "$DEFAULT_INSTALL_DIR/"
        done
        rm -rf "${tmp:?}"; error "Ошибка при восстановлении. Прежнее состояние возвращено."
        start_server; return 1
    fi
    # Паки накладываем поверх; стандартные паки игры новее, чем в копии, поэтому их не заменяем
    for item in behavior_packs resource_packs development_behavior_packs development_resource_packs world_templates; do
        [ -d "$src/$item" ] || continue
        rsync -a --exclude='/vanilla*' --exclude='/chemistry*' --exclude='/experimental*' "$src/$item/" "$DEFAULT_INSTALL_DIR/$item/"
        rsync -a --ignore-existing "$src/$item/" "$DEFAULT_INSTALL_DIR/$item/"
    done
    set_property "server-port" "$SERVER_PORT" "$DEFAULT_INSTALL_DIR/server.properties"
    if grep -q '^server-portv6=' "$DEFAULT_INSTALL_DIR/server.properties"; then set_property "server-portv6" "$((SERVER_PORT + 1))" "$DEFAULT_INSTALL_DIR/server.properties"; fi
    sync_properties "" "$DEFAULT_INSTALL_DIR"
    chown -R "$SERVER_USER":"$SERVER_USER" "$DEFAULT_INSTALL_DIR"
    rm -rf "${tmp:?}"

    msg "Прежние данные отложены на неделю: $safety"
    if ! start_server; then error "Данные восстановлены, но сервер не запустился. Проверьте журнал."; return 1; fi
    msg "✅ Восстановление завершено."
}

confirm_restore() {
    warning "Текущие миры и настройки сервера '$ACTIVE_SERVER_ID' будут заменены данными из '$1'."
    ask_yn "Продолжить? Сервер на это время остановится" N || { msg "Восстановление отменено."; return 1; }
}

# Выбор строки из списка. Аргументы: заголовок и варианты. Результат: PICKED, код 1 = отмена
pick_from_list() {
    local title="$1" i choice; shift
    PICKED=""
    echo "$title"
    for ((i = 1; i <= $#; i++)); do printf ' %3d. %s\n' "$i" "${!i}"; done
    echo "   0. Отмена"
    read -r -p "Ваш выбор: " choice
    if [ -z "$choice" ] || [ "$choice" = "0" ]; then msg "Отменено."; return 1; fi
    if ! [[ "$choice" =~ ^[0-9]{1,4}$ ]] || [ "$((10#$choice))" -lt 1 ] || [ "$((10#$choice))" -gt $# ]; then error "Нет такого номера."; return 1; fi
    choice=$((10#$choice)); PICKED="${!choice}"
}

restore_backup() {
    local list=()
    mapfile -t list < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "backup_*.zip" -o -name "backup_*.tar.gz" \) -printf '%T@ %f\n' 2>/dev/null | sort -nr | cut -d' ' -f2-)
    if [ ${#list[@]} -eq 0 ]; then error "Резервные копии в $BACKUP_DIR не найдены."; return 1; fi
    pick_from_list "Резервные копии на сервере (новые сверху):" "${list[@]}" || return 1
    confirm_restore "$PICKED" && restore_from_archive "$BACKUP_DIR/$PICKED"
}

restore_from_gdrive() {
    local list=() tmp rc
    if ! is_gdrive_configured; then error "Google Drive не настроен."; return 1; fi
    mapfile -t list < <(rclone lsf "${RCLONE_REMOTE_NAME}:${GDRIVE_BACKUP_DIR}/" 2>/dev/null | grep -E '^backup_.*\.(zip|tar\.gz)$' | sort -r)
    if [ ${#list[@]} -eq 0 ]; then error "Бэкапы на Google Drive не найдены."; return 1; fi
    pick_from_list "Резервные копии на Google Drive:" "${list[@]}" || return 1
    confirm_restore "$PICKED" || return 1
    tmp=$(mktemp -d /var/tmp/bds_gdrive.XXXXXX) || return 1
    download_from_gdrive "$PICKED" "$tmp" && restore_from_archive "$tmp/$PICKED"; rc=$?
    rm -rf "${tmp:?}"
    return $rc
}

restore_backup_from_file() {
    local path nick
    read -r -p "Введите полный путь к файлу (резервная копия или мир .mcworld): " path
    path=$(sed "s/^['\"]//; s/['\"]$//" <<< "$path")
    if [ ! -f "$path" ]; then error "Файл не найден: $path"; return 1; fi
    if is_world_file "$path"; then
        msg "Это мир с планшета, телефона или ПК. Он заменит мир сервера '$ACTIVE_SERVER_ID', прежний сохранится в копиях."
        read -r -p "Ник Xbox Live того, чей это мир (чтобы перенести его вещи; Enter = только мир): " nick
        ask_yn "Продолжить? Сервер на это время остановится" N && import_world "$path" "$nick"
        return
    fi
    confirm_restore "$(basename "$path")" && restore_from_archive "$path"
}

rotate_backups() {
    [ -d "$BACKUP_DIR" ] || return 0
    local old=() f KEEP_DAYS="$KEEP_DAYS" KEEP_WEEKS="$KEEP_WEEKS"
    # Мало места: храним только последние
    if [ "$(df -Pk "$BACKUP_DIR" | awk 'NR==2 {print $4}')" -lt 10485760 ]; then KEEP_DAYS=0; KEEP_WEEKS=0; fi
    mapfile -t old < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'backup_*' -printf '%f\n' | backups_to_delete)
    for f in "${old[@]}"; do rm -f "${BACKUP_DIR:?}/${f:?}" && msg "Удалён старый бэкап: $f"; done
    # Состояние «до восстановления» хранится неделю
    find "${SERVERS_BASE_DIR:?}" -maxdepth 1 -type d -name '.before_restore_*' -mtime +7 -exec rm -rf {} + 2>/dev/null
    msg "Хранятся копии: $(backup_policy_text)."
}

# --- Функции Настройки АКТИВНОГО сервера ---

# Получение значения параметра из файла конфигурации
get_property() {
    local key="$1"
    local config_file="$2"
    local default_value="$3"
    local current_value=""

    # Проверяем существование файла перед чтением
    if [ ! -f "$config_file" ]; then
        # Возвращаем значение по умолчанию, если файла нет
        echo "$default_value"
        return
    fi

    # Ищем строку, которая НЕ закомментирована
    # Используем grep -E для расширенных регулярных выражений
    # sed 's/^ *//;s/ *$//' удаляет пробелы в начале и конце значения
    current_value=$(grep -E "^\s*${key}\s*=" "$config_file" | cut -d'=' -f2- | sed 's/^ *//;s/ *$//' | head -n 1)

    # Если не нашли активную строку
    if [ -z "$current_value" ]; then
        # Ищем первую закомментированную строку с этим ключом
        current_value=$(grep -E "^\s*#\s*${key}\s*=" "$config_file" | head -n 1 | cut -d'=' -f2- | sed 's/^ *//;s/ *$//')

        # Если и закомментированной нет, используем значение по умолчанию
        if [ -z "$current_value" ]; then
            current_value="$default_value"
        fi
    fi

    echo "$current_value"
}

# Записывает параметр $1=$2 в файл $3. Меняется одна строка: рабочая, а если её нет, то закомментированная
# заготовка («#key=» или «# key=»). Лишние повторы рабочей строки убираются
set_property() {
    local file="$3" tmp
    if [ ! -f "$file" ]; then error "Файл конфигурации '$file' не найден."; return 1; fi
    tmp=$(mktemp "$file.XXXXXX") || return 1
    if K="$1" V="$2" awk '
        BEGIN { k = ENVIRON["K"] "="; v = ENVIRON["V"] }
        NR == FNR { if (index($0, k) == 1) { if (!a) a = FNR } else if (!c && (index($0, "#" k) == 1 || index($0, "# " k) == 1)) c = FNR; next }
        FNR == (a ? a : c) { print k v; done = 1; next }
        index($0, k) == 1 { next }
        { print }
        END { if (!done) print k v }' "$file" "$file" > "$tmp" \
        && chown --reference="$file" "$tmp" && chmod --reference="$file" "$tmp" && mv "$tmp" "$file"; then return 0; fi
    rm -f "${tmp:?}"; warning "Не удалось записать параметр '$1' в '$file'."; return 1
}

# --- Новые функции настройки по разделам, в стиле игры ---

# Подменю настройки сервера (точка входа)
# --- Новые функции настройки по разделам ---

# --- Меню настроек ---
# Описание параметра: ключ|заголовок|тип|по умолчанию|варианты
# Типы: bool; select (варианты через запятую); num (мин,макс); text

PROPS_COMMON=(
    "server-name|Имя сервера|text|Dedicated Server|"
    "gamemode|Режим игры|select|survival|survival,creative,adventure"
    "force-gamemode|Всегда ставить режим сервера|bool|false|"
    "difficulty|Сложность|select|easy|peaceful,easy,normal,hard"
    "level-name|Папка мира (другое имя = другой мир)|text|Bedrock level|"
    "level-seed|Сид нового мира|text||"
    "level-type|Тип нового мира|select|DEFAULT|DEFAULT,FLAT"
)
PROPS_PERF=(
    "tick-distance|Дистанция симуляции (сильнее всего грузит ЦП)|num|4|4,12"
    "view-distance|Дистанция прорисовки, чанков|num|32|5,96"
    "max-threads|Потоков процессора (0 = без ограничения)|num|8|0,64"
    "player-idle-timeout|Отключать неактивных через, минут (0 = нет)|num|30|0,1440"
)
PROPS_NETWORK=(
    "max-players|Максимум игроков|num|10|1,200"
    "allow-list|Белый список|bool|false|"
    "online-mode|Проверка учётной записи Xbox Live|bool|true|"
    "default-player-permission-level|Права новых игроков|select|member|visitor,member,operator"
    "server-public-ip|Внешний адрес (скрипт ставит сам)|opt||"
    "enable-lan-visibility|Видимость в локальной сети|bool|true|"
    "texturepack-required|Требовать пакет текстур сервера|bool|false|"
)
# Игровые правила хранятся в мире, а не в server.properties: меняются командой gamerule
GAMERULES=(
    "keepinventory|Сохранять инвентарь|bool"
    "showcoordinates|Показывать координаты|bool"
    "showdaysplayed|Показывать прошедшие дни|bool"
    "locatorbar|Панель локатора|bool"
    "dodaylightcycle|Смена дня и ночи|bool"
    "doweathercycle|Смена погоды|bool"
    "domobspawning|Появление мобов|bool"
    "mobgriefing|Мобы портят блоки|bool"
    "pvp|Урон между игроками|bool"
    "dofiretick|Распространение огня|bool"
    "tntexplodes|Динамит взрывается|bool"
    "respawnblocksexplode|Кровати и якоря взрываются|bool"
    "naturalregeneration|Восстановление здоровья|bool"
    "doimmediaterespawn|Мгновенное возрождение|bool"
    "doentitydrops|Добыча из сущностей|bool"
    "dotiledrops|Добыча из блоков|bool"
    "recipesunlock|Открывать рецепты постепенно|bool"
    "commandblockoutput|Вывод командных блоков|bool"
    "playerssleepingpercentage|Процент спящих для пропуска ночи|0,100"
    "spawnradius|Радиус возрождения|0,128"
    "randomtickspeed|Скорость роста растений|0,4096"
    "playerwaypoints|Кого видно на панели локатора|"
    "falldamage|Урон от падения|bool"
    "firedamage|Урон от огня|bool"
    "drowningdamage|Урон от утопления|bool"
    "freezedamage|Урон от холода|bool"
    "domobloot|Добыча из мобов|bool"
    "doinsomnia|Фантомы при бессоннице|bool"
    "dolimitedcrafting|Крафт только по открытым рецептам|bool"
    "showdeathmessages|Сообщения о смерти|bool"
    "showrecipemessages|Сообщения о новых рецептах|bool"
    "showtags|Показывать метки предметов|bool"
    "showbordereffect|Эффект у границы мира|bool"
    "sendcommandfeedback|Показывать ответы команд|bool"
    "commandblocksenabled|Командные блоки работают|bool"
    "projectilescanbreakblocks|Снаряды ломают блоки|bool"
    "tntexplosiondropdecay|Динамит уничтожает часть добычи|bool"
    "maxcommandchainlength|Длина цепочки команд|0,65535"
    "functioncommandlimit|Команд в одной функции|1,10000"
    "invisiblearmor|Игроки могут скрывать надетую броню|bool"
)
# Русские названия остальных параметров: ключ|название|раздел меню (common, perf, net, cheats, tech).
# Тип и варианты берутся из файла игры. Чего здесь нет, попадает в раздел «Новые» со знаком 🆕
PROPS_RU="server-ip|Адрес для подключений на самом сервере|net
server-udp-ports|Порты UDP для игры|net
server-performance-warning-threshold-ms|Предупреждать о тормозах дольше, мс|perf
server-performance-warning-cooldown-minutes|Пауза между предупреждениями о тормозах, минут|perf
persistent-ticking-area-max-count|Постоянных активных областей, не больше|perf
persistent-ticking-area-max-chunks|Чанков в постоянной активной области, не больше|perf
transient-ticking-area-max-chunks|Чанков во временных активных областях, не больше|perf
allow-player-joining|Пускать игроков без разрешения скрипта|net
content-log-file-enabled|Журнал ошибок дополнений в файл|tech
content-log-console-output-enabled|Журнал ошибок дополнений в консоль|tech
content-log-level|Подробность журнала дополнений|tech
compression-threshold|Сжимать данные крупнее, байт|net
compression-algorithm|Способ сжатия данных|net
server-authoritative-movement-strict|Строгая проверка движения игроков|cheats
server-authoritative-dismount-strict|Строгая проверка при спешивании|cheats
server-authoritative-entity-interactions-strict|Строгая проверка действий с существами|cheats
server-authoritative-entity-attack-request-validation|Проверка вида атаки|cheats
server-authoritative-entity-attack-range-validation|Проверка дальности атаки|cheats
server-authoritative-entity-attack-range-tolerance|Запас дальности атаки, блоков|cheats
player-position-acceptance-threshold|Допуск по положению игрока|cheats
player-movement-action-direction-threshold|Допуск по направлению атаки|cheats
server-authoritative-block-breaking-pick-range-scalar|Запас дальности добычи блоков|cheats
chat-restriction|Ограничение чата|net
disable-player-interaction|Игроки не взаимодействуют друг с другом|net
client-side-chunk-generation-enabled|Дальние чанки рисует устройство игрока|perf
block-network-ids-are-hashes|Постоянные номера блоков в сети|net
disable-persona|Отключить персонажей из редактора|net
disable-custom-skins|Запретить свои скины|net
server-build-radius-ratio|Какую часть мира готовит сервер|perf
allow-outbound-script-debugging|Отладка скриптов: исходящая|tech
allow-inbound-script-debugging|Отладка скриптов: входящая|tech
force-inbound-debug-port|Отладка скриптов: порт|tech
script-debugger-listen-address|Отладка скриптов: адрес|tech
script-debugger-auto-attach|Отладка скриптов: автоподключение|tech
script-debugger-auto-attach-connect-address|Отладка скриптов: куда подключаться|tech
script-debugger-auto-attach-timeout|Отладка скриптов: ожидание|tech
script-debugger-passcode|Отладка скриптов: код доступа|tech
script-watchdog-enable|Контроль зависших скриптов|tech
script-watchdog-enable-exception-handling|Контроль скриптов: обработка ошибок|tech
script-watchdog-enable-shutdown|Контроль скриптов: выключать сервер при сбое|tech
script-watchdog-hang-exception|Контроль скриптов: прерывать зависшие|tech
script-watchdog-hang-threshold|Контроль скриптов: зависание, мс|tech
script-watchdog-spike-threshold|Контроль скриптов: рывок, мс|tech
script-watchdog-slow-threshold|Контроль скриптов: медленная работа, мс|tech
script-watchdog-memory-warning|Скрипты: предупреждать о памяти, МБ|tech
script-watchdog-memory-limit|Скрипты: предел памяти, МБ|tech
diagnostics-capture-auto-start|Диагностика: запись при старте|tech
diagnostics-capture-max-files|Диагностика: файлов, не больше|tech
diagnostics-capture-max-file-size|Диагностика: размер файла, байт|tech
disable-client-vibrant-visuals|Отключить графику Vibrant Visuals|net
sentry-rate-limit-window|Отчёты об ошибках: период, секунд|tech
sentry-max-events-per-window|Отчёты об ошибках: не больше за период|tech
enable-profiler|Профилировщик|tech
enable-editor-network-metrics|Сетевая статистика для отладчика|tech
convert-world-to-editor-project|Превратить мир в проект редактора|tech
emit-server-telemetry|Отправлять статистику разработчикам игры|tech"
# Этих параметров в server.properties нет: прежняя версия скрипта записывала их зря
BOGUS_PROPS="multiplayer|player-access|visible-lan|pvp|locator-panel|start-with-map|bonus-chest|showcoordinates|showdayspassed|recipesunlock|dofiretick|tntexplodes|doentitydrops|naturalregeneration|dotiledrops|playerssleepingpercentage|doimmediaterespawn|respawnblocksexplode|simulation-distance|spawn-radius|hardcore|enable-command-blocks"

ensure_whiptail() { command -v whiptail >/dev/null || { apt-get update && apt-get install -y whiptail; }; }

display_ru() {
    case "$1" in
        true) echo "ВКЛ" ;; false) echo "ВЫКЛ" ;;
        survival) echo "Выживание" ;; creative) echo "Творческий" ;; adventure) echo "Приключение" ;;
        peaceful) echo "Мирный" ;; easy) echo "Лёгкий" ;; normal) echo "Обычный" ;; hard) echo "Сложный" ;;
        DEFAULT) echo "Обычный мир" ;; FLAT) echo "Плоский мир" ;;
        visitor) echo "Посетитель" ;; member) echo "Участник" ;; operator) echo "Оператор" ;;
        "") echo "не задано" ;; *) echo "$1" ;;
    esac
}

# --- Параметры из файла самой игры ---

# Все параметры файла $1, включая закомментированные заготовки
prop_keys() { grep -oE '^#? ?[a-z][a-z0-9-]*=' "$1" 2>/dev/null | tr -d '# =' | awk '!s[$0]++'; }

# Строка параметра $1 из файла $2 вместе с описанием под ней
prop_block() { tr -d '\r' < "$2" | awk -v k="$1=" 'on && /^[[:space:]]*$/ {exit} on || index($0,k)==1 || index($0,"#" k)==1 || index($0,"# " k)==1 {print; on=1}'; }

# Файл с описаниями: из установленной версии игры, иначе сам server.properties
props_template() {
    if [ -f "$DEFAULT_INSTALL_DIR/$PROPS_TEMPLATE" ]; then echo "$DEFAULT_INSTALL_DIR/$PROPS_TEMPLATE"; else echo "$DEFAULT_INSTALL_DIR/server.properties"; fi
}

# Тип параметра $1 по описанию игры. Ответ: «тип|по умолчанию|варианты»
prop_type() {
    local block def allowed words re='\[([0-9]+), ?([0-9]+)\]' re2='^([0-9]+)-([0-9]+)\.?$'
    block=$(prop_block "$1" "$(props_template)")
    def=$(head -n 1 <<< "$block"); def=${def#*=}
    allowed=$(sed -nE 's/^# *Allowed values: *//p' <<< "$block" | head -n 1)
    words=$(grep -oE '"[^"]+"' <<< "$allowed" | tr -d '"' | paste -sd,)
    if grep -qiE '^"?true"?,? (or )?"?false"?' <<< "$allowed" || { [ -z "$allowed" ] && [[ "$def" =~ ^(true|false)$ ]]; }; then echo "bool|$def|"
    elif [[ "$words" == *,* ]] && ! grep -qiE 'integer|number|range|any ' <<< "$allowed"; then echo "select|$def|$words"
    elif [ -n "$words" ]; then echo "opt|$def|"
    elif grep -qi 'integer' <<< "$allowed" && [[ "$allowed" =~ $re ]]; then echo "num|$def|${BASH_REMATCH[1]},${BASH_REMATCH[2]}"
    elif [[ "$allowed" =~ $re2 ]]; then echo "num|$def|${BASH_REMATCH[1]},${BASH_REMATCH[2]}"
    else echo "opt|$def|"; fi
}

# После обновления добавляет в server.properties параметры, которых там ещё нет. Значения владельца не меняются.
# $1 = прежний файл из игры (может не быть), $2 = папка сервера
sync_properties() {
    local old="$1" f="$2/server.properties" new="$2/$PROPS_TEMPLATE" key added=() removed=()
    [ -f "$new" ] && [ -f "$f" ] || return 0
    while read -r key; do
        grep -qE "^#? ?$key=" "$f" && continue
        { [ -z "$(tail -c 1 "$f")" ] || echo; echo; prop_block "$key" "$new"; } >> "$f" && added+=("$key")
    done < <(prop_keys "$new")
    # Игра теперь включает белый список по умолчанию. Обновление не должно само закрыть вход игрокам
    if [[ " ${added[*]} " == *" allow-list "* ]]; then set_property "allow-list" "$(get_property "white-list" "$f" "false")" "$f"; fi
    if [ -n "$old" ] && [ -f "$old" ]; then
        while read -r key; do
            grep -qE "^#? ?$key=" "$new" && continue
            grep -q "^$key=" "$f" || continue
            sed -i "s/^$key=/# Убрано из игры: $key=/" "$f" && removed+=("$key")
        done < <(prop_keys "$old")
    fi
    if [ ${#added[@]} -gt 0 ]; then msg "🆕 Новые параметры игры: ${added[*]}. Они в «Настройках сервера»: с переводом в своих разделах, без перевода в пункте 6."; fi
    if [ ${#removed[@]} -gt 0 ]; then msg "Игра больше не использует: ${removed[*]}."; fi
    chown "$SERVER_USER":"$SERVER_USER" "$f"
}

# Русская подсказка к параметру; если её нет, код 1
setting_hint_ru() {
    case "$1" in
        gamemode) echo "Меняет режим для новых игроков. Чтобы сменить всем, включите «Всегда ставить режим сервера»." ;;
        level-name|level-seed|level-type) echo "Действует только при создании нового мира. Прежний мир останется в папке worlds." ;;
        tick-distance) echo "На сколько чанков вокруг игрока работает мир: мобы, растения, механизмы. Для слабого сервера 4." ;;
        view-distance) echo "На сколько чанков видно вдаль. Больше значение: больше трафика и нагрузки." ;;
        max-threads) echo "Обычно равно числу ядер. На этом сервере ядер: $HW_CPUS." ;;
        online-mode) echo "Выключать не советую: подключиться сможет кто угодно под любым именем." ;;
        allow-list) echo "Подключиться смогут только игроки из списка: меню «Управление игроками», пункт 2." ;;
        default-player-permission-level) echo "Посетитель только смотрит, участник строит, оператор управляет сервером." ;;
        allow-cheats) echo "Нужно для команд операторов и командных блоков." ;;
        server-public-ip) echo "Нужен, если сервер за NAT, как у Oracle. Свой адрес скрипт потом не меняет, пустой заполняет сам." ;;
        *) return 1 ;;
    esac
}
# Русская подсказка, а если её нет, описание из файла игры
setting_hint() { setting_hint_ru "$1" || prop_block "$1" "$(props_template)" | sed -n '2,$s/^# \{0,1\}//p' | cut -c1-300 | head -n 9; }

save_prop() {
    if set_property "$1" "$2" "$DEFAULT_INSTALL_DIR/server.properties"; then PROPS_CHANGED=true
    else whiptail --msgbox "❌ Не удалось сохранить настройку." 8 50; fi
}

# Окно выбора: заголовок, подсказка, текущее значение, варианты через запятую
choose_value() {
    local title="$1" hint="$2" cur="$3" opt args=() list
    IFS=, read -r -a list <<< "$4"
    for opt in "${list[@]}"; do args+=("$opt" "$(display_ru "$opt")" "$([ "$opt" = "$cur" ] && echo ON || echo OFF)"); done
    whiptail --title "$title" --radiolist "$hint\n\nПробел: отметить, Enter: сохранить" 24 78 "${#list[@]}" "${args[@]}" 3>&1 1>&2 2>&3
}

# Окно ввода: заголовок, подсказка, текущее значение, «мин,макс» или пусто
input_value() {
    local title="$1" hint="$2" val="$3" range="$4"
    [ -n "$range" ] && hint="$hint\n\nОт ${range%,*} до ${range#*,}"
    while true; do
        val=$(whiptail --title "$title" --inputbox "$hint" 22 78 -- "$val" 3>&1 1>&2 2>&3) || return 1
        if [ -n "$range" ] && ! validate_number "$val" "${range%,*}" "${range#*,}"; then
            whiptail --msgbox "❌ Нужно число от ${range%,*} до ${range#*,}." 8 50; continue
        fi
        echo "$val"; return 0
    done
}

# Меню параметров server.properties: заголовок и описания параметров
props_menu() {
    local title="$1" f="$DEFAULT_INSTALL_DIR/server.properties" spec key name type def extra items choice cur val; shift
    while true; do
        items=()
        for spec in "$@"; do
            IFS='|' read -r key name type def extra <<< "$spec"
            cur=$(display_ru "$(get_property "$key" "$f" "$def")")
            # Закомментированный параметр: действует значение самой игры
            if ! grep -q "^$key=" "$f" && grep -qE "^# ?$key=" "$f"; then cur="не задано"; fi
            items+=("$key" "$name: $(fmt_value "$cur" 25)")
        done
        choice=$(whiptail --title "$title" --menu "Выберите параметр:" 22 100 12 "${items[@]}" "0" "← Назад" 3>&1 1>&2 2>&3) || return 0
        [ "$choice" = "0" ] && return 0
        for spec in "$@"; do
            IFS='|' read -r key name type def extra <<< "$spec"
            [ "$key" = "$choice" ] || continue
            cur=$(get_property "$key" "$f" "$def")
            if ! grep -q "^$key=" "$f" && grep -qE "^# ?$key=" "$f"; then cur=""; fi
            case "$type" in
                bool) val=$(choose_value "$name" "$(setting_hint "$key")" "${cur,,}" "true,false") || break ;;
                select) val=$(choose_value "$name" "$(setting_hint "$key")" "$cur" "$extra") || break ;;
                *) val=$(input_value "$name" "$(setting_hint "$key")" "$cur" "$extra") || break
                   if [ -z "$val" ] && [ "$key" != "level-seed" ] && [ "$type" != "opt" ]; then whiptail --msgbox "❌ Значение не может быть пустым." 8 50; break; fi ;;
            esac
            if { [ -n "$val" ] || [ "$key" = "level-seed" ] || [ "$type" = "opt" ]; } && [ "$val" != "$cur" ]; then save_prop "$key" "$val"; fi
            break
        done
    done
}

# Значение правила $1 из ответа сервера $2
gamerule_from() { grep -oiE "(^|[ ,])$1 *= *[a-z0-9]+" <<< "$2" | tail -n 1 | sed 's/.*= *//' | tr '[:upper:]' '[:lower:]'; }

# Все правила «ключ|название|тип»: сначала новые из ответа сервера $1, потом с переводом
gamerules_list() {
    local key cur type known
    known=$(printf '%s\n' "${GAMERULES[@]}" | cut -d'|' -f1)
    while read -r key _ cur; do
        [ -n "$key" ] || continue
        if [[ "$cur" =~ ^(true|false)$ ]]; then type=bool; elif [[ "$cur" =~ ^[0-9]+$ ]]; then type="0,2147483647"; else type=""; fi
        echo "${key,,}|🆕 $key|$type"
    done < <(grep -oE '[A-Za-z]+ = [A-Za-z0-9_.-]+' <<< "$1" | awk -v k="$known" 'BEGIN {n=split(k,a,"\n"); for(i=1;i<=n;i++) s[a[i]]=1} !(tolower($1) in s) {s[tolower($1)]=1; print}')
    printf '%s\n' "${GAMERULES[@]}"
}

# Поставить правило $1 = $2. Код 1: сервер отклонил (причина в RULE_ERROR), 2: не ответил
set_gamerule() {
    local answer
    RULE_ERROR=""
    answer=$(bds_query "gamerule $1 $2" 'game ?rule .*(updated|=)|error|unknown|cheats|permission' 5) || return 2
    RULE_ERROR=$(grep -iE 'error|unknown|cheats|permission' <<< "$answer" | head -n 3)
    [ -z "$RULE_ERROR" ]
}

gamerules_menu() {
    local all spec key name type items choice cur val rules
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        whiptail --msgbox "Игровые правила меняются только на работающем сервере.\n\nЗапустите его: «Управление активным сервером», пункт 1." 11 70; return 1
    fi
    while true; do
        echo "Читаю правила с сервера..."
        all=$(bds_query "gamerule" 'keepinventory *=' 5)
        mapfile -t rules < <(gamerules_list "$all")
        items=()
        for spec in "${rules[@]}"; do
            IFS='|' read -r key name type <<< "$spec"
            cur=$(gamerule_from "$key" "$all")
            items+=("$key" "$name: $([ -n "$cur" ] && display_ru "$cur" || echo '?')")
        done
        choice=$(whiptail --title "Игровые правила" --menu "Применяются сразу и сохраняются в мире.\n«?» = сервер не сообщил значение." 24 90 14 "${items[@]}" "0" "← Назад" 3>&1 1>&2 2>&3) || return 0
        [ "$choice" = "0" ] && return 0
        for spec in "${rules[@]}"; do
            IFS='|' read -r key name type <<< "$spec"
            [ "$key" = "$choice" ] || continue
            cur=$(gamerule_from "$key" "$all")
            if [ "$type" = "bool" ]; then val=$(choose_value "$name" "" "$cur" "true,false") || break
            else val=$(input_value "$name" "" "$cur" "$type") || break; fi
            [ -n "$val" ] || break
            set_gamerule "$key" "$val"
            case $? in
                1) whiptail --msgbox "Сервер отклонил команду:\n\n$RULE_ERROR" 14 76 ;;
                2) whiptail --msgbox "Команда отправлена, но сервер не ответил. Проверьте значение в списке." 9 70 ;;
            esac
            break
        done
    done
}

# Раздел меню: $1 заголовок, $2 код раздела в PROPS_RU, дальше постоянные параметры раздела.
# Параметры из PROPS_RU показываются, только если они есть в установленной версии игры
props_section() {
    local title="$1" code="$2" key name sec specs=() have; shift 2
    have=$(prop_keys "$DEFAULT_INSTALL_DIR/server.properties")
    while IFS='|' read -r key name sec; do
        if [ "$sec" = "$code" ] && grep -qxF -- "$key" <<< "$have"; then specs+=("$key|$name|$(prop_type "$key")"); fi
    done <<< "$PROPS_RU"
    if [ $(($# + ${#specs[@]})) -eq 0 ]; then whiptail --msgbox "В этой версии игры таких параметров нет." 8 60; return 0; fi
    props_menu "$title" "$@" "${specs[@]}"
}

# Параметры, для которых ещё нет русского названия и раздела
new_props() {
    local spec known="server-port|server-portv6|allow-cheats|white-list"
    for spec in "${PROPS_COMMON[@]}" "${PROPS_PERF[@]}" "${PROPS_NETWORK[@]}"; do known="$known|${spec%%|*}"; done
    prop_keys "$DEFAULT_INSTALL_DIR/server.properties" | grep -vxE "$known" | grep -vxFf <(cut -d'|' -f1 <<< "$PROPS_RU")
}

configure_new_settings() {
    local key specs=()
    while read -r key; do specs+=("$key|🆕 $key|$(prop_type "$key")"); done < <(new_props)
    if [ ${#specs[@]} -eq 0 ]; then whiptail --msgbox "Новых параметров без перевода нет: все уже в своих разделах." 8 70; return 0; fi
    props_menu "Новые параметры (ещё без перевода)" "${specs[@]}"
}

configure_menu() {
    ensure_whiptail
    if ! is_server_installed; then error "Сервер не установлен."; return 1; fi
    local f="$DEFAULT_INSTALL_DIR/server.properties" choice
    PROPS_CHANGED=false
    if grep -qE "^($BOGUS_PROPS)=" "$f"; then
        sed -i -E "/^($BOGUS_PROPS)=/d" "$f"
        whiptail --msgbox "Прежняя версия скрипта записывала часть настроек (координаты, огонь, динамит, PvP и другие) в server.properties, где игра их не читает.\n\nЯ убрал эти строки. Нужные значения поставьте в разделе «Игровые правила»." 14 76
    fi
    while true; do
        choice=$(whiptail --title "Настройки сервера" --menu "Сервер: $(get_property "server-name" "$f" "$ACTIVE_SERVER_ID") (ID: $ACTIVE_SERVER_ID)" 18 78 8 \
            "1" "Общие: имя, режим, сложность, мир" \
            "2" "Производительность: дистанции, потоки" \
            "3" "Игроки и сеть" \
            "4" "Игровые правила (gamerules)" \
            "5" "Читы и защита от читеров" \
            "6" "Новые параметры, ещё без перевода: $(new_props | wc -l)" \
            "7" "Для опытных: журналы, отладка скриптов" \
            "0" "← Назад" 3>&1 1>&2 2>&3) || break
        case $choice in
            1) props_section "Общие" common "${PROPS_COMMON[@]}" ;;
            2) props_section "Производительность" perf "${PROPS_PERF[@]}" ;;
            3) props_section "Игроки и сеть" net "${PROPS_NETWORK[@]}" ;;
            4) gamerules_menu ;;
            5) props_section "Читы и защита от читеров" cheats "allow-cheats|Разрешить читы и команды|bool|false|" ;;
            6) configure_new_settings ;;
            7) props_section "Для опытных" tech ;;
            *) break ;;
        esac
    done
    if $PROPS_CHANGED; then offer_restart; fi
    return 0
}

# Helper to format value for menu display (truncate long values)
fmt_value() {
    local val="$1"
    local max_len="${2:-20}"  # По умолчанию 20 символов
    if [ ${#val} -gt $max_len ]; then
        echo "${val:0:$((max_len-3))}..."
    else
        echo "$val"
    fi
}

# Helper to validate number
validate_number() {
    local num="$1"
    local min="${2:-0}"
    local max="${3:-2147483647}"
    
    # Проверяем, что это число
    if ! [[ "$num" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    
    # Проверяем диапазон
    if [ "$num" -lt "$min" ] || [ "$num" -gt "$max" ]; then
        return 1
    fi
    
    return 0
}

# Белый список: включить или выключить (allow-list в server.properties)
toggle_allowlist() {
    local f="$DEFAULT_INSTALL_DIR/server.properties" cur new="true" word="on"
    cur=$(get_property "allow-list" "$f" "$(get_property "white-list" "$f" "false")")
    if [ "${cur,,}" = "true" ]; then new="false"; word="off"; fi
    msg "Белый список сейчас: $(display_ru "${cur,,}")"
    if [ "$new" = "true" ] && ! jq -e 'length > 0' "$DEFAULT_INSTALL_DIR/allowlist.json" >/dev/null 2>&1; then
        warning "Список пуст: после включения никто не сможет зайти. Сначала добавьте игроков (пункт 2)."
    fi
    ask_yn "Переключить на $(display_ru "$new")?" N || return 0
    sed -i '/^white-list=/d' "$f"
    set_property "allow-list" "$new" "$f" || return 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then bds_send "allowlist $word"; fi
    msg "✅ Белый список: $(display_ru "$new")."
}

# Изменить allowlist.json программой jq: аргументы передаются в jq
allowlist_edit() {
    local file="$DEFAULT_INSTALL_DIR/allowlist.json" tmp
    tmp=$(mktemp) || return 1
    if jq "$@" "$file" > "$tmp" && [ -s "$tmp" ]; then
        cat "$tmp" > "$file"; rm -f "${tmp:?}"
        chown "$SERVER_USER":"$SERVER_USER" "$file"
    else
        rm -f "${tmp:?}"; error "Не удалось изменить $file."; return 1
    fi
    if systemctl is-active --quiet "$SERVICE_NAME"; then bds_send "allowlist reload" || warning "Изменения подействуют после перезапуска сервера."; fi
}

manage_allowlist() {
    local dir="$DEFAULT_INSTALL_DIR" file="$DEFAULT_INSTALL_DIR/allowlist.json" choice name players=()
    # Старый файл whitelist.json игра больше не читает: переносим игроков из него
    if [ ! -s "$file" ] || [ "$(jq 'length' "$file" 2>/dev/null)" = "0" ]; then
        if jq -e 'length > 0' "$dir/whitelist.json" >/dev/null 2>&1; then
            cp "$dir/whitelist.json" "$file"; msg "Игроки перенесены из старого whitelist.json."
        elif [ ! -s "$file" ]; then
            echo "[]" > "$file"
        fi
        chown "$SERVER_USER":"$SERVER_USER" "$file"
    fi
    if ! jq -e 'type == "array"' "$file" >/dev/null 2>&1; then error "Файл $file повреждён."; return 1; fi
    while true; do
        echo ""; echo "--- Белый список (ID: $ACTIVE_SERVER_ID) ---"
        jq -r 'if length == 0 then "(пусто)" else .[] | "- \(.name)" end' "$file"
        echo "1. Добавить игрока"; echo "2. Удалить игрока"; echo "3. Очистить список"; echo "0. Назад"
        read -r -p "Выберите (0-3): " choice
        case $choice in
            1)
                read -r -p "Имя игрока (Xbox Live): " name
                if [ -z "$name" ]; then msg "Имя пустое, ничего не изменено."
                elif jq -e --arg n "$name" 'any(.[]; (.name // "" | ascii_downcase) == ($n | ascii_downcase))' "$file" >/dev/null; then msg "Игрок '$name' уже в списке."
                else allowlist_edit --arg n "$name" '. += [{"ignoresPlayerLimit": false, "name": $n}]' && msg "✅ Игрок '$name' добавлен."; fi ;;
            2)
                mapfile -t players < <(jq -r '.[].name' "$file")
                if [ ${#players[@]} -eq 0 ]; then msg "Список пуст."
                elif pick_from_list "Кого удалить:" "${players[@]}"; then
                    allowlist_edit --arg n "$PICKED" 'map(select(.name != $n))' && msg "✅ Игрок '$PICKED' удалён."
                fi ;;
            3) if ask_yn "Очистить весь белый список?" N; then allowlist_edit 'map(empty)' && msg "✅ Список очищен."; else msg "Отменено."; fi ;;
            0|"") return 0 ;;
            *) msg "Неверная опция." ;;
        esac
    done
}

manage_operators() {
    local choice name cmd answer
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then warning "Сервер не запущен: команды op и deop отправить некуда."; return 1; fi
    if [ "$(get_property "allow-cheats" "$DEFAULT_INSTALL_DIR/server.properties" "false")" != "true" ]; then
        warning "Читы выключены: оператор не сможет пользоваться командами в игре. Включить: «Настройки сервера», пункт 5."
    fi
    while true; do
        echo ""; echo "--- Операторы (ID: $ACTIVE_SERVER_ID) ---"
        echo "1. Назначить оператора"; echo "2. Снять оператора"; echo "3. Кто сейчас в игре"; echo "0. Назад"
        read -r -p "Выберите (0-3): " choice
        case $choice in
            1|2)
                cmd="op"; [ "$choice" = "2" ] && cmd="deop"
                read -r -p "Точное имя игрока (он должен быть в игре): " name
                if ! [[ "$name" =~ ^[[:alnum:]\ _\(\)-]+$ ]]; then msg "Имя пустое или содержит недопустимые знаки."; continue; fi
                answer=$(bds_query "$cmd \"$name\"" 'opped|could not|error|no targets|unknown' 5) || msg "Команда отправлена, но сервер не ответил."
                grep -iE 'opped|could not|error|no targets|unknown' <<< "$answer" ;;
            3)
                if answer=$(bds_query "list" 'There are [0-9]+/[0-9]+ players'); then grep -A1 'There are' <<< "$answer"
                else warning "Сервер не ответил."; fi ;;
            0|"") return 0 ;;
            *) msg "Неверная опция." ;;
        esac
    done
}

players_menu() {
    local choice
    if ! is_server_installed; then error "Сервер (ID: ${ACTIVE_SERVER_ID:-N/A}) не установлен."; return 1; fi
    while true; do
        echo ""; echo "--- Управление игроками (ID: $ACTIVE_SERVER_ID) ---"
        echo "1. Включить или отключить белый список"
        echo "2. Игроки в белом списке"
        echo "3. Операторы и список онлайн"
        echo "0. Назад"
        read -r -p "Выберите опцию: " choice
        case $choice in
            1) toggle_allowlist ;; 2) manage_allowlist ;; 3) manage_operators ;; 0) return 0 ;;
            *) msg "Неверная опция." ;;
        esac
    done
}

# Выбор хранилища. Результат: STORAGE_CHOICE = local или both; код 1 = отмена
select_backup_storage() {
    local choice status="❌ не настроен"
    STORAGE_CHOICE="local"
    is_gdrive_configured && status="✅ настроен"
    echo "Где хранить копии:"
    echo "1. На этом сервере ($BACKUP_DIR)"
    echo "2. На сервере и на Google Диске ($status)"
    echo "0. Отмена"
    read -r -p "Ваш выбор [Enter = 1]: " choice
    case "${choice:-1}" in
        1) ;;
        2)
            if ! is_gdrive_configured; then
                ask_yn "Google Диск не настроен. Настроить сейчас?" Y && setup_gdrive_rclone || { msg "Отменено."; return 1; }
            fi
            STORAGE_CHOICE="both" ;;
        *) msg "Отменено."; return 1 ;;
    esac
}

create_backup_with_storage() { select_backup_storage && run_backup "$STORAGE_CHOICE"; }

# Уже настроенное задание с меткой $1: удалить или изменить. Код 0 = продолжать настройку
schedule_exists_menu() {
    local choice
    cron_has "$1" || return 0
    msg "Расписание уже настроено."
    echo "1. Изменить"; echo "2. Удалить"; echo "0. Оставить как есть"
    read -r -p "Ваш выбор [Enter = 0]: " choice
    case "$choice" in
        1) return 0 ;;
        2) cron_remove "$1"; msg "✅ Расписание удалено."; return 1 ;;
        *) return 1 ;;
    esac
}

# Расписание бэкапа: $1 метка, $2 аргументы скрипта (без хранилища), $3 журнал
setup_backup_schedule() {
    local marker="$1" args="$2" log="$3" choice when
    schedule_exists_menu "$marker" || return 0
    select_backup_storage || return 0
    echo "Как часто:"
    echo "1. Каждый день в 04:00"
    echo "2. Дважды в день: 04:00 и 16:00"
    echo "3. Раз в неделю: воскресенье, 04:00"
    echo "4. Каждый час"
    echo "5. Своё выражение cron"
    read -r -p "Ваш выбор: " choice
    case $choice in
        1) when="0 4 * * *" ;; 2) when="0 4,16 * * *" ;; 3) when="0 4 * * 0" ;; 4) when="0 * * * *" ;;
        5) read -r -p "Выражение cron (например 30 2 * * *): " when ;;
        *) msg "Отменено."; return 1 ;;
    esac
    if ! [[ "$when" =~ ^([0-9*,/-]+\ +){4}[0-9*,/-]+$ ]]; then error "Неверное выражение cron."; return 1; fi
    refresh_self_copy || { error "Не удалось сохранить копию скрипта для заданий."; return 1; }
    if cron_set "$marker" "$(cron_line "$when" "$args $STORAGE_CHOICE" "$log" "$marker")"; then
        msg "✅ Автобэкап настроен: $when, хранилище: $STORAGE_CHOICE."
        msg "   Хранятся копии: $(backup_policy_text)."
        msg "   Журнал: $log"
    else
        error "Не удалось записать crontab."; return 1
    fi
}

setup_auto_backup() {
    msg "--- Автобэкап ВСЕХ серверов по расписанию ---"
    setup_backup_schedule "minecraft_autobackup_all" "--auto-backup" "/var/log/minecraft_backup.log"
}

setup_auto_backup_server() {
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    msg "--- Автобэкап сервера '$ACTIVE_SERVER_ID' по расписанию ---"
    setup_backup_schedule "minecraft_autobackup_${ACTIVE_SERVER_ID}" "--auto-backup-server $ACTIVE_SERVER_ID" "/var/log/minecraft_backup_${ACTIVE_SERVER_ID}.log"
}

setup_auto_update() {
    local marker choice when log
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    if ! command -v crontab &>/dev/null; then error "Нет программы crontab. Установите: apt install cron"; return 1; fi
    marker="minecraft_autoupdate_${ACTIVE_SERVER_ID}"; log="/var/log/minecraft_update_${ACTIVE_SERVER_ID}.log"
    msg "--- Автообновление сервера '$ACTIVE_SERVER_ID' ---"
    schedule_exists_menu "$marker" || return 0
    echo "Как часто проверять обновления:"
    echo "1. Каждый час"; echo "2. Каждый день в 04:30"; echo "3. Раз в неделю: воскресенье, 04:30"; echo "0. Отмена"
    read -r -p "Ваш выбор: " choice
    case $choice in
        1) when="30 * * * *" ;; 2) when="30 4 * * *" ;; 3) when="30 4 * * 0" ;; *) msg "Отменено."; return 0 ;;
    esac
    refresh_self_copy || { error "Не удалось сохранить копию скрипта для заданий."; return 1; }
    if cron_set "$marker" "$(cron_line "$when" "--auto-update $ACTIVE_SERVER_ID" "$log" "$marker")"; then
        msg "✅ Автообновление настроено. Если кто-то играет, обновление откладывается. Журнал: $log"
    else
        error "Не удалось записать crontab."; return 1
    fi
}

# --- Бэкап после выхода последнего игрока (таймер systemd) ---

# $1 ID сервера, $2 интервал в минутах, $3 хранилище
install_backup_timer() {
    local id="$1" interval="${2:-2}" storage="${3:-local}" unit
    [ -n "$id" ] || return 1
    unit="$UNIT_DIR/minecraft-backup-timer@${id}"
    refresh_self_copy || { error "Не удалось сохранить копию скрипта для заданий."; return 1; }
    cat > "$unit.service" << UNIT
[Unit]
Description=Backup Check Service for server ${id}
After=network.target

[Service]
Type=oneshot
Nice=10
ExecStart=/bin/bash $SELF_LOCAL --check-empty-backup ${id} ${storage}
UNIT
    cat > "$unit.timer" << UNIT
[Unit]
Description=Backup Timer for Minecraft server ${id}

[Timer]
OnCalendar=*:0/${interval}
AccuracySec=30

[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
}

remove_backup_timer() {
    local id="${1:?}" unit="minecraft-backup-timer@${1:?}"
    if [ -f "$UNIT_DIR/$unit.timer" ] || [ -f "$UNIT_DIR/$unit.service" ]; then
        systemctl disable --now "$unit.timer" >/dev/null 2>&1
        rm -f "${UNIT_DIR:?}/$unit.timer" "${UNIT_DIR:?}/$unit.service"
        systemctl daemon-reload
    fi
    rm -f "${STATE_DIR:?}/players_$id"
}

setup_auto_backup_on_empty() {
    local timer choice interval
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    timer="minecraft-backup-timer@${ACTIVE_SERVER_ID}.timer"
    msg "--- Бэкап после выхода последнего игрока (сервер '$ACTIVE_SERVER_ID') ---"
    msg "Скрипт раз в несколько минут проверяет, есть ли игроки. Все вышли: создаётся одна копия."
    if [ -f "$UNIT_DIR/$timer" ]; then
        msg "Уже настроено."
        echo "1. Изменить"; echo "2. Удалить"; echo "0. Оставить как есть"
        read -r -p "Ваш выбор [Enter = 0]: " choice
        case "$choice" in
            1) ;;
            2) remove_backup_timer "$ACTIVE_SERVER_ID"; msg "✅ Отключено."; return 0 ;;
            *) return 0 ;;
        esac
    fi
    select_backup_storage || return 0
    echo "Как часто проверять:"
    echo "1. Каждую минуту"; echo "2. Каждые 2 минуты"; echo "3. Каждые 5 минут"; echo "4. Каждые 10 минут"
    read -r -p "Ваш выбор [Enter = 2]: " choice
    case "$choice" in 1) interval=1 ;; 3) interval=5 ;; 4) interval=10 ;; *) interval=2 ;; esac
    cron_remove "minecraft_emptybackup_${ACTIVE_SERVER_ID}"
    install_backup_timer "$ACTIVE_SERVER_ID" "$interval" "$STORAGE_CHOICE" || return 1
    if systemctl enable --now "$timer" >/dev/null 2>&1; then
        systemctl restart "$timer"
        msg "✅ Настроено: проверка каждые $interval мин., хранилище: $STORAGE_CHOICE."
        msg "   Журнал: journalctl -u ${timer%.timer}.service"
    else
        error "Не удалось запустить таймер $timer."; return 1
    fi
}

# Функция для ручного обновления сервера (пользователь предоставляет архив)
manual_update_server() {
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран для обновления."; return 1; fi
    msg "--- Установка Обновления Сервера (ID: $ACTIVE_SERVER_ID) ВРУЧНУЮ ---"

    local user_downloaded_zip
    read -p "Введите ПОЛНЫЙ путь к скачанному вами .zip архиву новой версии сервера: " user_downloaded_zip

    if [ -z "$user_downloaded_zip" ] || [ ! -f "$user_downloaded_zip" ]; then
        error "Файл архива '$user_downloaded_zip' не найден или путь не указан."
        return 1
    fi

    local new_version_manual
    read -p "Введите номер новой версии, которую вы устанавливаете (например, 1.21.80.01): " new_version_manual

    if [ -z "$new_version_manual" ]; then
        warning "Номер версии не указан. Файл 'version' не будет обновлен."
    fi

    msg "Вы собираетесь обновить сервер '$ACTIVE_SERVER_ID' используя файл: $user_downloaded_zip"
    msg "Будет установлена версия: ${new_version_manual:-'не указана'}"
    read -p "Продолжить установку обновления? (yes/no): " CONFIRM_MANUAL_UPDATE
    if [[ "$CONFIRM_MANUAL_UPDATE" != "yes" ]]; then
        msg "Установка обновления отменена."
        return 1
    fi

    perform_update_core "$user_downloaded_zip" "$new_version_manual"
}

# --- Функции Мультисерверного режима ---

# Загрузка конфигурации конкретного сервера
load_server_config() {
    local server_id="$1"
    if [ -z "$server_id" ]; then error "Не указан ID сервера."; return 1; fi
    # Проверяем существование файла конфига перед чтением
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then error "Файл конфигурации серверов '$SERVERS_CONFIG_FILE' не найден."; return 1; fi

    # Ищем строку для указанного сервера, игнорируя комментарии
    local server_info=$(grep -v '^#' "$SERVERS_CONFIG_FILE" | grep "^${server_id}:")
    if [ -z "$server_info" ]; then error "Сервер с ID '$server_id' не найден в '$SERVERS_CONFIG_FILE'."; return 1; fi

    local id name port dir service
    IFS=':' read -r id name port dir service <<< "$server_info"

    # Проверяем корректность извлеченных значений
    if [ -z "$dir" ] || [ -z "$service" ] || [ -z "$port" ] || [ -z "$name" ]; then
        error "Некорректная или неполная запись для сервера с ID '$server_id' в конфигурации."
        # Сбрасываем глобальные переменные на всякий случай
        ACTIVE_SERVER_ID=""; DEFAULT_INSTALL_DIR=""; SERVICE_NAME=""; SERVER_PORT=""; SERVICE_FILE=""
        return 1
    fi

    # Обновляем глобальные переменные
    DEFAULT_INSTALL_DIR="$dir"
    SERVICE_NAME="$service"
    SERVICE_FILE="$UNIT_DIR/${service}"
    SERVER_PORT="$port"
    ACTIVE_SERVER_ID="$id"

    msg ">>> Активный сервер: $id (Порт: $port, Путь: $dir, Сервис: $service) <<<"
    return 0
}

# Установка сервера: $1 папка, $2 служба, $3 порт, $4 локальный zip (необязательно)
install_bds() {
    local dir="$1" service="$2" port="$3" zip="$4" tmp="" url ver
    if [ -z "$dir" ] || [ -z "$service" ] || [ -z "$port" ]; then error "Внутренняя ошибка: неверные аргументы install_bds."; return 1; fi
    msg "--- Установка сервера в '$dir' ---"
    if [ -z "$zip" ]; then
        if ! url=$(get_latest_bedrock_version_info); then
            error "Не удалось получить ссылку на скачивание. Скачайте zip с minecraft.net и выберите установку из файла."; return 1
        fi
        tmp=$(mktemp -d /var/tmp/bds_install.XXXXXX) || return 1
        zip="$tmp/$(basename "$url")"
        msg "Скачивание: $url"
        if ! wget -q --show-progress -U "$HTTP_UA" -O "$zip" "$url"; then rm -rf "${tmp:?}"; error "Ошибка при скачивании."; return 1; fi
    fi
    ver=$(basename "$zip" | sed -nE 's/^bedrock-server-([0-9.]+)\.zip$/\1/p')
    if ! unzip -tq "$zip" bedrock_server >/dev/null 2>&1; then
        [ -n "$tmp" ] && rm -rf "${tmp:?}"
        error "Архив повреждён или это не Bedrock Server для Linux."; return 1
    fi
    mkdir -p "$dir"
    if ! unzip -q -o "$zip" -d "$dir"; then
        [ -n "$tmp" ] && rm -rf "${tmp:?}"
        error "Ошибка при распаковке."; return 1
    fi
    [ -n "$tmp" ] && rm -rf "${tmp:?}"
    [ -n "$ver" ] && echo "$ver" > "$dir/version"
    chmod +x "$dir/bedrock_server"
    cp "$dir/server.properties" "$dir/$PROPS_TEMPLATE"
    set_property "server-port" "$port" "$dir/server.properties"
    if grep -q '^server-portv6=' "$dir/server.properties"; then set_property "server-portv6" "$((port + 1))" "$dir/server.properties"; fi
    chown -R "$SERVER_USER":"$SERVER_USER" "$dir"
    create_systemd_service "$dir" "$service" || return 1
    open_firewall_port "$port"
    msg "✅ Сервер установлен${ver:+, версия $ver}."
}

# Удаление сервера (файлы, сервис, порт)
uninstall_bds() {
    local dir="$1"
    local service="$2"
    local port="$3"

    msg "--- Процесс удаления сервера ---"

    # 1. Остановка и отключение сервиса
    if sudo systemctl is-active --quiet "$service"; then
        msg "Остановка сервиса '$service'..."
        sudo systemctl stop "$service"
    fi
    if sudo systemctl is-enabled --quiet "$service"; then
        msg "Отключение автозапуска..."
        sudo systemctl disable "$service"
    fi

    # 2. Удаление файла сервиса
    local service_file="$UNIT_DIR/$service"
    if [ -f "$service_file" ]; then
        msg "Удаление файла сервиса..."
        sudo rm -f "$service_file"
        sudo systemctl daemon-reload
    fi

    # 3. Закрытие порта
    if [ -n "$port" ]; then
        close_firewall_port "$port"
    fi

    # 4. Удаление файлов
    if [ -d "$dir" ]; then
        msg "Удаление директории сервера '$dir'..."
        rm -rf "${dir:?}"
    else
        warning "Директория '$dir' не найдена."
    fi

    msg "✅ Сервер удален."
    return 0
}

# Установить и записать в список: $1 ID, $2 имя в игре, $3 порт, $4 локальный zip (необязательно). Активный сервер не меняется
add_server() {
    local id="$1" name="$2" port="$3" dir="$SERVERS_BASE_DIR/$1" service="bds_$1.service" prev="$ACTIVE_SERVER_ID"
    if [ -d "$dir" ]; then error "Директория '$dir' уже существует."; return 1; fi
    if ! install_bds "$dir" "$service" "$port" "$4" || [ ! -f "$dir/bedrock_server" ]; then
        error "Не удалось завершить установку нового сервера."
        # Чистим то, что могло быть создано частично
        rm -rf "${dir:?}"
        if [ -f "$UNIT_DIR/$service" ]; then rm -f "${UNIT_DIR:?}/$service"; systemctl daemon-reload; fi
        return 1
    fi
    set_property "server-name" "$name" "$dir/server.properties" && msg "Имя сервера установлено: '$name'"
    echo "$id:$id:$port:$dir:$service" >> "$SERVERS_CONFIG_FILE"
    msg "Сервер '$name' (ID: $id) добавлен в $SERVERS_CONFIG_FILE."
    # Настройки игры под это железо (архитектура, ядра, память)
    if load_server_config "$id" >/dev/null && apply_tuning; then msg "✅ Настройки подобраны под этот сервер: $(hw_text)."; fi
    if [ -n "$prev" ]; then load_server_config "$prev" >/dev/null; fi
    return 0
}

# Создание нового сервера
create_new_server() {
    msg "--- Создание нового сервера Minecraft Bedrock ---"

    local server_id server_display_name server_port
    
    # 1. Запрос ID сервера
    while [ -z "$server_id" ]; do
        read -r -p "Введите уникальный ID для нового сервера (латиница, цифры, _, -; Enter = отмена): " server_id
        if [ -z "$server_id" ]; then msg "Отменено."; return 0; fi
        valid_new_id "$server_id" || server_id=""
    done
    
    # 2. Запрос отображаемого имени сервера (server-name в server.properties)
    read -p "Введите имя сервера (отображается в игре) [Dedicated Server]: " server_display_name
    server_display_name=${server_display_name:-"Dedicated Server"}
    
    msg "Создается сервер: ID=$server_id, Имя='$server_display_name'"

    # Запрос порта
    read -p "Введите порт для сервера (например, 19132): " server_port
    server_port=${server_port:-19132}
    if ! [[ "$server_port" =~ ^[0-9]+$ ]] || [ "$server_port" -lt 1024 ] || [ "$server_port" -gt 65535 ]; then error "Некорректный порт (1024-65535)."; return 1; fi
    # Проверка уникальности порта (игнорируя комментарии)
    if grep -v '^#' "$SERVERS_CONFIG_FILE" | grep -q ":${server_port}:"; then
        warning "Порт $server_port уже используется другим сервером!"
        read -p "Продолжить с этим портом (может вызвать проблемы)? (yes/no): " CONT
        if [[ "$CONT" != "yes" ]]; then msg "Создание сервера отменено."; return 1; fi
    fi

    if [ -d "$SERVERS_BASE_DIR/$server_id" ]; then error "Директория '$SERVERS_BASE_DIR/$server_id' уже существует."; return 1; fi

    # Выбор метода установки
    echo "Выберите метод установки:"
    echo "1. Скачать автоматически (с minecraft.net)"
    echo "2. Использовать локальный zip-файл"
    local install_method
    read -p "Ваш выбор [1]: " install_method
    install_method=${install_method:-1}

    local local_zip=""
    if [[ "$install_method" == "2" ]]; then
        read -p "Введите полный путь к zip-файлу: " local_zip
        if [ ! -f "$local_zip" ]; then
            error "Файл '$local_zip' не найден."
            return 1
        fi
    fi

    msg "Установка нового сервера '$server_display_name' (ID: $server_id)..."
    add_server "$server_id" "$server_display_name" "$server_port" "$local_zip" || return 1

    (SERVER_PORT="$server_port"; oracle_port_hint)

    # Предлагаем сделать его активным
    read -p "Сделать '$server_display_name' активным сервером сейчас? (yes/no): " ACTIVATE_NEW
    if [[ "$ACTIVATE_NEW" == "yes" ]]; then
        if ! load_server_config "$server_id"; then
             warning "Не удалось автоматически активировать новый сервер."
        else
             # Автозапуск
             msg "Запуск нового сервера..."
             if start_server; then
                 msg "Сервер запущен!"
             else
                 warning "Не удалось запустить сервер."
             fi
        fi
    fi
    return 0
}

# Удаление существующего сервера (вызывается из главного меню для активного)
delete_server() {
    msg "--- Удаление Активного Сервера Minecraft Bedrock ---"
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран для удаления."; return 1; fi

    # Получаем данные АКТИВНОГО сервера
    local id=$ACTIVE_SERVER_ID
    local name=$(grep "^${id}:" "$SERVERS_CONFIG_FILE" | cut -d':' -f2)
    local port=$SERVER_PORT
    local dir=$DEFAULT_INSTALL_DIR
    local service=$SERVICE_NAME

    warning "ВНИМАНИЕ! Удаление сервера (ID: $id) приведет к потере всех данных из '$dir'!"
    read -p "Создать резервную копию ПЕРЕД удалением? (yes/no): " BACKUP_CONFIRM
    if [[ "$BACKUP_CONFIRM" == "yes" ]]; then
        msg "Создание резервной копии для сервера '$id'..."
        if create_backup; then
            msg "Резервная копия создана."
        else
            warning "Не удалось создать копию!"
            read -p "Продолжить удаление БЕЗ копии? (yes/no): " CONT_DEL
            if [[ "$CONT_DEL" != "yes" ]]; then msg "Удаление отменено."; return 1; fi
        fi
    fi

    read -p "Вы ТОЧНО уверены, что хотите удалить сервер (ID: $id)? (yes/no): " CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then msg "Удаление отменено."; return 1; fi

    # Используем uninstall_bds для основной работы (остановка, удаление сервиса, папки, порт)
    # Передаем данные удаляемого сервера, а не глобальные переменные
    remove_server_jobs "$id"
    if ! uninstall_bds "$dir" "$service" "$port"; then
        error "Произошла ошибка во время процесса удаления. Проверьте вывод выше."
        # Не продолжаем удаление из конфига, если основное удаление не удалось
        return 1
    fi

    # Удаляем запись из конфигурационного файла
    msg "Удаление записи из $SERVERS_CONFIG_FILE..."
    # Используем временный файл для безопасного удаления строки
    local temp_conf=$(mktemp)
    grep -v "^${id}:" "$SERVERS_CONFIG_FILE" > "$temp_conf"
    if sudo mv "$temp_conf" "$SERVERS_CONFIG_FILE"; then
         chmod 644 "$SERVERS_CONFIG_FILE"
         msg "Запись для ID '$id' удалена из конфигурации."
    else
         error "Не удалось обновить файл конфигурации '$SERVERS_CONFIG_FILE'. Исправьте вручную!"
         # Не возвращаем ошибку здесь, т.к. основное удаление прошло
    fi

    # Сбрасываем активный сервер, т.к. он удален
    msg "Сброс активного сервера..."
    ACTIVE_SERVER_ID=""; DEFAULT_INSTALL_DIR=""; SERVICE_NAME=""; SERVER_PORT=""; SERVICE_FILE=""

    # Пытаемся выбрать новый активный сервер (первый из оставшихся)
    local remaining_servers=$(grep -v '^#' "$SERVERS_CONFIG_FILE" | wc -l)
    if [ "$remaining_servers" -gt 0 ]; then
        local new_active_id=$(grep -v '^#' "$SERVERS_CONFIG_FILE" | head -n 1 | cut -d':' -f1)
        msg "Попытка активировать следующий сервер (ID: $new_active_id)..."
        load_server_config "$new_active_id" || msg "Не удалось загрузить новый активный сервер."
    else
        warning "В конфигурации не осталось серверов."
    fi

    msg "Сервер (ID: $id) удален."
    return 0
}

# Изменение имени сервера (server-name в server.properties)
rename_server_display_name() {
    msg "--- Изменение имени сервера (отображается в игре) ---"
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    
    local props_file="$DEFAULT_INSTALL_DIR/server.properties"
    if [ ! -f "$props_file" ]; then
        error "Файл server.properties не найден."
        return 1
    fi
    
    local current_name=$(get_property "server-name" "$props_file" "Dedicated Server")
    msg "Текущее имя сервера: '$current_name'"
    
    read -p "Введите новое имя сервера [$current_name]: " new_name
    new_name=${new_name:-$current_name}
    
    if [ "$new_name" == "$current_name" ]; then
        msg "Имя не изменилось."
        return 0
    fi
    
    set_property "server-name" "$new_name" "$props_file"
    msg "✅ Имя сервера изменено: '$current_name' → '$new_name'"
    
    # Проверяем, запущен ли сервер
    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        msg "⚠️ Для применения изменений требуется перезапуск сервера."
        read -p "Перезапустить сервер сейчас? (yes/no): " RESTART_NOW
        if [[ "$RESTART_NOW" == "yes" ]]; then
            restart_server
        fi
    fi
    
    return 0
}

rename_server_id() {
    local old_id="$ACTIVE_SERVER_ID" old_dir="$DEFAULT_INSTALL_DIR" old_service="$SERVICE_NAME" port="$SERVER_PORT"
    local new_id="" new_dir new_service was_running=false conf cron t_int="" t_store=""
    msg "--- Изменение ID сервера ---"
    if [ -z "$old_id" ]; then error "Активный сервер не выбран."; return 1; fi
    msg "Текущий ID: $old_id"
    read -r -p "Новый ID (латиница, цифры, _, -; Enter = отмена): " new_id
    if [ -z "$new_id" ]; then msg "Отменено."; return 0; fi
    valid_new_id "$new_id" || return 1
    new_dir="$SERVERS_BASE_DIR/$new_id"; new_service="bds_${new_id}.service"
    if [ -e "$new_dir" ]; then error "Папка '$new_dir' уже существует."; return 1; fi
    ask_yn "Переименовать '$old_id' в '$new_id'? Сервер на это время остановится" N || { msg "Отменено."; return 1; }

    if systemctl is-active --quiet "$old_service"; then
        was_running=true
        stop_server || { error "Не удалось остановить сервер. Отмена."; return 1; }
    fi
    if ! mv "$old_dir" "$new_dir"; then error "Не удалось переименовать папку. Отмена."; $was_running && start_server; return 1; fi
    if ! create_systemd_service "$new_dir" "$new_service"; then
        mv "$new_dir" "$old_dir"; error "Не удалось создать службу. Папка возвращена на место."; $was_running && start_server; return 1
    fi
    systemctl disable "$old_service" >/dev/null 2>&1
    rm -f "${UNIT_DIR:?}/${old_service:?}"
    systemctl daemon-reload

    conf=$(awk -F: -v OFS=: -v o="$old_id" -v n="$new_id" -v d="$new_dir" -v s="$new_service" '$1==o {$1=n; $2=n; $4=d; $5=s} {print}' "$SERVERS_CONFIG_FILE")
    printf '%s\n' "$conf" > "$SERVERS_CONFIG_FILE"
    tune_set "SERVER_$new_id" "$(tune_get "SERVER_$old_id")"

    # Таймер «после выхода последнего игрока»: сохраняем интервал и хранилище
    if [ -f "$UNIT_DIR/minecraft-backup-timer@${old_id}.timer" ]; then
        t_int=$(sed -nE 's/^OnCalendar=\*:0\/([0-9]+).*/\1/p' "$UNIT_DIR/minecraft-backup-timer@${old_id}.timer")
        t_store=$(grep -oE -- '--check-empty-backup [^ ]+ (local|gdrive|both)' "$UNIT_DIR/minecraft-backup-timer@${old_id}.service" | awk '{print $3}')
    fi
    # Задания cron: только строки с точной меткой этого сервера
    cron=$(crontab -l 2>/dev/null | awk -v o="$old_id" -v n="$new_id" '
        { hit=0
          if (match($0, /# minecraft_(autoupdate|autobackup|emptybackup)_[A-Za-z0-9_-]+$/)) {
              m=substr($0, RSTART); sub(/^# minecraft_[a-z]+_/, "", m); hit=(m==o)
          }
          if (hit) { gsub("_" o "\\.log", "_" n ".log"); sub(" " o " ", " " n " "); sub("_" o "$", "_" n) }
          print }')
    [ -n "$cron" ] && printf '%s\n' "$cron" | crontab -
    remove_server_jobs "$old_id"
    if [ -n "$t_int" ] && install_backup_timer "$new_id" "$t_int" "${t_store:-local}"; then
        systemctl enable --now "minecraft-backup-timer@${new_id}.timer" >/dev/null 2>&1
    fi

    load_server_config "$new_id" || return 1
    msg "✅ Переименовано: $old_id → $new_id. Старые резервные копии остались под прежним ID, их можно восстановить как обычно."
    if $was_running; then start_server; fi
}

# Проверка ID нового сервера
valid_new_id() {
    if ! [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]; then error "В ID можно использовать только латиницу, цифры, _ и -."; return 1; fi
    # «all» занято меткой общего автобэкапа
    if [ "$1" = "all" ]; then error "ID «all» зарезервирован."; return 1; fi
    if server_ids | grep -qxF -- "$1"; then error "Сервер с ID '$1' уже существует."; return 1; fi
}

# Выбор активного сервера
select_active_server() {
    msg "--- Выбор активного сервера ---"
    # Проверка наличия конфиг файла
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then error "Файл конфигурации '$SERVERS_CONFIG_FILE' не найден."; return 1; fi
    local server_count=$(grep -v '^#' "$SERVERS_CONFIG_FILE" | wc -l)
    if [ "$server_count" -eq 0 ]; then error "Нет зарегистрированных серверов в '$SERVERS_CONFIG_FILE'."; return 1; fi

    local servers=(); local server_names=(); local i=1
    msg "Список доступных серверов:"
    # Читаем файл построчно
    while IFS=: read -r id name port dir service; do
        # Пропускаем комментарии и пустые строки
         [[ -z "$id" || "$id" =~ ^# ]] && continue
        servers+=("$id"); server_names+=("$name")
        local status="остановлен"; if sudo systemctl is-active --quiet "$service"; then status="АКТИВЕН ✅"; fi
        local active_mark=" "; if [ "$id" == "$ACTIVE_SERVER_ID" ]; then active_mark="*"; fi
        printf "%1s %2d. %-25s (Порт: %-5s Статус: %s)\n" "$active_mark" $i "$id" "$port" "$status"
        ((i++))
    done < "$SERVERS_CONFIG_FILE"

    local choice;
    # Проверяем, есть ли вообще что выбирать
    if [ ${#servers[@]} -eq 0 ]; then msg "Нет серверов для выбора."; return 1; fi

    read -p "Выберите номер сервера для активации (1-${#servers[@]}) или 0 для отмены: " choice
    if [[ "$choice" == "0" ]]; then msg "Выбор отменен."; return 0; fi
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt ${#servers[@]} ]; then error "Некорректный выбор."; return 1; fi

    local selected_id="${servers[$choice-1]}"
    if [ "$selected_id" == "$ACTIVE_SERVER_ID" ]; then msg "Сервер '$selected_id' уже является активным."; return 0; fi

    # Загружаем конфигурацию выбранного сервера
    if ! load_server_config "$selected_id"; then
        error "Не удалось загрузить конфигурацию для ID $selected_id"
        return 1
    fi
    # load_server_config уже выводит сообщение об активации
    return 0
}

manage_all_servers() {
    local choice id keep="$ACTIVE_SERVER_ID" ids=() ok=0 failed=0 status
    mapfile -t ids < <(server_ids)
    if [ ${#ids[@]} -eq 0 ]; then error "Серверов пока нет."; return 1; fi
    echo ""; echo "--- Все серверы ---"
    for id in "${ids[@]}"; do
        load_server_config "$id" >/dev/null || continue
        if systemctl is-active --quiet "$SERVICE_NAME"; then status="АКТИВЕН ✅"; else status="остановлен"; fi
        printf ' %-20s порт %-6s %s\n' "$id" "$SERVER_PORT" "$status"
    done
    echo "1. Запустить все"; echo "2. Остановить все"; echo "3. Перезапустить все"; echo "4. Бэкап всех"; echo "0. Назад"
    read -r -p "Выберите (0-4): " choice
    case $choice in
        1|2|3)
            for id in "${ids[@]}"; do
                load_server_config "$id" >/dev/null || { failed=$((failed + 1)); continue; }
                if case $choice in 1) start_server ;; 2) stop_server ;; 3) restart_server ;; esac; then ok=$((ok + 1)); else failed=$((failed + 1)); fi
            done
            msg "Готово. Успешно: $ok, ошибки: $failed." ;;
        4) select_backup_storage && backup_all_servers "$STORAGE_CHOICE" ;;
    esac
    if [ -n "$keep" ]; then load_server_config "$keep" >/dev/null; fi
    return 0
}

# Подменю управления активным сервером
active_server_menu() {
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    while true; do
        local display_name=$(get_property "server-name" "$DEFAULT_INSTALL_DIR/server.properties" "$ACTIVE_SERVER_ID")
        echo ""; echo "--- Управление Активным Сервером (ID: $ACTIVE_SERVER_ID, Имя: $display_name) ---"
        echo "1. Состояние / Запуск / Остановка"
        echo "2. Настройки сервера и игровые правила"
        echo "3. Управление игроками (белый список, операторы)"
        echo "4. Резервные копии"
        echo "5. Обновление сервера"
        echo "6. Изменить ID сервера"
        echo "7. Изменить имя сервера (в игре)"
        echo "8. Оптимизация под этот сервер (ARM / Micro)"
        echo "0. Назад"
        
        local choice; read -p "Опция: " choice
        case $choice in
            1) 
                 # Подменю статуса/запуска (бывшее 4)
                 while true; do
                     local current_status="остановлен"
                     if sudo systemctl is-active --quiet "$SERVICE_NAME"; then current_status="АКТИВЕН ✅"; fi
                     echo ""; echo "--- Состояние Сервера ($current_status) ---"
                     echo "1. Запустить"; echo "2. Остановить"; echo "3. Перезапустить"; echo "4. Логи"; echo "0. Назад"
                     local mgmt_choice; read -p "Опция: " mgmt_choice
                 case $mgmt_choice in
                     1) start_server ;; 2) stop_server ;; 3) restart_server ;; 4) check_status ;; 0) break ;; *) msg "Неверно.";;
                 esac
                 if [[ "$mgmt_choice" != "0" ]]; then read -p "Нажмите Enter для продолжения..." DUMMY; fi
                 done
                 ;;
            2) configure_menu ;;
            3) players_menu ;;
            4) full_backup_menu ;;
            5) 
                while true; do
                     echo ""; echo "--- Обновление Сервера ---"
                     echo "1. Автоматическое обновление (Онлайн)"
                     echo "2. Настроить автообновление по расписанию"
                     echo "3. Ручное обновление (.zip)"
                     echo "0. Назад"
                     local u_choice; read -p "Опция: " u_choice
                     case $u_choice in
                         1) auto_update_server; read -p "Нажмите Enter..." DUMMY ;;
                         2) setup_auto_update ;; 
                         3) manual_update_server; read -p "Нажмите Enter..." DUMMY ;; 
                         0) break ;; 
                         *) msg "Неверно."; read -p "Нажмите Enter..." DUMMY ;;
                     esac
                     # Пауза теперь внутри case для нужных опций
                     # if [[ "$u_choice" != "0" ]]; then read -p "Нажмите Enter..." DUMMY; fi
                done
                ;;
            6) rename_server_id ;;
            7) rename_server_display_name ;;
            8) optimize_server; read -p "Нажмите Enter..." DUMMY ;;
            0) return 0 ;;
            *) msg "Неверно." ;;
        esac
    done
}

# Подменю системных инструментов
system_tools_menu() {
    while true; do
        echo ""; echo "--- Системные Инструменты ---"
        echo "1. Миграция: Создать архив всех серверов"
        echo "2. Миграция: Восстановить из архива"
        echo "3. Диагностика (порты, настройки, запуск)"
        echo "4. ОПАСНАЯ ЗОНА: Удалить ВСЕ серверы"
        echo "0. Назад"
        
        local choice; read -p "Опция: " choice
        case $choice in
            1) create_migration_archive ;;
            2) restore_from_migration_archive ;;
            3) troubleshoot_server ;;
            4) wipe_all_servers ;;
            0) return 0 ;;
            *) msg "Неверно." ;;
        esac
        # Убираем паузу для пункта 0
        if [[ "$choice" != "0" ]]; then read -p "Нажмите Enter..." DUMMY; fi
    done
}

# Подменю выбора сервера (Главный пункт 1)
server_selection_menu() {
    while true; do
        echo ""; echo "--- Управление Списком Серверов ---"
        echo "1. Создать НОВЫЙ сервер"
        echo "2. Выбрать активный сервер (из списка)"
        echo "3. Удалить сервер"
        echo "4. Операции со всеми серверами (запуск, остановка, бэкап)"
        echo "0. Назад"
        
        local choice; read -p "Опция: " choice
        case $choice in
            1) create_new_server ;;
            2) select_active_server ;;
            3) 
                if [ -z "$ACTIVE_SERVER_ID" ]; then
                    warning "Сначала выберите сервер (пункт 2), который хотите удалить."
                else
                    delete_server
                fi
                ;;
            4) manage_all_servers ;;
            0) return 0 ;;
            *) msg "Неверно." ;;
        esac
        # Убираем паузу для пункта 0
        if [[ "$choice" != "0" ]]; then read -p "Нажмите Enter..." DUMMY; fi
    done
}

# --- Вспомогательные функции ---

# --- Функции Миграции ---

# Создание архива для миграции всех серверов
create_migration_archive() {
    msg "--- Создание Архива Миграции ---"
    check_root # Нужны права для чтения всего

    # Проверяем, что конфиг существует и не пуст
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then error "Файл конфигурации '$SERVERS_CONFIG_FILE' не найден."; return 1; fi
    local server_count=$(grep -vE '^#|^$' "$SERVERS_CONFIG_FILE" | wc -l) # Считаем непустые строки без #
    if [ "$server_count" -eq 0 ]; then error "В конфигурации '$SERVERS_CONFIG_FILE' нет зарегистрированных серверов для архивации."; return 1; fi

    local archive_filename="minecraft_migration_$(date +%Y%m%d_%H%M%S).zip"
    local default_archive_path="$BACKUP_DIR/$archive_filename"
    local archive_path

    read -p "Введите путь для сохранения архива миграции [$default_archive_path]: " archive_path
    archive_path=${archive_path:-$default_archive_path}

    mkdir -p "$BACKUP_DIR"
    # Получаем директорию из пути
    local archive_dir=$(dirname "$archive_path")
    # Проверяем существование и права на запись
    if ! sudo test -d "$archive_dir" || ! sudo test -w "$archive_dir"; then
         error "Директория '$archive_dir' не существует или нет прав на запись."
         return 1
    fi

    msg "Будут заархивированы:"
    msg " - Данные серверов из: $SERVERS_BASE_DIR"
    msg " - Конфигурация из:   $SERVERS_CONFIG_DIR"
    msg "В архив: $archive_path"
    msg "Работающие серверы на это время остановятся, чтобы миры скопировались целиком, и потом запустятся снова."
    read -p "Продолжить создание архива? (yes/no): " CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then msg "Создание архива отменено."; return 1; fi

    # Проверяем наличие zip
    if ! command -v zip &> /dev/null; then
        warning "Команда 'zip' не найдена. Попытка установить..."
        if ! sudo apt-get update -y > /dev/null 2>&1 || ! sudo apt-get install -y zip > /dev/null 2>&1; then
            error "Не удалось установить 'zip'. Установите вручную: sudo apt install zip"; return 1
        fi
    fi

    acquire_lock 1800 || { error "Сейчас выполняется другая операция."; return 1; }
    local id keep="$ACTIVE_SERVER_ID" running=() ids=() ok=true
    mapfile -t ids < <(server_ids)
    for id in "${ids[@]}"; do
        load_server_config "$id" >/dev/null || continue
        systemctl is-active --quiet "$SERVICE_NAME" || continue
        if stop_server; then running+=("$id"); else ok=false; break; fi
    done

    msg "Создание архива... Это может занять некоторое время."
    # Архивируем базовые директории целиком
    # Важно: переходим в корень (/), чтобы сохранить пути от корня в архиве
    # Используем sudo для zip, так как читаем системные папки
    if $ok; then
        (cd / && zip -qr "$archive_path" "${SERVERS_BASE_DIR#/}" "${SERVERS_CONFIG_DIR#/}" -x "*/.before_restore_*") || ok=false
    fi
    for id in "${running[@]}"; do load_server_config "$id" >/dev/null && start_server >/dev/null; done
    if [ -n "$keep" ]; then load_server_config "$keep" >/dev/null; fi
    release_lock
    if $ok; then
        local archive_size=$(sudo du -sh "$archive_path" | cut -f1)
        msg "✅ Архив миграции успешно создан: $archive_path ($archive_size)"
        msg "Теперь скопируйте этот файл на новый сервер (например, с помощью scp или FileZilla)."
        msg "Затем запустите этот скрипт на новом сервере и выберите опцию 'Восстановить из Архива Миграции'."
    else
        error "Не удалось создать архив миграции. Проверьте права доступа и свободное место."
        return 1 # Возвращаем ошибку
    fi
    return 0 # Возвращаем успех
}

# Восстановление серверов из архива миграции
restore_from_migration_archive() {
    msg "--- Восстановление из Архива Миграции ---"
    check_root # Нужны права для всего

    local archive_path
    read -p "Введите ПОЛНЫЙ путь к архиву миграции (e.g., /tmp/minecraft_migration_archive.zip): " archive_path

    if [ -z "$archive_path" ] || [ ! -f "$archive_path" ]; then
        error "Файл архива '$archive_path' не найден или путь не указан."
        return 1
    fi

    warning "ВНИМАНИЕ! Восстановление перезапишет существующие файлы серверов"
    warning "в директориях '$SERVERS_BASE_DIR' и '$SERVERS_CONFIG_DIR', если они существуют!"
    read -p "Вы уверены, что хотите продолжить восстановление? (yes/no): " CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then msg "Восстановление отменено."; return 1; fi

    # Шаг 1: Установка базовых зависимостей и пользователя
    msg "Установка необходимых пакетов..."
    install_dependencies # Эта функция уже содержит exit при ошибке
    msg "Создание пользователя '$SERVER_USER' (если не существует)..."
    create_server_user # Эта функция уже содержит exit при ошибке

    # Шаг 2: Создание базовых директорий (на случай, если их нет)
    msg "Создание базовых директорий..."
    sudo mkdir -p "$SERVERS_BASE_DIR"
    sudo mkdir -p "$SERVERS_CONFIG_DIR"
    # Устанавливаем владельца базовых папок (на случай, если создали только что)
    sudo chown "$SERVER_USER":"$SERVER_USER" "$SERVERS_BASE_DIR"
    # Конфиги обычно читает root, так что оставляем владельца root

    # Шаг 3: Распаковка архива
    # Проверяем наличие unzip
    if ! command -v unzip &> /dev/null; then
        warning "Команда 'unzip' не найдена. Попытка установить..."
        if ! sudo apt-get update -y > /dev/null 2>&1 || ! sudo apt-get install -y unzip > /dev/null 2>&1; then
            error "Не удалось установить 'unzip'. Установите вручную: sudo apt install unzip"; return 1
        fi
    fi

    # Поверх работающего сервера распаковывать нельзя: мир повредится
    local run_id run_ids=()
    mapfile -t run_ids < <(server_ids)
    for run_id in "${run_ids[@]}"; do
        load_server_config "$run_id" >/dev/null || continue
        systemctl is-active --quiet "$SERVICE_NAME" || continue
        stop_server || { error "Не удалось остановить сервер '$run_id'. Восстановление отменено."; return 1; }
    done

    msg "Распаковка архива '$archive_path' в корень системы (/)..."
    # Распаковываем в корень, флаг -o перезаписывает файлы без запроса
    if sudo unzip -oq "$archive_path" -d /; then
        msg "Архив успешно распакован."
    else
        error "Не удалось распаковать архив. Проверьте целостность файла или права."; return 1
    fi

    # Шаг 4: Проверка наличия файла конфигурации
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then
        error "Файл конфигурации '$SERVERS_CONFIG_FILE' не найден после распаковки. Архив поврежден или некорректен."; return 1
    fi
    msg "Конфигурационный файл '$SERVERS_CONFIG_FILE' найден."

    # Шаг 5: Настройка каждого сервера из конфига
    msg "Настройка восстановленных серверов..."
    local restored_count=0
    local error_count=0
    local first_restored_id="" # Запомним ID первого сервера

    # Читаем восстановленный конфиг
    while IFS=: read -r id name port dir service; do
        # Пропускаем пустые строки или комментарии
        [[ -z "$id" || "$id" =~ ^# ]] && continue

        msg "--- Настройка сервера '$name' (ID: $id) ---"

        # Проверяем существование директории сервера
        if [ ! -d "$dir" ]; then
            warning "Директория '$dir' для сервера '$name' не найдена после распаковки. Пропуск."
            ((error_count++))
            continue
        fi

        # Проверяем наличие исполняемого файла
        if [ ! -f "$dir/bedrock_server" ]; then
             warning "Исполняемый файл '$dir/bedrock_server' не найден. Сервер не сможет запуститься! Убедитесь, что архив содержал его."
             # Не прерываем, но предупреждаем
        fi

        # Установка владельца
        msg "Установка владельца для '$dir'..."
        if ! sudo chown -R "$SERVER_USER":"$SERVER_USER" "$dir"; then
            warning "Не удалось установить владельца для '$dir'. Пропуск настройки сервиса."
            ((error_count++))
            continue
        fi

        # Установка прав на исполнение
        if [ -f "$dir/bedrock_server" ]; then
            msg "Установка прав на исполнение для '$dir/bedrock_server'..."
            if ! sudo chmod +x "$dir/bedrock_server"; then
                warning "Не удалось установить права на исполнение."
                # Не критично для создания сервиса, но сервер не запустится
            fi
        fi

        # Создание systemd сервиса
        msg "Создание/Обновление сервиса '$service'..."
        # Вызываем функцию, она сама сделает daemon-reload и enable
        if create_systemd_service "$dir" "$service"; then
             msg "Сервис '$service' успешно настроен."
        else
             warning "Не удалось создать сервис '$service'."
             ((error_count++))
             continue # Не можем открыть порт без сервиса
        fi

        # Открытие порта
        msg "Открытие порта $port..."
        open_firewall_port "$port" # Эта функция уже обрабатывает ошибки внутри

        msg "Сервер '$name' (ID: $id) успешно настроен."
        ((restored_count++))
        # Запоминаем ID первого успешно настроенного сервера
        if [ -z "$first_restored_id" ]; then
            first_restored_id="$id"
        fi

    done < "$SERVERS_CONFIG_FILE" # Читаем из восстановленного файла

    # Шаг 6: Завершение
    if [ "$restored_count" -gt 0 ]; then
        msg "✅ Восстановление завершено! Настроено серверов: $restored_count."
        if [ "$error_count" -gt 0 ]; then
            warning "Во время настройки возникло ошибок: $error_count. Проверьте вывод выше."
        fi
        if [ -n "$first_restored_id" ]; then
            msg "Загрузка конфигурации первого восстановленного сервера ($first_restored_id) как активного..."
            if load_server_config "$first_restored_id"; then
                  msg "Попытка запуска активного сервера '$first_restored_id'..."
                if start_server; then # start_server использует глобальные переменные активного сервера
                    msg "Сервер '$first_restored_id' успешно запущен."
                else
                    warning "Не удалось автоматически запустить сервер '$first_restored_id'."
                    warning "Попробуйте запустить его вручную в меню «Управление активным сервером», пункт 1."
                fi
            else
                 warning "Не удалось автоматически активировать сервер '$first_restored_id'."
            fi
        fi
        msg "Вы можете управлять восстановленными серверами через главное меню."
    else
        if [ "$error_count" -gt 0 ]; then
             error "Не удалось настроить ни одного сервера из конфигурационного файла из-за ошибок."
        else
             error "Конфигурационный файл '$SERVERS_CONFIG_FILE' пуст или не содержит корректных записей."
        fi
        return 1
    fi

    return 0
}

# Функция для ПОЛНОГО удаления ВСЕХ серверов и данных
wipe_all_servers() {
    msg "--- ПОЛНОЕ УДАЛЕНИЕ ВСЕХ СЕРВЕРОВ И ДАННЫХ ---"
    check_root # Требует root

    # Проверяем, существует ли вообще конфигурация
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then
        warning "Файл конфигурации '$SERVERS_CONFIG_FILE' не найден."
        warning "Возможно, нет серверов, управляемых этим скриптом."
        # Спросим, нужно ли удалять базовые папки и пользователя, если они есть
    fi

    warning "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    warning "ВНИМАНИЕ! Это действие ПОЛНОСТЬЮ УДАЛИТ:"
    warning " - ВСЕ серверы из директории '$SERVERS_BASE_DIR'"
    warning " - ВСЮ конфигурацию мультисервера из '$SERVERS_CONFIG_DIR'"
    warning " - ВСЕ systemd сервисы, связанные с этими серверами"
    warning "Это действие НЕОБРАТИМО и приведет к ПОТЕРЕ ВСЕХ МИРОВ И НАСТРОЕК!"
    warning "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"

    read -p "Вы ПОНИМАЕТЕ риски и хотите продолжить? (Введите 'YES' заглавными буквами): " CONFIRM1
    if [[ "$CONFIRM1" != "YES" ]]; then
        msg "Полное удаление отменено."
        return 1
    fi

    # Второе подтверждение
    read -p "ПОСЛЕДНЕЕ ПРЕДУПРЕЖДЕНИЕ! Вы точно уверены? (Введите 'DELETE ALL' заглавными буквами): " CONFIRM2
    if [[ "$CONFIRM2" != "DELETE ALL" ]]; then
        msg "Полное удаление отменено."
        return 1
    fi

    msg "Начинается необратимое удаление..."

    # 1. Остановить, отключить, удалить все сервисы и закрыть порты из конфига
    if [ -f "$SERVERS_CONFIG_FILE" ]; then
        msg "Обработка серверов из '$SERVERS_CONFIG_FILE'..."
        local job_ids=() job_id
        mapfile -t job_ids < <(server_ids)
        for job_id in "${job_ids[@]}"; do remove_server_jobs "$job_id"; done
        cron_remove "minecraft_autobackup_all"
        local processed_ports=() # Массив для отслеживания уже обработанных портов
        while IFS=: read -r id name port dir service; do
            # Пропускаем комментарии и пустые строки
            [[ -z "$id" || "$id" =~ ^# ]] && continue

            msg "--- Удаление сервиса и порта для '$name' (ID: $id) ---"
            local service_file="$UNIT_DIR/$service"

            # Останавливаем сервис
            msg "Остановка сервиса '$service'..."
            sudo systemctl stop "$service" &>/dev/null # Игнорируем ошибки, если не запущен

            # Отключаем автозапуск
            msg "Отключение автозапуска '$service'..."
            sudo systemctl disable "$service" &>/dev/null # Игнорируем ошибки

            # Удаляем файл сервиса
            if [ -f "$service_file" ]; then
                msg "Удаление файла '$service_file'..."
                if ! sudo rm -f "$service_file"; then
                    warning "Не удалось удалить файл сервиса '$service_file'."
                fi
            else
                 msg "Файл сервиса '$service_file' не найден."
            fi

            # Закрываем порт (если еще не закрывали для этого номера)
            local port_processed=false
            for processed_port in "${processed_ports[@]}"; do
                if [[ "$processed_port" == "$port" ]]; then
                    port_processed=true
                    break
                fi
            done
            if ! $port_processed && [ -n "$port" ]; then
                 close_firewall_port "$port" # Эта функция выводит свои сообщения
                 processed_ports+=("$port") # Добавляем порт в список обработанных
            fi

        done < "$SERVERS_CONFIG_FILE"

        # Перезагружаем systemd после удаления всех файлов
        msg "Перезагрузка конфигурации systemd..."
        sudo systemctl daemon-reload || warning "Не удалось перезагрузить systemd."
    else
         msg "Конфигурационный файл не найден, пропускаем удаление сервисов и портов."
    fi

    # 2. Удаляем базовую директорию серверов
    if [ -d "$SERVERS_BASE_DIR" ]; then
        msg "Удаление директории данных серверов '$SERVERS_BASE_DIR'..."
        if ! rm -rf "${SERVERS_BASE_DIR:?}"; then
            error "Не удалось удалить '$SERVERS_BASE_DIR'."
            # Не прерываем, пытаемся удалить остальное
        else
            msg "Директория '$SERVERS_BASE_DIR' удалена."
        fi
    else
        msg "Директория '$SERVERS_BASE_DIR' не найдена."
    fi

    # 3. Удаляем директорию конфигурации
    if [ -d "$SERVERS_CONFIG_DIR" ]; then
        msg "Удаление директории конфигурации '$SERVERS_CONFIG_DIR'..."
        if ! rm -rf "${SERVERS_CONFIG_DIR:?}"; then
            error "Не удалось удалить '$SERVERS_CONFIG_DIR'."
        else
             msg "Директория '$SERVERS_CONFIG_DIR' удалена."
        fi
    else
        msg "Директория '$SERVERS_CONFIG_DIR' не найдена."
    fi

    # 4. Сброс активных переменных
    ACTIVE_SERVER_ID=""; DEFAULT_INSTALL_DIR=""; SERVICE_NAME=""; SERVER_PORT=""; SERVICE_FILE=""
    msg "Переменные активного сервера сброшены."
    [ -d "$PANEL_CONF" ] && panel_remove
    rm -f "${SELF_LOCAL:?}" "${STOP_HELPER:?}" "${WORLD_TOOL:?}" "${UNIT_DIR:?}/minecraft-move@.service"; rmdir "$(dirname "$SELF_LOCAL")" 2>/dev/null
    rm -rf "${STATE_DIR:?}" "${BOX64_CACHE_DIR:?}"
    rm -f "${SYSCTL_FILE:?}"

    # 5. Опциональное удаление пользователя minecraft
    if id "$SERVER_USER" &>/dev/null; then
        read -p "Удалить системного пользователя '$SERVER_USER'? (yes/no): " DEL_USER_CONFIRM
        if [[ "$DEL_USER_CONFIRM" == "yes" ]]; then
            msg "Удаление пользователя '$SERVER_USER'..."
            # Пытаемся убить процессы пользователя на всякий случай
            sudo pkill -u "$SERVER_USER"
            sleep 1
            if sudo userdel -r "$SERVER_USER"; then # -r удаляет и домашнюю директорию, если есть
                msg "Пользователь '$SERVER_USER' удален."
            else
                warning "Не удалось удалить пользователя '$SERVER_USER'."
            fi
        fi
    fi

    # 6. Опциональное удаление директории бэкапов
    if [ -d "$BACKUP_DIR" ]; then
         read -p "Удалить директорию резервных копий '$BACKUP_DIR'? (yes/no): " DEL_BACKUP_CONFIRM
         if [[ "$DEL_BACKUP_CONFIRM" == "yes" ]]; then
              msg "Удаление директории бэкапов '$BACKUP_DIR'..."
              if ! rm -rf "${BACKUP_DIR:?}"; then
                   warning "Не удалось удалить '$BACKUP_DIR'."
              else
                   msg "Директория бэкапов удалена."
              fi
         fi
    fi

    msg "✅ Процесс полного удаления завершен."
    msg "Все серверы, управляемые этим скриптом, их данные и конфигурация были удалены."
    return 0
}

oracle_port_hint() {
    msg "Для Oracle Cloud порт нужно открыть ещё и в консоли: Networking → Virtual cloud networks → ваша сеть → Security → Security List → Add Ingress Rules. Нужны ДВА правила, в обоих Source CIDR 0.0.0.0/0 и Destination Port Range $SERVER_PORT: одно с IP Protocol TCP, второе с UDP."
}

troubleshoot_server() {
    local props="$DEFAULT_INSTALL_DIR/server.properties" ip pid p4 p6 dir out rc proto fix=false run="./bedrock_server"
    if [ -z "$ACTIVE_SERVER_ID" ]; then error "Активный сервер не выбран."; return 1; fi
    msg "--- Диагностика сервера '$ACTIVE_SERVER_ID' ---"
    msg "Железо: $(hw_text)"

    msg "1. Порт $SERVER_PORT (нужны TCP и UDP)"
    if ! ufw status 2>/dev/null | grep -q "Status: active"; then
        warning "UFW не включён: он порты не закрывает."
    elif [ "$(ufw status | grep ALLOW | grep -oE "^$SERVER_PORT/(tcp|udp)" | sort -u | wc -l)" = 2 ]; then
        msg "✅ В UFW открыты $SERVER_PORT/tcp и $SERVER_PORT/udp."
    else
        warning "В UFW открыт не весь порт $SERVER_PORT."; fix=true
    fi
    if [ -n "$(ipt_reject_line)" ]; then
        for proto in tcp udp; do
            iptables -C INPUT -p "$proto" --dport "$SERVER_PORT" -j ACCEPT 2>/dev/null || { warning "Порт $SERVER_PORT/$proto закрыт в iptables (встроенный фаервол образа Oracle)."; fix=true; }
        done
    fi
    if $fix && ask_yn "Открыть?" Y; then open_firewall_port "$SERVER_PORT"; fi
    oracle_port_hint

    msg "2. Настройки server.properties"
    if [ -f "$props" ]; then
        ip=$(get_property "server-ip" "$props" "")
        if [ -n "$ip" ]; then
            warning "Задан server-ip=$ip. Если это не адрес этого сервера, игра не запустится."
            ask_yn "Очистить server-ip?" N && set_property "server-ip" "" "$props"
        fi
        p4=$(get_property "server-port" "$props" "19132"); p6=$(sed -n 's/^server-portv6=//p' "$props" | head -n 1)
        if [ "$p4" = "$p6" ]; then
            warning "Порты IPv4 и IPv6 совпадают ($p4): будет ошибка «Port in use»."
            ask_yn "Поставить для IPv6 порт $((p4 + 1))?" Y && set_property "server-portv6" "$((p4 + 1))" "$props"
        fi
        set_public_ip
        [ "$p4" = "$SERVER_PORT" ] || warning "Порт в server.properties ($p4) отличается от порта в списке серверов ($SERVER_PORT)."
    else
        error "Файл server.properties не найден."
    fi
    if [ "$HW_CLASS" = "arm" ]; then
        run="box64 ./bedrock_server"
        if command -v box64 >/dev/null; then msg "✅ Box64: $(box64 --version 2>/dev/null | head -n 1)"; else error "Box64 не установлен: на ARM игра без него не запустится."; return 1; fi
    fi

    msg "3. Служба"
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        msg "✅ Служба работает. Игроков: $(get_player_count)"
        pid=$(ss -tulnp | grep ":$SERVER_PORT " | head -n 1)
        if [ -n "$pid" ]; then msg "✅ Порт $SERVER_PORT слушается."; else warning "Порт $SERVER_PORT никто не слушает: сервер ещё запускается или в журнале есть ошибка."; fi
        msg "Пробный запуск не нужен: сервер работает, я его не трогаю."
        return 0
    fi
    warning "Служба остановлена."
    systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null | tail -n 12

    msg "4. Пробный запуск копии (ваши миры не используются)..."
    dir=$(mktemp -d /var/tmp/bds_diag.XXXXXX) || return 1
    if ! rsync -a --exclude='/worlds' "$DEFAULT_INSTALL_DIR/" "$dir/"; then rm -rf "${dir:?}"; error "Не хватило места для пробной копии."; return 1; fi
    chown -R "$SERVER_USER":"$SERVER_USER" "$dir"
    out=$(sudo -u "$SERVER_USER" bash -c "cd '$dir' && LD_LIBRARY_PATH=. timeout -k 5 20 $run" 2>&1 < /dev/null); rc=$?
    rm -rf "${dir:?}"
    tail -n 25 <<< "$out"
    if grep -q "Server started" <<< "$out"; then msg "✅ Игра запускается нормально."
    else warning "Игра не дошла до «Server started» (код $rc). Причина обычно в последних строках выше."; fi

    if ask_yn "Запустить сервер сейчас?" Y; then start_server; fi
}

# --- Перенос мира с планшета, телефона или ПК ---
# Файл .mcworld (или папка мира в .zip/.tar) ставится на место мира активного сервера. Вещи владельца игра хранит без его
# учётной записи, поэтому сервер ждёт его первого входа (служба minecraft-move@ID) и отдаёт ему прежнюю запись (world.py bind).
# Пока ждём, белый список пускает только его: иначе не понять, чья новая запись.

# Программа для работы с файлами мира. $1 = refresh: взять свежую версию, если программа уже стоит
world_tool() {
    local tmp
    if [ "$1" = refresh ]; then [ -f "$WORLD_TOOL" ] || return 0; elif [ -f "$WORLD_TOOL" ]; then return 0; fi
    tmp=$(mktemp) || return 1
    if curl -fsSL --compressed --max-time 60 -o "$tmp" "${SCRIPT_URL%/*}/minecraft_world.py" \
        && python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), "world", "exec")' "$tmp" 2>/dev/null; then
        mkdir -p "$(dirname "$WORLD_TOOL")"; install -m 644 "$tmp" "$WORLD_TOOL"
    fi
    rm -f "${tmp:?}"
    [ -f "$WORLD_TOOL" ] || { error "Не удалось скачать программу переноса миров. Проверьте интернет."; return 1; }
}

# Это мир игры, а не копия скрипта?
is_world_file() {
    case "$1" in *.mcworld|*.tar) return 0 ;; *.zip) ;; *) return 1 ;; esac
    local list; list=$(unzip -Z1 "$1" 2>/dev/null) || return 1
    grep -qE '(^|/)level\.dat$' <<< "$list" && ! grep -qE '(^|/)worlds/' <<< "$list"
}

world_path() { echo "$DEFAULT_INSTALL_DIR/worlds/$(get_property level-name "$DEFAULT_INSTALL_DIR/server.properties" "Bedrock level")"; }

# Запустить сервер и дождаться, пока игра ответит в консоли
start_and_check() {
    start_server || return 1
    local i
    for i in {1..12}; do
        systemctl is-active --quiet "$SERVICE_NAME" || return 1
        [ "$(get_player_count)" = unknown ] || return 0
        sleep 3
    done
    return 1
}

# $1 файл мира, $2 ник владельца вещей (можно не указывать)
import_world() {
    if ! is_server_installed; then error "Сервер (ID: $ACTIVE_SERVER_ID) не установлен."; return 1; fi
    [ -z "$2" ] || valid_player "$2" || return 1
    world_tool || return 1
    if ! acquire_lock 1800; then error "Сейчас выполняется другая операция (бэкап, обновление или восстановление)."; return 1; fi
    local rc AUTO_MODE=true
    _import_world "$1" "$2"; rc=$?
    release_lock
    return $rc
}

_import_world() {
    local file="$1" nick="$2" dir="$DEFAULT_INSTALL_DIR" base tmp meta ver have world safety item was_on=false ok=true
    base=$(dirname "${dir:?}"); world=$(world_path)
    msg "Проверяю файл мира (сервер пока работает)..."
    tmp=$(mktemp -d "$base/.import.XXXXXX") || { error "Не удалось создать временную папку."; return 1; }
    if ! meta=$(python3 -I "$WORLD_TOOL" unpack "$file" "$tmp/world"); then rm -rf "${tmp:?}"; return 1; fi
    get() { jq -r ".$1" <<< "$meta"; }
    ver=$(get version)
    msg "Мир «$(get name)», версия игры ${ver:-неизвестна}."
    if [ -n "$nick" ] && [ "$(get local)" != true ]; then warning "В файле нет вещей владельца: перенесётся только мир."; nick=""; fi

    systemctl is-active --quiet "$SERVICE_NAME" && was_on=true
    move_cancel >/dev/null
    if ! run_backup local; then rm -rf "${tmp:?}"; error "Не удалось сохранить нынешний мир. Перенос отменён."; return 1; fi
    if ! stop_server; then rm -rf "${tmp:?}"; error "Не удалось остановить сервер. Перенос отменён."; return 1; fi
    # Мир из более новой игры старый сервер не откроет
    newer() { have=$(cut -d. -f1-3 "$dir/version" 2>/dev/null); [ -n "$ver" ] && [ -n "$have" ] && [ "$ver" != "$have" ] && [ "$(printf '%s\n' "$ver" "$have" | sort -V | tail -n 1)" = "$ver" ]; }
    if newer; then
        msg "Мир новее сервера ($have), обновляю игру..."
        auto_update_server
        if newer; then
            rm -rf "${tmp:?}"; $was_on && start_server
            error "Мир сохранён в версии $ver, а на сервере $have. Обновите сервер и повторите."; return 1
        fi
    fi

    # Прежний мир и настройки не удаляем, а откладываем на неделю
    safety="$base/.before_restore_${ACTIVE_SERVER_ID:?}"
    rm -rf "${safety:?}"; mkdir "$safety"
    for item in server.properties allowlist.json; do [ ! -f "$dir/$item" ] || cp -p "$dir/$item" "$safety/"; done
    if [ -e "$dir/worlds" ]; then mv "$dir/worlds" "$safety/" || ok=false; fi
    if $ok; then
        { mkdir "$dir/worlds" && mv "$tmp/world" "$world"; } || ok=false
        for item in gamemode:gamemode difficulty:difficulty allow-cheats:cheats; do set_property "${item%:*}" "$(get "${item#*:}")" "$dir/server.properties"; done
        chown -R "$SERVER_USER":"$SERVER_USER" "$dir/worlds"
        if $ok && [ -n "$nick" ]; then move_prepare "$nick" || ok=false; fi
        $ok && { start_and_check || ok=false; }
    fi
    rm -rf "${tmp:?}"
    if ! $ok; then
        stop_server; move_cancel >/dev/null
        if [ -e "$safety/worlds" ]; then rm -rf "${dir:?}/worlds"; mv "$safety/worlds" "$dir/"; fi
        for item in server.properties allowlist.json; do [ ! -f "$safety/$item" ] || cp -p "$safety/$item" "$dir/"; done
        $was_on && start_server
        error "Сервер не смог открыть этот мир. Прежний мир возвращён."; return 1
    fi
    if [ -n "$nick" ]; then
        systemctl enable --now "minecraft-move@$ACTIVE_SERVER_ID.service" >/dev/null 2>&1
        msg "✅ Мир перенесён. Теперь '$nick' должен зайти на сервер: его отключит, вещи перенесутся сами, через минуту можно зайти снова."
    else msg "✅ Мир перенесён."; fi
    msg "Прежний мир отложен на неделю: $safety"
}

# Запомнить, кого ждём, и пускать только его. Сервер остановлен
move_prepare() {
    local m="$STATE_DIR/move_${ACTIVE_SERVER_ID:?}" list="$DEFAULT_INSTALL_DIR/allowlist.json"
    rm -rf "${m:?}"; mkdir -p "$m" || return 1
    python3 -I "$WORLD_TOOL" players "$(world_path)" > "$m/players.json" || return 1
    jq -c 'if type=="array" then . else [] end' "$list" > "$m/allowlist.json" 2>/dev/null || echo '[]' > "$m/allowlist.json"
    get_property allow-list "$DEFAULT_INSTALL_DIR/server.properties" false > "$m/mode"
    echo '[]' > "$list"
    panel_allow add "$1" && panel_allow_mode true || return 1
    # Прежние входы в журнале консоли не должны сойти за новый
    [ ! -f "$RUN_DIR/${SERVICE_NAME%.service}.log" ] || : > "$RUN_DIR/${SERVICE_NAME%.service}.log"
    cat > "$UNIT_DIR/minecraft-move@.service" << UNIT
[Unit]
Description=Minecraft Bedrock: перенос вещей игрока (%i)
After=network-online.target

[Service]
ExecStart=/bin/bash $SELF_LOCAL --move %i
Restart=on-failure
RestartSec=20

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    echo wait > "$m/state"; echo "$1" > "$m/nick"
}

# Вернуть прежний белый список и добавить в него владельца мира
move_allowlist() {
    local m="$STATE_DIR/move_${ACTIVE_SERVER_ID:?}"
    [ -f "$m/allowlist.json" ] || return 0
    cat "$m/allowlist.json" > "$DEFAULT_INSTALL_DIR/allowlist.json"
    panel_allow add "$(cat "$m/nick")"; panel_allow_mode "$(cat "$m/mode")"
    rm -f "$m/allowlist.json"
}

# Больше не ждать игрока. Вещи остаются в файле мира, но сами уже не перенесутся
move_cancel() {
    local m="$STATE_DIR/move_${ACTIVE_SERVER_ID:?}"
    [ -d "$m" ] || return 0
    # Из самой службы переноса (state = run) её не останавливаем
    if [ "$(cat "$m/state" 2>/dev/null)" = run ]; then rm -rf "${m:?}"; return 0; fi
    move_allowlist
    rm -rf "${m:?}"
    systemctl disable --now "minecraft-move@$ACTIVE_SERVER_ID.service" >/dev/null 2>&1
    msg "Перенос вещей отменён."
}

# Служба minecraft-move@ID: ждёт входа игрока и переносит вещи
move_wait() {
    local m="$STATE_DIR/move_${ACTIVE_SERVER_ID:?}" nick seen=0 log
    AUTO_MODE=true
    # Сервер перезагрузился посреди переноса
    if [ "$(cat "$m/state" 2>/dev/null)" = run ]; then
        if [ -f "$m/bound" ]; then move_allowlist; start_server; echo done > "$m/state"; else echo wait > "$m/state"; start_server; fi
    fi
    while [ "$(cat "$m/state" 2>/dev/null)" = wait ]; do
        nick=$(cat "$m/nick"); log="$RUN_DIR/${SERVICE_NAME%.service}.log"
        # Обычно ждём, пока игрок появится в мире; если такой строки нет, то две минуты после подключения
        if bds_log_on; then
            if grep -aqiF "Player Spawned: $nick " "$log"; then seen=40
            elif grep -aqiF "Player connected: $nick," "$log"; then seen=$((seen + 1)); fi
        fi
        if [ "$seen" -ge 40 ]; then seen=0; move_items "$nick"; fi
        sleep 3
    done
    systemctl disable "minecraft-move@$ACTIVE_SERVER_ID.service" >/dev/null 2>&1
    return 0
}

move_items() {
    local m="$STATE_DIR/move_${ACTIVE_SERVER_ID:?}" out rc list mode
    sleep 2
    bds_send "kick \"$1\" Переносим твои вещи. Зайди снова через минуту"
    acquire_lock 1800 || return 1
    if [ "$(cat "$m/state" 2>/dev/null)" != wait ]; then release_lock; return 0; fi
    echo run > "$m/state"
    if ! run_backup local || ! stop_server; then echo wait > "$m/state"; release_lock; return 1; fi
    : > "$RUN_DIR/${SERVICE_NAME%.service}.log"
    out=$(python3 -I "$WORLD_TOOL" bind "$(world_path)" "$m/players.json" 2>&1); rc=$?
    if [ $rc -ne 0 ] && [[ "$out" == *"ещё не заходил"* ]]; then
        # Игрок вышел раньше, чем сервер его записал: ждём следующего входа
        start_server; echo wait > "$m/state"; release_lock; return 1
    fi
    [ $rc -ne 0 ] || touch "$m/bound"
    move_allowlist
    if [ $rc -eq 0 ] && ! start_and_check; then
        rc=1; out="❌ Сервер не запустился после переноса, мир возвращён из копии. Вещи не перенесены."
        # В копии белый список ещё временный («только владелец»): оставляем настоящий
        list=$(cat "$DEFAULT_INSTALL_DIR/allowlist.json"); mode=$(get_property allow-list "$DEFAULT_INSTALL_DIR/server.properties" false)
        restore_from_archive "$LAST_BACKUP_FILE"
        echo "$list" > "$DEFAULT_INSTALL_DIR/allowlist.json"; panel_allow add "$1"; panel_allow_mode "$mode"
    elif [ $rc -ne 0 ]; then start_server; fi
    mkdir -p "$m"; echo "$1" > "$m/nick"
    if [ $rc -eq 0 ]; then echo done > "$m/state"; msg "✅ Вещи игрока '$1' перенесены."
    else echo "${out#❌ }" | tail -n 1 > "$m/error"; echo fail > "$m/state"; echo "$out" >&2; fi
    release_lock
}

# --- Веб-панель ---
# Страницу показывает программа panel.py от имени пользователя mcpanel. Сама она ничего не меняет: через sudo
# вызывает этот скрипт с параметром --panel, поэтому панель и меню делают одно и то же.

panel_installed() { [ -f "$UNIT_DIR/$PANEL_SERVICE" ] && [ -f "$PANEL_CONF/config.json" ]; }
panel_get() { jq -r --arg k "$1" '.[$k] // empty' "$PANEL_CONF/config.json" 2>/dev/null; }
panel_state() {
    if ! panel_installed; then echo "не установлена"
    elif systemctl is-active --quiet "$PANEL_SERVICE"; then echo "работает ✅"; else echo "остановлена 🔴"; fi
}
panel_url() {
    local domain scheme=http; domain=$(panel_get domain)
    # Адрес без порта, если его включил ssl.sh (служба web-names)
    if grep -qxs minecraft /etc/web-names/names; then echo "https://minecraft.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; return; fi
    [ -n "$domain" ] && scheme=https
    detect_public_ip
    echo "$scheme://${domain:-${PUBLIC_IP:-$(hostname -I | cut -d' ' -f1)}}:$(panel_get port)"
}

# Записать параметр панели: $1 ключ, $2 значение
panel_set() {
    local f="$PANEL_CONF/config.json" tmp
    tmp=$(mktemp) || return 1
    { cat "$f" 2>/dev/null || echo '{}'; } | jq --arg k "$1" --arg v "$2" '.[$k]=$v' > "$tmp" && install -m 644 "$tmp" "$f"
    rm -f "${tmp:?}"
}

# Скачать программу и страницу панели. Код 0: файлы на месте; PANEL_CHANGED=true: они обновились
panel_files() {
    local tmp base="${SCRIPT_URL%/*}"
    PANEL_CHANGED=false
    tmp=$(mktemp -d) || return 1
    if curl -fsSL --compressed --max-time 60 -o "$tmp/panel.py" "$base/minecraft_panel.py" \
        && curl -fsSL --compressed --max-time 60 -o "$tmp/index.html" "$base/minecraft_panel.html" \
        && python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), "panel", "exec")' "$tmp/panel.py" 2>/dev/null \
        && tail -n 1 "$tmp/index.html" | grep -q '</html>'; then
        if ! cmp -s "$tmp/panel.py" "$PANEL_DIR/panel.py" || ! cmp -s "$tmp/index.html" "$PANEL_DIR/index.html"; then
            install -d -m 755 "$PANEL_DIR"
            install -m 644 "$tmp/panel.py" "$tmp/index.html" "$PANEL_DIR/" && PANEL_CHANGED=true
        fi
    fi
    rm -rf "${tmp:?}"
    [ -f "$PANEL_DIR/panel.py" ] && [ -f "$PANEL_DIR/index.html" ]
}

panel_refresh() {
    panel_installed || return 0
    panel_files && $PANEL_CHANGED && systemctl try-restart "$PANEL_SERVICE"
    return 0
}

# Копия сертификата домена для панели: папка /root ей недоступна. Выполняется при каждом старте службы
panel_cert() {
    local domain src
    domain=$(panel_get domain); src="/root/my_cert/$(panel_get cert_dir)"
    if [ -n "$domain" ] && [ -s "$src/fullchain.pem" ] && [ -s "$src/private.key" ]; then
        install -m 640 -g "$PANEL_USER" "$src/fullchain.pem" "$PANEL_CONF/cert.pem"
        install -m 640 -g "$PANEL_USER" "$src/private.key" "$PANEL_CONF/key.pem"
    elif [ -z "$domain" ]; then rm -f "$PANEL_CONF/cert.pem" "$PANEL_CONF/key.pem"; fi
}

# Порт панели в фаерволе: $1 = open или close, $2 = порт. Нужен только TCP
panel_port() {
    if [ "$1" = open ]; then ufw allow "$2/tcp" comment "Minecraft panel" >/dev/null 2>&1; else ufw delete allow "$2/tcp" >/dev/null 2>&1; fi
    ipt_port "$1" "$2" tcp
}

# Спросить порт. Результат: PICKED
panel_ask_port() {
    local port
    read -r -p "Порт панели [Enter = $1]: " port
    port=${port:-$1}
    if ! validate_number "$port" 1024 65535; then error "Нужно число от 1024 до 65535."; return 1; fi
    if ss -tlnH "sport = :$port" 2>/dev/null | grep -q .; then error "Порт $port уже занят другой программой."; return 1; fi
    if grep -v '^#' "$SERVERS_CONFIG_FILE" 2>/dev/null | grep -q ":$port:"; then error "Порт $port занят сервером Minecraft."; return 1; fi
    PICKED="$port"
}

panel_port_hint() {
    msg "В Oracle Cloud откройте порт и в консоли: Networking → Virtual cloud networks → ваша сеть → Security → Security List → Add Ingress Rules: Source CIDR 0.0.0.0/0, IP Protocol TCP, Destination Port Range $1."
}

# Добавить пользователя или сменить пароль
panel_user_add() {
    local name pass pass2
    read -r -p "Имя для входа (Enter = отмена): " name
    [ -n "$name" ] || { msg "Отменено."; return 1; }
    read -r -s -p "Пароль, не короче 8 знаков (при вводе не виден): " pass; echo
    read -r -s -p "Ещё раз: " pass2; echo
    if [ "$pass" != "$pass2" ]; then error "Пароли не совпали."; return 1; fi
    printf '%s' "$pass" | PANEL_CONF="$PANEL_CONF" python3 -I "$PANEL_DIR/panel.py" --passwd "$name" || return 1
    chown root:"$PANEL_USER" "$PANEL_CONF/users.json"
    msg "✅ Пользователь '$name' сохранён. Права у всех одинаковые: полное управление."
}

panel_user_del() {
    local users=()
    mapfile -t users < <(jq -r 'keys[]' "$PANEL_CONF/users.json" 2>/dev/null)
    if [ ${#users[@]} -lt 2 ]; then msg "Пользователь один: удалить его нельзя, иначе никто не войдёт. Добавьте другого."; return 0; fi
    pick_from_list "Кого удалить:" "${users[@]}" || return 0
    PANEL_CONF="$PANEL_CONF" python3 -I "$PANEL_DIR/panel.py" --deluser "$PICKED" && chown root:"$PANEL_USER" "$PANEL_CONF/users.json" && msg "✅ Пользователь '$PICKED' удалён, вход для него закрыт сразу."
}

panel_install() {
    local port tmp
    command -v python3 >/dev/null && command -v sudo >/dev/null || apt-get install -y python3 sudo >/dev/null || { error "Не удалось установить python3."; return 1; }
    [ -f "$SELF_LOCAL" ] || refresh_self_copy || { error "Не удалось сохранить копию скрипта."; return 1; }
    panel_files || { error "Не удалось скачать файлы панели. Проверьте интернет и попробуйте снова."; return 1; }
    panel_ask_port 8088 || return 1
    port="$PICKED"
    id "$PANEL_USER" >/dev/null 2>&1 || useradd -r -M -d /nonexistent -s /usr/sbin/nologin "$PANEL_USER" || return 1
    install -d -m 750 -g "$PANEL_USER" "$PANEL_CONF"
    [ -s "$PANEL_CONF/secret" ] || (umask 077; head -c 32 /dev/urandom | base64 > "$PANEL_CONF/secret")
    chown root:"$PANEL_USER" "$PANEL_CONF/secret"; chmod 640 "$PANEL_CONF/secret"
    if [ ! -s "$PANEL_CONF/users.json" ]; then
        msg "Придумайте имя и пароль для входа в панель."
        for _ in 1 2 3; do panel_user_add && break; done
        if [ ! -s "$PANEL_CONF/users.json" ]; then rm -rf "${PANEL_CONF:?}"; msg "Установка отменена: пользователь не создан."; return 1; fi
    fi
    panel_set script "$SELF_LOCAL"; panel_set port "$port"
    # Панель может запускать только этот скрипт и только с параметром --panel
    tmp=$(mktemp) || return 1
    printf 'Defaults:%s !syslog, !pam_session, !requiretty\n%s ALL=(root) NOPASSWD: %s --panel *\n' "$PANEL_USER" "$PANEL_USER" "$SELF_LOCAL" > "$tmp"
    if ! visudo -cqf "$tmp" || ! install -m 440 "$tmp" "$PANEL_SUDOERS"; then rm -f "${tmp:?}"; error "Не удалось настроить права панели."; return 1; fi
    rm -f "${tmp:?}"
    # RuntimeMaxSec: перезапуск раз в неделю (продлённый сертификат ставит ssl.sh, это запасной вариант). KillMode: не прерывать бэкап
    cat > "$UNIT_DIR/$PANEL_SERVICE" << UNIT
[Unit]
Description=Minecraft Bedrock web panel
After=network-online.target
Wants=network-online.target

[Service]
User=$PANEL_USER
Group=$PANEL_USER
StateDirectory=minecraft_panel
Environment=PANEL_CONF=$PANEL_CONF MALLOC_ARENA_MAX=1 MALLOC_TRIM_THRESHOLD_=65536
ExecStartPre=+/bin/bash $SELF_LOCAL --panel-cert
ExecStart=/usr/bin/python3 -I $PANEL_DIR/panel.py
Restart=always
RestartSec=5
RuntimeMaxSec=7d
KillMode=process

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload; systemctl enable "$PANEL_SERVICE" >/dev/null 2>&1
    panel_port open "$port"
    panel_restart || return 1
    msg "✅ Веб-панель установлена. Откройте в браузере: $(panel_url)"
    panel_port_hint "$port"
    panel_http_note
}

panel_http_note() {
    [ -n "$(panel_get domain)" ] || warning "Сейчас адрес http://, без шифрования: пароль может увидеть тот, кто контролирует сеть (например, чужой Wi-Fi). Не используйте здесь пароль от других сайтов. Включить HTTPS: главное меню, пункт 4, затем пункт 3 (откроет ssl.sh)."
}

panel_http_open() { [ "$(panel_get http)" = on ]; }
panel_http_url() { detect_public_ip; echo "http://${PUBLIC_IP:-$(hostname -I | cut -d' ' -f1)}:$(panel_get port)"; }
# Когда включены адреса без портов, ssl.sh закрывает порт панели. На время входа по http:// он нужен
panel_wn_port() { if grep -qsE "^(ufw|ipt) $(panel_get port)(/tcp)?$" /etc/web-names/closed; then panel_port "$1" "$(panel_get port)"; fi; }

# Вход по http:// при включённом HTTPS: запасной, на случай если HTTPS сломался. ssl.sh закрывает его сам
panel_toggle_http() {
    if [ -z "$(panel_get domain)" ]; then
        msg "HTTPS выключен, поэтому панель и так открывается по http://. После включения HTTPS (пункт 3) http:// закроется сам."
        return 0
    fi
    if panel_http_open; then
        if ! curl -sk -o /dev/null --max-time 10 "https://127.0.0.1:$(panel_get port)/"; then
            error "HTTPS сейчас не работает, поэтому http:// оставлен: иначе панель не откроется совсем. Починить: пункт 3."
            return 1
        fi
        panel_set http ""; panel_wn_port close
        panel_restart && msg "✅ Вход по http:// закрыт. Адрес: $(panel_url)"
        return
    fi
    # Прежняя версия панели этого входа не знает
    if ! grep -q 'conf.get("http")' "$PANEL_DIR/panel.py"; then panel_files; fi
    if ! grep -q 'conf.get("http")' "$PANEL_DIR/panel.py"; then error "Не удалось обновить панель. Проверьте интернет и попробуйте снова."; return 1; fi
    panel_set http on; panel_wn_port open
    panel_restart || return 1
    msg "✅ Вход по http:// открыт: $(panel_http_url)"
    msg "   Если страница не открывается, откройте порт $(panel_get port) (TCP) в Security List Oracle."
    warning "По http:// пароль идёт без шифрования. Когда закончите, закройте вход этим же пунктом 8."
}

panel_restart() {
    local i
    systemctl restart "$PANEL_SERVICE"
    for i in 1 2 3 4 5 6; do
        sleep 1
        ss -tlnH "sport = :$(panel_get port)" 2>/dev/null | grep -q . && return 0
    done
    error "Панель не запустилась. Последние строки журнала:"; journalctl -u "$PANEL_SERVICE" -n 10 --no-pager
    return 1
}

# Включить HTTPS с сертификатом домена $1 (папка /root/my_cert/$1) или выключить ($1 = off).
# Вызывает ssl.sh: при выпуске, синхронизации, каждом продлении и удалении сертификатов (--panel-https)
panel_https() {
    local d="$1" old_domain old_dir
    panel_installed || return 0
    old_domain=$(panel_get domain); old_dir=$(panel_get cert_dir)
    if [ "$d" = off ]; then
        [ -n "$old_domain" ] || return 0
        panel_set domain ""; panel_set http ""; panel_restart && msg "✅ Панель Minecraft: HTTPS выключен, адрес $(panel_url)"
        return
    fi
    if ! [[ "$d" =~ ^[A-Za-z0-9.-]+$ && -s "/root/my_cert/$d/fullchain.pem" && -s "/root/my_cert/$d/private.key" ]]; then error "Нет сертификата для домена '$d'."; return 1; fi
    # Прежний адрес (например, mc.домен) остаётся, если сертификат подходит и для него
    if [ -z "$old_domain" ] || ! openssl x509 -in "/root/my_cert/$d/fullchain.pem" -noout -checkhost "$old_domain" 2>/dev/null | grep -q 'does match'; then panel_set domain "$d"; fi
    panel_set cert_dir "$d"
    if panel_restart && curl -sk -o /dev/null --max-time 10 "https://127.0.0.1:$(panel_get port)/"; then
        msg "✅ Панель Minecraft: HTTPS включён, адрес $(panel_url)"
        # HTTPS в порядке: запасной вход по http:// больше не нужен
        if panel_http_open; then panel_set http ""; panel_wn_port close; panel_restart && msg "Вход по http:// закрыт."; fi
        return 0
    fi
    panel_set domain "$old_domain"; panel_set cert_dir "$old_dir"; panel_restart
    error "Панель Minecraft не ответила по HTTPS, прежние настройки возвращены."
    return 1
}

# Скачать и открыть ssl.sh: там выпускается и ставится сертификат. После выхода из него вернёмся в меню панели
run_ssl_script() {
    local tmp
    msg "Сейчас откроется ssl.sh. Пункт 1 выпускает сертификат, пункт 2 ставит в панель уже выпущенный. Выход (пункт 0) вернёт сюда."
    refresh_self_copy
    tmp=$(mktemp) || return 1
    if curl -fsSL --max-time 30 -o "$tmp" "${SCRIPT_URL%/*}/ssl.sh" && head -n 1 "$tmp" | grep -q '^#!.*bash'; then
        bash "$tmp"
        msg "Вы вернулись в меню панели. Адрес: $(panel_url)"
    else error "Не удалось скачать ssl.sh. Проверьте интернет и попробуйте снова."; fi
    rm -f "${tmp:?}"
}

panel_change_port() {
    local old; old=$(panel_get port)
    panel_ask_port "$old" || return 1
    panel_set port "$PICKED"; panel_port close "$old"; panel_port open "$PICKED"
    panel_restart && msg "✅ Адрес панели: $(panel_url)"
    panel_port_hint "$PICKED"
}

panel_remove() {
    systemctl disable --now "$PANEL_SERVICE" >/dev/null 2>&1
    [ -n "$(panel_get port)" ] && panel_port close "$(panel_get port)"
    rm -f "${UNIT_DIR:?}/$PANEL_SERVICE" "${PANEL_SUDOERS:?}"
    rm -rf "${PANEL_DIR:?}" "${PANEL_CONF:?}" "${PANEL_STATE:?}"
    systemctl daemon-reload
    id "$PANEL_USER" >/dev/null 2>&1 && userdel "$PANEL_USER" 2>/dev/null
    msg "✅ Веб-панель удалена. Серверы и миры не тронуты."
}

panel_menu() {
    local choice
    while true; do
        echo ""; echo "--- Веб-панель: $(panel_state) ---"
        if ! panel_installed; then
            msg "Страница для управления серверами из браузера: запуск, настройки, правила, игроки, копии, обновления."
            echo "1. Установить"; echo "0. Назад"
            read -r -p "Опция: " choice
            case $choice in 1) panel_install; read -r -p "Нажмите Enter..." ;; 0) return 0 ;; *) msg "Неверно." ;; esac
            continue
        fi
        echo "Адрес: $(panel_url)"
        echo "Входят: $(jq -r 'keys | join(", ")' "$PANEL_CONF/users.json" 2>/dev/null)"
        echo "1. Добавить пользователя или сменить пароль"
        echo "2. Удалить пользователя"
        echo "3. HTTPS: $([ -n "$(panel_get domain)" ] && echo "включён" || echo "выключен") (откроет ssl.sh)"
        echo "4. Сменить порт"
        echo "5. Перезапустить и обновить панель"
        echo "6. Журнал панели"
        echo "7. Удалить панель"
        if [ -z "$(panel_get domain)" ]; then echo "8. Вход по http://: открыт (закроется сам, когда включите HTTPS)"
        elif panel_http_open; then echo "8. Вход по http://: открыт (закрыть)"
        else echo "8. Вход по http://: закрыт (открыть, если HTTPS сломался)"; fi
        echo "0. Назад"
        read -r -p "Опция: " choice
        case $choice in
            1) panel_user_add ;; 2) panel_user_del ;; 3) run_ssl_script ;; 4) panel_change_port ;;
            5) panel_files; panel_restart && msg "✅ Панель работает: $(panel_url)" ;;
            6) journalctl -u "$PANEL_SERVICE" -n 30 --no-pager ;;
            7) if ask_yn "Удалить веб-панель?" N; then panel_remove; fi ;;
            8) panel_toggle_http ;;
            0) return 0 ;;
            *) msg "Неверно." ;;
        esac
        read -r -p "Нажмите Enter..."
    done
}

# --- Команды от веб-панели ---

# Описания всех параметров: «раздел|ключ|название|тип|по умолчанию|варианты»
panel_specs() {
    local spec key name sec have
    for spec in "${PROPS_COMMON[@]}"; do echo "common|$spec"; done
    for spec in "${PROPS_PERF[@]}"; do echo "perf|$spec"; done
    for spec in "${PROPS_NETWORK[@]}"; do echo "net|$spec"; done
    echo "cheats|allow-cheats|Разрешить читы и команды|bool|false|"
    have=$(prop_keys "$DEFAULT_INSTALL_DIR/server.properties")
    while IFS='|' read -r key name sec; do
        if grep -qxF -- "$key" <<< "$have"; then echo "$sec|$key|$name|$(prop_type "$key")"; fi
    done <<< "$PROPS_RU"
    while read -r key; do [ -n "$key" ] && echo "new|$key|$key|$(prop_type "$key")"; done < <(new_props)
}

panel_settings() {
    local sec key name type def extra hint f="$DEFAULT_INSTALL_DIR/server.properties"
    while IFS='|' read -r sec key name type def extra; do
        if [ "$sec" = new ]; then hint=$(setting_hint "$key" | tr '\n' ' ')
        elif [ "$key" = allow-list ]; then hint="Войдут только те, кого вы пустили в разделе «Игроки»."
        else hint=$(setting_hint_ru "$key"); fi
        printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$sec" "$key" "$name" "$type" "$extra" "$(get_property "$key" "$f" "$def")" "$hint"
    done < <(panel_specs) | jq -cRn '[inputs | split("\u001f") | {sec:.[0],key:.[1],name:.[2],type:.[3],extra:.[4],value:.[5],hint:.[6]}]'
}

# Записать параметры: ключ значение ключ значение... Сначала проверяются все, потом записываются
panel_set_props() {
    local specs key val spec name type extra f="$DEFAULT_INSTALL_DIR/server.properties" pairs=("$@") i
    specs=$(panel_specs)
    for ((i = 0; i < ${#pairs[@]}; i += 2)); do
        key="${pairs[i]}"; val="${pairs[i+1]}"
        spec=$(awk -F'|' -v k="$key" '$2==k {print; exit}' <<< "$specs")
        [ -n "$spec" ] || { error "Неизвестный параметр: $key"; return 1; }
        IFS='|' read -r _ _ name type _ extra <<< "$spec"
        case "$type" in
            bool) [[ "$val" =~ ^(true|false)$ ]] ;;
            select) [ -n "$val" ] && [[ ",$extra," == *",$val,"* && "$val" != *,* ]] ;;
            num) validate_number "$val" "${extra%,*}" "${extra#*,}" ;;
            text) [ -n "$val" ] || [ "$key" = level-seed ] ;;
            *) true ;;
        esac && [[ "$val" != *[[:cntrl:]]* && "$val" != *";"* && ${#val} -le 200 ]] || { error "«$name»: такое значение не подходит."; return 1; }
        if [ "$key" = level-name ] && [[ "$val" == *[/\\\`?*\<\>\|\":]* || "$val" == .* ]]; then error "«$name»: в имени папки нельзя знаки / \\ ? * < > | : и точку в начале."; return 1; fi
    done
    for ((i = 0; i < ${#pairs[@]}; i += 2)); do
        if [ "${pairs[i]}" = allow-list ]; then panel_allow_mode "${pairs[i+1]}" || return 1
        else set_property "${pairs[i]}" "${pairs[i+1]}" "$f" || return 1; fi
    done
}

panel_allow_mode() {
    local f="$DEFAULT_INSTALL_DIR/server.properties" word=off
    [ "$1" = true ] && word=on
    sed -i '/^white-list=/d' "$f"
    set_property allow-list "$([ "$word" = on ] && echo true || echo false)" "$f" || return 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then bds_send "allowlist $word"; fi
    return 0
}

panel_rules() {
    local all spec key name type
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then error "Правила хранятся в мире: их видно, когда сервер запущен."; return 1; fi
    acquire_lock 8 || { error "Идёт бэкап или обновление. Попробуйте чуть позже."; return 1; }
    all=$(bds_query "gamerule" 'keepinventory *=' 5); release_lock
    [ -n "$(gamerule_from keepinventory "$all")" ] || { error "Сервер ещё запускается. Попробуйте через несколько секунд."; return 1; }
    while IFS='|' read -r key name type; do
        printf '%s\x1f%s\x1f%s\x1f%s\n' "$key" "$name" "$type" "$(gamerule_from "$key" "$all")"
    done < <(gamerules_list "$all") | jq -cRn '[inputs | split("\u001f") | {key:.[0],name:.[1],type:.[2],value:.[3]} | select(.value != "")]'
}

# Все известные игроки: кто в игре, в белом списке, оператор. Имена операторов игра не хранит (только номера xuid),
# поэтому запоминаем их из консоли при входе
panel_players() {
    local out="" online="[]" known=false f="$DEFAULT_INSTALL_DIR" names="$STATE_DIR/names_$ACTIVE_SERVER_ID" new
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then known=true
    elif acquire_lock 0; then
        if out=$(bds_query "list" 'There are [0-9]+/[0-9]+ players'); then
            known=true
            online=$(awk '/There are [0-9]+\/[0-9]+ players/ {on=1; next} on && (/^\[/ || /^[[:space:]]*$/) {exit} on {print}' <<< "$out" | tr -d '\n' | jq -cR 'split(", ") | map(select(. != ""))')
            [ -n "$online" ] || online="[]"
        fi
        release_lock
    fi
    new=$( { cat "$names" 2>/dev/null; cat "$BDS_LOG" "$f"/Dedicated_Server*.txt 2>/dev/null | sed -nE 's/.*Player connected: (.+), xuid: ([0-9]+).*/\2\t\1/p'; } | awk -F'\t' 'NF==2 {n[$1]=$2} END {for (x in n) print x "\t" n[x]}' | sort)
    [ "$new" = "$(cat "$names" 2>/dev/null)" ] || echo "$new" > "$names"
    jq -cn --argjson online "$online" --argjson known "$known" --arg names "$new" \
        --arg mode "$(get_property allow-list "$f/server.properties" false)" \
        --argjson allow "$(jq -c 'if type=="array" then . else [] end' "$f/allowlist.json" 2>/dev/null || echo '[]')" \
        --argjson perm "$(jq -c 'if type=="array" then . else [] end' "$f/permissions.json" 2>/dev/null || echo '[]')" '
        ($names | split("\n") | map(split("\t") | select(length==2) | {xuid:.[0], name:.[1]})) as $n
        | ($allow | map({name, xuid:(.xuid // "")} | select(.name))) as $a
        | [$perm[] | select(.permission=="operator") | .xuid] as $ops
        | (($n + $a | map({key:(.name|ascii_downcase), value:.xuid}) | map(select(.value != "")) | from_entries)) as $x
        | {known:$known, allowOn:($mode=="true"), online:$online, people:([$online[], $a[].name, $n[].name] | unique_by(ascii_downcase) | map(. as $p | ($p|ascii_downcase) as $l
            | {name:$p, online:any($online[]; ascii_downcase==$l), allow:any($a[]; (.name|ascii_downcase)==$l), xuid:($x[$l] // ""), op:(($x[$l] // "-") as $i | any($ops[]; .==$i))})
            | sort_by([(.online|not), (.name|ascii_downcase)]))}'
}

valid_player() { [[ "$1" =~ ^[[:alnum:]\ _\(\)-]{1,32}$ ]] || { error "Такого имени Xbox Live быть не может."; return 1; }; }

# Пустить игрока или убрать из белого списка: $1 add или del, $2 имя
panel_allow() {
    local file="$DEFAULT_INSTALL_DIR/allowlist.json"
    valid_player "$2" || return 1
    jq -e 'type=="array"' "$file" >/dev/null 2>&1 || { echo "[]" > "$file"; chown "$SERVER_USER":"$SERVER_USER" "$file"; }
    if [ "$1" = add ]; then allowlist_edit --arg n "$2" 'if any(.[]; (.name // "" | ascii_downcase) == ($n | ascii_downcase)) then . else . += [{"ignoresPlayerLimit": false, "name": $n}] end'
    else allowlist_edit --arg n "$2" 'map(select((.name // "" | ascii_downcase) != ($n | ascii_downcase)))'; fi
}

# Права оператора: $1 имя, $2 true или false. Игроку в игре командой op, остальным через permissions.json
panel_op() {
    local p online xuid file="$DEFAULT_INSTALL_DIR/permissions.json" tmp cmd=deop
    valid_player "$1" || return 1
    p=$(panel_players | jq -c --arg n "$1" '.people[] | select((.name|ascii_downcase)==($n|ascii_downcase))' | head -n 1)
    online=$(jq -r .online <<< "$p"); xuid=$(jq -r .xuid <<< "$p")
    [ "$2" = true ] && cmd=op
    if [ "$online" = true ]; then
        bds_query "$cmd \"$1\"" 'opped|could not|error|no targets|unknown' 5 | grep -qi 'opped' && return 0
        error "Сервер не выполнил команду."; return 1
    fi
    [[ "$xuid" =~ ^[0-9]+$ ]] || { error "Игрок ещё не заходил на сервер. Назначить можно, когда он зайдёт."; return 1; }
    tmp=$(mktemp) || return 1
    if { cat "$file" 2>/dev/null || echo '[]'; } | jq --arg x "$xuid" --arg on "$2" 'map(select(.xuid != $x)) + (if $on=="true" then [{permission:"operator", xuid:$x}] else [] end)' > "$tmp" && [ -s "$tmp" ]; then
        cat "$tmp" > "$file"; chown "$SERVER_USER":"$SERVER_USER" "$file"; rm -f "${tmp:?}"
    else rm -f "${tmp:?}"; error "Не удалось изменить $file."; return 1; fi
    if systemctl is-active --quiet "$SERVICE_NAME"; then bds_send "permission reload"; fi
    return 0
}

# Копии и расписания
panel_backups() {
    local files cron unit="$UNIT_DIR/minecraft-backup-timer@$ACTIVE_SERVER_ID" id="$ACTIVE_SERVER_ID" gd=false
    is_gdrive_configured >/dev/null 2>&1 && gd=true
    files=$(find "$BACKUP_DIR" -maxdepth 1 -type f -printf '%f\t%s\n' 2>/dev/null | grep -E "^backup_${id}_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.(zip|tar\.gz)"$'\t' | sort -r)
    cron=$(crontab -l 2>/dev/null)
    # Время из crontab и хранилище: «0 4 * * *» и local или both
    job() { awk -v m="# $1" 'substr($0,length($0)-length(m)+1)==m {print $1,$2,$3,$4,$5; exit}' <<< "$cron"; }
    store() { awk -v m="# $1" 'substr($0,length($0)-length(m)+1)==m {print ($0 ~ / both >/) ? "both" : "local"; exit}' <<< "$cron"; }
    jq -cn --arg files "$files" --argjson gdrive $gd --arg policy "$(backup_policy_text)" \
        --arg b "$(job "minecraft_autobackup_$id")" --arg bs "$(store "minecraft_autobackup_$id")" --arg all "$(job minecraft_autobackup_all)" --arg u "$(job "minecraft_autoupdate_$id")" \
        --argjson empty "$([ -f "$unit.timer" ] && echo true || echo false)" --arg v "$(cat "$DEFAULT_INSTALL_DIR/version" 2>/dev/null)" \
        '{files:($files|split("\n")|map(split("\t")|select(length==2)|{file:.[0],size:(.[1]|tonumber)})), gdrive:$gdrive, policy:$policy, backup:$b, storage:$bs, all:$all, update:$u, empty:$empty, version:$v}'
}

# $1 backup, update или empty; $2 cron-выражение, off или on; $3 local или both
panel_schedule() {
    local id="$ACTIVE_SERVER_ID" kind="$1" when="$2" storage="${3:-local}" marker args log
    [[ "$storage" =~ ^(local|both)$ ]] || return 1
    if [ "$kind" = empty ]; then
        if [ "$when" = off ]; then remove_backup_timer "$id"; return 0; fi
        install_backup_timer "$id" 2 "$storage" && systemctl enable --now "minecraft-backup-timer@$id.timer" >/dev/null 2>&1
        return
    fi
    case "$kind" in
        backup) marker="minecraft_autobackup_$id"; args="--auto-backup-server $id $storage"; log="/var/log/minecraft_backup_$id.log" ;;
        update) marker="minecraft_autoupdate_$id"; args="--auto-update $id"; log="/var/log/minecraft_update_$id.log" ;;
        *) return 1 ;;
    esac
    if [ "$when" = off ]; then cron_remove "$marker"; return; fi
    [[ "$when" =~ ^[0-9]{1,2}\ (\*|[0-9]{1,2}(,[0-9]{1,2})?)\ \*\ \*\ [0-6*]$ ]] || { error "Неверное расписание."; return 1; }
    cron_set "$marker" "$(cron_line "$when" "$args" "$log" "$marker")"
}

panel_console() {
    bds_log_on || return 0
    # Служебные запросы панели «list» не показываем
    tail -c 40000 "$BDS_LOG" | clean_console | awk '/^list$/ {next} /There are [0-9]+\/[0-9]+ players online:/ {skip=1; next} skip {skip=0; if ($0 !~ /^\[/) next} NF' | tail -n 200
}

panel_command() {
    local text="${1//[[:cntrl:]]/}" out
    text="${text#/}"
    [ -n "$text" ] && [ ${#text} -le 400 ] || { error "Пустая или слишком длинная команда."; return 1; }
    if [ "$text" = stop ]; then error "Для остановки есть кнопка «Остановить»: после команды stop сервер сразу запустится снова."; return 1; fi
    systemctl is-active --quiet "$SERVICE_NAME" || { error "Сервер остановлен."; return 1; }
    acquire_lock 8 || { error "Идёт бэкап или обновление. Попробуйте чуть позже."; return 1; }
    out=$(bds_query "$text" '^\[[0-9]{4}-' 3); release_lock
    sed 1d <<< "$out"
}

# Новый мир из панели: $1 имя, $2 режим, $3 сложность, $4 тип
panel_create() {
    local n=1 id=main port=19132 dir
    [[ -n "$1" && ${#1} -le 60 && "$1" != *[[:cntrl:]\;]* ]] || { error "Имя пустое, слишком длинное или с точкой с запятой."; return 1; }
    [[ "$2" =~ ^(survival|creative|adventure)$ && "$3" =~ ^(peaceful|easy|normal|hard)$ && "$4" =~ ^(DEFAULT|FLAT)$ ]] || { error "Неверные параметры мира."; return 1; }
    while server_ids | grep -qxF "$id" || [ -e "$SERVERS_BASE_DIR/$id" ]; do n=$((n + 1)); id="world$n"; done
    while grep -v '^#' "$SERVERS_CONFIG_FILE" | cut -d: -f3 | grep -qxE "$port|$((port + 1))" || ss -tulnH "sport = :$port" 2>/dev/null | grep -q .; do port=$((port + 2)); done
    add_server "$id" "$1" "$port" && load_server_config "$id" >/dev/null || return 1
    dir="$DEFAULT_INSTALL_DIR/server.properties"
    set_property gamemode "$2" "$dir"; set_property difficulty "$3" "$dir"; set_property level-type "$4" "$dir"
    start_server
}

panel_list() {
    local id port dir service run
    while IFS=: read -r id _ port dir service; do
        [[ -z "$id" || "$id" == \#* || -z "$service" ]] && continue
        run=false; systemctl is-active --quiet "$service" && run=true
        printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$id" "$port" "$run" "$(get_property server-name "$dir/server.properties" "$id")" "$(get_property max-players "$dir/server.properties" 10)" "$(cat "$dir/version" 2>/dev/null)" \
            "$(cat "$STATE_DIR/move_$id/state" 2>/dev/null)" "$(cat "$STATE_DIR/move_$id/nick" 2>/dev/null)" "$(cat "$STATE_DIR/move_$id/error" 2>/dev/null)"
    done < "$SERVERS_CONFIG_FILE" | jq -cRn '[inputs | split("\u001f") | {id:.[0],port:.[1],on:(.[2]=="true"),name:.[3],max:.[4],version:.[5]} + if .[6] == "" then {} else {move:.[6],nick:.[7],why:.[8]} end]'
}

# $1 команда, $2 ID сервера, дальше значения. Вопросы не задаются: stdin закрыт, на них действует ответ по умолчанию
panel_api() {
    local cmd="$1" id="$2" url; shift; shift
    exec < /dev/null
    detect_hw; mkdir -p "$STATE_DIR"
    [ -f "$SERVERS_CONFIG_FILE" ] || { error "Сначала запустите minecraft_bedrock.sh на сервере."; return 1; }
    case "$cmd" in
        list) panel_list; return ;;
        create) panel_create "$@"; return ;;
    esac
    [[ "$id" =~ ^[A-Za-z0-9_-]+$ ]] && load_server_config "$id" >/dev/null || { error "Такого мира нет."; return 1; }
    BDS_LOG="$RUN_DIR/${SERVICE_NAME%.service}.log"
    case "$cmd" in
        settings) panel_settings ;;
        set) [ $# -gt 0 ] && [ $(($# % 2)) -eq 0 ] && panel_set_props "$@" ;;
        rules) panel_rules ;;
        rule)
            [[ "$1" =~ ^[a-z]+$ && "$2" =~ ^[A-Za-z0-9_]+$ ]] || { error "Неверное значение."; return 1; }
            acquire_lock 8 || { error "Идёт бэкап или обновление. Попробуйте чуть позже."; return 1; }
            set_gamerule "$1" "$2"
            case $? in 1) error "Сервер отклонил: $(head -n 1 <<< "$RULE_ERROR")"; return 1 ;; 2) error "Сервер не ответил."; return 1 ;; esac ;;
        players) panel_players ;;
        allow) panel_allow "$1" "$2" ;;
        allowmode) panel_allow_mode "$1" ;;
        op) panel_op "$1" "$2" ;;
        kick) valid_player "$1" && bds_send "kick \"$1\"" ;;
        backups) panel_backups ;;
        schedule) panel_schedule "$@" ;;
        check)
            url=$(get_latest_bedrock_version_info) || { error "Сайт Minecraft не ответил. Попробуйте позже."; return 1; }
            url=$(basename "$url" .zip); jq -cn --arg l "${url#bedrock-server-}" --arg c "$(cat "$DEFAULT_INSTALL_DIR/version" 2>/dev/null)" '{latest:$l,current:$c}' ;;
        console) panel_console ;;
        cmd) panel_command "$1" ;;
        start) start_server ;; stop) stop_server ;; restart) restart_server ;;
        backup) [[ "$1" =~ ^(local|both)$ ]] && AUTO_MODE=true && run_backup "$1" ;;
        update) auto_update_server ;;
        import)
            url="$PANEL_STATE/upload"
            [ -f "$url" ] && [ ! -L "$url" ] || { error "Файл мира не загружен."; return 1; }
            import_world "$url" "$1"; local rc=$?
            rm -f "${url:?}"; return $rc ;;
        moveoff) move_cancel ;;
        download)
            [[ "$1" =~ ^backup_${id}_[0-9_-]+\.zip$ && -f "$BACKUP_DIR/$1" ]] || { error "Такой копии нет."; return 1; }
            world_tool && python3 -I "$WORLD_TOOL" pack "$BACKUP_DIR/$1" ;;
        restore)
            [[ "$1" =~ ^backup_${id}_[0-9_-]+\.(zip|tar\.gz)$ && -f "$BACKUP_DIR/$1" ]] || { error "Такой копии нет."; return 1; }
            restore_from_archive "$BACKUP_DIR/$1" ;;
        *) error "Неизвестная команда: $cmd"; return 2 ;;
    esac
}

# --- Обработка аргументов командной строки (для автобэкапа) ---
# Запуск из cron и systemd. Вопросов не задаёт, после выполнения всегда завершает скрипт
handle_command_args() {
    local cmd="$1" id="$2" storage rc=0 state prev cur
    check_root
    case "$cmd" in
        --panel) shift; panel_api "$@"; exit ;;
        --panel-cert) panel_cert; exit 0 ;;
        --move) detect_hw; load_server_config "$id" >/dev/null && move_wait; exit ;;
        --panel-https) panel_https "$id"; exit ;;
    esac
    AUTO_MODE=true
    exec < /dev/null
    detect_hw
    mkdir -p "$STATE_DIR"

    case "$cmd" in
        --auto-backup|--auto-backup-server|--auto-update|--check-empty-backup) ;;
        *) error "Неизвестный параметр: $cmd"; exit 2 ;;
    esac
    if [ ! -f "$SERVERS_CONFIG_FILE" ]; then error "Файл $SERVERS_CONFIG_FILE не найден."; exit 1; fi
    if [ "$cmd" != "--check-empty-backup" ]; then echo "--- $(date '+%Y-%m-%d %H:%M:%S') $cmd ${id} ---"; fi
    ensure_units

    case "$cmd" in
        --auto-backup)
            storage="${2:-local}"
            rotate_log_if_needed "/var/log/minecraft_backup.log"
            backup_all_servers "$storage"; rc=$? ;;
        --auto-backup-server)
            storage="${3:-local}"
            rotate_log_if_needed "/var/log/minecraft_backup_${id}.log"
            load_server_config "$id" && run_backup "$storage"; rc=$? ;;
        --auto-update)
            load_server_config "$id" && auto_update_server; rc=$? ;;
        --check-empty-backup)
            storage="${3:-local}"
            load_server_config "$id" >/dev/null || exit 1
            state="$STATE_DIR/players_$id"
            # Идёт бэкап или обновление: проверим в следующий раз
            if acquire_lock 0; then
                cur=$(get_player_count)
                prev=$(cat "$state" 2>/dev/null); [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
                # Консоль не ответила: это не значит, что игроков нет
                if [ "$cur" != "unknown" ]; then
                    echo "$cur" > "$state"
                    if [ "$prev" -gt 0 ] && [ "$cur" -eq 0 ]; then
                        echo "Последний игрок вышел (было: $prev). Создаю копию..."
                        run_backup "$storage"; rc=$?
                    fi
                fi
                release_lock
            fi ;;
    esac
    refresh_self_copy
    migrate_jobs
    exit $rc
}

# Восстановление с выбором источника
restore_backup_with_storage() {
    if [ -z "$ACTIVE_SERVER_ID" ]; then 
        error "Активный сервер не выбран."
        return 1
    fi
    
    echo ""
    echo "Восстановить из:"
    echo "1. Локального сервера"
    
    if is_gdrive_configured; then
        echo "2. Google Диска"
    else
        echo "2. Google Диска (не настроен)"
    fi
    echo "3. Из файла: резервная копия или мир с планшета (.mcworld)"
    echo "0. Отмена"
    
    local choice
    read -p "Ваш выбор [1]: " choice
    choice=${choice:-1}
    
    case $choice in
        1) restore_backup ;;
        2) 
            if is_gdrive_configured; then
                restore_from_gdrive
            else
                error "Google Drive не настроен"
            fi
            ;;
        3) restore_backup_from_file ;;
        0) return 0 ;;
    esac
}

full_backup_menu() {
    while true; do
        local gdrive_status="❌"
        if is_gdrive_configured; then
            gdrive_status="✅"
        fi
        
        echo ""; echo "--- Управление Резервными Копиями ---"
        echo "Локальное: $BACKUP_DIR | Google Drive: $gdrive_status"
        echo "Хранятся копии: $(backup_policy_text)"
        echo "-----------------------------------"
        echo "1. Создать копию активного сервера (ID: ${ACTIVE_SERVER_ID:-не выбран})"
        echo "2. Восстановить активный сервер из копии"
        echo "-----------------------------------"
        echo "3. Авто-бэкап для активного сервера"
        echo "4. Авто-бэкап для ВСЕХ серверов (по расписанию)"
        echo "5. Очистить лишние бэкапы (ротация)"
        echo "-----------------------------------"
        echo "6. Настроить Google Диск"
        echo "7. Список бэкапов на Google Диске"
        echo "-----------------------------------"
        echo "0. Назад в главное меню"
        
        local backup_choice; read -p "Выберите опцию: " backup_choice
        case $backup_choice in
            1) create_backup_with_storage ;;
            2) restore_backup_with_storage ;;
            3) 
                if [ -z "$ACTIVE_SERVER_ID" ]; then 
                    error "Активный сервер не выбран."
                else 
                    # Подменю авто-бэкапа для активного сервера
                    while true; do
                        echo ""; echo "--- Авто-бэкап для сервера '$ACTIVE_SERVER_ID' ---"
                        echo "1. По расписанию (ежедневно, еженедельно и т.д.)"
                        echo "2. При выходе последнего игрока"
                        echo "0. Назад"
                        local auto_choice; read -p "Выберите опцию: " auto_choice
                        case $auto_choice in
                            1) setup_auto_backup_server ;;
                            2) setup_auto_backup_on_empty ;;
                            0) break ;;
                            *) msg "Неверно." ;;
                        esac
                        if [[ "$auto_choice" != "0" ]]; then read -p "Нажмите Enter..." DUMMY; fi
                    done
                fi
                ;;
            4) setup_auto_backup ;;
            5) 
                msg "Выполняется ротация бэкапов..."
                rotate_backups
                if is_gdrive_configured; then
                    rotate_gdrive_backups
                fi
                ;;
            6) setup_gdrive_rclone ;;
            7) 
                if is_gdrive_configured; then
                    list_gdrive_backups
                else
                    error "Google Drive не настроен"
                fi
                ;;
            0) return 0 ;;
            *) msg "Неверно.";;
        esac
        
        # Пауза перед возвратом в меню бэкапов (кроме выхода)
        if [[ "$backup_choice" != "0" ]]; then
             read -p "Нажмите Enter для продолжения..." DUMMY_VAR
        fi
    done
}

# --- Инициализация и Главный Цикл ---

# Проверяем аргументы командной строки ПЕРЕД проверкой root для основного меню
if [ $# -gt 0 ]; then
    handle_command_args "$@"
    # Если handle_command_args завершилась с exit, скрипт дальше не пойдет
fi

# Проверяем права root для основного интерактивного меню
check_root

# --- Инициализация Мультисерверного Режима при каждом запуске ---
# Создаст конфигурацию и загрузит первый сервер; предложит перенести одиночный сервер старого типа
detect_hw
install_self_copy || warning "Не удалось сохранить копию скрипта для заданий по расписанию."
init_multiserver || exit 1 # Выходим, если инициализация провалилась
ensure_units
migrate_jobs
offer_tuning

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'      # цвета шапки меню

# Строки шапки про веб-панель
panel_header() {
    local st="${YELLOW}не установлена${NC} (установить: пункт 4)" https="-" http="-"
    if panel_installed; then
        if systemctl is-active --quiet "$PANEL_SERVICE"; then st="${GREEN}работает${NC} (порт $(panel_get port))"; else st="${RED}остановлена${NC} (запустить: пункт 4 → 5)"; fi
        if [ -z "$(panel_get domain)" ]; then
            https="${YELLOW}выключен${NC} (включить: пункт 4 → 3)"; http="${YELLOW}открыт${NC} ($(panel_http_url); закроется сам, когда включите HTTPS)"
        else
            https="${GREEN}включён${NC} ($(panel_url))"
            if panel_http_open; then http="${YELLOW}открыт${NC} ($(panel_http_url), без шифрования; закрыть: пункт 4 → 8)"
            else http="${GREEN}закрыт${NC} (открыть: пункт 4 → 8)"; fi
        fi
    fi
    echo -e "Веб-панель:     ${st}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
}

# Главный цикл меню
while true; do
    SERVER_STATUS_LINE="${YELLOW}не выбран${NC} (выбрать или создать: пункт 1)"
    SERVER_ADDRESS_LINE="-"

    # Получаем данные активного сервера, если он выбран
    if [ -n "$ACTIVE_SERVER_ID" ]; then
         current_v="Unknown"
         if [ -f "$DEFAULT_INSTALL_DIR/version" ]; then
             current_v=$(cat "$DEFAULT_INSTALL_DIR/version")
         fi
         
         # Получаем имя сервера из server.properties
         display_name="$ACTIVE_SERVER_ID"
         if [ -f "$DEFAULT_INSTALL_DIR/server.properties" ]; then
             display_name=$(get_property "server-name" "$DEFAULT_INSTALL_DIR/server.properties" "$ACTIVE_SERVER_ID")
         fi

         status_icon="${RED}остановлен${NC}"
         if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
             status_icon="${GREEN}работает${NC}"
         fi
         
         SERVER_STATUS_LINE="$status_icon ($display_name, ID: $ACTIVE_SERVER_ID, версия $current_v)"
         
         # Внешний адрес узнаём один раз за запуск
         detect_public_ip
         server_ip="${PUBLIC_IP:-$(hostname -I | cut -d' ' -f1)}"
         if [ -z "$server_ip" ]; then server_ip="127.0.0.1"; fi
         
         SERVER_ADDRESS_LINE="$server_ip:$SERVER_PORT"
    fi

    # Отображаем главное меню
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   Minecraft Bedrock (Oracle)${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "Сервер:         $SERVER_STATUS_LINE"
    echo -e "Адрес для игры: $SERVER_ADDRESS_LINE"
    panel_header
    echo -e "${YELLOW}==================================================${NC}"
    echo "1. Управление серверами (Создание / Удаление / Выбор)"
    echo "2. Управление активным сервером (Старт, Настройки, Бэкап, Обновление)"
    echo "3. Системные инструменты (Миграция, Диагностика, Сброс)"
    echo "4. Веб-панель (управление из браузера)"
    echo "0. Выход"

    # Сбрасываем choice перед запросом
    choice=""
    read -rp "Выберите действие [0-4]: " choice || exit 0

    # Обработка выбора
    case $choice in
        1) server_selection_menu ;;
        2) active_server_menu ;;
        3) system_tools_menu ;;
        4) panel_menu ;;
        0) msg "Выход."; exit 0 ;;
        *) msg "Неверная опция. Попробуйте снова." ;;
    esac

    # Пауза только для неверных вариантов (не 1-4, 0)
     if [[ "$choice" != "0" ]]; then
        if ! [[ "$choice" =~ ^[1-4]$ ]]; then
            read -p "Нажмите Enter для продолжения..." DUMMY_VAR
         fi
     fi

done

# Эта строка никогда не будет достигнута из-за 'exit 0' в опции 0, но для полноты
exit 0
