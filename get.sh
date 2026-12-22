#!/usr/bin/env bash
# Короткая установка одной строкой:
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | bash
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | EXTRAS=1 bash
#
# Сам get.sh (почти) не меняется, поэтому кэш jsDelivr ему не мешает.
# Он скачивает актуальный install.sh с зеркал, проверяет синтаксис (bash -n)
# и маркер конца (# WIN98_INSTALLER_EOF) и только потом запускает.
set -u

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

# install.sh меняется часто, а jsDelivr кэширует ветку — сбрасываем кэш
# (может быть throttled, тогда сработают raw/githack).
curl -fsS --connect-timeout 8 --max-time 15 \
  "https://purge.jsdelivr.net/gh/$REPO@$BRANCH/install.sh" >/dev/null 2>&1 || true

f="$(mktemp)"
for u in \
  "https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh" \
  "https://raw.githack.com/$REPO/$BRANCH/install.sh" \
  "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/install.sh" \
  "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
do
  if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 \
       --connect-timeout 15 --max-time 120 "$u" -o "$f" 2>/dev/null \
     && bash -n "$f" \
     && [ "$(tail -n 1 "$f")" = "# WIN98_INSTALLER_EOF" ]
  then
    exec bash "$f" "$@"
  fi
done

rm -f "$f"
echo "Не удалось скачать install.sh — проверь сеть и повтори." >&2
exit 1
