#!/usr/bin/env node
// Safe OpenCode config repair for free-tier 4/4.5 MB endpoints and small local
// models. Works with both V1 (provider/options) and V2 (providers/settings)
// config shapes; preserves comments? No, JSONC is rewritten as clean JSON
// after a backup of the original file is saved as <file>.bak-compaction.
//
// Usage: node opencode-config-fix.js [--quiet] ~/.config/opencode/opencode.jsonc
const fs = require('fs');

const args = process.argv.slice(2);
let quiet = false;
const files = [];
for (const arg of args) {
  if (arg === '--quiet') quiet = true;
  else files.push(arg);
}
if (files.length !== 1) {
  console.error('usage: opencode-config-fix.js [--quiet] <opencode.json(c)>');
  process.exit(2);
}
const file = files[0];

function stripJsonc(source) {
  let out = '';
  let i = 0;
  let inStr = false;
  while (i < source.length) {
    const c = source[i];
    const d = source[i + 1];
    if (inStr) {
      out += c;
      if (c === '\\' && i + 1 < source.length) {
        out += source[i + 1];
        i += 2;
        continue;
      }
      if (c === '"') inStr = false;
      i++;
      continue;
    }
    if (c === '"') {
      inStr = true;
      out += c;
      i++;
      continue;
    }
    if (c === '/' && d === '/') {
      i += 2;
      while (i < source.length && source[i] !== '\n' && source[i] !== '\r') i++;
      continue;
    }
    if (c === '/' && d === '*') {
      i += 2;
      while (i < source.length && !(source[i] === '*' && source[i + 1] === '/')) {
        if (source[i] === '\n' || source[i] === '\r') out += source[i];
        i++;
      }
      i += 2;
      continue;
    }
    out += c;
    i++;
  }
  let res = '';
  inStr = false;
  for (let j = 0; j < out.length; j++) {
    const c = out[j];
    if (inStr) {
      res += c;
      if (c === '\\' && j + 1 < out.length) {
        res += out[++j];
        continue;
      }
      if (c === '"') inStr = false;
      continue;
    }
    if (c === '"') {
      inStr = true;
      res += c;
      continue;
    }
    if (c === ',') {
      let k = j + 1;
      while (k < out.length && /\s/.test(out[k])) k++;
      if (out[k] === '}' || out[k] === ']') continue;
    }
    res += c;
  }
  return res;
}

const raw = fs.readFileSync(file, 'utf8');
let cfg;
try {
  cfg = JSON.parse(stripJsonc(raw).replace(/^\uFEFF/, ''));
} catch (err) {
  console.error(`opencode-config-fix: не удалось разобрать ${file}: ${err.message}`);
  process.exit(1);
}
const isObj = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
if (!isObj(cfg)) {
  console.error(`opencode-config-fix: ${file} должен содержать JSON-объект`);
  process.exit(1);
}

// Foreground summaries only, no verbatim recent tail. A verbatim tail with a
// large image/tool output keeps the next request above the provider size limit
// and causes another compaction -> endless "Compacting".
const compaction = isObj(cfg.compaction) ? cfg.compaction : {};
const keep = isObj(compaction.keep) ? compaction.keep : {};
cfg.compaction = { ...compaction, auto: true, background: false, keep: { ...keep, tokens: 0 } };

// Cap inline images below the free-tier request limit (OpenCode would otherwise
// allow up to 5 MiB per image, which is already larger than the whole 4.5 MB
// provider request limit).
const media = isObj(cfg.media) ? cfg.media : {};
const image = isObj(media.image) ? media.image : {};
const nextImage = { ...image };
if (typeof nextImage.auto_resize !== 'boolean') nextImage.auto_resize = true;
if (typeof nextImage.max_width !== 'number') nextImage.max_width = 2000;
if (typeof nextImage.max_height !== 'number') nextImage.max_height = 2000;
if (typeof nextImage.max_base64_bytes !== 'number' || nextImage.max_base64_bytes > 2097152) {
  nextImage.max_base64_bytes = 2097152;
}
cfg.media = { ...media, image: nextImage };

const rules = [
  { id: 'tokenharbor', host: /tokenharbor\.ai/i, context: 65536, output: 8192 },
  { id: 'cheapllm', host: /cheapllm\.shop/i, context: 65536, output: 8192 },
  { id: 'ollama', host: /(?:^|[/:])localhost:11434\b/i, context: 4096, output: 2048 },
];
let models = 0;
function patchProviders(providers) {
  if (!isObj(providers)) return;
  for (const [pid, p] of Object.entries(providers)) {
    if (!isObj(p) || !isObj(p.models)) continue;
    const baseURL = String(
      (isObj(p.settings) && p.settings.baseURL) ||
        (isObj(p.options) && p.options.baseURL) ||
        p.baseURL ||
        '',
    );
    const rule = rules.find((r) => r.id === pid || r.host.test(baseURL));
    if (!rule) continue;
    for (const m of Object.values(p.models)) {
      if (!isObj(m)) continue;
      const limit = isObj(m.limit) ? m.limit : {};
      const next = { ...limit };
      if (typeof next.context !== 'number' || next.context > rule.context) next.context = rule.context;
      if (typeof next.output !== 'number' || next.output > rule.output) next.output = rule.output;
      if (JSON.stringify(next) !== JSON.stringify(limit)) {
        m.limit = next;
        models++;
      }
    }
  }
}
patchProviders(cfg.provider);
patchProviders(cfg.providers);

const nextRaw = JSON.stringify(cfg, null, 2) + '\n';
if (nextRaw === raw) {
  if (!quiet) console.log('  Конфиг уже в нужном виде.');
} else {
  const backup = file + '.bak-compaction';
  if (!fs.existsSync(backup)) fs.writeFileSync(backup, raw);
  const tmp = file + '.tmp-' + process.pid;
  const mode = fs.statSync(file).mode & 0o777;
  fs.writeFileSync(tmp, nextRaw, { mode });
  fs.renameSync(tmp, file);
  if (!quiet) {
    console.log(`  Обновлён ${file} (резервная копия: ${backup})`);
    console.log(`  Компактизация: auto=true, background=false, keep=0; лимиты моделей: ${models}`);
  }
}
