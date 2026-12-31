#!/usr/bin/env bash
# Fix OpenCode workspaces migrated from Windows: paths like D:\d\nix conf
# become the NixOS mount point of D: -> /mnt/d/d/nix conf.
# Updates the SQLite database (projects/worktrees/sessions) and TUI state.
# Close OpenCode first; the script asks sudo only to mount D: at /mnt/d.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/fix-opencode-workspace.sh | bash
set -euo pipefail

USER_NAME="$(id -un)"
MOUNT_D="${OPENCODE_D_MOUNT:-/mnt/d}"
DATA_DIR="$HOME/.local/share/opencode"
STATE_DIR="$HOME/.local/state/opencode"
DB="$DATA_DIR/opencode.db"

say() { printf '  %s\n' "$*"; }
die() { printf 'fix-opencode-workspace: %s\n' "$*" >&2; exit 1; }

if pgrep -u "$USER_NAME" -x opencode >/dev/null 2>&1 \
  || pgrep -u "$USER_NAME" -f '/opencode/bin/opencode' >/dev/null 2>&1; then
  die "OpenCode сейчас запущен. Закрой его (все окна/сервер) и повтори команду."
fi

[ -f "$DB" ] || die "Не найдена база OpenCode: $DB"
command -v node >/dev/null 2>&1 || die "Не найден node (nodejs)."
node -e "require('node:sqlite')" >/dev/null 2>&1 || die "Нужен Node.js с модулем node:sqlite."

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

if ! mount_is_real; then
  DEV="$(find_d_device || true)"
  [ -n "$DEV" ] || die "Не найден NTFS-раздел D: (метка «Новый том»)."
  CUR="$(lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null | sed -n '1p' || true)"
  if [ -n "$CUR" ] && [ "$CUR" != "$MOUNT_D" ]; then
    say "D: уже смонтирован в «$CUR»; отмонтирую перед переносом в $MOUNT_D..."
    LC_ALL=C udisksctl unmount -b "$DEV" --no-user-interaction >/dev/null 2>&1 || true
    if mountpoint -q "$CUR" 2>/dev/null; then
      sudo umount "$CUR" || die "Не удалось отмонтировать «$CUR» — закрой файлы на D: и повтори."
    fi
  fi
  say "Монтирую D: ($DEV) в $MOUNT_D..."
  sudo mkdir -p "$MOUNT_D"
  # Если в fstab уже настроен systemd-automount, обращение к каталогу
  # запускает штатное монтирование. Иначе монтируем вручную.
  ls -A "$MOUNT_D" >/dev/null 2>&1 || true
  if ! mount_is_real; then
    MOUNT_OPTS="uid=$(id -u),gid=$(id -g),umask=022"
    if ! sudo mount "$MOUNT_D" 2>/dev/null; then
      if ! sudo mount -t ntfs3 -o "$MOUNT_OPTS" "$DEV" "$MOUNT_D" 2>/dev/null; then
        sudo mount -t ntfs-3g -o "$MOUNT_OPTS" "$DEV" "$MOUNT_D" \
          || die "Не удалось смонтировать D: в $MOUNT_D (Windows мог оставить NTFS в гибернации/грязном состоянии; выполни powercfg /h off в Windows)."
      fi
    fi
  fi
fi

mount_is_real || die "$MOUNT_D не является точкой монтирования."
[ -r "$MOUNT_D" ] && [ -x "$MOUNT_D" ] || die "Нет доступа к $MOUNT_D."

# Удобный путь ~/D: -> /mnt/d (тогда работает ~/D:/d/nix conf).
LINK_PATH="${OPENCODE_D_LINK:-$HOME/D:}"
if [ -L "$LINK_PATH" ]; then
  ln -sfn "$MOUNT_D" "$LINK_PATH"
elif [ ! -e "$LINK_PATH" ]; then
  ln -s "$MOUNT_D" "$LINK_PATH" 2>/dev/null || true
fi

say "D: смонтирован в $MOUNT_D"
say "Обновляю пути OpenCode: D:/... -> $MOUNT_D/..."

node - "$DB" "$STATE_DIR" "$MOUNT_D" <<'NODE'
const fs = require('fs');
const path = require('path');
const { DatabaseSync } = require('node:sqlite');

const [dbPath, stateDir, mount] = process.argv.slice(2);
const mountRoot = mount.replace(/\/+$/, '');

function rewritePath(value) {
  if (typeof value !== 'string') return value;
  if (!/^[Dd]:[\\/]/.test(value)) return value;
  let rest = value.slice(3).replace(/\\/g, '/').replace(/^\/+/, '');
  return mountRoot + '/' + rest;
}

function walkJson(value) {
  let changed = false;
  let out;
  if (Array.isArray(value)) {
    out = value.map((item) => {
      const r = walkJson(item);
      if (r.changed) changed = true;
      return r.value;
    });
  } else if (value && typeof value === 'object') {
    out = {};
    for (const [k, v] of Object.entries(value)) {
      const nk = rewritePath(k);
      if (nk !== k) changed = true;
      const r = walkJson(v);
      if (r.changed) changed = true;
      out[nk] = r.value;
    }
  } else {
    out = rewritePath(value);
    if (out !== value) changed = true;
  }
  return { value: out, changed };
}

let total = 0;
const db = new DatabaseSync(dbPath);
db.exec('PRAGMA busy_timeout = 5000;');
const targets = [
  ['project', 'worktree'],
  ['worktree', 'directory'],
  ['project_directory', 'directory'],
  ['session_v2', 'directory'],
  ['session_v2', 'path'],
  ['session', 'directory'],
  ['session', 'path'],
  ['artifact', 'directory'],
  ['automation', 'directory'],
];

db.exec('BEGIN IMMEDIATE;');
try {
  for (const [table, col] of targets) {
    let exists = false;
    try {
      db.prepare(`SELECT 1 FROM "${table}" LIMIT 1`).get();
      exists = true;
    } catch {}
    if (!exists) continue;
    const rows = db.prepare(`SELECT rowid AS rid, "${col}" AS val FROM "${table}" WHERE typeof("${col}") = 'text'`).all();
    const upd = db.prepare(`UPDATE "${table}" SET "${col}" = ? WHERE rowid = ?`);
    for (const r of rows) {
      const nv = rewritePath(r.val);
      if (nv !== r.val) {
        upd.run(nv, r.rid);
        total++;
      }
    }
  }
  db.exec('COMMIT;');
  console.log(`  DB: обновлено путей: ${total}`);
  const rows = db.prepare("SELECT worktree FROM project WHERE worktree LIKE ? ORDER BY time_active DESC LIMIT 8").all(mountRoot + '/%');
  for (const r of rows) console.log('  проект: ' + r.worktree);
} catch (err) {
  db.exec('ROLLBACK;');
  db.close();
  throw err;
}
db.close();

let jsonFiles = 0;
let jsonChanges = 0;
function processDir(dir) {
  if (!fs.existsSync(dir)) return;
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      if (ent.name === 'locks' || ent.name === 'pty' || ent.name === 'prompt-media') continue;
      processDir(p);
    } else if (ent.isFile() && ent.name.endsWith('.json')) {
      const st = fs.statSync(p);
      if (st.size > 50 * 1024 * 1024) continue;
      const raw = fs.readFileSync(p, 'utf8');
      if (!/D:[\\/]/.test(raw)) continue;
      let parsed;
      try { parsed = JSON.parse(raw); } catch { continue; }
      const next = walkJson(parsed);
      if (next.changed) {
        fs.writeFileSync(p + '.bak-workspace', raw);
        fs.writeFileSync(p, JSON.stringify(next.value));
        jsonFiles++;
        jsonChanges++;
      }
    }
  }
}
processDir(stateDir);
console.log(`  Состояние: обновлено JSON-файлов: ${jsonFiles}`);
NODE

say "Готово. Запусти OpenCode: рабочие пространства с D: теперь указывают на $MOUNT_D."
say "Проверь проект $MOUNT_D/d/nix conf и удали D:\\opencode-migration, если ещё не удалил."
