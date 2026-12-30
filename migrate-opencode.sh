#!/usr/bin/env bash
# One-time import of an OpenCode migration bundle prepared on Windows
# (D:\opencode-migration) into the NixOS user profile:
#   ~/.config/opencode
#   ~/.local/share/opencode
#   ~/.local/state/opencode
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/migrate-opencode.sh | bash
#   curl -fsSL .../migrate-opencode.sh | bash -s -- '/run/media/eblan/.../opencode-migration'
#
# If D: is not mounted, the script tries to mount the NTFS volume labelled
# "Новый том" read-only through udisks2. Secrets are never printed.
set -euo pipefail

USER_NAME="$(id -un)"
BUNDLE="${1:-${OPENCODE_MIGRATION_BUNDLE:-}}"
FOUND_BUNDLE=""
INCOMPLETE_SEEN=""
MOUNTED_DEV=""
MOUNTED_BY_US=0

say() { printf '  %s\n' "$*"; }
die() { printf 'migrate-opencode: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [ "$MOUNTED_BY_US" = 1 ] && [ -n "$MOUNTED_DEV" ]; then
    LC_ALL=C udisksctl unmount -b "$MOUNTED_DEV" --no-user-interaction >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

bundle_missing() {
  local d="${1:-}" rel missing=""
  if [ -z "$d" ] || [ ! -d "$d" ]; then
    printf '%s' "каталог отсутствует"
    return 0
  fi
  for rel in config/opencode.jsonc data/opencode.db env.sh KEYSUMS; do
    if [ ! -f "$d/$rel" ]; then
      missing="${missing:+$missing, }$rel"
    fi
  done
  printf '%s' "$missing"
}

is_bundle_dir() {
  [ -n "${1:-}" ] && [ -d "${1:-}" ] && [ -z "$(bundle_missing "$1")" ]
}

remember_incomplete() {
  local d="${1:-}" missing
  [ -n "$d" ] && [ -d "$d" ] || return 0
  missing="$(bundle_missing "$d")"
  [ -n "$missing" ] || return 0
  if [ -z "$INCOMPLETE_SEEN" ]; then
    INCOMPLETE_SEEN="$d (нет: $missing)"
  else
    INCOMPLETE_SEEN="$INCOMPLETE_SEEN; $d (нет: $missing)"
  fi
}

check_candidate() {
  local d="${1:-}"
  [ -n "$d" ] && [ -d "$d" ] || return 1
  if is_bundle_dir "$d"; then
    FOUND_BUNDLE="$d"
    return 0
  fi
  remember_incomplete "$d"
  return 1
}

find_existing_bundle() {
  local p line mnt
  for p in \
    "$HOME/opencode-migration" \
    "/mnt/data/opencode-migration" \
    "/mnt/storage/opencode-migration" \
    "/mnt/D/opencode-migration" \
    "/mnt/d/opencode-migration" \
    "/media/$USER_NAME/opencode-migration" \
    "/run/media/$USER_NAME/"*"/opencode-migration" \
    "/media/$USER_NAME/"*"/opencode-migration" \
    "/run/media/$USER_NAME/"*/*"/opencode-migration" \
    "/media/$USER_NAME/"*/*"/opencode-migration" \
    "/mnt/"*"/opencode-migration"
  do
    check_candidate "$p" && return 0
  done
  # Любой смонтированный том (включая NTFS с произвольной меткой).
  while IFS= read -r line; do
    mnt="$(blk_field "$line" MOUNTPOINT)"
    [ -n "$mnt" ] || continue
    check_candidate "$mnt/opencode-migration" && return 0
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null || true)
  return 1
}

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
  # «новый-том», «Новый том», «new-volume» и т.п. -> один вид
  norm="$(printf '%s' "$l" | sed 's/[[:space:]_-][[:space:]_-]*/ /g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
  lower="$(printf '%s' "$norm" \
    | sed 'y/АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ/абвгдеёжзийклмнопрстуфхцчшщъыьэюя/' \
    | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    "новый том"|"new volume")
      return 0
      ;;
  esac
  return 1
}

find_ntfs_bundle() {
  local line dev label fstype mnt real_label
  # Общий D: не смонтирован: монтируем только NTFS с меткой «Новый том» /
  # «новый-том» / New Volume и только read-only.
  while IFS= read -r line; do
    dev="$(blk_field "$line" NAME)"
    label="$(blk_field "$line" LABEL)"
    fstype="$(blk_field "$line" FSTYPE)"
    mnt="$(blk_field "$line" MOUNTPOINT)"
    case "$fstype" in
      ntfs|ntfs3|fuseblk) ;;
      *) continue ;;
    esac
    [ -z "$mnt" ] || continue
    real_label="$(device_label "$dev")"
    [ -n "$real_label" ] || real_label="$label"
    is_d_label "$real_label" || continue
    say "Монтирую общий диск D: ($dev, метка «$real_label») только для чтения..."
    if LC_ALL=C udisksctl mount -b "$dev" --options ro --no-user-interaction >/dev/null 2>&1; then
      mnt="$(lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | sed -n '1p')"
      if [ -n "$mnt" ] && check_candidate "$mnt/opencode-migration"; then
        MOUNTED_DEV="$dev"
        MOUNTED_BY_US=1
        return 0
      fi
      say "На $dev не найден полный бандл; отмонтирую."
      LC_ALL=C udisksctl unmount -b "$dev" --no-user-interaction >/dev/null 2>&1 || true
    else
      say "Не удалось смонтировать $dev read-only (Windows мог оставить NTFS в гибернации/грязном состоянии)."
    fi
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null || true)

  return 1
}

# Never overwrite a live OpenCode database.
if pgrep -u "$USER_NAME" -x opencode >/dev/null 2>&1 \
  || pgrep -u "$USER_NAME" -f '/opencode/bin/opencode' >/dev/null 2>&1; then
  die "OpenCode сейчас запущен. Закрой его (все окна/сервер) и повтори команду."
fi

if [ -n "$BUNDLE" ]; then
  if ! is_bundle_dir "$BUNDLE"; then
    if [ -d "$BUNDLE" ]; then
      die "В '$BUNDLE' неполный бандл: нет $(bundle_missing "$BUNDLE")."
    fi
    die "Каталог '$BUNDLE' не найден."
  fi
else
  if find_existing_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  elif find_ntfs_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  else
    if [ -n "$INCOMPLETE_SEEN" ]; then
      printf 'migrate-opencode: найдены неполные бандлы:\n  %s\n' "$INCOMPLETE_SEEN" >&2
    fi
    printf 'migrate-opencode: тома и точки монтирования:\n' >&2
    lsblk -o NAME,SIZE,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null | sed 's/^/  /' >&2 || true
    die "Не найден полный D:\\opencode-migration. Смонтируй D: в PCManFM или передай путь: curl .../migrate-opencode.sh | bash -s -- '/путь/opencode-migration'"
  fi
fi

say "Бандл: $BUNDLE"
say "Проверяю контрольные суммы..."
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$BUNDLE" && sha256sum -c --quiet KEYSUMS) \
    || die "Контрольные суммы не совпали — бандл повреждён или не докачан."
else
  die "Не найден sha256sum (coreutils)."
fi
bash -n "$BUNDLE/env.sh" || die "env.sh повреждён."

CFG_DIR="$HOME/.config/opencode"
DATA_DIR="$HOME/.local/share/opencode"
STATE_DIR="$HOME/.local/state/opencode"
TS="$(date +%Y%m%d-%H%M%S)"

for dir in "$CFG_DIR" "$DATA_DIR" "$STATE_DIR"; do
  parent="$(dirname "$dir")"
  mkdir -p "$parent"
  if [ -e "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null || true)" ]; then
    backup="${dir}.bak-$TS"
    mv "$dir" "$backup"
    say "Старый каталог сохранён: $backup"
  fi
  mkdir -p "$dir"
done

say "Копирую конфиг, ключи и историю OpenCode..."
cp -R "$BUNDLE/config/." "$CFG_DIR/"
cp -R "$BUNDLE/data/." "$DATA_DIR/"
if [ -d "$BUNDLE/state" ]; then
  cp -R "$BUNDLE/state/." "$STATE_DIR/"
fi
cp "$BUNDLE/env.sh" "$CFG_DIR/env.sh"
chmod 600 "$CFG_DIR/env.sh" 2>/dev/null || true
[ -f "$DATA_DIR/auth.json" ] && chmod 600 "$DATA_DIR/auth.json" 2>/dev/null || true
[ -f "$DATA_DIR/opencode.db" ] && chmod 600 "$DATA_DIR/opencode.db" 2>/dev/null || true

say "Сверяю скопированную базу..."
if command -v sha256sum >/dev/null 2>&1; then
  src_hash="$(cd "$BUNDLE" && sha256sum data/opencode.db | awk '{print $1}')"
  dst_hash="$(sha256sum "$DATA_DIR/opencode.db" | awk '{print $1}')"
  [ "$src_hash" = "$dst_hash" ] || die "Копия opencode.db не совпала по контрольной сумме."
fi

say "Готово: конфиг, API-ключи, auth.json и история чатов перенесены."
say "Конфиг: $CFG_DIR"
say "Данные: $DATA_DIR"
say "Состояние: $STATE_DIR"
say "Запусти rebuild (сборка 2026-12-31.6+), затем открой opencode в терминале."
say "После проверки удали D:\\opencode-migration — там лежат ключи и база чатов."
