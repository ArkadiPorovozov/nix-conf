#!/usr/bin/env bash
# Root boot/update/watchdog service for the shared Windows NTFS disk D:.
# Finds the NTFS partition by saved UUID/PARTUUID or by label (Cyrillic/ASCII,
# decoded \xHH), mounts it read-write at /mnt/d for eblan, and never leaves it
# mounted read-only or half-working. Runs as systemd oneshot
# (mount-d-nixos.service / mount-d-watchdog.service) from NixOS.
set -u

MOUNT_D="${MOUNT_D:-/mnt/d}"
USER_NAME="${MOUNT_D_USER:-eblan}"
QUIET="${MOUNT_D_QUIET:-0}"
WAIT_SECS="${MOUNT_D_WAIT_SECS:-30}"
STATE_DIR="${MOUNT_D_STATE_DIR:-/var/lib/mount-d-nixos}"
IDENTITY_FILE="$STATE_DIR/d-identity"
DEV=""

log() { [ "$QUIET" = 1 ] || printf 'mount-d-nixos: %s\n' "$*"; }
warn() { printf 'mount-d-nixos: warning: %s\n' "$*" >&2; }

blk_field() {
  printf '%s\n' "$1" | sed -n "s/.*$2=\"\\([^\"]*\\)\".*/\\1/p"
}

decode_escapes() {
  case "$1" in
    *\\x*) printf '%b' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

device_label() {
  local dev="$1" out=""
  out="$(blkid -o value -s LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  if [ -z "$out" ]; then
    out="$(lsblk -nro LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  fi
  decode_escapes "$out" | tr -d '\r'
}

is_d_label() {
  local l norm
  l="$(printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  norm="$(printf '%s' "$l" | sed 's/[[:space:]_-][[:space:]_-]*/ /g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
  case "$norm" in
    "Новый том"|"новый том"|"НОВЫЙ ТОМ"|"Новый Том"|"новый Том"|\
    "New Volume"|"new volume"|"NEW VOLUME"|"New volume"|"new Volume"|\
    *"Новый том"*|*"новый том"*|*"НОВЫЙ ТОМ"*|\
    *"New Volume"*|*"new volume"*|*"NEW VOLUME"*)
      return 0
      ;;
  esac
  return 1
}

load_cached_identity() {
  [ -r "$IDENTITY_FILE" ] || return 0
  if [ -z "${MOUNT_D_UUID:-}" ]; then
    MOUNT_D_UUID="$(sed -n 's/^MOUNT_D_UUID=//p' "$IDENTITY_FILE" 2>/dev/null | sed -n '1p' || true)"
  fi
  if [ -z "${MOUNT_D_PARTUUID:-}" ]; then
    MOUNT_D_PARTUUID="$(sed -n 's/^MOUNT_D_PARTUUID=//p' "$IDENTITY_FILE" 2>/dev/null | sed -n '1p' || true)"
  fi
  case "${MOUNT_D_UUID:-}" in *[!A-Za-z0-9-]*) MOUNT_D_UUID="" ;; esac
  case "${MOUNT_D_PARTUUID:-}" in *[!A-Za-z0-9-]*) MOUNT_D_PARTUUID="" ;; esac
  return 0
}

save_cached_identity() {
  local dev="$1" uuid partuuid
  [ -b "$dev" ] || return 0
  uuid="$(blkid -o value -s UUID "$dev" 2>/dev/null | sed -n '1p' || true)"
  partuuid="$(lsblk -nro PARTUUID "$dev" 2>/dev/null | sed -n '1p' || true)"
  case "$uuid$partuuid" in *[!A-Za-z0-9-]*) return 0 ;; esac
  [ -n "$uuid$partuuid" ] || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  {
    [ -n "$uuid" ] && printf 'MOUNT_D_UUID=%s\n' "$uuid"
    [ -n "$partuuid" ] && printf 'MOUNT_D_PARTUUID=%s\n' "$partuuid"
  } >"$IDENTITY_FILE.tmp.$$" 2>/dev/null || {
    rm -f "$IDENTITY_FILE.tmp.$$" 2>/dev/null || true
    return 0
  }
  chmod 0644 "$IDENTITY_FILE.tmp.$$" 2>/dev/null || true
  mv -f "$IDENTITY_FILE.tmp.$$" "$IDENTITY_FILE" 2>/dev/null || true
  return 0
}

# Exact identity written by install.sh into hosts/nixos/disk-d.nix (and cached
# under /var/lib/mount-d-nixos after the first successful mount). Survives
# label changes and avoids relying on udev's space encoding.
load_cached_identity
find_by_identity() {
  local dev=""
  if [ -n "${MOUNT_D_UUID:-}" ]; then
    if [ -e "/dev/disk/by-uuid/$MOUNT_D_UUID" ]; then
      readlink -f "/dev/disk/by-uuid/$MOUNT_D_UUID"
      return 0
    fi
    dev="$(blkid -U "$MOUNT_D_UUID" 2>/dev/null | sed -n '1p' || true)"
    if [ -n "$dev" ] && [ -b "$dev" ]; then
      printf '%s' "$dev"
      return 0
    fi
  fi
  if [ -n "${MOUNT_D_PARTUUID:-}" ] && [ -e "/dev/disk/by-partuuid/$MOUNT_D_PARTUUID" ]; then
    readlink -f "/dev/disk/by-partuuid/$MOUNT_D_PARTUUID"
    return 0
  fi
  return 1
}

find_d_device() {
  find_by_identity && return 0

  local line dev label fstype mp real_label p base d name majmin file lbl
  while IFS= read -r line; do
    dev="$(blk_field "$line" NAME)"
    label="$(blk_field "$line" LABEL)"
    fstype="$(blk_field "$line" FSTYPE)"
    mp="$(blk_field "$line" MOUNTPOINT)"
    [ -n "$dev" ] || continue
    case "$fstype" in
      ntfs|ntfs3|fuseblk|"") ;;
      *) continue ;;
    esac
    label="$(decode_escapes "$label")"
    mp="$(decode_escapes "$mp")"
    real_label="$(device_label "$dev")"
    [ -n "$real_label" ] || real_label="$label"
    if is_d_label "$real_label"; then
      printf '%s' "$dev"
      return 0
    fi
    if [ -n "$mp" ] && is_d_label "$(basename "$mp")"; then
      printf '%s' "$dev"
      return 0
    fi
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null || true)

  for p in /dev/disk/by-label/*; do
    [ -e "$p" ] || continue
    base="$(decode_escapes "$(basename "$p")")"
    is_d_label "$base" || continue
    printf '%s' "$(readlink -f "$p")"
    return 0
  done

  for d in /sys/class/block/*; do
    [ -e "$d/partition" ] || continue
    name="$(basename "$d")"
    majmin="$(cat "$d/dev" 2>/dev/null || true)"
    [ -n "$majmin" ] || continue
    file="/run/udev/data/b$majmin"
    [ -r "$file" ] || continue
    lbl="$(sed -n 's/^E:ID_FS_LABEL=//p' "$file" 2>/dev/null | sed -n '1p' || true)"
    [ -n "$lbl" ] || continue
    is_d_label "$(decode_escapes "$lbl")" || continue
    printf '/dev/%s' "$name"
    return 0
  done

  # Fallback 3: direct blkid probe (root service; works even if udev has not
  # populated /dev/disk/by-label or /run/udev/data yet).
  for d in /sys/class/block/*; do
    [ -e "$d/partition" ] || continue
    name="$(basename "$d")"
    [ -b "/dev/$name" ] || continue
    fstype="$(blkid -o value -s TYPE "/dev/$name" 2>/dev/null | sed -n '1p' || true)"
    case "$fstype" in
      ntfs|ntfs3|"") ;;
      *) continue ;;
    esac
    lbl="$(blkid -o value -s LABEL "/dev/$name" 2>/dev/null | sed -n '1p' || true)"
    [ -n "$lbl" ] || continue
    is_d_label "$(decode_escapes "$lbl")" || continue
    printf '/dev/%s' "$name"
    return 0
  done
  return 1
}

mount_is_real() {
  local fs
  fs="$(findmnt -n -o FSTYPE --mountpoint "$MOUNT_D" 2>/dev/null || true)"
  [ -n "$fs" ] && [ "$fs" != "autofs" ]
}

mount_is_rw() {
  mount_is_real || return 1
  local opts
  opts="$(findmnt -n -o OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null || true)"
  case ",$opts," in
    *,ro,*) return 1 ;;
  esac
  return 0
}

uid="$(id -u "$USER_NAME" 2>/dev/null || printf '1000')"
gid="$(id -g "$USER_NAME" 2>/dev/null || printf '100')"

mount_is_writable() {
  mount_is_rw || return 1
  local probe
  probe="$(setpriv --reuid="$uid" --regid="$gid" --clear-groups -- \
    mktemp "$MOUNT_D/.mount-d-write.XXXXXX" 2>/dev/null)" || return 1
  rm -f "$probe" 2>/dev/null || true
  return 0
}

detach_mount() {
  local was_ro="${1:-0}"
  umount "$MOUNT_D" 2>/dev/null && return 0
  if [ "$was_ro" = 1 ]; then
    umount -l "$MOUNT_D" 2>/dev/null && return 0
  fi
  return 1
}

MOUNT_ERRORS=""
try_mount() {
  local desc="$1"
  shift
  local err
  err="$(mktemp)"
  if "$@" >/dev/null 2>"$err"; then
    rm -f "$err"
    return 0
  fi
  MOUNT_ERRORS="${MOUNT_ERRORS}${desc}: $(tr '\n' ' ' <"$err")"$'\n'
  rm -f "$err"
  return 1
}

try_rw_mount() {
  local desc="$1"
  shift
  log "trying $desc"
  try_mount "$desc" "$@" || true
  if mount_is_real && mount_is_rw && mount_is_writable; then
    return 0
  fi
  if mount_is_real; then
    warn "$desc: mounted but not read-write for $USER_NAME, unmounting and trying next driver"
    if mount_is_rw; then
      detach_mount 0 || true
    else
      detach_mount 1 || true
    fi
  fi
  return 1
}

if mount_is_real; then
  if mount_is_rw && mount_is_writable; then
    log "D: already mounted read-write at $MOUNT_D"
    [ "$QUIET" = 1 ] || findmnt -n -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null || true
    exit 0
  fi
  WAS_RO=0
  if mount_is_rw; then
    log "D: mounted at $MOUNT_D but not writable by $USER_NAME; remounting"
  else
    WAS_RO=1
    log "D: mounted read-only at $MOUNT_D; remounting read-write"
  fi
  if ! detach_mount "$WAS_RO"; then
    warn "cannot unmount busy $MOUNT_D; leaving current mount untouched"
    exit 1
  fi
fi

# Make sure the NTFS drivers are loaded even if boot raced modules-load.
if command -v modprobe >/dev/null 2>&1; then
  modprobe ntfs3 2>/dev/null || true
  modprobe fuse 2>/dev/null || true
fi

# At boot block devices/udev may still be settling. Wait a bit instead of
# failing once and leaving D: unmounted for the whole session.
deadline=$((SECONDS + WAIT_SECS))
while :; do
  DEV="$(find_d_device || true)"
  [ -n "$DEV" ] && break
  [ "$SECONDS" -ge "$deadline" ] && break
  sleep 2
done

if [ -z "$DEV" ]; then
  warn "NTFS partition D: (label «Новый том» / «New Volume») not found"
  [ "$QUIET" = 1 ] || lsblk -o NAME,SIZE,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null || true
  exit 1
fi
save_cached_identity "$DEV"
mkdir -p "$MOUNT_D"

while IFS= read -r CUR; do
  [ -n "$CUR" ] || continue
  [ "$CUR" = "$MOUNT_D" ] && continue
  mountpoint -q "$CUR" 2>/dev/null || continue
  log "D: ($DEV) is mounted at «$CUR»; moving it to $MOUNT_D"
  if umount "$CUR" 2>/dev/null || { sleep 1; umount "$CUR" 2>/dev/null; }; then
    continue
  fi
  # A mount with open files cannot always be unmounted, but mount(8) can
  # move the whole mount tree to /mnt/d without rotating the device.
  if mount --move "$CUR" "$MOUNT_D" 2>/dev/null; then
    log "D: moved busy mount «$CUR» -> $MOUNT_D without unmounting"
    continue
  fi
  warn "cannot unmount or move $CUR (busy); not mounting a second copy"
  exit 1
done < <(lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null || true)

# If a mount was moved here (e.g. from udisks) but is read-only or owned by
# another user, replace it with a fresh correctly-owned mount.
if mount_is_real && { ! mount_is_rw || ! mount_is_writable; }; then
  warn "D: mount at $MOUNT_D is not writable for $USER_NAME; replacing it"
  if mount_is_rw; then
    detach_mount 0 || { warn "cannot unmount non-writable $MOUNT_D"; exit 1; }
  else
    detach_mount 1 || { warn "cannot detach read-only $MOUNT_D"; exit 1; }
  fi
fi

MOUNT_OPTS="uid=$uid,gid=$gid,umask=022"
if ! mount_is_real; then
  try_rw_mount "ntfs3 (force)" mount -t ntfs3 -o "${MOUNT_OPTS},force" "$DEV" "$MOUNT_D" || true
fi
if ! mount_is_real; then
  try_rw_mount "ntfs-3g (recover)" ntfs-3g -o "${MOUNT_OPTS},recover" "$DEV" "$MOUNT_D" || true
fi
if ! mount_is_real; then
  warn "ntfs-3g recover failed; trying remove_hiberfile (a saved Windows hibernation session would be discarded)"
  try_rw_mount "ntfs-3g (recover,remove_hiberfile)" ntfs-3g -o "${MOUNT_OPTS},recover,remove_hiberfile" "$DEV" "$MOUNT_D" || true
fi
if ! mount_is_real; then
  warn "ntfs-3g recover failed; trying force to bypass a dirty flag left by Windows"
  try_rw_mount "ntfs-3g (force,recover)" ntfs-3g -o "${MOUNT_OPTS},force,recover" "$DEV" "$MOUNT_D" || true
fi
if ! mount_is_real; then
  try_rw_mount "ntfs-3g (force,recover,remove_hiberfile)" ntfs-3g -o "${MOUNT_OPTS},force,recover,remove_hiberfile" "$DEV" "$MOUNT_D" || true
fi

if ! mount_is_real; then
  warn "failed to mount $DEV at $MOUNT_D; see mount errors above"
  if [ "$QUIET" != 1 ]; then
    if [ -n "$MOUNT_ERRORS" ]; then
      printf '%s' "$MOUNT_ERRORS" | sed 's/^/mount-d-nixos:   /' >&2
    fi
    lsblk -o NAME,LABEL,FSTYPE,SIZE,MOUNTPOINT "$DEV" 2>/dev/null || true
  fi
  exit 1
fi

if ! mount_is_rw || ! mount_is_writable; then
  warn "$MOUNT_D ended up not writable for $USER_NAME; detaching to avoid a read-only/broken D:"
  if mount_is_rw; then detach_mount 0 || true; else detach_mount 1 || true; fi
  exit 1
fi

log "D: mounted read-write at $MOUNT_D"
save_cached_identity "$DEV"
[ "$QUIET" = 1 ] || findmnt -n -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null || true
exit 0
