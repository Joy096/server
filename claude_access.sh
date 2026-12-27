#!/bin/bash
# =====================================================================
#  Доступ для Claude Code к серверу: ТОЛЬКО ПРОСМОТР (Ubuntu, x86_64 и ARM64)
#  Запуск:  sudo bash claude_access.sh
#
#  Что делает:
#    - создаёт пользователя claude-view: без пароля, без общего sudo, без группы docker;
#    - вход только по отдельному SSH-ключу, и этот ключ умеет одно: запускать команду просмотра claude-view
#      (обычной командной строки, пробросов портов и копирования файлов по нему нет);
#    - claude-view показывает почти всё: службы, журналы, файлы настроек, сеть, Docker, делает проверки; изменить ничего
#      не может; файлы с паролями и ключами закрыты;
#    - пароли, ключи и токены в выводе заменяются на ***;
#    - каждый запрос записывается, его видно в пункте 3;
#    - доступ выключается (пункт 4) и удаляется полностью (пункт 5).
# =====================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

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

NAME_RE='^[A-Za-z0-9][A-Za-z0-9@._:-]*$'     # имя службы, контейнера, пакета или сайта (не начинается с «-»)
# Папки, из которых можно читать, и файлы с секретами, которые не показываются никогда
ROOT_RE='^/(etc|var|opt|home|root|srv|run|usr/local|usr/lib/systemd|usr/lib/sysctl\.d|proc/(meminfo|cpuinfo|loadavg|swaps|mounts|sys/net/.*))(/|$)'
SECRET_RE='(^|/)(g?shadow-?|sudoers|\.ssh|\.gnupg|\.oci|\.acme\.sh|\.aws|\.claude[^/]*|\.docker|\.netrc|\.pgpass|\.my\.cnf|\.git-credentials|\.env[^/]*|\.?rclone[^/]*|gh|wireguard|Indexers|DataProtection|accs\.db|credentials?[^/]*|[^/]*_history|[^/]*htpasswd[^/]*|id_[^/]*|ssh_host_[^/]*_key|environ)(/|$)|/etc/ssl/private/|\.(key|pem|p12|pfx|jks|kdbx|ppk)([.~-][^/]*)?$'

# Пароли, ключи, токены и cookie -> ***
mask() {
    local w='pass(word|wd|key|phrase|salt)?|pwd|api[_-]?key|token|secret|private[_-]?key|preshared[_-]?key|login|user(name)?|пароль|логин'
    local v="(\"[^\"]*\"|'[^']*'|[^[:space:]\"'&,;}<]+)"
    sed -uE \
        -e 's/\x1b\[[0-9;]*[A-Za-z]//g' \
        -e "s/(postData[\"']?[[:space:]]*[:=][[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e 's/((set-)?cookie|authorization)([^[:alnum:]]{1,4}).*/\1\3***/I' \
        -e "s/((${w})[A-Za-z0-9_]*[\"']?[[:space:]]*(=>|[:=])[[:space:]]*)${v}/\1***/Ig" \
        -e "s#(<[^>/]*(pass|token|secret|key)[^>]*>)[^<]+#\1***#Ig" \
        -e "s/(password[^:=]{1,60}:[[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e "s/(--?(password|pass|pwd|token|secret|api-?key|key|auth|login|user)[[:space:]]+)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\1***/Ig" \
        -e "s/([?&](uk|k|key|pk|auth|sid|hash|rsskey|torrent_pass)=)[^&[:space:]\"']+/\1***/Ig" \
        -e 's#(://)[^/@[:space:]]+@#\1***@#g' \
        -e "s#\\\$[A-Za-z0-9]{1,8}\\\$[^[:space:]:\"']{8,}#***#g" \
        -e 's/[0-9]{8,12}:[A-Za-z0-9_-]{30,}/***/g' \
        -e 's#[A-Za-z0-9+/]{42,43}=#***#g' \
        -e 's/[A-Za-z0-9]{32,}/***/g'
}

deny() { echo "Отклонено: $1. Список команд: help"; exit 2; }
lines() { local n="${1:-$2}"; [[ "$n" =~ ^[0-9]{1,4}$ ]] && (( 10#$n >= 1 && 10#$n <= 3000 )) || deny "число строк от 1 до 3000"; N=$((10#$n)); }
argc() { (( $1 <= $2 )) || deny "лишние параметры"; }
name() { [[ "$1" =~ $NAME_RE ]] || deny "неверное имя «$1»"; }
need() { command -v "$1" >/dev/null || { echo "Не установлено: $1"; exit 0; }; }

# Проверяет путь (после раскрытия ссылок) и кладёт его в P
path() {
    [[ "$1" == /* ]] || deny "нужен полный путь, начиная с /"
    P=$(realpath -e -- "$1" 2>/dev/null) || { echo "Нет такого файла или папки: $1"; exit 1; }
    [[ "$P" =~ $ROOT_RE ]] || deny "эта папка закрыта для просмотра"
    shopt -s nocasematch
    [[ "$P" =~ $SECRET_RE || "$1" =~ $SECRET_RE ]] && deny "здесь хранятся пароли или ключи"
    shopt -u nocasematch
}
textfile() {
    path "$1"
    [[ -f "$P" ]] || deny "это не файл (папку показывает ls)"
    [[ ! -s "$P" ]] || [[ "$P" == /proc/* ]] || grep -qI '' -- "$P" || deny "это не текстовый файл"
    grep -qE 'PRIVATE KEY|OPENSSH PRIVATE' -- "$P" && deny "в файле секретный ключ"
    return 0
}

http_code() {   # URL [пользователь]: код ответа и есть ли проверка Cloudflare
    local out
    out=$(${2:+runuser -u "$2" --} curl -s -m 20 -o /dev/null -D - "$1" 2>/dev/null)
    echo "$(awk '/^HTTP/{c=$2} END{print c ? c : "нет ответа"}' <<< "$out")$(grep -qi '^cf-mitigated: *challenge' <<< "$out" && echo ', проверка Cloudflare')"
}

usage() {
    cat <<'H'
Просмотр сервера. Изменить ничего нельзя, пароли и ключи заменяются на ***.
Общее:
  summary                     система, память, диск, нагрузка, службы с ошибками
  top                         что занимает память и процессор
  ps                          все процессы с параметрами запуска
  net                         адреса, маршруты, DNS
  ports                       кто какой порт слушает
  vpn                         туннель WireGuard и правила маршрутизации
  firewall                    правила UFW и iptables
  cron                        задания cron
  pkg <пакет>                 версия пакета и есть ли новее
  updates                     какие пакеты можно обновить
Службы и журналы:
  services                    все службы и их состояние
  timers                      таймеры: когда были и когда будут
  status <служба>             подробный статус
  unit <служба>               файл службы
  log <служба> [строк]        журнал службы (по умолчанию 100, до 3000)
  tag <метка> [строк]         журнал по метке (например: jackett-warmup)
  journal [строк]             общий журнал системы
  errors [строк]              только ошибки
  kernel [строк]              журнал ядра (в том числе нехватка памяти)
Файлы (из /etc /var /opt /home /root /srv /usr/local; файлы с паролями и ключами закрыты):
  ls <папка>                  что в папке
  cat <файл> [строк]          начало файла (по умолчанию 300)
  tail <файл> [строк]         конец файла (по умолчанию 100)
  grep <слово> <файл>         строки со словом
  du <папка>                  что сколько занимает
Docker:
  containers                  контейнеры и их память
  clog <контейнер> [строк]    журнал контейнера
  cinfo <контейнер>           образ, дата, состояние, папки (без переменных: в них бывают пароли)
  images                      образы и место на диске
Проверки:
  check web                   отвечают ли сайты и панели на этом сервере
  check trackers              отвечают ли трекеры с сервера и через VPN, есть ли проверка Cloudflare
  check solver                проходит ли обходчик (Byparr/FlareSolverr) проверку Cloudflare, до 2 минут
H
}

check() {
    local u p name code url t t0 vpn=""
    case "$1" in
        web)
            ss -H -tlnp | awk '{n=split($4,a,":"); if (match($0,/\(\("[^"]+"/)) print a[n], substr($0,RSTART+3,RLENGTH-4)}' | sort -un \
            | while read -r p name; do
                [[ "$name" =~ ^([Jj]ackett|nginx|[Tt]orr[Ss]erver.*|qbittorrent.*|[Aa]d[Gg]uard.*|x-ui|docker-proxy)$ ]] || continue
                for u in https http; do
                    code=$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "${u}://127.0.0.1:${p}/")
                    [[ "$code" != "000" ]] && { echo "порт ${p} (${name}): ${u}, код ${code}"; continue 2; }
                done
                echo "порт ${p} (${name}): слушает, но на HTTP не отвечает"
            done
            echo "Коды 200, 301, 302, 401, 403 значат, что программа работает." ;;
        trackers)
            for u in torrserver qbittorrent; do
                id "$u" &>/dev/null && ip rule show | grep -q "uidrange $(id -u "$u")-" && { vpn="$u"; break; }
            done
            for url in 'https://rutracker.org/forum/index.php' 'https://rutracker.org/forum/tracker.php?nm=1080p' \
                       'https://kinozal.me/' 'https://kinozal.me/browse.php?s=1080p' 'https://toloka.to/' 'https://rutor.info/'; do
                echo "$url"
                echo "    с сервера: $(http_code "$url")"
                [[ -n "$vpn" ]] && echo "    через VPN: $(http_code "$url" "$vpn")"
            done
            [[ -n "$vpn" ]] || echo "(VPN для torrserver или qbittorrent не настроен, через него не проверял)" ;;
        solver)
            t0=$SECONDS
            t=$(curl -s -m 110 -X POST http://127.0.0.1:8191/v1 -H 'Content-Type: application/json' \
                -d '{"cmd":"request.get","url":"https://rutracker.org/forum/tracker.php?nm=1080p","maxTimeout":90000}')
            if [[ -z "$t" ]]; then echo "Обходчик не ответил за $((SECONDS - t0)) с (не установлен, остановлен или завис)"
            else echo "Ответ за $((SECONDS - t0)) с: $(jq -r '"status=\(.status), \(.message // "" | tostring | .[0:300])"' <<< "$t" 2>/dev/null || head -c 300 <<< "$t")"; fi ;;
        *) deny "проверки: web, trackers, solver" ;;
    esac
}

view() {
    local cmd="${1:-help}" x="${2:-}"
    case "$cmd" in
        # ---- общее
        help) usage ;;
        summary)
            argc $# 1
            echo "Сервер:   $(hostname), $(. /etc/os-release; echo "$PRETTY_NAME"), $(uname -m), ядро $(uname -r)"
            echo "Время:    $(date '+%d.%m.%Y %H:%M %Z'), работает: $(uptime -p)"
            echo "Нагрузка: $(cut -d' ' -f1-3 /proc/loadavg) (ядер: $(nproc))"
            echo; free -m; echo; df -h -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs
            echo; echo "Службы с ошибками:"; systemctl --failed --no-legend --plain --no-pager
            [[ -f /var/run/reboot-required ]] && echo "Система просит перезагрузку." ;;
        top)
            argc $# 1
            echo "Память, МБ:"; ps -eo rss,comm --sort=-rss --no-headers | head -n 15 | awk '{m=$1/1024; $1=""; printf "%7.0f %s\n", m, $0}'
            echo "Процессор, %:"; ps -eo pcpu,comm --sort=-pcpu --no-headers | head -n 10 ;;
        ps) argc $# 1; ps -eo pid,user:16,lstart,rss,args --no-headers | grep -v '\]$' ;;
        net) argc $# 1; ip -br addr; echo; ip route show; echo; resolvectl status --no-pager 2>/dev/null || cat /etc/resolv.conf ;;
        ports) argc $# 1; ss -tulnp ;;
        vpn)
            argc $# 1
            if command -v wg >/dev/null; then
                for x in $(wg show interfaces); do
                    echo "Интерфейс ${x}: последний обмен $(wg show "$x" latest-handshakes | awk -v n="$(date +%s)" '{print ($2 ? n-$2" с назад" : "не было")}' | xargs)"
                    echo "  принято/отправлено, байт: $(wg show "$x" transfer | awk '{print $2"/"$3}' | xargs)"
                done
            else echo "WireGuard не установлен"; fi
            ip rule show; echo; ip route show table all | grep -vE '^(local|broadcast)|table local' ;;
        firewall)
            argc $# 1
            if command -v ufw >/dev/null; then ufw status verbose; else echo "UFW не установлен"; fi
            command -v iptables >/dev/null && { echo; iptables -S; } ;;
        cron)
            argc $# 1
            set +f; for x in /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/*; do
                [[ -f "$x" ]] && { echo "== $x"; grep -vE '^[[:space:]]*(#|$)' "$x"; }; done; set -f; return 0 ;;
        pkg) argc $# 2; name "$x"; apt-cache policy -- "$x" ;;
        updates) argc $# 1; apt list --upgradable 2>/dev/null ;;
        # ---- службы и журналы
        services) argc $# 1; systemctl list-units --all --type=service --no-legend --plain --no-pager ;;
        timers) argc $# 1; systemctl list-timers --all --no-pager ;;
        status) argc $# 2; name "$x"; systemctl status --no-pager --full --lines=15 -- "$x" ;;
        unit) argc $# 2; name "$x"; systemctl cat --no-pager -- "$x" ;;
        log) argc $# 3; name "$x"; lines "${3:-}" 100; journalctl --no-pager -o short-iso -n "$N" -u "$x" ;;
        tag) argc $# 3; name "$x"; lines "${3:-}" 100; journalctl --no-pager -o short-iso -n "$N" -t "$x" ;;
        journal) argc $# 2; lines "$x" 200; journalctl --no-pager -o short-iso -n "$N" ;;
        errors) argc $# 2; lines "$x" 100; journalctl --no-pager -o short-iso -p err -n "$N" ;;
        kernel) argc $# 2; lines "$x" 100; journalctl --no-pager -o short-iso -k -n "$N" ;;
        # ---- файлы
        ls) argc $# 2; path "$x"; ls -la --time-style=long-iso -- "$P" ;;
        cat) argc $# 3; lines "${3:-}" 300; textfile "$x"; head -n "$N" -- "$P" ;;
        tail) argc $# 3; lines "${3:-}" 100; textfile "$x"; tail -n "$N" -- "$P" ;;
        grep) argc $# 3; [[ -n "$x" && -n "${3:-}" ]] || deny "нужно слово и файл"; textfile "$3"; grep -niF -m 500 -e "$x" -- "$P" || echo "Не найдено" ;;
        du) argc $# 2; path "$x"; [[ -d "$P" ]] || deny "это не папка"; timeout 60 du -xh --max-depth=1 -- "$P" 2>/dev/null | sort -rh | head -n 40 ;;
        # ---- Docker
        containers)
            argc $# 1; need docker
            docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
            echo; docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' ;;
        clog) argc $# 3; name "$x"; lines "${3:-}" 100; need docker; docker logs --timestamps --tail "$N" "$x" ;;
        cinfo)
            argc $# 2; name "$x"; need docker
            docker container inspect -f 'образ: {{.Config.Image}} ({{.Image}})
создан: {{.Created}}
состояние: {{.State.Status}}, запущен {{.State.StartedAt}}, код выхода {{.State.ExitCode}}, убит из-за памяти: {{.State.OOMKilled}}, перезапусков: {{.RestartCount}}
автозапуск: {{.HostConfig.RestartPolicy.Name}}, сеть: {{.HostConfig.NetworkMode}}, порты: {{json .HostConfig.PortBindings}}
папки: {{range .Mounts}}{{.Source}} -> {{.Destination}}; {{end}}' "$x" ;;
        images) argc $# 1; need docker; docker images; echo; docker system df ;;
        # ---- проверки
        check) argc $# 2; check "$x" ;;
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
if (( \${#line} > 200 )) || [[ "\$line" =~ [^A-Za-z0-9\ @._:/+=,-] ]]; then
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

# ---- Инструкция: шаги 1-5. Команды печатаются с начала строки, чтобы их было удобно копировать.
# Команды для Windows обёрнуты в powershell -Command "..." без знака $: так они работают и в PowerShell, и в «Командной строке»
step() { echo -e "\n${YELLOW}━━━ Шаг $1 из 5. $2 ━━━${NC}"; }
cmd()  { echo; echo -e "${CYAN}$(sed 's/\\/\\\\/g' <<< "$1")${NC}"; echo; }

# Пауза между шагами, чтобы инструкция не пролистывалась до конца. Возвращает 1, если выбрали выход в меню
next_step() {
    local a
    echo
    read -rp "Сделали? [Enter = следующий шаг, 0 = в меню]: " a || return 1
    [[ "$a" != "0" ]]
}

ask_os() {
    local a
    echo -e "\nКакой у вас компьютер?"
    echo "1. Windows"
    echo "2. Mac или Linux"
    read -rp "Выберите [1-2, Enter = 1 (Windows)]: " a
    [[ "$a" == "2" ]] && PC="unix" || PC="win"
}

step_key() {
    step 1 "Создать ключ"
    if [[ "$PC" == "win" ]]; then
        echo "На компьютере откройте Терминал (PowerShell или Командная строка) и вставьте команду:"
        cmd 'powershell -NoProfile -Command "cd ~; mkdir -Force .ssh | Out-Null; ssh-keygen -t ed25519 -C claude-view -f .ssh/claude_view"'
    else
        echo "На компьютере откройте Терминал и вставьте команду:"
        cmd 'mkdir -p ~/.ssh; ssh-keygen -t ed25519 -C claude-view -f ~/.ssh/claude_view'
    fi
    echo "  • спросит passphrase: два раза нажмите Enter;"
    echo "  • спросит Overwrite: ключ уже есть, ответьте n, он подойдёт."
    echo "Теперь покажите открытый ключ:"
    if [[ "$PC" == "win" ]]; then cmd 'powershell -NoProfile -Command "cat ~/.ssh/claude_view.pub"'; else cmd 'cat ~/.ssh/claude_view.pub'; fi
    echo "Появится одна строка, она начинается с ssh-ed25519. Скопируйте её целиком."
    echo -e "${YELLOW}Файл claude_view без .pub секретный: никому его не отправляйте.${NC}"
}

steps_connect() {
    local port ip name
    port=$(ssh_port); ip=$(get_ip); name="$(hostname -s)-view"

    step 2 "Записать адрес сервера"
    echo "В том же окне на компьютере (один раз; если делали раньше и адрес сервера тот же, пропустите):"
    if [[ "$PC" == "win" ]]; then
        cmd "powershell -NoProfile -Command \"Add-Content ~/.ssh/config ('','Host ${name}','  HostName ${ip}','  Port ${port:-22}','  User ${CV_USER}','  IdentityFile ~/.ssh/claude_view','  IdentitiesOnly yes')\""
    else
        cmd "printf '\\nHost ${name}\\n  HostName ${ip}\\n  Port ${port:-22}\\n  User ${CV_USER}\\n  IdentityFile ~/.ssh/claude_view\\n  IdentitiesOnly yes\\n' >> ~/.ssh/config"
    fi
    next_step || return

    step 3 "Проверить"
    cmd "ssh ${name} summary"
    echo "  • спросит Are you sure: ответьте yes;"
    echo -e "  • ${GREEN}появилась сводка о сервере: доступ работает${NC};"
    echo "  • Permission denied: в пункт 1 этого меню вставлен не тот ключ;"
    echo "  • Could not resolve hostname: повторите шаг 2;"
    echo "  • Connection timed out: проверьте адрес и порт в шаге 2."
    next_step || return

    step 4 "Подключить компьютер к чату"
    echo "Создайте на компьютере пустую папку для Claude:"
    if [[ "$PC" == "win" ]]; then cmd 'powershell -NoProfile -Command "mkdir -Force ~/claude-server"'; else cmd 'mkdir -p ~/claude-server'; fi
    echo "В приложении Claude на этом компьютере: Settings → Claude Code → Remote Control."
    echo "  • «Добавить папку»: выберите claude-server;"
    echo "  • в самом низу включите «Разрешить облачным сессиям использовать этот компьютер»."
    echo -e "${YELLOW}Этот переключатель открывает облачным чатам весь компьютер, а в автоматическом режиме${NC}"
    echo -e "${YELLOW}они не спрашивают разрешения. Поэтому сначала в чате смените режим на «Принимать правки»${NC}"
    echo -e "${YELLOW}(Accept edits) и не меняйте его, пока чат подключён к компьютеру.${NC}"
    echo "Каждый день переключатель трогать не нужно: выключите, если сервер долго не понадобится."
    echo "Приложение не закрывайте."
    echo "Напишите в чат, где вы работаете с Claude:"
    cmd "Готово, подключайся к папке claude-server и посмотри сервер: ssh ${name} help"
    echo "Появятся два вопроса: доверяете ли вы репозиторию этого чата и можно ли подключиться"
    echo "к компьютеру. Проверьте название репозитория, имя компьютера и папку, затем разрешите."
    echo -e "${YELLOW}Ограничение «только просмотр» действует на сервере, а не на компьютере:${NC}"
    echo "разрешайте команды ssh ${name}, остальные сначала читайте."
    next_step || return

    step 5 "Если папку добавить нельзя или чат её не видит"
    echo "Начните в приложении новый чат Claude Code прямо на компьютере: вместо облака выберите"
    echo "Local и папку claude-server. Напишите ему:"
    cmd "Посмотри сервер: ssh ${name} help. Проверь, всё ли работает."
    echo "Чтобы он знал ваши скрипты, добавьте: описания лежат в github.com/Joy096/server, начни с CLAUDE.md."
    echo -e "\n${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo "Выключить доступ: пункт 4. Удалить: пункт 5. Эта инструкция ещё раз: пункт 6."
    read -rp "[Enter = в меню]: " _
}

show_guide() {
    ask_os
    step_key
    if [[ -f "$CV_KEYS" ]]; then
        echo -e "${GREEN}✅ Ключ на сервер уже добавлен.${NC} Сменить его: пункт 1."
    else
        echo "Затем выберите в этом меню пункт 1 и вставьте туда эту строку."
    fi
    next_step || return
    steps_connect
}

setup_access() {
    local key tmp fp
    command -v sshd &>/dev/null || { echo -e "${RED}На сервере нет SSH (sshd).${NC}"; return 1; }
    command -v sudo &>/dev/null && command -v visudo &>/dev/null || { echo -e "${RED}Не найден sudo. Установите: apt install -y sudo${NC}"; return 1; }
    if ! installed && getent passwd "$CV_USER" >/dev/null; then
        echo -e "${RED}Пользователь ${CV_USER} уже есть и создан не этим скриптом: не трогаю его.${NC}"
        return 1
    fi

    ask_os
    step_key
    echo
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
    steps_connect
}

show_allowed() {
    need_installed || return
    echo; "$CV_VIEW" help
    echo -e "\n${YELLOW}Проверка запретов (так ответит сервер на попытку сделать лишнее):${NC}"
    local c
    for c in "systemctl stop jackett" "cat /etc/shadow" "cat /root/.ssh/authorized_keys" "summary; reboot"; do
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
    echo -e "Доступ:         ${st}"
    echo -e "${YELLOW}==================================================${NC}"
    echo "1. Создать доступ или сменить ключ"
    echo "2. Что разрешено (и проверка запретов)"
    echo "3. Что Claude запрашивал"
    if installed && [[ ! -f "$CV_KEYS" ]]; then echo "4. Включить доступ"; else echo "4. Выключить доступ"; fi
    echo "5. Удалить доступ полностью"
    echo "6. Инструкция: как подключить Claude"
    echo "0. Выход"
    read -rp "Выберите действие [0-6]: " choice || exit 0
    case "$choice" in
        1) setup_access ;;
        2) show_allowed ;;
        3) show_history ;;
        4) toggle_access ;;
        5) remove_access ;;
        6) show_guide ;;
        0) echo "Выход."; exit 0 ;;
        *) echo -e "${RED}Неверный пункт меню.${NC}" ;;
    esac
done
