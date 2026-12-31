#!/usr/bin/env bash
# Make OpenCode reliable with free-tier 4/4.5 MB provider limits and small local
# models:
# - write compaction summaries in the foreground (background summaries burn
#   quota and fail/waste requests);
# - do not keep a verbatim recent tail after compaction (large images/tool
#   output in the tail can keep every request above the provider size limit);
# - cap inline images below the free-tier request limit;
# - set explicit model context/output limits instead of OpenCode's 200k default
#   (works for both V1 provider/options and V2 providers/settings configs);
# - move Windows node_modules out of the config directory.
# Close OpenCode first. The original opencode.jsonc is saved as
# opencode.jsonc.bak-compaction.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/fix-opencode-compaction.sh | bash
set -euo pipefail

USER_NAME="$(id -un)"
CFG_DIR="$HOME/.config/opencode"
if [ -f "$CFG_DIR/opencode.jsonc" ]; then
  CFG="$CFG_DIR/opencode.jsonc"
elif [ -f "$CFG_DIR/opencode.json" ]; then
  CFG="$CFG_DIR/opencode.json"
else
  CFG="$CFG_DIR/opencode.jsonc"
fi

say() { printf '  %s\n' "$*"; }
die() { printf 'fix-opencode-compaction: %s\n' "$*" >&2; exit 1; }

if pgrep -u "$USER_NAME" -x opencode >/dev/null 2>&1 \
  || pgrep -u "$USER_NAME" -f '/opencode/bin/opencode' >/dev/null 2>&1; then
  die "OpenCode запущен. Закрой его (все окна/чаты) и запусти скрипт ещё раз."
fi

[ -f "$CFG" ] || die "не найден конфиг OpenCode: $CFG_DIR/opencode.json(c)"
command -v node >/dev/null 2>&1 || die "не найден node (nodejs)."

if [ -d "$CFG_DIR/node_modules" ]; then
  BAK="$CFG_DIR/node_modules.windows-bak-$(date +%Y%m%d-%H%M%S)"
  mv "$CFG_DIR/node_modules" "$BAK"
  say "Windows node_modules перемещён: $BAK"
fi

node - "$CFG" <<'NODE'
const fs = require('fs');
const file = process.argv[2];
const raw = fs.readFileSync(file, 'utf8');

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

let cfg;
try {
  cfg = JSON.parse(stripJsonc(raw).replace(/^\uFEFF/, ''));
} catch (err) {
  console.error(`fix-opencode-compaction: не удалось разобрать ${file}: ${err.message}`);
  process.exit(1);
}
const isObj = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
if (!isObj(cfg)) {
  console.error(`fix-opencode-compaction: ${file} должен содержать JSON-объект`);
  process.exit(1);
}

const compaction = isObj(cfg.compaction) ? cfg.compaction : {};
const keep = isObj(compaction.keep) ? compaction.keep : {};
cfg.compaction = { ...compaction, auto: true, background: false, keep: { ...keep, tokens: 0 } };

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
  console.log('  Конфиг уже в нужном виде.');
} else {
  const backup = file + '.bak-compaction';
  if (!fs.existsSync(backup)) fs.writeFileSync(backup, raw);
  const tmp = file + '.tmp-' + process.pid;
  const mode = fs.statSync(file).mode & 0o777;
  fs.writeFileSync(tmp, nextRaw, { mode });
  fs.renameSync(tmp, file);
  console.log(`  Обновлён ${file} (резервная копия: ${backup})`);
  console.log(`  Компактизация: auto=true, background=false, keep=0; лимиты моделей: ${models}; inline-изображения <= 2 МиБ`);
}
NODE

say "Готово. Открой OpenCode заново; старые тяжёлые чаты должны продолжиться после автоматической компактизации (или /compact)."
