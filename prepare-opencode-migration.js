#!/usr/bin/env node
// Prepare an OpenCode migration bundle on a shared drive (D:) on Windows.
// The bundle contains config, API keys, auth.json and a consistent online
// backup of opencode.db. It is NOT meant for git; run on Windows:
//
//   node prepare-opencode-migration.js
//   node prepare-opencode-migration.js --out D:\opencode-migration
//
// Then reboot to NixOS and run migrate-opencode.sh from the repo.
'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { DatabaseSync, backup } = require('node:sqlite');

const ENV_KEYS = [
  'TOKENHARBOR_API_KEY',
  'OPENAI_API_KEY',
  'OPENAI_BASE_URL',
  'OPENAI_API_BASE',
  'ANTHROPIC_API_KEY',
  'ANTHROPIC_AUTH_TOKEN',
  'ANTHROPIC_BASE_URL',
  'OPENCODE_API_KEY',
  'OPENROUTER_API_KEY',
  'ORCAROUTER_API_KEY',
  'CHEAPLLM_API_KEY',
  'OLLAMA_HOST',
];

const CHECKSUM_FILES = [
  'config/opencode.jsonc',
  'config/cli.json',
  'config/package.json',
  'config/package-lock.json',
  'config/.gitignore',
  'data/auth.json',
  'data/opencode.db',
  'env.sh',
  'state/kv.json',
  'state/model.json',
  'state/prompt-history.jsonl',
];

function fail(message) {
  throw new Error(message);
}

function parseArgs(argv) {
  let out = 'D:\\opencode-migration';
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--out' || argv[i] === '-o') {
      if (!argv[i + 1]) fail('--out requires a directory');
      out = argv[++i];
    } else if (argv[i] === '--help' || argv[i] === '-h') {
      console.log('Usage: node prepare-opencode-migration.js [--out DIR]');
      process.exit(0);
    } else {
      fail(`unknown argument: ${argv[i]}`);
    }
  }
  return path.resolve(out);
}

function copyEntry(src, dst) {
  if (!fs.existsSync(src)) return false;
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  fs.cpSync(src, dst, { recursive: true, force: true });
  return true;
}

function copySelected(srcDir, dstDir, skip) {
  if (!fs.existsSync(srcDir)) return;
  fs.mkdirSync(dstDir, { recursive: true });
  for (const name of fs.readdirSync(srcDir)) {
    if (skip.has(name)) continue;
    copyEntry(path.join(srcDir, name), path.join(dstDir, name));
  }
}

function shQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

function sha256File(file) {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const stream = fs.createReadStream(file);
    stream.on('error', reject);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('end', () => resolve(hash.digest('hex')));
  });
}

async function backupDatabase(srcDb, dstDb) {
  const src = new DatabaseSync(srcDb, { readOnly: true });
  try {
    await backup(src, dstDb);
  } finally {
    src.close();
  }
  // The destination may inherit WAL mode and leave empty sidecars; the backup
  // is a standalone database, so remove them from the bundle.
  fs.rmSync(`${dstDb}-shm`, { force: true });
  fs.rmSync(`${dstDb}-wal`, { force: true });
}

function replaceDirectory(staging, target) {
  let old = null;
  if (fs.existsSync(target)) {
    old = `${target}.old-${Date.now()}`;
    fs.renameSync(target, old);
  }
  try {
    fs.renameSync(staging, target);
  } catch (err) {
    if (old) fs.renameSync(old, target);
    throw err;
  }
  if (old) fs.rmSync(old, { recursive: true, force: true });
}

async function main() {
  const outDir = parseArgs(process.argv.slice(2));
  const home = os.homedir();
  const cfgDir = path.join(home, '.config', 'opencode');
  const dataDir = path.join(home, '.local', 'share', 'opencode');
  const stateDir = path.join(home, '.local', 'state', 'opencode');

  const srcDb = path.join(dataDir, 'opencode.db');
  if (!fs.existsSync(path.join(cfgDir, 'opencode.jsonc'))) {
    fail(`OpenCode config not found: ${path.join(cfgDir, 'opencode.jsonc')}`);
  }
  if (!fs.existsSync(srcDb)) fail(`OpenCode database not found: ${srcDb}`);
  if (!fs.existsSync(path.join(dataDir, 'auth.json'))) {
    console.warn('[opencode-migration] warning: auth.json not found');
  }
  if (!fs.existsSync(path.parse(outDir).root)) {
    fail(`drive not found: ${path.parse(outDir).root}`);
  }

  const outParent = path.dirname(outDir);
  if (!fs.existsSync(outParent)) fs.mkdirSync(outParent, { recursive: true });
  const staging = `${outDir}.tmp-${process.pid}`;
  fs.rmSync(staging, { recursive: true, force: true });
  fs.mkdirSync(staging, { recursive: true });

  let done = false;
  try {
    console.log(`[opencode-migration] source: ${home}`);
    console.log(`[opencode-migration] staging: ${staging}`);

    // Config: keep everything except the local service runtime file and
    // Windows node_modules (native modules and metadata are platform-specific).
    copySelected(cfgDir, path.join(staging, 'config'), new Set(['service.json', 'node_modules']));

    // Data: DB is backed up online; live WAL/SHM/log/service state are skipped.
    const dataOut = path.join(staging, 'data');
    fs.mkdirSync(dataOut, { recursive: true });
    copySelected(
      dataDir,
      dataOut,
      new Set(['opencode.db', 'opencode.db-shm', 'opencode.db-wal', 'log', 'service.json']),
    );
    console.log('[opencode-migration] backing up opencode.db online...');
    await backupDatabase(srcDb, path.join(dataOut, 'opencode.db'));
    console.log(
      `[opencode-migration] database backup: ${(
        fs.statSync(path.join(dataOut, 'opencode.db')).size /
        1024 /
        1024
      ).toFixed(1)} MiB`,
    );

    // State: keep UI/model/prompt state; skip locks, PTYs and server runtime.
    copySelected(
      stateDir,
      path.join(staging, 'state'),
      new Set(['locks', 'pty', 'service.json']),
    );
    fs.mkdirSync(path.join(staging, 'state'), { recursive: true });

    // API connections: only known OpenCode/provider environment variables.
    const env = {};
    for (const key of ENV_KEYS) {
      const value = process.env[key];
      if (typeof value === 'string' && value.length > 0) env[key] = value;
    }
    const envLines = [
      '# OpenCode API keys migrated from Windows. Keep this file private.',
      '# Loaded by the NixOS opencode wrapper (chmod 600).',
    ];
    for (const key of Object.keys(env)) {
      envLines.push(`export ${key}=${shQuote(env[key])}`);
    }
    fs.writeFileSync(path.join(staging, 'env.sh'), envLines.join('\n') + '\n', {
      mode: 0o600,
    });

    const manifest = {
      format: 1,
      createdAt: new Date().toISOString(),
      source: `${os.platform()} ${os.release()}`,
      envKeys: Object.keys(env),
      files: {
        dbBytes: fs.statSync(path.join(dataOut, 'opencode.db')).size,
      },
      skipped: [
        'config/service.json',
        'config/node_modules',
        'data/log',
        'data/opencode.db-shm',
        'data/opencode.db-wal',
        'data/service.json',
        'state/locks',
        'state/pty',
        'state/service.json',
      ],
      note:
        'Contains auth.json, API keys and chat database. Never commit. Delete D:\\opencode-migration after import.',
    };
    fs.writeFileSync(
      path.join(staging, 'manifest.json'),
      JSON.stringify(manifest, null, 2) + '\n',
    );

    console.log('[opencode-migration] checksums...');
    const sumLines = [];
    for (const rel of CHECKSUM_FILES) {
      const file = path.join(staging, rel);
      if (!fs.existsSync(file)) continue;
      sumLines.push(`${await sha256File(file)}  ${rel}`);
    }
    fs.writeFileSync(path.join(staging, 'KEYSUMS'), sumLines.join('\n') + '\n');

    replaceDirectory(staging, outDir);
    done = true;
    console.log(`[opencode-migration] bundle ready: ${outDir}`);
    console.log(
      `[opencode-migration] env keys: ${
        Object.keys(env).join(', ') || '(none found in this process environment)'
      }`,
    );
    console.log(
      '[opencode-migration] WARNING: bundle contains auth.json, API keys and chats; delete it on D: after import.',
    );
  } finally {
    if (!done) {
      try {
        fs.rmSync(staging, { recursive: true, force: true });
      } catch (_) {
        // ignore cleanup errors
      }
    }
  }
}

main().catch((err) => {
  console.error(`[opencode-migration] ERROR: ${err.message}`);
  process.exit(1);
});
