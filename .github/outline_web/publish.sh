#!/bin/bash
# publish.sh архив: кладёт сборку в Releases и записывает её в outline_web.json, откуда её берут серверы
# publish.sh mark:  только обновляет дату в outline_web.json
set -euo pipefail
FILE=outline_web.json
if [[ "$1" == mark ]]; then
    jq --arg d "$(date -u +%F)" '.checked=$d' "$FILE" > "$FILE.new"
    msg="Отметка: расписание сборки Outline Manager работает"
else
    sum=$(sha256sum "$1" | cut -d' ' -f1)
    gh release create "$TAG" "$1" --latest=false --title "Outline Manager $VERSION для браузера" \
        --notes "Собрано из официального кода OutlineFoundation/outline-apps, метка $REF. Ставит outline_vpn.sh, пункт 8. SHA-256: $sum"
    jq -n --arg v "$VERSION" --arg t "$TAG" --arg s "$sum" --arg r "$REF" --arg d "$(date -u +%F)" \
        '{version:$v, tag:$t, sha256:$s, source:$r, checked:$d}' > "$FILE.new"
    msg="Outline Manager для браузера: версия $VERSION"
fi
# Через API: не мешает, если main за это время изменился
old=$(gh api "repos/$GH_REPO/contents/$FILE?ref=main" --jq .sha 2>/dev/null || true)
[[ "$old" =~ ^[0-9a-f]{40}$ ]] || old=""
gh api -X PUT "repos/$GH_REPO/contents/$FILE" -f branch=main -f message="$msg" -f content="$(base64 -w0 "$FILE.new")" ${old:+-f sha="$old"} --jq .commit.sha
