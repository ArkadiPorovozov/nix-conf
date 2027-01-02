#!/usr/bin/env bash
# Move the active OpenCode database/session state OFF the shared Windows disk
# D: (NTFS mounted through ntfs-3g/FUSE) back to the local ext4 root.
#
# Why: SQLite WAL + mmap/locking on FUSE/NTFS stalls and sometimes hangs
# OpenCode chats ("думает" forever), while native NTFS on Windows worked fine.
# The D: copy is kept untouched as a backup.
#
#   ~/.local/share/opencode: symlink to /mnt/d/opencode/data  -> real local dir
#   ~/.local/state/opencode: symlink to /mnt/d/opencode/state -> real local dir
#
# OpenCode must be closed while moving. Safe/idempotent: copies to a temp dir
# on ext4, verifies opencode.db/-wal and file counts, then swaps the paths.
# Usage: bash move-opencode-to-local.sh [--quiet]
set -euo pipefail

USER_NAME="$(id -un)"
DATA_DIR="$HOME/.local/share/opencode"
STATE_DIR="$HOME/.local/state/opencode"
QUIET=0

for arg in "$@"; do
  case "$arg" in
    --quiet|-q) QUIET=1 ;;
  esac
done

say() { [ "$QUIET" = 1 ] || printf '  %s\n' "$*"; }
die() { printf 'move-opencode-to-local: %s\n' "$*" >&2; exit 1; }

opencode_running() {
  pgrep -u "$USER_NAME" -f 'libexec/opencode' >/dev/null 2>&1
}
if opencode_running; then
  die "OpenCode запущен. Закрой его (все окна/чаты) и повтори."
fi

TS="$(date +%Y%m%d-%H%M%S)"

# Copy symlink target back to a real local directory on ext4.
move_dir_local() {
  local link="$1" label="$2"
  local target tmp file_count src_file_count
  local db_hash_src db_hash_dst wal_hash_src wal_hash_dst

  if [ ! -L "$link" ]; then
    if [ -d "$link" ]; then
      say "$label уже локально: $link"
      return 0
    fi
    if [ ! -e "$link" ]; then
      say "$label отсутствует — пропускаю"
      return 0
    fi
  fi

  target="$(readlink -f "$link" 2>/dev/null || true)"
  if [ -z "$target" ] || [ ! -d "$target" ]; then
    die "$label: цель ссылки $link недоступна ($target). Если D: не смонтирован, смонтируй его и повтори, либо удали битую ссылку вручную."
  fi

  tmp="${link}.local-new-${TS}-$$"
  rm -rf "$tmp"
  mkdir -p "$tmp"
  say "$label: копирую $target -> $link (локальный ext4, может занять время)..."
  if ! cp -a "$target/." "$tmp/"; then
    rm -rf "$tmp"
    die "$label: не удалось скопировать данные с D:"
  fi
  # Drop transient SQLite shared-memory index; SQLite recreates it.
  rm -f "$tmp/opencode.db-shm" 2>/dev/null || true
  chmod -R u+rwX "$tmp" 2>/dev/null || true

  if [ -f "$target/opencode.db" ] && [ -f "$tmp/opencode.db" ]; then
    if command -v sha256sum >/dev/null 2>&1; then
      db_hash_src="$(sha256sum "$target/opencode.db" | awk '{print $1}')"
      db_hash_dst="$(sha256sum "$tmp/opencode.db" | awk '{print $1}')"
      if [ "$db_hash_src" != "$db_hash_dst" ]; then
        rm -rf "$tmp"
        die "$label: контрольная сумма opencode.db не совпала — ссылка оставлена как была"
      fi
    fi
  fi
  if [ -f "$target/opencode.db-wal" ] && [ -f "$tmp/opencode.db-wal" ] \
     && command -v sha256sum >/dev/null 2>&1; then
    wal_hash_src="$(sha256sum "$target/opencode.db-wal" | awk '{print $1}')"
    wal_hash_dst="$(sha256sum "$tmp/opencode.db-wal" | awk '{print $1}')"
    if [ "$wal_hash_src" != "$wal_hash_dst" ]; then
      rm -rf "$tmp"
      die "$label: контрольная сумма opencode.db-wal не совпала — ссылка оставлена как была"
    fi
  fi

  src_file_count="$(find "$target" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
  file_count="$(find "$tmp" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
  if [ "$src_file_count" != "$file_count" ]; then
    if ! { [ -f "$target/opencode.db-shm" ] && [ "$((src_file_count - 1))" = "$file_count" ]; }; then
      rm -rf "$tmp"
      die "$label: число файлов после копирования не совпало ($src_file_count -> $file_count)"
    fi
  fi

  # Swap the symlink for the real local directory. D: copy is not deleted.
  rm -f "$link"
  mv "$tmp" "$link"
  if [ ! -d "$link" ] || [ -L "$link" ]; then
    die "$label: не удалось заменить ссылку на локальный каталог"
  fi
  say "$label: теперь локально ($link); копия на D: осталась как резерв: $target"
}

move_dir_local "$DATA_DIR" "Данные/сессии OpenCode"
move_dir_local "$STATE_DIR" "Состояние TUI OpenCode"

if [ "$QUIET" != 1 ]; then
  if [ -f "$DATA_DIR/opencode.db" ]; then
    say "База сессий: $DATA_DIR/opencode.db"
  fi
  say "Готово. OpenCode снова использует локальный ext4 (без FUSE/NTFS-зависаний)."
fi
