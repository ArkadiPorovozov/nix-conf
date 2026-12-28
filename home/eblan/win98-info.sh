#!/usr/bin/env bash
# /info - system, hardware and installed config version summary.
# Read-only: reads /proc, /etc, ~/.config and niri msg.
# Available in the terminal as `/info` (bash function) and as `win98-info`.
set -u

have() { command -v "$1" >/dev/null 2>&1; }
# Align columns by UTF-8 character count, not bytes.
row() {
  local label="$1" val="$2" n pad
  n="$(printf '%s' "$label" | LC_ALL=C.UTF-8 wc -m 2>/dev/null | tr -d '[:space:]')"
  case "$n" in
    ''|*[!0-9]*) n=${#label} ;;
  esac
  pad=$((22 - n))
  if [ "$pad" -lt 2 ]; then pad=2; fi
  printf '  %s%*s %s\n' "$label" "$pad" '' "$val"
}
sect() { printf '\n== %s ==\n' "$1"; }

fmt_uptime() {
  local s="${1%%.*}" d h m
  s="${s:-0}"
  d=$((s / 86400))
  h=$((s % 86400 / 3600))
  m=$((s % 3600 / 60))
  if [ "$d" -gt 0 ]; then
    printf '%dd %dh %dm' "$d" "$h" "$m"
  elif [ "$h" -gt 0 ]; then
    printf '%dh %dm' "$h" "$m"
  else
    printf '%dm' "$m"
  fi
}

# KiB -> GiB with one decimal digit (integer math, no bc/awk).
fmt_gib() {
  local kb="${1:-0}" t
  t=$(( (kb * 10 + 524288) / 1048576 ))
  printf '%d.%d GiB' $((t / 10)) $((t % 10))
}

mtime() {
  local ts
  ts="$(stat -c %Y "$1" 2>/dev/null)" || return 0
  [ -n "$ts" ] || return 0
  date -d "@$ts" "$2" 2>/dev/null || true
}

disk_used() {
  df -hP "$1" 2>/dev/null \
    | awk 'NR==2 { printf "%s / %s (%s)", $3, $2, $5 }'
}

printf '\n  NIXOS WIN98 / /info / %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || date)"

sect "System"
os_pretty="$( . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}" )"
row "User:" "$(id -un 2>/dev/null || printf '%s' "${USER:-?}") (uid $(id -u 2>/dev/null || printf '?')) / $(uname -n 2>/dev/null || true)"
row "OS:" "${os_pretty:-unknown}"
if have nixos-version; then
  row "NixOS:" "$(nixos-version 2>/dev/null || true)"
fi
row "Kernel:" "$(uname -r 2>/dev/null || true) ($(uname -m 2>/dev/null || true))"
virt="$(systemd-detect-virt 2>/dev/null || true)"
if [ -z "$virt" ] || [ "$virt" = "none" ]; then
  virt="none (bare metal)"
fi
row "Virtualization:" "$virt"
if [ -r /proc/uptime ]; then
  read -r up _ < /proc/uptime || up=0
  row "Uptime:" "$(fmt_uptime "${up:-0}")"
fi
gen_link="$(readlink /nix/var/nix/profiles/system 2>/dev/null || true)"
gen="${gen_link#system-}"
gen="${gen%-link}"
if [[ "$gen" =~ ^[0-9]+$ ]]; then
  gdate="$(mtime "/nix/var/nix/profiles/$gen_link" '+%Y-%m-%d %H:%M')"
  row "NixOS generation:" "$gen${gdate:+ (switched $gdate)}"
fi

sect "Config nix-conf"
state="$HOME/.config/nixos-config"
rev="$(head -n1 "$state/revision" 2>/dev/null || true)"
build="$(head -n1 "$state/build" 2>/dev/null || true)"
rev_date="$(mtime "$state/revision" '+%Y-%m-%d %H:%M')"
row "Config commit:" "${rev:-not recorded}${rev_date:+ (installed $rev_date)}"
row "Installer build:" "${build:-not recorded}"

copy="$HOME/nixos-config"
if [ -d "$copy" ]; then
  copy_rev=""
  copy_date=""
  if [ -d "$copy/.git" ] && have git; then
    copy_rev="$(git -C "$copy" rev-parse --short=7 HEAD 2>/dev/null || true)"
    copy_date="$(git -C "$copy" log -1 --format=%cs 2>/dev/null || true)"
  fi
  if [ -z "$copy_date" ]; then
    copy_date="$(mtime "$copy/flake.nix" '+%Y-%m-%d %H:%M')"
  fi
  diff_note=""
  if [ -n "$copy_rev" ] && [ -n "$rev" ] && [ "$copy_rev" != "${rev:0:7}" ]; then
    diff_note=" / copy differs from installed commit"
  fi
  row "Copy ~/nixos-config:" "${copy_rev:+git $copy_rev / }${copy_date:-no date}${diff_note}"
else
  row "Copy ~/nixos-config:" "directory not found"
fi

host_profile="nixos"
if systemd-detect-virt --quiet 2>/dev/null; then
  host_profile="vm"
fi
if [ -f "$state/extras" ]; then
  extras_txt="enabled"
  host_profile="$host_profile-extras"
else
  extras_txt="disabled"
fi
row "Build profile:" "$host_profile  (~/nixos-config#$host_profile)"
row "Extras:" "$extras_txt"

kdl="$HOME/.config/niri/config.kdl"
if [ -f "$kdl" ]; then
  if have niri; then
    if niri validate >/dev/null 2>&1; then
      row "Niri config:" "valid (niri validate)"
    else
      row "Niri config:" "ERROR (niri validate failed, niri keeps old config)"
    fi
  fi
  if grep -q 'win98-wheel-flip' "$kdl" 2>/dev/null; then
    row "Mod+wheel:" "win98-wheel-flip (Niri tabs / app tabs via wtype)"
  elif grep -q 'focus-window-down' "$kdl" 2>/dev/null; then
    row "Mod+wheel:" "native Niri tabs (focus-window-down/up)"
  else
    row "Mod+wheel:" "not found in config.kdl"
  fi
else
  row "Niri config:" "config.kdl not found"
fi

sect "Hardware"
cpu=""
if [ -r /proc/cpuinfo ]; then
  while IFS= read -r l; do
    case "$l" in
      model\ name*) cpu="${l#*: }"; break ;;
    esac
  done < /proc/cpuinfo
fi
ncpu="$(nproc 2>/dev/null || true)"
row "CPU:" "${cpu:-unknown}${ncpu:+ / $ncpu threads}"

mt=0
ma=0
if [ -r /proc/meminfo ]; then
  while read -r k v _; do
    case "$k" in
      MemTotal:) mt="${v:-0}" ;;
      MemAvailable:) ma="${v:-0}" ;;
    esac
  done < /proc/meminfo
fi
if [ "${mt:-0}" -gt 0 ]; then
  used=$((mt - ma))
  if [ "$used" -lt 0 ]; then used=0; fi
  row "Memory:" "$(fmt_gib "$mt") total, $(fmt_gib "$used") used"
fi

if have lspci; then
  gpus="$(lspci -nn 2>/dev/null \
    | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
    | cut -d' ' -f2- | paste -sd ';' -)"
  if [ -n "$gpus" ]; then
    row "GPU:" "${gpus//; /; }"
  fi
fi
if [ -r /proc/driver/nvidia/version ]; then
  ndrv="$(head -n 1 /proc/driver/nvidia/version 2>/dev/null \
    | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1 || true)"
  if [ -n "$ndrv" ]; then
    row "NVIDIA driver:" "$ndrv"
  fi
fi

if have df; then
  row "Disk /:" "$(disk_used /)"
fi

sect "Session"
if have niri; then
  row "Niri:" "$(niri --version 2>/dev/null | head -n 1 || true)"
fi
row "Wayland:" "${WAYLAND_DISPLAY:-none} / NIRI_SOCKET=${NIRI_SOCKET:-none}"
if have niri && have jq && [ -n "${NIRI_SOCKET:-}" ]; then
  outs="$(niri msg --json outputs 2>/dev/null | jq -r '
    to_entries[]
    | .key as $name | .value as $o | ($o.current_mode) as $m
    | if $m == null then "\($name): off"
      else ($o.modes[$m]) as $md
      | "\($name): \($md.width)x\($md.height)@\(($md.refresh_rate / 1000) | floor) Hz)"
      end
  ' 2>/dev/null | paste -sd ';' - || true)"
  if [ -n "$outs" ]; then
    row "Display:" "${outs//; /; }"
  fi
  win="$(niri msg --json windows 2>/dev/null | jq -r '
    [.[] | select(.is_focused)][0]
    | if . == null then "" else "\(.app_id // "?") / \(.title // "")" end
  ' 2>/dev/null | tr '\n' ' ' | cut -c1-100 || true)"
  if [ -n "$win" ]; then
    row "Focused window:" "$win"
  fi
fi
printf '\n'
