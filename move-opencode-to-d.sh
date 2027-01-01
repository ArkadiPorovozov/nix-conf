#!/usr/bin/env bash
# Move the active OpenCode database/session state onto the shared Windows
# disk D: (mounted read-write at /mnt/d) and keep the standard paths as
# symlinks to it:
#   ~/.local/share/opencode -> /mnt/d/opencode/data
#   ~/.local/state/opencode -> /mnt/d/opencode/state
# Config stays local in ~/.config/opencode; data (DB, auth.json) and TUI state
# move to D: together, as on Windows.
# OpenCode must be closed while moving. Safe/idempotent: verifies the sha256
# of opencode.db/-wal and the file count, keeps an old D: copy as *.bak-*, and
# only then swaps the symlinks. Usage: bash move-opencode-to-d.sh [--quiet]
set -euo pipefail

USER_NAME="$(id -un)"
MOUNT_D="${OPENCODE_D_MOUNT:-/mnt/d}"
TARGET_ROOT="${OPENCODE_D_DIR:-$MOUNT_D/opencode}"
DATA_DIR="$HOME/.local/share/opencode"
STATE_DIR="$HOME/.local/state/opencode"
TARGET_DATA="$TARGET_ROOT/data"
TARGET_STATE="$TARGET_ROOT/state"
QUIET=0

for arg in "$@"; do
  case "$arg" in
    --quiet|-q) QUIET=1 ;;
  esac
done

say() { [ "$QUIET" = 1 ] || printf '  %s\n' "$*"; }
die() { printf 'move-opencode-to-d: %s\n' "$*" >&2; exit 1; }

# Actual OpenCode binary/server. The wrapper itself is a shell script with a
# different command line, so calling this from the wrapper does not match it.
opencode_running() {
  pgrep -u "$USER_NAME" -f 'libexec/opencode' >/dev/null 2>&1
}
if opencode_running; then
  die "OpenCode запущен. Закрой его (все окна/чаты) и повтори."
fi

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

mount_is_writable() {
  mount_is_rw || return 1
  local probe
  probe="$(mktemp "$MOUNT_D/.opencode-d-write.XXXXXX" 2>/dev/null)" || return 1
  rm -f "$probe" 2>/dev/null || true
  return 0
}

if ! mount_is_writable; then
  # The permanent service may not have been triggered yet; try once without
  # blocking on an interactive sudo password.
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl cat mount-d-nixos.service >/dev/null 2>&1; then
    say "D: ещё не готов — запускаю mount-d-nixos.service..."
    systemctl --no-ask-password restart mount-d-nixos.service >/dev/null 2>&1 \
      || sudo -n systemctl restart mount-d-nixos.service >/dev/null 2>&1 \
      || true
    i=0
    while [ "$i" -lt 15 ]; do
      mount_is_writable && break
      sleep 1
      i=$((i + 1))
    done
  fi
fi
mount_is_writable || die "D: не смонтирован на запись в $MOUNT_D. Выбери в установщике «Починить/перемонтировать D:»."

mkdir -p "$TARGET_ROOT"

# Checkpoint WAL while OpenCode is closed so the copied database is complete;
# a stale -shm index must not be carried to another path/FS.
if [ -d "$DATA_DIR" ]; then
  rm -f "$DATA_DIR/opencode.db-shm" 2>/dev/null || true
  if [ -f "$DATA_DIR/opencode.db-wal" ] && [ ! -s "$DATA_DIR/opencode.db-wal" ]; then
    rm -f "$DATA_DIR/opencode.db-wal" 2>/dev/null || true
  fi
  if [ -f "$DATA_DIR/opencode.db" ] && command -v node >/dev/null 2>&1; then
    node - "$DATA_DIR/opencode.db" >/dev/null 2>&1 <<'NODE' || true
const { DatabaseSync } = require('node:sqlite');
let db;
try {
  db = new DatabaseSync(process.argv[2], { timeout: 5000 });
  db.exec('PRAGMA wal_checkpoint(TRUNCATE);');
} catch {
} finally {
  try { if (db) db.close(); } catch {}
}
NODE
  fi
fi

TS="$(date +%Y%m%d-%H%M%S)"

# Move one directory to D: and replace it with a symlink. Copy to a temp
# directory on D:, verify sha256 of opencode.db (if present) and file count,
# move it into place, move the local dir aside, create the symlink, and only
# then delete the local copy.
move_dir() {
  local src="$1" dst="$2" label="$3"
  local src_real real_dst tmp_dst old_dst backup_src file_count src_file_count
  local db_hash_src db_hash_dst wal_hash_src wal_hash_dst
  old_dst=""

  if [ -L "$src" ]; then
    src_real="$(readlink -f "$src" 2>/dev/null || true)"
    real_dst="$(readlink -f "$dst" 2>/dev/null || true)"
    if [ -n "$src_real" ] && [ "$src_real" = "$real_dst" ] && [ -d "$real_dst" ]; then
      chmod -R u+rwX "$real_dst" 2>/dev/null || true
      say "$label уже на D: ($dst)"
      return 0
    fi
    if [ ! -e "$src" ]; then
      rm -f "$src"
    fi
  fi

  if [ ! -e "$src" ] && [ ! -L "$src" ]; then
    mkdir -p "$dst" "$(dirname "$src")"
    ln -s "$dst" "$src"
    chmod -R u+rwX "$dst" 2>/dev/null || true
    say "$label: создана ссылка $src -> $dst"
    return 0
  fi

  [ -d "$src" ] || die "$label: $src не является каталогом"

  if [ -e "$dst" ] || [ -L "$dst" ]; then
    old_dst="${dst}.bak-${TS}"
    [ ! -e "$old_dst" ] || old_dst="${old_dst}-$$"
    mv "$dst" "$old_dst"
    say "$label: старая копия на D: сохранена как $old_dst"
  fi

  tmp_dst="${dst}.new-${TS}-$$"
  rm -rf "$tmp_dst"
  mkdir -p "$tmp_dst"
  say "$label: копирую $src -> $dst (это может занять время)..."
  if ! cp -R "$src/." "$tmp_dst/"; then
    rm -rf "$tmp_dst"
    if [ -n "$old_dst" ] && [ ! -e "$dst" ]; then mv "$old_dst" "$dst" || true; fi
    die "$label: не удалось скопировать данные на D:"
  fi
  # Drop transient SQLite shared-memory index; SQLite recreates it.
  rm -f "$tmp_dst/opencode.db-shm"
  chmod -R u+rwX "$tmp_dst" 2>/dev/null || true

  if [ -f "$src/opencode.db" ] && [ -f "$tmp_dst/opencode.db" ]; then
    if command -v sha256sum >/dev/null 2>&1; then
      db_hash_src="$(sha256sum "$src/opencode.db" | awk '{print $1}')"
      db_hash_dst="$(sha256sum "$tmp_dst/opencode.db" | awk '{print $1}')"
      if [ "$db_hash_src" != "$db_hash_dst" ]; then
        rm -rf "$tmp_dst"
        if [ -n "$old_dst" ] && [ ! -e "$dst" ]; then mv "$old_dst" "$dst" || true; fi
        die "$label: контрольная сумма opencode.db не совпала — старые данные не тронуты"
      fi
    fi
  fi
  if [ -f "$src/opencode.db-wal" ] && [ -f "$tmp_dst/opencode.db-wal" ] \
     && command -v sha256sum >/dev/null 2>&1; then
    wal_hash_src="$(sha256sum "$src/opencode.db-wal" | awk '{print $1}')"
    wal_hash_dst="$(sha256sum "$tmp_dst/opencode.db-wal" | awk '{print $1}')"
    if [ "$wal_hash_src" != "$wal_hash_dst" ]; then
      rm -rf "$tmp_dst"
      if [ -n "$old_dst" ] && [ ! -e "$dst" ]; then mv "$old_dst" "$dst" || true; fi
      die "$label: контрольная сумма opencode.db-wal не совпала — старые данные не тронуты"
    fi
  fi

  src_file_count="$(find "$src" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
  file_count="$(find "$tmp_dst" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
  if [ "$src_file_count" != "$file_count" ]; then
    if ! { [ -f "$src/opencode.db-shm" ] && [ "$((src_file_count - 1))" = "$file_count" ]; }; then
      rm -rf "$tmp_dst"
      if [ -n "$old_dst" ] && [ ! -e "$dst" ]; then mv "$old_dst" "$dst" || true; fi
      die "$label: число файлов после копирования не совпало ($src_file_count -> $file_count)"
    fi
  fi

  mv "$tmp_dst" "$dst"

  backup_src="${src}.pre-d-${TS}"
  [ ! -e "$backup_src" ] || backup_src="${backup_src}-$$"
  mv "$src" "$backup_src"
  if ! ln -s "$dst" "$src"; then
    mv "$backup_src" "$src" || true
    die "$label: не удалось создать ссылку $src -> $dst"
  fi
  if [ ! -d "$src" ]; then
    rm -f "$src"
    mv "$backup_src" "$src" || true
    die "$label: ссылка $src не открывается"
  fi
  if rm -rf "$backup_src"; then
    say "$label: перенесено на D: ($dst), ссылка $src"
  else
    say "$label: перенесено на D: ($dst); старую копию не удалось удалить: $backup_src"
  fi
}

move_dir "$DATA_DIR" "$TARGET_DATA" "Данные/сессии OpenCode"
move_dir "$STATE_DIR" "$TARGET_STATE" "Состояние TUI OpenCode"

if [ "$QUIET" != 1 ]; then
  if [ -f "$DATA_DIR/opencode.db" ]; then
    say "База сессий: $TARGET_DATA/opencode.db"
  fi
  say "Готово. Конфиг остался в ~/.config/opencode; данные и состояние — на D:."
fi
