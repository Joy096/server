#!/bin/bash

# Получаем реальный путь к скрипту
SCRIPT_PATH=$(realpath "$0")

# Удаляем скрипт после завершения
trap 'rm -f "$SCRIPT_PATH"' EXIT

# ВСЕ ВОПРОСЫ ЗАДАЮТСЯ ЗДЕСЬ, В НАЧАЛЕ. Дальше скрипт идёт без остановок и сам подставляет ответы.
echo ""
echo "Сейчас будет несколько вопросов. Потом скрипт всё сделает сам и перезагрузит сервер."

ask_yes() {  # ask_yes "Вопрос": 0 = да, 1 = нет; без терминала = нет
    local a
    while true; do
        read -rp "$1 [Y/n, Enter = Y (да)]: " a || { echo ""; return 1; }
        case "$a" in
            ""|y|Y|д|Д) return 0 ;;
            n|N|н|Н)    return 1 ;;
            *) echo "Введите y (да) или n (нет). Enter = y." ;;
        esac
    done
}

# 1. Часовой пояс (применяется ниже, в блоке «Настройка часового пояса»)
echo ""
echo "=== Часовой пояс сервера ==="
echo "По нему работают задания cron (например, ночное автообновление в 4:00) и время в журналах."
echo "1. Украина (Europe/Kyiv)"
echo "2. Германия (Europe/Berlin)"
while true; do
    read -rp "Выберите [1-2, Enter = 1 (Украина)]: " TZ_ANSWER || { TZ_ANSWER=""; echo ""; }
    case "$TZ_ANSWER" in
        ""|1) TIMEZONE="Europe/Kyiv"; break ;;
        2)    TIMEZONE="Europe/Berlin"; break ;;
        *) echo "Введите 1 или 2. Enter = 1." ;;
    esac
done

# 2. Защита от отключения за простой (ставится ниже скриптом keepalive.sh, ответ передаётся ему)
KA_INSTALL=0
echo ""
echo "=== Защита от отключения за простой (keepalive) ==="
echo "Oracle может отключить бесплатный сервер Always Free, если 7 дней подряд он почти ничего не делает."
echo "Скрипт keepalive.sh это предотвращает (на Ampere занимает часть памяти, на Micro делает короткие всплески ЦП)."
echo "Нужна только для бесплатных серверов Oracle Cloud; если сервер другой, ответьте n."
if ask_yes "Установить защиту от отключения?"; then
    KA_INSTALL=1
    # Вопрос, границы и значения по умолчанию те же, что в keepalive.sh (do_install)
    case "$(uname -m)" in
        aarch64|arm64) KA_Q="Целевая занятость памяти, %"; KA_DEF=30; KA_MIN=25; KA_MAX=60 ;;
        *)             KA_Q="Сколько % времени держать ЦП выше 20%?"; KA_DEF=10; KA_MIN=7; KA_MAX=30 ;;
    esac
    while true; do
        read -rp "${KA_Q} [от ${KA_MIN} до ${KA_MAX}, Enter = ${KA_DEF}]: " KA_PCT || { KA_PCT=""; echo ""; }
        KA_PCT="${KA_PCT:-$KA_DEF}"
        [[ "$KA_PCT" =~ ^[0-9]{1,2}$ ]] && (( 10#$KA_PCT >= KA_MIN && 10#$KA_PCT <= KA_MAX )) && { KA_PCT=$((10#$KA_PCT)); break; }
        echo "Нужно число от ${KA_MIN} до ${KA_MAX}."
    done
fi

# 3. Веб-сервер с состоянием сервера (ставится ниже скриптом monitoring.sh).
# Пароль хранится только в памяти скрипта: в файлы, журнал и список процессов он не попадает.
WEB_INSTALL=0; WEB_LOGIN=""; WEB_PASS=""; WEB_ADDR=""
echo ""
echo "=== Установка веб-сервера: состояние сервера в браузере ==="
echo "Страница показывает процессор, память, диск, сеть и программы. Управлять сервером через неё нельзя."
WEB_IP=$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || wget -4 -q -T 5 -t 1 -O - https://api.ipify.org 2>/dev/null)
[[ "$WEB_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || WEB_IP=$(hostname -I | cut -d' ' -f1)
WEB_IP="${WEB_IP:-IP_ВАШЕГО_СЕРВЕРА}"
if [ -f /etc/systemd/system/server-monitoring.service ]; then
    WEB_INSTALL=1
    echo "Веб-сервер уже установлен: обновлю его, логин, пароль и адрес останутся прежними."
elif ask_yes "Установить веб-сервер?"; then
    echo "Придумайте логин и пароль для входа на страницу. Пока адрес http://, не берите пароль от других сайтов."
    while true; do
        read -rp "Логин [Enter = admin]: " WEB_LOGIN || break
        WEB_LOGIN="${WEB_LOGIN:-admin}"
        if ! (LC_ALL=C.UTF-8; [[ "$WEB_LOGIN" =~ ^[[:alnum:]_.-]{1,32}$ ]]); then echo "В логине можно буквы, цифры, точку, _ и -, до 32 знаков, без пробелов."; continue; fi
        IFS= read -rsp "Пароль, не короче 8 знаков (при вводе не виден): " WEB_PASS || break; echo ""
        if [ "$(LC_ALL=C.UTF-8; echo "${#WEB_PASS}")" -lt 8 ]; then echo "Пароль короче 8 знаков, попробуйте ещё раз."; continue; fi
        IFS= read -rsp "Пароль ещё раз: " WEB_PASS2 || break; echo ""
        if [ "$WEB_PASS" = "$WEB_PASS2" ]; then WEB_INSTALL=1; break; fi
        echo "Пароли не совпали, попробуйте ещё раз."
    done
    unset WEB_PASS2
    if [ "$WEB_INSTALL" = "1" ]; then
        # Порт выбирается так же, как в monitoring.sh: 8095, а если занят, следующий свободный
        WEB_PORT=8095
        while ss -tlnH "sport = :$WEB_PORT" 2>/dev/null | grep -q .; do WEB_PORT=$((WEB_PORT + 1)); done
        WEB_ADDR="http://${WEB_IP}:${WEB_PORT}"
    else
        echo ""; echo "Логин и пароль не заданы, веб-сервер не ставлю."
    fi
fi

RESULT_FILE="/var/log/server_setup.log"
echo ""
echo "=================================================="
echo "Вопросов больше не будет. Ваши ответы:"
echo "  Часовой пояс: ${TIMEZONE}"
[ "$KA_INSTALL" = "1" ] && echo "  Keepalive:    установить, ${KA_PCT}%" || echo "  Keepalive:    не ставить"
if [ -n "$WEB_ADDR" ]; then
    echo "  Веб-сервер:   установить, логин ${WEB_LOGIN}"
    echo ""
    echo "Запишите адрес страницы (заработает в конце настройки): ${WEB_ADDR}"
    echo "Пока идёт настройка, откройте порт ${WEB_PORT} в консоли Oracle:"
    echo "  Networking → Virtual cloud networks → ваша сеть → Security → Security List → Add Ingress Rules:"
    echo "  Source CIDR 0.0.0.0/0, IP Protocol TCP, Destination Port Range ${WEB_PORT}"
elif [ "$WEB_INSTALL" = "1" ]; then
    echo "  Веб-сервер:   обновить"
else
    echo "  Веб-сервер:   не ставить"
fi
echo ""
echo "Не закрывайте это окно: в конце сервер перезагрузится сам и связь оборвётся."
echo "Итог после перезагрузки: cat ${RESULT_FILE}"
echo "=================================================="
echo ""

# Настройка SSH-ключей: копируем ключи того, кто запустил скрипт (в том числе через sudo), в root.
# Если скрипт запущен от root или файла с ключами нет, этот шаг пропускается.
KEY_USER="${SUDO_USER:-$(id -un)}"
KEY_HOME=$(getent passwd "$KEY_USER" | cut -d: -f6)
if [ "$KEY_USER" != "root" ] && [ -n "$KEY_HOME" ] && [ -f "$KEY_HOME/.ssh/authorized_keys" ]; then
    sudo install -d -m 700 /root/.ssh
    sudo cp "$KEY_HOME/.ssh/authorized_keys" /root/.ssh/
    sudo chown -R root: /root/.ssh/
else
    echo "Копирование ключей SSH пропущено: скрипт запущен от root или нет ${KEY_HOME:-домашней папки}/.ssh/authorized_keys"
fi

# Обновление системы без подтверждений
# sudo сбрасывает переменные окружения, поэтому передаём их через env прямо в команду
# (NEEDRESTART_MODE=a: needrestart сам перезапускает службы, без синего окна с вопросом)
export DEBIAN_FRONTEND=noninteractive
APT_ENV=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a)
sudo "${APT_ENV[@]}" apt update
sudo "${APT_ENV[@]}" apt upgrade -y
sudo "${APT_ENV[@]}" apt autoremove -y

# Установка некоторых необходимых пакетов
sudo "${APT_ENV[@]}" apt install git -y

# Остановка и отключение netfilter-persistent
sudo systemctl stop netfilter-persistent
sudo systemctl disable netfilter-persistent

# Настройка брандмауэра 
sudo "${APT_ENV[@]}" apt install ufw -y
sudo ufw default deny incoming
sudo ufw default allow outgoing
# Разрешить SSH: определяем порты, чтобы не потерять доступ, если SSH сидит не на 22.
# Собираем порты из трёх источников: текущее подключение, настройки sshd и то, что сервер реально слушает.
SSH_PORTS=$(
    {
        echo "$SSH_CONNECTION" | awk '{print $4}'
        sudo sshd -T 2>/dev/null | awk '$1=="port" {print $2}'
        sudo ss -H -tlnp 2>/dev/null | awk '/"sshd"/ {n=split($4, a, ":"); print a[n]}'
    } | grep -E '^[0-9]+$' | sort -un
)
[ -n "$SSH_PORTS" ] || SSH_PORTS=22
for SSH_PORT in $SSH_PORTS; do
    sudo ufw allow "${SSH_PORT}/tcp"
done
sudo ufw allow 80/tcp  # Разрешить HTTP
sudo ufw allow 443/tcp # Разрешить HTTPS
sudo ufw --force enable

# Настройка сети
# Отдельный файл (перезаписывается при повторном запуске, без дублей в /etc/sysctl.conf)
echo -e "net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr" | sudo tee /etc/sysctl.d/99-bbr.conf
sudo sysctl -p /etc/sysctl.d/99-bbr.conf

# Настройка локали
sudo locale-gen ru_UA.UTF-8
sudo update-locale LANG=ru_UA.UTF-8
echo "locales locales/default_environment_locale select ru_UA.UTF-8" | sudo debconf-set-selections # Устанавливаем выбор по умолчанию для локали
sudo dpkg-reconfigure -f noninteractive locales # Переконфигурируем локали

# Настройка часового пояса (выбран в начале; позже сменить вручную: sudo timedatectl set-timezone Europe/Berlin)
sudo timedatectl set-timezone "$TIMEZONE"

# Скрипт ночного обновления системы лежит прямо на сервере (из интернета он не скачивается)
UPDATER="/usr/local/sbin/server-updater.sh"
sudo tee "$UPDATER" > /dev/null <<'UPDATER_EOF'
#!/bin/bash

apt update
apt --yes full-upgrade
yes Y | apt autoremove
sleep 120  # Задержка в 120 секунд (2 минуты)
# Removes old revisions of snaps
# CLOSE ALL SNAPS BEFORE RUNNING THIS
set -eu
snap list --all | awk '/disabled/{print $1, $3}' |
    while read snapname revision; do
        snap remove "$snapname" --revision="$revision"
    done
/sbin/reboot
UPDATER_EOF
sudo chmod 755 "$UPDATER"

# Добавление задания в cron для пользователя root: ежедневно в 4:00 запускается скрипт выше.
# Старое задание (оно скачивало updater.sh с GitHub) убирается, чтобы обновление не запускалось дважды.
CRON_USER="root"
CRON_JOB="0 4 * * * $UPDATER > '/root/updater.log' 2>&1"
OLD_CRON_PATTERN="raw.githubusercontent.com/Joy096/server/refs/heads/main/updater.sh"
CRON_HEADER="# Edit this file to introduce tasks to be run by cron.
# 
# Each task to run has to be defined through a single line
# indicating with different fields when the task will be run
# and what command to run for the task
# 
# To define the time you can provide concrete values for
# minute (m), hour (h), day of month (dom), month (mon),
# and day of week (dow) or use '*' in these fields (for 'any').
# 
# Notice that tasks will be started based on the cron's system
# daemon's notion of time and timezones.
# 
# Output of the crontab jobs (including errors) is sent through
# email to the user the crontab file belongs to (unless redirected).
# 
# For example, you can run a backup of all your user accounts
# at 5 a.m every week with:
# 0 5 * * 1 tar -zcf /var/backups/home.tgz /home/
# 
# For more information see the manual pages of crontab(5) and cron(8)
# 
# m h  dom mon dow   command"

CRON_TEMP=$(mktemp)
CURRENT_CRONTAB=$(sudo crontab -u "$CRON_USER" -l 2>/dev/null)
CLEAN_CRONTAB=$(grep -vF "$OLD_CRON_PATTERN" <<< "$CURRENT_CRONTAB")

if ! grep -qF "$CRON_JOB" <<< "$CLEAN_CRONTAB" || [ "$CLEAN_CRONTAB" != "$CURRENT_CRONTAB" ]; then
  if [ -n "$CLEAN_CRONTAB" ]; then
      printf "%s\n" "$CLEAN_CRONTAB" > "$CRON_TEMP"
  else
      printf "%s\n" "$CRON_HEADER" > "$CRON_TEMP"
  fi
  grep -qF "$CRON_JOB" "$CRON_TEMP" || printf "%s\n" "$CRON_JOB" >> "$CRON_TEMP"

  sudo crontab -u "$CRON_USER" "$CRON_TEMP"
fi

rm "$CRON_TEMP"

# Установка aptitude
if apt-cache show aptitude > /dev/null 2>&1; then
    :
else
    yes | sudo add-apt-repository universe
    sudo "${APT_ENV[@]}" apt update
fi
    sudo "${APT_ENV[@]}" apt install aptitude -y

# Обновление пакетов с помощью aptitude
sudo "${APT_ENV[@]}" aptitude upgrade -y

# Скачивает скрипт из репозитория и запускает его с --install; ответы из начала получает на вход.
# Если не получилось, настройка не прерывается: программу можно поставить позже из меню main.sh.
install_from_repo() {  # install_from_repo файл.sh < ответы
    local tmp rc=1 url="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/$1"
    tmp=$(mktemp "/tmp/${1%.sh}.XXXXXX.sh")
    if { curl -fsSL --max-time 30 "$url" -o "$tmp" 2>/dev/null </dev/null || wget -q -T 30 -O "$tmp" "$url" 2>/dev/null </dev/null; } \
        && [ -s "$tmp" ] && head -n 1 "$tmp" | grep -q '^#!.*bash'; then
        sudo bash "$tmp" --install; rc=$?
    else
        echo "Не удалось скачать $1 (нет интернета или файла нет в репозитории)."
    fi
    rm -f "$tmp"
    return $rc
}

# Защита Always Free сервера Oracle от отключения за простой (ответ получен в начале)
KA_RESULT="не ставилась"
if [ "$KA_INSTALL" = "1" ]; then
    if printf '%s\n' "$KA_PCT" | install_from_repo keepalive.sh && systemctl is-active --quiet keepalive; then
        KA_RESULT="установлена"
    else
        KA_RESULT="НЕ УСТАНОВЛЕНА, повторите: main.sh, пункт 5 (Keepalive)"
    fi
fi

# Веб-сервер: состояние сервера в браузере (логин и пароль получены в начале)
WEB_RESULT="не ставился"
if [ "$WEB_INSTALL" = "1" ]; then
    if printf '%s\n%s\n%s\n' "$WEB_LOGIN" "$WEB_PASS" "$WEB_PASS" | install_from_repo monitoring.sh; then
        # Настоящий адрес берём из настроек: порт мог измениться, а при обновлении там может быть домен
        WEB_PORT=$(sudo grep '^PORT=' /etc/monitoring/config | cut -d= -f2)
        WEB_DOMAIN=$(sudo grep '^DOMAIN=' /etc/monitoring/config | cut -d= -f2)
        if [ -n "$WEB_DOMAIN" ]; then WEB_ADDR="https://${WEB_DOMAIN}:${WEB_PORT}"
        else WEB_ADDR="http://${WEB_IP}:${WEB_PORT}"; fi
        WEB_RESULT="работает, ${WEB_ADDR}"
    else
        WEB_RESULT="НЕ УСТАНОВЛЕН, повторите: main.sh, пункт 3 (Установка веб-сервера)"
    fi
fi
unset WEB_PASS

# Итог: на экран и в файл, чтобы посмотреть его после перезагрузки (пароля там нет)
{
    echo "Настройка сервера закончена: $(TZ="$TIMEZONE" date '+%d.%m.%Y %H:%M')"
    echo "Часовой пояс: ${TIMEZONE}"
    echo "Защита от отключения (keepalive): ${KA_RESULT}"
    echo "Веб-сервер: ${WEB_RESULT}"
} | sudo tee "$RESULT_FILE"

# Перезагрузка
sudo reboot
