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
# "Новый том" read-only through udisks2. If the volume is mounted but not
# accessible by the user (root-only ntfs3), it is remounted read-only; as a
# last resort a temporary read-only mount with correct uid/gid is made via
# sudo (sudo asks for the password in the terminal, only for that mount).
# Secrets are never printed.
set -euo pipefail

USER_NAME="$(id -un)"
BUNDLE="${1:-${OPENCODE_MIGRATION_BUNDLE:-}}"
FOUND_BUNDLE=""
INCOMPLETE_SEEN=""
MOUNTED_DEV=""
MOUNTED_POINT=""
MOUNTED_BY_US=0
SUDO_MOUNTED=0

say() { printf '  %s\n' "$*"; }
die() { printf 'migrate-opencode: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [ "$MOUNTED_BY_US" = 1 ] && [ -n "$MOUNTED_DEV" ]; then
    if [ "$SUDO_MOUNTED" = 1 ]; then
      if [ -n "$MOUNTED_POINT" ]; then
        sudo -n umount "$MOUNTED_POINT" >/dev/null 2>&1 \
          || sudo umount "$MOUNTED_POINT" >/dev/null 2>&1 \
          || true
      fi
    elif ! LC_ALL=C udisksctl unmount -b "$MOUNTED_DEV" --no-user-interaction >/dev/null 2>&1; then
      if [ -n "$MOUNTED_POINT" ]; then
        sudo -n umount "$MOUNTED_POINT" >/dev/null 2>&1 || true
      fi
    fi
  fi
}
trap cleanup EXIT

bundle_missing() {
  local d="${1:-}" rel missing=""
  if [ -z "$d" ] || [ ! -d "$d" ]; then
    printf '%s' "каталог отсутствует"
    return 0
  fi
  for rel in config/opencode.jsonc data/opencode.db env.sh KEYSUMS; do
    if [ ! -f "$d/$rel" ]; then
      missing="${missing:+$missing, }$rel"
    fi
  done
  printf '%s' "$missing"
}

is_bundle_dir() {
  [ -n "${1:-}" ] && [ -d "${1:-}" ] && [ -z "$(bundle_missing "$1")" ]
}

remember_incomplete() {
  local d="${1:-}" missing
  [ -n "$d" ] && [ -d "$d" ] || return 0
  missing="$(bundle_missing "$d")"
  [ -n "$missing" ] || return 0
  if [ -z "$INCOMPLETE_SEEN" ]; then
    INCOMPLETE_SEEN="$d (нет: $missing)"
  else
    INCOMPLETE_SEEN="$INCOMPLETE_SEEN; $d (нет: $missing)"
  fi
}

check_candidate() {
  local d="${1:-}"
  [ -n "$d" ] && [ -d "$d" ] || return 1
  if is_bundle_dir "$d"; then
    FOUND_BUNDLE="$d"
    return 0
  fi
  remember_incomplete "$d"
  return 1
}

find_existing_bundle() {
  local p line mnt
  for p in \
    "$HOME/opencode-migration" \
    "/mnt/data/opencode-migration" \
    "/mnt/storage/opencode-migration" \
    "/mnt/D/opencode-migration" \
    "/mnt/d/opencode-migration" \
    "/media/$USER_NAME/opencode-migration" \
    "/run/media/$USER_NAME/"*"/opencode-migration" \
    "/media/$USER_NAME/"*"/opencode-migration" \
    "/run/media/$USER_NAME/"*/*"/opencode-migration" \
    "/media/$USER_NAME/"*/*"/opencode-migration" \
    "/mnt/"*"/opencode-migration"
  do
    check_candidate "$p" && return 0
  done
  # Любой смонтированный том (включая NTFS с произвольной меткой).
  # lsblk -nro MOUNTPOINT печатает путь как есть, с пробелами и кириллицей.
  while IFS= read -r mnt; do
    [ -n "$mnt" ] || continue
    check_candidate "$mnt/opencode-migration" && return 0
  done < <(lsblk -nro MOUNTPOINT 2>/dev/null || true)
  return 1
}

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
  # «новый-том», «Новый том», «new-volume» и т.п. -> один вид
  norm="$(printf '%s' "$l" | sed 's/[[:space:]_-][[:space:]_-]*/ /g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
  lower="$(printf '%s' "$norm" \
    | sed 'y/АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ/абвгдеёжзийклмнопрстуфхцчшщъыьэюя/' \
    | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    "новый том"|"new volume")
      return 0
      ;;
  esac
  return 1
}

mount_readable() {
  local mnt="${1:-}"
  [ -n "$mnt" ] && [ -d "$mnt" ] && [ -r "$mnt" ] && [ -x "$mnt" ] \
    && ls -A "$mnt" >/dev/null 2>&1
}

try_udisks_readonly() {
  local dev="$1" label="$2" mnt=""
  say "Монтирую общий диск D: ($dev, метка «$label») только для чтения..."
  if LC_ALL=C udisksctl mount -b "$dev" --options ro --no-user-interaction >/dev/null 2>&1; then
    mnt="$(lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | sed -n '1p')"
    if [ -n "$mnt" ] && check_candidate "$mnt/opencode-migration"; then
      MOUNTED_DEV="$dev"
      MOUNTED_POINT="$mnt"
      MOUNTED_BY_US=1
      return 0
    fi
    say "На $dev не найден полный бандл; отмонтирую."
    LC_ALL=C udisksctl unmount -b "$dev" --no-user-interaction >/dev/null 2>&1 || true
  else
    say "Не удалось смонтировать $dev через udisks2 read-only."
  fi
  return 1
}

try_sudo_readonly() {
  local dev="$1" label="$2" tmp="$HOME/.cache/opencode-migration-mnt"
  mkdir -p "$tmp"
  say "Пробую временное read-only монтирование $dev через sudo (uid=$(id -u), gid=$(id -g))..."
  if sudo mount -t ntfs3 -o "ro,uid=$(id -u),gid=$(id -g),umask=077" "$dev" "$tmp" 2>/dev/null \
    || sudo ntfs-3g -o "ro,uid=$(id -u),gid=$(id -g),umask=077" "$dev" "$tmp" 2>/dev/null; then
    if check_candidate "$tmp/opencode-migration"; then
      MOUNTED_DEV="$dev"
      MOUNTED_POINT="$tmp"
      MOUNTED_BY_US=1
      SUDO_MOUNTED=1
      return 0
    fi
    say "На $dev по временному пути не найден полный бандл; отмонтирую."
    sudo umount "$tmp" >/dev/null 2>&1 || true
  else
    say "Не удалось смонтировать $dev read-only (Windows мог оставить NTFS в гибернации/грязном состоянии)."
  fi
  return 1
}

remount_inaccessible_readonly() {
  local dev="$1" label="$2" mnt="$3"
  say "Том $dev смонтирован в «$mnt», но недоступен пользователю (вероятно, root-only ntfs3)."
  if LC_ALL=C udisksctl unmount -b "$dev" --no-user-interaction >/dev/null 2>&1; then
    if try_udisks_readonly "$dev" "$label"; then
      return 0
    fi
  fi
  try_sudo_readonly "$dev" "$label"
}

find_ntfs_bundle() {
  local line dev label fstype mnt real_label
  # Только NTFS с меткой «Новый том» / «новый-том» / New Volume и только
  # read-only. Уже смонтированный, но недоступный пользователю том (root-only
  # ntfs3) перемонтируем read-only с корректными uid/gid.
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
    mnt="$(lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | sed -n '1p')"
    if [ -n "$mnt" ]; then
      if mount_readable "$mnt" && check_candidate "$mnt/opencode-migration"; then
        return 0
      fi
      remount_inaccessible_readonly "$dev" "$real_label" "$mnt" && return 0
      continue
    fi
    try_udisks_readonly "$dev" "$real_label" && return 0
    try_sudo_readonly "$dev" "$real_label" && return 0
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE 2>/dev/null || true)

  return 1
}

# Never overwrite a live OpenCode database.
if pgrep -u "$USER_NAME" -x opencode >/dev/null 2>&1 \
  || pgrep -u "$USER_NAME" -f 'libexec/opencode' >/dev/null 2>&1; then
  die "OpenCode сейчас запущен. Закрой его (все окна/сервер) и повтори команду."
fi

if [ -n "$BUNDLE" ]; then
  if ! is_bundle_dir "$BUNDLE"; then
    if [ -d "$BUNDLE" ]; then
      die "В '$BUNDLE' неполный бандл: нет $(bundle_missing "$BUNDLE")."
    fi
    die "Каталог '$BUNDLE' не найден."
  fi
else
  if find_existing_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  elif find_ntfs_bundle; then
    BUNDLE="$FOUND_BUNDLE"
  else
    if [ -n "$INCOMPLETE_SEEN" ]; then
      printf 'migrate-opencode: найдены неполные бандлы:\n  %s\n' "$INCOMPLETE_SEEN" >&2
    fi
    printf 'migrate-opencode: тома и точки монтирования:\n' >&2
    lsblk -o NAME,SIZE,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null | sed 's/^/  /' >&2 || true
    die "Не найден полный D:\\opencode-migration. Смонтируй D: в PCManFM или передай путь: curl .../migrate-opencode.sh | bash -s -- '/путь/opencode-migration'"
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
# If OpenCode data/state already live on D: via symlinks, import into the
# symlink target instead of replacing the symlink with a local directory.
if [ -L "$DATA_DIR" ]; then
  resolved="$(readlink -f "$DATA_DIR" 2>/dev/null || true)"
  if [ -n "$resolved" ]; then DATA_DIR="$resolved"; fi
fi
if [ -L "$STATE_DIR" ]; then
  resolved="$(readlink -f "$STATE_DIR" 2>/dev/null || true)"
  if [ -n "$resolved" ]; then STATE_DIR="$resolved"; fi
fi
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
# Older bundles copied Windows node_modules; native modules are platform-specific.
if [ -d "$CFG_DIR/node_modules" ]; then
  rm -rf "$CFG_DIR/node_modules"
  say "Удалён Windows node_modules из конфига OpenCode."
fi
cp -R "$BUNDLE/data/." "$DATA_DIR/"
# The bundle holds a standalone online-backup database; stale WAL/SHM from
# another machine must not be reused.
rm -f "$DATA_DIR/opencode.db-shm" "$DATA_DIR/opencode.db-wal"
if [ -d "$BUNDLE/state" ]; then
  cp -R "$BUNDLE/state/." "$STATE_DIR/"
fi
# Force the opencode wrapper preflight to fix Windows paths, clear stale
# suspended/in-flight sessions and prune giant-session tabs on the first launch.
rm -f "$STATE_DIR/.win98-state-fixed-v1" "$STATE_DIR/.win98-state-fixed-v2"
cp "$BUNDLE/env.sh" "$CFG_DIR/env.sh"
# NTFS/read-only mounts may expose source files/dirs without write bits.
chmod -R u+rwX "$CFG_DIR" "$DATA_DIR" "$STATE_DIR" 2>/dev/null || true
chmod 600 "$CFG_DIR/env.sh" 2>/dev/null || true
[ -f "$DATA_DIR/auth.json" ] && chmod 600 "$DATA_DIR/auth.json" 2>/dev/null || true
[ -f "$DATA_DIR/opencode.db" ] && chmod 600 "$DATA_DIR/opencode.db" 2>/dev/null || true

# Keep compaction safe for free-tier 4/4.5 MB endpoints and small local models:
# foreground summaries, no verbatim recent tail, capped inline images, explicit
# context/output limits. Supports both V1 provider/options and V2 providers/settings.
if command -v node >/dev/null 2>&1; then
  CFG=""
  for c in "$CFG_DIR/opencode.jsonc" "$CFG_DIR/opencode.json"; do
    if [ -f "$c" ]; then CFG="$c"; break; fi
  done
  if [ -n "$CFG" ]; then
    say "Настраиваю компактизацию OpenCode..."
    node - "$CFG" <<'NODE' || say "Не удалось обновить конфиг OpenCode; запусти fix-opencode-compaction.sh после импорта."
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
  console.error(`migrate-opencode: не удалось разобрать ${file}: ${err.message}`);
  process.exit(1);
}
const isObj = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
if (!isObj(cfg)) {
  console.error(`migrate-opencode: ${file} должен содержать JSON-объект`);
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
if (nextRaw !== raw) {
  const backup = file + '.bak-compaction';
  if (!fs.existsSync(backup)) fs.writeFileSync(backup, raw);
  const tmp = file + '.tmp-' + process.pid;
  const mode = fs.statSync(file).mode & 0o777;
  fs.writeFileSync(tmp, nextRaw, { mode });
  fs.renameSync(tmp, file);
}
console.log(`  Компактизация: auto=true, background=false, keep=0; лимиты моделей: ${models}; inline-изображения <= 2 МиБ`);
NODE
  else
    say "Конфиг OpenCode не найден: настройки компактизации не применены (запусти fix-opencode-compaction.sh)."
  fi
else
  say "node не найден: настройки компактизации не применены (запусти fix-opencode-compaction.sh)."
fi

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
say "Запусти rebuild (сборка 2026-12-31.19+), затем открой opencode в терминале — обёртка сама поправит пути, зависшие сессии/in-flight состояние и гигантские вкладки."
say "После проверки удали D:\\opencode-migration — там лежат ключи и база чатов."
