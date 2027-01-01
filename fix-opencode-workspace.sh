#!/usr/bin/env bash
# Fix OpenCode workspaces migrated from Windows: paths like D:\d\nix conf
# become the NixOS mount point of D: -> /mnt/d/d/nix conf. Also clears stale
# suspended-session markers (so startup does not auto-resume the last
# interrupted/free-limit chat), interrupts in-flight sessions/jobs/tools/assistant
# messages left by an abrupt close, and drops giant-session tabs (chat history in
# the DB is kept). Close OpenCode first; sudo is used only to mount D: at /mnt/d.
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
  || pgrep -u "$USER_NAME" -f 'libexec/opencode' >/dev/null 2>&1; then
  die "OpenCode сейчас запущен. Закрой его (все окна/сервер) и повтори команду."
fi

[ -f "$DB" ] || die "Не найдена база OpenCode: $DB"
command -v node >/dev/null 2>&1 || die "Не найден node (nodejs)."
node -e "require('node:sqlite')" >/dev/null 2>&1 || die "Нужен Node.js с модулем node:sqlite."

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
  local line dev label fstype mp real_label p base d name majmin file lbl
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

mount_is_writable() {
  mount_is_rw || return 1
  local probe
  probe="$(mktemp "$MOUNT_D/.fix-opencode-write.XXXXXX" 2>/dev/null)" || return 1
  rm -f "$probe" 2>/dev/null || true
  return 0
}

detach_mount() {
  local was_ro="${1:-0}"
  sudo umount "$MOUNT_D" 2>/dev/null && return 0
  if [ "$was_ro" = 1 ]; then
    sudo umount -l "$MOUNT_D" 2>/dev/null && return 0
  fi
  return 1
}

if mount_is_real; then
  if mount_is_rw && mount_is_writable; then
    say "D: уже смонтирован в $MOUNT_D на запись."
  else
    WAS_RO=0
    if mount_is_rw; then
      say "$MOUNT_D смонтирован, но писать в него нельзя — перемонтирую..."
    else
      WAS_RO=1
      say "$MOUNT_D смонтирован только для чтения — отмонтирую и пробую запись..."
    fi
    detach_mount "$WAS_RO" || die "Не удалось отмонтировать $MOUNT_D — закрой файлы на D: и повтори."
  fi
fi

if ! mount_is_real; then
  if [ -n "${MOUNT_D_DEV:-}" ]; then
    [ -b "$MOUNT_D_DEV" ] || die "MOUNT_D_DEV=$MOUNT_D_DEV не является блочным устройством."
    DEV="$MOUNT_D_DEV"
  else
    DEV="$(find_d_device || true)"
  fi
  if [ -z "$DEV" ]; then
    [ -n "${MOUNT_D_DEV:-}" ] || lsblk -o NAME,SIZE,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null | sed 's/^/  /' >&2 || true
    die "Не найден NTFS-раздел D: (метка «Новый том»). Укажи раздел вручную: MOUNT_D_DEV=/dev/nvme0n1p3 ..."
  fi
  while IFS= read -r CUR; do
    [ -n "$CUR" ] || continue
    [ "$CUR" = "$MOUNT_D" ] && continue
    mountpoint -q "$CUR" 2>/dev/null || continue
    say "D: уже смонтирован в «$CUR»; отмонтирую перед переносом в $MOUNT_D..."
    LC_ALL=C udisksctl unmount -b "$DEV" --no-user-interaction >/dev/null 2>&1 || true
    if mountpoint -q "$CUR" 2>/dev/null; then
      sudo umount "$CUR" || die "Не удалось отмонтировать «$CUR» — закрой файлы на D: и повтори."
    fi
  done < <(lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null || true)
  say "Монтирую D: ($DEV) в $MOUNT_D на запись..."
  sudo mkdir -p "$MOUNT_D"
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
  try_rw_mount() {
    local desc="$1"; shift
    try_mount "$desc" "$@" || true
    if mount_is_real && ! mount_is_rw; then
      say "$desc: смонтировался только для чтения — отмонтирую и пробую дальше."
      detach_mount 1 || true
    elif mount_is_real && ! mount_is_writable; then
      say "$desc: запись от пользователя недоступна — отмонтирую и пробую дальше."
      detach_mount 0 || true
    fi
  }
  if ! mount_is_real; then
    try_rw_mount "ntfs3 (force)" mount -t ntfs3 -o "$NTFS3_OPTS" "$DEV" "$MOUNT_D"
  fi
  if ! mount_is_real; then
    try_rw_mount "ntfs-3g (recover)" mount -t ntfs-3g -o "${MOUNT_OPTS},recover" "$DEV" "$MOUNT_D"
  fi
  if ! mount_is_real; then
    say "ntfs-3g не смонтировал D: на запись; пробую remove_hiberfile (если том hibernated, сохранённая сессия Windows на нём будет потеряна)."
    try_rw_mount "ntfs-3g (remove_hiberfile)" mount -t ntfs-3g -o "${MOUNT_OPTS},recover,remove_hiberfile" "$DEV" "$MOUNT_D"
  fi
  if ! mount_is_real; then
    printf '%s' "$MOUNT_ERRORS" | sed 's/^/  ошибка: /' >&2
    die "Не удалось смонтировать D: в $MOUNT_D на запись (read-only не оставляю)."
  fi
fi

mount_is_real || die "$MOUNT_D не является точкой монтирования."
if ! mount_is_rw || ! mount_is_writable; then
  detach_mount 0 || detach_mount 1 || true
  die "D: не удалось сделать доступным на запись для пользователя $(id -un)."
fi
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
const maxTabMessages = Number(process.env.OPENCODE_MAX_TAB_MESSAGES || 2500) || 2500;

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
let suspended = 0;
let staleSessions = 0;
let staleCompactions = 0;
let interruptedAssistants = 0;
let interruptedTools = 0;
let interruptedCompactions = 0;
let interruptedShells = 0;
let interruptedJobs = 0;
const now = Date.now();
const giantSessions = new Map();

function parseJsonObject(text) {
  if (typeof text !== 'string') return null;
  try {
    const value = JSON.parse(text);
    return value && typeof value === 'object' && !Array.isArray(value) ? value : null;
  } catch {
    return null;
  }
}

function completionStamp(time) {
  let t = now;
  if (time && typeof time === 'object') {
    for (const v of Object.values(time)) {
      if (typeof v === 'number' && Number.isFinite(v) && v > t) t = v;
    }
  }
  return t;
}

function repairToolPart(part) {
  if (!part || typeof part !== 'object' || part.type !== 'tool') return false;
  const st = part.state;
  if (!st || typeof st !== 'object') return false;
  if (st.status !== 'running' && st.status !== 'streaming') return false;
  part.state = {
    ...st,
    status: 'error',
    input: st.input && typeof st.input === 'object' ? st.input : {},
    error: { type: 'aborted', message: 'Tool execution interrupted' },
  };
  if (!part.time || typeof part.time !== 'object') part.time = { created: now };
  if (part.time.completed == null) part.time.completed = completionStamp(part.time);
  return true;
}

function repairAssistantData(data) {
  let changed = false;
  if (Array.isArray(data.content)) {
    for (const item of data.content) {
      if (repairToolPart(item)) {
        interruptedTools++;
        changed = true;
      }
    }
  }
  if (!data.time || typeof data.time !== 'object') data.time = { created: now };
  if (data.time.completed == null) {
    data.time.completed = completionStamp(data.time);
    delete data.retry;
    if (data.finish == null) data.finish = 'error';
    if (data.error == null) data.error = { type: 'aborted', message: 'Step interrupted' };
    interruptedAssistants++;
    changed = true;
  }
  return changed;
}
const db = new DatabaseSync(dbPath);
db.exec('PRAGMA busy_timeout = 5000;');
const tableExists = (name) =>
  Boolean(db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name));
const columnExists = (table, column) =>
  db.prepare(`PRAGMA table_info("${table}")`).all().some((c) => c.name === column);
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
    if (!tableExists(table) || !columnExists(table, col)) continue;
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
  for (const table of ['session_v2', 'session']) {
    if (!tableExists(table)) continue;
    const sets = [];
    const conds = [];
    for (const col of ['time_suspended', 'resume_attempts', 'doorbell']) {
      if (!columnExists(table, col)) continue;
      if (col === 'time_suspended') {
        sets.push('time_suspended = NULL');
        conds.push('time_suspended IS NOT NULL');
      } else {
        sets.push(`${col} = 0`);
        conds.push(`${col} <> 0`);
      }
    }
    if (!sets.length) continue;
    const res = db.prepare(`UPDATE "${table}" SET ${sets.join(', ')} WHERE ${conds.join(' OR ')}`).run();
    suspended += Number(res.changes || 0);
  }
  if (tableExists('session_v2') && columnExists('session_v2', 'time_compacting')) {
    const res = db.prepare('UPDATE session_v2 SET time_compacting = NULL WHERE time_compacting IS NOT NULL').run();
    staleCompactions += Number(res.changes || 0);
  }
  if (tableExists('session_v2') && columnExists('session_v2', 'time_busy') && columnExists('session_v2', 'time_idle') && columnExists('session_v2', 'idle_outcome')) {
    const sets = ['time_idle = max(?, coalesce(time_busy, ?))', "idle_outcome = 'interrupted'"];
    if (columnExists('session_v2', 'time_compacting')) sets.push('time_compacting = NULL');
    if (columnExists('session_v2', 'time_suspended')) sets.push('time_suspended = NULL');
    if (columnExists('session_v2', 'resume_attempts')) sets.push('resume_attempts = 0');
    if (columnExists('session_v2', 'doorbell')) sets.push('doorbell = 0');
    const res = db.prepare(
      `UPDATE session_v2 SET ${sets.join(', ')} \
       WHERE time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle)`,
    ).run(now, now);
    staleSessions += Number(res.changes || 0);
  }
  if (tableExists('job') && columnExists('job', 'status')) {
    const rows = db.prepare("SELECT notification_id, error FROM job WHERE status = 'running'").all();
    const sets = ["status = 'error'", 'error = ?'];
    if (columnExists('job', 'time_updated')) sets.push('time_updated = ?');
    const upd = db.prepare(`UPDATE job SET ${sets.join(', ')} WHERE notification_id = ?`);
    for (const r of rows) {
      const msg = typeof r.error === 'string' && r.error.trim() ? r.error : 'Interrupted by server restart.';
      if (columnExists('job', 'time_updated')) upd.run(msg, now, r.notification_id);
      else upd.run(msg, r.notification_id);
      interruptedJobs++;
    }
  }
  if (tableExists('session_part') && columnExists('session_part', 'data')) {
    const rows = db.prepare("SELECT rowid AS rid, data FROM session_part WHERE type = 'tool' AND json_valid(data) AND json_extract(data, '$.state.status') IN ('running', 'streaming')").all();
    const hasUpdated = columnExists('session_part', 'time_updated');
    const upd = hasUpdated
      ? db.prepare('UPDATE session_part SET data = ?, time_updated = ? WHERE rowid = ?')
      : db.prepare('UPDATE session_part SET data = ? WHERE rowid = ?');
    for (const r of rows) {
      const part = parseJsonObject(r.data);
      if (!part || !repairToolPart(part)) continue;
      if (hasUpdated) upd.run(JSON.stringify(part), now, r.rid);
      else upd.run(JSON.stringify(part), r.rid);
      interruptedTools++;
    }
  }
  if (tableExists('session_message') && columnExists('session_message', 'data')) {
    const msgQueries = [
      `SELECT rowid AS rid, type, data FROM session_message
       WHERE type = 'assistant' AND json_valid(data)
         AND (json_extract(data, '$.time.completed') IS NULL
           OR (json_type(data, '$.content') = 'array' AND EXISTS (
             SELECT 1 FROM json_each(data, '$.content') j
             WHERE json_extract(j.value, '$.state.status') IN ('running', 'streaming')
           )))`,
      `SELECT rowid AS rid, type, data FROM session_message
       WHERE type = 'compaction' AND json_valid(data) AND json_extract(data, '$.status') = 'running'`,
      `SELECT rowid AS rid, type, data FROM session_message
       WHERE type = 'shell' AND json_valid(data) AND json_extract(data, '$.status') = 'running'`,
    ];
    const hasUpdated = columnExists('session_message', 'time_updated');
    const upd = hasUpdated
      ? db.prepare('UPDATE session_message SET data = ?, time_updated = ? WHERE rowid = ?')
      : db.prepare('UPDATE session_message SET data = ? WHERE rowid = ?');
    for (const sql of msgQueries) {
      for (const r of db.prepare(sql).all()) {
        const data = parseJsonObject(r.data);
        if (!data) continue;
        let changed = false;
        if (r.type === 'assistant') {
          changed = repairAssistantData(data);
        } else if (r.type === 'compaction') {
          data.status = 'failed';
          if (data.error == null) data.error = { type: 'compaction.interrupted', message: 'Compaction was interrupted' };
          interruptedCompactions++;
          changed = true;
        } else if (r.type === 'shell') {
          data.status = 'killed';
          if (!data.time || typeof data.time !== 'object') data.time = { created: now };
          if (data.time.completed == null) data.time.completed = completionStamp(data.time);
          interruptedShells++;
          changed = true;
        }
        if (!changed) continue;
        if (hasUpdated) upd.run(JSON.stringify(data), now, r.rid);
        else upd.run(JSON.stringify(data), r.rid);
      }
    }
  }
  if (tableExists('session_message') && columnExists('session_message', 'session_id')) {
    const rows = db.prepare('SELECT session_id, count(*) AS c FROM session_message GROUP BY session_id HAVING c > ?').all(maxTabMessages);
    for (const r of rows) if (r.session_id) giantSessions.set(r.session_id, r.c);
  }
  db.exec('COMMIT;');
  console.log(`  DB: ?????: ${total}; suspended: ${suspended}; ??????????? busy-??????: ${staleSessions}; ???????? assistant: ${interruptedAssistants}, ????????????: ${interruptedTools}, compaction: ${interruptedCompactions}, shell: ${interruptedShells}, jobs: ${interruptedJobs}; time_compacting: ${staleCompactions}; ???????? ??????: ${giantSessions.size}`);
  const rows = db.prepare("SELECT worktree FROM project WHERE worktree LIKE ? ORDER BY time_active DESC LIMIT 8").all(mountRoot + '/%');
  for (const r of rows) console.log('  проект: ' + r.worktree);
} catch (err) {
  try { db.exec('ROLLBACK;'); } catch {}
  db.close();
  throw err;
}
db.close();

function pruneTabs(root) {
  let changed = false;
  let removed = 0;
  const walk = (node) => {
    if (Array.isArray(node)) return node.map(walk);
    if (!node || typeof node !== 'object') return node;
    const out = {};
    for (const [key, val] of Object.entries(node)) {
      if (key === 'tabs' && Array.isArray(val)) {
        const kept = val.filter((entry) => {
          const id = entry && typeof entry === 'object' ? entry.sessionID || entry.sessionId || null : null;
          if (id && giantSessions.has(id)) {
            removed++;
            console.log(`  убрана вкладка огромной сессии ${id} (${giantSessions.get(id)} сообщений)`);
            return false;
          }
          return true;
        });
        if (kept.length !== val.length) changed = true;
        out[key] = kept;
      } else {
        out[key] = walk(val);
      }
    }
    return out;
  };
  const value = walk(root);
  return { value, changed, removed };
}

let jsonFiles = 0;
let tabsRemoved = 0;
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
      if (!/(?:^|[^A-Za-z])[Dd]:[\\/]/.test(raw) && ent.name !== 'tabs.json') continue;
      let parsed;
      try { parsed = JSON.parse(raw); } catch { continue; }
      const rewritten = walkJson(parsed);
      let nextValue = rewritten.value;
      let changed = rewritten.changed;
      const pruned = pruneTabs(nextValue);
      if (pruned.changed) {
        nextValue = pruned.value;
        changed = true;
        tabsRemoved += pruned.removed;
      }
      if (changed) {
        if (!fs.existsSync(p + '.bak-workspace')) fs.writeFileSync(p + '.bak-workspace', raw);
        const tmp = p + '.tmp-' + process.pid;
        fs.writeFileSync(tmp, JSON.stringify(nextValue), { mode: st.mode & 0o777 });
        fs.renameSync(tmp, p);
        jsonFiles++;
      }
    }
  }
}
processDir(stateDir);
fs.mkdirSync(stateDir, { recursive: true });
fs.writeFileSync(path.join(stateDir, '.win98-state-fixed-v2'), 'v2\n');
try { fs.unlinkSync(path.join(stateDir, '.win98-state-fixed-v1')); } catch {}
console.log(`  Состояние: обновлено JSON-файлов: ${jsonFiles}; убрано вкладок: ${tabsRemoved}`);
NODE

say "Готово. Запусти OpenCode: рабочие пространства с D: теперь указывают на $MOUNT_D."
say "Проверь проект $MOUNT_D/d/nix conf и удали D:\\opencode-migration, если ещё не удалил."
