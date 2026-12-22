#!/usr/bin/env bash
# One-line installer bootstrap:
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | bash
#   curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | EXTRAS=1 bash
#
# Downloads the current install.sh from fast mirrors, validates syntax and the
# end marker, then runs it. No cache purge / API calls: startup is instant.
set -u

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

f="$(mktemp)"
for u in \
  "https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh" \
  "https://raw.githack.com/$REPO/$BRANCH/install.sh" \
  "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/install.sh" \
  "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
do
  if curl -fsSL --retry 2 --retry-delay 1 --connect-timeout 5 --max-time 40 "$u" -o "$f" 2>/dev/null \
     && bash -n "$f" \
     && [ "$(tail -n 1 "$f")" = "# WIN98_INSTALLER_EOF" ]
  then
    exec bash "$f" "$@"
  fi
done

rm -f "$f"
echo "Failed to download install.sh - check your network and try again." >&2
exit 1
