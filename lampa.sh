#!/bin/bash

# Получаем реальный путь к скрипту
SCRIPT_PATH=$(realpath "$0")

# Удаляем скрипт после завершения
trap 'rm -f "$SCRIPT_PATH"' EXIT

INSTALL_DIR="/var/www/lampa" # Директория для готовых файлов Lampa (веб-сервер)
SOURCE_DIR="/opt/lampa" # Директория для клонированного репозитория (с готовыми файлами)
NGINX_CONF_NAME="lampa" # Имя файла конфигурации Nginx
NGINX_SITES_AVAILABLE="/etc/nginx/sites-available"
NGINX_SITES_ENABLED="/etc/nginx/sites-enabled"
NGINX_CONF_FILE="$NGINX_SITES_AVAILABLE/$NGINX_CONF_NAME"
REPO_URL="https://github.com/yumata/lampa.git" # Репозиторий с ГОТОВЫМИ файлами Lampa
DEFAULT_PORT=80 # Порт по умолчанию
LOG_FILE="/root/lampa_update.log" # Лог файл для автообновления
CRON_MARKER="# LAMPACRON_GITHUB_AUTOUPDATE" # Маркер для cron задачи
LAMPA_UPDATER="/usr/local/sbin/lampa-update.sh" # Скрипт автообновления: создаётся на сервере при установке
TARGET_BRANCH="main" # Ветка репозитория Lampa, из которой идёт обновление
# URL скрипта установки Torrserver
TORRSERVER_SCRIPT_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/torrserver.sh"

# Уведомления из колокольчика Lampa (аккаунт CUB) в Telegram
NOTIFY_CONF="/etc/lampa-notify.conf"                 # настройки: бот Telegram и токен CUB (права 600)
NOTIFY_WORKER="/usr/local/sbin/lampa-notify.sh"      # рабочий скрипт: создаётся на сервере при настройке
NOTIFY_STATE_DIR="/var/lib/lampa-notify"             # что уже отправлено (seen) и рабочее зеркало CUB (domain)
NOTIFY_LOG="/var/log/lampa-notify.log"
NOTIFY_UNIT_DIR="/etc/systemd/system"
NOTIFY_STATE_FILE="/etc/lampa-notify.state"          # NOTIFY_PKGS=: пакет jq, если его поставил этот скрипт (отдельно от учёта Lampa)
NOTIFY_UNIT="lampa-notify"                           # службы lampa-notify.service и lampa-notify.timer
NOTIFY_BOT_UNIT="lampa-notify-bot"                   # служба бота: кнопки и настройки в Telegram (слушает бота)
NOTIFY_WS_UNIT="lampa-notify-ws"                     # служба сокета Lampa: премьеры (то, что в колокольчике на вкладке «Lampa»)
NOTIFY_WS_PY="/usr/local/sbin/lampa-notify-ws.py"    # слушатель сокета (Python 3, только стандартная библиотека)
NOTIFY_EVERY="10min"                                 # как часто проверять колокольчик (для systemd)
NOTIFY_EVERY_TXT="10 минут"                          # то же словами, для сообщений на экране

# Синхронизация Lampa между устройствами (пункт 7): своя маленькая служба, данные в одном файле
SYNC_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main"
SYNC_SVC="lampa-sync"                                # служба и пользователь, под которым она работает
SYNC_DIR="/usr/local/lib/lampa-sync"                 # программа lampa_sync.py
SYNC_CONF="/etc/lampa-sync"                          # порт, домен, копия сертификата
SYNC_STATE="/var/lib/lampa-sync"                     # data.db: места остановки и подключённые устройства
SYNC_UNIT="/etc/systemd/system/lampa-sync.service"
SYNC_PORT=8097                                       # первый порт, который пробуем при установке

# Проверка запуска от root
if [[ $EUID -ne 0 ]]; then
    echo "❌ Ошибка: Этот скрипт должен выполняться от root!"
    echo "ℹ️ Пожалуйста, переключитесь на root ('su -' или 'sudo -i') и запустите заново."
    exit 1
fi

# --- Учёт того, что поставил скрипт (нужен для удаления по компонентам) ---
STATE_FILE="/etc/lampa-setup.state"
PKGS_ADDED=""   # пакеты, которых не было до установки Lampa (в том числе nginx)

load_state() { [[ -f "$STATE_FILE" ]] && source "$STATE_FILE"; }
save_state() {
    echo "PKGS_ADDED=$(printf '%q' "$PKGS_ADDED")" > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}
load_state

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

# Вопрос с ответом y/N (Enter = нет)
ask_no() {
    local a
    read -rp "$1 [y/N, Enter = N (нет)]: " a
    [[ "$a" =~ ^[YyДд]$ ]]
}

# Вопрос с ответом Y/n (Enter = да)
ask_yes() {
    local a
    read -rp "$1 [Y/n, Enter = Y (да)]: " a
    [[ ! "$a" =~ ^[NnНн]$ ]]
}

# Порт, на котором Lampa слушает в nginx (пусто, если конфига нет)
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'      # цвета шапки меню
lampa_port() {
    awk '$1=="listen" && $2 ~ /^[0-9]+;$/ {gsub(";","",$2); print $2; exit}' "$NGINX_CONF_FILE" 2>/dev/null
}

# Какие программы на сервере используют nginx, кроме Lampa (она удаляется сейчас).
# Печатает по строке «  • что именно» на каждую найденную программу; если таких нет, не печатает ничего.
nginx_other_users() {
    local f n found=0 pkgs
    if [[ -f /etc/systemd/system/jackett-tls.service || -f /etc/jackett-cert/nginx.conf ]]; then
        echo "  • HTTPS для Jackett (служба jackett-tls, конфиг /etc/jackett-cert/nginx.conf)"; found=1
    fi
    if [[ -f /etc/systemd/system/web-names.service ]]; then
        echo "  • красивые адреса программ (служба web-names, ssl.sh)"; found=1
    fi
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [[ -e "$f" ]] || continue
        n=$(basename "$f")
        case "$n" in default|"$NGINX_CONF_NAME") continue ;; esac
        echo "  • другой сайт nginx: $f"; found=1
    done
    pkgs=$(apt-cache rdepends --installed nginx 2>/dev/null | awk '/^  /{gsub(/[| ]/,""); print}' | grep -Ev '^(lib)?nginx' | sort -u | tr '\n' ' ')
    if [[ -n "${pkgs// /}" ]]; then
        echo "  • пакеты, которым нужен nginx: ${pkgs}"; found=1
    fi
}

# Удаляет пакет nginx. Если им пользуются другие программы, показывает какие, предупреждает и спрашивает подтверждение
# (Enter = нет). Возвращает 0, если пакет удалён, и 1, если оставлен.
purge_nginx_checked() {
    local others
    others=$(nginx_other_users)
    if [[ -n "$others" ]]; then
        echo "⚠️ Пакет nginx нужен и другим программам на этом сервере:"
        echo "$others"
        echo "   Если удалить пакет, эти программы перестанут работать."
        if ! ask_no "Всё равно удалить пакет nginx?"; then
            echo "ℹ️ Пакет nginx оставлен."
            return 1
        fi
    fi
    systemctl stop nginx &> /dev/null
    apt-get purge -y 'nginx*' > /dev/null 2>&1
    return 0
}

# Проверка доступности порта
is_port_available() {
    local port="$1"
    if ss -tuln | grep -q ":$port\\s"; then
        return 1 # Порт занят
    else
        return 0 # Порт свободен
    fi
}

# Запрос порта у пользователя
ask_for_port() {
    local chosen_port=$DEFAULT_PORT
    while true; do
        read -p "Введите порт для Lampa (по умолчанию ${DEFAULT_PORT}): " input_port
        chosen_port=${input_port:-$DEFAULT_PORT}
        if ! [[ "$chosen_port" =~ ^[0-9]+$ ]]; then
            echo "❌ Ошибка: Введите корректный номер порта (число)."
            continue
        fi
        if [[ "$chosen_port" -lt 1 || "$chosen_port" -gt 65535 ]]; then
            echo "❌ Ошибка: Порт должен быть в диапазоне 1-65535."
            continue
        fi
        if is_port_available "$chosen_port"; then
            break # Просто выходим из цикла
        else
            echo "⚠️ Порт ${chosen_port} уже используется. Пожалуйста, выберите другой."
            if [[ "$chosen_port" -ne "$DEFAULT_PORT" ]]; then
                DEFAULT_PORT=$chosen_port
            fi
        fi
    done
    echo "$chosen_port"
}

# Создаёт на сервере скрипт автообновления Lampa (его запускает cron, из интернета он не скачивается)
write_lampa_updater() {
    {
        echo '#!/bin/bash'
        printf 'SOURCE_DIR=%q\nINSTALL_DIR=%q\nREPO_URL=%q\nTARGET_BRANCH=%q\n' \
            "$SOURCE_DIR" "$INSTALL_DIR" "$REPO_URL" "$TARGET_BRANCH"
        cat <<'UPDATER_EOF'

echo ""
echo "🔄 [$(date '+%Y-%m-%d %H:%M:%S')] Запуск автообновления Lampa..."

# 1. Переход в директорию / клонирование при необходимости
if ! cd "${SOURCE_DIR}" &> /dev/null; then
  rm -rf "${SOURCE_DIR}"
  git clone --quiet "${REPO_URL}" "${SOURCE_DIR}" || {
    echo "❌ [$(date '+%F %T')] Ошибка: Не удалось клонировать ${REPO_URL}."
    exit 1
  }
  cd "${SOURCE_DIR}" || {
    echo "❌ [$(date '+%F %T')] Ошибка: Не удалось перейти в ${SOURCE_DIR} после клонирования."
    exit 1
  }
fi

# 2. Обновление локального репозитория
git fetch origin || {
  echo "❌ [$(date '+%F %T')] Ошибка: 'git fetch' не удался."
  exit 1
}
git reset --hard "origin/${TARGET_BRANCH}" || {
  echo "❌ [$(date '+%F %T')] Ошибка: 'git reset --hard' не удался."
  exit 1
}
git clean -fdx

# 3. Копирование обновлённых файлов
if [[ -d "${INSTALL_DIR}" ]]; then
  rm -rf "${INSTALL_DIR}"/* || {
    echo "❌ [$(date '+%F %T')] Не удалось очистить ${INSTALL_DIR}."
    exit 1
  }
else
  mkdir -p "${INSTALL_DIR}" || {
    echo "❌ [$(date '+%F %T')] Не удалось создать ${INSTALL_DIR}."
    exit 1
  }
fi

shopt -s dotglob
cp -r ./* "${INSTALL_DIR}/" || {
  echo "❌ [$(date '+%F %T')] Не удалось скопировать файлы."
  shopt -u dotglob
  exit 1
}
shopt -u dotglob
rm -rf "${INSTALL_DIR}/.git"

# 4. Права
chown -R www-data:www-data "$INSTALL_DIR" &> /dev/null
chmod -R 755 "$INSTALL_DIR" &> /dev/null

echo "✅ [$(date '+%Y-%m-%d %H:%M:%S')] Автообновление Lampa завершено успешно."
echo ""
exit 0
UPDATER_EOF
    } > "$LAMPA_UPDATER" || return 1
    chmod 755 "$LAMPA_UPDATER"
}

# Функция установки Lampa
install_lampa_simple() {
    echo ""
    echo "Установка Lampa"

    # Проверка существующей установки
    if [[ -d "$INSTALL_DIR" || -f "$NGINX_CONF_FILE" || -d "$SOURCE_DIR" ]]; then
        read -p "Похоже, Lampa уже установлена. Переустановить? (y/N): " confirm
        if [[ ! "$confirm" =~ ^[YyДд]$ ]]; then # Добавим русские 'Д/д'
            echo "Отмена переустановки."
            return 1 # Возвращаем код ошибки для индикации отмены
        fi
        echo "Продолжение переустановки..."
        # Вызываем удаление без подтверждения, проверяем результат
        if ! uninstall_lampa_internal "skip_confirmation"; then
            echo "❌ Ошибка во время удаления предыдущей версии. Установка прервана."
            return 1
        fi
    fi

    # Проверка и остановка Nginx
    if systemctl is-active --quiet nginx; then
        systemctl stop nginx || { echo "❌ ОШИБКА: Не удалось остановить Nginx!"; return 1; }
    fi

    # Выбор порта
    local nginx_port
    echo ""
    echo "Запрос порта для Nginx..."
    nginx_port=$(ask_for_port) # Получаем ТОЛЬКО номер порта
    if [[ -z "$nginx_port" ]]; then
        echo "❌ Ошибка: Порт не был определен."; return 1;
    fi
    # Выводим сообщение об успехе ЗДЕСЬ:
    echo "✅ Порт ${nginx_port} выбран и свободен."

    # Установка минимально необходимых пакетов
    echo ""
    echo "Обновление списка пакетов и установка зависимостей..."
    export DEBIAN_FRONTEND=noninteractive # Как в примере, для неинтерактивной установки
    # Скрываем вывод apt update, но выводим apt install
    apt update > /dev/null
    # Запоминаем пакеты, которых раньше не было: при удалении Lampa предложим убрать только их
    local pkg newly=()
    for pkg in git nginx curl wget ca-certificates; do
        pkg_installed "$pkg" || newly+=("$pkg")
    done
    apt install -y git nginx curl wget ca-certificates || { echo "❌ ОШИБКА: Не удалось установить пакеты."; return 1; }
    for pkg in "${newly[@]}"; do
        if pkg_installed "$pkg" && [[ " $PKGS_ADDED " != *" $pkg "* ]]; then
            PKGS_ADDED="${PKGS_ADDED:+$PKGS_ADDED }$pkg"
        fi
    done
    save_state

    # Клонирование репозитория с ГОТОВЫМИ файлами
    echo ""
    echo "Клонирование готовых файлов Lampa"
    if [[ -d "$SOURCE_DIR" ]]; then
        rm -rf "$SOURCE_DIR"
    fi
    # Используем git clone, проверяем результат
    git clone "${REPO_URL}" "${SOURCE_DIR}" || { echo "❌ ОШИБКА: 'git clone' не удался."; return 1; }

    # Подготовка веб-директории и копирование
    echo ""
    echo "Создание/очистка директории веб-сервера: ${INSTALL_DIR}"
    mkdir -p "$INSTALL_DIR" || { echo "❌ Не удалось создать ${INSTALL_DIR}"; return 1; }
    rm -rf "${INSTALL_DIR}"/* || { echo "❌ Не удалось очистить ${INSTALL_DIR}"; return 1; }
    echo "Копирование ГОТОВЫХ файлов Lampa в ${INSTALL_DIR}..."
    shopt -s dotglob # Включаем копирование скрытых файлов
    cp -r "${SOURCE_DIR}"/* "${INSTALL_DIR}/" || { echo "❌ Не удалось скопировать файлы Lampa."; shopt -u dotglob; return 1; }
    shopt -u dotglob # Выключаем обратно
    rm -rf "${INSTALL_DIR}/.git" # Удаляем .git из целевой директории

    # Настройка Nginx (остается такой же)
    echo ""
    echo "Настройка Nginx..."
    rm -f "$NGINX_SITES_ENABLED/default" "$NGINX_SITES_ENABLED/$NGINX_CONF_NAME"
    # Создание конфига Nginx
    cat << EOF > "$NGINX_CONF_FILE"
server {
    listen ${nginx_port};
    listen [::]:${nginx_port};
    server_name _;
    root ${INSTALL_DIR};
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
    # Подобные заголовки "разрешают все", что может быть вопросом безопасности,
    # но они необходимы для некоторых функций Lampa
    add_header Access-Control-Allow-Origin "*";
    add_header Access-Control-Allow-Headers "*";
    add_header Access-Control-Allow-Methods "*";
}
EOF
    if [ $? -ne 0 ]; then
        echo "❌ ОШИБКА: Не удалось создать файл Nginx конфигурации!"
        return 1
    fi
    
    # Проверка конфигурации и связывание её
    ln -sf "$NGINX_CONF_FILE" "$NGINX_SITES_ENABLED/$NGINX_CONF_NAME" || {
        echo "❌ ОШИБКА: Не удалось создать символическую ссылку в sites-enabled!";
        return 1;
    }

    if ! nginx -t; then
        echo "❌ ОШИБКА: Неверная конфигурация Nginx!"
        return 1
    fi

    # Запуск Nginx
    echo ""
    echo "Запуск Nginx..."
    systemctl restart nginx || {
        echo "❌ ОШИБКА: Не удалось запустить Nginx!";
        return 1;
    }

    # Добавление правила UFW, если UFW установлен и активен
    echo ""
    echo "Настройка UFW..."
    if command -v ufw &> /dev/null; then
        if ufw status | grep -q "Status: active"; then
            # Сначала удалим старое правило на всякий случай
            ufw delete allow proto tcp to any port "${nginx_port}" comment 'Lampa HTTP' &> /dev/null
            ufw allow "${nginx_port}/tcp" comment "Lampa HTTP" || echo "⚠️ Не удалось добавить правило UFW."
            echo "✅ Правило UFW для TCP ${nginx_port} добавлено."
        else
            echo "ℹ️ UFW установлен, но не активен. Правило не добавлено."
        fi
    else
        echo "ℹ️ UFW не установлен. Откройте порт ${nginx_port} вручную."
    fi

    # Скрипт автообновления и задача cron
    echo ""
    echo "Создание скрипта автообновления ${LAMPA_UPDATER} и задачи cron (ежедневно в 3:00)..."
    write_lampa_updater || { echo "❌ ОШИБКА: Не удалось создать ${LAMPA_UPDATER}."; return 1; }
    ( crontab -l 2>/dev/null | grep -v "$CRON_MARKER"; \
      echo "0 3 * * * '$LAMPA_UPDATER' > '$LOG_FILE' 2>&1 $CRON_MARKER" ) | crontab - || { echo "❌ ОШИБКА: Не удалось добавить задачу в cron."; }
    echo "✅ Скрипт автообновления и задача Cron созданы."

    # Финальное сообщение
    echo ""
    echo "Автообновление настроено."
    echo "Клон репозитория с готовыми файлами: ${SOURCE_DIR}"
    echo "✅ Установка Lampa успешно завершена!"
    echo ""
    show_address_internal "$nginx_port" # Показываем адрес в конце
    return 0
}

# --- Удаление по компонентам ---

# Задача автообновления в cron и её журнал
rm_lampa_cron() {
    echo ""
    echo "Удаление задачи cron..."
    if crontab -l 2>/dev/null | grep -q "$CRON_MARKER"; then
        crontab -l 2>/dev/null | grep -v "$CRON_MARKER" | crontab - || echo "⚠️ Не удалось удалить cron."
    else
        echo "ℹ️ Cron не найден."
    fi
    echo "Удаление ${LAMPA_UPDATER} и ${LOG_FILE}...";
    rm -f "$LAMPA_UPDATER" "$LOG_FILE"
}

# Сайт Lampa в nginx. Параметр "no_reload": не трогать работу nginx (пакет сейчас будет удалён).
rm_lampa_site() {
    echo "Удаление Nginx конфига..."
    rm -f "$NGINX_SITES_ENABLED/$NGINX_CONF_NAME" "$NGINX_CONF_FILE"
    [[ "$1" == "no_reload" ]] && return 0
    command -v nginx &> /dev/null || return 0
    nginx -t || echo "ℹ️ Конфиг Nginx пуст/некорректен."
    systemctl reload nginx || echo "ℹ️ Nginx не активен/reload не удался."
    if ! systemctl is-active --quiet nginx; then
        if systemctl list-unit-files | grep -q 'nginx.service'; then
            echo "⚠️ Nginx не активен. Запуск...";
            systemctl start nginx || echo "❌ Не удалось запустить Nginx."
        fi
    fi
}

# Файлы Lampa и клон репозитория
rm_lampa_files() {
    echo ""
    echo "Удаление ${INSTALL_DIR}...";
    rm -rf "$INSTALL_DIR"
    echo "Удаление ${SOURCE_DIR}...";
    rm -rf "$SOURCE_DIR"
}

# Порты правил UFW с комментарием "Lampa HTTP" (по одному в строке)
lampa_ufw_ports() {
    command -v ufw &> /dev/null || return 0
    ufw status 2>/dev/null | grep -q "Status: active" || return 0
    ufw status 2>/dev/null | grep 'Lampa HTTP' | awk '{print $1}' | grep -Eo '^[0-9]+' | sort -u
}

# Правило UFW (если оно было создано этим скриптом: у него комментарий "Lampa HTTP")
rm_lampa_ufw() {
    local p
    for p in $(lampa_ufw_ports); do
        if ufw --force delete allow "${p}/tcp" &> /dev/null; then
            echo "✅ Правило UFW для порта ${p} удалено."
        else
            echo "ℹ️ Правило UFW для порта ${p} (Lampa HTTP) не найдено."
        fi
    done
}

# Функция удаления Lampa без вопросов (нужна при переустановке): всё, кроме пакетов
uninstall_lampa_internal() {
    if [[ ! -f "$NGINX_CONF_FILE" && ! -d "$INSTALL_DIR" && ! -d "$SOURCE_DIR" ]]; then
        echo "ℹ️ Lampa не установлена."
        return 0 # Успех, т.к. делать нечего
    fi
    rm_lampa_cron
    rm_lampa_site
    rm_lampa_files
    rm_lampa_ufw
    echo "✅ Удаление Lampa завершено!"
    return 0
}

# Удаление из меню: всё сразу или по компонентам
uninstall_lampa() {
    local has_site=0 has_files=0 has_cron=0 has_ufw=0 has_nginx=0 has_notify=0 has_sync=0 pkgs="" pkg ports port others sc
    echo ""
    echo "Удаление Lampa"
    [[ -f "$NGINX_CONF_FILE" || -L "$NGINX_SITES_ENABLED/$NGINX_CONF_NAME" ]] && has_site=1
    [[ -d "$INSTALL_DIR" || -d "$SOURCE_DIR" ]] && has_files=1
    if crontab -l 2>/dev/null | grep -q "$CRON_MARKER" || [[ -f "$LOG_FILE" || -f "$LAMPA_UPDATER" ]]; then has_cron=1; fi
    ports=$(lampa_ufw_ports | tr '\n' ' '); ports="${ports% }"
    [[ -n "$ports" ]] && has_ufw=1
    notify_installed && has_notify=1
    sync_installed && has_sync=1
    for pkg in $PKGS_ADDED; do
        pkg_installed "$pkg" || continue
        if [[ "$pkg" == "nginx" ]]; then has_nginx=1; else pkgs="${pkgs:+$pkgs }$pkg"; fi
    done

    if (( has_site + has_files + has_cron + has_ufw + has_nginx + has_notify + has_sync == 0 )) && [[ -z "$pkgs" ]]; then
        echo "ℹ️ Удалять нечего: Lampa не установлена."
        rm -f "$STATE_FILE"
        return 0
    fi

    port=$(lampa_port)
    echo "Найдено:"
    (( has_site ))  && echo "  • сайт Lampa в nginx: ${NGINX_CONF_FILE} (порт ${port:-не определён})"
    (( has_files )) && echo "  • файлы Lampa: ${INSTALL_DIR} и клон репозитория ${SOURCE_DIR}"
    (( has_cron ))  && echo "  • автообновление: задача cron (ежедневно в 3:00), скрипт ${LAMPA_UPDATER} и журнал ${LOG_FILE}"
    (( has_ufw ))   && echo "  • правило UFW (Lampa HTTP): порт ${ports}"
    (( has_notify )) && echo "  • уведомления Lampa в Telegram: служба ${NOTIFY_UNIT}, скрипт ${NOTIFY_WORKER}, настройки ${NOTIFY_CONF} (бот и вход в CUB)"
    (( has_sync )) && echo "  • синхронизация между устройствами: служба ${SYNC_SVC}, места остановки на сервере (${SYNC_STATE})"
    (( has_nginx )) && echo "  • пакет nginx (поставлен скриптом при установке Lampa)"
    [[ -n "$pkgs" ]] && echo "  • другие пакеты, поставленные скриптом: ${pkgs}"
    if (( has_nginx )); then
        others=$(nginx_other_users)
        if [[ -n "$others" ]]; then
            echo "    ⚠️ Пакет nginx нужен и другим программам на этом сервере:"
            echo "$others" | sed 's/^/  /'
            echo "    Пакет будет удалён только после отдельного подтверждения."
        fi
    fi
    if [[ ! -f "$STATE_FILE" ]] && (( has_site + has_files > 0 )); then
        echo "ℹ️ Lampa установлена прежней версией скрипта: пакеты, которые она поставила (nginx, git и др.), не отслеживались"
        echo "   и в список не попали. Чтобы скрипт их учитывал, переустановите Lampa (пункт 1 меню)."
    fi
    echo ""
    echo "1. Всё: вернуть систему к состоянию до установки"
    echo "2. Выбрать по компонентам"
    echo "0. Отмена"
    read -rp "Выберите [0-2]: " sc

    local d_site=0 d_files=0 d_cron=0 d_ufw=0 d_nginx=0 d_pkg=0 d_notify=0 d_sync=0
    case "$sc" in
        1) d_site=$has_site; d_files=$has_files; d_cron=$has_cron; d_ufw=$has_ufw; d_nginx=$has_nginx; d_notify=$has_notify; d_sync=$has_sync; [[ -n "$pkgs" ]] && d_pkg=1 ;;
        2)
            (( has_site ))  && ask_no "Удалить сайт Lampa из nginx?" && d_site=1
            (( has_files )) && ask_no "Удалить файлы Lampa (${INSTALL_DIR} и ${SOURCE_DIR})?" && d_files=1
            (( has_cron ))  && ask_no "Удалить автообновление (cron, скрипт и журнал)?" && d_cron=1
            (( has_ufw ))   && ask_no "Удалить правило UFW (порт ${ports})?" && d_ufw=1
            (( has_notify )) && ask_no "Удалить уведомления Lampa в Telegram (служба, бот и вход в CUB)?" && d_notify=1
            (( has_sync )) && ask_no "Удалить синхронизацию между устройствами (служба и места остановки на сервере)?" && d_sync=1
            (( has_nginx )) && ask_no "Удалить пакет nginx?" && d_nginx=1
            [[ -n "$pkgs" ]] && ask_no "Удалить пакеты (${pkgs})?" && d_pkg=1
            ;;
        *) echo "Отменено."; return 0 ;;
    esac

    # Зависимости: сайт работает только на пакете nginx
    local extra=()
    if (( d_nginx && has_site && !d_site )); then d_site=1; extra+=("сайт Lampa в nginx (он работает только на пакете nginx)"); fi

    if (( d_site + d_files + d_cron + d_ufw + d_nginx + d_pkg + d_notify + d_sync == 0 )); then echo "Ничего не выбрано."; return 0; fi

    echo ""
    echo "Будет удалено:"
    (( d_site ))  && echo "  ✗ сайт Lampa в nginx"
    (( d_files )) && echo "  ✗ файлы Lampa и клон репозитория"
    (( d_cron ))  && echo "  ✗ автообновление (cron, скрипт и журнал)"
    (( d_ufw ))   && echo "  ✗ правило UFW (порт ${ports})"
    (( d_notify )) && echo "  ✗ уведомления Lampa в Telegram (служба, скрипт, настройки)"
    (( d_sync )) && echo "  ✗ синхронизация между устройствами (служба и места остановки на сервере)"
    (( d_nginx )) && echo "  ✗ пакет nginx (с проверкой, не нужен ли он другим программам)"
    (( d_pkg ))   && echo "  ✗ пакеты: ${pkgs}"
    if (( ${#extra[@]} )); then
        echo "Дополнительно из-за зависимостей:"
        printf '  + %s\n' "${extra[@]}"
    fi
    echo ""
    ask_no "Подтвердите удаление" || { echo "Отменено."; return 0; }

    (( d_cron ))  && rm_lampa_cron
    (( d_notify )) && { echo ""; rm_notify; notify_offer_purge_pkgs; }
    (( d_sync )) && { echo ""; sync_remove; }
    (( d_site ))  && { if (( d_nginx )); then rm_lampa_site no_reload; else rm_lampa_site; fi; }
    (( d_files )) && rm_lampa_files
    (( d_ufw ))   && rm_lampa_ufw
    if (( d_nginx )); then
        echo ""
        echo "Проверяем пакет nginx: не нужен ли он другим программам..."
        if purge_nginx_checked; then
            echo "✅ Пакет nginx удалён."
        else
            # Пакет оставлен, но сайт мы убирали без перезапуска nginx: применим изменения
            command -v nginx &> /dev/null && systemctl reload nginx &> /dev/null
        fi
    fi
    if (( d_pkg )); then
        echo ""
        echo "Удаление пакетов: ${pkgs}"
        # shellcheck disable=SC2086
        apt-get purge -y $pkgs
        echo "autoremove может затронуть и пакеты, не связанные со скриптом. Список:"
        apt-get -s autoremove --purge 2>/dev/null | grep '^Remove' | sed 's/^Remove /  - /' | head -n 30
        ask_no "Выполнить autoremove?" && apt-get autoremove --purge -y
    fi

    # Оставляем в учёте только то, что ещё стоит
    local left=""
    for pkg in $PKGS_ADDED; do pkg_installed "$pkg" && left="${left:+$left }$pkg"; done
    PKGS_ADDED="$left"
    if [[ -z "$PKGS_ADDED" ]]; then rm -f "$STATE_FILE"; else save_state; fi

    echo ""
    echo "✅ Выбранное удалено."
    if [[ -f "$NGINX_CONF_FILE" || -d "$INSTALL_DIR" || -d "$SOURCE_DIR" || -n "$PKGS_ADDED" ]]; then
        echo "   Остальное можно удалить повторно через этот же пункт."
    fi
    return 0
}

# Адрес без порта, если его включил ssl.sh (служба web-names), иначе пусто
pretty_url() { grep -qxs "$1" /etc/web-names/names && echo "https://$1.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; }

# Порт Lampa (http://) снаружи: open, closed или noufw (файрвол выключен, закрыть нечем)
lampa_http_state() {
    local st
    st=$(LC_ALL=C ufw status 2>/dev/null)
    if ! grep -q "^Status: active" <<< "$st"; then echo noufw
    elif grep -qE "^$(lampa_port)(/tcp)?( \(v6\))?[[:space:]]+ALLOW" <<< "$st"; then echo open
    else echo closed; fi
}

# Пункт 6. Сам http:// не закрывается: адрес без https:// обычно вписан в телевизоры, а пароля у Lampa нет
toggle_http() {
    local port
    if [[ ! -f "$NGINX_CONF_FILE" ]]; then echo "ℹ️ Lampa не установлена (пункт 1)."; return 0; fi
    port=$(lampa_port)
    if [[ "$(lampa_http_state)" == noufw ]]; then
        echo "⚠️ Файрвол UFW не установлен или выключен, закрыть порт ${port} нечем. Его включает server_setup.sh."
    elif [[ "$(lampa_http_state)" == closed ]]; then
        ufw allow "${port}/tcp" comment "Lampa HTTP" > /dev/null 2>&1
        echo "✅ Вход по http:// открыт."
    elif [[ -z "$(pretty_url lampa)" ]]; then
        echo "Закрыть http:// пока нельзя: другого адреса у Lampa нет."
        echo "Сначала включите адреса без портов: скрипт ssl.sh, пункт 1 или 2."
    else
        echo "После закрытия Lampa откроется только по адресу $(pretty_url lampa)"
        echo "   На телевизорах и телефонах, где вписан адрес http://, его нужно будет поменять."
        ask_no "Закрыть вход по http://?" || { echo "Отменено."; return 0; }
        ufw --force delete allow "${port}/tcp" > /dev/null 2>&1
        ufw --force delete allow "${port}" > /dev/null 2>&1
        if [[ "$(lampa_http_state)" == closed ]]; then echo "✅ Вход по http:// закрыт. Адрес: $(pretty_url lampa)"
        else echo "❌ Порт ${port} закрыть не удалось. Посмотрите правила: sudo ufw status"; fi
    fi
}

# Предупреждение, если на сервере нет никакого запрета по умолчанию (ни UFW, ни iptables). Когда всё в порядке, молчит
fw_warn() {
    LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' && return 0
    iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT DROP|^-A INPUT -j (REJECT|DROP)' && return 0
    echo -e "${RED}⚠️ Фаервол на сервере выключен.${NC} Включить: server_setup.sh (базовая настройка сервера)."
}

# Шапка: состояние Lampa, адреса, уведомления
print_home() {
    local st="${YELLOW}не установлена${NC}" https="-" http="-" nt="${YELLOW}не настроены${NC} (настроить: пункт 5)" url port hint="пункт 1 (установка)."
    if [[ -f "$NGINX_CONF_FILE" ]]; then
        port=$(lampa_port); url=$(pretty_url lampa)
        if systemctl is-active --quiet nginx; then st="${GREEN}работает${NC} (порт ${port})"; else st="${RED}остановлена${NC} (служба nginx не запущена)"; fi
        LAMPA_IP="${LAMPA_IP:-$(curl -4 -s -m 5 https://api.ipify.org)}"
        if [[ -n "$url" ]]; then https="${GREEN}включён${NC} (${url})"; else https="${YELLOW}выключен${NC} (включить: скрипт ssl.sh)"; fi
        if [[ "$(lampa_http_state)" == closed ]]; then http="${GREEN}закрыт${NC} (открыть: пункт 6)"
        else http="${YELLOW}открыт${NC} (http://${LAMPA_IP:-IP_СЕРВЕРА}:${port}$([[ -n "$url" ]] && echo "; закрыть: пункт 6"))"; fi
        hint="всё настроено, откройте адрес на телевизоре или телефоне."
        systemctl is-active --quiet nginx || hint="запустить nginx: sudo systemctl start nginx"
    fi
    if notify_installed; then nt="${GREEN}настроены${NC} (пункт 5)"; fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   Lampa${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "Lampa:          ${st}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Уведомления:    ${nt}"
    echo -e "Следующий шаг:  ${hint}"
    fw_warn
    echo -e "${YELLOW}==================================================${NC}"
}

# Функция показа адреса
show_address_internal() {
    local port_to_show=$1
    local public_ip
    if [[ -n "$(pretty_url lampa)" ]]; then
        echo "Адрес сервера: $(pretty_url lampa)"
        echo "   По этому адресу Lampa открывает TorrServer тоже только по https://. $([[ "$(lampa_http_state)" == closed ]] && echo "Вход по http:// закрыт (пункт 6)." || echo "Прежний адрес http://IP:${port_to_show} продолжает работать.")"
        return 0
    fi
    # Пытаемся получить внешний IP. Используем -m 5 для таймаута в 5 секунд.
    public_ip=$(curl -s -m 5 ifconfig.me || curl -s -m 5 api.ipify.org || curl -s -m 5 icanhazip.com || echo "")
    if [[ -z "$public_ip" ]]; then
        echo "⚠️ Не удалось определить внешний IP-адрес сервера через ifconfig.me/api.ipify.org/icanhazip.com."
        echo " Показываем локальные IP (могут быть недоступны извне):"
        # В качестве запасного варианта покажем локальные
        local ip_addresses
        ip_addresses=$(ip -4 addr show | grep -oP 'inet \K[\d.]+' | grep -v '127.0.0.1')
        if [[ -z "$ip_addresses" ]]; then
            echo "⚠️ Не удалось определить и локальные IP-адреса."
            return 1
        fi
        for ip in $ip_addresses; do
            echo " http://${ip}:${port_to_show}"
        done
        return 1 # Возвращаем ошибку, т.к. основной метод не сработал
    fi
    echo "Адрес сервера: http://${public_ip}:${port_to_show}"
}

show_address() {
    local detected_port=""
    echo ""
    if [[ -f "$NGINX_CONF_FILE" ]]; then
        detected_port=$(lampa_port)
        if [[ -n "$detected_port" ]]; then
            show_address_internal "$detected_port"
        else
            echo "⚠️ Конфиг найден, порт не определен."
        fi
    else
        echo "ℹ️ Конфиг Nginx не найден."
    fi
}

# ==================== Уведомления Lampa в Telegram ====================
# Уведомления колокольчика (новые серии, качество, ответы, советы друзей) лежат в аккаунте CUB.
# Сервер раз в NOTIFY_EVERY спрашивает их у CUB тем же запросом, что и Lampa на ТВ, и шлёт новое в Telegram.

notify_installed() {
    [[ -f "$NOTIFY_CONF" || -f "$NOTIFY_WORKER" || -f "$NOTIFY_UNIT_DIR/${NOTIFY_UNIT}.timer" || -f "$NOTIFY_UNIT_DIR/${NOTIFY_UNIT}.service" || -f "$NOTIFY_UNIT_DIR/${NOTIFY_BOT_UNIT}.service" ]]
}

# Выбор языка сообщений бота. По умолчанию русский (Enter). Результат в N_LANG_UI.
notify_ask_lang() {
    local cur="${1:-ru}" c
    echo ""
    echo "Язык сообщений бота в Telegram (сообщения, кнопки и меню). Меню этого скрипта остаётся русским."
    echo "Названия и описания фильмов приходят такими, какие отдаёт CUB; на языке бота они будут, если указать ключ TMDB (в боте: ⚙️ Настройки → 🔑 Ключ TMDB)."
    echo "  1. Русский"
    echo "  2. Українська"
    local def=1; [[ "$cur" == uk ]] && def=2
    while true; do
        read -rp "Введите 1 или 2 (Enter = ${def}): " c || c=""
        [[ -z "$c" ]] && c="$def"
        case "$c" in
            1) N_LANG_UI=ru; return 0 ;;
            2) N_LANG_UI=uk; return 0 ;;
            *) echo "❌ Введите 1 или 2." ;;
        esac
    done
}

# Шаг при выборе украинского: личный ключ TMDB (названия и описания на украинском, настоящий трейлер). Необязательный: Enter = пропустить.
# Результат в N_TMDB_KEY (пусто, если пропущено).
notify_ask_tmdb_setup() {
    local k code attempt
    N_TMDB_KEY=""
    echo ""
    echo "Ключ TMDB (необязательно). Чтобы названия и описания фильмов были на украинском, а не такими, как отдаёт CUB,"
    echo "бот берёт их с TMDB и по ключу же находит настоящий трейлер. Нужен личный бесплатный ключ."
    echo "Как получить (2 минуты): themoviedb.org → войти или зарегистрироваться → Settings → API → запросить ключ"
    echo "(тип Developer, для личного использования). Нужен «API Key» (32 буквы и цифры), а не «Read Access Token»."
    echo "Позже ключ можно добавить в боте: ⚙️ Настройки → 🔑 Ключ TMDB."
    for attempt in 1 2 3; do
        read -rsp "Вставьте ключ (ввод скрыт) или нажмите Enter, чтобы пропустить: " k || return 0
        echo ""
        k="${k//[[:space:]]/}"
        if [[ -z "$k" ]]; then echo "Пропущено: ключ можно добавить позже."; return 0; fi
        if ! [[ "$k" =~ ^[0-9a-fA-F]{32}$ ]]; then echo "❌ Это не похоже на API Key TMDB (32 символа: цифры и буквы a-f). Попытка ${attempt}/3."; continue; fi
        code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://api.themoviedb.org/3/configuration?api_key=${k}" 2>/dev/null </dev/null)
        if [[ "$code" == 401 ]]; then echo "❌ TMDB не принял ключ (ответ 401). Проверьте, что скопирован «API Key». Попытка ${attempt}/3."; continue; fi
        if [[ "$code" != 200 ]]; then
            ask_no "TMDB не ответил (HTTP ${code:-нет}), ключ не проверен. Всё равно сохранить?" || { echo "Пропущено: ключ можно добавить позже."; return 0; }
        fi
        N_TMDB_KEY="$k"
        echo "✅ Ключ TMDB принят."
        return 0
    done
    echo "Ключ не введён: добавить его можно позже."
    return 0
}

# Нужны jq и curl. Если jq поставил этот скрипт, запоминаем (чтобы предложить убрать при удалении).
ensure_notify_deps() {
    local pkg need=()
    for pkg in jq curl ca-certificates; do
        pkg_installed "$pkg" || need+=("$pkg")
    done
    command -v python3 > /dev/null 2>&1 || need+=("python3")
    (( ${#need[@]} == 0 )) && return 0
    echo "Установка пакетов: ${need[*]}..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update > /dev/null 2>&1
    apt-get install -y "${need[@]}" > /dev/null 2>&1 || { echo "❌ Не удалось установить пакеты: ${need[*]}."; return 1; }
    if [[ " ${need[*]} " == *" jq "* ]] && pkg_installed jq; then
        echo "NOTIFY_PKGS=jq" > "$NOTIFY_STATE_FILE"
        chmod 600 "$NOTIFY_STATE_FILE"
    fi
    return 0
}

# Пакет jq: предлагаем убрать, только если его поставил этот скрипт (он может быть нужен другим программам)
notify_offer_purge_pkgs() {
    local NOTIFY_PKGS=""
    [[ -f "$NOTIFY_STATE_FILE" ]] && source "$NOTIFY_STATE_FILE"
    if [[ " $NOTIFY_PKGS " == *" jq "* ]] && pkg_installed jq; then
        echo "ℹ️ Пакет jq поставил скрипт уведомлений. Он может быть нужен и другим программам на сервере."
        ask_no "Удалить пакет jq?" && apt-get purge -y jq > /dev/null 2>&1 && echo "✅ Пакет jq удалён."
    fi
    rm -f "$NOTIFY_STATE_FILE"
}

# Отправка в Telegram: notify_tg_send токен чат текст
notify_tg_send() {
    local r
    r=$(curl -s --max-time 20 -X POST "https://api.telegram.org/bot${1}/sendMessage" \
        -d "chat_id=${2}" --data-urlencode "text=$3" 2>/dev/null </dev/null)
    [[ "$r" == *'"ok":true'* ]]
}

# Шаги 1-3: свой бот. Заполняет N_TG_TOKEN и N_TG_CHAT. Возврат 1 = отмена или ошибка.
notify_ask_bot() {
    N_TG_TOKEN=""; N_TG_CHAT=""
    local info="" attempt bot_user ups
    echo ""
    echo "━━━ Шаг 1 из 4. Создайте отдельного бота и скопируйте токен ━━━"
    echo "  1) Откройте Telegram (на телефоне или на компьютере)."
    echo "  2) В строке поиска вверху введите  @BotFather  и откройте чат с ним (рядом с названием синяя галочка)."
    echo "  3) Нажмите «Запустить» (Start) и отправьте ему сообщение:  /newbot"
    echo "  4) Он спросит имя бота: напишите любое, например  Lampa серии"
    echo "  5) Затем username (адрес) бота: уникальный, должен заканчиваться на bot, например  vitalii_lampa_bot"
    echo "     (если занят, добавьте цифры)"
    echo "  6) BotFather пришлёт сообщение «Done! Congratulations...». В нём под строкой"
    echo "     «Use this token to access the HTTP API:» будет токен вида  123456789:AAH-xxxxxxxxxxxx"
    echo "     Нажмите на него (он скопируется) или выделите и скопируйте."
    echo "  Токен никому не показывайте: с ним можно управлять вашим ботом."
    echo ""
    for attempt in 1 2 3; do
        read -rp "Вставьте токен бота (Enter без текста = отмена): " N_TG_TOKEN || return 1
        N_TG_TOKEN="${N_TG_TOKEN// /}"
        [[ -z "$N_TG_TOKEN" ]] && { echo "Отменено."; return 1; }
        info=$(curl -s --max-time 15 "https://api.telegram.org/bot${N_TG_TOKEN}/getMe" 2>/dev/null)
        if jq -e '.ok == true' >/dev/null 2>&1 <<< "$info"; then
            bot_user=$(jq -r '.result.username' <<< "$info")
            echo "✅ Токен принят. Бот: @${bot_user}"
            break
        fi
        echo "❌ Токен не подошёл (попытка ${attempt}/3). Проверьте, что скопировали его целиком, вместе с двоеточием."
        N_TG_TOKEN=""
    done
    [[ -z "$N_TG_TOKEN" ]] && return 1

    echo ""
    echo "━━━ Шаг 2 из 4. Напишите своему боту ━━━"
    echo "  Бот не может написать вам первым, поэтому сначала вы пишете ему:"
    echo "  1) Откройте вашего бота: нажмите ссылку  t.me/${bot_user}  (или найдите @${bot_user} в поиске Telegram)."
    echo "  2) Нажмите «Запустить» (Start) и отправьте любое сообщение, например:  привет"
    read -rp "Готово? Нажмите Enter: " _ || return 1

    echo ""
    echo "━━━ Шаг 3 из 4. Проверка бота ━━━"
    for attempt in 1 2 3; do
        ups=$(curl -s --max-time 15 "https://api.telegram.org/bot${N_TG_TOKEN}/getUpdates" 2>/dev/null)
        N_TG_CHAT=$(jq -r '[.result[]? | (.message.chat.id // empty)] | last // empty' <<< "$ups" 2>/dev/null)
        [[ -n "$N_TG_CHAT" ]] && break
        echo "⚠️ Ваше сообщение боту не найдено (попытка ${attempt}/3)."
        echo "  Убедитесь, что вы написали именно ВАШЕМУ боту (@${bot_user}), а не BotFather."
        read -rp "Напишите ему ещё раз, затем нажмите Enter (или введите chat id вручную): " N_TG_CHAT || return 1
        [[ "$N_TG_CHAT" =~ ^-?[0-9]+$ ]] && break
        N_TG_CHAT=""
    done
    if [[ -z "$N_TG_CHAT" ]]; then
        echo "⚠️ Не удалось определить chat id."
        echo "  Узнать его можно так: в Telegram откройте @userinfobot, нажмите Start: он пришлёт число Id."
        read -rp "Введите chat id (Enter = отмена): " N_TG_CHAT || return 1
        [[ "$N_TG_CHAT" =~ ^-?[0-9]+$ ]] || { echo "Отменено."; N_TG_CHAT=""; return 1; }
    fi
    echo "  Chat id: ${N_TG_CHAT}"
    echo "  Отправляю тестовое сообщение..."
    if notify_tg_send "$N_TG_TOKEN" "$N_TG_CHAT" "✅ Lampa: тест уведомлений. Если вы видите это сообщение, бот настроен верно."; then
        if ask_yes "Сообщение пришло вам в Telegram?"; then
            return 0
        fi
        echo "⚠️ Раз не пришло, настройка остановлена. Проверьте, что вы не заблокировали бота, и повторите."
    else
        echo "❌ Telegram отклонил отправку. Чаще всего причина в том, что вы не нажали Start у своего бота."
    fi
    return 1
}

# Пауза N секунд. Возврат 1, если нажата клавиша (отмена). Без терминала (тесты) просто ждёт.
notify_wait() {
    local k rc
    if [[ -t 0 ]]; then
        read -rsn1 -t "$1" k; rc=$?
        (( rc > 128 )) && return 0
        return 1
    fi
    sleep "$1"
    return 0
}

# Вход в CUB по коду на экране, как делает сама Lampa на ТВ (запросы device/code и device/token).
# Пароль на сервер не попадает: вход подтверждается на сайте CUB. Возврат 0 = токен получен
# (N_CUB_TOKEN, N_CUB_PROFILE), 1 = не получилось или отмена.
notify_cub_login_code() {
    N_CUB_TOKEN=""; N_CUB_PROFILE=""
    local mirrors=(cub.best cub.black durex.monster cubnotrip.top) site="cub.best"
    local d="" resp user_code device_code interval expires_in deadline code ni email tries tmp
    tmp=$(mktemp)
    for tries in 1 2 3; do    # код может устареть: тогда просим новый, но не больше трёх раз
        resp=""
        for d in "${mirrors[@]}"; do
            resp=$(curl -s -m 20 -X POST -d "client=lampa" "https://${d}/api/device/code" 2>/dev/null </dev/null)
            jq -e '.user_code and .device_code' >/dev/null 2>&1 <<< "$resp" && break
            resp=""
        done
        if [[ -z "$resp" ]]; then
            echo "❌ CUB не выдал код для входа (нет ответа ни на одном зеркале или ответ в другом формате)."
            rm -f "$tmp"; return 1
        fi
        user_code=$(jq -r '.user_code' <<< "$resp")
        device_code=$(jq -r '.device_code' <<< "$resp")
        interval=$(jq -r '.interval // 5' <<< "$resp" 2>/dev/null)
        expires_in=$(jq -r '.expires_in // 600' <<< "$resp" 2>/dev/null)
        [[ "$interval" =~ ^[0-9]+$ ]] || interval=5
        (( interval < 1 )) && interval=1; (( interval > 30 )) && interval=30
        [[ "$expires_in" =~ ^[0-9]+$ ]] || expires_in=600

        echo ""
        echo "  Ваш код:  ${user_code}"
        echo "  1) Откройте на телефоне или компьютере:  https://${site}/activate?code=${user_code}"
        echo "     (или откройте ${site}/activate и введите код вручную; если сайт не открывается, попробуйте cub.black/activate)"
        echo "  2) Войдите в свой аккаунт CUB (логин и пароль, как обычно) и подтвердите вход."
        echo "  3) Возвращайтесь сюда: скрипт сам увидит подтверждение. Код действует около $(( expires_in / 60 )) мин."
        echo "     Отменить ожидание: нажмите любую клавишу."
        deadline=$(( $(date +%s) + expires_in ))
        while (( $(date +%s) < deadline )); do
            notify_wait "$interval" || { echo "Отменено."; rm -f "$tmp"; return 1; }
            : > "$tmp"
            code=$(curl -s -m 20 -o "$tmp" -w '%{http_code}' -X POST -d "device_code=${device_code}" "https://${d}/api/device/token" 2>/dev/null </dev/null)
            if jq -e '.status == "approved"' "$tmp" >/dev/null 2>&1; then
                N_CUB_TOKEN=$(jq -r '.token // empty' "$tmp" 2>/dev/null)
                N_CUB_PROFILE=$(jq -r '.profile.id? // empty' "$tmp" 2>/dev/null)
                email=$(jq -r '.email // empty' "$tmp" 2>/dev/null)
                rm -f "$tmp"
                if [[ -z "$N_CUB_TOKEN" ]]; then echo "❌ CUB подтвердил вход, но не прислал токен."; return 1; fi
                echo "✅ Вход подтверждён${email:+: аккаунт ${email}}. Профиль: ${N_CUB_PROFILE:-без номера}."
                return 0
            fi
            case "$(jq -r '.code // empty' "$tmp" 2>/dev/null)" in
                803) echo "❌ Вход отклонён на сайте CUB."; rm -f "$tmp"; return 1 ;;
                804) echo "⚠️ Код устарел, запрашиваю новый..."; continue 2 ;;
            esac
            ni=$(jq -r '.interval // empty' "$tmp" 2>/dev/null)
            if [[ "$ni" =~ ^[0-9]+$ ]] && (( ni >= 1 && ni <= 30 )); then interval=$ni; fi
        done
        echo "⚠️ Время кода вышло, запрашиваю новый..."
    done
    echo "❌ Вход по коду не подтверждён."
    rm -f "$tmp"
    return 1
}

# Шаг 4: вход в аккаунт CUB. Заполняет N_CUB_TOKEN и N_CUB_PROFILE. Возврат 1 = отмена.
notify_ask_cub() {
    N_CUB_TOKEN=""; N_CUB_PROFILE=""
    local c
    echo ""
    echo "━━━ Шаг 4 из 4. Вход в аккаунт CUB ━━━"
    echo "  Уведомления лежат в вашем аккаунте CUB (там же закладки с сериалами). Как войти:"
    echo "  1. По коду, как на ТВ (рекомендую): скрипт покажет код, а вход вы подтвердите на сайте CUB своими логином и паролем."
    echo "     Пароль на сервер не попадает."
    echo "  2. Запасной способ: вставить строку со входом из браузера (F12)."
    read -rp "Выберите [1-2, Enter = 1]: " c || return 1
    if [[ "$c" != "2" ]]; then
        notify_cub_login_code && return 0
        echo ""
        echo "Вход по коду не получился."
        ask_yes "Попробовать запасной способ (вставить строку из браузера)?" || return 1
    fi
    notify_cub_paste
}

# Запасной способ входа в CUB: строка со входом из браузера. Заполняет N_CUB_TOKEN и N_CUB_PROFILE. Возврат 1 = отмена.
notify_cub_paste() {
    N_CUB_TOKEN=""; N_CUB_PROFILE=""
    local raw acc prof attempt port
    echo ""
    echo "  Скрипту нужна строка со входом: та же, что хранит Lampa на ТВ. Проще всего взять её в веб-версии Lampa на компьютере:"
    port=$(lampa_port)
    if [[ -n "$port" ]]; then
        echo "  1) Откройте на компьютере вашу Lampa в браузере (адрес покажет пункт 3 главного меню, порт ${port})."
    else
        echo "  1) Откройте любую веб-версию Lampa в браузере на компьютере (подойдёт и ваша Lampa с этого сервера, если она установлена)."
    fi
    echo "  2) Войдите в тот же аккаунт CUB, что и на ТВ: Настройки → Аккаунт."
    echo "  3) Нажмите F12 (Chrome, Edge), откройте вкладку Console («Консоль»), вставьте строку ниже и нажмите Enter:"
    echo "         copy(localStorage.getItem('account'))"
    echo "     (если браузер просит разрешить вставку, напечатайте  allow pasting  и нажмите Enter, потом вставьте строку снова)"
    echo "  4) Строка скопируется в буфер обмена. Вставьте её здесь и нажмите Enter."
    echo "     Ввод не виден на экране: это нормально, так задумано для защиты."
    echo "  Строку никому не показывайте: с ней можно войти в ваш аккаунт CUB."
    echo "  Она хранится только на этом сервере (${NOTIFY_CONF}, читать может только root)."
    echo ""
    for attempt in 1 2 3; do
        read -rsp "Вставьте строку (Enter без текста = отмена): " raw || return 1
        echo ""
        raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"
        [[ -z "$raw" ]] && { echo "Отменено."; return 1; }
        acc=$(jq -c 'if type=="string" then (fromjson? // .) else . end' <<< "$raw" 2>/dev/null)
        N_CUB_TOKEN=""; prof=""
        if [[ -n "$acc" ]]; then
            N_CUB_TOKEN=$(jq -r 'if type=="object" then (.token // empty) else empty end' <<< "$acc" 2>/dev/null)
            prof=$(jq -r 'if type=="object" then (.profile.id? // empty) else empty end' <<< "$acc" 2>/dev/null)
        fi
        if [[ -z "$N_CUB_TOKEN" && "$raw" =~ ^[A-Za-z0-9._~+/=-]{20,}$ ]]; then
            # вставили один токен без остального: профиль спросим отдельно
            N_CUB_TOKEN="$raw"
            read -rp "Номер профиля CUB (Enter = без номера): " prof || return 1
        fi
        if [[ -n "$N_CUB_TOKEN" ]]; then
            N_CUB_PROFILE="$prof"
            echo "✅ Вход найден: токен ${N_CUB_TOKEN:0:4}... (длина ${#N_CUB_TOKEN}), профиль: ${N_CUB_PROFILE:-без номера}"
            return 0
        fi
        echo "❌ В строке не нашёл токен (попытка ${attempt}/3). Скорее всего, вы не вошли в аккаунт CUB в этой Lampa, либо вставили не ту строку."
        echo "   Строка должна начинаться с { и содержать слово token."
    done
    return 1
}

# Файл настроек: write_notify_conf путь. Значения берутся из N_*, по умолчанию: русский, релизы выключены, минимум WEB-DL,
# без тихого режима и паузы, без ключа TMDB. LANG_UI: ru или uk (язык сообщений бота). REL_MIN: webdl (по умолчанию), bluray, 4k.
write_notify_conf() {
    ( umask 077
      printf 'TG_TOKEN=%q\nTG_CHAT=%q\nCUB_TOKEN=%q\nCUB_PROFILE=%q\nREL_ON=%q\nLANG_UI=%q\nREL_MIN=%q\nQUIET=%q\nPAUSED=%q\nTMDB_KEY=%q\nPREM_ON=%q\n' \
          "$N_TG_TOKEN" "$N_TG_CHAT" "$N_CUB_TOKEN" "$N_CUB_PROFILE" "${N_REL_ON:-0}" "${N_LANG_UI:-ru}" "${N_REL_MIN:-webdl}" \
          "${N_QUIET:-0}" "${N_PAUSED:-0}" "${N_TMDB_KEY:-}" "${N_PREM_ON:-1}" > "$1" )
    chmod 600 "$1"
}

# Прочитать одно значение из настроек: notify_conf_get ИМЯ [по умолчанию]
notify_conf_get() {
    local v=""
    [[ -f "$NOTIFY_CONF" ]] && v=$(bash -c 'source "$1" 2>/dev/null; printf %s "${!2}"' _ "$NOTIFY_CONF" "$1")
    printf '%s' "${v:-$2}"
}

# Изменить одну строку в настройках: notify_conf_set ИМЯ значение (остальное не трогается)
notify_conf_set() {
    local tmp
    tmp=$(mktemp)
    ( umask 077; grep -v "^${1}=" "$NOTIFY_CONF" > "$tmp"; printf '%s=%q\n' "$1" "$2" >> "$tmp" )
    cat "$tmp" > "$NOTIFY_CONF"
    rm -f "$tmp"
    chmod 600 "$NOTIFY_CONF"
}

# Включены ли релизы фильмов (REL_ON=1 в настройках)
notify_rel_on() {
    [[ -f "$NOTIFY_CONF" ]] && [[ "$(bash -c 'source "$1" 2>/dev/null; echo "${REL_ON:-0}"' _ "$NOTIFY_CONF")" == 1 ]]
}

# Минимальное качество релизов словами и состояние ключа TMDB (для экрана)
notify_rel_min_label() {
    case "$(notify_conf_get REL_MIN webdl)" in
        bluray) echo "BluRay" ;; 4k) echo "4K" ;; *) echo "WEB-DL" ;;
    esac
}
notify_tmdb_state() { if [[ -n "$(notify_conf_get TMDB_KEY "")" ]]; then echo "задан"; else echo "не задан"; fi; }

# Рабочий скрипт: создаётся на сервере (из интернета не скачивается), его запускает таймер systemd
write_notify_worker() {
    # пишем во временный файл и переименовываем: служба бота может в этот момент читать старый файл
    cat > "${NOTIFY_WORKER}.new" <<'WORKER_EOF'
#!/bin/bash
# Lampa: пересылает в Telegram уведомления колокольчика (аккаунт CUB) и релизы фильмов (список «Цифровые релизы»).
# Запускает таймер systemd (без ключей: обычная проверка). Ключи:
#   --check      показать ответ CUB (колокольчик), ничего не отправлять и не запоминать
#   --last       прислать в Telegram последнее уведомление из колокольчика (проверка), ничего не запоминая
#   --rel-check  то же для списка релизов: что отдаёт CUB, как выглядит самое свежее в хорошем качестве
#   --rel-last   прислать в Telegram самый свежий релиз в хорошем качестве (проверка)
#   --bot        меню и настройки в Telegram (служба бота): слушает бота и отвечает на кнопки
#   --premiere   слушает сокет Lampa (служба lampa-notify-ws): премьеры, которые Lampa показывает на вкладке «Lampa»
#   --premiere-one тип/номер   отправить одну премьеру в Telegram (так зовёт слушатель сокета)
CONF="${LAMPA_NOTIFY_CONF:-/etc/lampa-notify.conf}"
STATE_DIR="${LAMPA_NOTIFY_STATE:-/var/lib/lampa-notify}"
LOG="${LAMPA_NOTIFY_LOG:-/var/log/lampa-notify.log}"
SELF="$(readlink -f "$0")"
CHECK_UNIT="${LAMPA_NOTIFY_UNIT:-lampa-notify.service}"   # служба обычной проверки (её запускает таймер)
MIRRORS=(cub.best cub.black durex.monster cubnotrip.top)   # зеркала CUB (из кода Lampa)
MAX_SEND=10          # больше за один раз не шлём, остальное одной строкой
AUTH_ALERT_AFTER=3   # сколько проверок подряд CUB должен отказать, прежде чем написать в Telegram
EVERY_MIN=10         # как часто таймер запускает проверку (для надписи «Статус»)
CHECK=0; [[ "$1" == "--check" ]] && CHECK=1
LAST=0; [[ "$1" == "--last" ]] && LAST=1
REL_CHECK=0; [[ "$1" == "--rel-check" ]] && REL_CHECK=1
REL_LAST=0; [[ "$1" == "--rel-last" ]] && REL_LAST=1
BOT=0; [[ "$1" == "--bot" ]] && BOT=1
PREM_LISTEN=0; [[ "$1" == "--premiere" ]] && PREM_LISTEN=1
PREM_ONE=""; [[ "$1" == "--premiere-one" ]] && PREM_ONE="$2"
WS_PY="${LAMPA_NOTIFY_WS:-/usr/local/sbin/lampa-notify-ws.py}"
WS_UNIT="${LAMPA_NOTIFY_WS_UNIT:-lampa-notify-ws.service}"
mkdir -p "$STATE_DIR"
SEEN="$STATE_DIR/seen"
RSEEN="$STATE_DIR/rel_seen"
PSEEN="$STATE_DIR/prem_seen"       # премьеры из сокета, уже отправленные (тип/номер)
PPEND="$STATE_DIR/prem_pending"    # премьеры, которые не ушли (пауза или сбой Telegram): уйдут при ближайшей проверке
BODY=$(mktemp); RBODY=$(mktemp); RALL=$(mktemp); trap 'rm -f "$BODY" "$RBODY" "$RALL"' EXIT

# ---- Тексты сообщений бота: русский (по умолчанию) и украинский. %s подставляются через printf.
I18N='{
"ru": {
 "ep":"Новая серия","season":"Сезон","episode":"серия","voice":"Озвучка","qnew":"Новое качество","quality":"Качество",
 "reply":"Ответ в обсуждении","friend":"Совет друга","person":"Новый фильм","person_sub":"Вы подписаны","generic":"Уведомление Lampa",
 "rel_new":"Новый релиз","rating":"Рейтинг TMDB","trailer":"Трейлер",
 "prem_title":"Премьера","s_prem":"⭐ Премьеры Lampa","st_prem":"Премьеры Lampa: %s (%s, отправлено: %s)","ws_on":"сокет подключён","ws_off":"сокет не подключён",
 "prem_nokey":"🎬 Премьера в Lampa: %s\nДобавьте ключ TMDB (⚙️ Настройки → 🔑 Ключ TMDB), и здесь будут название, постер и трейлер.",
 "ex_bell":"🧪 Пример: так будут приходить уведомления. Сейчас в колокольчике последнее такое:",
 "ex_rel":"🧪 Пример: так будут приходить релизы. Сейчас в списке самый свежий в хорошем качестве:",
 "chk_bell":"🧪 Проверка: так выглядит последнее уведомление из колокольчика",
 "chk_rel":"🧪 Проверка: так выглядит релиз в хорошем качестве",
 "conn_bell":"✅ Lampa: уведомления подключены. Старые уведомления (%s) пропущены, дальше буду присылать только новые.",
 "conn_rel":"✅ Lampa: релизы фильмов подключены. Сейчас в списке «Цифровые релизы» фильмов в хорошем качестве (%s и выше): %s. Их пропускаю, дальше пришлю только новые.",
 "more_bell":"🔔 Lampa: и ещё %s уведомлений, смотрите колокольчик в приложении.",
 "more_rel":"🎬 Lampa: и ещё %s новых релизов в хорошем качестве, смотрите раздел «Релизы» в приложении.",
 "auth_alert":"⚠️ Lampa: CUB перестал принимать вход в аккаунт. Уведомления о сериях не приходят. Запустите lampa.sh, пункт 5 (Уведомления в Telegram), пункт 1 и войдите в CUB заново.",
 "btn_last":"🔔 Последнее уведомление","btn_rel":"🎬 Последний релиз","btn_status":"📊 Статус","btn_check":"🔄 Проверить сейчас","btn_settings":"⚙️ Настройки",
 "menu_ready":"✅ Меню бота включено",
 "set_title":"⚙️ Настройки","s_lang":"🌐 Язык","s_rel":"🎬 Релизы фильмов","s_min":"🎚 Мин. качество релизов","s_quiet":"🌙 Без звука ночью (23:00–08:00)","s_pause":"⏸ Пауза уведомлений",
 "set_hint":"Меняйте кнопками ниже.","s_tmdb":"🔑 Ключ TMDB","key_set":"задан","key_none":"не задан",
 "tmdb_ask":"🔑 Отправьте ключ TMDB (API Key, 32 символа) следующим сообщением. Я проверю его, сохраню и удалю ваше сообщение из чата. Чтобы удалить сохранённый ключ, отправьте -. Отмена: /cancel",
 "tmdb_ok":"✅ Ключ TMDB сохранён: названия, описания и трейлеры релизов берутся с TMDB на языке бота.",
 "tmdb_bad":"❌ Это не похоже на API Key TMDB (нужно 32 символа: цифры и буквы a-f). Ничего не изменено.",
 "tmdb_401":"❌ TMDB не принял этот ключ. Проверьте, что отправили API Key, а не Read Access Token. Ничего не изменено.",
 "tmdb_down":"⚠️ TMDB не ответил: ключ не проверен и не сохранён. Попробуйте позже.",
 "tmdb_del":"✅ Ключ TMDB удалён.","tmdb_cancel":"Отменено.",
 "tmdb_keep":" Сообщение с ключом удалить не получилось: удалите его из чата вручную.","on":"включено","off":"выключено","lang_name":"Русский",
 "status_title":"📊 Статус","st_check":"Проверка: раз в %s мин, последняя: %s","st_never":"ещё не было","min_ago":"%s мин назад","just_now":"только что",
 "st_seen":"Уведомлений учтено: %s","st_rel":"Релизы фильмов: %s","st_relseen":"%s (учтено %s)",
 "st_cub_bad":"⚠️ CUB не принимает вход в аккаунт. Повторите настройку в lampa.sh (пункт 5 → 1).",
 "checking":"🔄 Проверяю…","check_done":"✅ Проверка прошла, новых уведомлений нет.",
 "no_good":"ℹ️ В первых 3 страницах списка нет фильмов в хорошем качестве.","no_notice":"ℹ️ В колокольчике пока нет уведомлений.",
 "err_cub":"❌ CUB не ответил или не принял вход. Попробуйте позже.","paused":"⏸ Пауза включена: новые уведомления придут после её снятия."
},
"uk": {
 "ep":"Нова серія","season":"Сезон","episode":"серія","voice":"Озвучення","qnew":"Нова якість","quality":"Якість",
 "reply":"Відповідь в обговоренні","friend":"Порада друга","person":"Новий фільм","person_sub":"Ви підписані","generic":"Сповіщення Lampa",
 "rel_new":"Новий реліз","rating":"Рейтинг TMDB","trailer":"Трейлер",
 "prem_title":"Прем’єра","s_prem":"⭐ Прем’єри Lampa","st_prem":"Прем’єри Lampa: %s (%s, надіслано: %s)","ws_on":"сокет підключено","ws_off":"сокет не підключено",
 "prem_nokey":"🎬 Прем’єра в Lampa: %s\nДодайте ключ TMDB (⚙️ Налаштування → 🔑 Ключ TMDB), і тут будуть назва, постер і трейлер.",
 "ex_bell":"🧪 Приклад: так надходитимуть сповіщення. Зараз у дзвіночку останнє таке:",
 "ex_rel":"🧪 Приклад: так надходитимуть релізи. Зараз у списку найсвіжіший у хорошій якості:",
 "chk_bell":"🧪 Перевірка: так виглядає останнє сповіщення з дзвіночка",
 "chk_rel":"🧪 Перевірка: так виглядає реліз у хорошій якості",
 "conn_bell":"✅ Lampa: сповіщення підключено. Старі сповіщення (%s) пропущено, далі надсилатиму лише нові.",
 "conn_rel":"✅ Lampa: релізи фільмів підключено. Зараз у списку «Цифрові релізи» фільмів у хорошій якості (%s і вище): %s. Їх пропускаю, далі надішлю лише нові.",
 "more_bell":"🔔 Lampa: і ще %s сповіщень, дивіться дзвіночок у застосунку.",
 "more_rel":"🎬 Lampa: і ще %s нових релізів у хорошій якості, дивіться розділ «Релізи» в застосунку.",
 "auth_alert":"⚠️ Lampa: CUB перестав приймати вхід в обліковий запис. Сповіщення про серії не надходять. Запустіть lampa.sh, пункт 5 (Сповіщення в Telegram), пункт 1 і увійдіть у CUB знову.",
 "btn_last":"🔔 Останнє сповіщення","btn_rel":"🎬 Останній реліз","btn_status":"📊 Стан","btn_check":"🔄 Перевірити зараз","btn_settings":"⚙️ Налаштування",
 "menu_ready":"✅ Меню бота увімкнено",
 "set_title":"⚙️ Налаштування","s_lang":"🌐 Мова","s_rel":"🎬 Релізи фільмів","s_min":"🎚 Мін. якість релізів","s_quiet":"🌙 Без звуку вночі (23:00–08:00)","s_pause":"⏸ Пауза сповіщень",
 "set_hint":"Змінюйте кнопками нижче.","s_tmdb":"🔑 Ключ TMDB","key_set":"заданий","key_none":"не заданий",
 "tmdb_ask":"🔑 Надішліть ключ TMDB (API Key, 32 символи) наступним повідомленням. Я перевірю його, збережу і видалю ваше повідомлення з чату. Щоб видалити збережений ключ, надішліть -. Скасувати: /cancel",
 "tmdb_ok":"✅ Ключ TMDB збережено: назви, описи і трейлери релізів беруться з TMDB мовою бота.",
 "tmdb_bad":"❌ Це не схоже на API Key TMDB (потрібно 32 символи: цифри та літери a-f). Нічого не змінено.",
 "tmdb_401":"❌ TMDB не прийняв цей ключ. Перевірте, що надіслали API Key, а не Read Access Token. Нічого не змінено.",
 "tmdb_down":"⚠️ TMDB не відповів: ключ не перевірено і не збережено. Спробуйте пізніше.",
 "tmdb_del":"✅ Ключ TMDB видалено.","tmdb_cancel":"Скасовано.",
 "tmdb_keep":" Повідомлення з ключем видалити не вдалося: видаліть його з чату вручну.","on":"увімкнено","off":"вимкнено","lang_name":"Українська",
 "status_title":"📊 Стан","st_check":"Перевірка: раз на %s хв, остання: %s","st_never":"ще не було","min_ago":"%s хв тому","just_now":"щойно",
 "st_seen":"Сповіщень враховано: %s","st_rel":"Релізи фільмів: %s","st_relseen":"%s (враховано %s)",
 "st_cub_bad":"⚠️ CUB не приймає вхід в обліковий запис. Повторіть налаштування в lampa.sh (пункт 5 → 1).",
 "checking":"🔄 Перевіряю…","check_done":"✅ Перевірка пройшла, нових сповіщень немає.",
 "no_good":"ℹ️ У перших 3 сторінках списку немає фільмів у хорошій якості.","no_notice":"ℹ️ У дзвіночку поки немає сповіщень.",
 "err_cub":"❌ CUB не відповів або не прийняв вхід. Спробуйте пізніше.","paused":"⏸ Пауза ввімкнена: нові сповіщення надійдуть після її зняття."
}
}'

# Настройки: файл $CONF читается заново при каждой проверке и в боте при каждом действии
LANG_UI="ru"; LJSON=""
load_conf() {
    source "$CONF" || return 1
    LANG_UI="${LANG_UI:-ru}"; [[ "$LANG_UI" == uk ]] || LANG_UI="ru"
    LJSON=$(jq -c --arg l "$LANG_UI" '.[$l]' <<< "$I18N")
    return 0
}
load_conf || exit 2
t() { jq -r --arg k "$1" '.[$k] // $k' <<< "$LJSON"; }
# Изменить одну строку в файле настроек (остальное не трогается)
conf_set() {
    local tmp
    tmp=$(mktemp)
    ( umask 077; grep -v "^${1}=" "$CONF" > "$tmp"; printf '%s=%q\n' "$1" "$2" >> "$tmp" )
    cat "$tmp" > "$CONF"
    rm -f "$tmp"
    chmod 600 "$CONF" 2>/dev/null
}

log() {
    echo "$(date '+%F %T') $*" | tee -a "$LOG"
    [[ -f "$LOG" && $(stat -c %s "$LOG") -gt 500000 ]] && tail -n 300 "$LOG" > "${LOG}.tmp" && cat "${LOG}.tmp" > "$LOG" && rm -f "${LOG}.tmp"
}

# Тихие часы: если включены (QUIET=1), с 23:00 до 08:00 по времени QUIET_TZ сообщения приходят без звука
quiet_now() {
    [[ "${QUIET:-0}" == 1 ]] || return 1
    local h
    h=$(TZ="${QUIET_TZ:-Europe/Berlin}" date +%H 2>/dev/null) || return 1
    h=$((10#$h))
    (( h >= 23 || h < 8 ))
}

# Текст без разметки HTML (для экрана и запасной отправки): теги убираются, &lt; &gt; &amp; возвращаются
plain() { sed -e 's/<[^>]*>//g' -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g'; }
# TG_HTML=1: сообщение с разметкой HTML (название жирным). TG_R: последний ответ Telegram (чтобы отличить отказ разметки от сбоя сети)
TG_HTML=""; TG_R=""
tg() {
    local r silent=false
    quiet_now && silent=true
    r=$(curl -s -m 20 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" -d "disable_notification=${silent}" ${TG_HTML:+-d parse_mode=HTML} --data-urlencode "text=$1" 2>/dev/null </dev/null)
    TG_R="$r"
    [[ "$r" == *'"ok":true'* ]]
}

# Фото с подписью: tgphoto адрес_картинки подпись. Картинку сначала скачиваем сами (быстро, с коротким таймаутом) и
# загружаем в Telegram файлом: если просить Telegram скачать её по ссылке, он может думать десятки секунд, ответ не
# успевает вернуться, и мы повторили бы уже доставленное. Подпись в Telegram не длиннее 1024 знаков.
tgphoto() {
    local r cap img hc sz silent=false
    quiet_now && silent=true
    cap=$(printf '%s' "$2" | jq -Rrs '.[0:1000]' 2>/dev/null) || cap="$2"
    img=$(mktemp)
    hc=$(curl -sL -m 15 --max-filesize 8000000 -o "$img" -w '%{http_code}' "$1" 2>/dev/null </dev/null)
    sz=$(stat -c %s "$img" 2>/dev/null || echo 0)
    if [[ "$hc" != 200 || "$sz" -lt 1000 ]]; then rm -f "$img"; return 1; fi
    r=$(curl -s -m 30 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendPhoto" \
        --form-string "chat_id=${TG_CHAT}" --form-string "disable_notification=${silent}" ${TG_HTML:+--form-string parse_mode=HTML} \
        -F "photo=@${img};filename=poster.jpg" --form-string "caption=${cap}" 2>/dev/null </dev/null)
    rm -f "$img"
    TG_R="$r"
    [[ "$r" == *'"ok":true'* ]]
}

# Запрос к CUB (тот же, что делает Lampa): api/notice/all с заголовками token и profile.
# with= : советы друзей и новые фильмы актёров из подписок CUB отдаёт только тем, кто их запросил.
# Результат в $BODY. Возврат: 0 = получили; 2 = CUB не принял токен; 1 = CUB недоступен.
FETCH_CODE=""; FETCH_DOMAIN=""; AUTH_CODE=""; AUTH_DOMAIN=""
fetch() {
    local d code auth=0 tried=" " list=() hdr=()
    hdr=(-H "token: $CUB_TOKEN")
    [[ -n "$CUB_PROFILE" ]] && hdr+=(-H "profile: $CUB_PROFILE")
    [[ -s "$STATE_DIR/domain" ]] && list+=("$(head -n1 "$STATE_DIR/domain")")
    list+=("${MIRRORS[@]}")
    for d in "${list[@]}"; do
        [[ "$tried" == *" $d "* ]] && continue
        tried+="$d "
        code=$(curl -s -m 25 -o "$BODY" -w '%{http_code}' "${hdr[@]}" \
            "https://${d}/api/notice/all?with=friend_recommend,person_movie" 2>/dev/null </dev/null)
        FETCH_CODE="$code"; FETCH_DOMAIN="$d"
        if [[ "$code" == 200 ]] && jq -e '.secuses == true' "$BODY" >/dev/null 2>&1; then
            echo "$d" > "$STATE_DIR/domain"
            return 0
        fi
        case "$code" in 200|401|403) auth=1; AUTH_CODE="$code"; AUTH_DOMAIN="$d" ;; esac
    done
    (( auth )) && return 2
    return 1
}

# Как читать запись уведомления: data лежит строкой JSON (так её читает и сама Lampa). Тексты берутся из $L (язык бота).
JQ_DEFS='def dd: (.data | if type=="string" then (fromjson? // {}) else (. // {}) end);
def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
def qfmt: tostring as $o | ($o | ascii_downcase | gsub("[^a-z0-9]"; "")) as $q
  | if ($q|test("4k|uhd|2160")) then "4K" elif ($q|test("remux")) then "Remux" elif ($q|test("bluray")) then "BluRay"
    elif ($q|test("bdrip|brrip")) then "BDRip" elif ($q|test("webdl")) then "WEB-DL" elif ($q|test("webrip")) then "WEBRip"
    else $o end;'
JQ_MSG='try (
  dd as $d | ($d.card // {}) as $c
  | ($c.title // $c.name // $c.original_title // $c.original_name // "") as $t
  | (if $t != "" then ": <b>" + ($t|tostring|esc) + "</b>" else "" end) as $tt
  | (if (($d.comment // "")|tostring) != "" then "\n" + (($d.from // "")|tostring|esc) + ": " + ($d.comment|tostring|esc) else "" end) as $cm
  | if $d.type == "discuss_reply" then "💬 " + $L.reply + $tt + $cm
    elif $d.type == "friend_recommend" then "👍 " + $L.friend + $tt + $cm
    elif $d.type == "person_movie" then
      ([$d.persons | arrays | .[] | .name? // empty | tostring | select(. != "")] | join(", ")) as $p
      | (($c.overview // "") | tostring) as $o
      | "🎬 " + $L.person + $tt + (if $p != "" then "\n👤 " + $L.person_sub + ": " + ($p|esc) else "" end)
        + (if $o != "" then "\n\n" + ((if ($o|length) > 250 then ($o[0:250] | sub("\\s+\\S*$"; "")) + "…" else $o end) | esc) else "" end)
    elif (($c.seasons | type) == "object") and (($c.seasons | length) > 0) then
      ($c.seasons | keys_unsorted | .[-1]) as $s
      | "📺 " + $L.ep + $tt + "\n" + $L.season + " " + ($s|tostring|esc) + ", " + $L.episode + " " + ($c.seasons[$s] | tostring | esc)
        + (if (($d.voice // "")|tostring) != "" then "\n" + $L.voice + ": " + ($d.voice|tostring|esc) else "" end)
    elif (($c.quality // "")|tostring) != "" then "🎞 " + $L.qnew + $tt + "\n" + $L.quality + ": " + ($c.quality|qfmt|esc)
    else "🔔 " + $L.generic + $tt end
) catch ("🔔 " + $L.generic)'

# Постер уведомления: адрес картинки или пусто (как берёт сама Lampa: poster, img, poster_path; путь TMDB дополняем до адреса)
JQ_POSTER='try (
  dd as $d | ($d.card // {}) as $c
  | [$c.poster, $c.img, $c.poster_path, $d.poster_path]
  | map(select(. != null and . != "") | tostring) | (.[0] // "")
  | if test("^https?://") then . elif startswith("/") then "https://image.tmdb.org/t/p/w500" + . else "" end
) catch ""'

# Отправка в Telegram: send_with_poster текст адрес_постера [строка перед текстом]. С постером, если он есть
# и получилось его загрузить, иначе обычным текстом. Возврат 0 = Telegram принял.
# SENT_AS после отправки: photo (с постером), text_noposter (постера нет), text_posterfail (постер есть, но не загрузился).
SENT_AS=""
send_one() {   # send_one текст адрес_постера: с постером, если получилось, иначе текстом (разметка по TG_HTML)
    SENT_AS=""
    if [[ -n "$2" ]] && tgphoto "$2" "$1"; then SENT_AS="photo"; return 0; fi
    if tg "$1"; then
        if [[ -n "$2" ]]; then SENT_AS="text_posterfail"; else SENT_AS="text_noposter"; fi
        return 0
    fi
    return 1
}
send_with_poster() {
    local msg="$1" poster="$2"
    [[ -n "$3" ]] && msg="$3"$'\n\n'"$msg"
    # название выделено жирным (разметка HTML). Если Telegram именно разметку не принял, то же сообщение уходит без неё
    TG_R=""; TG_HTML=1
    if send_one "$msg" "$poster"; then TG_HTML=""; return 0; fi
    TG_HTML=""
    if [[ "$TG_R" == *"parse entities"* ]]; then send_one "$(plain <<< "$msg")" "$poster"; return $?; fi
    return 1
}

# Отправка одной записи колокольчика: send_item запись [строка перед текстом]
send_item() {
    local msg poster id info
    # новый фильм актёра: у CUB карточка без описания и не на языке бота, поэтому (как и Lampa) берём их с TMDB, если есть ключ
    id=$(jq -r "$JQ_DEFS"' dd | select(.type == "person_movie") | .card.id // empty' <<< "$1" 2>/dev/null)
    if [[ "$id" =~ ^[0-9]{1,10}$ ]]; then
        info=$(tmdb_media movie "$id"); [[ -n "$info" ]] || info='{}'
        msg=$(jq -c --argjson i "$info" "$JQ_DEFS"' dd as $d
            | .data = ($d | .card += ($i | {title, overview, poster_path} | with_entries(select(.value != null and .value != ""))))' <<< "$1" 2>/dev/null)
        [[ -n "$msg" ]] && set -- "$msg" "$2"
    fi
    msg=$(jq -r --argjson L "$LJSON" "$JQ_DEFS $JQ_MSG" <<< "$1" 2>/dev/null)
    [[ -z "$msg" ]] && msg="🔔 $(t generic)"
    poster=$(jq -r "$JQ_DEFS $JQ_POSTER" <<< "$1" 2>/dev/null)
    send_with_poster "$msg" "$poster" "$2"
}

# ---- Релизы фильмов: список «Цифровые релизы» из Lampa (его отдаёт CUB, раздел меню Lampa «Релизы»)
# Качество по уровням: 1 WEBRip, 2 WEB-DL, 3 BDRip/BluRay/Remux, 4 4K. Хорошее = не ниже REL_MIN (по умолчанию webdl).
JQ_RDEFS='def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
def qn: ((.release_quality // "") | tostring | ascii_downcase | gsub("[^a-z0-9]"; ""));
def qlevel: qn | if test("4k|uhd|2160") then 4 elif test("bluray|bdrip|brrip|remux") then 3 elif test("webdl") then 2 elif test("webrip") then 1 else 0 end;
def good: qlevel >= $minlvl;
def rid: ((.id // .imdb_id // "") | tostring);
def qlabel: qn as $q | if ($q|test("4k|uhd|2160")) then "4K" elif ($q|test("remux")) then "Remux" elif ($q|test("bluray")) then "BluRay"
  elif ($q|test("bdrip|brrip")) then "BDRip" elif ($q|test("webdl")) then "WEB-DL" elif ($q|test("webrip")) then "WEBRip"
  else ((.release_quality // "") | tostring) end;
'
MINLVL=2; MINLABEL="WEB-DL"
jqr() { jq --argjson minlvl "$MINLVL" "$@"; }
set_minlvl() {
    case "${REL_MIN:-webdl}" in
        bluray) MINLVL=3; MINLABEL="BluRay" ;;
        4k) MINLVL=4; MINLABEL="4K" ;;
        *) MINLVL=2; MINLABEL="WEB-DL" ;;
    esac
}
set_minlvl

# Подпись релиза. Ссылка на трейлер: из TMDB, если есть, иначе поиск на YouTube.
JQ_RMSG='try (
  ((.title // .name // .original_title // .original_name // "") | tostring) as $t
  | (((.release_date // .first_air_date // "") | tostring)[0:4]) as $y
  | ((.overview // "") | tostring | gsub("^\\s+|\\s+$"; "")) as $o
  | (.trailer // ("https://www.youtube.com/results?search_query=" + (($t + " " + $y + " " + $L.trailer) | @uri))) as $tr
  | "🎬 " + $L.rel_new + ": <b>" + ($t|esc) + (if $y != "" then " (" + ($y|esc) + ")" else "" end) + "</b>"
    + "\n" + $L.quality + ": " + (qlabel|esc)
    + (if (((.vote_average // 0) | tonumber? // 0) > 0) then "\n" + $L.rating + ": " + ((.vote_average | tonumber * 10 | round / 10) | tostring) else "" end)
    + (if (((.imdb_rating // 0) | tonumber? // 0) > 0) then "\nIMDb: " + (.imdb_rating | tostring | esc) else "" end)
    + (if $o != "" then "\n\n" + ((if ($o | length) > 250 then ((if ($o[250:251] | test("\\s")) then $o[0:250] else ($o[0:250] | sub("\\s+\\S*$"; "")) end | sub("[,;:\\s-]+$"; "")) + "…") else $o end) | esc) else "" end)
    + "\n\n▶️ " + $L.trailer + ": " + ($tr|esc)
) catch ("🎬 " + $L.rel_new)'
JQ_RPOSTER='try (
  [.poster_path, .poster, .img] | map(select(. != null and . != "") | tostring) | (.[0] // "")
  | if test("^https?://") then . elif startswith("/") then "https://image.tmdb.org/t/p/w500" + . else "" end
) catch ""'

# Дополнительные данные с TMDB (нужен ключ TMDB_KEY): название и описание на языке бота, постер, трейлер.
# Печатает JSON или {} (нет ключа, нет ответа). Ключ вы получаете бесплатно на themoviedb.org (Настройки → API).
tmdb_info() {
    [[ -z "${TMDB_KEY:-}" ]] && { echo '{}'; return 0; }
    local imdb tid r lang vl pl
    lang="ru-RU"; vl="ru,en,null"; pl="ru"
    [[ "$LANG_UI" == uk ]] && { lang="uk-UA"; vl="uk,en,null"; pl="uk"; }
    imdb=$(jq -r '.imdb_id // empty' <<< "$1" 2>/dev/null)
    [[ "$imdb" =~ ^tt[0-9]+$ ]] || { echo '{}'; return 0; }    # как в Lampa: фильм ищется по IMDb id
    r=$(curl -s -m 15 "https://api.themoviedb.org/3/find/${imdb}?api_key=${TMDB_KEY}&external_source=imdb_id" 2>/dev/null </dev/null)
    tid=$(jq -r '.movie_results[0].id // empty' <<< "$r" 2>/dev/null)
    [[ "$tid" =~ ^[0-9]+$ ]] || { echo '{}'; return 0; }
    r=$(curl -s -m 15 "https://api.themoviedb.org/3/movie/${tid}?api_key=${TMDB_KEY}&language=${lang}&append_to_response=videos&include_video_language=${vl}" 2>/dev/null </dev/null)
    jq -c --arg pl "$pl" 'if (.id // null) == null then {} else {
        title: (if ((.overview // "") | tostring | length) > 0 then (.title // null) else null end),
        overview: (if ((.overview // "") | tostring | length) > 0 then .overview else null end),
        poster_path: (.poster_path // null),
        vote_average: (.vote_average // null),
        trailer: ((.videos.results // []) | map(select(.site == "YouTube")) as $v
            | (($v | map(select(.type == "Trailer"))) as $tr | (if ($tr | length) > 0 then $tr else $v end))
            | ((map(select(.iso_639_1 == $pl)) + map(select(.iso_639_1 == "en")) + .) | .[0].key // null)
            | if . then "https://www.youtube.com/watch?v=" + . else null end)
      } end' <<< "$r" 2>/dev/null || echo '{}'
}

# Карточка релиза + данные TMDB поверх (только непустые): печатает JSON
rel_enrich() {
    local info
    info=$(tmdb_info "$1"); [[ -n "$info" ]] || info='{}'
    jq -c --argjson i "$info" '. + ($i | with_entries(select(.value != null and .value != "")))' <<< "$1" 2>/dev/null || echo "$1"
}

# Один запрос списка релизов (страница $1) в $RBODY. Зеркала те же, что у CUB, адрес tmdb.<зеркало>.
fetch_rel() {
    local d code tried=" " list=()
    [[ -s "$STATE_DIR/rel_domain" ]] && list+=("$(head -n1 "$STATE_DIR/rel_domain")")
    list+=("${MIRRORS[@]}")
    for d in "${list[@]}"; do
        [[ "$tried" == *" $d "* ]] && continue
        tried+="$d "
        code=$(curl -s -m 25 -o "$RBODY" -w '%{http_code}' \
            "https://tmdb.${d}/?sort=releases&results=20&page=${1}" 2>/dev/null </dev/null)
        if [[ "$code" == 200 ]] && jq -e '(.results | type) == "array"' "$RBODY" >/dev/null 2>&1; then
            echo "$d" > "$STATE_DIR/rel_domain"
            return 0
        fi
    done
    return 1
}

# Первые 3 страницы списка (60 фильмов, новые сверху) без повторов в $RJSON. Возврат 1 = первая страница не получена.
RJSON="[]"
rel_collect() {
    local p
    : > "$RALL"
    for p in 1 2 3; do
        if ! fetch_rel "$p"; then (( p == 1 )) && return 1; break; fi
        jq -c '.results[]?' "$RBODY" >> "$RALL" 2>/dev/null
    done
    RJSON=$(jqr -cs "$JQ_RDEFS"'reduce .[] as $x ([]; if ($x | rid) == "" or any(.[]; rid == ($x | rid)) then . else . + [$x] end)' "$RALL" 2>/dev/null)
    [[ -n "$RJSON" ]] || RJSON="[]"
    return 0
}

# Хорошие релизы из $RJSON (по одному JSON в строке, новые сверху) в массив goods
goods_from_rjson() {
    mapfile -t goods < <(jqr -c "$JQ_RDEFS"'.[] | select(good)' <<< "$RJSON" 2>/dev/null)
}
rel_id() { jqr -r "$JQ_RDEFS rid" <<< "$1" 2>/dev/null; }
# Текст и постер релиза (с данными TMDB, если есть ключ): rel_build карточка → REL_MSG, REL_POSTER
REL_MSG=""; REL_POSTER=""
rel_build() {
    local it
    it=$(rel_enrich "$1")
    REL_MSG=$(jqr -r --argjson L "$LJSON" "$JQ_RDEFS $JQ_RMSG" <<< "$it" 2>/dev/null)
    [[ -z "$REL_MSG" ]] && REL_MSG="🎬 $(t rel_new)"
    REL_POSTER=$(jq -r "$JQ_RPOSTER" <<< "$it" 2>/dev/null)
}

# Основной проход по релизам (вызывается при каждой проверке, если включено REL_ON=1)
releases_run() {
    local goods it k sent=0 skipped=0 i n
    rel_collect || { log "Релизы: CUB не отдал список, повторю при следующей проверке"; return 0; }
    goods_from_rjson
    n=${#goods[@]}
    if [[ ! -f "$RSEEN" ]]; then
        : > "$RSEEN"
        for it in "${goods[@]}"; do rel_id "$it" >> "$RSEEN"; done
        log "Релизы: первый запуск, фильмов в качестве ${MINLABEL} и выше уже ${n}: пропущены, дальше пришлю только новые"
        tg "$(printf "$(t conn_rel)" "$MINLABEL" "$n")" || log "Telegram не принял сообщение о подключении релизов"
        if (( n > 0 )); then
            rel_build "${goods[0]}"
            send_with_poster "$REL_MSG" "$REL_POSTER" "$(t ex_rel)" || log "Telegram не принял пример релиза"
        fi
        return 0
    fi
    # от старых к новым, чтобы в Telegram они шли в порядке выхода
    for (( i = n - 1; i >= 0; i-- )); do
        it="${goods[$i]}"
        k=$(rel_id "$it")
        [[ -z "$k" ]] && continue
        grep -qxF "$k" "$RSEEN" && continue
        if (( sent >= MAX_SEND )); then echo "$k" >> "$RSEEN"; skipped=$((skipped + 1)); continue; fi
        rel_build "$it"
        if send_with_poster "$REL_MSG" "$REL_POSTER"; then
            echo "$k" >> "$RSEEN"; sent=$((sent + 1))
        else
            log "Релизы: Telegram не принял сообщение, повторю при следующей проверке"
            break
        fi
    done
    (( skipped )) && tg "$(printf "$(t more_rel)" "$skipped")"
    (( sent + skipped )) && log "Релизы: отправлено в Telegram ${sent}$( (( skipped )) && echo ", ещё ${skipped} одной строкой")"
    [[ $(wc -l < "$RSEEN") -gt 3000 ]] && tail -n 2000 "$RSEEN" > "${RSEEN}.tmp" && cat "${RSEEN}.tmp" > "$RSEEN" && rm -f "${RSEEN}.tmp"
    return 0
}

# ---- Премьеры Lampa: сокет Lampa присылает «premiere» (тип и номер TMDB), так же вкладка «Lampa» в колокольчике приложения.
# Сообщения принимает служба lampa-notify-ws (слушатель сокета), для каждой она вызывает этот скрипт с ключом --premiere-one.
# Карточка (название, описание, постер, трейлер) берётся с TMDB по вашему ключу: сам TMDB-ключ приложения Lampa не используется.
JQ_PMSG='try (
  ((.title // .name // .original_title // .original_name // "") | tostring) as $t
  | (((.release_date // .first_air_date // "") | tostring)[0:4]) as $y
  | ((.overview // "") | tostring | gsub("^\\s+|\\s+$"; "")) as $o
  | (.trailer // ("https://www.youtube.com/results?search_query=" + (($t + " " + $y + " " + $L.trailer) | @uri))) as $tr
  | (if .media == "tv" then "📺 " else "🎬 " end) + $L.prem_title + ": <b>" + ($t|esc) + (if $y != "" then " (" + ($y|esc) + ")" else "" end) + "</b>"
    + (if (((.vote_average // 0) | tonumber? // 0) > 0) then "\n" + $L.rating + ": " + ((.vote_average | tonumber * 10 | round / 10) | tostring) else "" end)
    + (if $o != "" then "\n\n" + ((if ($o | length) > 250 then ((if ($o[250:251] | test("\\s")) then $o[0:250] else ($o[0:250] | sub("\\s+\\S*$"; "")) end | sub("[,;:\\s-]+$"; "")) + "…") else $o end) | esc) else "" end)
    + "\n\n▶️ " + $L.trailer + ": " + ($tr|esc)
) catch ("🎬 " + $L.prem_title)'

# Карточка фильма или сериала с TMDB на языке бота. Если описания на этом языке нет, название и описание берутся английские.
# Печатает JSON или {} (нет ключа или TMDB не ответил).
tmdb_media() {   # tmdb_media movie|tv номер
    [[ -z "${TMDB_KEY:-}" ]] && { echo '{}'; return 0; }
    local lang vl pl r en
    lang="ru-RU"; vl="ru,en,null"; pl="ru"
    [[ "$LANG_UI" == uk ]] && { lang="uk-UA"; vl="uk,en,null"; pl="uk"; }
    r=$(curl -s -m 15 "https://api.themoviedb.org/3/${1}/${2}?api_key=${TMDB_KEY}&language=${lang}&append_to_response=videos&include_video_language=${vl}" 2>/dev/null </dev/null)
    jq -e '(.id // null) != null' <<< "$r" > /dev/null 2>&1 || { echo '{}'; return 0; }
    if [[ -z "$(jq -r '(.overview // "") | tostring' <<< "$r" 2>/dev/null)" ]]; then
        en=$(curl -s -m 15 "https://api.themoviedb.org/3/${1}/${2}?api_key=${TMDB_KEY}&language=en-US" 2>/dev/null </dev/null)
        jq -e '(.id // null) != null' <<< "$en" > /dev/null 2>&1 || en='{}'
        r=$(jq -c --argjson e "$en" '. + {title: ($e.title // .title), name: ($e.name // .name), overview: ($e.overview // "")}' <<< "$r" 2>/dev/null || echo "$r")
    fi
    jq -c --arg m "$1" --arg pl "$pl" '{
        media: $m, title: (.title // null), name: (.name // null), release_date: (.release_date // null), first_air_date: (.first_air_date // null),
        overview: (.overview // null), poster_path: (.poster_path // null), vote_average: (.vote_average // null),
        trailer: ((.videos.results // []) | map(select(.site == "YouTube")) as $v
            | (($v | map(select(.type == "Trailer"))) as $tr | (if ($tr | length) > 0 then $tr else $v end))
            | ((map(select(.iso_639_1 == $pl)) + map(select(.iso_639_1 == "en")) + .) | .[0].key // null)
            | if . then "https://www.youtube.com/watch?v=" + . else null end)
      }' <<< "$r" 2>/dev/null || echo '{}'
}

# Сообщение о премьере: premiere_send тип/номер. 0 = Telegram принял, 1 = нет
premiere_send() {
    local m="${1%%/*}" id="${1#*/}" it msg poster=""
    it=$(tmdb_media "$m" "$id")
    if [[ -z "$it" || "$it" == '{}' ]]; then
        msg=$(printf "$(t prem_nokey)" "https://www.themoviedb.org/${m}/${id}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
    else
        msg=$(jqr -r --argjson L "$LJSON" "$JQ_RDEFS $JQ_PMSG" <<< "$it" 2>/dev/null)
        [[ -z "$msg" ]] && msg="🎬 $(t prem_title)"
        poster=$(jq -r "$JQ_RPOSTER" <<< "$it" 2>/dev/null)
    fi
    send_with_poster "$msg" "$poster"
}

# Одна премьера из сокета: проверка настроек, повтор уже отправленного отсекается. Не ушла (пауза, сбой Telegram): в очередь PPEND
premiere_one() {
    local k="$1"
    [[ "$k" =~ ^(movie|tv)/[0-9]{1,10}$ ]] || { log "Премьера Lampa: непонятный номер, пропускаю"; return 0; }
    [[ "${PREM_ON:-1}" == 1 ]] || return 0
    (
        flock 8
        grep -qxF "$k" "$PSEEN" 2>/dev/null && exit 0
        if [[ "${PAUSED:-0}" == 1 ]]; then
            grep -qxF "$k" "$PPEND" 2>/dev/null || echo "$k" >> "$PPEND"
            exit 0
        fi
        if premiere_send "$k"; then
            echo "$k" >> "$PSEEN"
            log "Премьера Lampa: отправлено в Telegram ${k}"
            [[ $(wc -l < "$PSEEN") -gt 1500 ]] && tail -n 1000 "$PSEEN" > "${PSEEN}.tmp" && cat "${PSEEN}.tmp" > "$PSEEN" && rm -f "${PSEEN}.tmp"
        else
            grep -qxF "$k" "$PPEND" 2>/dev/null || echo "$k" >> "$PPEND"
            log "Премьера Lampa: Telegram не принял ${k}, повторю при следующей проверке"
        fi
    ) 8>"$STATE_DIR/prem.lock"
}

# Очередь: вызывается при каждой проверке по таймеру (после паузы или сбоя Telegram)
premiere_flush() {
    [[ -s "$PPEND" ]] || return 0
    local w k
    w="${PPEND}.work"
    mv -f "$PPEND" "$w" 2>/dev/null || return 0
    while read -r k; do [[ -n "$k" ]] && premiere_one "$k"; done < "$w"
    rm -f "$w"
}

# ---------------- Бот: меню и настройки в Telegram (ключ --bot) ----------------
api() {   # api метод [аргументы curl]
    local m="$1"; shift
    curl -s -m 30 -X POST "https://api.telegram.org/bot${TG_TOKEN}/${m}" "$@" 2>/dev/null </dev/null
}
menu_kb() {
    jq -nc --argjson L "$LJSON" '{keyboard: [[{text: $L.btn_last}, {text: $L.btn_rel}], [{text: $L.btn_status}, {text: $L.btn_check}], [{text: $L.btn_settings}]],
        resize_keyboard: true}'
}
bot_send() {   # bot_send текст [клавиатура JSON]
    local a=(-d "chat_id=${TG_CHAT}" --data-urlencode "text=$1")
    [[ -n "$2" ]] && a+=(--data-urlencode "reply_markup=$2")
    api sendMessage "${a[@]}" > /dev/null
}
onoff() { if [[ "$1" == 1 ]]; then t on; else t off; fi; }
tmdb_flag() { if [[ -n "${TMDB_KEY:-}" ]]; then echo 1; else echo 0; fi; }
settings_text() {
    printf '%s\n\n%s: %s\n%s: %s\n%s: %s\n%s: %s\n%s: %s\n%s: %s\n%s: %s\n\n%s' "$(t set_title)" \
        "$(t s_lang)" "$(t lang_name)" "$(t s_tmdb)" "$(if [[ "$(tmdb_flag)" == 1 ]]; then t key_set; else t key_none; fi)" \
        "$(t s_rel)" "$(onoff "${REL_ON:-0}")" "$(t s_prem)" "$(onoff "${PREM_ON:-1}")" "$(t s_min)" "$MINLABEL" \
        "$(t s_quiet)" "$(onoff "${QUIET:-0}")" "$(t s_pause)" "$(onoff "${PAUSED:-0}")" "$(t set_hint)"
}
settings_kb() {
    jq -nc --argjson L "$LJSON" --arg lang "$LANG_UI" --arg rel "${REL_ON:-0}" --arg prem "${PREM_ON:-1}" --arg min "${REL_MIN:-webdl}" --arg q "${QUIET:-0}" --arg p "${PAUSED:-0}" --arg k "$(tmdb_flag)" '
      def ck($c): if $c then "✅ " else "" end;
      def sw($v): if $v == "1" then "✅" else "⬜" end;
      def flip($v): if $v == "1" then "0" else "1" end;
      {inline_keyboard: [
        [{text: (ck($lang == "ru") + "Русский"), callback_data: "lang:ru"}, {text: (ck($lang == "uk") + "Українська"), callback_data: "lang:uk"}],
        [{text: ($L.s_tmdb + " " + sw($k)), callback_data: "tmdb:set"}],
        [{text: ($L.s_rel + " " + sw($rel)), callback_data: ("rel:" + flip($rel))}],
        [{text: ($L.s_prem + " " + sw($prem)), callback_data: ("prem:" + flip($prem))}],
        [{text: (ck($min == "webdl" or ($min != "bluray" and $min != "4k")) + "WEB-DL"), callback_data: "min:webdl"},
         {text: (ck($min == "bluray") + "BluRay"), callback_data: "min:bluray"}, {text: (ck($min == "4k") + "4K"), callback_data: "min:4k"}],
        [{text: ($L.s_quiet + " " + sw($q)), callback_data: ("quiet:" + flip($q))}],
        [{text: ($L.s_pause + " " + sw($p)), callback_data: ("pause:" + flip($p))}]
      ]}'
}
bot_status_text() {
    local now last ago nseen nrel rel line
    now=$(date +%s); last=$(cat "$STATE_DIR/last_run" 2>/dev/null)
    if [[ "$last" =~ ^[0-9]+$ ]]; then
        ago=$(( (now - last) / 60 ))
        if (( ago < 1 )); then ago=$(t just_now); else ago=$(printf "$(t min_ago)" "$ago"); fi
    else
        ago=$(t st_never)
    fi
    nseen=0; [[ -f "$SEEN" ]] && nseen=$(wc -l < "$SEEN")
    if [[ "${REL_ON:-0}" == 1 ]]; then
        nrel=0; [[ -f "$RSEEN" ]] && nrel=$(wc -l < "$RSEEN")
        rel=$(printf "$(t st_relseen)" "$(t on) (${MINLABEL}+)" "$nrel")
    else
        rel=$(t off)
    fi
    local npr=0 ws prem
    [[ -f "$PSEEN" ]] && npr=$(wc -l < "$PSEEN")
    if [[ "$(cat "$STATE_DIR/ws_state" 2>/dev/null)" == 1 ]] && systemctl is-active --quiet "$WS_UNIT" 2>/dev/null; then ws=$(t ws_on); else ws=$(t ws_off); fi
    prem=$(printf "$(t st_prem)" "$(onoff "${PREM_ON:-1}")" "$ws" "$npr")
    printf '%s\n\n%s\n%s\n%s\n%s\n🌐 %s · 🌙 %s · ⏸ %s' "$(t status_title)" "$(printf "$(t st_check)" "$EVERY_MIN" "$ago")" \
        "$(printf "$(t st_seen)" "$nseen")" "$(printf "$(t st_rel)" "$rel")" "$prem" "$(t lang_name)" "$(onoff "${QUIET:-0}")" "$(onoff "${PAUSED:-0}")"
    [[ -f "$STATE_DIR/auth_fail" ]] && printf '\n\n%s' "$(t st_cub_bad)"
}
LOG_LINES() { if [[ -f "$LOG" ]]; then wc -l < "$LOG"; else echo 0; fi; }
bot_callback() {   # bot_callback id_запроса данные id_сообщения
    local cbid="$1" k="${2%%:*}" v="${2#*:}" mid="$3" langchg=0 relchg=0 resume=0 ask=0
    case "$k" in
        lang) if [[ "$v" == ru || "$v" == uk ]]; then conf_set LANG_UI "$v"; langchg=1; fi ;;
        rel) if [[ "$v" == 0 || "$v" == 1 ]]; then conf_set REL_ON "$v"; rm -f "$RSEEN"; relchg=1; fi ;;
        min) case "$v" in webdl|bluray|4k) conf_set REL_MIN "$v"; rm -f "$RSEEN"; relchg=1 ;; esac ;;
        prem) [[ "$v" == 0 || "$v" == 1 ]] && conf_set PREM_ON "$v" ;;
        quiet) [[ "$v" == 0 || "$v" == 1 ]] && conf_set QUIET "$v" ;;
        pause) if [[ "$v" == 0 || "$v" == 1 ]]; then conf_set PAUSED "$v"; [[ "$v" == 0 ]] && resume=1; fi ;;
        tmdb) if [[ "$v" == set ]]; then echo "tmdb $(date +%s)" > "$STATE_DIR/bot_wait"; ask=1; fi ;;
    esac
    load_conf; set_minlvl
    api answerCallbackQuery -d "callback_query_id=${cbid}" > /dev/null
    api editMessageText -d "chat_id=${TG_CHAT}" -d "message_id=${mid}" --data-urlencode "text=$(settings_text)" \
        --data-urlencode "reply_markup=$(settings_kb)" > /dev/null
    (( langchg )) && bot_send "$(t menu_ready)" "$(menu_kb)"
    (( ask )) && bot_send "$(t tmdb_ask)"
    # новая точка отсчёта для релизов / снятая пауза: запускаем проверку сразу, не ждём таймер
    if (( (relchg && ${REL_ON:-0} == 1) || resume )); then systemctl start --no-block "$CHECK_UNIT" > /dev/null 2>&1; fi
}
bot_action() {   # bot_action последнее|релиз|статус|проверить|настройки|меню
    local rc before out
    case "$1" in
        menu) bot_send "$(t menu_ready)" "$(menu_kb)" ;;
        last) "$SELF" --last > /dev/null 2>&1; rc=$?
              if (( rc == 3 )); then bot_send "$(t no_notice)"; elif (( rc != 0 )); then bot_send "$(t err_cub)"; fi ;;
        rel)  "$SELF" --rel-last > /dev/null 2>&1; rc=$?
              if (( rc == 3 )); then bot_send "$(t no_good)"; elif (( rc != 0 )); then bot_send "$(t err_cub)"; fi ;;
        status) bot_send "$(bot_status_text)" ;;
        check)
            [[ "${PAUSED:-0}" == 1 ]] && { bot_send "$(t paused)"; return 0; }
            bot_send "$(t checking)"
            before=$(LOG_LINES)
            systemctl start "$CHECK_UNIT" > /dev/null 2>&1
            out=$(tail -n +"$(( before + 1 ))" "$LOG" 2>/dev/null)
            if [[ "$out" == *"недоступен"* || "$out" == *"не принял"* || "$out" == *"не отдал"* ]]; then bot_send "$(t err_cub)"
            elif [[ "$out" != *"тправлено"* && "$out" != *"ервый запуск"* ]]; then bot_send "$(t check_done)"; fi ;;
        settings) bot_send "$(settings_text)" "$(settings_kb)" ;;
        cancel) bot_send "$(t tmdb_cancel)" ;;
    esac
}
# Бот ждёт ключ TMDB, если нажата кнопка «Ключ TMDB» не больше 10 минут назад
tmdb_waiting() {
    local w
    w=$(cat "$STATE_DIR/bot_wait" 2>/dev/null) || return 1
    [[ "$w" =~ ^tmdb\ ([0-9]+)$ ]] || return 1
    (( $(date +%s) - ${BASH_REMATCH[1]} < 600 ))
}
# Ключ из чата: сообщение с ним сразу удаляется из чата, ключ проверяется (формат и запрос к TMDB) и сохраняется. «-» удаляет ключ.
tmdb_receive() {   # tmdb_receive текст id_сообщения
    local k="${1//[[:space:]]/}" mid="$2" kept="" code r
    rm -f "$STATE_DIR/bot_wait"
    if [[ "$mid" =~ ^[0-9]+$ ]]; then
        r=$(api deleteMessage -d "chat_id=${TG_CHAT}" -d "message_id=${mid}")
        [[ "$r" == *'"ok":true'* ]] || kept=$(t tmdb_keep)
    else
        kept=$(t tmdb_keep)
    fi
    if [[ "$k" == "-" ]]; then conf_set TMDB_KEY ""; load_conf; bot_send "$(t tmdb_del)$kept"; return 0; fi
    if ! [[ "$k" =~ ^[0-9a-fA-F]{32}$ ]]; then bot_send "$(t tmdb_bad)$kept"; return 0; fi
    code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://api.themoviedb.org/3/configuration?api_key=${k}" 2>/dev/null </dev/null)
    case "$code" in
        200) conf_set TMDB_KEY "$k"; load_conf; bot_send "$(t tmdb_ok)$kept" ;;
        401) bot_send "$(t tmdb_401)$kept" ;;
        *) bot_send "$(t tmdb_down)$kept" ;;
    esac
}
handle_update() {
    local u="$1" chat text cbid act
    chat=$(jq -r '(.message.chat.id // .callback_query.message.chat.id // "") | tostring' <<< "$u" 2>/dev/null)
    [[ "$chat" == "$TG_CHAT" ]] || return 0    # отвечаем только вам: чужие сообщения игнорируются
    load_conf; set_minlvl
    cbid=$(jq -r '.callback_query.id // empty' <<< "$u")
    if [[ -n "$cbid" ]]; then
        bot_callback "$cbid" "$(jq -r '.callback_query.data // ""' <<< "$u")" "$(jq -r '.callback_query.message.message_id // ""' <<< "$u")"
        return 0
    fi
    text=$(jq -r '.message.text // empty' <<< "$u")
    [[ -z "$text" ]] && return 0
    case "$text" in
        /start|/start*|/menu|/menu*) act=menu ;;
        /status|/status*) act=status ;;
        /settings|/settings*) act=settings ;;
        /cancel|/cancel*) act=cancel ;;
        *) act=$(jq -r --arg x "$text" '[.[] | (if .btn_last == $x then "last" elif .btn_rel == $x then "rel" elif .btn_status == $x then "status"
                 elif .btn_check == $x then "check" elif .btn_settings == $x then "settings" else empty end)] | .[0] // empty' <<< "$I18N") ;;
    esac
    if [[ -z "$act" ]]; then
        # обычный текст: это ключ TMDB, только если перед этим нажата кнопка «Ключ TMDB»; иначе игнорируем
        tmdb_waiting && tmdb_receive "$text" "$(jq -r '.message.message_id // empty' <<< "$u")"
        return 0
    fi
    rm -f "$STATE_DIR/bot_wait"    # кнопка меню или команда отменяет ожидание ключа
    bot_action "$act"
    return 0
}
bot_main() {
    local off="" r mx
    echo "Бот меню запущен"
    [[ -s "$STATE_DIR/bot_offset" ]] && off=$(cat "$STATE_DIR/bot_offset")
    if [[ ! "$off" =~ ^[0-9]+$ ]]; then    # первый запуск: старые сообщения боту пропускаем
        r=$(api getUpdates -d "offset=-1" -d "timeout=0")
        mx=$(jq -r '[.result[]?.update_id] | max // empty' <<< "$r" 2>/dev/null)
        off=0; [[ "$mx" =~ ^[0-9]+$ ]] && off=$(( mx + 1 ))
        echo "$off" > "$STATE_DIR/bot_offset"
    fi
    # меню: при первом запуске, при смене языка и после смены вида меню (метка :2)
    if [[ "$(cat "$STATE_DIR/bot_menu_lang" 2>/dev/null)" != "${LANG_UI}:2" ]]; then
        bot_send "$(t menu_ready)" "$(menu_kb)" && echo "${LANG_UI}:2" > "$STATE_DIR/bot_menu_lang"
    fi
    while true; do
        load_conf; set_minlvl
        r=$(api getUpdates -d "offset=${off}" -d "timeout=50" -d 'allowed_updates=["message","callback_query"]')
        if ! jq -e '.ok == true' <<< "$r" > /dev/null 2>&1; then sleep 10; continue; fi
        while IFS= read -r u; do
            [[ -n "$u" ]] && handle_update "$u"
        done < <(jq -c '.result[]?' <<< "$r")
        mx=$(jq -r '[.result[]?.update_id] | max // empty' <<< "$r" 2>/dev/null)
        if [[ "$mx" =~ ^[0-9]+$ ]]; then off=$(( mx + 1 )); echo "$off" > "$STATE_DIR/bot_offset"; fi
    done
}
if (( BOT )); then bot_main; exit 0; fi
if [[ -n "$PREM_ONE" ]]; then premiere_one "$PREM_ONE"; exit 0; fi
if (( PREM_LISTEN )); then
    [[ -f "$WS_PY" ]] || { log "Слушатель сокета не найден: $WS_PY"; exit 1; }
    export STATE_DIR LOG SELF CUB_TOKEN CUB_PROFILE
    exec python3 -I "$WS_PY"
fi

# ---- Режим --check: что отвечает CUB (ничего не отправляется и не запоминается)
if (( CHECK )); then
    fetch; rc=$?
    if (( rc == 2 )); then
        echo "❌ CUB не принял токен (ответ HTTP ${AUTH_CODE}, зеркало ${AUTH_DOMAIN}). Войдите в аккаунт CUB заново и повторите настройку."
        exit 2
    elif (( rc == 1 )); then
        echo "❌ CUB не отвечает ни на одном зеркале (последний ответ HTTP ${FETCH_CODE:-нет})."
        echo "   Бывает временно: попробуйте позже."
        exit 1
    fi
    total=$(jq '[.notice[]?] | length' "$BODY" 2>/dev/null || echo 0)
    eps=$(jq "$JQ_DEFS [.notice[]? | dd | select(try ((.card.seasons|type)==\"object\") catch false)] | length" "$BODY" 2>/dev/null || echo 0)
    withvoice=$(jq "$JQ_DEFS [.notice[]? | dd | select(try ((.card.seasons|type)==\"object\") catch false) | select(try ((.voice // \"\") != \"\") catch false)] | length" "$BODY" 2>/dev/null || echo 0)
    withposter=$(jq "$JQ_DEFS [.notice[]? | ($JQ_POSTER) | select(. != \"\")] | length" "$BODY" 2>/dev/null || echo 0)
    sample=$(jq -r --argjson L "$LJSON" "$JQ_DEFS [.notice[]?] | sort_by(.time // 0) | last | select(. != null) | ($JQ_MSG)" "$BODY" 2>/dev/null | plain)
    echo "✅ CUB ответил: ${FETCH_DOMAIN} (HTTP ${FETCH_CODE})"
    echo "   Уведомлений в колокольчике: ${total}"
    echo "   Из них о новых сериях: ${eps}, озвучка указана в: ${withvoice}"
    echo "   С постером (придут картинкой): ${withposter} из ${total}"
    if [[ -n "$sample" ]]; then
        echo "   Последнее уведомление придёт в Telegram в таком виде:"
        sed 's/^/     | /' <<< "$sample"
    fi
    exit 0
fi

# ---- Режим --last: прислать в Telegram последнее уведомление (проверка), ничего не запоминая
if (( LAST )); then
    fetch; rc=$?
    if (( rc == 2 )); then
        echo "❌ CUB не принял токен (ответ HTTP ${AUTH_CODE}, зеркало ${AUTH_DOMAIN}). Войдите в аккаунт CUB заново и повторите настройку."
        exit 2
    elif (( rc == 1 )); then
        echo "❌ CUB не отвечает ни на одном зеркале (последний ответ HTTP ${FETCH_CODE:-нет}). Попробуйте позже."
        exit 1
    fi
    last=$(jq -c '[.notice[]?] | sort_by(.time // 0) | last // empty' "$BODY" 2>/dev/null)
    if [[ -z "$last" ]]; then
        echo "ℹ️ В колокольчике пока нет уведомлений, присылать нечего."
        exit 3
    fi
    if send_item "$last" "$(t chk_bell)"; then
        case "$SENT_AS" in
            photo) echo "✅ Отправлено в Telegram с постером." ;;
            text_posterfail) echo "✅ Отправлено в Telegram текстом: постер у уведомления есть, но его не удалось скачать или Telegram не принял картинку." ;;
            *) echo "✅ Отправлено в Telegram текстом: у этого уведомления нет постера." ;;
        esac
        exit 0
    fi
    echo "❌ Telegram не принял сообщение. Проверьте, что не заблокировали бота (пункт 2 покажет бота и чат)."
    exit 1
fi

# ---- Режим --rel-check: что отдаёт CUB в списке релизов (ничего не отправляется и не запоминается)
if (( REL_CHECK )); then
    if ! rel_collect; then
        echo "❌ CUB не отдал список релизов ни на одном зеркале."
        echo "   Бывает временно: попробуйте позже. Если так всегда, формат запроса мог измениться: напишите мне."
        exit 1
    fi
    total=$(jq 'length' <<< "$RJSON")
    ngood=$(jqr "$JQ_RDEFS"'[.[] | select(good)] | length' <<< "$RJSON")
    labels=$(jq -r '[.[] | ((.release_quality // "нет") | tostring)] | group_by(.) | map("\(.[0]): \(length)") | join(", ")' <<< "$RJSON")
    ntitle=$(jq '[.[] | select(((.title // .name // .original_title // "") | tostring) != "")] | length' <<< "$RJSON")
    nover=$(jq '[.[] | select(((.overview // "") | tostring) != "")] | length' <<< "$RJSON")
    nposter=$(jq "[.[] | ($JQ_RPOSTER) | select(. != \"\")] | length" <<< "$RJSON")
    echo "✅ CUB отдал список релизов: фильмов в первых 3 страницах: ${total}"
    echo "   Качество в списке: ${labels:-нет данных}"
    echo "   В качестве ${MINLABEL} и выше: ${ngood}"
    echo "   Есть название: ${ntitle}, описание: ${nover}, постер: ${nposter} (из ${total})"
    first=$(jqr -c "$JQ_RDEFS"'[.[] | select(good)] | .[0] // empty' <<< "$RJSON")
    if [[ -n "$first" ]]; then
        if [[ -n "${TMDB_KEY:-}" ]]; then
            info=$(tmdb_info "$first")
            if [[ "$info" == "{}" || -z "$info" ]]; then
                if [[ "$(jq -r '.imdb_id // ""' <<< "$first")" =~ ^tt[0-9]+$ ]]; then
                    echo "   TMDB: ключ задан, но ответа нет (ключ неверный или TMDB недоступен): названия и трейлер берутся без TMDB"
                else
                    echo "   TMDB: ключ задан, но у этого фильма в списке нет IMDb id, поэтому TMDB для него не использован"
                fi
            else
                echo "   TMDB: ключ работает, название и описание на языке бота, трейлер: $(jq -r '.trailer // "не найден (будет ссылка на поиск YouTube)"' <<< "$info")"
            fi
        else
            echo "   TMDB: ключ не задан (в боте: ⚙️ Настройки → 🔑 Ключ TMDB): без него названия как у CUB, а вместо трейлера ссылка на поиск YouTube"
        fi
        rel_build "$first"
        echo "   Самый свежий в хорошем качестве придёт в Telegram в таком виде:"
        plain <<< "$REL_MSG" | sed 's/^/     | /'
    fi
    exit 0
fi

# ---- Режим --rel-last: прислать в Telegram самый свежий релиз в хорошем качестве (проверка), ничего не запоминая
if (( REL_LAST )); then
    if ! rel_collect; then
        echo "❌ CUB не отдал список релизов ни на одном зеркале. Попробуйте позже."
        exit 1
    fi
    first=$(jqr -c "$JQ_RDEFS"'[.[] | select(good)] | .[0] // empty' <<< "$RJSON")
    if [[ -z "$first" ]]; then
        echo "ℹ️ В первых 3 страницах списка нет фильмов в качестве ${MINLABEL} и выше, присылать нечего."
        exit 3
    fi
    rel_build "$first"
    if send_with_poster "$REL_MSG" "$REL_POSTER" "$(t chk_rel)"; then
        case "$SENT_AS" in
            photo) echo "✅ Отправлено в Telegram с постером." ;;
            text_posterfail) echo "✅ Отправлено в Telegram текстом: постер есть, но его не удалось скачать или Telegram не принял картинку." ;;
            *) echo "✅ Отправлено в Telegram текстом: у этого фильма нет постера." ;;
        esac
        exit 0
    fi
    echo "❌ Telegram не принял сообщение."
    exit 1
fi

# ---- Обычный запуск (по таймеру)
exec 9>"$STATE_DIR/lock"
flock -n 9 || { log "Другая проверка ещё идёт, пропускаю"; exit 0; }
date +%s > "$STATE_DIR/last_run"
[[ "${PAUSED:-0}" == 1 ]] && exit 0      # пауза из меню бота: ничего не проверяем, всё придёт после снятия паузы
premiere_flush
(( ${REL_ON:-0} == 1 )) && releases_run
fetch; rc=$?
if (( rc == 2 )); then
    n=$(( $(cat "$STATE_DIR/auth_fail" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$STATE_DIR/auth_fail"
    log "CUB не принял токен (HTTP ${AUTH_CODE}, зеркало ${AUTH_DOMAIN}), подряд: ${n}"
    if (( n >= AUTH_ALERT_AFTER )) && [[ ! -f "$STATE_DIR/auth_alerted" ]]; then
        tg "$(t auth_alert)" && touch "$STATE_DIR/auth_alerted"
    fi
    exit 0
elif (( rc == 1 )); then
    log "CUB недоступен (последний ответ HTTP ${FETCH_CODE:-нет}), повторю при следующей проверке"
    exit 0
fi
rm -f "$STATE_DIR/auth_fail" "$STATE_DIR/auth_alerted"

mapfile -t ITEMS < <(jq -c '[.notice[]?] | sort_by(.time // 0) | .[]' "$BODY" 2>/dev/null)
keyof() { printf '%s' "$1" | sha1sum | cut -d' ' -f1; }
# Ключ «по смыслу»: тип, фильм (id или название), сезон и серия, качество, комментарий. Без времени и озвучки: если CUB
# заново выдал то же уведомление (другое время или состав данных), второй раз оно в Telegram не придёт.
# Старый ключ (sha1 всей записи) тоже хранится в seen, поэтому после обновления ранее отправленное не придёт снова.
skeyof() {
    local j
    j=$(jq -c "$JQ_DEFS"'dd as $d | ($d.card // {}) as $c
        | [($d.type // ""), ($c.id // $c.title // $c.name // $c.original_title // ""),
           (try (($c.seasons | keys_unsorted | .[-1]) as $s | [$s, $c.seasons[$s]]) catch ""),
           ($c.quality // ""), ($d.comment // ""), ($d.from // "")]' <<< "$1" 2>/dev/null) || j="$1"
    printf 's:%s' "$(printf '%s' "$j" | sha1sum | cut -d' ' -f1)"
}
# Запись уже отправлена? (по старому или по смысловому ключу)
seen_item() { grep -qxF "$1" "$SEEN" || grep -qxF "$2" "$SEEN"; }
mark_item() { printf '%s\n%s\n' "$1" "$2" >> "$SEEN"; }

# Первый запуск: всё, что уже есть в колокольчике, считаем прочитанным, чтобы не завалить Telegram старым
if [[ ! -f "$SEEN" ]]; then
    : > "$SEEN"
    for it in "${ITEMS[@]}"; do mark_item "$(keyof "$it")" "$(skeyof "$it")"; done
    log "Первый запуск: ${#ITEMS[@]} старых уведомлений пропущено, дальше буду присылать только новые"
    tg "$(printf "$(t conn_bell)" "${#ITEMS[@]}")" || log "Telegram не принял сообщение о подключении"
    if (( ${#ITEMS[@]} > 0 )); then
        send_item "${ITEMS[$(( ${#ITEMS[@]} - 1 ))]}" "$(t ex_bell)" || log "Telegram не принял пример уведомления"
    fi
    exit 0
fi

sent=0; skipped=0
for it in "${ITEMS[@]}"; do
    k=$(keyof "$it"); k2=$(skeyof "$it")
    seen_item "$k" "$k2" && continue
    if (( sent >= MAX_SEND )); then mark_item "$k" "$k2"; skipped=$((skipped + 1)); continue; fi
    if send_item "$it"; then
        mark_item "$k" "$k2"; sent=$((sent + 1))
        # сама запись в журнал: если снова придёт дубль, по ней видно, чем он отличается (в ней нет токенов и паролей)
        log "Отправлено: $(printf '%s' "$it" | cut -c1-400)"
    else
        log "Telegram не принял сообщение, повторю при следующей проверке"
        break
    fi
done
(( skipped )) && tg "$(printf "$(t more_bell)" "$skipped")"
(( sent + skipped )) && log "Отправлено в Telegram: ${sent}$( (( skipped )) && echo ", ещё ${skipped} одной строкой")"
[[ $(wc -l < "$SEEN") -gt 6000 ]] && tail -n 4000 "$SEEN" > "${SEEN}.tmp" && cat "${SEEN}.tmp" > "$SEEN" && rm -f "${SEEN}.tmp"
exit 0
WORKER_EOF
    chmod 755 "${NOTIFY_WORKER}.new" && mv -f "${NOTIFY_WORKER}.new" "$NOTIFY_WORKER"
}

# Слушатель сокета Lampa (премьеры). Пишем во временный файл и переименовываем, как рабочий скрипт
write_notify_ws() {
    cat > "${NOTIFY_WS_PY}.new" <<'WS_EOF'
#!/usr/bin/env python3
# Lampa: слушает сокет Lampa (wss://зеркало CUB:8443). Когда сервер присылает сообщение «premiere» (тип и номер TMDB),
# вызывает рабочий скрипт: lampa-notify.sh --premiere-one тип/номер (он делает карточку и шлёт её в Telegram).
# Только стандартная библиотека Python 3. Токены в журнал не пишутся.
import os, sys, ssl, socket, json, time, base64, struct, subprocess, random, signal

MIRRORS = ["cub.best", "kurwa-bober.ninja", "nackhui.com"]   # зеркала сокета из кода Lampa
PORT = 8443
STATE = os.environ.get("STATE_DIR", "/var/lib/lampa-notify")
LOG = os.environ.get("LOG", "/var/log/lampa-notify.log")
SELF = os.environ.get("SELF", "/usr/local/sbin/lampa-notify.sh")
TOKEN = os.environ.get("CUB_TOKEN", "")
PROFILE = os.environ.get("CUB_PROFILE", "")
UID = "tg%08x" % random.getrandbits(32)
seen_methods = set()

signal.signal(signal.SIGCHLD, signal.SIG_IGN)   # дочерние запуски не остаются «зомби»


def log(text):
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + text + "\n")
    except OSError:
        pass


def set_state(v):
    try:
        with open(os.path.join(STATE, "ws_state"), "w") as f:
            f.write(v)
    except OSError:
        pass


def send_frame(s, opcode, payload=b""):
    n = len(payload)
    hdr = bytes([0x80 | opcode])
    if n < 126:
        hdr += bytes([0x80 | n])
    elif n < 65536:
        hdr += bytes([0x80 | 126]) + struct.pack(">H", n)
    else:
        hdr += bytes([0x80 | 127]) + struct.pack(">Q", n)
    mask = os.urandom(4)
    s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))


def parse(buf):
    """Один готовый кадр из начала buf: (fin, opcode, payload, сколько байт занял) или None, если данных ещё не хватает."""
    if len(buf) < 2:
        return None
    b0, b1 = buf[0], buf[1]
    n, i = b1 & 0x7F, 2
    if n == 126:
        if len(buf) < 4:
            return None
        n, i = struct.unpack(">H", bytes(buf[2:4]))[0], 4
    elif n == 127:
        if len(buf) < 10:
            return None
        n, i = struct.unpack(">Q", bytes(buf[2:10]))[0], 10
    if b1 & 0x80:
        raise OSError("сервер прислал кадр с маской")
    if n > (1 << 22):
        raise OSError("слишком большой кадр")
    if len(buf) < i + n:
        return None
    return b0 & 0x80, b0 & 0x0F, bytes(buf[i:i + n]), i + n


def connect(host):
    raw = socket.create_connection((host, PORT), timeout=15)
    s = ssl.create_default_context().wrap_socket(raw, server_hostname=host)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET / HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (host, PORT, key)).encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = s.recv(4096)
        if not d:
            raise OSError("соединение закрыто при рукопожатии")
        buf += d
        if len(buf) > 65536:
            raise OSError("слишком длинный ответ при рукопожатии")
    head, _, rest = buf.partition(b"\r\n\r\n")
    first = head.split(b"\r\n")[0].decode(errors="replace")
    if " 101" not in first:
        raise OSError("рукопожатие не принято: " + first[:80])
    return s, rest


def handle(text):
    if text == "pong":
        return
    try:
        m = json.loads(text)
    except ValueError:
        return
    if not isinstance(m, dict):
        return
    meth = m.get("method")
    if meth == "premiere":
        d = m.get("data") if isinstance(m.get("data"), dict) else {}
        typ, mid = str(d.get("type", "")), str(d.get("id", ""))
        log("Сокет: premiere " + text[:300])
        if typ in ("movie", "tv") and mid.isdigit() and len(mid) <= 10:
            subprocess.Popen([SELF, "--premiere-one", typ + "/" + mid],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif meth not in seen_methods:
        seen_methods.add(meth)
        log("Сокет: получен метод %s (дальше такие не записываю)" % str(meth)[:40])


def session(host):
    s, rest = connect(host)
    s.settimeout(5)
    account = {"token": TOKEN}
    if PROFILE:
        account["profile"] = {"id": int(PROFILE) if PROFILE.isdigit() else PROFILE}
    # так же, как приложение Lampa при подключении (premium не заявляем: у нас нет приложения)
    send_frame(s, 1, json.dumps({"method": "start", "version": 2, "device_id": UID, "name": "Server - Telegram",
                                 "account": account, "premium": 0, "terminal": ""}).encode())
    set_state("1")
    log("Сокет: подключён к " + host)
    buf, frag = bytearray(rest), b""
    last_ping = last_rx = time.time()
    while True:
        now = time.time()
        if now - last_ping > 30:
            send_frame(s, 1, b"ping")      # как у Lampa: текстовый ping раз в 30 секунд, сервер отвечает pong
            last_ping = now
        if now - last_rx > 100:
            raise OSError("сервер не отвечает")
        try:
            d = s.recv(65536)
            if d == b"":
                raise OSError("соединение закрыто сервером")
            buf += d
            last_rx = time.time()
        except socket.timeout:
            pass
        while True:
            fr = parse(buf)
            if fr is None:
                break
            fin, op, payload, used = fr
            del buf[:used]
            if op == 8:
                raise OSError("сервер закрыл соединение")
            if op == 9:
                send_frame(s, 10, payload)
                continue
            if op == 10:
                continue
            frag = payload if op in (1, 2) else frag + payload
            if fin:
                handle(frag.decode("utf-8", "replace"))
                frag = b""


def main():
    set_state("0")
    i, delay = 0, 5
    while True:
        host = MIRRORS[i % len(MIRRORS)]
        i += 1
        t0 = time.time()
        try:
            session(host)
        except Exception as e:
            log("Сокет: %s: %s" % (host, str(e)[:120]))
        set_state("0")
        if time.time() - t0 > 60:
            delay = 5
        time.sleep(delay)
        delay = min(delay * 2, 300)


if __name__ == "__main__":
    main()
WS_EOF
    chmod 755 "${NOTIFY_WS_PY}.new" && mv -f "${NOTIFY_WS_PY}.new" "$NOTIFY_WS_PY"
}

# Службы systemd: служба (одна проверка) и таймер (каждые NOTIFY_EVERY)
write_notify_units() {
    cat > "$NOTIFY_UNIT_DIR/${NOTIFY_UNIT}.service" <<EOF
[Unit]
Description=Lampa: уведомления CUB в Telegram
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${NOTIFY_WORKER}
Nice=10
EOF
    cat > "$NOTIFY_UNIT_DIR/${NOTIFY_UNIT}.timer" <<EOF
[Unit]
Description=Lampa: проверка уведомлений CUB раз в ${NOTIFY_EVERY_TXT}

[Timer]
OnBootSec=2min
OnUnitActiveSec=${NOTIFY_EVERY}
AccuracySec=30s
Unit=${NOTIFY_UNIT}.service

[Install]
WantedBy=timers.target
EOF
    cat > "$NOTIFY_UNIT_DIR/${NOTIFY_BOT_UNIT}.service" <<EOF
[Unit]
Description=Lampa: меню и настройки бота в Telegram
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${NOTIFY_WORKER} --bot
Restart=always
RestartSec=10
Nice=10

[Install]
WantedBy=multi-user.target
EOF
    cat > "$NOTIFY_UNIT_DIR/${NOTIFY_WS_UNIT}.service" <<EOF
[Unit]
Description=Lampa: премьеры из сокета Lampa в Telegram
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${NOTIFY_WORKER} --premiere
Restart=always
RestartSec=10
Nice=10

[Install]
WantedBy=multi-user.target
EOF
}

# Удаление всего, что создаёт настройка (без вопросов; пакет jq отдельно: notify_offer_purge_pkgs)
rm_notify() {
    echo "Удаление уведомлений Lampa в Telegram..."
    systemctl disable --now "${NOTIFY_BOT_UNIT}.service" &> /dev/null
    systemctl disable --now "${NOTIFY_WS_UNIT}.service" &> /dev/null
    systemctl disable --now "${NOTIFY_UNIT}.timer" &> /dev/null
    systemctl stop "${NOTIFY_UNIT}.service" &> /dev/null
    rm -f "${NOTIFY_UNIT_DIR:?}/${NOTIFY_UNIT:?}.timer" "${NOTIFY_UNIT_DIR:?}/${NOTIFY_UNIT:?}.service" \
          "${NOTIFY_UNIT_DIR:?}/${NOTIFY_BOT_UNIT:?}.service" "${NOTIFY_UNIT_DIR:?}/${NOTIFY_WS_UNIT:?}.service" \
          "${NOTIFY_WORKER:?}" "${NOTIFY_WORKER:?}.new" "${NOTIFY_WS_PY:?}" "${NOTIFY_WS_PY:?}.new" "${NOTIFY_CONF:?}" "${NOTIFY_LOG:?}"
    rm -rf "$NOTIFY_STATE_DIR"
    systemctl daemon-reload &> /dev/null
}

# Сколько строк сейчас в журнале и вывод только новых строк после этого числа
notify_log_lines() { if [[ -f "$NOTIFY_LOG" ]]; then wc -l < "$NOTIFY_LOG"; else echo 0; fi; }
notify_log_since() { tail -n +"$(( ${1:-0} + 1 ))" "$NOTIFY_LOG" 2>/dev/null; }

# Пункт 1: настройка с нуля
notify_setup() {
    echo ""
    echo "Уведомления Lampa в Telegram"
    echo "Сервер раз в ${NOTIFY_EVERY_TXT} спрашивает у CUB ваши уведомления (те же, что в колокольчике Lampa) и присылает новые"
    echo "в Telegram отдельным ботом. Работает и при выключенном ТВ. Понадобятся: Telegram и вход в свой аккаунт CUB."
    if notify_installed; then
        echo ""
        echo "ℹ️ Уведомления уже настроены. Если продолжить, бот и вход в CUB нужно ввести заново."
        ask_no "Настроить заново?" || { echo "Отменено."; return 0; }
    fi
    ensure_notify_deps || return 1
    notify_ask_bot || { echo "Настройка остановлена, ничего не изменено."; return 1; }
    notify_ask_cub || { echo "Настройка остановлена, ничего не изменено."; return 1; }
    notify_ask_lang "$(notify_conf_get LANG_UI ru)"
    N_TMDB_KEY=$(notify_conf_get TMDB_KEY "")
    if [[ "$N_LANG_UI" == uk && -z "$N_TMDB_KEY" ]]; then notify_ask_tmdb_setup; fi

    # Проверка на временных файлах: старые настройки не трогаем, пока новые не проверены
    echo ""
    echo "Проверяю вход в CUB..."
    write_notify_worker || { echo "❌ Не удалось создать ${NOTIFY_WORKER}."; return 1; }
    local tmpconf tmpstate rc
    tmpconf=$(mktemp); tmpstate=$(mktemp -d)
    write_notify_conf "$tmpconf"
    LAMPA_NOTIFY_CONF="$tmpconf" LAMPA_NOTIFY_STATE="$tmpstate" LAMPA_NOTIFY_LOG=/dev/null "$NOTIFY_WORKER" --check
    rc=$?
    rm -rf "$tmpconf" "$tmpstate"
    if (( rc == 0 )); then
        echo "   Если число уведомлений не похоже на колокольчик на ТВ, возможно, там выбран другой профиль CUB:"
        echo "   повторите настройку запасным способом (строка из браузера после выбора нужного профиля)."
    fi
    if (( rc == 2 )); then
        echo "Настройка остановлена, ничего не изменено."
        return 1
    elif (( rc != 0 )); then
        ask_no "Всё равно включить уведомления (CUB мог ответить временно)?" || { echo "Настройка остановлена, ничего не изменено."; return 1; }
    fi

    echo ""
    echo "Включаю уведомления..."
    # остальные настройки (релизы, минимум качества, тихий режим, пауза, ключ TMDB) при повторной настройке сохраняются
    N_REL_ON=$(notify_conf_get REL_ON 0); N_REL_MIN=$(notify_conf_get REL_MIN webdl); N_QUIET=$(notify_conf_get QUIET 0)
    N_PAUSED=$(notify_conf_get PAUSED 0); N_PREM_ON=$(notify_conf_get PREM_ON 1)
    systemctl disable --now "${NOTIFY_BOT_UNIT}.service" &> /dev/null
    systemctl disable --now "${NOTIFY_WS_UNIT}.service" &> /dev/null
    systemctl disable --now "${NOTIFY_UNIT}.timer" &> /dev/null
    rm -rf "$NOTIFY_STATE_DIR"; mkdir -p "$NOTIFY_STATE_DIR"
    write_notify_conf "$NOTIFY_CONF"
    write_notify_ws
    write_notify_units
    systemctl daemon-reload
    systemctl enable --now "${NOTIFY_UNIT}.timer" > /dev/null 2>&1 || { echo "❌ Не удалось запустить таймер ${NOTIFY_UNIT}.timer."; return 1; }
    local before
    before=$(notify_log_lines)
    systemctl start "${NOTIFY_UNIT}.service"   # первая проверка: запоминает старые уведомления и присылает «подключено»
    echo ""
    notify_log_since "$before"
    systemctl enable --now "${NOTIFY_BOT_UNIT}.service" > /dev/null 2>&1 || echo "⚠️ Не удалось запустить службу меню бота ${NOTIFY_BOT_UNIT}.service: уведомления работают, но кнопок в Telegram не будет."
    systemctl enable --now "${NOTIFY_WS_UNIT}.service" > /dev/null 2>&1 || echo "⚠️ Не удалось запустить службу премьер ${NOTIFY_WS_UNIT}.service: колокольчик работает, но премьеры Lampa приходить не будут."
    echo ""
    echo "✅ Готово. В Telegram должно прийти сообщение «уведомления подключены», пример последнего уведомления и кнопки меню."
    echo "   Меню и настройки бота: кнопки внизу экрана Telegram (значок из четырёх квадратов рядом со скрепкой)."
    echo "   Дальше скрипт проверяет колокольчик раз в ${NOTIFY_EVERY_TXT} и присылает только новое."
    echo "   Уведомления о новых фильмах включаются в боте: ⚙️ Настройки → 🎬 Релизы фильмов (там же ключ TMDB, минимум качества, пауза и тихий режим)."
    echo "   Премьеры Lampa (то, что на вкладке «Lampa» в колокольчике) приходят сразу, их можно выключить там же: ⭐ Премьеры Lampa. Название и постер берутся с TMDB: нужен ключ TMDB."
    echo "   Посмотреть состояние: пункт 2 этого меню."
    return 0
}

# Пункт 2: состояние и журнал
notify_status() {
    if ! notify_installed; then echo "ℹ️ Уведомления не настроены (пункт 1)."; return 0; fi
    local tok chat n nr
    tok=$(bash -c 'source "$1" 2>/dev/null; echo "$TG_TOKEN"' _ "$NOTIFY_CONF")
    chat=$(bash -c 'source "$1" 2>/dev/null; echo "$TG_CHAT"' _ "$NOTIFY_CONF")
    echo ""
    echo "Бот: ${tok:0:10}... (чат ${chat:-не задан})"
    echo "Проверка: раз в ${NOTIFY_EVERY_TXT}; таймер: $(systemctl is-active "${NOTIFY_UNIT}.timer" 2>/dev/null)"
    echo "Меню бота в Telegram (кнопки): $(systemctl is-active "${NOTIFY_BOT_UNIT}.service" 2>/dev/null)"
    echo "Язык бота: $(notify_conf_get LANG_UI ru); тихий режим ночью: $(notify_conf_get QUIET 0); пауза: $(notify_conf_get PAUSED 0) (1 = включено)"
    systemctl list-timers --no-pager "${NOTIFY_UNIT}.timer" 2>/dev/null | head -n 3
    n=0; [[ -f "$NOTIFY_STATE_DIR/seen" ]] && n=$(wc -l < "$NOTIFY_STATE_DIR/seen")
    echo "Уведомлений уже учтено: ${n}"
    if notify_rel_on; then
        nr=0; [[ -f "$NOTIFY_STATE_DIR/rel_seen" ]] && nr=$(wc -l < "$NOTIFY_STATE_DIR/rel_seen")
        echo "Релизы фильмов (минимум $(notify_rel_min_label)): включены, уже учтено ${nr}; ключ TMDB: $(notify_tmdb_state)"
    else
        echo "Релизы фильмов: выключены (включить: в боте ⚙️ Настройки → 🎬 Релизы фильмов)"
    fi
    local np=0
    [[ -f "$NOTIFY_STATE_DIR/prem_seen" ]] && np=$(wc -l < "$NOTIFY_STATE_DIR/prem_seen")
    echo "Премьеры Lampa (сокет): $( [[ "$(notify_conf_get PREM_ON 1)" == 1 ]] && echo включены || echo выключены ); служба: $(systemctl is-active "${NOTIFY_WS_UNIT}.service" 2>/dev/null); подключение к сокету: $( [[ "$(cat "$NOTIFY_STATE_DIR/ws_state" 2>/dev/null)" == 1 ]] && echo есть || echo нет ); отправлено: ${np}"
    [[ -f "$NOTIFY_STATE_DIR/auth_fail" ]] && echo "⚠️ CUB отказывает во входе (подряд: $(cat "$NOTIFY_STATE_DIR/auth_fail")). Если не пройдёт само, повторите настройку (пункт 1)."
    echo ""
    echo "Последние строки журнала (${NOTIFY_LOG}):"
    tail -n 12 "$NOTIFY_LOG" 2>/dev/null || echo "  (пока пусто)"
}

# Пункт 3: что отвечает CUB (ничего не отправляет и не запоминает)
notify_check() {
    if ! notify_installed; then echo "ℹ️ Сначала настройте уведомления (пункт 1)."; return 0; fi
    echo "Спрашиваю CUB..."
    "$NOTIFY_WORKER" --check
}

# Пункт 5: выключить и удалить
notify_uninstall() {
    if ! notify_installed; then echo "ℹ️ Уведомления не настроены."; return 0; fi
    echo ""
    echo "Будет удалено: таймер и служба ${NOTIFY_UNIT}, скрипт ${NOTIFY_WORKER}, настройки ${NOTIFY_CONF} (бот и вход в CUB), журнал и список отправленного."
    ask_no "Удалить уведомления Lampa в Telegram?" || { echo "Отменено."; return 0; }
    rm_notify
    notify_offer_purge_pkgs
    echo "✅ Уведомления удалены. Сам бот в Telegram остался: при желании удалите его у @BotFather командой /deletebot."
}

# Пункт 4: релизы фильмов: что в списке (диагностика, ничего не отправляет). Включение релизов, ключ TMDB и минимум качества: в боте
notify_rel_check() {
    if ! notify_installed; then echo "ℹ️ Сначала настройте уведомления (пункт 1)."; return 0; fi
    echo "Спрашиваю CUB список релизов..."
    "$NOTIFY_WORKER" --rel-check
}

notify_menu() {
    local c
    # Рабочий скрипт обновляем до версии этого lampa.sh (чтобы новые возможности работали без повторной настройки)
    if [[ -f "$NOTIFY_WORKER" ]]; then
        command -v python3 > /dev/null 2>&1 || ensure_notify_deps > /dev/null 2>&1
        local u before
        before=$(cat "$NOTIFY_WORKER" "$NOTIFY_WS_PY" 2>/dev/null | cksum)
        write_notify_worker
        write_notify_ws
        if [[ ! -f "$NOTIFY_UNIT_DIR/${NOTIFY_BOT_UNIT}.service" || ! -f "$NOTIFY_UNIT_DIR/${NOTIFY_WS_UNIT}.service" ]]; then
            # настройка сделана старой версией: добавляем недостающие службы (бот меню, сокет премьер)
            write_notify_units
            systemctl daemon-reload
        fi
        for u in "$NOTIFY_BOT_UNIT" "$NOTIFY_WS_UNIT"; do
            if systemctl is-active --quiet "${u}.service"; then
                systemctl restart "${u}.service" > /dev/null 2>&1   # чтобы служба взяла свежий код
            else
                systemctl enable --now "${u}.service" > /dev/null 2>&1
            fi
        done
        if [[ "$(cat "$NOTIFY_WORKER" "$NOTIFY_WS_PY" 2>/dev/null | cksum)" != "$before" ]]; then
            echo ""
            echo "✅ Бот обновлён до свежей версии. Настройки сохранены, ничего делать не нужно."
        fi
    fi
    while true; do
        echo ""
        echo " ===== Уведомления Lampa в Telegram ====="
        if notify_installed; then
            echo "  Состояние: настроено (таймер: $(systemctl is-active "${NOTIFY_UNIT}.timer" 2>/dev/null))"
        else
            echo "  Состояние: не настроено"
        fi
        echo " 1. Настроить (бот Telegram и вход в CUB)"
        echo " 2. Статус и журнал"
        echo " 3. Что отвечает CUB (диагностика, ничего не отправляет)"
        if notify_rel_on; then echo " 4. Релизы фильмов (включены, минимум $(notify_rel_min_label)): что в списке (диагностика)"; else echo " 4. Релизы фильмов (выключены): что в списке (диагностика)"; fi
        echo " 5. Выключить и удалить уведомления"
        echo " 0. Назад"
        echo ""
        echo " Проверка, последнее уведомление и релиз, релизы вкл/выкл, ключ TMDB, язык: кнопки бота в Telegram."
        read -rp "Введите номер действия (0-5): " c || return 0
        case $c in
            1) notify_setup ;;
            2) notify_status ;;
            3) notify_check ;;
            4) notify_rel_check ;;
            5) notify_uninstall ;;
            0) return 0 ;;
            *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
        esac
        echo ""
        read -rp "Нажмите Enter для продолжения..." _
    done
}

# ==================== Синхронизация Lampa между устройствами ====================
# Телевизор и телефон (плагин HDrezka для Lampa) хранят здесь места остановки. Пускаются только устройства, подключённые по коду.

sync_installed() { [[ -f "$SYNC_UNIT" && -f "$SYNC_CONF/config" ]]; }
sync_get() { sed -n "s/^$1=//p" "$SYNC_CONF/config" 2>/dev/null | head -n 1; }
# Записать настройки: порт, домен, папка сертификата, on = http:// открыт и при включённом HTTPS
sync_put() { printf 'PORT=%s\nDOMAIN=%s\nCERT_DIR=%s\nHTTP=%s\n' "$1" "$2" "$3" "$4" > "$SYNC_CONF/config.new" && chmod 644 "$SYNC_CONF/config.new" && mv "$SYNC_CONF/config.new" "$SYNC_CONF/config"; }
# Команды к данным идут от пользователя службы: иначе файл базы стал бы недоступен ей самой
sync_py() { runuser -u "$SYNC_SVC" -- python3 -I "$SYNC_DIR/lampa_sync.py" "$@"; }
sync_https() { [[ -n "$(pretty_url sync)" || -n "$(sync_get DOMAIN)" ]]; }

sync_http_url() {
    LAMPA_IP="${LAMPA_IP:-$(curl -4 -s -m 5 https://api.ipify.org)}"
    echo "http://${LAMPA_IP:-IP_СЕРВЕРА}:$(sync_get PORT)"
}
sync_url() {
    if [[ -n "$(pretty_url sync)" ]]; then pretty_url sync
    elif [[ -n "$(sync_get DOMAIN)" ]]; then echo "https://$(sync_get DOMAIN):$(sync_get PORT)"
    else sync_http_url; fi
}

# Порт в файрволе: $1 = open или close, $2 = порт. Кроме UFW правим iptables: в образах Ubuntu от Oracle там свой запрет
sync_firewall() {
    local f="/etc/iptables/rules.v4" rule=(INPUT -p tcp --dport "$2" -j ACCEPT) line="-A INPUT -p tcp -m tcp --dport $2 -j ACCEPT" n tmp
    if command -v ufw > /dev/null; then
        if [[ "$1" == open ]]; then ufw allow "$2/tcp" comment "Lampa Sync" > /dev/null 2>&1; else ufw --force delete allow "$2/tcp" > /dev/null 2>&1; fi
    fi
    command -v iptables > /dev/null || return 0
    if [[ "$1" == open ]]; then
        n=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
        [[ -n "$n" ]] || return 0
        iptables -C "${rule[@]}" 2>/dev/null || iptables -I INPUT "$n" "${rule[@]:1}"
    else
        while iptables -C "${rule[@]}" 2>/dev/null; do iptables -D "${rule[@]}" || break; done
    fi
    [[ -f "$f" ]] || return 0
    tmp=$(mktemp) || return 1
    awk -v l="$line" -v m="$1" '$0==l {next} m=="open" && !d && /^-A INPUT .*-j (REJECT|DROP)/ {print l; d=1} {print}' "$f" > "$tmp" && cat "$tmp" > "$f"
    rm -f "$tmp"
}
sync_port_closed() { grep -qsE "^(ufw|ipt) $(sync_get PORT)(/tcp)?$" /etc/web-names/closed; }

# Скачать программу. SYNC_NEW=1: появилась новая версия. Код 0: файл на месте
sync_download() {
    local tmp; SYNC_NEW=0
    tmp=$(mktemp) || return 1
    if curl -fsSL --max-time 30 -o "$tmp" "$SYNC_URL/lampa_sync.py" \
        && python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), "lampa_sync", "exec")' "$tmp" 2>/dev/null \
        && ! cmp -s "$tmp" "$SYNC_DIR/lampa_sync.py"; then
        install -d -m 755 "$SYNC_DIR" && install -m 644 "$tmp" "$SYNC_DIR/lampa_sync.py" && SYNC_NEW=1
    fi
    rm -f "$tmp"
    [[ -f "$SYNC_DIR/lampa_sync.py" ]]
}

sync_write_unit() {
    cat > "$SYNC_UNIT" <<UNIT_EOF
[Unit]
Description=Lampa sync between devices
After=network-online.target
Wants=network-online.target

[Service]
User=$SYNC_SVC
Group=$SYNC_SVC
StateDirectory=lampa-sync
StateDirectoryMode=0700
Environment=MALLOC_ARENA_MAX=1
ExecStartPre=+/usr/bin/python3 -I $SYNC_DIR/lampa_sync.py --prepare
ExecStart=/usr/bin/python3 -I $SYNC_DIR/lampa_sync.py
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
UNIT_EOF
    systemctl daemon-reload
    systemctl enable "$SYNC_SVC" > /dev/null 2>&1
}

sync_restart() {
    local i
    systemctl reset-failed "$SYNC_SVC" 2>/dev/null
    systemctl restart "$SYNC_SVC"
    for i in 1 2 3 4 5 6 7 8; do
        sleep 1
        ss -tlnH "sport = :$(sync_get PORT)" 2>/dev/null | grep -q . && systemctl is-active --quiet "$SYNC_SVC" && return 0
    done
    echo "❌ Синхронизация не запустилась. Последние строки журнала:"
    journalctl -u "$SYNC_SVC" -n 10 --no-pager
    return 1
}

sync_install() {
    local port pkg need=()
    for pkg in python3 curl openssl; do command -v "$pkg" > /dev/null || need+=("$pkg"); done
    if (( ${#need[@]} )); then
        echo "Ставлю: ${need[*]}..."
        apt-get update -qq < /dev/null > /dev/null 2>&1; apt-get install -y "${need[@]}" < /dev/null > /dev/null 2>&1 || { echo "❌ Не удалось установить: ${need[*]}."; return 1; }
    fi
    sync_download || { echo "❌ Не удалось скачать программу. Проверьте интернет и попробуйте снова."; return 1; }
    port=$SYNC_PORT
    while ! is_port_available "$port"; do port=$((port + 1)); done
    id "$SYNC_SVC" > /dev/null 2>&1 || useradd -r -M -d /nonexistent -s /usr/sbin/nologin "$SYNC_SVC" || return 1
    install -d -m 750 -g "$SYNC_SVC" "$SYNC_CONF"
    sync_put "$port" "" "" ""
    sync_write_unit
    sync_firewall open "$port"
    sync_restart || return 1
    echo "✅ Синхронизация установлена. Адрес: $(sync_url)"
    echo ""
    echo "Этот адрес уже работает, но без шифрования. С доменом адрес может быть https://"
    if ask_no "Включить HTTPS сейчас?"; then sync_ssl "Здесь появятся адрес и код для телевизора."; else echo "Оставлен http://. Включить HTTPS позже: пункт 4 этого меню."; fi
    sync_code
}

# Код для первого устройства; остальные можно добавлять и отсюда, и в Lampa («Додати пристрій»)
sync_code() {
    local code; code=$(sync_py --code)
    [[ "$code" =~ ^[0-9]{6}$ ]] || { echo "❌ Не удалось получить код. Посмотрите журнал: пункт 6."; return 1; }
    echo ""
    echo -e "${GREEN}==================================================${NC}"
    echo -e "${GREEN}  Адрес: $(sync_url)${NC}"
    echo -e "${GREEN}  Код:   ${code:0:3} ${code:3}${NC}"
    echo -e "${GREEN}==================================================${NC}"
    echo "На телевизоре или телефоне: Lampa → Настройки → HDrezka → «Синхронизация» → «Подключить»."
    echo "Введите адрес и код. Код действует 5 минут и только для одного устройства."
}

sync_devices() {
    local list id name seen via n
    list=$(sync_py --devices)
    [[ -n "$list" ]] || { echo "Подключённых устройств пока нет. Добавить: пункт 1."; return 0; }
    echo "Подключённые устройства:"
    while IFS='|' read -r id name seen via; do echo "  ${id}. ${name}: ${seen}, ${via}"; done <<< "$list"
    read -rp "Номер устройства, чтобы отключить его [Enter = ничего не менять]: " n
    [[ -n "$n" ]] || return 0
    if [[ "$n" =~ ^[0-9]+$ ]] && sync_py --unlink "$n"; then echo "✅ Устройство отключено. Места остановки на нём и на сервере остались."; else echo "❌ Такого номера в списке нет."; fi
}

sync_ssl() {
    local tmp mode=()
    if [[ -n "$(ls -A /root/my_cert 2>/dev/null)" ]]; then
        echo "Сертификат на сервере уже есть, включаю HTTPS (ssl.sh, пункт 2)."
        mode=(--sync)
    else
        echo "Сертификата на сервере ещё нет. Сейчас откроется ssl.sh:"
        echo "  1. Выберите пункт 1 и выпустите сертификат."
        echo "  2. Когда появится список адресов, выберите пункт 0 (Выйти): вернётесь сюда.${1:+ $1}"
        read -rp "Нажмите Enter, чтобы открыть ssl.sh..." _
    fi
    tmp=$(mktemp) || return 1
    if curl -fsSL --max-time 30 -o "$tmp" "$SYNC_URL/ssl.sh" && head -n 1 "$tmp" | grep -q '^#!.*bash'; then bash "$tmp" "${mode[@]}"; else echo "❌ Не удалось скачать ssl.sh. Проверьте интернет и попробуйте снова."; fi
    rm -f "$tmp"
    sync_tidy
    echo "Адрес синхронизации: $(sync_url)"
}

# С красивым адресом порт снаружи не нужен. Закрываем, когда все устройства сами перешли на новый адрес
sync_tidy() {
    local port; port=$(sync_get PORT)
    [[ -n "$(pretty_url sync)" && "$(sync_get HTTP)" != on ]] && ! sync_port_closed || return 0
    python3 -I "$SYNC_DIR/lampa_sync.py" --prepare
    [[ -z "$(sync_py --pending)" ]] || return 0
    sync_firewall close "$port"
    printf 'ufw %s/tcp\nipt %s\n' "$port" "$port" >> /etc/web-names/closed
    echo "✅ Все устройства перешли на $(pretty_url sync), порт ${port} закрыт."
}

sync_toggle_http() {
    local port list; port=$(sync_get PORT)
    if ! sync_https; then echo "HTTPS выключен, поэтому синхронизация и так работает по http://. Включить HTTPS: пункт 4."; return 0; fi
    if [[ "$(sync_get HTTP)" == on ]]; then
        sync_put "$port" "$(sync_get DOMAIN)" "$(sync_get CERT_DIR)" ""
        sync_restart && echo "✅ Вход по http:// закрыт. Устройства сами перейдут на $(sync_url), как только Lampa на них будет открыта."
        sync_tidy
        return
    fi
    list=$(sync_py --pending)
    if [[ -n "$list" && -n "$(pretty_url sync)" ]] && ! sync_port_closed; then
        echo "Данные по http:// уже не принимаются. Порт ${port} ждёт устройства, которые ещё не узнали новый адрес:"
        sed 's/^/  • /' <<< "$list"
        echo "Откройте на них Lampa, и порт закроется сам при следующем входе в это меню."
        if ask_no "Закрыть порт сейчас? На этих устройствах адрес придётся поменять вручную"; then
            sync_firewall close "$port"; printf 'ufw %s/tcp\nipt %s\n' "$port" "$port" >> /etc/web-names/closed
            echo "✅ Порт ${port} закрыт."
            return
        fi
    fi
    ask_no "Открыть вход по http://? Нужен, только если сломался HTTPS: данные идут без шифрования" || return 0
    sync_put "$port" "$(sync_get DOMAIN)" "$(sync_get CERT_DIR)" on
    sync_firewall open "$port"
    [[ -f /etc/web-names/closed ]] && sed -i -E "/^(ufw|ipt) ${port}(\/tcp)?$/d" /etc/web-names/closed
    sync_restart && echo "✅ Вход по http:// открыт: $(sync_http_url). Когда почините HTTPS, закройте его этим же пунктом."
}

sync_remove() {
    local port; port=$(sync_get PORT)
    systemctl disable --now "$SYNC_SVC" > /dev/null 2>&1
    [[ -n "$port" ]] && sync_firewall close "$port"
    [[ -n "$port" && -f /etc/web-names/closed ]] && sed -i -E "/^(ufw|ipt) ${port}(\/tcp)?$/d" /etc/web-names/closed
    rm -f "$SYNC_UNIT"; systemctl daemon-reload
    rm -rf "${SYNC_DIR:?}" "${SYNC_CONF:?}" "${SYNC_STATE:?}"
    id "$SYNC_SVC" > /dev/null 2>&1 && userdel "$SYNC_SVC" 2>/dev/null
    echo "✅ Синхронизация удалена. Места остановки на самих устройствах остались."
    [[ -n "$(pretty_url sync)" ]] && echo "ℹ️ Адрес $(pretty_url sync) исчезнет после пункта 2 в ssl.sh."
}

sync_menu() {
    local c st http count
    if sync_installed; then
        sync_download
        if (( SYNC_NEW )); then sync_write_unit; sync_restart && echo "✅ Программа синхронизации обновлена."; fi
        sync_tidy
    fi
    while true; do
        echo ""
        echo -e "${YELLOW}======= Синхронизация Lampa между устройствами =======${NC}"
        if ! sync_installed; then
            echo "Остановились на телевизоре, продолжили с того же места на телефоне. Данные хранятся на этом сервере."
            echo "Нужен плагин HDrezka для Lampa на каждом устройстве."
            echo "1. Установить"
            echo "0. Назад"
            read -rp "Введите номер действия (0-1): " c || return 0
            case $c in 1) sync_install ;; 0) return 0 ;; *) echo "❌ Некорректный ввод. Попробуйте снова." ;; esac
            continue
        fi
        if systemctl is-active --quiet "$SYNC_SVC"; then st="${GREEN}работает${NC}"; else st="${RED}остановлена${NC} (запустить: пункт 6)"; fi
        if ! sync_https; then http="открыт"; elif [[ "$(sync_get HTTP)" == on ]]; then http="открыт (закрыть)"; else http="закрыт (открыть, если HTTPS сломался)"; fi
        IFS='|' read -r c count <<< "$(sync_py --count)"
        echo -e "Состояние:   ${st}"
        echo "Адрес:       $(sync_url)"
        echo "Устройств:   ${c:-0}, записей: ${count:-0}"
        echo ""
        echo "1. Показать код для нового устройства"
        echo "2. Устройства (список, отключить)"
        echo "3. Вход по http://: ${http}"
        echo "4. HTTPS и красивый адрес (через ssl.sh)"
        echo "5. Удалить синхронизацию"
        echo "6. Перезапустить и показать журнал"
        echo "0. Назад"
        read -rp "Введите номер действия (0-6): " c || return 0
        case $c in
            1) sync_code ;;
            2) sync_devices ;;
            3) sync_toggle_http ;;
            4) sync_ssl ;;
            5) ask_no "Удалить синхронизацию и записи на сервере?" && sync_remove ;;
            6) sync_restart && echo "✅ Работает."; journalctl -u "$SYNC_SVC" -n 30 --no-pager ;;
            0) return 0 ;;
            *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
        esac
        echo ""
        read -rp "Нажмите Enter для продолжения..." _
    done
}

# Функция запуска скрипта Torrserver
run_torrserver_script() {
    # -O: новый файл записывается поверх старого (без -O wget сохранил бы его как torrserver.sh.1, а запустился бы старый)
    if wget -O torrserver.sh "$TORRSERVER_SCRIPT_URL"; then
        chmod +x torrserver.sh
        bash torrserver.sh
    else
        echo "❌ Ошибка при скачивании скрипта Torrserver."
    fi
}

# --- Основная часть скрипта (Меню) ---
while true; do
    print_home
    echo "1. Установить / Переустановить Lampa"
    echo "2. Удалить Lampa (всё или по компонентам)"
    echo "3. Показать адрес сервера Lampa"
    echo "4. Torrserver (Установка/Управление)"
    echo "5. Уведомления Lampa в Telegram (серии из колокольчика)"
    case "$([[ -f "$NGINX_CONF_FILE" ]] && lampa_http_state)" in
        closed) echo "6. Вход по http://: закрыт (открыть)" ;;
        "")     echo "6. Вход по http:// (открыть или закрыть)" ;;
        *)      echo "6. Вход по http://: открыт (закрыть)" ;;
    esac
    echo "7. Синхронизация между устройствами: $(sync_installed && echo "включена" || echo "не установлена")"
    echo "0. Выход"
    read -rp "Выберите действие [0-7]: " choice || exit 0
    case $choice in
        1) install_lampa_simple ;; # Используем простую установку
        2) uninstall_lampa ;;
        3) show_address ;;
        4) run_torrserver_script
           continue ;;
        5) notify_menu
           continue ;;
        6) toggle_http ;;
        7) sync_menu
           continue ;;
        0) echo "Выход."
           echo ""
           exit 0 ;;
        *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
    esac
    echo ""
    read -p "Нажмите Enter для продолжения..." enter_key
done
