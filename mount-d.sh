#!/usr/bin/env bash
# Remount the shared Windows NTFS disk D: at /mnt/d without reboot or GUI.
# If D: is already mounted by udisks (e.g. /run/media/.../Новый том),
# this script unmounts it and mounts it at /mnt/d owned by the current user.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/mount-d.sh | bash
set -euo pipefail

MOUNT_D="${MOUNT_D:-/mnt/d}"
say() { printf '  %s\n' "$*"; }
die() { printf 'mount-d: %s\n' "$*" >&2; exit 1; }

blk_field() {
  printf '%s\n' "$1" | sed -n "s/.*$2=\"\\([^\"]*\\)\".*/\\1/p"
}

device_label() {
  local dev="$1" out=""
  if command -v blkid >/dev/null 2>&1; then
    out="$(blkid -o value -s LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  fi
  if [ -z "$out" ]; then
    out="$(lsblk -nro LABEL "$dev" 2>/dev/null | sed -n '1p' || true)"
  fi
  printf '%s' "$out"
}

is_d_label() {
  local l norm lower
  l="$(printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  norm="$(printf '%s' "$l" | sed 's/[[:space:]_-][[:space:]_-]*/ /g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
  lower="$(printf '%s' "$norm" \
    | sed 'y/АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ/абвгдеёжзийклмнопрстуфхцчшщъыьэюя/' \
    | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    "новый том"|"new volume") return 0 ;;
  esac
  return 1
}

find_d_device() {
  local line dev label fstype real_label
  while IFS= read -r line; do
    dev="$(blk_field "$line" NAME)"
    label="$(blk_field "$line" LABEL)"
    fstype="$(blk_field "$line" FSTYPE)"
    case "$fstype" in
      ntfs|ntfs3|fuseblk) ;;
      *) continue ;;
    esac
    real_label="$(device_label "$dev")"
    [ -n "$real_label" ] || real_label="$label"
    is_d_label "$real_label" || continue
    printf '%s' "$dev"
    return 0
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE 2>/dev/null || true)
  return 1
}

mount_is_real() {
  local fs
  fs="$(findmnt -n -o FSTYPE --mountpoint "$MOUNT_D" 2>/dev/null || true)"
  [ -n "$fs" ] && [ "$fs" != "autofs" ]
}

if mount_is_real; then
  SOURCE="$(findmnt -n -o SOURCE --mountpoint "$MOUNT_D" 2>/dev/null || true)"
  say "D: уже смонтирован в $MOUNT_D ($SOURCE)."
  [ -r "$MOUNT_D" ] && [ -x "$MOUNT_D" ] || die "Нет доступа к $MOUNT_D."
  exit 0
fi

DEV="$(find_d_device || true)"
[ -n "$DEV" ] || die "Не найден NTFS-раздел D: (метка «Новый том»)."

while IFS= read -r CUR; do
  [ -n "$CUR" ] || continue
  [ "$CUR" = "$MOUNT_D" ] && continue
  say "D: уже смонтирован в «$CUR»; отмонтирую и переношу в $MOUNT_D..."
  LC_ALL=C udisksctl unmount -b "$DEV" --no-user-interaction >/dev/null 2>&1 || true
  if mountpoint -q "$CUR" 2>/dev/null; then
    sudo umount "$CUR" || die "Не удалось отмонтировать «$CUR» — закрой файлы/терминал на D: и повтори."
  fi
done < <(lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null || true)

sudo mkdir -p "$MOUNT_D"
say "Монтирую D: ($DEV) в $MOUNT_D..."
# Если в fstab уже есть systemd-automount, обращение к каталогу запускает
# штатное монтирование. Иначе монтируем напрямую как ntfs3 / ntfs-3g.
ls -A "$MOUNT_D" >/dev/null 2>&1 || true
if ! mount_is_real; then
  MOUNT_OPTS="uid=$(id -u),gid=$(id -g),umask=022"
  if ! sudo mount "$MOUNT_D" 2>/dev/null; then
    if ! sudo mount -t ntfs3 -o "$MOUNT_OPTS" "$DEV" "$MOUNT_D" 2>/dev/null; then
      sudo mount -t ntfs-3g -o "$MOUNT_OPTS" "$DEV" "$MOUNT_D" \
        || die "Не удалось смонтировать D: в $MOUNT_D. В Windows выполни powercfg /h off (быстрый запуск/гибернация оставляют NTFS грязным) и повтори."
    fi
  fi
fi

mount_is_real || die "$MOUNT_D не является точкой монтирования."
[ -r "$MOUNT_D" ] && [ -w "$MOUNT_D" ] || die "Нет доступа на запись к $MOUNT_D."

say "Готово: D: смонтирован в $MOUNT_D."
findmnt -n -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null | sed 's/^/  /' || true
case ",$(findmnt -n -o OPTIONS --mountpoint "$MOUNT_D" 2>/dev/null || true)," in
  *,ro,*) say "Внимание: раздел смонтирован только для чтения." ;;
esac
