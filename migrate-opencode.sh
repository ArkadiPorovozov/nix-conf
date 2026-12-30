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

is_bundle_dir() {
  local d="${1:-}"
  [ -n "$d" ] && [ -d "$d" ] \
    && [ -f "$d/config/opencode.jsonc" ] \
    && [ -f "$d/data/opencode.db" ] \
    && [ -f "$d/env.sh" ] \
    && [ -f "$d/KEYSUMS" ]
}

find_existing_bundle() {
  local p
  for p in \
    "${OPENCODE_MIGRATION_BUNDLE:-}" \
    "$HOME/opencode-migration" \
    "/mnt/data/opencode-migration" \
    "/mnt/storage/opencode-migration" \
    "/run/media/$USER_NAME/Новый том/opencode-migration" \
    "/media/$USER_NAME/Новый том/opencode-migration" \
    "/run/media/$USER_NAME/"*"/opencode-migration" \
    "/media/$USER_NAME/"*"/opencode-migration" \
    "/mnt/"*"/opencode-migration"
  do
    if is_bundle_dir "$p"; then
      FOUND_BUNDLE="$p"
      return 0
    fi
  done
  return 1
}

blk_field() {
  printf '%s\n' "$1" | sed -n "s/.*$2=\"\\([^\"]*\\)\".*/\\1/p"
}

find_ntfs_bundle() {
  local line dev label fstype mnt
  # 1. Already mounted NTFS volumes (e.g. /mnt/data or opened in PCManFM).
  while IFS= read -r line; do
    dev="$(blk_field "$line" NAME)"
    label="$(blk_field "$line" LABEL)"
    fstype="$(blk_field "$line" FSTYPE)"
    mnt="$(blk_field "$line" MOUNTPOINT)"
    case "$fstype" in
      ntfs|ntfs3|fuseblk) ;;
      *) continue ;;
    esac
    if [ -n "$mnt" ] && is_bundle_dir "$mnt/opencode-migration"; then
      FOUND_BUNDLE="$mnt/opencode-migration"
      return 0
    fi
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null || true)

  # 2. Shared D: is unmounted: mount only the expected NTFS label, read-only.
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
    [ "$label" = "Новый том" ] || continue
    say "Монтирую общий диск D: ($dev) только для чтения..."
    if LC_ALL=C udisksctl mount -b "$dev" --options ro --no-user-interaction >/dev/null 2>&1; then
      mnt="$(lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | sed -n '1p')"
      if [ -n "$mnt" ] && is_bundle_dir "$mnt/opencode-migration"; then
        MOUNTED_DEV="$dev"
        MOUNTED_BY_US=1
        FOUND_BUNDLE="$mnt/opencode-migration"
        return 0
      fi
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
  is_bundle_dir "$BUNDLE" || die "В '$BUNDLE' нет полного бандла opencode-migration."
else
  if find_existing_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  elif find_ntfs_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  else
    die "Не найден D:\\opencode-migration. Смонтируй D: в PCManFM или передай путь: curl .../migrate-opencode.sh | bash -s -- '/путь/opencode-migration'"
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
say "Запусти rebuild (сборка 2026-12-31.4+), затем открой opencode в терминале."
say "После проверки удали D:\\opencode-migration — там лежат ключи и база чатов."
