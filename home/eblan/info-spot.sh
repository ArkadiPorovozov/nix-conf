#!/usr/bin/env bash
# info_spot — полная диагностика Spotify Win98/Spicetify:
# версия конфига, ярлыки, desktop-файлы, старые установки, процессы,
# LD_PRELOAD/cef_noframe и содержимое реально установленного пакета.
set -u

CHECKED=""
ANY_PROC=0
GOOD_STORE=0
BAD_STORE=0

sec() {
  printf '\n===== %s =====\n' "$*"
}

has() {
  command -v "$1" >/dev/null 2>&1
}

# /nix/store/<hash>-<name>/... -> /nix/store/<hash>-<name>
store_root() {
  case "$1" in
    /nix/store/*)
      local rest="${1#/nix/store/}"
      local name="${rest%%/*}"
      if [ -n "$name" ]; then
        printf '/nix/store/%s\n' "$name"
      else
        printf '%s\n' "$1"
      fi
      ;;
    *)
      printf '%s\n' "$1"
      ;;
  esac
}

# Имя команды из PATH или путь -> канонический путь (readlink -f).
resolve_target() {
  local target="$1" p=""
  case "$target" in
    ""|spotify)
      p="$(command -v spotify 2>/dev/null || true)"
      [ -n "$p" ] || p="/etc/profiles/per-user/$(id -un 2>/dev/null)/bin/spotify"
      [ -e "$p" ] || p="$HOME/.local/bin/spotify"
      [ -n "$p" ] && target="$p"
      ;;
    */*) ;;
    *)
      p="$(command -v "$target" 2>/dev/null || true)"
      [ -n "$p" ] && target="$p"
      ;;
  esac
  [ -n "$target" ] || return 0
  readlink -f "$target" 2>/dev/null || printf '%s\n' "$target"
}

check_store() {
  local label="$1" store xp f ok=1
  store="$(resolve_target "$2")"
  if [ -z "$store" ]; then
    printf '\n--- %s: NOT FOUND ---\n' "$label"
    BAD_STORE=$((BAD_STORE + 1))
    return 0
  fi
  store="$(store_root "$store")"
  [ -n "$store" ] || return 0
  case " $CHECKED " in
    *" $store "*) return 0 ;;
  esac
  CHECKED="$CHECKED $store"

  printf '\n--- %s: %s ---\n' "$label" "$store"
  case "$store" in
    /nix/store/*) ;;
    *)
      echo "UNEXPECTED STORE PATH: $store"
      BAD_STORE=$((BAD_STORE + 1))
      return 0
      ;;
  esac
  if [ ! -d "$store" ]; then
    echo 'STORE PATH MISSING'
    BAD_STORE=$((BAD_STORE + 1))
    return 0
  fi

  xp="$store/share/spotify/Apps/xpui"
  for f in \
    "$store/bin/spotify" \
    "$store/share/spotify/spotify" \
    "$store/share/spotify/.spotify-wrapped" \
    "$xp/index.html" \
    "$xp/user.css" \
    "$xp/extensions/win98-titlebar.js"
  do
    if [ -e "$f" ]; then
      printf 'FILE %s (%s bytes)\n' "$f" "$(stat -c '%s' "$f" 2>/dev/null || echo '?')"
    else
      printf 'MISSING %s\n' "$f"
      ok=0
    fi
  done

  if [ -r "$xp/index.html" ]; then
    local nscript ncss
    nscript="$(grep -c 'extensions/win98-titlebar.js' "$xp/index.html" 2>/dev/null || true)"
    ncss="$(grep -c 'user.css' "$xp/index.html" 2>/dev/null || true)"
    printf 'index.html: titlebar_script=%s user_css=%s\n' "${nscript:-0}" "${ncss:-0}"
    [ "${nscript:-0}" -gt 0 ] && [ "${ncss:-0}" -gt 0 ] || ok=0
  else
    ok=0
  fi

  if [ -r "$xp/user.css" ]; then
    local nid nfb
    nid="$(grep -c '#win98-spotify-titlebar' "$xp/user.css" 2>/dev/null || true)"
    nfb="$(grep -c 'body:has(#win98-spotify-titlebar)::before' "$xp/user.css" 2>/dev/null || true)"
    printf 'user.css: titlebar_id=%s fallback=%s hash=%s\n' \
      "${nid:-0}" "${nfb:-0}" \
      "$(sha256sum "$xp/user.css" 2>/dev/null | awk '{print $1}')"
    [ "${nid:-0}" -gt 0 ] || ok=0
  else
    ok=0
  fi

  if [ -r "$xp/extensions/win98-titlebar.js" ]; then
    printf 'extension: titlebar_id=%s old_inline_CHROME_CSS=%s adoptedStyleSheets=%s setInterval=%s hash=%s\n' \
      "$(grep -c 'win98-spotify-titlebar' "$xp/extensions/win98-titlebar.js" 2>/dev/null || true)" \
      "$(grep -c 'CHROME_CSS' "$xp/extensions/win98-titlebar.js" 2>/dev/null || true)" \
      "$(grep -c 'adoptedStyleSheets' "$xp/extensions/win98-titlebar.js" 2>/dev/null || true)" \
      "$(grep -c 'setInterval' "$xp/extensions/win98-titlebar.js" 2>/dev/null || true)" \
      "$(sha256sum "$xp/extensions/win98-titlebar.js" 2>/dev/null | awk '{print $1}')"
  else
    ok=0
  fi

  if [ -r "$store/bin/spotify" ]; then
    printf 'bin/spotify: cef_noframe=%s\n' \
      "$(grep -c 'cef_noframe.so' "$store/bin/spotify" 2>/dev/null || true)"
    grep -q 'cef_noframe.so' "$store/bin/spotify" 2>/dev/null || ok=0
  fi
  if [ -r "$store/share/spotify/spotify" ]; then
    printf 'share/spotify/spotify: cef_noframe=%s ozone_x11=%s\n' \
      "$(grep -c 'cef_noframe.so' "$store/share/spotify/spotify" 2>/dev/null || true)" \
      "$(grep -c -- '--ozone-platform=x11' "$store/share/spotify/spotify" 2>/dev/null || true)"
    grep -q 'cef_noframe.so' "$store/share/spotify/spotify" 2>/dev/null || ok=0
  fi

  if [ "$ok" -eq 1 ]; then
    echo 'STORE CHECK: OK (Win98 titlebar/theme/cef_noframe present)'
    GOOD_STORE=$((GOOD_STORE + 1))
  else
    echo 'STORE CHECK: INCOMPLETE'
    BAD_STORE=$((BAD_STORE + 1))
  fi
}

printf 'info_spot: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null || true)"
printf 'kernel: %s\n' "$(uname -srm 2>/dev/null || true)"
printf 'user: %s  home: %s\n' "$(id -un 2>/dev/null || true)" "$HOME"
printf 'wayland_display=%s niri_socket=%s\n' "${WAYLAND_DISPLAY:-}" "${NIRI_SOCKET:-}"

sec "config/version"
for f in "$HOME/.config/nixos-config/build" "$HOME/.config/nixos-config/revision"; do
  if [ -r "$f" ]; then
    printf '%s = %s\n' "$f" "$(tr -d '\r\n' < "$f" 2>/dev/null || true)"
  else
    printf '%s = MISSING\n' "$f"
  fi
done
if [ -r "$HOME/nixos-config/install.sh" ]; then
  grep -m1 '^INSTALLER_BUILD=' "$HOME/nixos-config/install.sh" 2>/dev/null || true
fi

sec "launchers"
for p in \
  "$HOME/.local/bin/spotify" \
  "/etc/profiles/per-user/$(id -un 2>/dev/null)/bin/spotify" \
  /run/current-system/sw/bin/spotify \
  /usr/bin/spotify \
  /opt/spotify/spotify \
  "$HOME/.local/share/spotify/spotify"
do
  if [ -e "$p" ] || [ -L "$p" ]; then
    printf '%s -> %s\n' "$p" "$(readlink -f "$p" 2>/dev/null || echo '?')"
  else
    printf '%s = MISSING\n' "$p"
  fi
done
printf 'command -v spotify: '
if has spotify; then
  p="$(command -v spotify)"
  printf '%s -> %s\n' "$p" "$(readlink -f "$p" 2>/dev/null || echo '?')"
else
  echo MISSING
fi

sec "desktop entries"
DESKTOP_FILES=""
for d in \
  "$HOME/.local/share/applications" \
  "$HOME/.local/share/flatpak/exports/share/applications" \
  /var/lib/flatpak/exports/share/applications \
  /run/current-system/sw/share/applications \
  "/etc/profiles/per-user/$(id -un 2>/dev/null)/share/applications" \
  /usr/local/share/applications \
  /usr/share/applications
do
  f="$d/spotify.desktop"
  if [ -e "$f" ] || [ -L "$f" ]; then
    printf '\n[%s]\n' "$f"
    readlink -f "$f" 2>/dev/null || true
    grep -E '^(Name|Exec|TryExec|StartupWMClass|Icon)=' "$f" 2>/dev/null || true
    DESKTOP_FILES="$DESKTOP_FILES
$f"
  fi
done
[ -n "$DESKTOP_FILES" ] || echo '(no spotify.desktop found)'

sec "old/parallel installs"
for p in \
  "$HOME/.local/share/spotify" \
  "$HOME/.config/spicetify" \
  "$HOME/.cache/spotify" \
  "$HOME/.var/app/com.spotify.Client" \
  "$HOME/.local/share/flatpak/app/com.spotify.Client" \
  /var/lib/flatpak/app/com.spotify.Client \
  /opt/spotify \
  /usr/share/spotify \
  /usr/lib/spotify
do
  if [ -e "$p" ]; then
    printf 'EXISTS %s\n' "$p"
  else
    printf 'absent %s\n' "$p"
  fi
done
if has flatpak; then
  printf '\nflatpak spotify:\n'
  flatpak list --app 2>/dev/null | grep -i spotify || echo '(none)'
fi
if [ -d "$HOME/.config/spotify" ]; then
  printf '\n~/.config/spotify: EXISTS\n'
  ls -1 "$HOME/.config/spotify" 2>/dev/null | head -15
else
  printf '\n~/.config/spotify: absent\n'
fi

sec "processes"
if has ps; then
  ps -eo pid,ppid,stat,comm,args 2>/dev/null | grep -Ei '[s]potify|[s]picetify' | head -80 || true
fi
for proc in /proc/[0-9]*; do
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  case "$cmd" in
    *spotify*|*Spotify*|*spicetify*) ;;
    *) continue ;;
  esac
  pid="${proc#/proc/}"
  [ "$pid" = "$$" ] && continue
  ANY_PROC=$((ANY_PROC + 1))
  case "$cmd" in
    *--type=*) continue ;;
  esac
  exe="$(readlink -f "$proc/exe" 2>/dev/null || true)"
  printf '\n--- main process pid=%s ---\n' "$pid"
  printf 'exe: %s\n' "${exe:-?}"
  printf 'cwd: %s\n' "$(readlink -f "$proc/cwd" 2>/dev/null || echo '?')"
  printf 'cmdline: %s\n' "$cmd"
  if [ -r "$proc/environ" ]; then
    tr '\0' '\n' < "$proc/environ" 2>/dev/null \
      | grep -E '^(LD_PRELOAD|XDG_|HOME|WAYLAND_DISPLAY|DISPLAY)=' | head -20 || true
  fi
  if [ -r "$proc/maps" ]; then
    printf 'cef_noframe mapped: '
    grep -m1 'cef_noframe' "$proc/maps" 2>/dev/null || echo 'NO'
  fi
  case "$exe" in
    /nix/store/*) check_store "process:$pid" "$exe" ;;
  esac
done
if [ "$ANY_PROC" -eq 0 ]; then
  echo 'NO SPOTIFY PROCESSES FOUND'
  echo 'Spotify is not running right now: start it, wait 5-10 s, then run info_spot again.'
fi

sec "store inspection (launchers/desktop)"
if [ -e "$HOME/.local/bin/spotify" ] || [ -L "$HOME/.local/bin/spotify" ]; then
  check_store "$HOME/.local/bin/spotify" "$HOME/.local/bin/spotify"
fi
if has spotify; then
  check_store "PATH spotify" "$(command -v spotify)"
fi
if [ -n "$DESKTOP_FILES" ]; then
  while IFS= read -r df; do
    [ -n "$df" ] || continue
    ep="$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$df" 2>/dev/null | head -n1)"
    ep="${ep#env }"
    if [ -n "$ep" ]; then
      check_store "desktop:$df" "$ep"
    fi
  done <<< "$DESKTOP_FILES"
fi

sec "niri windows"
if has niri; then
  if has jq; then
    niri msg --json windows 2>/dev/null \
      | jq -r '.[] | [.id, (.workspace_id // ""), (.is_floating // ""), (.app_id // ""), (.title // "")] | @tsv' 2>/dev/null \
      || niri msg windows 2>&1 | head -80 || true
  else
    niri msg windows 2>&1 | head -80 || true
  fi
else
  echo '(niri not found in PATH)'
fi

sec "fonts"
if has fc-match; then
  printf 'Monocraft -> '; fc-match Monocraft 2>/dev/null || true
  printf 'Win98Mono -> '; fc-match Win98Mono 2>/dev/null || true
else
  echo '(fc-match not found in PATH)'
fi

sec "summary"
printf 'spotify_processes=%s\n' "$ANY_PROC"
printf 'checked_stores_ok=%s checked_stores_bad=%s\n' "$GOOD_STORE" "$BAD_STORE"
if [ "$ANY_PROC" -eq 0 ]; then
  printf 'NOTE: Spotify was not running during this check; processes/store of the live window were not inspected.\n'
fi
printf 'NOTE: Win98 titlebar/user.css live in xpui (after login). Spotify login window (login.app.spotify.com) is a separate page.\n'
