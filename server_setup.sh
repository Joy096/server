#!/bin/bash

# Получаем реальный путь к скрипту
SCRIPT_PATH=$(realpath "$0")

# Удаляем скрипт после завершения
trap 'rm -f "$SCRIPT_PATH"' EXIT

# Выбор часового пояса (спрашиваем сразу, чтобы дальше скрипт шёл без остановок; применяется ниже, в блоке «Настройка часового пояса»)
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
echo "Выбран часовой пояс: ${TIMEZONE}"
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

# Защита Always Free сервера Oracle от отключения за простой (скрипт keepalive.sh).
# Нужна только на бесплатных серверах Oracle Cloud; на других серверах ответьте n.
# Если скачать keepalive.sh не получилось, настройка не прерывается: его можно поставить позже (меню main.sh, пункт 5).
KEEPALIVE_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/keepalive.sh"
echo ""
echo "=== Защита от отключения за простой (keepalive) ==="
echo "Oracle может отключить бесплатный сервер Always Free, если 7 дней подряд он почти ничего не делает."
echo "Скрипт keepalive.sh это предотвращает (на Ampere занимает часть памяти, на Micro делает короткие всплески ЦП)."
echo "Нужна только для бесплатных серверов Oracle Cloud; если сервер другой, ответьте n."
while true; do
    read -rp "Установить защиту от отключения? [Y/n, Enter = Y (да)]: " KA_ANSWER || { KA_ANSWER="n"; echo ""; }
    case "$KA_ANSWER" in
        ""|y|Y|д|Д) KA_INSTALL=1; break ;;
        n|N|н|Н)    KA_INSTALL=0; break ;;
        *) echo "Введите y (да) или n (нет). Enter = y." ;;
    esac
done
if [ "$KA_INSTALL" = "1" ]; then
    KA_TMP=$(mktemp /tmp/keepalive.XXXXXX.sh)
    if { curl -fsSL --max-time 30 "$KEEPALIVE_URL" -o "$KA_TMP" 2>/dev/null || wget -q -T 30 -O "$KA_TMP" "$KEEPALIVE_URL" 2>/dev/null; } \
        && [ -s "$KA_TMP" ] && head -n 1 "$KA_TMP" | grep -q '^#!.*bash'; then
        sudo bash "$KA_TMP" --install || echo "Установка защиты не завершилась. Её можно повторить позже: main.sh, пункт 5 (Keepalive)."
    else
        echo "Не удалось скачать keepalive.sh (нет интернета или файла нет в репозитории). Установить защиту можно позже: main.sh, пункт 5 (Keepalive)."
    fi
    rm -f "$KA_TMP"
fi

# Состояние сервера в браузере (скрипт monitoring.sh). Логин и пароль задаются здесь же, адрес выводится в конце.
# Если скачать не получилось, настройка не прерывается: мониторинг можно поставить позже (меню main.sh, пункт 3).
MONITORING_URL="https://raw.githubusercontent.com/Joy096/server/refs/heads/main/monitoring.sh"
echo ""
echo "=== Мониторинг: состояние сервера в браузере ==="
echo "Страница показывает процессор, память, диск, сеть и программы. Управлять сервером через неё нельзя."
while true; do
    read -rp "Установить мониторинг? [Y/n, Enter = Y (да)]: " MON_ANSWER || { MON_ANSWER="n"; echo ""; }
    case "$MON_ANSWER" in
        ""|y|Y|д|Д) MON_INSTALL=1; break ;;
        n|N|н|Н)    MON_INSTALL=0; break ;;
        *) echo "Введите y (да) или n (нет). Enter = y." ;;
    esac
done
if [ "$MON_INSTALL" = "1" ]; then
    MON_TMP=$(mktemp /tmp/monitoring.XXXXXX.sh)
    if { curl -fsSL --max-time 30 "$MONITORING_URL" -o "$MON_TMP" 2>/dev/null || wget -q -T 30 -O "$MON_TMP" "$MONITORING_URL" 2>/dev/null; } \
        && [ -s "$MON_TMP" ] && head -n 1 "$MON_TMP" | grep -q '^#!.*bash'; then
        sudo bash "$MON_TMP" --install && MON_DONE=1 || echo "Установка мониторинга не завершилась. Её можно повторить позже: main.sh, пункт 3 (Мониторинг)."
    else
        echo "Не удалось скачать monitoring.sh (нет интернета или файла нет в репозитории). Установить мониторинг можно позже: main.sh, пункт 3 (Мониторинг)."
    fi
    rm -f "$MON_TMP"
    echo ""
    # Пауза, чтобы успеть записать адрес страницы
    [ "$MON_DONE" = "1" ] && echo "Запишите адрес страницы (он выше). После перезагрузки она запустится сама."
    read -rp "Нажмите Enter, чтобы закончить настройку и перезагрузить сервер: " _ || echo ""
fi

# Перезагрузка
sudo reboot
