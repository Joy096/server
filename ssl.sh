#!/bin/bash

# Цвета для сообщений
green='\033[0;32m'
red='\033[0;31m'
yellow='\033[1;33m'
plain='\033[0m'

LOGI() { echo -e "✅ ${green}$* ${plain}"; }
LOGE() { echo -e "❌ ${red}$* ${plain}"; }
LOGD() { echo -e "   ${yellow}$* ${plain}"; }

# --- ГЛОБАЛЬНЫЕ ПЕРЕМЕННЫЕ ---
HOOK_SCRIPT_PATH="/root/renew_hook.sh"
CERT_BASE_DIR="/root/my_cert"

install_acme() {
    echo ""
    LOGI "Обновление системы и установка зависимостей..."
    export DEBIAN_FRONTEND=noninteractive
    apt update >/dev/null 2>&1 && apt upgrade -y >/dev/null 2>&1 && apt autoremove -y >/dev/null 2>&1 && apt clean >/dev/null 2>&1

    if ! command -v curl &>/dev/null; then
        LOGD "curl не найден. Устанавливаем..."
        apt-get update >/dev/null 2>&1 && apt-get install -y curl >/dev/null 2>&1
        if [[ $? -ne 0 ]]; then LOGE "Ошибка установки curl"; return 1; fi
    fi

    if [ -f ~/.acme.sh/acme.sh ]; then
        LOGI "acme.sh уже установлен."
        return 0
    fi

    LOGI "Устанавливаем acme.sh..."
    curl -s https://get.acme.sh | sh
    if [[ $? -ne 0 ]]; then LOGE "Ошибка установки acme.sh"; return 1; fi
    LOGI "acme.sh успешно установлен."
    return 0
}

# --- Очистка ВСЕХ TXT-записей _acme-challenge в зоне deSEC ---
cleanup_desec_txt() {
    local target_domain=$1
    local token=$2

    local root_domain
    root_domain=$(curl -s \
        -H "Authorization: Token ${token}" \
        "https://desec.io/api/v1/domains/" | \
        grep -o '"name":"[^"]*"' | \
        grep -o '"[^"]*"$' | \
        tr -d '"' | \
        while read -r d; do
            if [[ "$target_domain" == "$d" || "$target_domain" == *".$d" ]]; then
                echo "$d"
                break
            fi
        done)

    if [[ -z "$root_domain" ]]; then
        LOGD "Не удалось определить корневую зону для ${target_domain}, пропускаем очистку."
        return
    fi

    LOGI "Очищаем все TXT-записи _acme-challenge в deSEC для зоны ${root_domain}..."

    local rrsets
    rrsets=$(curl -s \
        -H "Authorization: Token ${token}" \
        "https://desec.io/api/v1/domains/${root_domain}/rrsets/" | \
        grep -o '"subname":"_acme-challenge[^"]*"' | \
        grep -o '_acme-challenge[^"]*')

    if [[ -z "$rrsets" ]]; then
        LOGD "Записей _acme-challenge не найдено, очистка не требуется."
        return
    fi

    while IFS= read -r subname; do
        LOGD "Удаляем TXT запись: ${subname}.${root_domain}"
        curl -s -X DELETE \
            -H "Authorization: Token ${token}" \
            "https://desec.io/api/v1/domains/${root_domain}/rrsets/${subname}/TXT/" \
            >/dev/null 2>&1
    done <<< "$rrsets"

    sleep 2
    LOGI "Очистка завершена."
}

# --- Создание CNAME для challenge-alias если её ещё нет (deSEC) ---
ensure_desec_challenge_cname() {
    local subdomain=$1
    local root_domain=$2
    local token=$3

    local sub_part="${subdomain%.${root_domain}}"
    local cname_subname="_acme-challenge.${sub_part}"
    local cname_value="_acme-challenge.${root_domain}."

    LOGI "Проверяем наличие CNAME записи ${cname_subname}.${root_domain} → ${cname_value}..."

    local response
    response=$(curl -s \
        -H "Authorization: Token ${token}" \
        "https://desec.io/api/v1/domains/${root_domain}/rrsets/${cname_subname}/CNAME/")

    if echo "$response" | grep -q '"records":\["'; then
        LOGI "CNAME запись уже существует, пропускаем."
        return 0
    fi

    LOGI "Создаём CNAME запись: ${cname_subname}.${root_domain} → ${cname_value}"
    local create_response
    create_response=$(curl -s -X POST \
        -H "Authorization: Token ${token}" \
        -H "Content-Type: application/json" \
        -d "[{\"subname\":\"${cname_subname}\", \"type\":\"CNAME\", \"records\":[\"${cname_value}\"], \"ttl\":3600}]" \
        "https://desec.io/api/v1/domains/${root_domain}/rrsets/")

    if echo "$create_response" | grep -q '"subname"'; then
        LOGI "CNAME запись успешно создана."
    else
        LOGE "Ошибка создания CNAME записи. Ответ: ${create_response}"
        LOGE "Создайте запись вручную в панели deSEC:"
        LOGE "  Type: CNAME"
        LOGE "  Subname: ${cname_subname}"
        LOGE "  Value: ${cname_value}"
    fi
}

create_renew_hook() {
    local domain=$1
    LOGI "Создаем/Обновляем универсальный hook-скрипт: ${HOOK_SCRIPT_PATH}"

    echo "#!/bin/bash" > "${HOOK_SCRIPT_PATH}"
    echo "DOMAIN=\"${domain}\"" >> "${HOOK_SCRIPT_PATH}"

    cat << 'EOF' >> "${HOOK_SCRIPT_PATH}"
LOG_FILE="/root/acme_renew.log"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "${LOG_FILE}"; }

log "====== Начинаем развертывание сертификата для домена: ${DOMAIN} ======"
MY_CERT_DIR="/root/my_cert/${DOMAIN}"
NEXTCLOUD_CERT_DIR="/var/snap/nextcloud/current/certs/custom/"
ADGUARD_CERT_DIR="/var/snap/adguard-home/common/certs/"
XUI_CERT_FILE="${MY_CERT_DIR}/fullchain.pem"
XUI_KEY_FILE="${MY_CERT_DIR}/private.key"

log "1. Установка сертификата в ${MY_CERT_DIR}"
mkdir -p "${MY_CERT_DIR}"
/root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --cert-file "${MY_CERT_DIR}/cert.pem" --key-file "${MY_CERT_DIR}/private.key" --fullchain-file "${MY_CERT_DIR}/fullchain.pem" --ca-file "${MY_CERT_DIR}/ca.pem" >> "${LOG_FILE}" 2>&1

if [ -d "/var/snap/nextcloud/" ]; then
    log "2. Обнаружен Nextcloud. Устанавливаем сертификат..."
    mkdir -p "${NEXTCLOUD_CERT_DIR}"
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --cert-file "${NEXTCLOUD_CERT_DIR}/cert.pem" --key-file "${NEXTCLOUD_CERT_DIR}/private.key" --fullchain-file "${NEXTCLOUD_CERT_DIR}/fullchain.pem" >> "${LOG_FILE}" 2>&1

    log "Добавляем ${DOMAIN} в trusted_domains Nextcloud..."
    /snap/bin/nextcloud.occ config:system:set trusted_domains 1 --value="${DOMAIN}" >> "${LOG_FILE}" 2>&1

    log "Прописываем сертификаты в конфигурацию Apache..."
    /snap/bin/nextcloud.enable-https custom "${NEXTCLOUD_CERT_DIR}/cert.pem" "${NEXTCLOUD_CERT_DIR}/private.key" "${NEXTCLOUD_CERT_DIR}/fullchain.pem" >> "${LOG_FILE}" 2>&1

    log "Перезапускаем Nextcloud..."
    snap restart nextcloud >> "${LOG_FILE}" 2>&1
else
    log "2. Nextcloud не найден, пропускаем."
fi

# AdGuard Home: правка блока tls: в AdGuardHome.yaml. pairs: строки «ключ=значение» (текстовые значения уже в кавычках).
# Значения существующих ключей заменяются, недостающие ключи дописываются в конец блока (самого блока нет: он создаётся).
agh_tls_set() {
    local conf="$1" pairs="$2"
    PAIRS="${pairs}" awk '
        function flush(   i) { for (i = 1; i <= n; i++) if (!(ord[i] in seen)) print "  " ord[i] ": " val[ord[i]] }
        BEGIN {
            m = split(ENVIRON["PAIRS"], arr, "\n")
            for (i = 1; i <= m; i++) {
                p = index(arr[i], "=")
                if (p < 2) continue
                n++; ord[n] = substr(arr[i], 1, p - 1); val[ord[n]] = substr(arr[i], p + 1)
            }
        }
        /^tls:/ { intls = 1; had = 1; print; next }
        intls && /^[^[:space:]#]/ { flush(); intls = 0 }
        intls && $1 ~ /:$/ { k = $1; sub(/:$/, "", k); if (k in val) { print "  " k ": " val[k]; seen[k] = 1; next } }
        { print }
        END { if (intls) flush(); if (!had) { print "tls:"; flush() } }
    ' "${conf}" > "${conf}.tmp" && cat "${conf}.tmp" > "${conf}"
    rm -f "${conf}.tmp"
}
# Значение ключа из блока tls: (без кавычек); если ключа нет, ничего не печатает
agh_tls_get() {
    awk -v k="$2" '/^tls:/{t=1;next} t&&/^[^[:space:]#]/{t=0} t&&$1==k":"{$1=""; sub(/^[[:space:]]+/,""); gsub(/"/,""); print; exit}' "$1" 2>/dev/null
}

if [ -d "/var/snap/adguard-home/" ]; then
    log "3. Обнаружен AdGuard Home. Устанавливаем сертификат и включаем HTTPS..."
    AGH_DIR="${ADGUARD_CERT_DIR%/}"
    AGH_CONFIG="/var/snap/adguard-home/current/AdGuardHome.yaml"
    AGH_MARK="${AGH_DIR}/ssl_sh_https"      # метка: HTTPS в AdGuard Home включён через ssl.sh (по ней его выключает удаление)
    mkdir -p "${AGH_DIR}"
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --key-file "${AGH_DIR}/private.key" --fullchain-file "${AGH_DIR}/fullchain.pem" >> "${LOG_FILE}" 2>&1

    if [ ! -s "${AGH_DIR}/fullchain.pem" ] || [ ! -s "${AGH_DIR}/private.key" ]; then
        log "AdGuard Home: сертификат не удалось скопировать в ${AGH_DIR}, HTTPS не включаю."
        echo -e "\033[0;31m❌ AdGuard Home: не удалось скопировать сертификат, HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
    elif [ ! -f "${AGH_CONFIG}" ]; then
        log "AdGuard Home: нет файла настроек ${AGH_CONFIG} (первая настройка ещё не завершена), HTTPS не включаю."
        echo "ℹ️ AdGuard Home: первая настройка ещё не завершена. Завершите её в браузере и повторите ssl.sh, пункт 2."
    else
        AGH_ON=0
        [ "$(agh_tls_get "${AGH_CONFIG}" enabled)" = "true" ] && AGH_ON=1
        # Порт HTTPS: если уже был задан, оставляем, иначе 443
        AGH_PORT=$(agh_tls_get "${AGH_CONFIG}" port_https)
        case "${AGH_PORT}" in ""|*[!0-9]*|0) AGH_PORT=443 ;; esac

        if [ "${AGH_ON}" = "0" ] && ss -ltn 2>/dev/null | awk -v p=":${AGH_PORT}" '$4 ~ p"$" {f=1} END{exit !f}'; then
            log "AdGuard Home: порт ${AGH_PORT} занят другой программой, HTTPS не включаю."
            echo -e "\033[0;31m❌ AdGuard Home: порт ${AGH_PORT} уже занят другой программой, HTTPS не включён. Освободите порт и повторите пункт 2.\033[0m"
        else
            if [ "${AGH_PORT}" = "443" ]; then AGH_URL="https://${DOMAIN}"; else AGH_URL="https://${DOMAIN}:${AGH_PORT}"; fi
            # Копия настроек на случай неудачи: если AdGuard Home с HTTPS не заработает, вернём как было (иначе пропадёт и DNS)
            AGH_BAK=$(mktemp)
            cat "${AGH_CONFIG}" > "${AGH_BAK}"
            AGH_WAS=0
            snap services adguard-home 2>/dev/null | awk 'NR>1{print $3}' | grep -qx 'active' && AGH_WAS=1
            # Настройки меняем только при остановленной службе
            snap stop adguard-home >> "${LOG_FILE}" 2>&1
            agh_tls_set "${AGH_CONFIG}" "$(printf '%s\n' 'enabled=true' "server_name=\"${DOMAIN}\"" "port_https=${AGH_PORT}" 'certificate_chain=""' 'private_key=""' "certificate_path=\"${AGH_DIR}/fullchain.pem\"" "private_key_path=\"${AGH_DIR}/private.key\"")"
            log "AdGuard Home: в ${AGH_CONFIG} включены параметры HTTPS (порт ${AGH_PORT})."

            if [ "${AGH_WAS}" = "1" ]; then
                log "Запускаем AdGuard Home..."
                snap start adguard-home >> "${LOG_FILE}" 2>&1
                AGH_CODE=""
                for i in $(seq 1 30); do
                    AGH_CODE=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 --resolve "${DOMAIN}:${AGH_PORT}:127.0.0.1" "https://${DOMAIN}:${AGH_PORT}/" 2>/dev/null)
                    case "${AGH_CODE}" in ""|000) ;; *) break ;; esac
                    sleep 1
                done
                case "${AGH_CODE}" in
                    ""|000)
                        log "AdGuard Home: HTTPS не ответил за 30 секунд, возвращаю прежние настройки. Смотрите: snap logs adguard-home -n 30"
                        snap stop adguard-home >> "${LOG_FILE}" 2>&1
                        cat "${AGH_BAK}" > "${AGH_CONFIG}"
                        snap start adguard-home >> "${LOG_FILE}" 2>&1
                        echo -e "\033[0;31m❌ AdGuard Home: HTTPS не ответил за 30 секунд, настройки возвращены как были. Смотрите: snap logs adguard-home -n 30\033[0m"
                        ;;
                    *)
                        : > "${AGH_MARK}"
                        log "AdGuard Home: HTTPS включён, адрес: ${AGH_URL}"
                        echo -e "\033[0;32m✅ AdGuard Home: HTTPS включён. Заходите по адресу: ${AGH_URL}\033[0m"
                        echo "   Обычный HTTP продолжает работать как раньше."
                        ;;
                esac
            else
                : > "${AGH_MARK}"
                log "AdGuard Home сейчас остановлен: HTTPS применится при его следующем запуске."
                echo "ℹ️ AdGuard Home сейчас остановлен. HTTPS применится при следующем запуске, адрес будет: ${AGH_URL}"
            fi
            rm -f "${AGH_BAK}"
        fi
    fi
else
    log "3. AdGuard Home не найден, пропускаем."
fi

if [ -f "/usr/local/x-ui/x-ui" ]; then
    log "4. Обнаружен 3X-UI. Устанавливаем сертификат..."
    /usr/local/x-ui/x-ui cert -webCert "${XUI_CERT_FILE}" -webCertKey "${XUI_KEY_FILE}" >> "${LOG_FILE}" 2>&1
    log "Перезапускаем 3X-UI..."
    systemctl restart x-ui >> "${LOG_FILE}" 2>&1
else
    log "4. 3X-UI не найден, пропускаем."
fi

if [ -f "/etc/systemd/system/qbittorrent.service" ] && id -u qbittorrent >/dev/null 2>&1; then
    log "5. Обнаружен qBittorrent. Устанавливаем сертификат и включаем HTTPS..."
    QB_CERT_DIR="/etc/qbittorrent-cert"
    QB_CONF="/home/qbittorrent/.config/qBittorrent/qBittorrent.conf"
    mkdir -p "${QB_CERT_DIR}"
    # Копия сертификата именно для qBittorrent: он работает от своего пользователя, а в /root у него доступа нет
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --key-file "${QB_CERT_DIR}/private.key" --fullchain-file "${QB_CERT_DIR}/fullchain.pem" >> "${LOG_FILE}" 2>&1
    if [ -s "${QB_CERT_DIR}/fullchain.pem" ] && [ -s "${QB_CERT_DIR}/private.key" ]; then
        echo "${DOMAIN}" > "${QB_CERT_DIR}/domain"
        chown -R qbittorrent:qbittorrent "${QB_CERT_DIR}"
        chmod 700 "${QB_CERT_DIR}"
        chmod 600 "${QB_CERT_DIR}/private.key"
        chmod 644 "${QB_CERT_DIR}/fullchain.pem" "${QB_CERT_DIR}/domain"

        # Ключ в секции [Preferences] (старая строка заменяется). Ключ передаётся как в файле: WebUI\HTTPS\Enabled
        qb_set() {
            KEY="$1" VAL="$2" awk '
                BEGIN { prefix = ENVIRON["KEY"] "=" }
                index($0, prefix) == 1 { next }
                { print }
                /^\[Preferences\]/ { print ENVIRON["KEY"] "=" ENVIRON["VAL"] }
            ' "${QB_CONF}" > "${QB_CONF}.tmp" && cat "${QB_CONF}.tmp" > "${QB_CONF}"
            rm -f "${QB_CONF}.tmp"
        }

        # Конфиг можно менять только при остановленной службе: qBittorrent перезаписывает его при выходе
        QB_WAS_ACTIVE=0
        systemctl is-active --quiet qbittorrent && QB_WAS_ACTIVE=1
        systemctl stop qbittorrent >> "${LOG_FILE}" 2>&1
        mkdir -p "$(dirname "${QB_CONF}")"
        [ -f "${QB_CONF}" ] || : > "${QB_CONF}"
        grep -q '^\[Preferences\]' "${QB_CONF}" || printf '\n[Preferences]\n' >> "${QB_CONF}"
        qb_set 'WebUI\HTTPS\Enabled' 'true'
        qb_set 'WebUI\HTTPS\CertificatePath' "${QB_CERT_DIR}/fullchain.pem"
        qb_set 'WebUI\HTTPS\KeyPath' "${QB_CERT_DIR}/private.key"
        chown qbittorrent:qbittorrent "${QB_CONF}"
        chmod 600 "${QB_CONF}"

        QB_PORT=$(grep -oP '^WebUI\\Port=\K[0-9]+' "${QB_CONF}" | head -n 1)
        QB_PORT="${QB_PORT:-8080}"

        if [ "${QB_WAS_ACTIVE}" = "1" ]; then
            log "Запускаем qBittorrent..."
            systemctl start qbittorrent >> "${LOG_FILE}" 2>&1
            QB_CODE=""
            for i in $(seq 1 30); do
                QB_CODE=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:${QB_PORT}/" 2>/dev/null)
                [ "${QB_CODE}" = "200" ] && break
                sleep 1
            done
            if [ "${QB_CODE}" = "200" ]; then
                log "qBittorrent: HTTPS включён, адрес: https://${DOMAIN}:${QB_PORT}"
                echo -e "\033[0;32m✅ qBittorrent: HTTPS включён. Заходите по адресу: https://${DOMAIN}:${QB_PORT}\033[0m"
                echo "   (домен должен указывать на IP этого сервера; по IP страница тоже откроется, но браузер покажет предупреждение)"
            else
                log "qBittorrent: HTTPS не ответил за 30 секунд. Смотрите: journalctl -u qbittorrent -n 30"
                echo -e "\033[0;31m❌ qBittorrent запущен, но HTTPS не ответил за 30 секунд. Смотрите: journalctl -u qbittorrent -n 30\033[0m"
            fi
        else
            log "qBittorrent сейчас остановлен: HTTPS применится при его следующем запуске."
            echo "ℹ️ qBittorrent сейчас остановлен. HTTPS применится при следующем запуске, адрес будет: https://${DOMAIN}:${QB_PORT}"
        fi
    else
        log "qBittorrent: сертификат не удалось скопировать в ${QB_CERT_DIR}, HTTPS не включаю."
        echo -e "\033[0;31m❌ qBittorrent: не удалось скопировать сертификат, HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
    fi
else
    log "5. qBittorrent не найден, пропускаем."
fi

if systemctl cat torrserver.service >/dev/null 2>&1; then
    log "6. Обнаружен TorrServer. Устанавливаем сертификат и включаем HTTPS..."
    TS_CERT_DIR="/etc/torrserver-cert"
    TS_CONF="/opt/torrserver/torrserver.config"
    TS_KS="/usr/local/sbin/torrserver-ks.sh"

    # Правит DAEMON_OPTIONS в torrserver.config: убирает параметры HTTPS, затем (если $2 не пусто) дописывает $2 в конец значения
    ts_set_ssl_opts() {
        local conf="$1"
        ADD="$2" awk -v sq="'" '
            BEGIN { add = ENVIRON["ADD"]; nq = "[^[:space:]\"" sq "]+" }
            /^DAEMON_OPTIONS=/ {
                line = $0
                gsub("[[:space:]]--sslport[ =]" nq, "", line)
                gsub("[[:space:]]--sslcert[ =]" nq, "", line)
                gsub("[[:space:]]--sslkey[ =]" nq, "", line)
                gsub("[[:space:]]--ssl[[:space:]]", " ", line)
                gsub("[[:space:]]--ssl\"", "\"", line)
                gsub("[[:space:]]--ssl" sq, sq, line)
                sub("[[:space:]]--ssl$", "", line)
                if (add == "") gsub("[[:space:]]--force-https", "", line)
                sub(/[[:space:]]+$/, "", line)
                if (add != "") {
                    last = substr(line, length(line), 1)
                    if (last == "\"" || last == sq) line = substr(line, 1, length(line) - 1) add last
                    else line = line add
                }
                print line
                next
            }
            { print }
        ' "${conf}" > "${conf}.tmp" && cat "${conf}.tmp" > "${conf}"
        rm -f "${conf}.tmp"
    }

    mkdir -p "${TS_CERT_DIR}"
    # Копия сертификата именно для TorrServer: он работает от своего пользователя (или от root), а в /root у него доступа нет
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --key-file "${TS_CERT_DIR}/private.key" --fullchain-file "${TS_CERT_DIR}/fullchain.pem" >> "${LOG_FILE}" 2>&1
    if [ -s "${TS_CERT_DIR}/fullchain.pem" ] && [ -s "${TS_CERT_DIR}/private.key" ]; then
        echo "${DOMAIN}" > "${TS_CERT_DIR}/domain"
        # Читать сертификат должен тот пользователь, от которого сейчас работает служба (после привязки к VPN это torrserver)
        TS_RUN_USER=$(systemctl show -p User --value torrserver 2>/dev/null)
        [ -n "${TS_RUN_USER}" ] && id -u "${TS_RUN_USER}" >/dev/null 2>&1 || TS_RUN_USER=root
        TS_RUN_GROUP=$(id -gn "${TS_RUN_USER}" 2>/dev/null || echo root)
        chown -R "${TS_RUN_USER}:${TS_RUN_GROUP}" "${TS_CERT_DIR}"
        chmod 700 "${TS_CERT_DIR}"
        chmod 600 "${TS_CERT_DIR}/private.key"
        chmod 644 "${TS_CERT_DIR}/fullchain.pem" "${TS_CERT_DIR}/domain"

        if [ -f "${TS_CONF}" ] && grep -q '^DAEMON_OPTIONS=' "${TS_CONF}"; then
            # Порт HTTPS: если уже был задан, оставляем его, иначе 8091
            TS_SSL_PORT=$(grep -oP '(?<=--sslport )\d+' "${TS_CONF}" | head -n 1)
            TS_SSL_PORT="${TS_SSL_PORT:-8091}"
            ts_set_ssl_opts "${TS_CONF}" " --ssl --sslport ${TS_SSL_PORT} --sslcert ${TS_CERT_DIR}/fullchain.pem --sslkey ${TS_CERT_DIR}/private.key"
            log "TorrServer: в ${TS_CONF} включены параметры HTTPS (порт ${TS_SSL_PORT})."

            # Порт в UFW (запоминаем, только если такого правила не было: при удалении закроем именно его)
            if command -v ufw >/dev/null 2>&1; then
                if ! ufw show added 2>/dev/null | grep -qE "allow ${TS_SSL_PORT}/tcp"; then
                    if ufw allow "${TS_SSL_PORT}/tcp" >> "${LOG_FILE}" 2>&1; then
                        echo "${TS_SSL_PORT}" > "${TS_CERT_DIR}/ufw_port"
                        log "TorrServer: порт ${TS_SSL_PORT}/tcp открыт в UFW."
                    fi
                fi
            fi

            # Kill-switch: ответы с порта HTTPS должны идти напрямую (иначе страница не откроется)
            if [ -x "${TS_KS}" ]; then
                if grep -q 'DAEMON_OPTIONS' "${TS_KS}"; then
                    "${TS_KS}" up >> "${LOG_FILE}" 2>&1
                else
                    log "TorrServer: kill-switch старой версии, порт ${TS_SSL_PORT} в нём не учтён."
                    echo -e "\033[1;33m⚠️ TorrServer: kill-switch от старой версии torrserver.sh, ответы с порта ${TS_SSL_PORT} он блокирует. Запустите torrserver.sh, пункт 9 (авто-исправление), затем повторите это действие.\033[0m"
                fi
            fi

            TS_WAS_ACTIVE=0
            systemctl is-active --quiet torrserver && TS_WAS_ACTIVE=1
            if [ "${TS_WAS_ACTIVE}" = "1" ]; then
                log "Перезапускаем TorrServer..."
                systemctl restart torrserver >> "${LOG_FILE}" 2>&1
                TS_CODE=""
                for i in $(seq 1 30); do
                    TS_CODE=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:${TS_SSL_PORT}/echo" 2>/dev/null)
                    case "${TS_CODE}" in ""|000) ;; *) break ;; esac
                    sleep 1
                done
                case "${TS_CODE}" in
                    ""|000)
                        log "TorrServer: HTTPS не ответил за 30 секунд. Смотрите: journalctl -u torrserver -n 30"
                        echo -e "\033[0;31m❌ TorrServer запущен, но HTTPS не ответил за 30 секунд. Смотрите: journalctl -u torrserver -n 30\033[0m"
                        ;;
                    *)
                        log "TorrServer: HTTPS включён, адрес: https://${DOMAIN}:${TS_SSL_PORT}"
                        echo -e "\033[0;32m✅ TorrServer: HTTPS включён. Заходите по адресу: https://${DOMAIN}:${TS_SSL_PORT}\033[0m"
                        TS_HTTP_PORT=$(grep -oP '(?<=--port )\d+' "${TS_CONF}" | head -n 1)
                        TS_HTTP_PORT="${TS_HTTP_PORT:-8090}"
                        echo "   Обычный HTTP продолжает работать как раньше, без шифрования: http://IP-сервера:${TS_HTTP_PORT}"
                        echo "   В приложениях (TS на телефоне/ТВ и др.) указывайте адрес сервера с https://"
                        ;;
                esac
            else
                log "TorrServer сейчас остановлен: HTTPS применится при его следующем запуске."
                echo "ℹ️ TorrServer сейчас остановлен. HTTPS применится при следующем запуске, адрес будет: https://${DOMAIN}:${TS_SSL_PORT}"
            fi
        else
            log "TorrServer: в ${TS_CONF} нет строки DAEMON_OPTIONS, HTTPS не включаю."
            echo -e "\033[0;31m❌ TorrServer: не нашёл ${TS_CONF} со строкой DAEMON_OPTIONS, HTTPS не включён. Пришлите вывод команды: systemctl cat torrserver\033[0m"
        fi
    else
        log "TorrServer: сертификат не удалось скопировать в ${TS_CERT_DIR}, HTTPS не включаю."
        echo -e "\033[0;31m❌ TorrServer: не удалось скопировать сертификат, HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
    fi
else
    log "6. TorrServer не найден, пропускаем."
fi

# Jackett сам HTTPS не умеет (слушает только http://), поэтому перед ним ставится обратный прокси nginx:
# HTTPS на порту 9118 -> Jackett на 127.0.0.1:9117. Прокси передаёт Host и "X-Forwarded-Proto: https": без них Jackett
# после входа перенаправляет браузер на http://, а на порту HTTPS обычный HTTP не работает (соединение сбрасывается).
# Это отдельный экземпляр nginx со своим конфигом и службой jackett-tls: другие сайты на сервере не затрагиваются.
# Обычный HTTP снаружи закрывается.
jackett_https() {
    local cert_dir="/etc/jackett-cert" unit="/etc/systemd/system/jackett-tls.service"
    local conf="/etc/jackett-cert/nginx.conf"
    local user cfg jk_port tls_port bin i code loc tmp polrc=0 was=0 edited=0 cur_url prev_url old_url

    user=$(systemctl show -p User --value jackett 2>/dev/null)
    if [ -z "${user}" ] || ! id -u "${user}" >/dev/null 2>&1; then user=root; fi
    cfg="$(getent passwd "${user}" | cut -d: -f6)/.config/Jackett/ServerConfig.json"
    if [ ! -s "${cfg}" ]; then
        log "Jackett: нет ${cfg}, HTTPS не включаю."
        echo -e "\033[0;31m❌ Jackett: не нашёл настройки (${cfg}), HTTPS не включён. Запустите службу Jackett один раз и повторите.\033[0m"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log "Jackett: не установлен jq, HTTPS не включаю."
        echo -e "\033[0;31m❌ Jackett: не найден jq (его ставит jackett.sh), HTTPS не включён.\033[0m"
        return 1
    fi

    # 1. Копия сертификата именно для Jackett (в /root у служб доступа нет)
    mkdir -p "${cert_dir}"
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" --key-file "${cert_dir}/private.key" --fullchain-file "${cert_dir}/fullchain.pem" >> "${LOG_FILE}" 2>&1
    if [ ! -s "${cert_dir}/fullchain.pem" ] || [ ! -s "${cert_dir}/private.key" ]; then
        log "Jackett: сертификат не удалось скопировать в ${cert_dir}, HTTPS не включаю."
        echo -e "\033[0;31m❌ Jackett: не удалось скопировать сертификат, HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
        return 1
    fi
    echo "${DOMAIN}" > "${cert_dir}/domain"
    chown -R root:root "${cert_dir}"
    chmod 700 "${cert_dir}"
    chmod 600 "${cert_dir}/private.key"
    chmod 644 "${cert_dir}/fullchain.pem" "${cert_dir}/domain"

    # 2. nginx (если пакета не было, ставим и запоминаем: при удалении уберём)
    bin=$(command -v nginx)
    if [ -z "${bin}" ]; then
        log "Jackett: ставлю пакет nginx..."
        apt-get update >> "${LOG_FILE}" 2>&1
        # Пакет при установке сам запускает свой nginx с сайтом на порту 80. Он нам не нужен: на время установки запрещаем запуск служб
        if [ ! -e /usr/sbin/policy-rc.d ]; then
            printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
            chmod +x /usr/sbin/policy-rc.d
            polrc=1
        fi
        DEBIAN_FRONTEND=noninteractive apt-get install -y nginx >> "${LOG_FILE}" 2>&1
        [ "${polrc}" = "1" ] && rm -f /usr/sbin/policy-rc.d
        bin=$(command -v nginx)
        if [ -z "${bin}" ]; then
            log "Jackett: не удалось установить nginx."
            echo -e "\033[0;31m❌ Jackett: не удалось установить nginx, HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
            return 1
        fi
        systemctl disable nginx >> "${LOG_FILE}" 2>&1      # стандартная служба nginx не нужна, работает только jackett-tls
        : > "${cert_dir}/pkg_nginx_added"
    fi

    # 3. Порты: Jackett (из его настроек) и HTTPS (если уже был задан, оставляем, иначе 9118)
    jk_port=$(jq -r '.Port // 9117' "${cfg}" 2>/dev/null)
    jk_port="${jk_port:-9117}"
    tls_port=$(awk '$1=="listen"{print $2; exit}' "${conf}" 2>/dev/null)
    [ -n "${tls_port}" ] || tls_port=$(awk '$1=="accept"{print $3; exit}' "${cert_dir}/stunnel.conf" 2>/dev/null)
    tls_port="${tls_port:-9118}"
    if ! systemctl is-active --quiet jackett-tls && ss -ltn 2>/dev/null | grep -q ":${tls_port} "; then
        log "Jackett: порт ${tls_port} занят другой программой, HTTPS не включаю."
        echo -e "\033[0;31m❌ Jackett: порт ${tls_port} уже занят другой программой, HTTPS не включён.\033[0m"
        return 1
    fi

    # 4. Конфиг nginx и служба jackett-tls
    {
        if id -u www-data >/dev/null 2>&1; then echo "user www-data;"; fi
        echo "worker_processes 1;"
        echo "daemon off;"
        echo "pid /run/jackett-nginx.pid;"
        echo "error_log stderr warn;"
        echo "events { worker_connections 512; }"
        echo "http {"
        echo "    access_log off;"
        echo "    server_tokens off;"
        echo "    server {"
        echo "        listen ${tls_port} ssl;"
        echo "        server_name _;"
        echo "        ssl_certificate ${cert_dir}/fullchain.pem;"
        echo "        ssl_certificate_key ${cert_dir}/private.key;"
        echo "        ssl_protocols TLSv1.2 TLSv1.3;"
        echo "        client_max_body_size 50m;"
        echo "        location / {"
        echo "            proxy_pass http://127.0.0.1:${jk_port};"
        echo "            proxy_http_version 1.1;"
        echo '            proxy_set_header Host $http_host;'
        echo '            proxy_set_header X-Forwarded-For $remote_addr;'
        echo "            proxy_set_header X-Forwarded-Proto https;"
        echo "            proxy_read_timeout 300s;"
        echo "        }"
        echo "    }"
        echo "}"
    } > "${conf}"
    chmod 600 "${conf}"
    if ! "${bin}" -t -c "${conf}" >> "${LOG_FILE}" 2>&1; then
        log "Jackett: nginx не принял конфиг ${conf}."
        echo -e "\033[0;31m❌ Jackett: nginx не принял конфиг (${conf}), HTTPS не включён. Подробности: ${LOG_FILE}\033[0m"
        return 1
    fi
    {
        echo "[Unit]"
        echo "Description=Jackett HTTPS (nginx)"
        echo "After=network-online.target jackett.service"
        echo "Wants=network-online.target"
        echo ""
        echo "[Service]"
        echo "ExecStartPre=${bin} -t -c ${conf}"
        echo "ExecStart=${bin} -c ${conf}"
        echo "Restart=on-failure"
        echo "RestartSec=5"
        echo ""
        echo "[Install]"
        echo "WantedBy=multi-user.target"
    } > "${unit}"
    systemctl daemon-reload >> "${LOG_FILE}" 2>&1
    systemctl enable jackett-tls >> "${LOG_FILE}" 2>&1
    log "Перезапускаем jackett-tls..."
    systemctl restart jackett-tls >> "${LOG_FILE}" 2>&1

    # Прежняя версия (до nginx) работала через stunnel: убираем его конфиг и, если пакет ставил ssl.sh, сам пакет
    rm -f "${cert_dir}/stunnel.conf"
    if [ -f "${cert_dir}/pkg_stunnel_added" ]; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y stunnel4 >> "${LOG_FILE}" 2>&1
        rm -f "${cert_dir}/pkg_stunnel_added"
    fi

    # 5. Порт HTTPS в UFW (запоминаем, только если такого правила не было: при удалении закроем именно его)
    if command -v ufw >/dev/null 2>&1; then
        if ! ufw show added 2>/dev/null | grep -qxF "ufw allow ${tls_port}/tcp"; then
            if ufw allow "${tls_port}/tcp" >> "${LOG_FILE}" 2>&1; then
                echo "${tls_port}" > "${cert_dir}/ufw_port"
                log "Jackett: порт ${tls_port}/tcp открыт в UFW."
            fi
        fi
    fi

    # 6. HTTPS должен отвечать, пока обычный HTTP ещё не закрыт
    code=""
    for i in $(seq 1 30); do
        code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:${tls_port}/UI/Dashboard" 2>/dev/null)
        case "${code}" in ""|000) ;; *) break ;; esac
        sleep 1
    done
    case "${code}" in
        ""|000)
            log "Jackett: HTTPS не ответил за 30 секунд. Смотрите: journalctl -u jackett-tls -n 30 и systemctl status jackett"
            echo -e "\033[0;31m❌ Jackett: HTTPS не ответил за 30 секунд, обычный HTTP не закрываю. Смотрите: journalctl -u jackett-tls -n 30 и systemctl status jackett\033[0m"
            return 1
            ;;
    esac
    # Самопроверка: адрес, на который Jackett перенаправляет браузер (например, на страницу входа), должен начинаться с https://.
    # Иначе браузер уйдёт на http:// порта HTTPS и получит «соединение сброшено». Пока HTTP не закрыт, можно безопасно остановиться.
    loc=$(curl -sk -D - -o /dev/null --max-time 5 -H "Host: ${DOMAIN}:${tls_port}" "https://127.0.0.1:${tls_port}/UI/Dashboard" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="location:"{print $2; exit}')
    case "${loc}" in
        http://*)
            log "Jackett: перенаправление идёт на ${loc} (не https), обычный HTTP не закрываю."
            echo -e "\033[0;31m❌ Jackett перенаправляет на ${loc}: браузер не сможет войти по HTTPS. Обычный HTTP не закрываю. Пришлите вывод: curl -vk https://127.0.0.1:${tls_port}/UI/Dashboard\033[0m"
            return 1
            ;;
    esac

    # 7. Закрываем обычный HTTP снаружи: Jackett слушает только 127.0.0.1.
    # Прежние значения запоминаем, чтобы при удалении HTTPS всё вернуть как было.
    [ -f "${cert_dir}/prev_allow_external" ] || jq -r '.AllowExternal | tostring' "${cfg}" > "${cert_dir}/prev_allow_external"
    [ -f "${cert_dir}/prev_base_url" ] || jq -r '.BaseUrlOverride // ""' "${cfg}" > "${cert_dir}/prev_base_url"
    # Прежняя версия (до nginx) прописывала адрес https://домен:порт в Base URL override: он больше не нужен, возвращаем прежнее значение
    old_url="https://${DOMAIN}:${tls_port}"
    cur_url=$(jq -r '.BaseUrlOverride // ""' "${cfg}")
    prev_url=$(cat "${cert_dir}/prev_base_url" 2>/dev/null)
    if [ "$(jq -r '.AllowExternal | tostring' "${cfg}")" != "false" ] \
        || [ "${cur_url}" = "${old_url}" ] \
        || [ -z "$(jq -r '.LocalBindAddress // empty' "${cfg}")" ]; then
        systemctl is-active --quiet jackett && was=1
        systemctl stop jackett >> "${LOG_FILE}" 2>&1
        tmp=$(mktemp)
        if jq --arg old "${old_url}" --arg prev "${prev_url}" '.AllowExternal=false | .LocalBindAddress=(if (.LocalBindAddress // "") == "" then "127.0.0.1" else .LocalBindAddress end) | .BaseUrlOverride=(if .BaseUrlOverride == $old then $prev else .BaseUrlOverride end)' "${cfg}" > "${tmp}" 2>/dev/null && [ -s "${tmp}" ]; then
            cat "${tmp}" > "${cfg}"      # cat сохраняет владельца и права файла
            edited=1
        else
            log "Jackett: не удалось изменить ${cfg}."
        fi
        rm -f "${tmp}"
        if [ "${was}" = "1" ]; then
            log "Запускаем Jackett..."
            systemctl start jackett >> "${LOG_FILE}" 2>&1
        fi
    fi
    if [ "${was}" = "1" ]; then
        code=""
        for i in $(seq 1 30); do
            code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:${tls_port}/UI/Dashboard" 2>/dev/null)
            case "${code}" in ""|000) ;; *) break ;; esac
            sleep 1
        done
    fi

    # 8. Проверка: HTTPS отвечает, а порт Jackett слушает только localhost
    case "${code}" in
        ""|000)
            log "Jackett: после закрытия HTTP адрес HTTPS не ответил. Смотрите: journalctl -u jackett-tls -n 30 и journalctl -u jackett -n 30"
            echo -e "\033[0;31m❌ Jackett: HTTPS не ответил после перезапуска Jackett. Смотрите: journalctl -u jackett-tls -n 30 и journalctl -u jackett -n 30\033[0m"
            return 1
            ;;
    esac
    if ss -ltn 2>/dev/null | awk -v p=":${jk_port}" '$4 ~ p"$" && $4 !~ /^127\.0\.0\.1:/ {f=1} END{exit !f}'; then
        log "Jackett: порт ${jk_port} всё ещё слушает не только localhost."
        echo -e "\033[1;33m⚠️ Jackett: порт ${jk_port} всё ещё слушает снаружи (настройки изменены: ${edited}). Проверьте AllowExternal в ${cfg}.\033[0m"
    else
        # Обычный HTTP снаружи закрыт: убираем и правило UFW (запоминаем, чтобы вернуть при удалении HTTPS)
        if command -v ufw >/dev/null 2>&1 && ufw show added 2>/dev/null | grep -qxF "ufw allow ${jk_port}/tcp"; then
            if ufw --force delete allow "${jk_port}/tcp" >> "${LOG_FILE}" 2>&1; then
                echo "${jk_port}" > "${cert_dir}/ufw_closed_port"
                log "Jackett: правило UFW для порта ${jk_port}/tcp удалено."
            fi
        fi
    fi

    log "Jackett: HTTPS включён, адрес: https://${DOMAIN}:${tls_port}"
    echo -e "\033[0;32m✅ Jackett: HTTPS включён. Заходите по адресу: https://${DOMAIN}:${tls_port}\033[0m"
    echo "   Если ссылка сразу не открылась, подождите 1-2 минуты и обновите страницу: Jackett после перезапуска запускается не сразу."
    return 0
}

if systemctl cat jackett.service >/dev/null 2>&1; then
    log "7. Обнаружен Jackett. Устанавливаем сертификат и включаем HTTPS (через nginx)..."
    jackett_https
else
    log "7. Jackett не найден, пропускаем."
fi

# Веб-панель Minecraft: сертификат ставит и проверяет сам minecraft_bedrock.sh (его копия на сервере)
MC_SCRIPT="/usr/local/lib/minecraft_bedrock/minecraft_bedrock.sh"
if systemctl cat minecraft-panel.service >/dev/null 2>&1; then
    log "8. Обнаружена веб-панель Minecraft. Устанавливаем сертификат и включаем HTTPS..."
    if ! grep -q -- '--panel-https)' "${MC_SCRIPT}" 2>/dev/null; then
        log "Minecraft: копия скрипта старая, HTTPS не включаю."
        echo -e "\033[1;33m⚠️ Панель Minecraft: на сервере старая версия скрипта. Запустите minecraft_bedrock.sh, затем повторите это действие.\033[0m"
    elif bash "${MC_SCRIPT}" --panel-https "${DOMAIN}"; then
        log "Minecraft: HTTPS панели включён, сертификат обновлён."
    else
        log "Minecraft: HTTPS панели не включён. Смотрите: journalctl -u minecraft-panel -n 30"
    fi
else
    log "8. Веб-панель Minecraft не найдена, пропускаем."
fi

# Мониторинг сервера: сертификат ставит и проверяет сам monitoring.sh (его копия на сервере)
MON_SCRIPT="/usr/local/lib/monitoring/monitoring.sh"
if [[ -f /etc/systemd/system/server-monitoring.service && -f "${MON_SCRIPT}" ]]; then
    log "9. Обнаружен веб-сервер (состояние сервера). Устанавливаем сертификат и включаем HTTPS..."
    if bash "${MON_SCRIPT}" --https "${DOMAIN}"; then
        log "Веб-сервер: HTTPS включён, сертификат обновлён."
    else
        log "Веб-сервер: HTTPS не включён. Смотрите: journalctl -u server-monitoring -n 30"
    fi
else
    log "9. Веб-сервер (состояние сервера) не найден, пропускаем."
fi

log "====== Развертывание для ${DOMAIN} завершено. ======"; echo "" >> "${LOG_FILE}"
EOF
    chmod +x "${HOOK_SCRIPT_PATH}"
    LOGI "Hook-скрипт успешно создан/обновлен."
}

# --- Выбор провайдера и получение credentials ---
select_dns_provider() {
    local mode=$1  # "issue" или "sync"

    echo -e "${yellow}================================================================${plain}"
    echo -e "${yellow}       Выберите DNS-провайдера для выпуска сертификата:      ${plain}"
    echo -e "${yellow}================================================================${plain}"
    echo "1) Cloudflare (с поддержкой поддоменов *.domain)"
    echo "2) DuckDNS (только основной домен)"
    echo "3) deSEC (с поддержкой поддоменов *.domain)"
    echo "4) Dynu (с поддержкой поддоменов *.domain)"
    echo -e "${yellow}================================================================${plain}"
    read -p "Ваш выбор (1, 2, 3 или 4): " dns_choice
    echo ""

    CHALLENGE_ALIAS=""

    if [ "$dns_choice" == "1" ]; then
        DNS_PLUGIN="dns_cf"
        read -p "Введите ваш домен (например, domain.pp.ua): " TARGET_DOMAIN
        echo -e "Введите Cloudflare Global API Key:"
        read -r CF_GlobalKey
        read -p "Введите ваш email, привязанный к Cloudflare: " CF_AccountEmail
        export CF_Key="${CF_GlobalKey}"
        export CF_Email="${CF_AccountEmail}"

    elif [ "$dns_choice" == "2" ]; then
        DNS_PLUGIN="dns_duckdns"
        read -p "Введите ваш домен DuckDNS (например, vps.duckdns.org): " TARGET_DOMAIN
        echo -e "Введите ваш DuckDNS Token:"
        read -r DUCK_Token
        export DuckDNS_Token="${DUCK_Token}"

    elif [ "$dns_choice" == "3" ]; then
        DNS_PLUGIN="dns_desec"
        read -p "Введите ваш домен deSEC (например, domain.dedyn.io или subdomain.domain.dedyn.io): " TARGET_DOMAIN
        echo -e "Введите ваш deSEC Token:"
        read -r DEDYN_TOKEN
        export DEDYN_TOKEN="${DEDYN_TOKEN}"

        echo ""
        echo -e "${yellow}================================================================${plain}"
        echo -e "${yellow}   Это корневой домен или поддомен?                            ${plain}"
        echo -e "${yellow}================================================================${plain}"
        echo "1) Корневой домен (например domain.dedyn.io)"
        echo "2) Поддомен (например subdomain.domain.dedyn.io) - использовать challenge-alias"
        echo -e "${yellow}================================================================${plain}"
        read -p "Ваш выбор (1 или 2): " domain_type
        echo ""

        if [ "$domain_type" == "2" ]; then
            read -p "Введите корневой домен для challenge-alias (например domain.dedyn.io): " CHALLENGE_ALIAS
            ensure_desec_challenge_cname "${TARGET_DOMAIN}" "${CHALLENGE_ALIAS}" "${DEDYN_TOKEN}"
        fi

        cleanup_desec_txt "${TARGET_DOMAIN}" "${DEDYN_TOKEN}"

    elif [ "$dns_choice" == "4" ]; then
        DNS_PLUGIN="dns_dynu"
        read -p "Введите ваш домен Dynu (например, vps.dynu.net): " TARGET_DOMAIN
        echo -e "Введите ваш Dynu Client ID (OAuth2):"
        read -r DYNU_CLIENT_ID
        echo -e "Введите ваш Dynu Secret (OAuth2):"
        read -r DYNU_SECRET
        export Dynu_ClientId="${DYNU_CLIENT_ID}"
        export Dynu_Secret="${DYNU_SECRET}"

    else
        LOGE "Неверный выбор. Возврат в главное меню."
        return 1
    fi

    return 0
}

# --- Формирование команды выпуска сертификата ---
issue_certificate() {
    local domain=$1
    local renew_hook=$2
    local force_flag=$3  # "--force" или пусто

    # Сколько секунд ждать после добавления TXT-записи, прежде чем Let's Encrypt начнёт проверку
    local dns_sleep=60
    if [ "$DNS_PLUGIN" == "dns_desec" ]; then
        # У deSEC серверы имён получают запись не одновременно: при 60 секундах Let's Encrypt мог не увидеть её (No TXT record found)
        dns_sleep=240
        LOGD "deSEC: после добавления записей подождём ${dns_sleep} секунд, пока они дойдут до всех серверов deSEC (так надёжнее)."
    fi

    if [ "$dns_choice" == "2" ]; then
        # DuckDNS - без wildcard
        ~/.acme.sh/acme.sh --issue --dns "${DNS_PLUGIN}" \
            -d "${domain}" \
            --ecc --dnssleep "${dns_sleep}" \
            ${force_flag} \
            --renew-hook "${renew_hook}" --log
    elif [ -n "$CHALLENGE_ALIAS" ]; then
        # deSEC поддомен - с challenge-alias
        ~/.acme.sh/acme.sh --issue --dns "${DNS_PLUGIN}" \
            -d "${domain}" \
            -d "*.${domain}" \
            --challenge-alias "${CHALLENGE_ALIAS}" \
            --ecc --dnssleep "${dns_sleep}" \
            ${force_flag} \
            --renew-hook "${renew_hook}" --log
    else
        # Cloudflare, deSEC корневой, Dynu - с wildcard
        ~/.acme.sh/acme.sh --issue --dns "${DNS_PLUGIN}" \
            -d "${domain}" \
            -d "*.${domain}" \
            --ecc --dnssleep "${dns_sleep}" \
            ${force_flag} \
            --renew-hook "${renew_hook}" --log
    fi
}

# --- Уже выпущенные сертификаты (папки в /root/my_cert) ---
# Печатает по строке на сертификат: домен|дата окончания|сколько дней осталось (если срок определить не удалось: ?|?).
# Если сертификатов нет, ничего не печатает.
list_issued_certs() {
    local d f end end_ts days diff
    [[ -d "${CERT_BASE_DIR}" ]] || return 0
    for d in "${CERT_BASE_DIR}"/*/; do
        [[ -d "$d" ]] || continue
        f="${d}fullchain.pem"
        [[ -s "$f" ]] || continue
        end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
        end_ts=$(date -d "$end" +%s 2>/dev/null)
        if [[ -n "$end" && -n "$end_ts" ]]; then
            diff=$(( end_ts - $(date +%s) ))
            if (( diff < 0 )); then days=-1; else days=$(( diff / 86400 )); fi
            echo "$(basename "$d")|$(date -d "@${end_ts}" +%F)|${days}"
        else
            echo "$(basename "$d")|?|?"
        fi
    done
}

# Показывает выпущенные сертификаты (или что их нет)
print_cert_status() {
    local ind="${1:-   }" dom until days found=0
    while IFS='|' read -r dom until days; do
        [[ -z "$dom" ]] && continue
        found=1
        if [[ "$days" == "?" ]]; then
            echo -e "${ind}✅ ${dom}: сертификат есть (срок действия определить не удалось)"
        elif (( days < 0 )); then
            echo -e "${ind}❌ ${red}${dom}: срок действия истёк ${until}${plain}"
        elif (( days <= 14 )); then
            echo -e "${ind}⚠️ ${yellow}${dom}: действует до ${until}, осталось ${days} дн. (скоро истекает)${plain}"
        else
            echo -e "${ind}✅ ${green}${dom}${plain}: действует до ${until} (осталось ${days} дн.)"
        fi
    done < <(list_issued_certs)
    (( found )) || echo "${ind}Сертификат пока не выпущен."
}

# Перед повторным выпуском: если сертификат уже есть, говорим об этом и спрашиваем.
# Возвращает 0 (продолжать), если сертификатов нет или вы ответили y; иначе 1.
confirm_reissue_if_cert_exists() {
    local a
    [[ -n "$(list_issued_certs)" ]] || return 0
    echo ""
    echo -e "${yellow}⚠️ На этом сервере уже есть выпущенный сертификат:${plain}"
    print_cert_status
    echo "   Повторный выпуск обычно не нужен: acme.sh сам обновляет сертификат примерно через 60 дней после выпуска"
    echo "   (за ~30 дней до конца срока) и сам раскладывает его по программам."
    echo "   У Let's Encrypt есть лимит на выпуск одинаковых сертификатов (около 5 в неделю)."
    echo "   Если нужно только установить сертификат в новую программу, используйте пункт 2."
    read -p "Всё равно выпустить сертификат заново? [y/N, Enter = N (нет)]: " a
    [[ "$a" == "y" || "$a" == "Y" || "$a" == "д" || "$a" == "Д" ]]
}

ssl_cert_issue_and_deploy() {
    confirm_reissue_if_cert_exists || { echo "Отменено. Ничего не изменено."; return; }
    install_acme || { LOGE "Прерывание из-за ошибки установки acme.sh"; exit 1; }
    echo ""

    select_dns_provider "issue" || return

    create_renew_hook "${TARGET_DOMAIN}"

    LOGI "Запрашиваем сертификат для ${TARGET_DOMAIN} через ${DNS_PLUGIN}..."
    ~/.acme.sh/acme.sh --set-default-ca --server letsencrypt

    issue_certificate "${TARGET_DOMAIN}" "${HOOK_SCRIPT_PATH}" ""

    if [[ $? -ne 0 ]]; then
        LOGE "Ошибка выпуска сертификата"
        exit 1
    fi

    ~/.acme.sh/acme.sh --upgrade --auto-upgrade

    LOGI "Первичная установка сертификата во все обнаруженные службы..."
    "${HOOK_SCRIPT_PATH}" "${TARGET_DOMAIN}"

    echo -e "\n✅ ${green}Готово! Сертификат выпущен и автоматически развернут.${plain}"
}

sync_certificates() {
    LOGI "Синхронизация сертификатов с установленными приложениями..."
    CERT_BASE_DIR="/root/my_cert"

    if [[ ! -d "${CERT_BASE_DIR}" || -z "$(ls -A ${CERT_BASE_DIR})" ]]; then
        LOGE "Сертификаты еще не были выпущены. Сначала выполните пункт 1."
        return
    fi

    local domain
    domain=$(ls -t "${CERT_BASE_DIR}" | head -n 1)

    read -p "Введите домен для синхронизации [${domain}]: " input_domain
    domain=${input_domain:-$domain}

    if [[ -z "$domain" || ! -d "${CERT_BASE_DIR}/${domain}" ]]; then
        LOGE "Домен не найден. Убедитесь, что сертификат для этого домена был выпущен."
        return
    fi

    # Перевыпуск не нужен: сертификат уже выпущен, а acme.sh хранит только путь к hook-скрипту.
    # Достаточно заново создать hook (в нём список программ) и запустить его на существующем сертификате.
    if [[ ! -f ~/.acme.sh/acme.sh || ( ! -d ~/.acme.sh/${domain}_ecc && ! -d ~/.acme.sh/${domain} ) ]]; then
        LOGE "acme.sh не знает домен ${domain} (нет его данных в ~/.acme.sh). Выпустите сертификат заново: пункт 1."
        return
    fi

    echo ""
    create_renew_hook "$domain"

    LOGI "Запускаем развертывание сертификата для ${domain} (без перевыпуска)..."
    "${HOOK_SCRIPT_PATH}" "$domain"

    LOGI "Синхронизация завершена. Сертификат установлен во все обнаруженные службы."
}

# Выключает HTTPS в qBittorrent и удаляет его копию сертификата (иначе qBittorrent остался бы с путями к удалённым файлам)
remove_qbittorrent_https() {
    local qb_conf="/home/qbittorrent/.config/qBittorrent/qBittorrent.conf"
    local qb_cert_dir="/etc/qbittorrent-cert"
    local was=0
    [[ -d "${qb_cert_dir}" ]] || return 0
    LOGD "Отключаем HTTPS в qBittorrent и удаляем его копию сертификата..."
    if [[ -f "${qb_conf}" ]] && grep -q '^WebUI\\HTTPS\\' "${qb_conf}"; then
        systemctl is-active --quiet qbittorrent && was=1
        systemctl stop qbittorrent >/dev/null 2>&1
        sed -i '/^WebUI\\HTTPS\\Enabled=/d; /^WebUI\\HTTPS\\CertificatePath=/d; /^WebUI\\HTTPS\\KeyPath=/d' "${qb_conf}"
        (( was )) && systemctl start qbittorrent >/dev/null 2>&1
        LOGI "HTTPS в qBittorrent выключен, веб-интерфейс снова работает по http://."
    fi
    rm -rf "${qb_cert_dir}"
}

# Правит DAEMON_OPTIONS в torrserver.config: убирает параметры HTTPS, затем (если $2 не пусто) дописывает $2 в конец значения.
# При пустом $2 (отключение HTTPS) убирается и --force-https, иначе TorrServer не запустится без --ssl.
ts_set_ssl_opts() {
    local conf="$1"
    ADD="$2" awk -v sq="'" '
        BEGIN { add = ENVIRON["ADD"]; nq = "[^[:space:]\"" sq "]+" }
        /^DAEMON_OPTIONS=/ {
            line = $0
            gsub("[[:space:]]--sslport[ =]" nq, "", line)
            gsub("[[:space:]]--sslcert[ =]" nq, "", line)
            gsub("[[:space:]]--sslkey[ =]" nq, "", line)
            gsub("[[:space:]]--ssl[[:space:]]", " ", line)
            gsub("[[:space:]]--ssl\"", "\"", line)
            gsub("[[:space:]]--ssl" sq, sq, line)
            sub("[[:space:]]--ssl$", "", line)
            if (add == "") gsub("[[:space:]]--force-https", "", line)
            sub(/[[:space:]]+$/, "", line)
            if (add != "") {
                last = substr(line, length(line), 1)
                if (last == "\"" || last == sq) line = substr(line, 1, length(line) - 1) add last
                else line = line add
            }
            print line
            next
        }
        { print }
    ' "${conf}" > "${conf}.tmp" && cat "${conf}.tmp" > "${conf}"
    rm -f "${conf}.tmp"
}

# Выключает HTTPS в TorrServer, закрывает порт в UFW (если его открыл ssl.sh) и удаляет его копию сертификата
remove_torrserver_https() {
    local ts_conf="/opt/torrserver/torrserver.config"
    local ts_cert_dir="/etc/torrserver-cert"
    local ts_ks="/usr/local/sbin/torrserver-ks.sh"
    local was=0 uport
    [[ -d "${ts_cert_dir}" ]] || return 0
    LOGD "Отключаем HTTPS в TorrServer и удаляем его копию сертификата..."
    if [[ -f "${ts_conf}" ]] && grep -qE '^DAEMON_OPTIONS=.*--ssl' "${ts_conf}"; then
        systemctl is-active --quiet torrserver && was=1
        ts_set_ssl_opts "${ts_conf}" ""
        [[ -x "${ts_ks}" ]] && "${ts_ks}" up >/dev/null 2>&1
        (( was )) && systemctl restart torrserver >/dev/null 2>&1
        LOGI "HTTPS в TorrServer выключен, веб-интерфейс снова работает по http://. Если порт закрыт снаружи, откройте его: torrserver.sh, пункт 3 → 9."
    fi
    uport=$(cat "${ts_cert_dir}/ufw_port" 2>/dev/null)
    if [[ -n "${uport}" ]] && command -v ufw >/dev/null 2>&1; then
        ufw --force delete allow "${uport}/tcp" >/dev/null 2>&1
        LOGD "Порт ${uport}/tcp в UFW закрыт. В Security List / NSG Oracle Cloud его закройте вручную."
    fi
    rm -rf "${ts_cert_dir}"
}

# AdGuard Home: правка блока tls: в AdGuardHome.yaml (то же, что в hook-скрипте). pairs: строки «ключ=значение».
agh_tls_set() {
    local conf="$1" pairs="$2"
    PAIRS="${pairs}" awk '
        function flush(   i) { for (i = 1; i <= n; i++) if (!(ord[i] in seen)) print "  " ord[i] ": " val[ord[i]] }
        BEGIN {
            m = split(ENVIRON["PAIRS"], arr, "\n")
            for (i = 1; i <= m; i++) {
                p = index(arr[i], "=")
                if (p < 2) continue
                n++; ord[n] = substr(arr[i], 1, p - 1); val[ord[n]] = substr(arr[i], p + 1)
            }
        }
        /^tls:/ { intls = 1; had = 1; print; next }
        intls && /^[^[:space:]#]/ { flush(); intls = 0 }
        intls && $1 ~ /:$/ { k = $1; sub(/:$/, "", k); if (k in val) { print "  " k ": " val[k]; seen[k] = 1; next } }
        { print }
        END { if (intls) flush(); if (!had) { print "tls:"; flush() } }
    ' "${conf}" > "${conf}.tmp" && cat "${conf}.tmp" > "${conf}"
    rm -f "${conf}.tmp"
}
agh_tls_get() {
    awk -v k="$2" '/^tls:/{t=1;next} t&&/^[^[:space:]#]/{t=0} t&&$1==k":"{$1=""; sub(/^[[:space:]]+/,""); gsub(/"/,""); print; exit}' "$1" 2>/dev/null
}

# Выключает HTTPS в AdGuard Home (только если его включил ssl.sh: есть метка) и удаляет его копию сертификата
remove_adguard_https() {
    local cert_dir="/var/snap/adguard-home/common/certs"
    local conf="/var/snap/adguard-home/current/AdGuardHome.yaml"
    local was=0
    [[ -f "${cert_dir}/ssl_sh_https" ]] || return 0
    LOGD "Отключаем HTTPS в AdGuard Home и удаляем его копию сертификата..."
    if [[ -f "${conf}" && "$(agh_tls_get "${conf}" enabled)" == "true" ]]; then
        snap services adguard-home 2>/dev/null | awk 'NR>1{print $3}' | grep -qx 'active' && was=1
        snap stop adguard-home >/dev/null 2>&1
        agh_tls_set "${conf}" "$(printf '%s\n' 'enabled=false' 'certificate_path=""' 'private_key_path=""')"
        (( was )) && snap start adguard-home >/dev/null 2>&1
        LOGI "HTTPS в AdGuard Home выключен, веб-интерфейс снова работает по http://."
    fi
    rm -f "${cert_dir}/fullchain.pem" "${cert_dir}/private.key" "${cert_dir}/ssl_sh_https"
    rmdir "${cert_dir}" 2>/dev/null
}

# Какие программы на сервере используют nginx, кроме той, что удаляется сейчас ($1: jackett-tls или lampa).
# Печатает по строке «  • что именно» на каждую найденную программу; если таких нет, не печатает ничего.
nginx_other_users() {
    local skip="$1" f n found=0 pkgs
    if [[ "${skip}" != "lampa" ]] && [[ -e /etc/nginx/sites-available/lampa || -e /etc/nginx/sites-enabled/lampa ]]; then
        echo "  • Lampa (сайт /etc/nginx/sites-enabled/lampa)"; found=1
    fi
    if [[ "${skip}" != "jackett-tls" ]] && [[ -f /etc/systemd/system/jackett-tls.service || -f /etc/jackett-cert/nginx.conf ]]; then
        echo "  • HTTPS для Jackett (служба jackett-tls, конфиг /etc/jackett-cert/nginx.conf)"; found=1
    fi
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [[ -e "${f}" ]] || continue
        n=$(basename "${f}")
        case "${n}" in default|lampa) continue ;; esac
        echo "  • другой сайт nginx: ${f}"; found=1
    done
    pkgs=$(apt-cache rdepends --installed nginx 2>/dev/null | awk '/^  /{gsub(/[| ]/,""); print}' | grep -Ev '^(lib)?nginx' | sort -u | tr '\n' ' ')
    if [[ -n "${pkgs// /}" ]]; then
        echo "  • пакеты, которым нужен nginx: ${pkgs}"; found=1
    fi
    if (( ! found )) && [[ "${skip}" != "lampa" ]] && systemctl is-active --quiet nginx 2>/dev/null; then
        echo "  • стандартная служба nginx запущена (возможно, её использует другая программа)"
    fi
}

# Удаляет пакет nginx. Если им пользуются другие программы, показывает какие, предупреждает и спрашивает подтверждение
# (Enter = нет). Возвращает 0, если пакет удалён, и 1, если оставлен. $1: что удаляется сейчас (jackett-tls или lampa).
purge_nginx_checked() {
    local others a
    others=$(nginx_other_users "$1")
    if [[ -n "${others}" ]]; then
        echo -e "${yellow}⚠️ Пакет nginx нужен и другим программам на этом сервере:${plain}"
        echo "${others}"
        echo "   Если удалить пакет, эти программы перестанут работать."
        read -p "Всё равно удалить пакет nginx? [y/N, Enter = N (нет, оставить)]: " a
        if [[ "${a}" != "y" && "${a}" != "Y" && "${a}" != "д" && "${a}" != "Д" ]]; then
            LOGD "Пакет nginx оставлен."
            return 1
        fi
    fi
    DEBIAN_FRONTEND=noninteractive apt-get purge -y 'nginx*' >/dev/null 2>&1
    return 0
}

# Выключает HTTPS-прокси Jackett (nginx), возвращает прежние настройки Jackett (обычный HTTP снаружи),
# закрывает порт HTTPS в UFW (если его открыл ssl.sh), возвращает правило UFW для порта Jackett и удаляет копию сертификата
remove_jackett_https() {
    local cert_dir="/etc/jackett-cert"
    local unit="/etc/systemd/system/jackett-tls.service"
    local user cfg prev_ext prev_url uport cport tmp was=0 restored=0
    [[ -d "${cert_dir}" || -f "${unit}" ]] || return 0
    LOGD "Отключаем HTTPS в Jackett и удаляем его копию сертификата..."

    systemctl stop jackett-tls >/dev/null 2>&1
    systemctl disable jackett-tls >/dev/null 2>&1
    rm -f "${unit}"
    systemctl daemon-reload >/dev/null 2>&1

    # Настройки Jackett: возвращаем то, что было до HTTPS
    if systemctl cat jackett.service >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && [[ -f "${cert_dir}/prev_allow_external" ]]; then
        user=$(systemctl show -p User --value jackett 2>/dev/null)
        if [[ -z "${user}" ]] || ! id -u "${user}" >/dev/null 2>&1; then user=root; fi
        cfg="$(getent passwd "${user}" | cut -d: -f6)/.config/Jackett/ServerConfig.json"
        if [[ -s "${cfg}" ]]; then
            prev_ext=$(cat "${cert_dir}/prev_allow_external" 2>/dev/null)
            [[ "${prev_ext}" == "false" ]] || prev_ext=true
            prev_url=$(cat "${cert_dir}/prev_base_url" 2>/dev/null)
            systemctl is-active --quiet jackett && was=1
            systemctl stop jackett >/dev/null 2>&1
            tmp=$(mktemp)
            if jq --argjson e "${prev_ext}" --arg u "${prev_url}" '.AllowExternal=$e | .BaseUrlOverride=$u' "${cfg}" > "${tmp}" 2>/dev/null && [[ -s "${tmp}" ]]; then
                cat "${tmp}" > "${cfg}"      # cat сохраняет владельца и права файла
                restored=1
            else
                LOGE "Не удалось вернуть настройки Jackett в ${cfg}. Проверьте AllowExternal и Base URL override вручную."
            fi
            rm -f "${tmp}"
            (( was )) && systemctl start jackett >/dev/null 2>&1
            (( restored )) && LOGI "Jackett: настройки возвращены, веб-интерфейс снова работает по http:// (AllowExternal=${prev_ext})."
        fi
    fi

    if command -v ufw >/dev/null 2>&1; then
        uport=$(cat "${cert_dir}/ufw_port" 2>/dev/null)
        if [[ -n "${uport}" ]]; then
            ufw --force delete allow "${uport}/tcp" >/dev/null 2>&1
            LOGD "Порт ${uport}/tcp в UFW закрыт. В Security List / NSG Oracle Cloud его закройте вручную."
        fi
        cport=$(cat "${cert_dir}/ufw_closed_port" 2>/dev/null)
        if [[ -n "${cport}" ]] && systemctl cat jackett.service >/dev/null 2>&1; then
            ufw allow "${cport}/tcp" >/dev/null 2>&1
            LOGD "Порт ${cport}/tcp в UFW открыт обратно (как было до HTTPS). В Security List / NSG Oracle Cloud откройте его вручную, если нужен доступ по HTTP."
        fi
    fi

    if [[ -f "${cert_dir}/pkg_nginx_added" ]]; then
        LOGD "Проверяем пакет nginx (его поставил ssl.sh): не нужен ли он другим программам..."
        purge_nginx_checked jackett-tls && LOGD "Пакет nginx удалён."
    fi
    if [[ -f "${cert_dir}/pkg_stunnel_added" ]]; then
        LOGD "Удаляем пакет stunnel4 (его поставила прежняя версия ssl.sh)..."
        DEBIAN_FRONTEND=noninteractive apt-get purge -y stunnel4 >/dev/null 2>&1
    fi
    rm -rf "${cert_dir}"
}

# Возвращает веб-панель Minecraft на http:// и удаляет её копию сертификата
remove_minecraft_https() {
    local mc_script="/usr/local/lib/minecraft_bedrock/minecraft_bedrock.sh"
    systemctl cat minecraft-panel.service >/dev/null 2>&1 || return 0
    grep -q -- '--panel-https)' "${mc_script}" 2>/dev/null || return 0
    LOGD "Отключаем HTTPS в веб-панели Minecraft..."
    bash "${mc_script}" --panel-https off
}

# Возвращает мониторинг сервера на http:// и удаляет его копию сертификата
remove_monitoring_https() {
    local mon_script="/usr/local/lib/monitoring/monitoring.sh"
    [[ -f /etc/systemd/system/server-monitoring.service && -f "${mon_script}" ]] || return 0
    LOGD "Отключаем HTTPS в веб-сервере (состояние сервера)..."
    bash "${mon_script}" --https off
}

remove_acme() {
    LOGI "Начинаем удаление acme.sh..."
    remove_qbittorrent_https
    remove_adguard_https
    remove_torrserver_https
    remove_jackett_https
    remove_minecraft_https
    remove_monitoring_https
    if [ -f "$HOME/.acme.sh/acme.sh" ]; then
        ~/.acme.sh/acme.sh --uninstall
        LOGI "acme.sh и задача cron успешно удалены."
    else
        LOGI "acme.sh не найден, пропущено."
    fi

    LOGD "Удаляем оставшиеся файлы и папки..."
    rm -rf "$HOME/.acme.sh"
    rm -rf "/root/my_cert"

    if [ -f "${HOOK_SCRIPT_PATH}" ]; then
        rm -f "${HOOK_SCRIPT_PATH}"
        LOGI "Удален hook-скрипт: ${HOOK_SCRIPT_PATH}"
    fi

    LOGI "Удаление завершено."
}

show_cert_path() {
    CERT_BASE_DIR="/root/my_cert"
    if [[ ! -d "${CERT_BASE_DIR}" || -z "$(ls -A ${CERT_BASE_DIR})" ]]; then
        LOGE "Папка ${CERT_BASE_DIR} не найдена или пуста. Сначала выпустите сертификат (пункт 1)."
        return
    fi

    echo "Доступные файлы сертификата:"
    find "${CERT_BASE_DIR}" -type f -printf "   %p\n"
}

# --- СТАТУС ПРОГРАММ И HTTPS ---
APPS_LIST=("Nextcloud" "AdGuard Home" "3X-UI" "qBittorrent" "TorrServer" "Jackett" "Minecraft" "Web сервер")

# Отвечает ли порт по HTTPS (проверка с самого сервера, имя в сертификате не проверяем)
https_answers() {
    local c
    c=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://127.0.0.1:$1/" 2>/dev/null)
    case "${c}" in ""|000) return 1 ;; *) return 0 ;; esac
}

# Определяет по настройкам программы $1: APP_STATE = none (не установлена) | off | on | unknown, APP_PORT = порт HTTPS (если известен)
app_https_state() {
    local name="$1" f v en pt out
    APP_STATE="none"; APP_PORT=""
    case "${name}" in
        "Nextcloud")
            [[ -d /var/snap/nextcloud/ ]] || return 0
            APP_STATE="off"
            APP_PORT=$(snap get nextcloud ports.https 2>/dev/null | head -n 1)
            [[ "${APP_PORT}" =~ ^[0-9]+$ ]] || APP_PORT=443
            if [[ -s /var/snap/nextcloud/current/certs/custom/fullchain.pem ]] || [[ -n "$(ls -A /var/snap/nextcloud/current/certs/live 2>/dev/null)" ]]; then
                APP_STATE="on"
            fi
            ;;
        "AdGuard Home")
            [[ -d /var/snap/adguard-home/ ]] || return 0
            APP_STATE="off"; APP_PORT=443
            f="/var/snap/adguard-home/current/AdGuardHome.yaml"
            if [[ -f "${f}" ]]; then
                v=$(awk '/^tls:/{t=1;next} t&&/^[^[:space:]#]/{t=0} t&&$1=="enabled:"{e=$2} t&&$1=="port_https:"{p=$2} END{print e" "p}' "${f}" 2>/dev/null)
                read -r en pt <<< "${v}"
                [[ "${pt}" =~ ^[0-9]+$ ]] && APP_PORT="${pt}"
                [[ "${en}" == "true" && "${pt}" != "0" ]] && APP_STATE="on"
            fi
            ;;
        "3X-UI")
            [[ -f /usr/local/x-ui/x-ui ]] || return 0
            APP_STATE="unknown"
            out=$(timeout 10 /usr/local/x-ui/x-ui setting -getCert true 2>/dev/null)
            if echo "${out}" | grep -qiE '^[[:space:]]*cert[[:space:]]*:'; then
                v=$(echo "${out}" | grep -oiP '^\s*cert\s*:\s*\K.*' | head -n 1 | tr -d '[:space:]')
                if [[ -n "${v}" ]]; then APP_STATE="on"; else APP_STATE="off"; fi
                if [[ "${APP_STATE}" == "on" ]]; then
                    APP_PORT=$(timeout 10 /usr/local/x-ui/x-ui setting -show true 2>/dev/null | grep -oiP '^\s*port\s*:\s*\K\d+' | head -n 1)
                fi
            fi
            ;;
        "qBittorrent")
            [[ -f /etc/systemd/system/qbittorrent.service ]] || return 0
            APP_STATE="off"
            f="/home/qbittorrent/.config/qBittorrent/qBittorrent.conf"
            if [[ -f "${f}" ]] && grep -q '^WebUI\\HTTPS\\Enabled=true' "${f}"; then
                APP_STATE="on"
                APP_PORT=$(grep -oP '^WebUI\\Port=\K[0-9]+' "${f}" | head -n 1)
                APP_PORT="${APP_PORT:-8080}"
            fi
            ;;
        "TorrServer")
            systemctl cat torrserver.service >/dev/null 2>&1 || return 0
            APP_STATE="off"
            f="/opt/torrserver/torrserver.config"
            if [[ -f "${f}" ]] && grep -qE '^DAEMON_OPTIONS=.*--ssl([[:space:]"'"'"']|$)' "${f}"; then
                APP_STATE="on"
                APP_PORT=$(grep -oP '(?<=--sslport )\d+' "${f}" | head -n 1)
                APP_PORT="${APP_PORT:-8091}"
            fi
            ;;
        "Jackett")
            systemctl cat jackett.service >/dev/null 2>&1 || return 0
            APP_STATE="off"
            if [[ -f /etc/systemd/system/jackett-tls.service && -f /etc/jackett-cert/domain ]]; then
                APP_STATE="on"
                APP_PORT=$(awk '$1=="listen"{print $2; exit}' /etc/jackett-cert/nginx.conf 2>/dev/null)
                APP_PORT="${APP_PORT:-9118}"
            fi
            ;;
        "Minecraft")
            systemctl cat minecraft-panel.service >/dev/null 2>&1 || return 0
            APP_STATE="off"
            f="/etc/minecraft_panel/config.json"
            if [[ -n "$(jq -r '.domain // empty' "${f}" 2>/dev/null)" ]]; then
                APP_STATE="on"
                APP_PORT=$(jq -r '.port // empty' "${f}" 2>/dev/null)
            fi
            ;;
        "Web сервер")
            [[ -f /etc/systemd/system/server-monitoring.service ]] || return 0
            APP_STATE="off"
            f="/etc/monitoring/config"
            if grep -q '^DOMAIN=.' "${f}" 2>/dev/null; then
                APP_STATE="on"
                APP_PORT=$(sed -n 's/^PORT=//p' "${f}")
            fi
            ;;
    esac
}

# Считает программы: APPS_INST (установлено) и APPS_HTTPS (из них с включённым HTTPS). Порты и ответы не проверяет.
count_apps_https() {
    local n
    APPS_INST=0; APPS_HTTPS=0
    for n in "${APPS_LIST[@]}"; do
        app_https_state "$n"
        [[ "${APP_STATE}" == "none" ]] && continue
        APPS_INST=$((APPS_INST + 1))
        [[ "${APP_STATE}" == "on" ]] && APPS_HTTPS=$((APPS_HTTPS + 1))
    done
}

# Одна строка для шапки меню
print_apps_summary() {
    count_apps_https
    if (( APPS_INST == 0 )); then
        echo " Программы с HTTPS: подходящих программ на сервере не найдено"
    elif (( APPS_HTTPS == APPS_INST )); then
        echo -e " Программы с HTTPS: ${green}${APPS_HTTPS} из ${APPS_INST}${plain} установленных (подробно: пункт 5)"
    else
        echo -e " Программы с HTTPS: ${yellow}${APPS_HTTPS} из ${APPS_INST}${plain} установленных (подробно: пункт 5)"
    fi
}

# Пункт 5: таблица по всем программам, которые знает скрипт
show_apps_status() {
    local n pad st
    echo ""
    LOGI "Программы на этом сервере и HTTPS:"
    echo ""
    for n in "${APPS_LIST[@]}"; do
        app_https_state "$n"
        printf -v pad '%-14s' "$n"
        [[ "$n" == "Web сервер" ]] && pad="Web сервер    "   # printf считает байты, кириллицу выравниваем сами
        case "${APP_STATE}" in
            none)
                echo -e " ${pad}не установлен   -"
                continue
                ;;
        esac
        st="установлен      "
        case "${APP_STATE}" in
            on)
                if [[ -n "${APP_PORT}" ]] && ! https_answers "${APP_PORT}"; then
                    echo -e " ${pad}${st}${red}HTTPS: включён (${APP_PORT}), но не отвечает${plain}"
                elif [[ -n "${APP_PORT}" ]]; then
                    echo -e " ${pad}${st}${green}HTTPS: включён (${APP_PORT})${plain}"
                else
                    echo -e " ${pad}${st}${green}HTTPS: включён${plain}"
                fi
                ;;
            off)     echo -e " ${pad}${st}${yellow}HTTPS: выключен${plain}" ;;
            *)       echo -e " ${pad}${st}${yellow}HTTPS: неизвестно${plain}" ;;
        esac
    done
    echo ""
    echo "   Включить HTTPS в программе: пункт 2 (сертификат должен быть уже выпущен, пункт 1)."
    echo "   Если написано «не отвечает»: служба остановлена или порт занят, смотрите журнал программы (journalctl -u название_службы)."
}

# --- ГЛАВНОЕ МЕНЮ ---
while true; do
    echo -e "\n${yellow}================================================================${plain}"
    echo -e "${yellow} Управление SSL сертификатами (Cloudflare, DuckDNS, deSEC, Dynu)${plain}"
    echo -e "${yellow}================================================================${plain}"
    echo " Сертификаты на этом сервере:"
    print_cert_status " "
    print_apps_summary
    echo -e "${yellow}================================================================${plain}"
    echo "1. Установить/Перевыпустить сертификат"
    echo "2. Синхронизировать сертификаты с приложениями (после установки нового ПО)"
    echo "3. Показать путь к файлам сертификата"
    echo "4. Полностью удалить acme.sh, сертификаты и все настройки"
    echo "5. Статус программ и HTTPS (где установлен сертификат)"
    echo "0. Выйти"
    echo -e "${yellow}================================================================${plain}"
    read -p "Введите номер действия (0-5): " choice
    case "$choice" in
        1) ssl_cert_issue_and_deploy ;;
        2) sync_certificates ;;
        3) show_cert_path ;;
        4) remove_acme ;;
        5) show_apps_status ;;
        0) echo "Выход..."; exit 0 ;;
        *) echo -e "${red}⚠️ Неверный ввод! Пожалуйста, выберите от 0 до 5.${plain}" ;;
    esac
done
