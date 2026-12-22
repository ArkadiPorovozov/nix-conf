#!/usr/bin/env bash
# One-line installer bootstrap:
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | bash
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | EXTRAS=1 bash
#
# get.sh itself almost never changes, so the jsDelivr cache does not matter.
# It downloads the current install.sh from mirrors, validates syntax (bash -n)
# and the end marker (# WIN98_INSTALLER_EOF), and only then runs it.
set -u

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

# install.sh changes often and jsDelivr caches branches - purge the cache
# (may be throttled; raw/githack will be used then).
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
echo "Failed to download install.sh - check your network and try again." >&2
exit 1
