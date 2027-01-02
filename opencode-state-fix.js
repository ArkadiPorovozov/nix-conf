#!/usr/bin/env node
// Repair migrated OpenCode state on NixOS without touching a running OpenCode:
//   - rewrite Windows workspace paths (D:/..., D:\...) in opencode.db and
//     ~/.local/state/opencode JSON files to /mnt/d/...;
//   - clear stale "suspended" markers left by a closed Windows OpenCode, so
//     NixOS startup does not auto-resume the last interrupted/free-limit chat;
//   - repair in-flight state left by an abrupt close/crash: busy sessions
//     without a later idle timestamp, running background jobs, running or
//     streaming tool parts, incomplete assistant messages and interrupted
//     compactions. Without this the TUI keeps showing "thinking" forever;
//   - drop auto-opened TUI tabs pointing to giant sessions (thousands of
//     messages: they freeze the TUI and endless "Compacting" hits free-tier
//     limits). Chat history in the DB is kept intact.
//
// Usage: node opencode-state-fix.js [--quiet] [--quick] <opencode.db> <stateDir> <mountRoot>
// --quick scans only in-flight rows around the newest message; used by the
// opencode wrapper on every launch after an abrupt close. Full mode is kept
// for rebuild/repair scripts. On success writes <stateDir>/.win98-state-fixed-v2.
const fs = require('fs');
const path = require('path');

const MARKER = '.win98-state-fixed-v2';

const args = process.argv.slice(2);
let quiet = false;
let quick = false;
const pos = [];
for (const arg of args) {
  if (arg === '--quiet') quiet = true;
  else if (arg === '--quick') quick = true;
  else pos.push(arg);
}
if (pos.length !== 3) {
  console.error('usage: opencode-state-fix.js [--quiet] [--quick] <opencode.db> <stateDir> <mountRoot>');
  process.exit(2);
}
const [dbPath, stateDir, mountArg] = pos;
const mountRoot = mountArg.replace(/\/+$/, '') || '/mnt/d';
const maxTabMessages = (() => {
  const n = Number(process.env.OPENCODE_MAX_TAB_MESSAGES || 2500);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : 2500;
})();

function rewritePath(value) {
  if (typeof value !== 'string') return value;
  if (!/^[Dd]:[\\/]/.test(value)) return value;
  const rest = value.slice(3).replace(/\\/g, '/').replace(/^\/+/, '');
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

const giantSessions = new Map();
const now = Date.now();
let dbPaths = 0;
let suspendedCleared = 0;
let staleSessions = 0;
let staleCompactionsCleared = 0;
let interruptedAssistants = 0;
let interruptedTools = 0;
let interruptedCompactions = 0;
let interruptedShells = 0;
let interruptedJobs = 0;
let dbOk = true;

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

// In-flight tool part left by a closed OpenCode: mark it interrupted so the
// session no longer renders a permanently running tool. V2 part schema uses
// an error object and time.completed; the keyed metadata/content are kept.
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

if (fs.existsSync(dbPath)) {
  try {
    const { DatabaseSync } = require('node:sqlite');
    const db = new DatabaseSync(dbPath);
    db.exec('PRAGMA busy_timeout = 5000;');
    const tableExists = (name) =>
      Boolean(db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name));
    const columnExists = (table, column) =>
      db
        .prepare(`PRAGMA table_info("${table}")`)
        .all()
        .some((c) => c.name === column);

    // In-flight state from an abrupt close always sits near the newest
    // message, so --quick can restrict the expensive JSON scans to the last
    // week relative to the DB's own newest message (works even after long
    // idle periods and avoids multi-second startup delays on giant chats).
    let quickCutoff = null;
    if (
      quick &&
      tableExists('session_message') &&
      columnExists('session_message', 'time_created')
    ) {
      const mx = db.prepare('SELECT max(time_created) AS mx FROM session_message').get();
      const newest = mx && typeof mx.mx === 'number' ? mx.mx : now;
      quickCutoff = newest - 7 * 24 * 60 * 60 * 1000;
    }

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
      for (const [table, column] of targets) {
        if (!tableExists(table) || !columnExists(table, column)) continue;
        const rows = db
          .prepare(
            `SELECT rowid AS rid, "${column}" AS val FROM "${table}" WHERE typeof("${column}") = 'text'`,
          )
          .all();
        const upd = db.prepare(`UPDATE "${table}" SET "${column}" = ? WHERE rowid = ?`);
        for (const r of rows) {
          const nv = rewritePath(r.val);
          if (nv !== r.val) {
            upd.run(nv, r.rid);
            dbPaths++;
          }
        }
      }

      // Same fields OpenCode clears when abandoning a dead session tree: a
      // suspended session is auto-resumed with startImmediately on startup.
      for (const table of ['session_v2', 'session']) {
        if (!tableExists(table)) continue;
        const sets = [];
        const conds = [];
        for (const column of ['time_suspended', 'resume_attempts', 'doorbell']) {
          if (!columnExists(table, column)) continue;
          if (column === 'time_suspended') {
            sets.push('time_suspended = NULL');
            conds.push('time_suspended IS NOT NULL');
          } else {
            sets.push(`${column} = 0`);
            conds.push(`${column} <> 0`);
          }
        }
        if (sets.length === 0) continue;
        const res = db
          .prepare(`UPDATE "${table}" SET ${sets.join(', ')} WHERE ${conds.join(' OR ')}`)
          .run();
        suspendedCleared += Number(res.changes || 0);
      }

      // A closed OpenCode cannot still be compacting: clear the lock/timer.
      if (tableExists('session_v2') && columnExists('session_v2', 'time_compacting')) {
        const res = db
          .prepare('UPDATE session_v2 SET time_compacting = NULL WHERE time_compacting IS NOT NULL')
          .run();
        staleCompactionsCleared += Number(res.changes || 0);
      }

      // Busy without a newer idle timestamp means the process died mid-turn.
      // Set idle to now (time_idle >= time_busy => not busy), record the
      // interrupted outcome and clear resume/compaction flags.
      if (
        tableExists('session_v2') &&
        columnExists('session_v2', 'time_busy') &&
        columnExists('session_v2', 'time_idle') &&
        columnExists('session_v2', 'idle_outcome')
      ) {
        const sets = ['time_idle = max(?, coalesce(time_busy, ?))', "idle_outcome = 'interrupted'"];
        if (columnExists('session_v2', 'time_compacting')) sets.push('time_compacting = NULL');
        if (columnExists('session_v2', 'time_suspended')) sets.push('time_suspended = NULL');
        if (columnExists('session_v2', 'resume_attempts')) sets.push('resume_attempts = 0');
        if (columnExists('session_v2', 'doorbell')) sets.push('doorbell = 0');
        const res = db
          .prepare(
            `UPDATE session_v2 SET ${sets.join(', ')} \
             WHERE time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle)`,
          )
          .run(now, now);
        staleSessions += Number(res.changes || 0);
      }

      // Background jobs persisted as running cannot survive a restart of the
      // process that owned them; surface them as failed instead of spinning.
      if (tableExists('job') && columnExists('job', 'status')) {
        const rows = db.prepare("SELECT notification_id, error FROM job WHERE status = 'running'").all();
        const sets = ["status = 'error'", 'error = ?'];
        if (columnExists('job', 'time_updated')) sets.push('time_updated = ?');
        const upd = db.prepare(
          `UPDATE job SET ${sets.join(', ')} WHERE notification_id = ?`,
        );
        for (const r of rows) {
          const msg =
            typeof r.error === 'string' && r.error.trim()
              ? r.error
              : 'Interrupted by server restart.';
          if (columnExists('job', 'time_updated')) upd.run(msg, now, r.notification_id);
          else upd.run(msg, r.notification_id);
          interruptedJobs++;
        }
      }

      // Tool parts stored in the V2 parts table.
      if (tableExists('session_part') && columnExists('session_part', 'data')) {
        const useRecent =
          quickCutoff != null &&
          columnExists('session_part', 'session_id') &&
          tableExists('session_message') &&
          columnExists('session_message', 'time_created') &&
          columnExists('session_message', 'session_id');
        const rows = useRecent
          ? db
              .prepare(
                "SELECT rowid AS rid, data FROM session_part WHERE type = 'tool' AND session_id IN (SELECT DISTINCT session_id FROM session_message WHERE time_created > ?) AND json_valid(data) AND json_extract(data, '$.state.status') IN ('running', 'streaming')",
              )
              .all(quickCutoff)
          : db
              .prepare(
                "SELECT rowid AS rid, data FROM session_part WHERE type = 'tool' AND json_valid(data) AND json_extract(data, '$.state.status') IN ('running', 'streaming')",
              )
              .all();
        const upd = columnExists('session_part', 'time_updated')
          ? db.prepare('UPDATE session_part SET data = ?, time_updated = ? WHERE rowid = ?')
          : db.prepare('UPDATE session_part SET data = ? WHERE rowid = ?');
        for (const r of rows) {
          const part = parseJsonObject(r.data);
          if (!part || !repairToolPart(part)) continue;
          if (columnExists('session_part', 'time_updated')) {
            upd.run(JSON.stringify(part), now, r.rid);
          } else {
            upd.run(JSON.stringify(part), r.rid);
          }
          interruptedTools++;
        }
      }

      // Messages: incomplete assistants (with embedded running tools),
      // running compactions and running shell records.
      if (tableExists('session_message') && columnExists('session_message', 'data')) {
        const recentCond = quickCutoff != null ? ' AND time_created > ?' : '';
        const msgQueries = [
          `SELECT rowid AS rid, type, data FROM session_message
           WHERE type = 'assistant' AND json_valid(data)${recentCond}
             AND (json_extract(data, '$.time.completed') IS NULL
               OR (json_type(data, '$.content') = 'array' AND EXISTS (
                 SELECT 1 FROM json_each(data, '$.content') j
                 WHERE json_extract(j.value, '$.state.status') IN ('running', 'streaming')
               )))`,
          `SELECT rowid AS rid, type, data FROM session_message
           WHERE type = 'compaction' AND json_valid(data) AND json_extract(data, '$.status') = 'running'${recentCond}`,
          `SELECT rowid AS rid, type, data FROM session_message
           WHERE type = 'shell' AND json_valid(data) AND json_extract(data, '$.status') = 'running'${recentCond}`,
        ];
        const upd = columnExists('session_message', 'time_updated')
          ? db.prepare('UPDATE session_message SET data = ?, time_updated = ? WHERE rowid = ?')
          : db.prepare('UPDATE session_message SET data = ? WHERE rowid = ?');
        for (const sql of msgQueries) {
          const bound = quickCutoff != null ? db.prepare(sql).all(quickCutoff) : db.prepare(sql).all();
          for (const r of bound) {
            const data = parseJsonObject(r.data);
            if (!data) continue;
            let changed = false;
            if (r.type === 'assistant') {
              changed = repairAssistantData(data);
            } else if (r.type === 'compaction') {
              data.status = 'failed';
              if (data.error == null) {
                data.error = { type: 'compaction.interrupted', message: 'Compaction was interrupted' };
              }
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
            if (columnExists('session_message', 'time_updated')) {
              upd.run(JSON.stringify(data), now, r.rid);
            } else {
              upd.run(JSON.stringify(data), r.rid);
            }
          }
        }
      }

      if (tableExists('session_message') && columnExists('session_message', 'session_id')) {
        const rows = db
          .prepare(
            'SELECT session_id, count(*) AS c FROM session_message GROUP BY session_id HAVING c > ?',
          )
          .all(maxTabMessages);
        for (const r of rows) {
          if (r.session_id) giantSessions.set(r.session_id, r.c);
        }
      }
      db.exec('COMMIT;');
    } catch (err) {
      try {
        db.exec('ROLLBACK;');
      } catch {}
      db.close();
      throw err;
    }
    db.close();
    if (!quiet) {
      console.log(
        `  DB OpenCode: ?????: ${dbPaths}; suspended: ${suspendedCleared}; ??????????? busy-??????: ${staleSessions}; ???????? assistant: ${interruptedAssistants}, ????????????: ${interruptedTools}, compaction: ${interruptedCompactions}, shell: ${interruptedShells}, jobs: ${interruptedJobs}; time_compacting: ${staleCompactionsCleared}; ???????? ??????: ${giantSessions.size}`,
      );
    }
  } catch (err) {
    dbOk = false;
    if (!quiet) console.error(`  DB OpenCode пропущена: ${err.message}`);
  }
}

function pruneTabs(root) {
  let changed = false;
  let removed = 0;
  const walk = (node) => {
    if (Array.isArray(node)) {
      return node.map(walk);
    }
    if (!node || typeof node !== 'object') return node;
    const out = {};
    for (const [key, val] of Object.entries(node)) {
      if (key === 'tabs' && Array.isArray(val)) {
        const kept = val.filter((entry) => {
          const id =
            entry && typeof entry === 'object'
              ? entry.sessionID || entry.sessionId || null
              : null;
          if (id && giantSessions.has(id)) {
            removed++;
            if (!quiet) {
              console.log(
                `  убрана вкладка огромной сессии ${id} (${giantSessions.get(id)} сообщений)`,
              );
            }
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

let stateFiles = 0;
let statePaths = 0;
let tabsRemoved = 0;
let stateFailed = false;

function processDir(dir) {
  if (!fs.existsSync(dir)) return;
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch (err) {
    stateFailed = true;
    if (!quiet) console.error(`  состояние ${dir} пропущено: ${err.message}`);
    return;
  }
  for (const ent of entries) {
    const p = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      if (ent.name === 'locks' || ent.name === 'pty' || ent.name === 'prompt-media') continue;
      processDir(p);
      continue;
    }
    if (!ent.isFile() || !ent.name.endsWith('.json')) continue;
    try {
      const st = fs.statSync(p);
      if (st.size > 50 * 1024 * 1024) continue;
      const raw = fs.readFileSync(p, 'utf8');
      if (!/(?:^|[^A-Za-z])[Dd]:[\\/]/.test(raw) && ent.name !== 'tabs.json') continue;
      let parsed;
      try {
        parsed = JSON.parse(raw);
      } catch {
        continue;
      }
      const rewritten = walkJson(parsed);
      let nextValue = rewritten.value;
      let changed = rewritten.changed;
      let pathsHere = 0;
      if (rewritten.changed) {
        try {
          const beforeCount = JSON.stringify(parsed).match(/[Dd]:[\\/]/g);
          const afterCount = JSON.stringify(nextValue).match(/[Dd]:[\\/]/g);
          pathsHere = Math.max(
            0,
            (beforeCount ? beforeCount.length : 0) - (afterCount ? afterCount.length : 0),
          );
        } catch {}
      }
      const pruned = pruneTabs(nextValue);
      if (pruned.changed) {
        nextValue = pruned.value;
        changed = true;
        tabsRemoved += pruned.removed;
      }
      if (!changed) continue;
      const backup = p + '.bak-workspace';
      if (!fs.existsSync(backup)) fs.writeFileSync(backup, raw);
      const tmp = p + '.tmp-' + process.pid;
      fs.writeFileSync(tmp, JSON.stringify(nextValue), { mode: st.mode & 0o777 });
      fs.renameSync(tmp, p);
      stateFiles++;
      statePaths += pathsHere;
    } catch (err) {
      stateFailed = true;
      if (!quiet) console.error(`  состояние ${p} пропущено: ${err.message}`);
    }
  }
}

processDir(stateDir);
if (!quiet) {
  console.log(
    `  Состояние OpenCode: обновлено файлов: ${stateFiles}, путей: ${statePaths}, убрано вкладок: ${tabsRemoved}`,
  );
}

if (dbOk && !stateFailed) {
  try {
    fs.mkdirSync(stateDir, { recursive: true });
    fs.writeFileSync(path.join(stateDir, MARKER), 'v2\n');
    try { fs.unlinkSync(path.join(stateDir, '.win98-state-fixed-v1')); } catch {}
  } catch (err) {
    if (!quiet) console.error(`  не записан маркер ${MARKER}: ${err.message}`);
  }
} else {
  process.exitCode = 1;
}
