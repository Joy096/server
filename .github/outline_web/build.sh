#!/bin/bash
# Собирает страницу Outline Manager из официального кода без изменений: build.sh папка_с_кодом архив
set -euo pipefail
src=$(realpath "$1"); out=$(realpath -m "$2")
cd "$src"
# Часть библиотек записана адресами ssh, а ключей здесь нет: берём их по https
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf GIT_CONFIG_VALUE_0=ssh://git@github.com/ \
    GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf GIT_CONFIG_VALUE_1=git@github.com:
npm ci --ignore-scripts --no-audit --no-fund
npm run action server_manager/www/build_install_script
npx webpack --config=server_manager/browser.webpack.js --mode=production --no-devtool
site=output/build/server_manager/www/static
[[ -s "$site/index.html" && -s "$site/main.js" ]] || { echo "Страница не собралась" >&2; exit 1; }
cp LICENSE "$site/LICENSE.txt"
find "$site" -type f \( -name '*.js' -o -name '*.json' -o -name '*.svg' \) -size +1k -exec gzip -9kfn {} +
tar -czf "$out" -C "$site" --owner=0 --group=0 .
ls -l "$out"
