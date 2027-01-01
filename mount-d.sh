#!/usr/bin/env bash
# Remount the shared Windows NTFS disk D: at /mnt/d without reboot or GUI.
# Manual diagnostic/repair helper: normal mounts are handled by the standard
# NixOS fileSystems."/mnt/d" entry (mnt-d.mount). If D: is already mounted
# by udisks (e.g. /run/media/.../Новый том), this script unmounts/moves it
# and mounts it at /mnt/d owned by the current user. Also creates
# ~/D: -> /mnt/d so paths like ~/D:/d/nix conf work.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/mount-d.sh | bash
set -euo pipefail

MOUNT_D="${MOUNT_D:-/mnt/d}"
LINK_PATH="${D_LINK_PATH:-$HOME/D:}"
say() { printf '  %s\n' "$*"; }
warn() { printf '  Внимание: %s\n' "$*" >&2; }
die() { printf 'mount-d: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Запусти от обычного пользователя, не через sudo."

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
  if command -v blkid >/dev/null 2>&1; then
    out="$(blkid -o value -s LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  fi
  if [ -z "$out" ]; then
    out="$(lsblk -nro LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  fi
  decode_escapes "$out" | tr -d '\r'
}

# Сравнение без зависимости от локали: sed y/А-Я/а-я/ в C-локали ломается.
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

find_d_device() {
  local line dev label fstype mp real_label p base name majmin file lbl d
  while IFS= read -r line; do
    dev="$(blk_field "$line" NAME)"
    label="$(blk_field "$line" LABEL)"
    fstype="$(blk_field "$line" FSTYPE)"
    mp="$(blk_field "$line" MOUNTPOINT)"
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

  # Fallback 1: /dev/disk/by-label/<метка> (пробелы udev кодирует как \x20)
  for p in /dev/disk/by-label/*; do
    [ -e "$p" ] || continue
    base="$(decode_escapes "$(basename "$p")")"
    is_d_label "$base" || continue
    printf '%s' "$(readlink -f "$p")"
    return 0
  done

  # Fallback 2: база udev (если blkid/lsblk не отдали метку без root)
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

# Реальная проверка записи от текущего пользователя, а не только флаг rw:
# NTFS мог смонтироваться с чужими uid/gid или остаться read-only.
mount_is_writable() {
  mount_is_rw || return 1
  local probe
  probe="$(mktemp "$MOUNT_D/.mount-d-write.XXXXXX" 2>/dev/null)" || return 1
  rm -f "$probe" 2>/dev/null || true
  return 0
}

# Обычный umount, а для read-only — ленивый fallback, если каталог занят
# процессом (в read-only туда всё равно никто не пишет).
detach_mount() {
  local was_ro="${1:-0}"
  sudo umount "$MOUNT_D" 2>/dev/null && return 0
  if [ "$was_ro" = 1 ]; then
    sudo umount -l "$MOUNT_D" 2>/dev/null && return 0
  fi
  return 1
}

# Если mount сработал, но ядро/FUSE отдали раздел только для чтения
# (обычно грязный/гибернированный NTFS после Windows), не оставляем D:
# в read-only, а сразу отмонтируем и пробуем следующий драйвер на запись.
try_rw_mount() {
  local desc="$1"
  shift
  try_mount "$desc" "$@" || true
  if mount_is_real && ! mount_is_rw; then
    warn "$desc: раздел смонтировался только для чтения — отмонтирую и пробую запись дальше."
    detach_mount 1 || true
  elif mount_is_real && ! mount_is_writable; then
    warn "$desc: раздел смонтирован, но запись от пользователя недоступна — отмонтирую и пробую дальше."
    detach_mount 0 || true
  fi
}

ensure_link() {
  [ "$LINK_PATH" = "$MOUNT_D" ] && return 0
  if [ -L "$LINK_PATH" ]; then
    ln -sfn "$MOUNT_D" "$LINK_PATH"
  elif [ -e "$LINK_PATH" ]; then
    if [ -d "$LINK_PATH" ] && [ -z "$(ls -A "$LINK_PATH" 2>/dev/null)" ]; then
      rmdir "$LINK_PATH" && ln -s "$MOUNT_D" "$LINK_PATH"
    else
      warn "путь $LINK_PATH уже занят, ссылку не создал"
    fi
  else
    ln -s "$MOUNT_D" "$LINK_PATH"
  fi
}

show_result() {
  mount_is_real || die "$MOUNT_D не является точкой монтирования."
  if ! mount_is_rw; then
    detach_mount 1 || true
    die "D: снова смонтировался только для чтения и отмонтирован. Проверь ошибки попыток выше и dmesg."
  fi
  if ! mount_is_writable; then
    detach_mount 0 || true
    die "D: смонтирован на запись, но пользователь $(id -un) не может создавать файлы в $MOUNT_D."
  fi
  ensure_link || true
  say "Готово: D: смонтирован в $MOUNT_D и доступен на запись."
  if [ -L "$LINK_PATH" ]; then
    say "Ссылка: $LINK_PATH -> $MOUNT_D (путь ~/D:/... работает)."
  fi
  findmnt -n -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null | sed 's/^/  /' || true
}

if mount_is_real; then
  SOURCE="$(findmnt -n -o SOURCE --mountpoint "$MOUNT_D" 2>/dev/null || true)"
  if mount_is_rw && mount_is_writable; then
    say "D: уже смонтирован в $MOUNT_D ($SOURCE) на запись."
    show_result
    exit 0
  fi
  WAS_RO=0
  if mount_is_rw; then
    say "D: смонтирован в $MOUNT_D, но писать в него нельзя; перемонтирую с правами пользователя..."
  else
    WAS_RO=1
    say "D: смонтирован в $MOUNT_D только для чтения; перемонтирую на запись..."
  fi
  detach_mount "$WAS_RO" || die "Не удалось отмонтировать $MOUNT_D — закрой файлы/терминалы на D: и повтори."
fi

if [ -n "${MOUNT_D_DEV:-}" ]; then
  [ -b "$MOUNT_D_DEV" ] || die "MOUNT_D_DEV=$MOUNT_D_DEV не является блочным устройством."
  DEV="$MOUNT_D_DEV"
else
  DEV="$(find_d_device || true)"
fi
if [ -z "$DEV" ]; then
  printf '%s\n' "mount-d: не найден NTFS-раздел D: (метка «Новый том»)." >&2
  if command -v lsblk >/dev/null 2>&1; then
    lsblk -o NAME,SIZE,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null | sed 's/^/  /' >&2 || true
  fi
  if [ -d /dev/disk/by-label ]; then
    ls -l /dev/disk/by-label 2>/dev/null | sed 's/^/  /' >&2 || true
  fi
  die "Если D: — это /dev/nvme0n1p3, запусти: MOUNT_D_DEV=/dev/nvme0n1p3 bash <(curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/mount-d.sh)"
fi

sudo mkdir -p "$MOUNT_D"

while IFS= read -r CUR; do
  [ -n "$CUR" ] || continue
  [ "$CUR" = "$MOUNT_D" ] && continue
  mountpoint -q "$CUR" 2>/dev/null || continue
  say "D: уже смонтирован в «$CUR»; переношу в $MOUNT_D..."
  LC_ALL=C udisksctl unmount -b "$DEV" --no-user-interaction >/dev/null 2>&1 || true
  if ! mountpoint -q "$CUR" 2>/dev/null; then
    continue
  fi
  if sudo umount "$CUR" 2>/dev/null; then
    continue
  fi
  # Занятый том (открыт терминал/файл) можно перенести как единое дерево
  # монтирования, не отмонтируя устройство.
  if sudo mount --move "$CUR" "$MOUNT_D" 2>/dev/null; then
    say "Занятый том перенесён из «$CUR» в $MOUNT_D без отмонтирования."
    continue
  fi
  die "Не удалось отмонтировать/перенести «$CUR» — закрой файлы/терминал на D: и повтори."
done < <(lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null || true)

if mount_is_real && { ! mount_is_rw || ! mount_is_writable; }; then
  say "Перенесённое монтирование не доступно на запись — перемонтирую..."
  if mount_is_rw; then
    detach_mount 0 || die "Не удалось отмонтировать $MOUNT_D — закрой файлы/терминалы на D: и повтори."
  else
    detach_mount 1 || die "Не удалось отмонтировать read-only $MOUNT_D."
  fi
fi

MOUNT_OPTS="uid=$(id -u),gid=$(id -g),umask=022"
NTFS3_OPTS="${MOUNT_OPTS},force"
MOUNT_ERRORS=""
try_mount() {
  local desc="$1"; shift
  local err
  err="$(mktemp)"
  if sudo "$@" >/dev/null 2>"$err"; then
    rm -f "$err"
    return 0
  fi
  MOUNT_ERRORS="${MOUNT_ERRORS}${desc}: $(tr '\n' ' ' <"$err")"$'\n'
  rm -f "$err"
  return 1
}

if ! mount_is_real; then
  say "Монтирую D: ($DEV) в $MOUNT_D на запись..."
fi
# Сначала ntfs3 с force (обход dirty-флага после Windows), затем ntfs-3g
# с recover и, если том всё же hibernated, с remove_hiberfile.
# Read-only никогда не оставляем.
if ! mount_is_real; then
  try_rw_mount "ntfs3 (force)" mount -t ntfs3 -o "$NTFS3_OPTS" "$DEV" "$MOUNT_D"
fi
if ! mount_is_real; then
  try_rw_mount "ntfs-3g (recover)" ntfs-3g -o "${MOUNT_OPTS},recover" "$DEV" "$MOUNT_D"
fi
if ! mount_is_real; then
  warn "ntfs-3g не смонтировал D: на запись; пробую remove_hiberfile (если том hibernated, сохранённая сессия Windows на нём будет потеряна)."
  try_rw_mount "ntfs-3g (recover,remove_hiberfile)" ntfs-3g -o "${MOUNT_OPTS},recover,remove_hiberfile" "$DEV" "$MOUNT_D"
fi
if ! mount_is_real; then
  warn "ntfs-3g recover не помог; пробую force для dirty-флага после Windows."
  try_rw_mount "ntfs-3g (force,recover)" ntfs-3g -o "${MOUNT_OPTS},force,recover" "$DEV" "$MOUNT_D"
fi
if ! mount_is_real; then
  try_rw_mount "ntfs-3g (force,recover,remove_hiberfile)" ntfs-3g -o "${MOUNT_OPTS},force,recover,remove_hiberfile" "$DEV" "$MOUNT_D"
fi

if ! mount_is_real; then
  printf '%s\n' "mount-d: не удалось смонтировать $DEV в $MOUNT_D на запись" >&2
  if [ -n "$MOUNT_ERRORS" ]; then
    printf '%s' "$MOUNT_ERRORS" | sed 's/^/  ошибка: /' >&2
  fi
  if command -v lsblk >/dev/null 2>&1; then
    lsblk -o NAME,LABEL,FSTYPE,SIZE,MOUNTPOINT "$DEV" 2>/dev/null | sed 's/^/  /' >&2 || true
  fi
  if command -v dmesg >/dev/null 2>&1; then
    sudo dmesg 2>/dev/null | grep -iE 'ntfs|I/O error|nvme' | tail -n 20 | sed 's/^/  dmesg: /' >&2 || true
  fi
  die "D: не оставлен в read-only (он не смонтирован). Отправь вывод выше — по ошибке ntfs3/ntfs-3g видно точную причину."
fi

show_result
