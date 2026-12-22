#!/bin/bash
# =====================================================================
#  Доступ для Claude Code к серверу: ТОЛЬКО ПРОСМОТР (Ubuntu, x86_64 и ARM64)
#  Запуск:  sudo bash claude_access.sh
#
#  Что делает:
#    - создаёт пользователя claude-view: без пароля, без общего sudo, без группы docker;
#    - вход только по отдельному SSH-ключу, и этот ключ умеет одно: запускать команду просмотра claude-view
#      (обычной командной строки, пробросов портов и копирования файлов по нему нет);
#    - claude-view показывает статус служб, журналы, таймеры, память, диск, порты; изменить ничего не может;
#    - пароли, ключи и токены в выводе заменяются на ***;
#    - каждый запрос записывается, его видно в пункте 3;
#    - доступ выключается (пункт 4) и удаляется полностью (пункт 5).
# =====================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Запустите от root: sudo bash $0${NC}"
    exit 1
fi

CV_USER="claude-view"
CV_HOME="/var/lib/claude-access"               # принадлежит root: сам пользователь ключ не поменяет
CV_KEYS="${CV_HOME}/.ssh/authorized_keys"
CV_KEYS_OFF="${CV_HOME}/.ssh/authorized_keys.off"   # сюда ключ убирается, когда доступ выключен
CV_VIEW="/usr/local/sbin/claude-view"          # команда просмотра (работает от root, ничего не меняет)
CV_GATE="/usr/local/bin/claude-gate"           # единственное, что запускается по ключу
CV_SUDO="/etc/sudoers.d/claude-view"

installed() { [[ -f "$CV_VIEW" && -d "$CV_HOME" ]]; }
need_installed() { installed && return 0; echo -e "${RED}Доступ ещё не создан: пункт 1.${NC}"; return 1; }
yn() { local a; read -rp "$1 [y/N, Enter = N (нет)]: " a; [[ "$a" == [yY] ]]; }
ssh_port() { sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}'; }
get_ip() {
    local ip svc
    for svc in https://icanhazip.com https://api.ipify.org; do
        ip=$(curl -4 -s --max-time 5 "$svc" 2>/dev/null | tr -d '[:space:]')
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return; }
    done
    echo "IP_СЕРВЕРА"
}

# ---------------------------------------------------------------- ФАЙЛЫ НА СЕРВЕРЕ

write_view() {
    cat > "$CV_VIEW" <<'VIEW'
#!/bin/bash
# Создан claude_access.sh: просмотр состояния сервера для Claude Code. Ничего не меняет.
# Разрешено только то, что перечислено здесь; всё остальное отклоняется.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin LC_ALL=C.UTF-8 SYSTEMD_PAGER=cat PAGER=cat SYSTEMD_COLORS=0
set -f

# Службы, которые можно смотреть
UNIT_RE='^(jackett|torrserver|qbittorrent|rustdesk|keepalive|oracle-arm|lampa|nginx|docker|adguard|snap\.adguard-home|x-ui|hysteria|wg-quick@)[A-Za-z0-9@._-]*$'
CONT_RE='^(flaresolverr|byparr)$'
declare -A FILES=(
    [oracle]=/var/log/oracle-arm.log              [keepalive]=/var/log/keepalive.log
    [torrserver-update]=/var/log/torrserver-update.log [qbittorrent-update]=/var/log/qbittorrent-update.log
    [qbittorrent-nas]=/var/log/qbittorrent-nas.log     [rustdesk-update]=/var/log/rustdesk-update.log
    [lampa-notify]=/var/log/lampa-notify.log           [adguard-backup]=/var/log/adguard-backup.log
)

# Пароли, ключи, токены и cookie -> ***
mask() {
    sed -uE \
        -e 's/\x1b\[[0-9;]*[A-Za-z]//g' \
        -e "s/(postData[\"']?[[:space:]]*[:=][[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e 's/((set-)?cookie|authorization)([^[:alnum:]]{1,4}).*/\1\3***/I' \
        -e "s/((pass(word|wd|key|phrase)?|pwd|api[_-]?key|token|secret|private[_-]?key|preshared[_-]?key|login|user(name)?|пароль|логин)[\"']?[[:space:]]*[:=][[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]\"'&,;}]+)/\1***/Ig" \
        -e "s/(password[^:=]{1,60}:[[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e "s/(--?(password|pass|pwd|token|secret|api-?key|key|auth|login|user)[[:space:]]+)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e "s/([?&](uk|k|key|pk|auth|sid|hash|rsskey|torrent_pass)=)[^&[:space:]\"']+/\1***/Ig" \
        -e 's#(://)[^/@[:space:]]+@#\1***@#g' \
        -e 's/[0-9]{8,12}:[A-Za-z0-9_-]{30,}/***/g' \
        -e 's#[A-Za-z0-9+/]{42,43}=#***#g' \
        -e 's/[A-Za-z0-9]{32,}/***/g'
}

deny() { echo "Отклонено: $1. Список команд: help"; exit 2; }
lines() { local n="${1:-100}"; [[ "$n" =~ ^[0-9]{1,4}$ ]] && (( 10#$n >= 1 && 10#$n <= 1000 )) || deny "число строк от 1 до 1000"; N=$((10#$n)); }
argc() { (( $1 <= $2 )) || deny "лишние параметры"; }

usage() {
    cat <<'H'
Просмотр сервера (изменить ничего нельзя):
  summary                 общая картина: система, память, диск, нагрузка, службы с ошибками
  services                все службы проекта: работают или нет
  status <служба>         подробный статус службы (например: status jackett)
  log <служба> [строк]    журнал службы (по умолчанию 100 строк, до 1000)
  timers                  таймеры: когда были и когда будут
  containers              контейнеры Docker и их память
  clog <контейнер> [строк]  журнал контейнера: byparr, flaresolverr
  files                   файлы журналов, которые можно смотреть
  file <имя> [строк]      конец такого файла (например: file oracle 200)
  ports                   кто какой порт слушает
  vpn                     туннель WireGuard и правила маршрутизации
  firewall                правила UFW
  top                     что занимает память и процессор
Службы: jackett*, torrserver*, qbittorrent*, rustdesk*, keepalive, oracle-arm-retry, lampa*, nginx, docker,
        adguard* (snap.adguard-home.*), x-ui, hysteria*, wg-quick@*
H
}

view() {
    local cmd="${1:-help}" x="${2:-}"
    case "$cmd" in
        help) usage ;;
        summary)
            argc $# 1
            echo "Сервер:   $(hostname), $(. /etc/os-release; echo "$PRETTY_NAME"), $(uname -m), ядро $(uname -r)"
            echo "Время:    $(date '+%d.%m.%Y %H:%M %Z'), работает: $(uptime -p)"
            echo "Нагрузка: $(cut -d' ' -f1-3 /proc/loadavg) (ядер: $(nproc))"
            echo; free -m; echo; df -h -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs
            echo; echo "Службы с ошибками:"; systemctl --failed --no-legend --plain --no-pager
            [[ -f /var/run/reboot-required ]] && echo "Система просит перезагрузку."
            ;;
        services)
            argc $# 1
            systemctl list-units --all --type=service --no-legend --plain --no-pager | awk '{print $1, $3, $4}' \
                | while read -r u a s; do [[ "$u" =~ $UNIT_RE ]] && printf '%-48s %s (%s)\n' "$u" "$a" "$s"; done
            ;;
        status)
            argc $# 2; [[ "$x" =~ $UNIT_RE ]] || deny "служба «${x}» не в списке"
            systemctl status --no-pager --full --lines=15 -- "$x" ;;
        log)
            argc $# 3; [[ "$x" =~ $UNIT_RE ]] || deny "служба «${x}» не в списке"
            lines "${3:-}"; journalctl --no-pager -o short-iso -n "$N" -u "$x" ;;
        timers) argc $# 1; systemctl list-timers --all --no-pager ;;
        containers)
            argc $# 1; command -v docker >/dev/null || { echo "Docker не установлен"; return; }
            docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
            echo; docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' ;;
        clog)
            argc $# 3; [[ "$x" =~ $CONT_RE ]] || deny "контейнер «${x}» не в списке"
            lines "${3:-}"; docker logs --timestamps --tail "$N" "$x" ;;
        files) argc $# 1; for x in "${!FILES[@]}"; do [[ -f "${FILES[$x]}" ]] && printf '%-20s %s\n' "$x" "${FILES[$x]}"; done | sort ;;
        file)
            argc $# 3; [[ "$x" =~ ^[a-z-]+$ && -n "${FILES[$x]:-}" ]] || deny "файл «${x}» не в списке (список: files)"
            lines "${3:-}"; [[ -f "${FILES[$x]}" ]] || { echo "Файла пока нет: ${FILES[$x]}"; return; }
            tail -n "$N" "${FILES[$x]}" ;;
        ports) argc $# 1; ss -tulnp ;;
        vpn)
            argc $# 1
            if command -v wg >/dev/null; then
                for x in $(set +f; wg show interfaces); do
                    echo "Интерфейс ${x}: последний обмен (Unix-время): $(wg show "$x" latest-handshakes | awk '{print $2}' | xargs), сейчас: $(date +%s)"
                    echo "  принято/отправлено, байт: $(wg show "$x" transfer | awk '{print $2"/"$3}' | xargs)"
                done
            else echo "WireGuard не установлен"; fi
            ip rule show ;;
        firewall) argc $# 1; command -v ufw >/dev/null && ufw status verbose || echo "UFW не установлен" ;;
        top)
            argc $# 1
            # Только имена программ: в параметрах запуска бывают пароли
            echo "Память, МБ:"; ps -eo rss,comm --sort=-rss --no-headers | head -n 15 | awk '{m=$1/1024; $1=""; printf "%7.0f %s\n", m, $0}'
            echo "Процессор, %:"; ps -eo pcpu,comm --sort=-pcpu --no-headers | head -n 10 ;;
        *) deny "нет команды «${cmd}»" ;;
    esac
}

logger -t claude-access -- "запрос: ${*:-help}"
( view "$@" ) 2>&1 | mask
exit "${PIPESTATUS[0]}"
VIEW
    chown root:root "$CV_VIEW"; chmod 755 "$CV_VIEW"

    cat > "$CV_GATE" <<GATE
#!/bin/bash
# Создан claude_access.sh: единственное, что запускается по SSH-ключу Claude. Пропускает только команду просмотра.
set -f
line="\${SSH_ORIGINAL_COMMAND:-help}"
if (( \${#line} > 200 )) || [[ "\$line" =~ [^A-Za-z0-9\ @._-] ]]; then
    logger -t claude-access -- "отклонено: недопустимые символы"
    echo "Отклонено: разрешены только простые команды просмотра. Список: help"
    exit 2
fi
read -ra args <<< "\$line"
exec sudo -n ${CV_VIEW} "\${args[@]}"
GATE
    chown root:root "$CV_GATE"; chmod 755 "$CV_GATE"
}

write_sudo() {
    local tmp
    tmp=$(mktemp) || return 1
    echo "${CV_USER} ALL=(root) NOPASSWD: ${CV_VIEW}" > "$tmp"
    if ! visudo -cf "$tmp" &>/dev/null; then
        rm -f "$tmp"; echo -e "${RED}Правило sudo не прошло проверку, ничего не меняю.${NC}"; return 1
    fi
    install -o root -g root -m 440 "$tmp" "$CV_SUDO"
    rm -f "$tmp"
}

# ---------------------------------------------------------------- ПУНКТЫ МЕНЮ

show_connect() {
    local port ip name
    port=$(ssh_port); ip=$(get_ip); name="$(hostname -s)-view"
    echo -e "\n${YELLOW}Что сделать на компьютере${NC}"
    echo "1. Откройте файл .ssh/config в своей домашней папке (если его нет, создайте; имя именно config, без .txt) и добавьте:"
    echo
    echo "Host ${name}"
    echo "    HostName ${ip}"
    echo "    Port ${port:-22}"
    echo "    User ${CV_USER}"
    echo "    IdentityFile ~/.ssh/claude_view"
    echo "    IdentitiesOnly yes"
    echo
    echo "2. Проверьте в терминале на компьютере:  ssh ${name} summary"
    echo "3. Claude Code на этом компьютере скажите: «сервер смотри командой ssh ${name} help»."
}

setup_access() {
    local key tmp fp
    command -v sshd &>/dev/null || { echo -e "${RED}На сервере нет SSH (sshd).${NC}"; return 1; }
    command -v sudo &>/dev/null && command -v visudo &>/dev/null || { echo -e "${RED}Не найден sudo. Установите: apt install -y sudo${NC}"; return 1; }
    if ! installed && getent passwd "$CV_USER" >/dev/null; then
        echo -e "${RED}Пользователь ${CV_USER} уже есть и создан не этим скриптом: не трогаю его.${NC}"
        return 1
    fi

    echo -e "\n${YELLOW}=== Ключ для Claude ===${NC}"
    echo "Нужен ОТДЕЛЬНЫЙ ключ, не тот, которым вы сами заходите на сервер."
    echo "На компьютере откройте терминал (в Windows: PowerShell) и выполните (на вопросы о пароле ключа нажмите Enter):"
    echo
    echo '  ssh-keygen -t ed25519 -C claude-view -f "$HOME/.ssh/claude_view"'
    echo '  cat "$HOME/.ssh/claude_view.pub"'
    echo
    echo "Вторая команда покажет одну строку, она начинается с ssh-ed25519. Это открытый ключ, его можно копировать."
    echo -e "${YELLOW}Файл claude_view без .pub секретный: никуда его не отправляйте.${NC}"
    read -rp "Вставьте строку сюда (Enter = отмена): " key
    [[ -n "$key" ]] || { echo "Отменено."; return 1; }
    if [[ "$key" == *"PRIVATE KEY"* ]]; then
        echo -e "${RED}Это секретный ключ, а нужен открытый (файл .pub). Этот ключ лучше создать заново.${NC}"; return 1
    fi
    tmp=$(mktemp) || return 1
    # Берём только тип и сам ключ: параметры и комментарий из вставленной строки не нужны
    if [[ "$key" =~ ^[[:space:]]*(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)[[:space:]]+([A-Za-z0-9+/=]+) ]]; then
        key="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
        echo "$key" > "$tmp"
        fp=$(ssh-keygen -lf "$tmp" 2>/dev/null | awk '{print $2}')
    fi
    rm -f "$tmp"
    if [[ -z "$fp" ]]; then
        echo -e "${RED}Это не похоже на открытый ключ. Скопируйте строку целиком: от ssh-ed25519 до конца.${NC}"; return 1
    fi
    if grep -qsF "${key#* }" /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; then
        echo -e "${RED}Этим ключом уже заходят на сервер под другим пользователем, там он даёт больше прав. Создайте отдельный ключ.${NC}"
        return 1
    fi

    if ! getent passwd "$CV_USER" >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir "$CV_HOME" --shell /bin/sh "$CV_USER" || return 1
        usermod -p '*' "$CV_USER"      # пароля нет и быть не может, но вход по ключу разрешён
    fi
    install -d -o root -g root -m 755 "$CV_HOME" "${CV_HOME}/.ssh"
    write_view
    write_sudo || return 1
    # restrict: без командной строки, пробросов и агента; command: что бы ни попросили, запускается только claude-gate
    echo "restrict,command=\"${CV_GATE}\" ${key} claude-view" > "$CV_KEYS"
    chown root:root "$CV_KEYS"; chmod 644 "$CV_KEYS"
    rm -f "$CV_KEYS_OFF"

    if ! sudo -u "$CV_USER" env SSH_ORIGINAL_COMMAND=help "$CV_GATE" >/dev/null 2>&1; then
        echo -e "${RED}Проверка не прошла: команда просмотра не запустилась. Удалите доступ (пункт 5) и пришлите этот текст.${NC}"
        return 1
    fi
    echo -e "${GREEN}✅ Доступ «только просмотр» создан.${NC} Отпечаток ключа: ${fp}"
    if sshd -T -C user="$CV_USER",host=x,addr=127.0.0.1 2>/dev/null | grep -qiE '^(allowusers|allowgroups) '; then
        echo -e "${YELLOW}⚠ В настройках SSH есть список разрешённых (AllowUsers или AllowGroups): добавьте туда ${CV_USER}, иначе вход не сработает.${NC}"
    fi
    show_connect
}

show_allowed() {
    need_installed || return
    echo; "$CV_VIEW" help
    echo -e "\n${YELLOW}Проверка запретов (так ответит сервер на попытку сделать лишнее):${NC}"
    local c
    for c in "systemctl stop jackett" "log ssh" "file /etc/shadow" "summary; reboot"; do
        echo "• ${c}"
        echo "    $(sudo -u "$CV_USER" env SSH_ORIGINAL_COMMAND="$c" "$CV_GATE" 2>&1 | head -n 1)"
    done
    echo -e "\n${YELLOW}Другие права пользователя ${CV_USER}:${NC}"
    echo "  группы: $(id -nG "$CV_USER")"
    echo "  sudo:   только ${CV_VIEW}"
}

show_history() {
    need_installed || return
    echo -e "\n${YELLOW}Последние 50 запросов:${NC}"
    journalctl -t claude-access -n 50 -o short-iso --no-pager
}

toggle_access() {
    need_installed || return
    if [[ -f "$CV_KEYS" ]]; then
        mv -f "$CV_KEYS" "$CV_KEYS_OFF"
        pkill -u "$CV_USER" 2>/dev/null
        echo -e "${GREEN}✅ Доступ выключен.${NC} Ключ сохранён, включить снова: пункт 4."
    elif [[ -f "$CV_KEYS_OFF" ]]; then
        mv -f "$CV_KEYS_OFF" "$CV_KEYS"
        echo -e "${GREEN}✅ Доступ включён.${NC}"
    else
        echo -e "${RED}Ключ не найден: пункт 1.${NC}"
    fi
}

remove_access() {
    need_installed || return
    yn "Удалить доступ полностью (пользователь ${CV_USER}, ключ, команда просмотра)?" || { echo "Отменено."; return; }
    rm -f "$CV_KEYS" "$CV_KEYS_OFF" "$CV_SUDO"      # сначала закрываем вход и права
    pkill -u "$CV_USER" 2>/dev/null; sleep 1
    userdel "$CV_USER" 2>/dev/null
    rm -f "$CV_VIEW" "$CV_GATE"
    rmdir "${CV_HOME}/.ssh" "$CV_HOME" 2>/dev/null
    if getent passwd "$CV_USER" >/dev/null; then
        echo -e "${YELLOW}Вход закрыт, но пользователь ${CV_USER} не удалился. Повторите: userdel ${CV_USER}${NC}"
    else
        echo -e "${GREEN}✅ Доступ удалён полностью.${NC} На компьютере можно удалить файлы claude_view и claude_view.pub."
    fi
}

# Скрипт обновился, а команда просмотра на сервере старая: обновляем её
installed && write_view

while true; do
    if ! installed; then st="${YELLOW}не создан${NC} (создать: пункт 1)"
    elif [[ -f "$CV_KEYS" ]]; then st="${GREEN}включён${NC}, только просмотр"
    else st="${YELLOW}выключен${NC} (включить: пункт 4)"; fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   Доступ для Claude Code (только просмотр)${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "Доступ: ${st}"
    echo -e "${YELLOW}==================================================${NC}"
    echo "1. Создать доступ или сменить ключ"
    echo "2. Что разрешено (и проверка запретов)"
    echo "3. Что Claude запрашивал"
    if installed && [[ ! -f "$CV_KEYS" ]]; then echo "4. Включить доступ"; else echo "4. Выключить доступ"; fi
    echo "5. Удалить доступ полностью"
    echo "6. Как подключиться с компьютера"
    echo "0. Выход"
    read -rp "Выберите действие [0-6]: " choice || exit 0
    case "$choice" in
        1) setup_access ;;
        2) show_allowed ;;
        3) show_history ;;
        4) toggle_access ;;
        5) remove_access ;;
        6) need_installed && show_connect ;;
        0) echo "Выход."; exit 0 ;;
        *) echo -e "${RED}Неверный пункт меню.${NC}" ;;
    esac
done
