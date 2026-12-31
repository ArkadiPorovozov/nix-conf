#!/usr/bin/env node
// Repair migrated OpenCode state on NixOS without touching a running OpenCode:
//   - rewrite Windows workspace paths (D:/..., D:\...) in opencode.db and
//     ~/.local/state/opencode JSON files to /mnt/d/...;
//   - clear stale "suspended" markers left by a closed Windows OpenCode, so
//     NixOS startup does not auto-resume the last interrupted/free-limit chat;
//   - drop auto-opened TUI tabs pointing to giant sessions (thousands of
//     messages: they freeze the TUI and endless "Compacting" hits free-tier
//     limits). Chat history in the DB is kept intact.
//
// Usage: node opencode-state-fix.js [--quiet] <opencode.db> <stateDir> <mountRoot>
// On success writes <stateDir>/.win98-state-fixed-v1 (used by the opencode wrapper).
const fs = require('fs');
const path = require('path');

const MARKER = '.win98-state-fixed-v1';

const args = process.argv.slice(2);
let quiet = false;
const pos = [];
for (const arg of args) {
  if (arg === '--quiet') quiet = true;
  else pos.push(arg);
}
if (pos.length !== 3) {
  console.error('usage: opencode-state-fix.js [--quiet] <opencode.db> <stateDir> <mountRoot>');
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
let dbPaths = 0;
let suspendedCleared = 0;
let dbOk = true;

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
        `  DB OpenCode: обновлено путей: ${dbPaths}; снято зависших сессий: ${suspendedCleared}; огромных сессий: ${giantSessions.size}`,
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
    fs.writeFileSync(path.join(stateDir, MARKER), 'v1\n');
  } catch (err) {
    if (!quiet) console.error(`  не записан маркер ${MARKER}: ${err.message}`);
  }
} else {
  process.exitCode = 1;
}
