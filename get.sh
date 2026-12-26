#!/usr/bin/env bash
# One-line installer bootstrap:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | EXTRAS=1 bash
#
# Downloads the current install.sh from mirrors that work in Russia, validates
# syntax and the end marker, then runs it. jsDelivr is kept last: RKN blocks it
# and it serves cached versions. No cache purge / API calls: startup is instant.
set -u

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

f="$(mktemp)"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
for u in \
  "$RAW" \
  "https://github.com/$REPO/raw/$BRANCH/install.sh" \
  "https://raw.githack.com/$REPO/$BRANCH/install.sh" \
  "https://ghproxy.net/$RAW" \
  "https://gh-proxy.com/$RAW" \
  "https://gh-proxy.org/$RAW" \
  "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/install.sh"
do
  if curl -fsSL --retry 1 --retry-delay 1 --connect-timeout 8 --max-time 90 \
       --speed-time 20 --speed-limit 256 "$u" -o "$f" 2>/dev/null \
     && bash -n "$f" \
     && [ "$(tr -d '\r' <"$f" | tail -n 1)" = "# WIN98_INSTALLER_EOF" ]
  then
    exec bash "$f" "$@"
  fi
done

rm -f "$f"
echo "Failed to download install.sh - check your network and try again." >&2
exit 1

# WIN98_GET_EOF
