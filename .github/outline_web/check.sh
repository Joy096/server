#!/bin/bash
# Нужна ли сборка. Печатает строки для GitHub Actions: version, ref, build, mark
# $1 = чем запущено: schedule (по расписанию), push или workflow_dispatch (тогда собираем в любом случае)
set -euo pipefail
REPO="https://github.com/OutlineFoundation/outline-apps"
LATEST="${LATEST_URL:-https://s3.amazonaws.com/outline-releases/manager/latest-linux.yml}"   # отсюда узнаёт о новой версии сама программа
FILE="${FILE:-outline_web.json}"

version=$(curl -fsSL --retry 3 "$LATEST" | sed -nE 's/^version: *([0-9]+\.[0-9]+\.[0-9]+) *$/\1/p')
[[ -n "$version" ]] || { echo "Не удалось узнать последнюю версию Outline Manager: $LATEST" >&2; exit 1; }
# Метка в официальном репозитории: v1.23.0, а если её не поставили, последняя v1.23.0-rc.N
tags=$(git ls-remote --tags --refs "$REPO" "refs/tags/manager_linux/v${version}" "refs/tags/manager_linux/v${version}-rc.*" | sed 's#.*refs/tags/##')
ref=$(grep -x "manager_linux/v${version}" <<< "$tags" || sort -V <<< "$tags" | tail -n 1)
[[ "$ref" =~ ^manager_linux/v[0-9.]+(-rc\.[0-9]+)?$ ]] || { echo "В официальном репозитории нет метки для версии $version" >&2; exit 1; }

have=$(jq -r '.version // empty' "$FILE" 2>/dev/null || true)
build=no; mark=no
if [[ "$have" != "$version" || "$1" != schedule ]]; then build=yes
elif (( $(date +%s) - ${LAST_COMMIT:-$(git log -1 --format=%ct)} > 50 * 86400 )); then mark=yes; fi
printf 'version=%s\nref=%s\nbuild=%s\nmark=%s\n' "$version" "$ref" "$build" "$mark"
echo "Outline Manager: последняя $version ($ref), у нас ${have:-нет}. Сборка: $build, отметка: $mark" >&2
