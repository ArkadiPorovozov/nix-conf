
set -euo pipefail

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

INSTALLER_BUILD="2026-12-22.35"

DEST="${DEST:-$HOME/nixos-config}"
SRC="${FLAKE_SRC:-}"
SRC_TEMP=0

cleanup_src() {
  clear_line_hard
  if [ "$SRC_TEMP" -eq 1 ] && [ -n "${SRC:-}" ]; then
    rm -rf "$SRC"
  fi
}
trap cleanup_src EXIT

EXTRAS_STATE="$HOME/.config/nixos-config/extras"
EXTRAS="${EXTRAS:-}"
case "$EXTRAS" in
  1|yes|true|on)
    EXTRAS=1
    ;;
  0|no|false|off)
    EXTRAS=0
    ;;
  *)
    if [ -f "$EXTRAS_STATE" ]; then EXTRAS=1; else EXTRAS=0; fi
    ;;
esac

HOST="${HOST:-}"
if [ -z "$HOST" ]; then
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --quiet; then
    HOST="vm"
  else
    HOST="nixos"
  fi
fi
case "$HOST" in
  *-extras) EXTRAS=1 ;;
esac
if [ "$EXTRAS" = 1 ]; then
  case "$HOST" in
    *-extras) ;;
    *) HOST="$HOST-extras" ;;
  esac
fi

fmt_line() {
  local type="$1" msg="$2" res="${3:-}" color
  case "$type" in
    ALERT) color='\033[1;33m' ;;
    WARN)  color='\033[1;35m' ;;
    ERROR) color='\033[1;31m' ;;
    OK)    color='\033[1;32m' ;;
    *)     color='\033[1;36m' ;;
  esac
  if [ -n "$res" ]; then
    printf "${color}[%-5s]\033[0m %s \033[2m:: %s\033[0m" "$type" "$msg" "$res"
  else
    printf "${color}[%-5s]\033[0m %s" "$type" "$msg"
  fi
}

STATUS_ACTIVE=0

clear_line_hard() {
  if [ -t 1 ]; then printf '\r\033[2K'; fi
  STATUS_ACTIVE=0
}

status() {
  if [ -t 1 ]; then
    printf '\r\033[2K'
    fmt_line "$@"
    STATUS_ACTIVE=1
  else
    fmt_line "$@"
    printf '\n'
  fi
}

say() {
  clear_line_hard
  fmt_line "$@"
  printf '\n'
}
die() { clear_line_hard; printf '\033[1;31m[%-5s]\033[0m %s \033[2m:: %s\033[0m\n' ERROR "$*" ABORTED >&2; exit 1; }

NIX_CONF="experimental-features = nix-command flakes
connect-timeout = 30
stalled-download-timeout = 300
download-attempts = 3"
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-300}"

MEM_MB="$(awk '/^MemTotal:/ { printf \"%.0f\", $2 / 1024 }' /proc/meminfo 2>/dev/null || printf '0')"
MEM_MB="${MEM_MB:-0}"
BUILD_THROTTLE=""
if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 4096 ]; then
  if [ "$MEM_MB" -lt 2048 ]; then
    NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 1"
    BUILD_THROTTLE="RAM ${MEM_MB} MiB: building with 1 thread"
  else
    NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 2"
    BUILD_THROTTLE="RAM ${MEM_MB} MiB: building with 1 job / 2 threads"
  fi
fi

net_rx() {
  awk '/:/ && $1 != "lo:" { s += $2 } END { printf "%.0f", s + 0 }' /proc/net/dev 2>/dev/null || printf '0'
}

expected_mb() {
  tr '\r' '\n' <"$1" 2>/dev/null \
    | grep -oE 'will be fetched \([0-9.]+ MiB download' \
    | sort -u \
    | awk -F'[() ]+' '{ s += $4 } END { printf "%.0f", s + 0 }' 2>/dev/null || printf '0'
}

print_progress() {
  local label="$1" log="$2" rx0="$3" start="$4"
  local el last rx_now done_mb total_mb progress
  el=$((SECONDS - start))
  last="$(tr '\r' '\n' <"$log" 2>/dev/null \
    | grep -E '(downloading|copying path|building |unpacking|evaluating|fetching)' \
    | tail -n 1 | cut -c1-64 || true)"
  rx_now="$(net_rx)"
  done_mb=$(((rx_now - rx0) / 1048576))
  [ "$done_mb" -ge 0 ] || done_mb=0
  total_mb="$(expected_mb "$log")"
  progress=""
  if [ "${total_mb:-0}" -gt 0 ]; then
    progress=" · $done_mb/$total_mb MB"
  elif [ "$done_mb" -gt 0 ]; then
    progress=" · $done_mb MB"
  fi
  status INFO "$label ($((el / 60))m $((el % 60))s$progress)" "${last:-WORKING}"
}

run_step() {
  local quiet=0
  if [ "${1:-}" = "--quiet" ]; then quiet=1; shift; fi
  local label="$1"
  shift
  local log donef pid start rc tick rx0
  log="$(mktemp)"
  LAST_STEP_LOG="$log"
  donef="$log.done"
  ( "$@" >"$log" 2>&1; printf '%s\n' "$?" >"$donef" ) &
  pid=$!
  start="$SECONDS"
  rx0="$(net_rx)"
  tick=0
  while [ ! -s "$donef" ]; do
    sleep 1
    tick=$((tick + 1))
    if [ -s "$donef" ]; then break; fi
    if [ $((tick % 5)) -eq 0 ]; then
      print_progress "$label" "$log" "$rx0" "$start"
    fi
  done
  wait "$pid" 2>/dev/null || true
  clear_line_hard
  rc="$(cat "$donef" 2>/dev/null || echo 1)"
  rm -f "$donef"
  if [ "${rc:-1}" -ne 0 ]; then
    if [ "$quiet" -eq 0 ]; then
      say ERROR "$label" "FAILED, LOG: $log"
      tr '\r' '\n' <"$log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 15 | sed 's/^/    /' || true
    fi
    return "${rc:-1}"
  fi
  rm -f "$log"
  return 0
}

[ "$(id -u)" -ne 0 ] || die "Run as a regular user, not via sudo."

NO_UPDATE="${NO_UPDATE:-0}"
for arg in "$@"; do
  case "$arg" in
    --no-update|--no-check|--current) NO_UPDATE=1 ;;
  esac
done

REV_STATE="$HOME/.config/nixos-config/revision"
REMOTE_REV="${REMOTE_REV:-}"
REV_TMP=""
REV_PID=""
if [ "$NO_UPDATE" != 1 ] && [ -z "$REMOTE_REV" ] && command -v git >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  REV_TMP="$(mktemp)"
  ( timeout 5 git ls-remote "https://github.com/$REPO.git" "refs/heads/$BRANCH" 2>/dev/null \
      | awk 'NR==1 { print $1 }' >"$REV_TMP" ) &
  REV_PID=$!
fi

say INFO "Installing configuration (build $INSTALLER_BUILD)" "STARTED"

if [ -z "$SRC" ]; then
  command -v curl >/dev/null || die "curl not found"
  command -v tar >/dev/null || die "tar not found"
  SRC="$(mktemp -d)"
  SRC_TEMP=1
  if [ -n "${REMOTE_REV:-}" ]; then
    SRC_REF="$REMOTE_REV"
    SRC_LABEL="$REPO@${REMOTE_REV:0:7}"
  else
    SRC_REF="refs/heads/$BRANCH"
    SRC_LABEL="$REPO@$BRANCH"
  fi
  say INFO "Source: $SRC_LABEL" "REMOTE"
  fetched=0
  archive="$(mktemp)"
  for url in \
    "https://codeload.github.com/$REPO/tar.gz/$SRC_REF" \
    "https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://ghproxy.net/https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://gh-proxy.com/https://github.com/$REPO/archive/$SRC_REF.tar.gz"
  do
    say INFO "Downloading $SRC_LABEL: $url"
    rm -rf "$SRC"
    mkdir -p "$SRC"
    if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 \
         --connect-timeout 15 --max-time 1800 \
         --speed-time 60 --speed-limit 128 "$url" -o "$archive" \
       && tar -xz -f "$archive" -C "$SRC" --strip-components=1 2>/dev/null; then
      fetched=1
      break
    fi
  done
  rm -f "$archive"
  [ "$fetched" -eq 1 ] || die "Archive unavailable. Check network or run: git clone https://github.com/$REPO \"\$DEST\""
fi

[ -f "$SRC/flake.nix" ] || die "flake.nix not found in $SRC"

if [ "$SRC" != "$DEST" ]; then
  say INFO "Copying configuration to $DEST" "CONFIRMED"
  LOCK_BAK=""
  if [ -f "$DEST/flake.lock" ]; then
    LOCK_BAK="$(mktemp)"
    cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || sudo cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || LOCK_BAK=""
  fi
  if [ -e "$DEST" ] && ! rm -rf "$DEST" 2>/dev/null; then
    say ALERT "Old copy contains root-owned files" "SUDO CLEANUP"
    sudo rm -rf "$DEST"
  fi
  mkdir -p "$DEST"
  cp -a "$SRC"/. "$DEST"/
  if [ -n "${LOCK_BAK:-}" ] && [ ! -f "$DEST/flake.lock" ]; then
    cp "$LOCK_BAK" "$DEST/flake.lock"
  fi
  if [ -n "${LOCK_BAK:-}" ]; then
    rm -f "$LOCK_BAK"
  fi
  chmod -R u+w "$DEST"
  rm -rf "$DEST/.git"
fi

if [ -z "${REMOTE_REV:-}" ] && [ -n "${REV_TMP:-}" ]; then
  if [ -n "${REV_PID:-}" ]; then wait "$REV_PID" 2>/dev/null || true; fi
  REMOTE_REV="$(head -n1 "$REV_TMP" 2>/dev/null | tr -d '[:space:]' || true)"
  rm -f "$REV_TMP"
fi

HW="$DEST/hosts/nixos/hardware-configuration.nix"

if [ -f /etc/nixos/hardware-configuration.nix ]; then
  say INFO "Copying /etc/nixos/hardware-configuration.nix" "FOUND"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  say ALERT "/etc/nixos/hardware-configuration.nix not found" "GENERATED"
  sudo nixos-generate-config --show-hardware-config > "$HW"
fi

DATA="$DEST/hosts/nixos/data.nix"
DATA_DEVICE="${DATA_DEVICE:-}"
DATA_MOUNT="${DATA_MOUNT:-/mnt/d}"
NO_DATA="${NO_DATA:-0}"
DATA_DEV=""
DATA_UUID=""
DATA_SIZE=0
case "$NO_DATA" in
  1|yes|true|on) DATA_DISABLED=1 ;;
  *) DATA_DISABLED=0 ;;
esac

if [ "$DATA_DISABLED" = 1 ]; then
  say INFO "Shared NTFS automount disabled (NO_DATA)" "SKIP"
else
  if [ -n "$DATA_DEVICE" ]; then
    if [ -b "$DATA_DEVICE" ]; then
      line="$(lsblk -Pnb -o NAME,FSTYPE,UUID,SIZE "$DATA_DEVICE" 2>/dev/null | head -n1 || true)"
      unset NAME FSTYPE UUID SIZE
      if [ -n "$line" ]; then eval "$line"; fi
      case "${FSTYPE:-}" in
        ntfs|ntfs3)
          DATA_DEV="$DATA_DEVICE"
          DATA_UUID="${UUID:-}"
          DATA_SIZE="${SIZE:-0}"
          ;;
        *)
          say WARN "DATA_DEVICE=$DATA_DEVICE is not NTFS (${FSTYPE:-?})" "IGNORED"
          ;;
      esac
    else
      say WARN "DATA_DEVICE=$DATA_DEVICE is not a block device" "IGNORED"
    fi
  else
    while IFS= read -r line; do
      unset NAME FSTYPE UUID SIZE TYPE
      eval "$line" 2>/dev/null || continue
      [ "${TYPE:-}" = "part" ] || continue
      case "${FSTYPE:-}" in ntfs|ntfs3) ;; *) continue ;; esac
      size="${SIZE:-0}"
      if [ "$size" -ge 161061273600 ] && [ "$size" -gt "$DATA_SIZE" ]; then
        DATA_DEV="${NAME:-}"
        DATA_UUID="${UUID:-}"
        DATA_SIZE="$size"
      fi
    done < <(lsblk -Pnb -o NAME,FSTYPE,UUID,SIZE,TYPE 2>/dev/null || true)
  fi

  if [ -n "$DATA_DEV" ] && [ -n "$DATA_UUID" ]; then
    DATA_GIB=$((DATA_SIZE / 1073741824))
    if grep -qF "$DATA_UUID" "$HW" 2>/dev/null || grep -qF "\"$DATA_MOUNT\"" "$HW" 2>/dev/null; then
      say INFO "NTFS $DATA_DEV already defined in hardware-configuration.nix" "SKIP"
    else
      DATA_UID="$(id -u eblan 2>/dev/null || id -u)"
      DATA_GID="$(id -g eblan 2>/dev/null || id -g)"
      cat > "$DATA" <<EOF
{ ... }:
{
  fileSystems."$DATA_MOUNT" = {
    device = "/dev/disk/by-uuid/$DATA_UUID";
    fsType = "ntfs3";
    options = [
      "uid=$DATA_UID"
      "gid=$DATA_GID"
      "umask=022"
      "noatime"
      "nofail"
      "x-systemd.device-timeout=15s"
    ];
  };
}
EOF
      say OK "Shared NTFS $DATA_DEV (${DATA_GIB} GiB) -> $DATA_MOUNT" "MOUNTED"
    fi
  elif [ -n "$DATA_DEV" ]; then
    say WARN "NTFS $DATA_DEV has no UUID - skipping" "SKIP"
  else
    say INFO "No shared NTFS partition >= 150 GiB found" "SKIP"
  fi
fi

BOOT="$DEST/hosts/nixos/boot.nix"

if [ ! -d /sys/firmware/efi ]; then
  ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
  ROOT_DISK=""
  if [ -n "$ROOT_SRC" ]; then
    ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)"
  fi
  [ -n "$ROOT_DISK" ] || ROOT_DISK="sda"
  say INFO "BIOS: GRUB on /dev/$ROOT_DISK" "CONFIGURED"
  cat > "$BOOT" <<EOF
{ ... }:
{
  boot.loader.grub = {
    enable = true;
    device = "/dev/$ROOT_DISK";
    useOSProber = true;
  };
}
EOF
elif [ "$(findmnt -no FSTYPE /boot 2>/dev/null || true)" = "vfat" ]; then
  BOOT_SIZE_KB="$(df -Pk /boot 2>/dev/null | awk 'NR==2 {print $2}' || true)"
  WIN_NOTE=""
  if [ -d /boot/EFI/Microsoft/Boot ]; then
    WIN_NOTE="; Windows Boot Manager on the same ESP - will appear in systemd-boot menu"
  fi
  if [ -n "${BOOT_SIZE_KB:-}" ] && [ "$BOOT_SIZE_KB" -lt 524288 ]; then
    say ALERT "ESP at /boot is only $((BOOT_SIZE_KB / 1024)) MiB - NixOS kernels may not fit" "USE /boot/efi"
    say WARN "For dual-boot, mount the Windows ESP at /boot/efi and rerun installer (GRUB will be used)" "RECOMMENDED"
    say INFO "UEFI: ESP mounted at /boot, installing systemd-boot (2-generation limit)$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ lib, ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = lib.mkForce 2;
}
EOF
  else
    say INFO "UEFI: ESP mounted at /boot, installing systemd-boot$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
EOF
  fi
elif [ "$(findmnt -no FSTYPE /boot/efi 2>/dev/null || true)" = "vfat" ]; then
  say INFO "UEFI: ESP at /boot/efi, installing GRUB (Windows detected via os-prober)" "CONFIGURED"
  cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.efi.efiSysMountPoint = "/boot/efi";
  boot.loader.grub = {
    enable = true;
    device = "nodev";
    efiSupport = true;
    efiInstallAsRemovable = false;
    useOSProber = true;
  };
}
EOF
else
  die "UEFI: ESP (vfat) is mounted at neither /boot nor /boot/efi. Mount the Windows ESP at /boot/efi (without formatting) and rerun the installer."
fi

if [ -d "$DEST/.git" ]; then
  say INFO "Indexing changes for flake" "CONFIRMED"
  git -C "$DEST" add -A
fi

say INFO "Requesting privileges" "SUDO"
sudo -v

if command -v home-manager >/dev/null 2>&1; then
  say INFO "Deleting home-manager generations older than 7 days" "GC"
  home-manager expire-generations "-7 days" >/dev/null 2>&1 || true
fi

say INFO "GC deferred until successful build" "SKIP"
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 2097152 ]; then
  say ALERT "Critically low disk space (~$((AVAIL_KB / 1024)) MiB)" "NO GC BEFORE BUILD"
  die "Free up space manually (e.g. sudo nix-collect-garbage --delete-older-than 3d) and rerun; automatic GC before a successful build is disabled."
fi

LAST_STEP_LOG=""

lock_is_stale() {
  [ -n "${LAST_STEP_LOG:-}" ] && [ -f "$LAST_STEP_LOG" ] \
    && grep -qi "mismatch in field 'narhash'" "$LAST_STEP_LOG"
}

stale_input() {
  local repo base cand
  repo="$(tr -d '\r' <"${LAST_STEP_LOG:-/dev/null}" 2>/dev/null \
    | sed -nE 's#.*codeload\.github\.com/([^/]+/[^/]+)/tar\.gz.*#\1#p' | head -n1)"
  [ -n "$repo" ] || return 1
  case "$repo" in
    nix-systems/*) cand="spicetify-nix/systems" ;;
    *) cand="${repo#*/}" ;;
  esac
  printf '%s\n' "$cand"
}

refresh_lock() {
  local input=""
  sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true
  input="$(stale_input || true)"
  if [ -n "$input" ] && run_step "Updating input $input" \
       env NIX_CONFIG="$NIX_CONF" nix flake update "$input" --flake "$DEST"; then
    say OK "flake.lock updated: $input" "DONE"
    return 0
  fi
  say ALERT "Targeted update failed" "REFRESH ALL"
  run_step "Updating flake.lock" \
    env NIX_CONFIG="$NIX_CONF" nix flake update --flake "$DEST" || return 1
  say OK "flake.lock updated" "DONE"
}

step_with_lock_heal() {
  local quietfail=0
  if [ "${1:-}" = "--quiet-fail" ]; then quietfail=1; shift; fi
  local label="$1"
  shift
  local attempt=0
  while :; do
    if run_step --quiet "$label" "$@"; then
      return 0
    fi
    if lock_is_stale && [ "$attempt" -lt 4 ]; then
      attempt=$((attempt + 1))
      refresh_lock || return 1
      continue
    fi
    if [ "$quietfail" -eq 0 ]; then
      say ERROR "$label" "FAILED"
      tr '\r' '\n' <"${LAST_STEP_LOG:-/dev/null}" 2>/dev/null \
        | grep -v '^[[:space:]]*$' | tail -n 12 | sed 's/^/    /' || true
    fi
    return 1
  done
}

say INFO "Fetching flake inputs" "STARTED"
if step_with_lock_heal "Fetching flake inputs" \
     env NIX_CONFIG="$NIX_CONF" nix flake archive "$DEST"; then
  say OK "Flake inputs ready" "DONE"
else
  say WARN "Failed to fetch flake inputs" "CONTINUE"
fi

say INFO "Prefetching system dependencies" "STARTED"
if step_with_lock_heal --quiet-fail "Prefetching system dependencies" \
     env NIX_CONFIG="$NIX_CONF" \
     nix build --no-link --option max-jobs 0 \
     "$DEST#nixosConfigurations.$HOST.config.system.build.toplevel"; then
  say OK "System dependencies fetched from cache" "DONE"
else
  say INFO "Only local components left to build" "EXPECTED"
fi

rm -f "$HOME/.config/user-dirs.dirs.bak" "$HOME/.config/user-dirs.conf.bak" 2>/dev/null || true

say INFO "Building and switching system (profile: $HOST)" "STARTED"
sudo -v
REBUILD_LOG="$(mktemp)"

rebuild_system() {
  local rx0 start watcher rc
  sudo -v 2>/dev/null || true
  : >"$REBUILD_LOG"
  rx0="$(net_rx)"
  start="$SECONDS"
  (
    last_size=0
    last_rx="$rx0"
    last_chg="$start"
    warned=0
    while :; do
      sleep 5
      now="$SECONDS"
      size="$(wc -c <"$REBUILD_LOG" 2>/dev/null || printf '0')"
      rx="$(net_rx)"
      if [ "$size" -gt "$last_size" ] || [ "$rx" -gt "$last_rx" ]; then
        last_size="$size"
        last_rx="$rx"
        last_chg="$now"
      fi
      print_progress "Building system" "$REBUILD_LOG" "$rx0" "$start"
      if [ $((now - last_chg)) -ge "$DOWNLOAD_TIMEOUT" ] && [ "$warned" -eq 0 ]; then
        lastline="$(tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
          | grep -E '(downloading|copying path|fetching|unpacking)' \
          | tail -n 1 | cut -c1-80 || true)"
        if [ -n "$lastline" ]; then
          clear_line_hard
          say ALERT "No download progress for ${DOWNLOAD_TIMEOUT}s: $lastline" "TIMEOUT"
          sudo -n pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
          pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
          warned=1
        fi
      fi
    done
  ) &
  watcher=$!
  sudo env NIX_CONFIG="$NIX_CONF" \
    nixos-rebuild switch --flake "$DEST#$HOST" 2>&1 \
    | while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        clear_line_hard
        printf '%s\n' "$line"
        printf '%s\n' "$line" >>"$REBUILD_LOG"
      done
  rc="${PIPESTATUS[0]}"
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  clear_line_hard
  return "$rc"
}

ATTEMPT_DB="$(mktemp)"
SKIP_FILE="$DEST/hosts/nixos/skip-packages.nix"
MAX_PKG_ATTEMPTS="${MAX_PKG_ATTEMPTS:-10}"
SKIP_LIST=()
PERM_SKIPPED=()

write_skip_list() {
  {
    printf '# Generated by install.sh: packages skipped after repeated failures.\n'
    printf '['
    for s in "$@"; do printf ' "%s"' "$s"; done
    printf ' ]\n'
  } >"$SKIP_FILE"
}

failed_all_names() {
  tr '\r' '\n' <"$1" 2>/dev/null | awk '
    /Cannot build/ && /\/nix\/store\// {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n; next
    }
    /builder for/ && /\/nix\/store\// && /failed/ {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n
    }
  ' | sort -u
}

failed_leaf_names() {
  tr '\r' '\n' <"$1" 2>/dev/null | awk '
    /Cannot build/ && /\/nix\/store\// {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); pending=n; next
    }
    /Reason:/ {
      if (pending != "" && index($0, "dependency failed") == 0) print pending
      pending=""; next
    }
    /builder for/ && /\/nix\/store\// && /failed/ {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n
    }
  ' | sort -u
}

attempt_get() {
  awk -F'\t' -v n="$1" '$1 == n { print $2; exit }' "$ATTEMPT_DB" 2>/dev/null || true
}

attempt_set() {
  {
    awk -F'\t' -v n="$1" '$1 != n' "$ATTEMPT_DB" 2>/dev/null || true
    printf '%s\t%s\n' "$1" "$2"
  } >"$ATTEMPT_DB.tmp" && mv "$ATTEMPT_DB.tmp" "$ATTEMPT_DB"
}

is_skipped_pkg() {
  local s
  for s in "${SKIP_LIST[@]}"; do
    [ "$s" = "$1" ] && return 0
  done
  return 1
}

add_skipped_pkg() {
  if ! is_skipped_pkg "$1"; then
    SKIP_LIST+=("$1")
    write_skip_list "${SKIP_LIST[@]}"
  fi
}

write_skip_list

BUILD_DONE=0
while [ "$BUILD_DONE" -eq 0 ]; do
  if rebuild_system; then
    BUILD_DONE=1
    break
  fi
  LAST_STEP_LOG="$REBUILD_LOG"
  if lock_is_stale; then
    say INFO "flake.lock is stale, refreshing input" "HEAL"
    if refresh_lock && rebuild_system; then
      BUILD_DONE=1
      break
    fi
    LAST_STEP_LOG="$REBUILD_LOG"
  fi

  clobbered="$(tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
    | sed -nE "s#.*Existing file '([^']+)' would be clobbered.*#\1#p" \
    | head -n1 || true)"
  if [ -n "$clobbered" ]; then
    case "$clobbered" in
      "$HOME"/*.bak)
        say WARN "Removing stale backup $clobbered and retrying" "CLEANUP"
        rm -f "$clobbered" 2>/dev/null || true
        if [ ! -e "$clobbered" ]; then
          continue
        fi
        ;;
    esac
  fi

  mapfile -t failed_leaf < <(failed_leaf_names "$REBUILD_LOG")
  mapfile -t failed_all < <(failed_all_names "$REBUILD_LOG")
  if [ "${#failed_leaf[@]}" -eq 0 ]; then
    if [ "${#failed_all[@]}" -gt 0 ]; then
      failed_leaf=("${failed_all[@]}")
    else
      failed_leaf=("system-build")
    fi
  fi

  fatal_reason=""
  for pkg in "${failed_leaf[@]}"; do
    if [ "$pkg" = "system-build" ]; then
      cnt="$(attempt_get "$pkg")"
      cnt=$(( ${cnt:-0} + 1 ))
      attempt_set "$pkg" "$cnt"
      say WARN "Build failed without a package name (attempt $cnt/$MAX_PKG_ATTEMPTS)" "RETRY"
      if [ "$cnt" -ge "$MAX_PKG_ATTEMPTS" ]; then
        fatal_reason="build failed $cnt times without a clear package name"
      fi
      continue
    fi

    if is_skipped_pkg "$pkg"; then
      new_skip=0
      for s in "${failed_all[@]}"; do
        if [ -n "$s" ] && ! is_skipped_pkg "$s"; then
          add_skipped_pkg "$s"
          new_skip=1
        fi
      done
      if [ "$new_skip" -eq 0 ]; then
        fatal_reason="package $pkg still fails after being skipped (dependency or not in package lists)"
      fi
      continue
    fi

    cnt="$(attempt_get "$pkg")"
    cnt=$(( ${cnt:-0} + 1 ))
    attempt_set "$pkg" "$cnt"
    if [ "$cnt" -ge "$MAX_PKG_ATTEMPTS" ]; then
      say ALERT "Package $pkg failed $cnt times, skipping it for now" "SKIP"
      for s in "${failed_all[@]}"; do
        if [ -n "$s" ]; then
          add_skipped_pkg "$s"
        fi
      done
      add_skipped_pkg "$pkg"
    else
      say WARN "Package $pkg failed (attempt $cnt/$MAX_PKG_ATTEMPTS), retrying" "RETRY"
    fi
  done

  if [ -n "$fatal_reason" ]; then
    tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
      | grep -v '^[[:space:]]*$' | tail -n 15 | sed 's/^/    /' || true
    say ALERT "Install aborted: $fatal_reason" "SUMMARY"
    die "nixos-rebuild failed: $fatal_reason"
  fi
  sleep 2
done

if [ "${#SKIP_LIST[@]}" -gt 0 ]; then
  say INFO "System built without: ${SKIP_LIST[*]}" "SKIPPED"
  say INFO "Retrying skipped packages at the end" "RETRY"
  retry_list=("${SKIP_LIST[@]}")
  SKIP_LIST=()
  write_skip_list
  if rebuild_system; then
    say OK "Skipped packages installed on retry: ${retry_list[*]}" "INSTALLED"
  else
    LAST_STEP_LOG="$REBUILD_LOG"
    perfail="$(failed_leaf_names "$REBUILD_LOG" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    say WARN "Retry failed${perfail:+ ($perfail)}; permanently skipping: ${retry_list[*]}" "SKIPPED"
    SKIP_LIST=("${retry_list[@]}")
    write_skip_list "${SKIP_LIST[@]}"
    rebuild_system || die "nixos-rebuild failed without skipped packages"
    PERM_SKIPPED=("${retry_list[@]}")
  fi
fi

if [ "${#PERM_SKIPPED[@]}" -gt 0 ]; then
  say ALERT "Skipped packages (failed again at end): ${PERM_SKIPPED[*]}" "SUMMARY"
  say INFO "They stay disabled in hosts/nixos/skip-packages.nix; next install retries them" "NOTE"
fi

say OK "System switched" "SUCCESSFUL"

mkdir -p "$(dirname "$EXTRAS_STATE")"
if [ "$EXTRAS" = 1 ]; then
  printf 'extras\n' >"$EXTRAS_STATE"
  say OK "Optional apps enabled (Steam, Discord, PineconeMC, LuaTools, VSCord)" "ENABLED"
else
  rm -f "$EXTRAS_STATE"
fi
mkdir -p "$(dirname "$REV_STATE")"
printf '%s\n' "$INSTALLER_BUILD" >"$HOME/.config/nixos-config/build"
if [ -n "${REMOTE_REV:-}" ]; then
  printf '%s\n' "$REMOTE_REV" >"$REV_STATE"
fi

sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

rm -rf "$HOME/.local/share/icons/Pixel" \
       "$HOME/.local/share/icons/Pixel.new" \
       "$HOME/.local/share/icons/Pixel.old"
if command -v gsettings >/dev/null 2>&1; then
  gsettings set org.gnome.desktop.interface icon-theme "Chicago95" >/dev/null 2>&1 || true
fi

pkill -x mpvpaper 2>/dev/null || true

NOCTALIA_STATE="$HOME/.local/state/noctalia/settings.toml"
NOCTALIA_MARK="$HOME/.local/state/nixos-config/noctalia-reset-v9"
if [ -f "$NOCTALIA_STATE" ] && [ ! -f "$NOCTALIA_MARK" ]; then
  say ALERT "Resetting Noctalia settings" "BACKUP: $NOCTALIA_STATE.bak"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

if [ -f "$NOCTALIA_STATE" ]; then
  if grep -Eq '^[[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=[[:space:]]*([1-9]|[0-9]*\.0*[1-9])' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Noctalia corner radii zeroed" "DONE"
    sed -i -E 's/^([[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=)[[:space:]]*[0-9.]+/\1 0.0/' "$NOCTALIA_STATE" 2>/dev/null || true
  fi
  sed -i -E '/^[[:space:]]*(control_center_position|control_center_placement|open_near_click_control_center|font_family)[[:space:]]*=/d' "$NOCTALIA_STATE" 2>/dev/null || true

  if grep -Eq '^\[widget\.launcher(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing old Start button from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[widget\.launcher(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  if grep -Eq '^\[dock(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing dock settings from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[dock(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  if grep -Eq '^\[widget\.taskbar\]' "$NOCTALIA_STATE" 2>/dev/null; then
    awk '
      /^\[/ { in_taskbar = ($0 ~ /^\[widget\.taskbar\]/) }
      in_taskbar && /^[[:space:]]*pinned[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi
fi

if [ -n "${WAYLAND_DISPLAY:-}" ]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat noctalia.service >/dev/null 2>&1; then
    say INFO "Restarting Noctalia (systemd)" "RESTART"
    systemctl --user stop noctalia.service >/dev/null 2>&1 || true
    pkill -x noctalia 2>/dev/null || true
    pkill -f '/bin/noctalia' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/noctalia' >/dev/null 2>&1 || break
      sleep 1
    done
    systemctl --user reset-failed noctalia.service >/dev/null 2>&1 || true
    systemctl --user start noctalia.service >/dev/null 2>&1 || true
  elif command -v noctalia >/dev/null 2>&1 \
       && { pgrep -x noctalia >/dev/null 2>&1 || pgrep -f '/bin/noctalia' >/dev/null 2>&1; }; then
    say INFO "Restarting Noctalia" "RESTART"
    pkill -x noctalia 2>/dev/null || true
    pkill -f '/bin/noctalia' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/noctalia' >/dev/null 2>&1 || break
      sleep 1
    done
    setsid noctalia >/dev/null 2>&1 < /dev/null &
  fi

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat caja-desktop.service >/dev/null 2>&1; then
    systemctl --user stop caja-desktop.service >/dev/null 2>&1 || true
    systemctl --user disable caja-desktop.service >/dev/null 2>&1 || true
  fi
  pkill -f '/bin/caja --desktop' 2>/dev/null || true

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat dicons.service >/dev/null 2>&1; then
    say INFO "Restarting dicons (systemd)" "RESTART"
    systemctl --user stop dicons.service >/dev/null 2>&1 || true
    pkill -x dicons 2>/dev/null || true
    pkill -f '/bin/dicons' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/dicons' >/dev/null 2>&1 || break
      sleep 1
    done
    systemctl --user reset-failed dicons.service >/dev/null 2>&1 || true
    systemctl --user start dicons.service >/dev/null 2>&1 || true
  elif command -v dicons >/dev/null 2>&1 \
       && ! pgrep -f '/bin/dicons' >/dev/null 2>&1; then
    say INFO "Starting dicons" "START"
    setsid dicons >/dev/null 2>&1 < /dev/null &
  fi
fi

if pgrep -x desktop-icons >/dev/null 2>&1; then
  say INFO "Stopping old desktop-icons" "STOP"
  pkill -x desktop-icons 2>/dev/null || true
fi

if command -v home-manager >/dev/null 2>&1; then
  say INFO "Deleting old home-manager generations" "GC"
  home-manager expire-generations "-3 days" >/dev/null 2>&1 || true
fi
say INFO "Deleting old NixOS generations" "GC"
sudo nix-collect-garbage --delete-older-than 3d >/dev/null 2>&1 || true
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 6291456 ]; then
  say ALERT "Low disk space after build" "FULL GC"
  sudo nix-collect-garbage -d >/dev/null 2>&1 || true
  sudo nix store gc >/dev/null 2>&1 || true
fi

say OK "Installation complete: $DEST" "SUCCESSFUL"
if [ -n "${BUILD_THROTTLE:-}" ]; then
  say INFO "$BUILD_THROTTLE" "DONE"
fi
if [ "$EXTRAS" = 1 ]; then
  say INFO "Steam: launch once, then install LuaTools with luatools-moon-setup" "OPTIONAL"
fi

if [ -t 0 ] && [ -t 1 ]; then
  AUTO_RELOGIN_TIMEOUT="${AUTO_RELOGIN_TIMEOUT:-20}"
  case "$AUTO_RELOGIN_TIMEOUT" in
    ''|*[!0-9]*) AUTO_RELOGIN_TIMEOUT=20 ;;
  esac
  FINAL_DEFAULT=3
  if [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ] \
     || [ "${XDG_SESSION_TYPE:-}" = "wayland" ] \
     || [ "${XDG_SESSION_TYPE:-}" = "x11" ]; then
    FINAL_DEFAULT=2
  fi

  while :; do
    printf '\n'
    if [ "$FINAL_DEFAULT" = 2 ] && [ "$AUTO_RELOGIN_TIMEOUT" -gt 0 ]; then
      say INFO "Completion: 1 - reboot, 2 - relogin, 3 - do nothing (auto-relogin in ${AUTO_RELOGIN_TIMEOUT}s)" "SELECT"
      printf '  Choice [1/2/3] (Enter = relogin): '
    else
      say INFO "Completion: 1 - reboot, 2 - relogin (exit to login screen), 3 - do nothing" "SELECT"
      printf '  Choice [1/2/3]: '
    fi

    action=""
    timed_out=0
    if [ "$FINAL_DEFAULT" = 2 ] && [ "$AUTO_RELOGIN_TIMEOUT" -gt 0 ]; then
      if ! IFS= read -r -t "$AUTO_RELOGIN_TIMEOUT" action; then
        timed_out=1
      fi
    elif ! IFS= read -r action; then
      action=3
    fi

    if [ "$timed_out" -eq 1 ]; then
      printf '\n'
      say INFO "No choice in ${AUTO_RELOGIN_TIMEOUT}s - automatic relogin" "TIMEOUT"
      action=2
    else
      action="${action:-$FINAL_DEFAULT}"
    fi

    case "$action" in
      1|r|R|reboot|REBOOT)
        say OK "Rebooting system" "REBOOT"
        sudo systemctl reboot
        exit 0
        ;;
      2|l|L|relogin|RELOGIN|logout)
        say OK "Logging out (relogin)" "RELOGIN"
        loginctl terminate-user "$(id -un)"
        exit 0
        ;;
      3|n|N|none|NONE|"")
        say OK "Skipped reboot and relogin" "SKIPPED"
        exit 0
        ;;
      *)
        say WARN "Unknown choice: $action" "RETRY"
        ;;
    esac
  done
else
  say INFO "Relogin or reboot may be required after kernel, bootloader, or session variable changes" "OPTIONAL"
fi

# WIN98_INSTALLER_EOF
