#!/bin/bash
# =====================================================================
#  Outline VPN: установка, обновление и удаление сервера Outline
#  Запуск:  sudo bash outline_vpn.sh
#
#  - Micro (x86_64): официальный образ quay.io/outline/shadowbox:stable,
#    обновляется сам (контейнер watchtower).
#  - Ampere (ARM64): официального образа для ARM нет, поэтому скрипт собирает
#    его на сервере из официальных частей той же версии (см. outline_vpn.md).
#    Обновление: каждую ночь в 3:20 или пункт 5 меню.
#  - Копия ключей и адреса управления: в файл и на Google Диск, восстановление на новом сервере.
# =====================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

SELF="/usr/local/sbin/outline-manager.sh"      # копия скрипта для ночного задания
SCRIPT_PATH=$(realpath "$0")
WORK=""; TMP=""
# После завершения удаляем скрипт (кроме копии для ночного задания) и временные файлы
trap '[[ "$SCRIPT_PATH" == "$SELF" ]] || rm -f "$SCRIPT_PATH"; rm -rf ${WORK:+"$WORK"} ${TMP:+"$TMP"}' EXIT

if [[ $EUID -ne 0 ]]; then
    echo "❌ Этот скрипт должен выполняться от root: sudo bash $0"
    exit 1
fi

GH="https://github.com"
RAW="https://raw.githubusercontent.com/OutlineFoundation/outline-server"
INSTALLER_URL="$RAW/master/src/server_manager/install_scripts/install_server.sh"
OFFICIAL_IMAGE="quay.io/outline/shadowbox:stable"
ARM_IMAGE="outline-shadowbox-arm64:local"
WATCHTOWER_IMAGE="nickfedor/watchtower"
CT="shadowbox"
OUTLINE_DIR="/opt/outline"
STATE_DIR="$OUTLINE_DIR/persisted-state"
ACCESS_FILE="$OUTLINE_DIR/access.txt"
OLD_CONFIG="/root/outline_data.txt"      # файл прежних версий скрипта (apiUrl и порты)
CONF="/etc/outline-manager.conf"         # UPDATE=1|0 и BACKUP=1|0: что делать ночью
UNIT="outline-nightly"
UNIT_DIR="/etc/systemd/system"
LOG="/var/log/outline-nightly.log"
LOCK="/run/outline-manager.lock"
REMOTE="gdrive"                          # подключение rclone, общее с minecraft_bedrock.sh, adguard_home.sh и rustdesk.sh
REMOTE_DIR="outline_backups"             # папка на Google Диске
KEEP=10                                  # сколько последних копий каждого сервера хранить на Диске
STATE_FILES=(shadowbox_config.json shadowbox_server_config.json shadowbox-selfsigned.crt shadowbox-selfsigned.key)
AUTO=0; QUIET=()

case "$(uname -m)" in
    x86_64)        ARM=0; IMAGE="$OFFICIAL_IMAGE" ;;
    aarch64|arm64) ARM=1; IMAGE="$ARM_IMAGE" ;;
    *) echo "❌ Outline не поддерживает процессор $(uname -m)."; exit 1 ;;
esac

err()   { echo -e "${RED}❌ $*${NC}"; }
warn()  { echo -e "${YELLOW}⚠️ $*${NC}"; }
fetch() { curl -fsSL --retry 3 --connect-timeout 20 "$@"; }

# ---------------------------------------------------------------- сведения об установке

ct_exists() { docker container inspect "$1" &>/dev/null; }
installed() { [[ -d "$STATE_DIR" ]] || { command -v docker >/dev/null && ct_exists "$CT"; }; }
ct_env()    { docker inspect "$1" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n "s/^$2=//p" | head -n1; }
label_of()  { docker inspect "$1" --format "{{index .Config.Labels \"$2\"}}" 2>/dev/null; }
version_of() { docker inspect "$1" --format '{{index .Config.Labels "shadowbox.github.release"}}' 2>/dev/null; }

# Строка для Outline Manager
api_json() {
    local url sha
    url=$(sed -n 's/^apiUrl://p' "$ACCESS_FILE" 2>/dev/null | tail -n1)
    sha=$(sed -n 's/^certSha256://p' "$ACCESS_FILE" 2>/dev/null | tail -n1)
    if [[ -n "$url" && -n "$sha" ]]; then
        echo "{\"apiUrl\":\"$url\",\"certSha256\":\"$sha\"}"
    else
        sed -n '1{/^{"apiUrl"/p}' "$OLD_CONFIG" 2>/dev/null
    fi
}

api_port() { api_json | sed -nE 's#.*"apiUrl":"https://.*:([0-9]+)/[^/"]*".*#\1#p'; }

# Порты всех ключей (обычно один на всех)
key_ports() {
    {
        grep -ohE '"port": *[0-9]+' "$STATE_DIR/shadowbox_config.json" 2>/dev/null
        grep -ohE '"portForNewAccessKeys": *[0-9]+' "$STATE_DIR/shadowbox_server_config.json" 2>/dev/null
        sed -n '3p' "$OLD_CONFIG" 2>/dev/null
    } | grep -oE '[0-9]+' | sort -un
}

# Ждёт, пока сервер ответит на запрос управления
wait_healthy() {
    local port prefix i
    port=$(ct_env "$CT" SB_API_PORT); prefix=$(ct_env "$CT" SB_API_PREFIX)
    for (( i = 0; i < 60; i++ )); do
        fetch -k --retry 0 --max-time 5 "https://localhost:${port}/${prefix}/server" &>/dev/null \
            && docker exec "$CT" pgrep -f outline-ss-server &>/dev/null && return 0
        sleep 2
    done
    return 1
}

# ---------------------------------------------------------------- порты

ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; }

ipt_save() {
    if command -v netfilter-persistent >/dev/null; then netfilter-persistent save &>/dev/null
    elif [[ -d /etc/iptables ]]; then iptables-save > /etc/iptables/rules.v4
    else warn "Правила iptables сохранить нечем: после перезагрузки сервера порты придётся открыть заново."
    fi
}

port_open() {   # port_open порт tcp|udp
    local n
    if ufw_active; then
        ufw allow "$1/$2" >/dev/null
    elif command -v iptables >/dev/null && ! iptables -C INPUT -p "$2" --dport "$1" -j ACCEPT 2>/dev/null; then
        # Правило должно стоять выше запрещающего (в образах Oracle это REJECT)
        n=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
        if [[ -n "$n" ]]; then iptables -I INPUT "$n" -p "$2" --dport "$1" -j ACCEPT
        else iptables -A INPUT -p "$2" --dport "$1" -j ACCEPT; fi
        IPT_CHANGED=1
    fi
}

port_close() {  # правило не трогаем, если порт уже слушает другая программа
    local f=-lnt; [[ "$2" == udp ]] && f=-lnu
    if ss -H $f "sport = :$1" 2>/dev/null | grep -q .; then
        echo "   Порт $1/$2 занят другой программой, правило оставлено."
        return
    fi
    command -v ufw >/dev/null && ufw --force delete allow "$1/$2" &>/dev/null
    while command -v iptables >/dev/null && iptables -C INPUT -p "$2" --dport "$1" -j ACCEPT 2>/dev/null; do
        iptables -D INPUT -p "$2" --dport "$1" -j ACCEPT || break
        IPT_CHANGED=1
    done
}

open_ports() {
    local p ap; ap=$(api_port); IPT_CHANGED=0
    [[ -n "$ap" ]] && port_open "$ap" tcp
    for p in $(key_ports); do port_open "$p" tcp; port_open "$p" udp; done
    (( IPT_CHANGED )) && ipt_save
    echo ""
    warn "Откройте эти порты и в консоли Oracle, иначе подключиться не получится:"
    echo "   • ${ap:-?} TCP (управление через Outline Manager)"
    for p in $(key_ports); do echo "   • $p TCP и $p UDP (подключение к VPN)"; done
    echo "   Куда зайти: cloud.oracle.com → Networking → Virtual cloud networks → ваша сеть →"
    echo "   Security → Security List → Add Ingress Rules. Source CIDR: 0.0.0.0/0,"
    echo "   Destination Port Range: номер порта. Для каждой строки выше своё правило."
}

# ---------------------------------------------------------------- образ

# Достаёт из файла официального репозитория первое совпадение: field "текст" 'regex с одной группой'
field() { sed -nE "s#.*$2.*#\1#p" <<< "$1" | head -n1; }

download_checked() {   # download_checked ссылка файл sha256
    fetch "$1" -o "$2" && echo "$3  $2" | sha256sum -c --status && return 0
    err "Не скачался или не прошёл проверку контрольной суммы файл: $1"
    return 1
}

# Собирает ARM64-образ из официальных частей:
#   код сервера (JavaScript, одинаков для всех процессоров) из официального образа,
#   outline-ss-server и Prometheus для ARM64 из официальных релизов на GitHub,
#   основа node (ARM64) та, что указана в официальном репозитории для этой же версии.
build_arm_image() {
    local ver digest tag tp tf mod node prom prom_sha ss_ver ss_sha ss_file tmp root rc=1
    ver=$(version_of "$OFFICIAL_IMAGE")
    [[ -n "$ver" ]] || { err "Не удалось узнать версию официального образа."; return 1; }
    digest=$(docker image inspect "$OFFICIAL_IMAGE" --format '{{index .RepoDigests 0}}' 2>/dev/null); digest="${digest#*@}"
    if [[ -n "$digest" && "$(label_of "$ARM_IMAGE" outline.official.digest)" == "$digest" ]]; then
        echo "Образ версии $ver уже собран."
        return 0
    fi
    echo "Сборка образа Outline $ver для ARM64..."
    tag="server-v$ver"
    tp=$(fetch "$RAW/$tag/third_party/Taskfile.yml") && tf=$(fetch "$RAW/$tag/src/shadowbox/Taskfile.yml") \
        && mod=$(fetch "$RAW/$tag/go.mod") || { err "Не скачались сведения о версии $ver с GitHub."; return 1; }
    prom=$(field "$tp" "VERSION: '([0-9.]+)'")
    prom_sha=$(field "$tp" '"linux/arm64" +"([0-9a-f]{64})"')
    node=$(field "$tf" '"arm64" +"(node@sha256:[0-9a-f]{64})"')
    ss_ver=$(field "$mod" 'outline-ss-server v([0-9][^ ]*)')
    if [[ -z "$prom" || -z "$prom_sha" || -z "$node" || -z "$ss_ver" ]]; then
        err "В официальном репозитории изменился формат файлов, скрипт нужно обновить (версия $ver)."
        return 1
    fi
    ss_file="outline-ss-server_${ss_ver}_linux_arm64.tar.gz"
    ss_sha=$(fetch "$GH/Jigsaw-Code/outline-ss-server/releases/download/v${ss_ver}/checksums.txt" | awk -v f="$ss_file" '$2==f {print $1}')
    [[ -n "$ss_sha" ]] || { err "Нет контрольной суммы для $ss_file."; return 1; }

    WORK=$(mktemp -d); root="$WORK/root"; tmp="outline-extract-$$"
    mkdir -p "$root/opt" "$root/etc/periodic/weekly" "$root/var/lib"
    if download_checked "$GH/Jigsaw-Code/outline-ss-server/releases/download/v${ss_ver}/${ss_file}" "$WORK/ss.tgz" "$ss_sha" \
        && download_checked "$GH/prometheus/prometheus/releases/download/v${prom}/prometheus-${prom}.linux-arm64.tar.gz" "$WORK/prom.tgz" "$prom_sha" \
        && docker create --platform linux/amd64 --name "$tmp" "$OFFICIAL_IMAGE" >/dev/null \
        && docker cp -q "$tmp:/opt/outline-server" "$root/opt/" \
        && docker cp -q "$tmp:/cmd.sh" "$root/cmd.sh" \
        && docker cp -q "$tmp:/etc/periodic/weekly/update_mmdb.sh" "$root/etc/periodic/weekly/" \
        && docker cp -q "$tmp:/var/lib/libmaxminddb" "$root/var/lib/" \
        && tar -xzf "$WORK/ss.tgz" -C "$root/opt/outline-server/bin" outline-ss-server \
        && tar -xzf "$WORK/prom.tgz" -C "$root/opt/outline-server/bin" --strip-components=1 "prometheus-${prom}.linux-arm64/prometheus"
    then
        chown -R root:root "$root"
        cat > "$WORK/Dockerfile" <<DOCKER
FROM $node
LABEL shadowbox.github.release=$ver outline.official.digest=$digest
STOPSIGNAL SIGKILL
RUN apk upgrade --no-cache && apk add --no-cache --upgrade coreutils curl
COPY root/ /
WORKDIR /opt/outline-server
CMD ["/cmd.sh"]
DOCKER
        docker build "${QUIET[@]}" --platform linux/arm64 -t "$ARM_IMAGE" "$WORK" && rc=0
    fi
    docker rm -f "$tmp" &>/dev/null
    rm -rf "$WORK"; WORK=""
    (( rc )) && err "Собрать образ не получилось."
    return $rc
}

# Скачивает свежий официальный образ; на Ampere собирает из него ARM64-вариант
prepare_image() {
    local rc
    echo "Загрузка официального образа Outline..."
    docker pull "${QUIET[@]}" --platform linux/amd64 "$OFFICIAL_IMAGE" || { err "Образ не скачался."; return 1; }
    (( ARM )) || return 0
    build_arm_image; rc=$?
    docker rmi "$OFFICIAL_IMAGE" &>/dev/null     # на ARM он нужен только для сборки
    return $rc
}

# ---------------------------------------------------------------- watchtower (автообновление образа)

# Свой ли это watchtower: установщик Outline всегда запускает его с этими ключами
our_watchtower() {
    local a; a=$(docker inspect watchtower --format '{{.Config.Image}} {{join .Args " "}}' 2>/dev/null)
    [[ "$a" == *watchtower* && "$a" == *--label-enable* && "$a" == *--tlsverify* ]]
}

remove_watchtower() {
    local img
    our_watchtower || return 0
    img=$(docker inspect watchtower --format '{{.Config.Image}}')
    docker rm -f watchtower >/dev/null && docker rmi "$img" &>/dev/null
    return 0
}

start_watchtower() {
    ct_exists watchtower && return 0
    docker run -d --name watchtower --log-driver local --restart always \
        --label com.centurylinklabs.watchtower.enable=true --label com.centurylinklabs.watchtower.scope=outline \
        -v /var/run/docker.sock:/var/run/docker.sock "$WATCHTOWER_IMAGE" \
        --cleanup --label-enable --scope=outline --tlsverify --interval 3600 &>/dev/null \
        || warn "Не запустился watchtower: Outline работает, но сам обновляться не будет (обновление: пункт 5)."
}

# Скрипт запуска контейнера, как у официального установщика: write_start файл ИМЯ=значение...
write_start() {
    local f="$1" e; shift
    {
        echo '#!/bin/bash'
        echo '# Запуск контейнера Outline (создан outline_vpn.sh)'
        echo 'set -eu'
        echo "docker rm -f $CT 2>/dev/null || true"
        printf 'docker run -d --name %q --restart always --net host --log-driver local' "$CT"
        printf ' --label com.centurylinklabs.watchtower.enable=true --label com.centurylinklabs.watchtower.scope=outline'
        printf ' -v %q' "$STATE_DIR:$STATE_DIR"
        for e in "$@"; do printf ' -e %q' "$e"; done
        printf ' %q\n' "$IMAGE"
    } > "$f" && chmod 750 "$f"
}

# Прежний контейнер убирается в сторону, пока проверяется новый, и возвращается при сбое.
# --restart no: иначе после перезагрузки сервера запустились бы оба сразу.
park_old() {
    docker rm -f "${CT}-old" &>/dev/null
    docker stop "$CT" >/dev/null && docker update --restart no "$CT" >/dev/null && docker rename "$CT" "${CT}-old" && return 0
    docker update --restart always "$CT" >/dev/null; docker start "$CT" >/dev/null
    return 1
}
unpark_old() {
    docker rename "${CT}-old" "$CT" && docker update --restart always "$CT" >/dev/null && docker start "$CT" >/dev/null
}
drop_old() {
    local img; img=$(docker inspect "${CT}-old" --format '{{.Image}}' 2>/dev/null) || return 0
    docker rm -f "${CT}-old" >/dev/null
    docker rmi "$img" &>/dev/null
    return 0
}

# ---------------------------------------------------------------- ночное задание

conf_get() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -n1; }

# conf_set UPDATE|BACKUP 1|0 : запоминает выбор и включает или выключает таймер
conf_set() {
    local rest; rest=$(grep -v "^$1=" "$CONF" 2>/dev/null)
    printf '%s\n' ${rest:+"$rest"} "$1=$2" > "$CONF"
    if ! grep -q '=1$' "$CONF"; then
        systemctl disable --now "$UNIT.timer" &>/dev/null
        return 0
    fi
    if [[ "$SCRIPT_PATH" != "$SELF" ]]; then
        install -m 755 "$SCRIPT_PATH" "$SELF" || { err "Не удалось сохранить $SELF"; return 1; }
    fi
    cat > "$UNIT_DIR/$UNIT.service" <<UNITEOF
[Unit]
Description=Outline VPN: ночное обновление и копия ключей
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=$SELF --nightly
StandardOutput=append:$LOG
StandardError=append:$LOG
TimeoutStartSec=35min
UNITEOF
    # 3:20: до обновления системы с перезагрузкой, которое server_setup.sh ставит на 4:00
    cat > "$UNIT_DIR/$UNIT.timer" <<UNITEOF
[Unit]
Description=Outline VPN: каждую ночь

[Timer]
OnCalendar=*-*-* 03:20:00

[Install]
WantedBy=timers.target
UNITEOF
    chmod 644 "$UNIT_DIR/$UNIT.service" "$UNIT_DIR/$UNIT.timer"
    systemctl daemon-reload
    systemctl enable --now "$UNIT.timer" &>/dev/null || { err "Не включился таймер $UNIT.timer"; return 1; }
}

# На Ampere автообновление включается само, если его не выключали
default_autoupdate() {
    (( ARM )) && [[ -z "$(conf_get UPDATE)" ]] || return 0
    conf_set UPDATE 1 && echo "Автообновление включено: каждую ночь в 3:20. Выключить: пункт 6."
}

nightly() {
    local rc=0 cur new
    AUTO=1; QUIET=(-q); RED=""; GREEN=""; YELLOW=""; NC=""
    [[ $(stat -c %s "$LOG" 2>/dev/null || echo 0) -gt 200000 ]] && { tail -n 200 "$LOG" > "$LOG.tmp"; cat "$LOG.tmp" > "$LOG"; rm -f "$LOG.tmp"; }
    echo "--- $(date '+%F %T')"
    installed || { echo "Outline не установлен."; return 0; }
    if [[ "$(conf_get BACKUP)" == 1 ]]; then backup_gdrive || rc=1; fi      # копия до обновления
    if (( ARM )) && [[ "$(conf_get UPDATE)" == 1 ]]; then
        # Сравниваем отпечаток официального образа, чтобы не скачивать его каждую ночь
        new=$(fetch -I -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json' \
            https://quay.io/v2/outline/shadowbox/manifests/stable | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:" {print $2}')
        cur=$(label_of "$CT" outline.official.digest)
        if [[ -z "$new" ]]; then
            err "Не удалось узнать последнюю версию (нет связи с quay.io)."; rc=1
        elif [[ "$new" == "$cur" ]]; then
            echo "Обновление: уже последняя версия $(version_of "$CT")."
        elif ct_exists "$CT" && [[ "$(docker inspect "$CT" --format '{{.State.Running}}')" != true ]]; then
            echo "Обновление: контейнер остановлен вручную, пропускаю."
        else
            update_outline || rc=1
        fi
    fi
    return $rc
}

toggle_autoupdate() {
    if (( ! ARM )); then
        echo "На этом сервере Outline обновляет watchtower: проверяет новую версию каждый час."
        return
    fi
    if [[ "$(conf_get UPDATE)" == 1 ]]; then
        conf_set UPDATE 0 && echo "Автообновление выключено. Обновлять вручную: пункт 5."
    else
        installed || { err "Сначала установите Outline (пункт 1)."; return; }
        conf_set UPDATE 1 && echo -e "${GREEN}✅ Автообновление включено: каждую ночь в 3:20 по времени сервера.${NC} Журнал: $LOG"
    fi
}

# ---------------------------------------------------------------- пункты меню

install_docker() {
    if ! command -v docker >/dev/null; then
        echo "Установка Docker..."
        fetch https://get.docker.com/ | sh || { err "Docker не установился."; return 1; }
    fi
    docker info &>/dev/null || systemctl enable --now docker &>/dev/null
    docker info &>/dev/null || { err "Docker не запущен. Посмотрите: systemctl status docker"; return 1; }
}

install_outline() {
    local log inst
    if installed; then
        warn "Outline уже установлен. Повторная установка сменила бы адрес управления."
        echo "   Обновить с сохранением ключей: пункт 5. Начать с нуля: сначала пункт 2 (удаление)."
        echo "   Перенести ключи с другого сервера: пункт 7."
        return
    fi
    if ! command -v curl >/dev/null || ! command -v openssl >/dev/null; then
        apt-get update && apt-get install -y curl openssl || { err "Не удалось установить curl и openssl."; return; }
    fi
    install_docker && prepare_image || return

    echo "Установка Outline VPN (до нескольких минут)..."
    inst=$(fetch "$INSTALLER_URL") && [[ "$inst" == '#!'* ]] || { err "Не скачался официальный установщик Outline."; return; }
    log=$(mktemp)
    # Ответ «n» нужен на вопрос о замене чужого контейнера watchtower. timeout: установщик ждёт запуска сервера бесконечно.
    if ! SB_IMAGE="$IMAGE" timeout 600 bash -c "$inst" install_server.sh < <(yes n 2>/dev/null) &> "$log" || [[ -z "$(api_json)" ]]; then
        err "Установка не удалась. Последние строки журнала установки:"
        tail -n 25 "$log"
        docker logs --tail 15 "$CT" 2>&1
        echo ""
        echo "Полный журнал: $log. Перед новой попыткой выберите пункт 2 (удаление)."
        return
    fi
    rm -f "$log"
    # Локально собранный образ watchtower обновить не может, на Ampere он не нужен
    (( ARM )) && remove_watchtower

    echo ""
    echo -e "${GREEN}✅ Outline $(version_of "$CT") установлен.${NC}"
    open_ports
    show_api_url
    default_autoupdate
    echo "Сохраните копию ключей: пункт 7."
}

update_outline() {   # 0 = обновлено или уже последняя версия
    local old_ver new_ver f v e envs=() script="$STATE_DIR/start_container.sh"
    if ! command -v docker >/dev/null || ! ct_exists "$CT" || [[ ! -d "$STATE_DIR" ]]; then
        # Прошлое обновление прервали на полпути: возвращаем прежний контейнер
        if command -v docker >/dev/null && ct_exists "${CT}-old" && [[ -d "$STATE_DIR" ]] && unpark_old; then
            warn "Прошлое обновление было прервано, прежний контейнер возвращён."
        else
            err "Outline не установлен (пункт 1)."; return 1
        fi
    fi
    old_ver=$(version_of "$CT"); [[ -n "$old_ver" ]] || old_ver="старая сборка"
    prepare_image || return 1
    new_ver=$(version_of "$IMAGE")
    if [[ "$(docker inspect "$CT" --format '{{.Image}}')" == "$(docker image inspect "$IMAGE" --format '{{.Id}}')" ]]; then
        echo -e "${GREEN}✅ Уже стоит последняя версия: $new_ver.${NC}"
        (( AUTO )) || default_autoupdate
        return 0
    fi
    echo "Обновление: $old_ver → $new_ver. Ключи и адрес управления сохраняются, VPN прервётся на несколько секунд."

    # Новый контейнер получает все SB_* настройки прежнего
    for v in SB_STATE_DIR SB_API_PORT SB_API_PREFIX SB_CERTIFICATE_FILE SB_PRIVATE_KEY_FILE SB_METRICS_URL SB_DEFAULT_SERVER_NAME; do
        e=$(ct_env "$CT" "$v"); [[ -n "$e" ]] && envs+=("$v=$e")
    done
    write_start "$script.new" "${envs[@]}" || { err "Не записался $script.new"; return 1; }
    park_old || { err "Не удалось остановить прежний контейнер."; return 1; }
    # Копия ключей и настроек на случай отката
    for f in shadowbox_config.json shadowbox_server_config.json; do cp -p "$STATE_DIR/$f" "$STATE_DIR/$f.bak" 2>/dev/null; done
    if bash "$script.new" >/dev/null && wait_healthy; then
        mv "$script.new" "$script"
        drop_old
        if (( ARM )); then
            remove_watchtower
        elif our_watchtower && [[ "$(docker inspect watchtower --format '{{.Config.Image}}')" == containrrr/* ]]; then
            # Прежний образ containrrr/watchtower заброшен, Outline перешёл на nickfedor/watchtower
            remove_watchtower
            start_watchtower
        fi
        echo -e "${GREEN}✅ Outline обновлён: $new_ver. Ключи прежние, ничего менять не нужно.${NC}"
        (( AUTO )) || default_autoupdate
        return 0
    fi
    err "Новая версия не запустилась, возвращаю прежнюю. Журнал новой версии:"
    docker logs --tail 15 "$CT" 2>&1
    docker rm -f "$CT" &>/dev/null; rm -f "$script.new"
    for f in shadowbox_config.json shadowbox_server_config.json; do
        [[ -f "$STATE_DIR/$f.bak" ]] && cp -p "$STATE_DIR/$f.bak" "$STATE_DIR/$f"
    done
    if unpark_old && wait_healthy; then
        echo "Прежняя версия снова работает, ключи на месте."
    else
        err "Прежняя версия не отвечает. Пришлите вывод команды: docker logs --tail 50 $CT"
    fi
    return 1
}

show_api_url() {
    local j; j=$(api_json)
    if [[ -z "$j" ]]; then
        err "Строка недоступна. Сначала установите Outline VPN (пункт 1)."
        return
    fi
    echo ""
    echo "Строка для Outline Manager (Добавить сервер → «Настройте Outline где угодно» → второе поле):"
    echo ""
    echo -e "${GREEN}${j}${NC}"
    echo ""
    echo "Никому её не показывайте: она даёт полное управление сервером."
}

generate_invite_link() {
    local key enc="" c i
    read -rp "Вставьте ключ доступа (начинается с ss://): " key
    key="${key//[[:space:]]/}"
    if [[ "$key" != ss://* && "$key" != ssconf://* ]]; then
        warn "Это не ключ Outline: он должен начинаться с ss://. Скопируйте его в Outline Manager."
        return
    fi
    for (( i = 0; i < ${#key}; i++ )); do      # кодируем для адреса, как это делает Outline
        c="${key:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) enc+="$c" ;;
            *) enc+=$(printf '%s' "$c" | od -An -tx1 | tr -d '\n' | tr 'a-f ' 'A-F%') ;;
        esac
    done
    echo ""
    echo "✅ Ссылка-приглашение:"
    echo ""
    echo -e "${GREEN}https://s3.amazonaws.com/outline-vpn/invite.html#/ru/invite/${enc}${NC}"
}

# ---------------------------------------------------------------- копия ключей

valid_ip() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

get_ip() {  # публичный IPv4: метаданные Oracle, затем сайты
    local ip u
    ip=$(curl -s -m 3 -H "Authorization: Bearer Oracle" http://169.254.169.254/opc/v2/vnics/ 2>/dev/null \
        | grep -oE '"publicIp" *: *"[0-9.]+"' | head -n1 | grep -oE '[0-9.]{7,15}')
    valid_ip "$ip" && { echo "$ip"; return 0; }
    for u in https://icanhazip.com/ https://ipinfo.io/ip; do
        ip=$(curl -4 -fsS -m 8 "$u" 2>/dev/null | tr -d '[:space:]')
        valid_ip "$ip" && { echo "$ip"; return 0; }
    done
    return 1
}

url_host()   { sed -nE 's#^apiUrl:https://([^:/]+):[0-9]+/.*#\1#p' "$1/access.txt" | tail -n1; }
url_port()   { sed -nE 's#^apiUrl:https://[^:/]+:([0-9]+)/.*#\1#p' "$1/access.txt" | tail -n1; }
url_prefix() { sed -nE 's#^apiUrl:https://[^:/]+:[0-9]+/([A-Za-z0-9_-]+)$#\1#p' "$1/access.txt" | tail -n1; }

# Собирает файлы копии в папку
collect_state() {
    local f
    for f in "${STATE_FILES[@]}"; do cp "$STATE_DIR/$f" "$1/" || return 1; done
    api_json | sed -E 's/.*"apiUrl":"([^"]+)","certSha256":"([^"]+)".*/apiUrl:\1\ncertSha256:\2/' > "$1/access.txt"
}

# Целая ли копия: все файлы на месте, JSON читается, сертификат подходит к ключу и к адресу управления
state_ok() {
    local d="$1" f sha
    for f in "${STATE_FILES[@]}" access.txt; do [[ -f "$d/$f" && ! -L "$d/$f" && -s "$d/$f" ]] || return 1; done
    python3 -c 'import json,sys
assert isinstance(json.load(open(sys.argv[1]))["accessKeys"], list)
json.load(open(sys.argv[2]))' "$d/shadowbox_config.json" "$d/shadowbox_server_config.json" 2>/dev/null || return 1
    [[ -n "$(url_host "$d")" && -n "$(url_port "$d")" && -n "$(url_prefix "$d")" ]] || return 1
    sha=$(openssl x509 -in "$d/shadowbox-selfsigned.crt" -noout -sha256 -fingerprint 2>/dev/null | sed 's/.*=//; s/://g')
    [[ -n "$sha" && "$sha" == "$(sed -n 's/^certSha256://p' "$d/access.txt" | tail -n1)" ]] || return 1
    [[ "$(openssl x509 -in "$d/shadowbox-selfsigned.crt" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in "$d/shadowbox-selfsigned.key" -pubout 2>/dev/null)" ]]
}

keys_count() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["accessKeys"]))' "$1/shadowbox_config.json" 2>/dev/null; }

# Готовит архив: TMP/ARC_NAME. В имени адрес сервера, дата и отпечаток содержимого (по нему видно, что копия уже есть)
make_archive() {
    [[ -d "$STATE_DIR" ]] || { err "Outline не установлен, копировать нечего."; return 1; }
    rm -rf ${TMP:+"$TMP"}; TMP=$(mktemp -d) && mkdir "$TMP/s" || return 1
    if ! collect_state "$TMP/s" || ! state_ok "$TMP/s"; then
        err "Файлы Outline в $STATE_DIR неполные или повреждены, копия не сделана."
        return 1
    fi
    ARC_HOST=$(url_host "$TMP/s")
    ARC_NAME="outline_${ARC_HOST}_$(date +%F_%H-%M-%S)_$(cd "$TMP/s" && cat "${STATE_FILES[@]}" access.txt | sha256sum | cut -c1-8).tar.gz"
    ( umask 077; tar -czf "$TMP/$ARC_NAME" -C "$TMP/s" "${STATE_FILES[@]}" access.txt ) || { err "Не удалось записать архив."; return 1; }
}

backup_file() {
    local home
    make_archive || return 1
    home=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6); [[ -d "$home" ]] || home=/root
    install -m 600 ${SUDO_USER:+-o "$SUDO_USER"} "$TMP/$ARC_NAME" "$home/" || { err "Не удалось записать копию в $home."; return 1; }
    echo -e "${GREEN}✅ Копия сохранена: $home/$ARC_NAME${NC}"
    echo "Скачайте её себе (SFTP в Termius или WinSCP): если сервер пропадёт, файл на нём пропадёт тоже."
    warn "Внутри все ключи и управление сервером: никому файл не отправляйте."
}

gdrive_configured() { command -v rclone >/dev/null && rclone listremotes 2>/dev/null | grep -qx "$REMOTE:"; }

gdrive_ready() {  # подключает Google Диск, если он ещё не подключён (так же, как в rustdesk.sh)
    local token a cfg_dir="$HOME/.config/rclone"
    if ! gdrive_configured && (( AUTO )); then err "Google Диск не подключён (пункт 7)."; return 1; fi
    if ! command -v rclone >/dev/null; then
        echo "Ставлю rclone (работа с Google Диском)..."
        command -v unzip >/dev/null || { apt-get update && apt-get install -y unzip; } >/dev/null 2>&1
        fetch https://rclone.org/install.sh | bash >/dev/null 2>&1
        command -v rclone >/dev/null || { err "Не удалось поставить rclone."; return 1; }
    fi
    if ! gdrive_configured; then
        read -rp "Google Диск ещё не подключён. Подключить сейчас? [Y/n, Enter = Y (да)]: " a || return 1
        [[ -z "$a" || "$a" == [yYдД] ]] || { echo "Отменено."; return 1; }
        echo "Сервер без браузера, поэтому вход в Google делается один раз на компьютере:"
        echo "  1. Скачайте rclone для своего компьютера: https://rclone.org/downloads/"
        echo "  2. Распакуйте архив и откройте терминал в этой папке."
        echo '  3. Выполните команду. Windows (PowerShell): .\rclone authorize "drive"   macOS/Linux: ./rclone authorize "drive"'
        echo "  4. В браузере войдите в Google-аккаунт и разрешите доступ (появится «Success!»)."
        echo "  5. В терминале между «Paste the following...» и «<---End paste» появится строка от { до }. Скопируйте её."
        read -rp "Вставьте строку целиком: " token || return 1
        if [[ "$token" != \{*access_token*\} ]]; then
            err 'Это не похоже на токен (нужна строка вида {"access_token":"..."}). Ничего не изменено.'
            return 1
        fi
        mkdir -p "$cfg_dir"
        ( umask 077; printf '\n[%s]\ntype = drive\ntoken = %s\n' "$REMOTE" "$token" >> "$cfg_dir/rclone.conf" )
        chmod 600 "$cfg_dir/rclone.conf"
        if ! rclone lsd "$REMOTE:" >/dev/null 2>&1; then
            rclone config delete "$REMOTE" >/dev/null 2>&1
            err "Google Диск не принял токен. Получите новый и повторите."
            return 1
        fi
        echo -e "${GREEN}Google Диск подключён.${NC}"
    fi
    if ! rclone lsd "$REMOTE:" >/dev/null 2>&1; then
        err "Google Диск не отвечает: нет связи или устарел токен."
        echo "Если повторяется, удалите подключение командой: sudo rclone config delete $REMOTE"
        echo "и зайдите сюда снова. Подключение общее с копиями Minecraft, AdGuard Home и RustDesk."
        return 1
    fi
}

# Копии на Диске, сверху самая новая (дата стоит после адреса, поэтому сортируем по ней)
gdrive_list() {
    rclone lsf "$REMOTE:$REMOTE_DIR/" --files-only 2>/dev/null \
        | grep -E '^outline_[A-Za-z0-9.-]+_[0-9]{4}(-[0-9]{2}){2}_[0-9]{2}(-[0-9]{2}){2}_[0-9a-f]{8}\.tar\.gz$' | sort -t_ -k3,4r
}

backup_gdrive() {
    local f a mine
    make_archive && gdrive_ready || return 1
    # Сравниваем с последней копией этого сервера: если ничего не менялось, новая не нужна
    f=$(gdrive_list | grep -F "outline_${ARC_HOST}_" | head -n1)
    if [[ "${f##*_}" == "${ARC_NAME##*_}" ]]; then
        echo -e "${GREEN}Копия на Google Диске свежая, ключи не менялись: $REMOTE_DIR/$f${NC}"
    else
        if ! rclone copyto "$TMP/$ARC_NAME" "$REMOTE:$REMOTE_DIR/$ARC_NAME" || ! gdrive_list | grep -qxF "$ARC_NAME"; then
            err "Не удалось загрузить копию на Google Диск."; return 1
        fi
        echo -e "${GREEN}✅ Копия на Google Диске: $REMOTE_DIR/$ARC_NAME${NC}"
        mapfile -t mine < <(gdrive_list | grep -F "outline_${ARC_HOST}_" | tail -n +$((KEEP + 1)))
        for f in "${mine[@]}"; do rclone deletefile "$REMOTE:$REMOTE_DIR/$f" 2>/dev/null; done
    fi
    (( AUTO )) && return 0
    warn "Внутри все ключи и управление сервером: не открывайте доступ к этой папке другим."
    if [[ -z "$(conf_get BACKUP)" ]]; then
        read -rp "Делать такую копию каждую ночь, если ключи изменились? [Y/n, Enter = Y (да)]: " a || return 0
        if [[ -z "$a" || "$a" == [yYдД] ]]; then conf_set BACKUP 1 && echo "Включено: каждую ночь в 3:20."; else conf_set BACKUP 0; fi
    fi
    return 0
}

toggle_backup() {
    if [[ "$(conf_get BACKUP)" == 1 ]]; then
        conf_set BACKUP 0 && echo "Ночная копия выключена."
    else
        gdrive_ready && conf_set BACKUP 1 && echo -e "${GREEN}✅ Ночная копия включена: в 3:20, если ключи изменились.${NC} Журнал: $LOG"
    fi
}

restore_state() {   # restore_state архив
    local d a ip host new_host key_host saved="" ap="" kp="" p had=0
    d="$(mktemp -d)" || return 1
    rm -rf ${TMP:+"$TMP"}; TMP="$d"         # удалится при выходе
    for p in curl openssl python3; do
        command -v "$p" >/dev/null || { apt-get update && apt-get install -y curl openssl python3; } || return 1
    done
    tar -xzf "$1" -C "$d" --no-same-owner --no-same-permissions "${STATE_FILES[@]}" access.txt 2>/dev/null
    state_ok "$d" || { err "В этом файле нет целой копии Outline. Ничего не изменено."; return 1; }
    host=$(url_host "$d")
    echo "В копии: сервер $host, ключей: $(keys_count "$d")."
    if [[ -d "$STATE_DIR" ]]; then
        warn "Outline уже установлен на этом сервере. Его ключи ($(keys_count "$STATE_DIR")) перестанут работать, вместо них будут ключи из копии."
        read -rp "Заменить? [y/N, Enter = N (нет)]: " a
        [[ "$a" == [yYдД] ]] || { echo "Ничего не изменено."; return 1; }
    fi

    # Прежний IP на новом сервере не подойдёт, домен оставляем
    key_host=$(sed -nE 's/.*"hostname": *"([^"]*)".*/\1/p' "$d/shadowbox_server_config.json" | head -n1)
    new_host="$host"
    if valid_ip "$host" || valid_ip "$key_host"; then
        ip=$(get_ip) || { err "Не удалось узнать IP этого сервера. Ничего не изменено."; return 1; }
        valid_ip "$host" && new_host="$ip"
        valid_ip "$key_host" && sed -i -E "s/\"hostname\": *\"[^\"]*\"/\"hostname\":\"$ip\"/" "$d/shadowbox_server_config.json"
        sed -i -E "s#^apiUrl:https://[^:/]+:#apiUrl:https://${new_host}:#" "$d/access.txt"
    fi
    install_docker && prepare_image || return 1

    if [[ -d "$STATE_DIR" ]]; then
        ap=$(api_port); kp=$(key_ports)
        if ct_exists "$CT"; then park_old || { err "Не удалось остановить прежний контейнер."; return 1; }; had=1; fi
        saved="$OUTLINE_DIR/before-restore-$(date +%F_%H-%M-%S)"
        mkdir -m 700 "$saved" && mv "$STATE_DIR" "$saved/" || { err "Не удалось отложить прежние файлы."; (( had )) && unpark_old; return 1; }
        [[ -f "$ACCESS_FILE" ]] && cp -p "$ACCESS_FILE" "$saved/"
    fi
    mkdir -p "$STATE_DIR" && chmod 770 "$OUTLINE_DIR" "$STATE_DIR"
    for p in "${STATE_FILES[@]}"; do install -m 600 "$d/$p" "$STATE_DIR/$p"; done
    install -m 600 "$d/access.txt" "$ACCESS_FILE"
    write_start "$STATE_DIR/start_container.sh" "SB_STATE_DIR=$STATE_DIR" "SB_API_PORT=$(url_port "$d")" "SB_API_PREFIX=$(url_prefix "$d")" \
        "SB_CERTIFICATE_FILE=$STATE_DIR/shadowbox-selfsigned.crt" "SB_PRIVATE_KEY_FILE=$STATE_DIR/shadowbox-selfsigned.key"

    echo "Запуск Outline с ключами из копии..."
    if ! bash "$STATE_DIR/start_container.sh" >/dev/null || ! wait_healthy; then
        err "С копией Outline не запустился. Журнал:"
        docker logs --tail 15 "$CT" 2>&1
        docker rm -f "$CT" &>/dev/null
        rm -rf "$STATE_DIR"; rm -f "$ACCESS_FILE"
        if [[ -n "$saved" ]]; then
            mv "$saved/persisted-state" "$STATE_DIR"; [[ -f "$saved/access.txt" ]] && mv "$saved/access.txt" "$ACCESS_FILE"
            rmdir "$saved"
            (( had )) && unpark_old && wait_healthy && echo "Прежний Outline снова работает."
        fi
        return 1
    fi
    drop_old
    (( ARM )) || start_watchtower
    # Порты прежней установки, которые больше не нужны
    IPT_CHANGED=0
    [[ -n "$ap" && "$ap" != "$(api_port)" ]] && port_close "$ap" tcp
    for p in $kp; do key_ports | grep -qx "$p" || { port_close "$p" tcp; port_close "$p" udp; }; done
    (( IPT_CHANGED )) && ipt_save

    echo ""
    echo -e "${GREEN}✅ Outline $(version_of "$CT") работает с ключами из копии: $(keys_count "$STATE_DIR").${NC}"
    [[ -n "$saved" ]] && echo "Прежние ключи этого сервера отложены в $saved"
    open_ports
    if [[ "$new_host" != "$host" ]]; then
        echo ""
        warn "IP сервера изменился: $host → $new_host. Что сделать:"
        echo "   • в Outline Manager удалить старый сервер и добавить его по строке ниже;"
        valid_ip "$key_host" && echo "   • раздать ключи заново (Outline Manager → «Поделитесь доступом» у каждого ключа): в прежних ссылках ss:// старый IP."
        echo "   Чтобы в следующий раз ключи не менять: Outline Manager → Настройки → «Имя хоста», укажите свой домен."
    elif ! valid_ip "$host"; then
        echo "   Не забудьте направить домен $host на IP этого сервера."
    fi
    show_api_url
    default_autoupdate
}

restore_file() {
    local f
    read -rp "Полный путь к файлу копии на этом сервере [Enter = отмена]: " f || return 1
    [[ -n "$f" ]] || { echo "Отменено."; return 1; }
    [[ -f "$f" ]] || { err "Файл не найден: $f"; return 1; }
    restore_state "$f"
}

restore_gdrive() {
    local list i pick arc rc
    gdrive_ready || return 1
    mapfile -t list < <(gdrive_list)
    (( ${#list[@]} )) || { echo "На Google Диске (папка $REMOTE_DIR) копий нет."; return 1; }
    echo "Копии на Google Диске, сверху самая новая:"
    for i in "${!list[@]}"; do echo "  $((i + 1)). ${list[$i]}"; done
    read -rp "Номер копии [Enter = 1 (самая новая), 0 = отмена]: " pick || return 1
    pick="${pick:-1}"
    if ! [[ "$pick" =~ ^[1-9][0-9]{0,3}$ ]] || (( pick > ${#list[@]} )); then echo "Отменено."; return 1; fi
    arc=$(mktemp) || return 1
    if rclone copyto "$REMOTE:$REMOTE_DIR/${list[$((pick - 1))]}" "$arc"; then
        restore_state "$arc"; rc=$?
    else
        err "Не удалось скачать копию с Google Диска."; rc=1
    fi
    rm -f "$arc"
    return $rc
}

backup_menu() {
    local c
    echo ""
    echo "Копия Outline: ключи, лимиты, сертификат и адрес управления. Статистика трафика не копируется."
    echo "1. Сохранить копию на Google Диск"
    echo "2. Сохранить копию в файл"
    echo "3. Восстановить с Google Диска"
    echo "4. Восстановить из файла"
    if [[ "$(conf_get BACKUP)" == 1 ]]; then echo "5. Ночная копия на Google Диск: включена (выключить)"
    else echo "5. Ночная копия на Google Диск: выключена (включить)"; fi
    read -rp "Пункт [Enter = отмена]: " c || return 1
    case "$c" in
        1) backup_gdrive ;;
        2) backup_file ;;
        3) restore_gdrive ;;
        4) restore_file ;;
        5) toggle_backup ;;
        "") echo "Отменено." ;;
        *) echo "⚠️ Неправильный выбор." ;;
    esac
}

uninstall_outline() {
    local a ap kp p img
    if ! installed && [[ ! -f "$OLD_CONFIG" && ! -d "$OUTLINE_DIR" ]]; then
        echo "Outline не установлен, удалять нечего."
        return
    fi
    echo "Будут удалены: сервер Outline, все ключи доступа, папка $OUTLINE_DIR и правила для портов."
    echo "Docker останется: им могут пользоваться другие программы. Копии на Google Диске тоже останутся."
    read -rp "Удалить Outline? [y/N, Enter = N (нет)]: " a
    [[ "$a" == y || "$a" == Y ]] || { echo "Ничего не удалено."; return; }

    ap=$(api_port); kp=$(key_ports)      # пока файлы ещё на месте
    if command -v docker >/dev/null; then
        if ! docker info &>/dev/null; then
            err "Docker не запущен, контейнер удалить нельзя. Запустите: systemctl start docker"
            return
        fi
        for p in "$CT" "${CT}-old"; do
            ct_exists "$p" || continue
            img=$(docker inspect "$p" --format '{{.Image}}')
            docker rm -f "$p" >/dev/null && docker rmi "$img" &>/dev/null
        done
        docker rmi "$ARM_IMAGE" "$OFFICIAL_IMAGE" &>/dev/null
        remove_watchtower
    fi
    IPT_CHANGED=0
    [[ -n "$ap" ]] && port_close "$ap" tcp
    for p in $kp; do port_close "$p" tcp; port_close "$p" udp; done
    (( IPT_CHANGED )) && ipt_save
    rm -rf "$OUTLINE_DIR"
    systemctl disable --now "$UNIT.timer" &>/dev/null
    rm -f "$OLD_CONFIG" "$CONF" "$SELF" "$LOG" "$UNIT_DIR/$UNIT.service" "$UNIT_DIR/$UNIT.timer"
    systemctl daemon-reload &>/dev/null
    echo "✅ Outline VPN удалён."
    [[ -n "$ap$kp" ]] && echo "   Не забудьте убрать правила в Security List Oracle: порты" $ap $kp
}

# Меню и ночное задание не должны работать одновременно
exec 9>"$LOCK"
if [[ "$1" == --nightly ]]; then
    flock -w 600 9 || { echo "Скрипт Outline уже запущен, пропускаю."; exit 1; }
    nightly; exit $?
fi
flock -n 9 || { err "Скрипт Outline уже запущен (в другом окне или идёт ночное обновление). Попробуйте через пару минут."; exit 1; }
# Ночное задание работает из копии скрипта: обновляем её
[[ -f "$SELF" ]] && install -m 755 "$SCRIPT_PATH" "$SELF"

while true; do
    echo ""
    echo "=============================="
    echo "   Outline VPN"
    echo "=============================="
    echo "1. Установка Outline VPN"
    echo "2. Удаление Outline VPN"
    echo "3. Генерация ссылки-приглашения на подключение"
    echo "4. Показать строку для Outline Manager (apiUrl)"
    echo "5. Обновить Outline (ключи сохраняются)"
    if (( ! ARM )); then echo "6. Автообновление: включено (watchtower)"
    elif [[ "$(conf_get UPDATE)" == 1 ]]; then echo "6. Автообновление каждую ночь: включено (выключить)"
    else echo "6. Автообновление каждую ночь: выключено (включить)"; fi
    echo "7. Копия ключей: сохранить или восстановить (Google Диск, файл)"
    echo "0. Выход"
    echo "=============================="
    read -rp "Выберите пункт [0-7]: " choice || exit 0
    case $choice in
        1) install_outline ;;
        2) uninstall_outline ;;
        3) generate_invite_link ;;
        4) show_api_url ;;
        5) update_outline ;;
        6) toggle_autoupdate ;;
        7) backup_menu ;;
        0) exit 0 ;;
        *) echo "⚠️ Неправильный выбор, введите число от 0 до 7." ;;
    esac
done
