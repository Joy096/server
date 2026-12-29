#!/bin/bash
# Проверяет собранную страницу так, как она будет работать на сервере: test.sh архив
# Программа outline_web.py, поддельный Outline и настоящий браузер (переменная CHROME, если он не в обычном месте)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(realpath "$here/../.."); arc=$(realpath "$1"); T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T"/{app/site,conf,state,js}
tar -xzf "$arc" -C "$T/app/site"
cp "$root/outline_web.py" "$T/app/"; cp "$root/outline_web.html" "$T/app/login.html"; cp "$here/test.js" "$T/js/"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=127.0.0.1 -keyout "$T/k.pem" -out "$T/c.pem" 2>/dev/null
pin=$(openssl x509 -in "$T/c.pem" -noout -sha256 -fingerprint | sed 's/.*=//; s/://g')
head -c 32 /dev/urandom | base64 > "$T/conf/secret"
echo "PORT=18095" > "$T/conf/config"
echo "[{\"apiUrl\":\"https://127.0.0.1:18096/secret-path\",\"certSha256\":\"$pin\"}]" > "$T/conf/servers.json"
export OUTLINE_WEB_CONF="$T/conf" STATE_DIRECTORY="$T/state"
printf 'test-pass-1' | python3 -I "$T/app/outline_web.py" --passwd test
python3 -I "$here/fake_outline.py" 18096 "$T/c.pem" "$T/k.pem" & 
python3 -I "$T/app/outline_web.py" &
(cd "$T/js" && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install --silent --no-audit --no-fund --ignore-scripts playwright-core@1.56.1)
timeout 180 node "$T/js/test.js" http://127.0.0.1:18095 "${CHROME:-$(command -v google-chrome || command -v chromium)}"
