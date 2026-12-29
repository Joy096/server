#!/bin/bash

# Получаем реальный путь к скрипту
SCRIPT_PATH=$(realpath "$0")

# Удаляем скрипт после завершения
trap 'rm -f "$SCRIPT_PATH"' EXIT

if [[ $EUID -ne 0 ]]; then
    echo "❌ Этот скрипт должен выполняться от root!"
    exit 1
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
XUI="/usr/local/x-ui/x-ui"
XUI_HTTP_MARK="/etc/x-ui/http_open"      # вход по http:// открыт пунктом 5: здесь пути к сертификату, чтобы вернуть его

# Адрес без порта, если его включил ssl.sh (служба web-names), иначе пусто
pretty_url() { grep -qxs "$1" /etc/web-names/names && echo "https://$1.$(sed -n 's/^DOMAIN=//p' /etc/web-names/config)"; }

# Внешний IP, спрашиваем один раз за запуск
SERVER_IP=""
get_server_ip() {
    [[ -n "$SERVER_IP" ]] || SERVER_IP=$(curl -4 -s -m 5 https://api.ipify.org || curl -4 -s -m 5 https://ifconfig.me)
    SERVER_IP="${SERVER_IP:-IP_СЕРВЕРА}"
}

# Адрес панели: без порта, по домену сертификата или по IP
panel_url() {
    local info path port url cert
    info=$(/usr/local/x-ui/x-ui setting -show true)
    path=$(echo "$info" | grep -Eo 'webBasePath: .+' | awk '{print $2}')
    port=$(echo "$info" | grep -Eo 'port: .+' | awk '{print $2}')
    path="/${path#/}"
    url=$(pretty_url xui)
    if [[ -z "$url" ]]; then
        # Сертификат ставит ssl.sh, домен виден по папке: /root/my_cert/домен/fullchain.pem
        cert=$(/usr/local/x-ui/x-ui setting -getCert true 2>/dev/null | grep -oiP '^\s*cert\s*:\s*\K\S+' | head -n 1)
        if [[ "$cert" == /root/my_cert/*/* ]]; then url="https://$(basename "$(dirname "$cert")"):${port}"
        else get_server_ip; url="http://${SERVER_IP}:${port}"; [[ -n "$cert" ]] && url="https://${SERVER_IP}:${port}"; fi
    fi
    echo "${url}${path}"
}

# Когда включены адреса без портов, ssl.sh закрывает порт программы. На время входа по http:// он нужен: $1 = open или close, $2 = порт
wn_port() {
    local r wn=/etc/web-names/closed
    for r in "$2/tcp" "$2"; do
        grep -qxFs "ufw $r" "$wn" || continue
        if [[ "$1" == open ]]; then ufw allow "$r" >/dev/null 2>&1; else ufw --force delete allow "$r" >/dev/null 2>&1; fi
    done
    grep -qxFs "ipt $2" "$wn" && /usr/local/lib/web-names/web-names.sh ipt "$1" "$2"
    return 0
}
# nginx узнаёт, что программа перешла с https на http или обратно
wn_renew() { [[ -x /usr/local/lib/web-names/web-names.sh && -s /etc/web-names/names ]] && /usr/local/lib/web-names/web-names.sh renew >/dev/null 2>&1; return 0; }

xui_port() { "$XUI" setting -show true 2>/dev/null | grep -oiP '^\s*port\s*:\s*\K\d+' | head -n 1; }
xui_cert() { [[ -f "$XUI" ]] && "$XUI" setting -getCert true 2>/dev/null | grep -oiP "^\s*$1\s*:\s*\K\S+" | head -n 1; }      # cert или key
# Сертификат снят на время входа по http://
xui_http_open() {
    local c k
    [[ -z "$(xui_cert cert)" ]] && read -r c k < <(cat "$XUI_HTTP_MARK" 2>/dev/null) && [[ -s "$c" && -s "$k" ]]
}

# Поставить сертификат ($1 и $2) или снять (без параметров) и дождаться ответа панели
xui_set_cert() {
    local i s=http port
    port=$(xui_port)
    if [[ -n "$1" ]]; then s=https; "$XUI" cert -webCert "$1" -webCertKey "$2" >/dev/null 2>&1; else "$XUI" cert -reset >/dev/null 2>&1; fi
    systemctl restart x-ui
    for i in $(seq 1 20); do
        sleep 1
        curl -sk -o /dev/null --max-time 3 "${s}://127.0.0.1:${port}/" && return 0
    done
    return 1
}

# Пункт 5. У панели один порт на http:// и https://, поэтому работает что-то одно.
# ssl.sh ставит сертификат обратно сам при выпуске, продлении и синхронизации
toggle_http() {
    local cert key port
    if [[ ! -f "$XUI" ]]; then echo "❌ 3X-UI не установлен."; return; fi
    port=$(xui_port); cert=$(xui_cert cert); key=$(xui_cert key)
    if xui_http_open; then
        read -r cert key < "$XUI_HTTP_MARK"
        if ! xui_set_cert "$cert" "$key"; then
            xui_set_cert; wn_renew
            echo -e "${RED}❌ Панель не ответила по https://, вход по http:// оставлен. Обновите сертификат: пункт 4.${NC}"
            return 1
        fi
        rm -f "$XUI_HTTP_MARK"
        wn_port close "$port"; wn_renew
        echo -e "${GREEN}✅ Вход по http:// закрыт.${NC} Адрес: $(panel_url)"
        return
    fi
    if [[ -z "$cert" || -z "$key" ]]; then
        echo "HTTPS выключен, поэтому панель и так открывается по http://. После установки сертификата (пункт 4) http:// закроется сам."
        return
    fi
    echo -e "${YELLOW}Пока открыт http://, ссылки подписок (если вы ими пользуетесь) тоже работают без HTTPS. Сами VPN-подключения прервутся на пару секунд.${NC}"
    echo "$cert $key" > "$XUI_HTTP_MARK"
    if ! xui_set_cert; then
        xui_set_cert "$cert" "$key"; rm -f "$XUI_HTTP_MARK"
        echo -e "${RED}❌ Панель не ответила по http://, прежние настройки возвращены.${NC}"
        return 1
    fi
    wn_port open "$port"; wn_renew
    get_server_ip
    echo -e "${GREEN}✅ Вход по http:// открыт:${NC} http://${SERVER_IP}:${port}/$("$XUI" setting -show true 2>/dev/null | grep -oP 'webBasePath: /?\K\S*')"
    echo -e "${YELLOW}   По http:// пароль передаётся без шифрования. Когда закончите, закройте вход этим же пунктом 5.${NC}"
}

# Предупреждение, если на сервере нет никакого запрета по умолчанию (ни UFW, ни iptables). Когда всё в порядке, молчит
fw_warn() {
    LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' && return 0
    iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT DROP|^-A INPUT -j (REJECT|DROP)' && return 0
    echo -e "${RED}⚠️ Фаервол на сервере выключен.${NC} Включить: server_setup.sh (базовая настройка сервера)."
}

# Шапка: состояние панели, HTTPS и HTTP
print_home() {
    local st="${YELLOW}не установлен${NC}" https="-" http="-" port hint="пункт 1 (установка)."
    if [[ -f "$XUI" ]]; then
        port=$(xui_port)
        if systemctl is-active --quiet x-ui; then st="${GREEN}работает${NC} (порт ${port})"; else st="${RED}остановлен${NC} (порт ${port})"; fi
        [[ -n "$(xui_cert cert)" || -n "$(pretty_url xui)" ]] || get_server_ip
        if [[ -n "$(xui_cert cert)" ]]; then
            https="${GREEN}включён${NC} ($(panel_url))"; http="${GREEN}закрыт${NC} (открыть: пункт 5)"
            hint="всё настроено, адрес панели: пункт 3."
        elif xui_http_open; then
            https="${YELLOW}выключен на время входа по http://${NC}"; [[ -n "$(pretty_url xui)" ]] && https="${GREEN}включён${NC} ($(panel_url))"
            http="${YELLOW}открыт${NC} (порт ${port}, без шифрования; закрыть: пункт 5)"
            hint="закрыть вход по http://: пункт 5."
        else
            https="${YELLOW}выключен${NC} (включить: пункт 4)"; http="${YELLOW}открыт${NC} ($(panel_url))"
            hint="включить HTTPS: пункт 4."
        fi
    fi
    echo -e "\n${YELLOW}==================================================${NC}"
    echo -e "${YELLOW}   3X-UI${NC}"
    echo -e "${YELLOW}==================================================${NC}"
    echo -e "3X-UI:          ${st}"
    echo -e "HTTPS:          ${https}"
    echo -e "HTTP:           ${http}"
    echo -e "Следующий шаг:  ${hint}"
    fw_warn
    echo -e "${YELLOW}==================================================${NC}"
}

# Функция установки x-ui
install_x-ui() {
    echo ""
    echo "Обновление списка пакетов и установка обновлений..." # Убрали 🔄
    export DEBIAN_FRONTEND=noninteractive
    apt update && apt upgrade -y && apt autoremove -y && apt clean

    # Проверка и установка jq
    if ! command -v jq &>/dev/null; then
       echo "Устанавливаем jq..." # Убрали 📦
       apt install -y jq
    fi

    # Проверка наличия curl
    if ! command -v curl &>/dev/null; then
        echo "⚠️ Утилита curl не найдена. Устанавливаем..."
        apt update && apt install -y curl
        if ! command -v curl &>/dev/null; then
            echo "❌ Не удалось установить curl. Проверьте соединение."
            exit 1
        fi
    fi

    echo ""
    echo "Установка 3x-ui..." # Убрали 🚀
    bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh) || { echo "❌ Ошибка установки 3x-ui!"; exit 1; }

    # Получаем порт x-ui
    local info=$(/usr/local/x-ui/x-ui setting -show true)
    XUI_PORT=$(echo "$info" | grep -Eo 'port: .+' | awk '{print $2}')

    if [[ -n "$XUI_PORT" ]]; then
        echo "✅ Порт x-ui: $XUI_PORT"
        # Настройка UFW
        if command -v ufw &>/dev/null; then
            if ufw status | grep -q "Status: active"; then
                ufw allow "$XUI_PORT"/tcp >/dev/null 2>&1
                ufw allow "$XUI_PORT"/udp >/dev/null 2>&1
                echo "✅ Порт $XUI_PORT (TCP/UDP) открыт."
            else
                echo "ℹ️ UFW отключён, настройка портов не выполняется."
            fi
        else
            echo "ℹ️ UFW не установлен, откройте порт вручную."
        fi
    else
        echo "❌ Не удалось определить порт x-ui. Откройте его вручную."
    fi

    # Изменение логина и пароля
    echo ""
    read -p "Изменить логин и пароль для входа в веб-интерфейс? (y/n): " choice # Убрали 🔑
    if [[ "$choice" == "y" || "$choice" == "Y" || "$choice" == "да" ]]; then
        read -rp "Введите логин: " config_account # Убрали 👤
        [[ -z $config_account ]] && config_account=$(date +%s%N | md5sum | cut -c 1-8)
        read -rp "Введите пароль: " config_password # Убрали 🔒
        [[ -z $config_password ]] && config_password=$(date +%s%N | md5sum | cut -c 1-8)

        if /usr/local/x-ui/x-ui setting -username "$config_account" -password "$config_password" >/dev/null 2>&1; then
            /usr/local/x-ui/x-ui setting -remove_secret >/dev/null 2>&1
            systemctl restart x-ui
            echo "✅ Логин и пароль успешно обновлены."
        else
            echo "❌ Ошибка при обновлении логина и пароля!"
        fi
    else
        echo "ℹ️ Изменение логина и пароля отменено."
    fi

    # Изменение корневого пути URL
    echo ""
    read -p "Изменить корневой путь URL адреса панели (webBasePath)? (y/n): " choice # Убрали 🛠️
    if [[ "$choice" == "y" || "$choice" == "Y" || "$choice" == "да" ]]; then
        read -rp "Введите корневой путь URL: " config_webBasePath # Убрали 📂
        /usr/local/x-ui/x-ui setting -webBasePath "${config_webBasePath}" >/dev/null 2>&1
        systemctl restart x-ui
        echo "✅ Корневой путь изменен."
    else
        echo "ℹ️ Изменение пути URL отменено."
    fi

    # Настройка автообновления
    (crontab -l 2>/dev/null; echo "35 4 * * * bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh) > x-ui_update.log 2>&1") | crontab -
    echo "✅ Автообновление включено. Лог: x-ui_update.log"

    # Вывод данных о сервере
    local username=$(/usr/local/x-ui/x-ui setting -show true | grep -Eo 'username: .+' | awk '{print $2}')
    local password=$(/usr/local/x-ui/x-ui setting -show true | grep -Eo 'password: .+' | awk '{print $2}')
    local webBasePath=$(/usr/local/x-ui/x-ui setting -show true | grep -Eo 'webBasePath: .+' | awk '{print $2}')
    local port=$(/usr/local/x-ui/x-ui setting -show true | grep -Eo 'port: .+' | awk '{print $2}')

    echo ""
    echo "Логин: ${username}" # Убрали 🔹
    echo "Пароль: ${password}" # Убрали 🔹
    echo "Порт: ${port}" # Убрали 🔹
    echo "Корневой путь: ${webBasePath}" # Убрали 🔹
    echo "Сервер: $(panel_url)"
}

# Показ адреса сервера
show_server_address() {
    if [[ -d "/usr/local/x-ui" ]]; then
        echo "Сервер: $(panel_url)"
    else
        echo "❌ x-ui не установлен в системе."
    fi
}

uninstall_x-ui() {
    echo ""
    echo "Начинаем удаление 3x-ui..." # Убрали 🗑️
    # Получаем порт, на котором работает x-ui
    local info=$(/usr/local/x-ui/x-ui setting -show true)
    XUI_PORT=$(echo "$info" | grep -Eo 'port: .+' | awk '{print $2}')

    # Удаляем x-ui
    x-ui uninstall

    # Проверяем, что порт найден
    if [[ -n "$XUI_PORT" ]]; then
        # Настройка UFW
        if command -v ufw &>/dev/null; then
            if ufw status | grep -q "Status: active"; then
                if ufw status | grep -q "$XUI_PORT/tcp"; then
                   ufw delete allow "$XUI_PORT/tcp" >/dev/null 2>&1
                   echo "✅ TCP порт $XUI_PORT закрыт."
                else
                   echo "ℹ️ TCP порт $XUI_PORT не был открыт в брандмауэре."
                fi
                if ufw status | grep -q "$XUI_PORT/udp"; then
                   ufw delete allow "$XUI_PORT/udp" >/dev/null 2>&1
                   echo "✅ UDP порт $XUI_PORT закрыт."
                else
                   echo "ℹ️ UDP порт $XUI_PORT не был открыт в брандмауэре."
                fi
            else
                echo "ℹ️ UFW отключён, закройте порты вручную."
            fi
        else
            echo "ℹ️ UFW не установлен, удалите порты вручную."
        fi
    else
        echo "⚠️ Не удалось определить порт x-ui. Проверьте настройки вручную."
    fi

    # Удаление задачи автообновления из crontab
    if crontab -l | grep -q "bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh) > x-ui_update.log"; then
        crontab -l | grep -v "bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh) > x-ui_update.log" | crontab -
        echo "✅ Автообновление отключено."
    else
        echo " ℹ️ Автообновление не настроено."
    fi

    echo "Удаление 3x-ui завершено!" # Убрали 🎉
}

# Главное меню
while true; do
    print_home
    echo "1. Установить 3x-ui" # Убрали 1️⃣
    echo "2. Удалить 3x-ui" # Убрали 2️⃣
    echo "3. Показать адрес сервера" # Убрали 3️⃣
    echo "4. Установить сертификат для x-ui" # Убрали 4️⃣
    if [[ -n "$(xui_cert cert)" ]]; then echo "5. Вход по http://: закрыт (открыть, если HTTPS сломался)"
    elif xui_http_open; then echo "5. Вход по http://: открыт (закрыть)"
    else echo "5. Вход по http:// (закроется сам, когда включите HTTPS)"; fi
    echo "0. Выход" # Убрали 0️⃣
    read -rp "Выберите действие [0-5]: " choice || exit 0
    case $choice in
        1) install_x-ui ;;
        2) uninstall_x-ui ;;
        3) show_server_address ;;
        4) wget -O ssl.sh https://raw.githubusercontent.com/Joy096/server/refs/heads/main/ssl.sh && bash ssl.sh ;;
        5) toggle_http ;;
        0) echo "Выход."; echo ""; exit ;; # Убрали 👋
        *) echo "❌ Некорректный ввод. Попробуйте снова." ;;
    esac
done
