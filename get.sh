#!/usr/bin/env bash
# One-line installer bootstrap:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | bash -s -- --yes
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | EXTRAS=1 bash
#
# На интерактивном терминале установщик показывает меню (установка/обновление,
# починка D:, возврат данных OpenCode с D: на локальный ext4, починка/импорт
# OpenCode, открытие файлов/запуск приложений, проверка/перезапуск zapret2).
# Без терминала или с --yes сразу идёт установка.
#
# Downloads the current install.sh from mirrors that work in Russia, validates
# syntax, build marker and the end marker, then runs it. The build check rejects
# stale CDN copies (jsDelivr/GitHub caches) so an update never silently runs an
# old installer. Update MIN_BUILD together with INSTALLER_BUILD in install.sh.
set -u

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"
MIN_BUILD="2027-01-02.6"

f="$(mktemp)"
valid="$(mktemp)"
stamp="$(date +%s 2>/dev/null || printf '0')"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
for u in \
  "$RAW?cb=$stamp" \
  "https://gh-proxy.com/$RAW?cb=$stamp" \
  "https://gh-proxy.org/$RAW?cb=$stamp" \
  "https://ghproxy.net/$RAW?cb=$stamp" \
  "https://github.com/$REPO/raw/$BRANCH/install.sh?cb=$stamp" \
  "https://raw.githack.com/$REPO/$BRANCH/install.sh?cb=$stamp" \
  "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/install.sh?cb=$stamp"
do
  if curl -fsSL --connect-timeout 4 --max-time 90 \
       --speed-time 8 --speed-limit 512 "$u" -o "$f" 2>/dev/null \
     && bash -n "$f" \
     && grep -q "^INSTALLER_BUILD=\"$MIN_BUILD\"" "$f" \
     && [ "$(tr -d '\r' <"$f" | tail -n 1)" = "# WIN98_INSTALLER_EOF" ]
  then
    cp "$f" "$valid"
    break
  fi
done

rm -f "$f"
if [ ! -s "$valid" ]; then
  rm -f "$valid"
  echo "Could not fetch fresh installer build $MIN_BUILD. Check network and retry." >&2
  exit 1
fi
exec bash "$valid" "$@"
# WIN98_GET_EOF
