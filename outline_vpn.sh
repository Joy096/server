#!/bin/bash
# =====================================================================
#  Outline VPN: установка, обновление и удаление сервера Outline
#  Запуск:  sudo bash outline_vpn.sh
#
#  - Micro (x86_64): официальный образ quay.io/outline/shadowbox:stable,
#    обновляется сам (контейнер watchtower).
#  - Ampere (ARM64): официального образа для ARM нет, поэтому скрипт собирает
#    его на сервере из официальных частей той же версии (см. outline_vpn.md).
#    Обновление: пункт 5 меню.
# =====================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

SCRIPT_PATH=$(realpath "$0")
WORK=""
# После завершения удаляем скрипт и временные файлы
trap 'rm -f "$SCRIPT_PATH"; [[ -n "$WORK" ]] && rm -rf "$WORK"' EXIT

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
    local ver tag tp tf mod node prom prom_sha ss_ver ss_sha ss_file tmp root rc=1
    ver=$(version_of "$OFFICIAL_IMAGE")
    [[ -n "$ver" ]] || { err "Не удалось узнать версию официального образа."; return 1; }
    if [[ "$(version_of "$ARM_IMAGE")" == "$ver" ]]; then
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
LABEL shadowbox.github.release=$ver
STOPSIGNAL SIGKILL
RUN apk upgrade --no-cache && apk add --no-cache --upgrade coreutils curl
COPY root/ /
WORKDIR /opt/outline-server
CMD ["/cmd.sh"]
DOCKER
        docker build --platform linux/arm64 -t "$ARM_IMAGE" "$WORK" && rc=0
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
    docker pull --platform linux/amd64 "$OFFICIAL_IMAGE" || { err "Образ не скачался."; return 1; }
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
    (( ARM )) && echo "На Ampere Outline сам не обновляется: раз в месяц-два выбирайте пункт 5."
}

update_outline() {
    local old_ver new_ver new_id old="${CT}-old" script="$STATE_DIR/start_container.sh" v e
    if ! command -v docker >/dev/null || ! ct_exists "$CT" || [[ ! -d "$STATE_DIR" ]]; then
        # Прошлое обновление прервали на полпути: возвращаем прежний контейнер
        if command -v docker >/dev/null && ct_exists "$old" && [[ -d "$STATE_DIR" ]]; then
            docker rename "$old" "$CT" && docker start "$CT" >/dev/null
            warn "Прошлое обновление было прервано, прежний контейнер возвращён."
        else
            err "Outline не установлен (пункт 1)."; return
        fi
    fi
    old_ver=$(version_of "$CT"); [[ -n "$old_ver" ]] || old_ver="старая сборка"
    prepare_image || return
    new_ver=$(version_of "$IMAGE")
    new_id=$(docker image inspect "$IMAGE" --format '{{.Id}}')
    if [[ "$(docker inspect "$CT" --format '{{.Image}}')" == "$new_id" ]]; then
        echo -e "${GREEN}✅ Уже стоит последняя версия: $new_ver.${NC}"
        return
    fi
    echo "Обновление: $old_ver → $new_ver. Ключи и адрес управления сохраняются, VPN прервётся на несколько секунд."

    # Скрипт запуска как у официального установщика, со всеми SB_* настройками прежнего контейнера
    {
        echo '#!/bin/bash'
        echo '# Запуск контейнера Outline (создан outline_vpn.sh)'
        echo 'set -eu'
        echo "docker rm -f $CT 2>/dev/null || true"
        printf 'docker run -d --name %q --restart always --net host --log-driver local' "$CT"
        printf ' --label com.centurylinklabs.watchtower.enable=true --label com.centurylinklabs.watchtower.scope=outline'
        printf ' -v %q' "$STATE_DIR:$STATE_DIR"
        for v in SB_STATE_DIR SB_API_PORT SB_API_PREFIX SB_CERTIFICATE_FILE SB_PRIVATE_KEY_FILE SB_METRICS_URL SB_DEFAULT_SERVER_NAME; do
            e=$(ct_env "$CT" "$v"); [[ -n "$e" ]] && printf ' -e %q' "$v=$e"
        done
        printf ' %q\n' "$IMAGE"
    } > "$script.new" && chmod 750 "$script.new" || { err "Не записался $script.new"; return; }

    docker rm -f "$old" &>/dev/null
    docker stop "$CT" >/dev/null && docker rename "$CT" "$old" || { err "Не удалось остановить прежний контейнер."; docker start "$CT" >/dev/null; return; }
    # Копия ключей и настроек на случай отката
    cp -p "$STATE_DIR/shadowbox_config.json" "$STATE_DIR/shadowbox_config.json.bak" 2>/dev/null
    cp -p "$STATE_DIR/shadowbox_server_config.json" "$STATE_DIR/shadowbox_server_config.json.bak" 2>/dev/null
    if bash "$script.new" >/dev/null && wait_healthy; then
        mv "$script.new" "$script"
        v=$(docker inspect "$old" --format '{{.Image}}')
        docker rm -f "$old" >/dev/null
        docker rmi "$v" &>/dev/null
        if (( ARM )); then
            remove_watchtower
        elif our_watchtower && [[ "$(docker inspect watchtower --format '{{.Config.Image}}')" == containrrr/* ]]; then
            # Прежний образ containrrr/watchtower заброшен, Outline перешёл на nickfedor/watchtower
            remove_watchtower
            docker run -d --name watchtower --log-driver local --restart always \
                --label com.centurylinklabs.watchtower.enable=true --label com.centurylinklabs.watchtower.scope=outline \
                -v /var/run/docker.sock:/var/run/docker.sock "$WATCHTOWER_IMAGE" \
                --cleanup --label-enable --scope=outline --tlsverify --interval 3600 >/dev/null
        fi
        echo -e "${GREEN}✅ Outline обновлён: $new_ver. Ключи прежние, ничего менять не нужно.${NC}"
    else
        err "Новая версия не запустилась, возвращаю прежнюю. Журнал новой версии:"
        docker logs --tail 15 "$CT" 2>&1
        docker rm -f "$CT" &>/dev/null; rm -f "$script.new"
        for v in shadowbox_config.json shadowbox_server_config.json; do
            [[ -f "$STATE_DIR/$v.bak" ]] && cp -p "$STATE_DIR/$v.bak" "$STATE_DIR/$v"
        done
        if docker rename "$old" "$CT" && docker start "$CT" >/dev/null && wait_healthy; then
            echo "Прежняя версия снова работает, ключи на месте."
        else
            err "Прежняя версия не отвечает. Пришлите вывод команды: docker logs --tail 50 $CT"
        fi
    fi
}

show_api_url() {
    local j; j=$(api_json)
    if [[ -z "$j" ]]; then
        err "Строка недоступна. Сначала установите Outline VPN (пункт 1)."
        return
    fi
    echo ""
    echo "Строка для Outline Manager (Добавить сервер → «Настроить Outline где угодно» → второе поле):"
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

uninstall_outline() {
    local a ap kp p img
    if ! installed && [[ ! -f "$OLD_CONFIG" && ! -d "$OUTLINE_DIR" ]]; then
        echo "Outline не установлен, удалять нечего."
        return
    fi
    echo "Будут удалены: сервер Outline, все ключи доступа, папка $OUTLINE_DIR и правила для портов."
    echo "Docker останется: им могут пользоваться другие программы."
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
    rm -f "$OLD_CONFIG"
    echo "✅ Outline VPN удалён."
    [[ -n "$ap$kp" ]] && echo "   Не забудьте убрать правила в Security List Oracle: порты" $ap $kp
}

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
    echo "6. Выход"
    echo "=============================="
    read -rp "Выберите пункт [1-6]: " choice || exit 0
    case $choice in
        1) install_outline ;;
        2) uninstall_outline ;;
        3) generate_invite_link ;;
        4) show_api_url ;;
        5) update_outline ;;
        6) exit 0 ;;
        *) echo "⚠️ Неправильный выбор, введите число от 1 до 6." ;;
    esac
done
