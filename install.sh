
# Установка/обновление этого конфига на уже установленной NixOS.
# Запускать обычным пользователем. Надёжнее скачивать в файл с проверкой
# целостности (см. README, раздел 3), а не запускать из curl-пайпа:
# обрыв соединения посреди install.sh даёт «unexpected EOF» на середине.
#   nix run github:ArkadiPorovozov/nix-conf#install
# Необязательные приложения (Steam, Discord, PineconeMC, LuaTools, VSCord):
#   EXTRAS=1 (та же команда)
# Таймаут автоматического relogin в конце (секунд, 0 — выключить):
#   AUTO_RELOGIN_TIMEOUT=20 (по умолчанию 20 в графической сессии)
# Флаг --no-update (или NO_UPDATE=1) — установить текущую копию скрипта
# без проверки и самообновления до последней ревизии ветки.
# Обычный запуск сначала проверяет актуальную ревизию, скачивает её и
# перезапускает установщик уже новой версией — установка идёт с неё же.
set -euo pipefail


REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

# Метка версии установщика — чтобы по логу было видно, что запустился
# свежий скрипт, а не закэшированная копия с CDN.
INSTALLER_BUILD="2026-12-22.18"

DEST="${DEST:-$HOME/nixos-config}"
SRC="${FLAKE_SRC:-}"
SRC_TEMP=0

# Временную копию репозитория (mktemp -d при запуске через curl) убираем
# в любом случае — и при успехе, и при ошибке.
cleanup_src() {
  clear_line_hard
  if [ "$SRC_TEMP" -eq 1 ] && [ -n "${SRC:-}" ]; then
    rm -rf "$SRC"
  fi
}
trap cleanup_src EXIT

# --- профиль: VM или обычное железо -----------------------------------------
# EXTRAS=1 добавляет необязательные приложения (Steam, Discord, PineconeMC,
# LuaTools, VSCord) через отдельный профиль <host>-extras. Выбор запоминается
# маркером, чтобы обычный повторный запуск установщика и функция `rebuild`
# не откатывали систему на профиль без extras.
EXTRAS_STATE="$HOME/.config/nixos-config/extras"
EXTRAS="${EXTRAS:-}"
case "$EXTRAS" in
  1|yes|true|on)
    EXTRAS=1
    ;;
  0|no|false|off)
    EXTRAS=0
    ;;
  *)
    if [ -f "$EXTRAS_STATE" ]; then EXTRAS=1; else EXTRAS=0; fi
    ;;
esac

HOST="${HOST:-}"
if [ -z "$HOST" ]; then
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --quiet; then
    HOST="vm"
  else
    HOST="nixos"
  fi
fi
case "$HOST" in
  *-extras) EXTRAS=1 ;;
esac
if [ "$EXTRAS" = 1 ]; then
  case "$HOST" in
    *-extras) ;;
    *) HOST="$HOST-extras" ;;
  esac
fi

# --- формат сообщений --------------------------------------------------------
# Формат: [ТИП] сообщение :: ЗАКЛЮЧЕНИЕ.
#   [INFO ] Запрашиваю репозиторий  :: CONFIRMED
#   [ALERT] Хранилище заполнено     :: GC STARTED
#   [ERROR] Архив недоступен        :: NOT FOUND
fmt_line() {
  local type="$1" msg="$2" res="${3:-}" color
  case "$type" in
    ALERT) color='\033[1;33m' ;;
    WARN)  color='\033[1;35m' ;;
    ERROR) color='\033[1;31m' ;;
    OK)    color='\033[1;32m' ;;
    *)     color='\033[1;36m' ;;
  esac
  if [ -n "$res" ]; then
    printf "${color}[%-5s]\033[0m %s \033[2m:: %s\033[0m" "$type" "$msg" "$res"
  else
    printf "${color}[%-5s]\033[0m %s" "$type" "$msg"
  fi
}

# Строка прогресса живёт в одной строке терминала и перерисовывается на месте
# раз в 5 секунд, чтобы не засорять вывод десятками одинаковых сообщений.
STATUS_ACTIVE=0

clear_line_hard() {
  if [ -t 1 ]; then printf '\r\033[2K'; fi
  STATUS_ACTIVE=0
}

status() {
  if [ -t 1 ]; then
    printf '\r\033[2K'
    fmt_line "$@"
    STATUS_ACTIVE=1
  else
    fmt_line "$@"
    printf '\n'
  fi
}

say() {
  clear_line_hard
  fmt_line "$@"
  printf '\n'
}
die() { clear_line_hard; printf '\033[1;31m[%-5s]\033[0m %s \033[2m:: %s\033[0m\n' ERROR "$*" ABORTED >&2; exit 1; }

# Признак целого install.sh: последняя строка файла. Нужен, чтобы обрыв
# загрузки не запускал обрезанный скрипт (иначе bash падает с unexpected EOF
# или, хуже, выполняет половину установки).
INSTALLER_EOF_MARK="# WIN98_INSTALLER_EOF"
is_complete_installer() {
  [ -s "$1" ] \
    && head -n1 "$1" | grep -q '^#!/usr/bin/env bash' \
    && tail -n1 "$1" | grep -qx "$INSTALLER_EOF_MARK"
}

# Сетевые таймауты Nix. Без них загрузка с зеркала, которое просто не отвечает,
# висит бесконечно и выглядит как зависший установщик.
NIX_CONF="experimental-features = nix-command flakes
connect-timeout = 30
stalled-download-timeout = 300
download-attempts = 3"
# Сколько секунд тишины (нет новых строк лога и нет приёма по сети) считать
# зависшей загрузкой пакета. По умолчанию 5 минут на пакет.
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-300}"

# Слабые машины и VM с малым объёмом RAM: локальные сборки (Noctalia, dicons)
# по умолчанию запускаются во все ядра и могут уйти в OOM/своп. Ограничиваем
# параллелизм, чтобы сборка просто шла дольше, а не падала.
MEM_MB="$(awk '/^MemTotal:/ { printf \"%.0f\", $2 / 1024 }' /proc/meminfo 2>/dev/null || printf '0')"
MEM_MB="${MEM_MB:-0}"
BUILD_THROTTLE=""
if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 4096 ]; then
  if [ "$MEM_MB" -lt 2048 ]; then
    NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 1"
    BUILD_THROTTLE="RAM ${MEM_MB} MiB: building with 1 thread"
  else
    NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 2"
    BUILD_THROTTLE="RAM ${MEM_MB} MiB: building with 1 job / 2 threads"
  fi
fi

# Сколько байт пришло по сети с момента старта шага: считаем дельту
# /proc/net/dev (lo не в счёт). Дешевле, чем du по store, и работает
# независимо от того, кто качает — nix или демон от root.
net_rx() {
  awk '/:/ && $1 != "lo:" { s += $2 } END { printf "%.0f", s + 0 }' /proc/net/dev 2>/dev/null || printf '0'
}

# Ожидаемый объём загрузки из лога: nix пишет
#   these 12 paths will be fetched (228.0 MiB download, 900.1 MiB unpacked):
# Батчей может быть несколько — суммируем уникальные строки.
expected_mb() {
  tr '\r' '\n' <"$1" 2>/dev/null \
    | grep -oE 'will be fetched \([0-9.]+ MiB download' \
    | sort -u \
    | awk -F'[() ]+' '{ s += $4 } END { printf "%.0f", s + 0 }' 2>/dev/null || printf '0'
}

# Одна строка прогресса: сколько идёт шаг, сколько скачано и что делает nix.
print_progress() {
  local label="$1" log="$2" rx0="$3" start="$4"
  local el last rx_now done_mb total_mb progress
  el=$((SECONDS - start))
  last="$(tr '\r' '\n' <"$log" 2>/dev/null \
    | grep -E '(downloading|copying path|building |unpacking|evaluating|fetching)' \
    | tail -n 1 | cut -c1-64 || true)"
  rx_now="$(net_rx)"
  done_mb=$(((rx_now - rx0) / 1048576))
  [ "$done_mb" -ge 0 ] || done_mb=0
  total_mb="$(expected_mb "$log")"
  progress=""
  if [ "${total_mb:-0}" -gt 0 ]; then
    progress=" · $done_mb/$total_mb MB"
  elif [ "$done_mb" -gt 0 ]; then
    progress=" · $done_mb MB"
  fi
  status INFO "$label ($((el / 60))m $((el % 60))s$progress)" "${last:-WORKING}"
}

# Длинный шаг: полный вывод пишем в лог, а раз в 5 секунд перерисовываем
# одну строку с объёмом скачанного и последним действием Nix. Иначе сборка
# GTK молчит полчаса и кажется, что установщик встал. При ошибке показываем
# хвост лога.
run_step() {
  local quiet=0
  if [ "${1:-}" = "--quiet" ]; then quiet=1; shift; fi
  local label="$1"
  shift
  local log donef pid start rc tick rx0
  log="$(mktemp)"
  LAST_STEP_LOG="$log"
  donef="$log.done"
  ( "$@" >"$log" 2>&1; printf '%s\n' "$?" >"$donef" ) &
  pid=$!
  start="$SECONDS"
  rx0="$(net_rx)"
  tick=0
  while [ ! -s "$donef" ]; do
    sleep 1
    tick=$((tick + 1))
    if [ -s "$donef" ]; then break; fi
    if [ $((tick % 5)) -eq 0 ]; then
      print_progress "$label" "$log" "$rx0" "$start"
    fi
  done
  wait "$pid" 2>/dev/null || true
  clear_line_hard
  rc="$(cat "$donef" 2>/dev/null || echo 1)"
  rm -f "$donef"
  if [ "${rc:-1}" -ne 0 ]; then
    if [ "$quiet" -eq 0 ]; then
      say ERROR "$label" "FAILED, LOG: $log"
      tr '\r' '\n' <"$log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 15 | sed 's/^/    /' || true
    fi
    return "${rc:-1}"
  fi
  rm -f "$log"
  return 0
}

[ "$(id -u)" -ne 0 ] || die "Run as a regular user, not via sudo."

# Флаг --no-update (или NO_UPDATE=1): не проверять ветку и не обновлять
# установщик, а поставить текущую копию как есть.
NO_UPDATE="${NO_UPDATE:-0}"
for arg in "$@"; do
  case "$arg" in
    --no-update|--no-check|--current) NO_UPDATE=1 ;;
  esac
done

# --- проверка версии и самообновление ----------------------------------------
# Сначала узнаём последний коммит ветки (GitHub API, при 403 — atom-лента,
# без API-лимитов). Если скрипт устарел, скачиваем install.sh этой ревизии и
# перезапускаем его: дальше всё делает уже новая версия. После успешной
# установки ревизия сохраняется в ~/.config/nixos-config/revision, чтобы в
# следующий раз показать, есть ли новая версия конфигурации.
INSTALLER_REV="${INSTALLER_REV:-}"
REMOTE_REV="${REMOTE_REV:-}"
REV_STATE="$HOME/.config/nixos-config/revision"

latest_rev() {
  local sha
  for api in \
    "https://api.github.com/repos/$REPO/commits/$BRANCH" \
    "https://ghproxy.net/https://api.github.com/repos/$REPO/commits/$BRANCH"
  do
    sha="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 20 \
      --speed-time 20 --speed-limit 512 "$api" 2>/dev/null \
      | sed -nE 's/^[^"]*"sha" *: *"([0-9a-f]{40})".*/\1/p' | head -n1 || true)"
    if [ -n "${sha:-}" ]; then
      printf '%s\n' "$sha"
      return 0
    fi
  done
  # API rate limit (403) на общем IP: atom-лента коммитов отдаёт тот же sha.
  for atom in \
    "https://github.com/$REPO/commits/$BRANCH.atom" \
    "https://ghproxy.net/https://github.com/$REPO/commits/$BRANCH.atom"
  do
    sha="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 20 \
      --speed-time 20 --speed-limit 512 "$atom" 2>/dev/null \
      | sed -nE 's#.*Commit/([0-9a-f]{40}).*#\1#p' | head -n1 || true)"
    if [ -n "${sha:-}" ]; then
      printf '%s\n' "$sha"
      return 0
    fi
  done
  return 1
}

if [ "$NO_UPDATE" = 1 ]; then
  say INFO "Update check skipped (--no-update), using build $INSTALLER_BUILD" "CURRENT"
else
if [ -z "$REMOTE_REV" ] && command -v curl >/dev/null 2>&1; then
  REMOTE_REV="$(latest_rev 2>/dev/null || true)"
fi

if [ -z "$INSTALLER_REV" ] && command -v curl >/dev/null 2>&1; then
  if [ -n "$REMOTE_REV" ]; then
    tmp_self="$(mktemp)"
    got=0
    for url in \
      "https://cdn.jsdelivr.net/gh/$REPO@$REMOTE_REV/install.sh" \
      "https://raw.githack.com/$REPO/$REMOTE_REV/install.sh" \
      "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$REMOTE_REV/install.sh"
    do
      if curl -fsSL --retry 2 --retry-all-errors --retry-delay 1 \
           --connect-timeout 15 --max-time 60 \
           --speed-time 20 --speed-limit 512 "$url" -o "$tmp_self" 2>/dev/null \
         && is_complete_installer "$tmp_self"; then
        got=1
        break
      fi
    done
    if [ "$got" -eq 1 ]; then
      if [ -f "$0" ] && cmp -s "$tmp_self" "$0"; then
        say INFO "Installer script is up to date (${REMOTE_REV:0:7})" "CONFIRMED"
        rm -f "$tmp_self"
      else
        say ALERT "New installer revision: ${REMOTE_REV:0:7}" "RESTART"
        export REMOTE_REV
        export INSTALLER_REV="$REMOTE_REV"
        export SKIP_SELF_UPDATE=1
        exec bash "$tmp_self" "$@"
      fi
    else
      say WARN "Installer update check unavailable" "CONTINUE"
      rm -f "$tmp_self"
    fi
  else
    # API и atom недоступны. Тогда проверяем свежесть по raw-источникам:
    # они без CDN-кэша, в отличие от jsdelivr @main, который может сутками
    # отдавать старый install.sh. jsDelivr пробуем только после сброса кэша.
    tmp_self="$(mktemp)"
    got=0
    if command -v curl >/dev/null 2>&1; then
      curl -fsS --connect-timeout 8 --max-time 15 \
        "https://purge.jsdelivr.net/gh/$REPO@$BRANCH/install.sh" \
        >/dev/null 2>&1 || true
    fi
    for url in \
      "https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh" \
      "https://raw.githack.com/$REPO/$BRANCH/install.sh" \
      "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/install.sh" \
      "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
    do
      if curl -fsSL --retry 2 --retry-all-errors --retry-delay 1 \
           --connect-timeout 15 --max-time 60 \
           --speed-time 20 --speed-limit 512 "$url" -o "$tmp_self" 2>/dev/null \
         && is_complete_installer "$tmp_self"; then
        got=1
        break
      fi
    done
    if [ "$got" -eq 1 ] && { [ ! -f "$0" ] || ! cmp -s "$tmp_self" "$0"; }; then
      say ALERT "Fresh installer found" "RESTART"
      export INSTALLER_REV="branch-head"
      export SKIP_SELF_UPDATE=1
      exec bash "$tmp_self" "$@"
    elif [ "$got" -eq 1 ]; then
      say INFO "Installer is up to date" "CONFIRMED"
    else
      say WARN "Installer update check unavailable" "CONTINUE"
    fi
    rm -f "$tmp_self"
  fi
fi
fi

# Сообщаем, есть ли новая версия конфигурации относительно установленной.
if [ "$NO_UPDATE" != 1 ]; then
  INSTALLED_REV="$(head -n1 "$REV_STATE" 2>/dev/null || true)"
  if [ -n "$REMOTE_REV" ]; then
    if [ "$INSTALLED_REV" = "$REMOTE_REV" ]; then
      say INFO "Config version ${REMOTE_REV:0:7} is up to date" "CONFIRMED"
    elif [ -n "$INSTALLED_REV" ]; then
      say ALERT "New config version ${REMOTE_REV:0:7} available (installed ${INSTALLED_REV:0:7})" "UPDATE"
    else
      say ALERT "New config version ${REMOTE_REV:0:7} available" "AVAILABLE"
    fi
  else
    say WARN "Version check unavailable" "CONTINUE"
  fi
fi

# Баннер печатает уже актуальная версия скрипта: самообновление прошло выше.
say INFO "Installing configuration (build $INSTALLER_BUILD)" "STARTED"

# Если запускаем из nix run — SRC уже задан. Во всех остальных случаях
# ВСЕГДА качаем свежий архив: локальная копия в ~/nixos-config легко
# оказывается старее репозитория и тянет старые ошибки.
if [ -z "$SRC" ]; then
  command -v curl >/dev/null || die "curl not found"
  command -v tar >/dev/null || die "tar not found"
  SRC="$(mktemp -d)"
  SRC_TEMP=1
  # Если проверка версии уже определила актуальную ревизию, качаем именно
  # её, а не плавающую верхушку ветки: проверенная версия = установленная.
  if [ -n "${REMOTE_REV:-}" ]; then
    SRC_REF="$REMOTE_REV"
    SRC_LABEL="$REPO@${REMOTE_REV:0:7}"
  else
    SRC_REF="refs/heads/$BRANCH"
    SRC_LABEL="$REPO@$BRANCH"
  fi
  say INFO "Source: $SRC_LABEL" "REMOTE"
  # raw.githubusercontent.com в РФ периодически отдаёт HTML-заглушку вместо
  # файла, а соединение рвётся (curl 56). Поэтому качаем в файл с ретраями
  # (retry-all-errors ловит и reset), распаковываем только после успешной
  # загрузки и пробуем несколько зеркал.
  fetched=0
  archive="$(mktemp)"
  for url in \
    "https://codeload.github.com/$REPO/tar.gz/$SRC_REF" \
    "https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://ghproxy.net/https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://gh-proxy.com/https://github.com/$REPO/archive/$SRC_REF.tar.gz"
  do
    say INFO "Downloading $SRC_LABEL: $url"
    rm -rf "$SRC"
    mkdir -p "$SRC"
    # Зеркала (ghproxy) бывают очень медленными: порог скорости ниже,
    # иначе curl рвёт загрузку на 1 КБ/с.
    if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 \
         --connect-timeout 15 --max-time 1800 \
         --speed-time 60 --speed-limit 128 "$url" -o "$archive" \
       && tar -xz -f "$archive" -C "$SRC" --strip-components=1 2>/dev/null; then
      fetched=1
      break
    fi
  done
  rm -f "$archive"
  [ "$fetched" -eq 1 ] || die "Archive unavailable. Check network or run: git clone https://github.com/$REPO \"\$DEST\""
fi

[ -f "$SRC/flake.nix" ] || die "flake.nix not found in $SRC"

if [ "$SRC" != "$DEST" ]; then
  say INFO "Copying configuration to $DEST" "CONFIRMED"
  # flake.lock фиксирует точные ревизии/хэши входов. Без него nix каждый
  # раз резолвит ветки через api.github.com и упирается в 403 rate limit.
  # Переживает переустановку: сохраняем перед rm -rf и возвращаем после cp.
  LOCK_BAK=""
  if [ -f "$DEST/flake.lock" ]; then
    LOCK_BAK="$(mktemp)"
    cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || sudo cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || LOCK_BAK=""
  fi
  # Прошлый запуск мог оставить root-овые файлы: sudo nixos-rebuild пишет
  # flake.lock в каталог конфига. Тогда chmod/cp падают с EPERM.
  if [ -e "$DEST" ] && ! rm -rf "$DEST" 2>/dev/null; then
    say ALERT "Old copy contains root-owned files" "SUDO CLEANUP"
    sudo rm -rf "$DEST"
  fi
  mkdir -p "$DEST"
  cp -a "$SRC"/. "$DEST"/
  if [ -n "${LOCK_BAK:-}" ] && [ ! -f "$DEST/flake.lock" ]; then
    cp "$LOCK_BAK" "$DEST/flake.lock"
  fi
  if [ -n "${LOCK_BAK:-}" ]; then
    rm -f "$LOCK_BAK"
  fi
  chmod -R u+w "$DEST"
  # чтобы flake не игнорировал hardware-configuration.nix как untracked
  rm -rf "$DEST/.git"
fi

HW="$DEST/hosts/nixos/hardware-configuration.nix"

if [ -f /etc/nixos/hardware-configuration.nix ]; then
  say INFO "Copying /etc/nixos/hardware-configuration.nix" "FOUND"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  say ALERT "/etc/nixos/hardware-configuration.nix not found" "GENERATED"
  sudo nixos-generate-config --show-hardware-config > "$HW"
fi

# --- общий NTFS-раздел (D:) ------------------------------------------------
# В dual-boot с Windows обычно есть отдельный большой NTFS-том (D:), общий
# для обеих систем. Ищем самый большой NTFS-раздел >= 150 ГиБ (Windows C:
# ~100 ГБ сюда не попадает) и генерируем hosts/nixos/data.nix с автомонтом
# в /mnt/d. Отключить: NO_DATA=1; выбрать вручную: DATA_DEVICE=/dev/sdXN.
DATA="$DEST/hosts/nixos/data.nix"
DATA_DEVICE="${DATA_DEVICE:-}"
DATA_MOUNT="${DATA_MOUNT:-/mnt/d}"
NO_DATA="${NO_DATA:-0}"
DATA_DEV=""
DATA_UUID=""
DATA_SIZE=0
case "$NO_DATA" in
  1|yes|true|on) DATA_DISABLED=1 ;;
  *) DATA_DISABLED=0 ;;
esac

if [ "$DATA_DISABLED" = 1 ]; then
  say INFO "Shared NTFS automount disabled (NO_DATA)" "SKIP"
else
  if [ -n "$DATA_DEVICE" ]; then
    if [ -b "$DATA_DEVICE" ]; then
      line="$(lsblk -Pnb -o NAME,FSTYPE,UUID,SIZE "$DATA_DEVICE" 2>/dev/null | head -n1 || true)"
      unset NAME FSTYPE UUID SIZE
      if [ -n "$line" ]; then eval "$line"; fi
      case "${FSTYPE:-}" in
        ntfs|ntfs3)
          DATA_DEV="$DATA_DEVICE"
          DATA_UUID="${UUID:-}"
          DATA_SIZE="${SIZE:-0}"
          ;;
        *)
          say WARN "DATA_DEVICE=$DATA_DEVICE is not NTFS (${FSTYPE:-?})" "IGNORED"
          ;;
      esac
    else
      say WARN "DATA_DEVICE=$DATA_DEVICE is not a block device" "IGNORED"
    fi
  else
    # Берём самый большой NTFS-раздел. Разбор вывода lsblk через eval безопасен:
    # NAME/FSTYPE/UUID/SIZE/TYPE не содержат произвольных строк с кавычками.
    while IFS= read -r line; do
      unset NAME FSTYPE UUID SIZE TYPE
      eval "$line" 2>/dev/null || continue
      [ "${TYPE:-}" = "part" ] || continue
      case "${FSTYPE:-}" in ntfs|ntfs3) ;; *) continue ;; esac
      size="${SIZE:-0}"
      # 150 ГиБ: меньше, чем 600 ГБ D:, но больше 100 ГБ Windows C:.
      if [ "$size" -ge 161061273600 ] && [ "$size" -gt "$DATA_SIZE" ]; then
        DATA_DEV="${NAME:-}"
        DATA_UUID="${UUID:-}"
        DATA_SIZE="$size"
      fi
    done < <(lsblk -Pnb -o NAME,FSTYPE,UUID,SIZE,TYPE 2>/dev/null || true)
  fi

  if [ -n "$DATA_DEV" ] && [ -n "$DATA_UUID" ]; then
    DATA_GIB=$((DATA_SIZE / 1073741824))
    if grep -qF "$DATA_UUID" "$HW" 2>/dev/null || grep -qF "\"$DATA_MOUNT\"" "$HW" 2>/dev/null; then
      say INFO "NTFS $DATA_DEV already defined in hardware-configuration.nix" "SKIP"
    else
      DATA_UID="$(id -u eblan 2>/dev/null || id -u)"
      DATA_GID="$(id -g eblan 2>/dev/null || id -g)"
      cat > "$DATA" <<EOF
# Сгенерировано install.sh: общий NTFS-раздел ($DATA_DEV) для Windows и NixOS.
# Перегенерируется при каждом запуске установщика.
{ ... }:
{
  fileSystems."$DATA_MOUNT" = {
    device = "/dev/disk/by-uuid/$DATA_UUID";
    fsType = "ntfs3";
    options = [
      "uid=$DATA_UID"
      "gid=$DATA_GID"
      "umask=022"
      "noatime"
      "nofail"
      "x-systemd.device-timeout=15s"
    ];
  };
}
EOF
      say OK "Shared NTFS $DATA_DEV (${DATA_GIB} GiB) -> $DATA_MOUNT" "MOUNTED"
    fi
  elif [ -n "$DATA_DEV" ]; then
    say WARN "NTFS $DATA_DEV has no UUID - skipping" "SKIP"
  else
    say INFO "No shared NTFS partition >= 150 GiB found" "SKIP"
  fi
fi

# --- загрузчик ---------------------------------------------------------------
# systemd-boot ставится только если /boot — смонтированный vfat ESP (UEFI).
# На BIOS (дефолт VirtualBox) /boot — обычный каталог, и systemd-boot падает
# с "is not a mounted partition". Тогда нужен GRUB на диск.
#
# Dual-boot с Windows:
#   * ESP смонтирован в /boot (vfat) -> systemd-boot; Windows Boot Manager на
#     том же ESP systemd-boot находит автоматически. Но ESP Windows часто
#     100–260 МиБ, а ядра NixOS копируются на ESP — для маленького ESP
#     предупреждаем и уменьшаем число поколений.
#   * ESP смонтирован в /boot/efi (vfat), /boot — каталог на ext4 -> GRUB
#     с обычной установкой в EFI nixos (не removable, fallback Windows не
#     перезаписываем) и os-prober для Windows. Ядра остаются на корне.
BOOT="$DEST/hosts/nixos/boot.nix"

if [ ! -d /sys/firmware/efi ]; then
  ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
  ROOT_DISK=""
  if [ -n "$ROOT_SRC" ]; then
    ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)"
  fi
  [ -n "$ROOT_DISK" ] || ROOT_DISK="sda"
  say INFO "BIOS: GRUB on /dev/$ROOT_DISK" "CONFIGURED"
  cat > "$BOOT" <<EOF
{ ... }:
{
  boot.loader.grub = {
    enable = true;
    device = "/dev/$ROOT_DISK";
    useOSProber = true;
  };
}
EOF
elif [ "$(findmnt -no FSTYPE /boot 2>/dev/null || true)" = "vfat" ]; then
  BOOT_SIZE_KB="$(df -Pk /boot 2>/dev/null | awk 'NR==2 {print $2}' || true)"
  WIN_NOTE=""
  if [ -d /boot/EFI/Microsoft/Boot ]; then
    WIN_NOTE="; Windows Boot Manager on the same ESP - will appear in systemd-boot menu"
  fi
  if [ -n "${BOOT_SIZE_KB:-}" ] && [ "$BOOT_SIZE_KB" -lt 524288 ]; then
    say ALERT "ESP at /boot is only $((BOOT_SIZE_KB / 1024)) MiB - NixOS kernels may not fit" "USE /boot/efi"
    say WARN "For dual-boot, mount the Windows ESP at /boot/efi and rerun installer (GRUB will be used)" "RECOMMENDED"
    say INFO "UEFI: ESP mounted at /boot, installing systemd-boot (2-generation limit)$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ lib, ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = lib.mkForce 2;
}
EOF
  else
    say INFO "UEFI: ESP mounted at /boot, installing systemd-boot$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
EOF
  fi
elif [ "$(findmnt -no FSTYPE /boot/efi 2>/dev/null || true)" = "vfat" ]; then
  say INFO "UEFI: ESP at /boot/efi, installing GRUB (Windows detected via os-prober)" "CONFIGURED"
  cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.efi.efiSysMountPoint = "/boot/efi";
  boot.loader.grub = {
    enable = true;
    device = "nodev";
    efiSupport = true;
    efiInstallAsRemovable = false;
    useOSProber = true;
  };
}
EOF
else
  die "UEFI: ESP (vfat) is mounted at neither /boot nor /boot/efi. Mount the Windows ESP at /boot/efi (without formatting) and rerun the installer."
fi

# Если конфиг — git-клон, flake увидит только отслеживаемые файлы,
# поэтому добавляем hardware-configuration.nix и правки в индекс.
if [ -d "$DEST/.git" ]; then
  say INFO "Indexing changes for flake" "CONFIRMED"
  git -C "$DEST" add -A
fi

say INFO "Requesting privileges" "SUDO"
sudo -v

# home-manager поколения — тоже GC-корни. Root-овый nix-collect-garbage их
# не трогает, поэтому store не освобождается. Просрочиваем как пользователь.
if command -v home-manager >/dev/null 2>&1; then
  say INFO "Deleting home-manager generations older than 7 days" "GC"
  home-manager expire-generations "-7 days" >/dev/null 2>&1 || true
fi
# nix-collect-garbage здесь НЕ вызываем: он удалит скачанные зависимости,
# и следующая попытка будет качать их заново. Только после успеха.

# GC перед сборкой НЕ запускаем: он удаляет скачанные из кэша зависимости,
# и следующая попытка качает их заново. Чистим только поколения (без
# nix store gc), а полный GC делаем после успешной сборки.
say INFO "GC deferred until successful build" "SKIP"
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 2097152 ]; then
  say ALERT "Critically low disk space (~$((AVAIL_KB / 1024)) MiB)" "NO GC BEFORE BUILD"
  die "Free up space manually (e.g. sudo nix-collect-garbage --delete-older-than 3d) and rerun; automatic GC before a successful build is disabled."
fi

# /etc/nix/nix.conf на NixOS — symlink в read-only store, писать туда нельзя.
# Включаем flakes через NIX_CONFIG, который nix читает из окружения.
#
# Входы флейка — tarball-ветки (codeload, чтобы не упираться в 403
# api.github.com). Ветка двигается, поэтому narHash в flake.lock рано или
# поздно перестаёт совпадать и nix падает с
#   mismatch in field 'narhash' of input ...
# Ловим это по логу первой же сборки и обновляем lock один раз: codeload
# хэши не требует, api.github.com при этом не используется.
LAST_STEP_LOG=""

lock_is_stale() {
  [ -n "${LAST_STEP_LOG:-}" ] && [ -f "$LAST_STEP_LOG" ] \
    && grep -qi "mismatch in field 'narhash'" "$LAST_STEP_LOG"
}

# Имя входа, на который ругается nix (по URL из текста ошибки). Точечное
# обновление важно: полный `nix flake update` сдвинет nixpkgs и обнулит
# кэш собранных зависимостей, а они собираются долго.
stale_input() {
  local repo base cand
  repo="$(tr -d '\r' <"${LAST_STEP_LOG:-/dev/null}" 2>/dev/null \
    | sed -nE 's#.*codeload\.github\.com/([^/]+/[^/]+)/tar\.gz.*#\1#p' | head -n1)"
  [ -n "$repo" ] || return 1
  case "$repo" in
    nix-systems/*) cand="spicetify-nix/systems" ;;
    *) cand="${repo#*/}" ;;
  esac
  printf '%s\n' "$cand"
}

refresh_lock() {
  local input=""
  # Предыдущий sudo-вызов мог оставить flake.lock root-овым.
  sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true
  input="$(stale_input || true)"
  if [ -n "$input" ] && run_step "Updating input $input" \
       env NIX_CONFIG="$NIX_CONF" nix flake update "$input" --flake "$DEST"; then
    say OK "flake.lock updated: $input" "DONE"
    return 0
  fi
  say ALERT "Targeted update failed" "REFRESH ALL"
  run_step "Updating flake.lock" \
    env NIX_CONFIG="$NIX_CONF" nix flake update --flake "$DEST" || return 1
  say OK "flake.lock updated" "DONE"
}

# Шаг nix + самолечение lock: упал на устаревшем narHash — обновляем только
# этот вход и повторяем (до 4 раз). Остальные ошибки показываем хвостом лога.
step_with_lock_heal() {
  local quietfail=0
  if [ "${1:-}" = "--quiet-fail" ]; then quietfail=1; shift; fi
  local label="$1"
  shift
  local attempt=0
  while :; do
    if run_step --quiet "$label" "$@"; then
      return 0
    fi
    if lock_is_stale && [ "$attempt" -lt 4 ]; then
      attempt=$((attempt + 1))
      refresh_lock || return 1
      continue
    fi
    if [ "$quietfail" -eq 0 ]; then
      say ERROR "$label" "FAILED"
      tr '\r' '\n' <"${LAST_STEP_LOG:-/dev/null}" 2>/dev/null \
        | grep -v '^[[:space:]]*$' | tail -n 12 | sed 's/^/    /' || true
    fi
    return 1
  done
}

# Входы флейка лежат в store как fixed-output пути. `nix flake archive`
# скачивает их все и проверяет narHash из lock: быстро (только архивы, без
# сборки) и ловит устаревший lock ДО того, как потрачено время на сборку.
say INFO "Fetching flake inputs" "STARTED"
if step_with_lock_heal "Fetching flake inputs" \
     env NIX_CONFIG="$NIX_CONF" nix flake archive "$DEST"; then
  say OK "Flake inputs ready" "DONE"
else
  say WARN "Failed to fetch flake inputs" "CONTINUE"
fi

# Отдельный шаг загрузки: подставляем всё, что есть в cache.nixos.org,
# НЕ собирая локальные компоненты (max-jobs 0 = только substitution).
# Ошибка ожидаема: локальные пакеты (perlin-wallpaper и т.п.) в кэше нет,
# их соберём на шаге системы.
say INFO "Prefetching system dependencies" "STARTED"
if step_with_lock_heal --quiet-fail "Prefetching system dependencies" \
     env NIX_CONFIG="$NIX_CONF" \
     nix build --no-link --option max-jobs 0 \
     "$DEST#nixosConfigurations.$HOST.config.system.build.toplevel"; then
  say OK "System dependencies fetched from cache" "DONE"
else
  say INFO "Only local components left to build" "EXPECTED"
fi

# Прошлое переключение могло оставить .bak рядом с файлами home-manager
# (user-dirs.dirs.bak) — тогда активация падает с "would be clobbered".
# В конфиге эти файлы теперь force = true, но старый .bak убираем для
# уже сломанных систем.
rm -f "$HOME/.config/user-dirs.dirs.bak" "$HOME/.config/user-dirs.conf.bak" 2>/dev/null || true

say INFO "Building and switching system (profile: $HOST)" "STARTED"
# Долгие шаги выше могли истечь по sudo timestamp (по умолчанию 15 минут).
sudo -v
REBUILD_LOG="$(mktemp)"

# Вывод nixos-rebuild дублируем в лог: если сборка упадёт на устаревшем
# narHash, по этому тексту мы поймём, какой вход обновить, и повторим.
# Параллельно раз в 5 секунд обновляем строку со скачанным объёмом.
rebuild_system() {
  local rx0 start watcher rc
  sudo -v 2>/dev/null || true
  : >"$REBUILD_LOG"
  rx0="$(net_rx)"
  start="$SECONDS"
  (
    last_size=0
    last_rx="$rx0"
    last_chg="$start"
    warned=0
    while :; do
      sleep 5
      now="$SECONDS"
      size="$(wc -c <"$REBUILD_LOG" 2>/dev/null || printf '0')"
      rx="$(net_rx)"
      if [ "$size" -gt "$last_size" ] || [ "$rx" -gt "$last_rx" ]; then
        last_size="$size"
        last_rx="$rx"
        last_chg="$now"
      fi
      print_progress "Building system" "$REBUILD_LOG" "$rx0" "$start"
      # Зависшая загрузка: 5 минут без новых строк лога и без трафика.
      if [ $((now - last_chg)) -ge "$DOWNLOAD_TIMEOUT" ] && [ "$warned" -eq 0 ]; then
        lastline="$(tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
          | grep -E '(downloading|copying path|fetching|unpacking)' \
          | tail -n 1 | cut -c1-80 || true)"
        if [ -n "$lastline" ]; then
          clear_line_hard
          say ALERT "No download progress for ${DOWNLOAD_TIMEOUT}s: $lastline" "TIMEOUT"
          sudo -n pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
          pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
          warned=1
        fi
      fi
    done
  ) &
  watcher=$!
  # Вывод nix идёт построчно: перед каждой строкой стираем строку прогресса,
  # чтобы они не налезали друг на друга. Копия — в лог.
  sudo env NIX_CONFIG="$NIX_CONF" \
    nixos-rebuild switch --flake "$DEST#$HOST" 2>&1 \
    | while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        clear_line_hard
        printf '%s\n' "$line"
        printf '%s\n' "$line" >>"$REBUILD_LOG"
      done
  rc="${PIPESTATUS[0]}"
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  clear_line_hard
  return "$rc"
}

# --- защита от циклов на одном пакете --------------------------------------
# Если пакет не скачался/не собрался: до 10 попыток повтора, затем пакет
# пропускается (hosts/nixos/skip-packages.nix) и система собирается без него.
# В конце установки пропущенные пакеты пробуются ещё раз; если снова не
# вышло — остаются пропущенными, а итог печатается в конце.
ATTEMPT_DB="$(mktemp)"
SKIP_FILE="$DEST/hosts/nixos/skip-packages.nix"
MAX_PKG_ATTEMPTS="${MAX_PKG_ATTEMPTS:-10}"
SKIP_LIST=()
PERM_SKIPPED=()

write_skip_list() {
  {
    printf '# Generated by install.sh: packages skipped after repeated failures.\n'
    printf '['
    for s in "$@"; do printf ' "%s"' "$s"; done
    printf ' ]\n'
  } >"$SKIP_FILE"
}

# Все упоминания упавших derivations в логе Nix (новый формат "Cannot build"
# и старый "builder for ... failed"), включая цепочку "dependency failed".
failed_all_names() {
  tr '\r' '\n' <"$1" 2>/dev/null | awk '
    /Cannot build/ && /\/nix\/store\// {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n; next
    }
    /builder for/ && /\/nix\/store\// && /failed/ {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n
    }
  ' | sort -u
}

# Корневая причина: derivation с "Reason: builder failed" (не "dependency
# failed") или старый формат "builder for ... failed".
failed_leaf_names() {
  tr '\r' '\n' <"$1" 2>/dev/null | awk '
    /Cannot build/ && /\/nix\/store\// {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); pending=n; next
    }
    /Reason:/ {
      if (pending != "" && index($0, "dependency failed") == 0) print pending
      pending=""; next
    }
    /builder for/ && /\/nix\/store\// && /failed/ {
      n=$0; sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n); sub(/\.drv.*/, "", n); print n
    }
  ' | sort -u
}

attempt_get() {
  awk -F'\t' -v n="$1" '$1 == n { print $2; exit }' "$ATTEMPT_DB" 2>/dev/null || true
}

attempt_set() {
  {
    awk -F'\t' -v n="$1" '$1 != n' "$ATTEMPT_DB" 2>/dev/null || true
    printf '%s\t%s\n' "$1" "$2"
  } >"$ATTEMPT_DB.tmp" && mv "$ATTEMPT_DB.tmp" "$ATTEMPT_DB"
}

is_skipped_pkg() {
  local s
  for s in "${SKIP_LIST[@]}"; do
    [ "$s" = "$1" ] && return 0
  done
  return 1
}

add_skipped_pkg() {
  if ! is_skipped_pkg "$1"; then
    SKIP_LIST+=("$1")
    write_skip_list "${SKIP_LIST[@]}"
  fi
}

# Чистый список пропусков на старте этой установки.
write_skip_list

BUILD_DONE=0
while [ "$BUILD_DONE" -eq 0 ]; do
  if rebuild_system; then
    BUILD_DONE=1
    break
  fi
  LAST_STEP_LOG="$REBUILD_LOG"
  if lock_is_stale; then
    say INFO "flake.lock is stale, refreshing input" "HEAL"
    if refresh_lock && rebuild_system; then
      BUILD_DONE=1
      break
    fi
    LAST_STEP_LOG="$REBUILD_LOG"
  fi

  # home-manager: "Existing file '...bak' would be clobbered by backing up ...".
  # Удаляем устаревший .bak и повторяем без штрафа (не ошибка пакета).
  clobbered="$(tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
    | sed -nE "s#.*Existing file '([^']+)' would be clobbered.*#\1#p" \
    | head -n1 || true)"
  if [ -n "$clobbered" ]; then
    case "$clobbered" in
      "$HOME"/*.bak)
        say WARN "Removing stale backup $clobbered and retrying" "CLEANUP"
        rm -f "$clobbered" 2>/dev/null || true
        if [ ! -e "$clobbered" ]; then
          continue
        fi
        ;;
    esac
  fi

  mapfile -t failed_leaf < <(failed_leaf_names "$REBUILD_LOG")
  mapfile -t failed_all < <(failed_all_names "$REBUILD_LOG")
  if [ "${#failed_leaf[@]}" -eq 0 ]; then
    if [ "${#failed_all[@]}" -gt 0 ]; then
      failed_leaf=("${failed_all[@]}")
    else
      failed_leaf=("system-build")
    fi
  fi

  fatal_reason=""
  for pkg in "${failed_leaf[@]}"; do
    if [ "$pkg" = "system-build" ]; then
      cnt="$(attempt_get "$pkg")"
      cnt=$(( ${cnt:-0} + 1 ))
      attempt_set "$pkg" "$cnt"
      say WARN "Build failed without a package name (attempt $cnt/$MAX_PKG_ATTEMPTS)" "RETRY"
      if [ "$cnt" -ge "$MAX_PKG_ATTEMPTS" ]; then
        fatal_reason="build failed $cnt times without a clear package name"
      fi
      continue
    fi

    if is_skipped_pkg "$pkg"; then
      # Мог появиться новый верхний пакет в цепочке зависимостей — добавляем
      # все новые имена из цепочки; если новых нет, пропуск не помог.
      new_skip=0
      for s in "${failed_all[@]}"; do
        if [ -n "$s" ] && ! is_skipped_pkg "$s"; then
          add_skipped_pkg "$s"
          new_skip=1
        fi
      done
      if [ "$new_skip" -eq 0 ]; then
        fatal_reason="package $pkg still fails after being skipped (dependency or not in package lists)"
      fi
      continue
    fi

    cnt="$(attempt_get "$pkg")"
    cnt=$(( ${cnt:-0} + 1 ))
    attempt_set "$pkg" "$cnt"
    if [ "$cnt" -ge "$MAX_PKG_ATTEMPTS" ]; then
      say ALERT "Package $pkg failed $cnt times, skipping it for now" "SKIP"
      # Пропускаем не только корневую причину (например source-архив), но и
      # всю цепочку "Cannot build": среди имён есть верхний пакет из
      # environment.systemPackages/home.packages, который и отфильтруется.
      for s in "${failed_all[@]}"; do
        if [ -n "$s" ]; then
          add_skipped_pkg "$s"
        fi
      done
      add_skipped_pkg "$pkg"
    else
      say WARN "Package $pkg failed (attempt $cnt/$MAX_PKG_ATTEMPTS), retrying" "RETRY"
    fi
  done

  if [ -n "$fatal_reason" ]; then
    tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
      | grep -v '^[[:space:]]*$' | tail -n 15 | sed 's/^/    /' || true
    say ALERT "Install aborted: $fatal_reason" "SUMMARY"
    die "nixos-rebuild failed: $fatal_reason"
  fi
  sleep 2
done

# Повторная попытка для пропущенных пакетов в конце.
if [ "${#SKIP_LIST[@]}" -gt 0 ]; then
  say INFO "System built without: ${SKIP_LIST[*]}" "SKIPPED"
  say INFO "Retrying skipped packages at the end" "RETRY"
  retry_list=("${SKIP_LIST[@]}")
  SKIP_LIST=()
  write_skip_list
  if rebuild_system; then
    say OK "Skipped packages installed on retry: ${retry_list[*]}" "INSTALLED"
  else
    LAST_STEP_LOG="$REBUILD_LOG"
    perfail="$(failed_leaf_names "$REBUILD_LOG" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    say WARN "Retry failed${perfail:+ ($perfail)}; permanently skipping: ${retry_list[*]}" "SKIPPED"
    SKIP_LIST=("${retry_list[@]}")
    write_skip_list "${SKIP_LIST[@]}"
    rebuild_system || die "nixos-rebuild failed without skipped packages"
    PERM_SKIPPED=("${retry_list[@]}")
  fi
fi

if [ "${#PERM_SKIPPED[@]}" -gt 0 ]; then
  say ALERT "Skipped packages (failed again at end): ${PERM_SKIPPED[*]}" "SUMMARY"
  say INFO "They stay disabled in hosts/nixos/skip-packages.nix; next install retries them" "NOTE"
fi

say OK "System switched" "SUCCESSFUL"

# Запоминаем выбор extras только после успешной сборки: при падении
# следующий запуск останется на прежнем профиле.
mkdir -p "$(dirname "$EXTRAS_STATE")"
if [ "$EXTRAS" = 1 ]; then
  printf 'extras\n' >"$EXTRAS_STATE"
  say OK "Optional apps enabled (Steam, Discord, PineconeMC, LuaTools, VSCord)" "ENABLED"
else
  rm -f "$EXTRAS_STATE"
fi
mkdir -p "$(dirname "$REV_STATE")"
# Версия установщика — её показывает `/info` (win98-info).
printf '%s\n' "$INSTALLER_BUILD" >"$HOME/.config/nixos-config/build"
if [ -n "${REMOTE_REV:-}" ]; then
  printf '%s\n' "$REMOTE_REV" >"$REV_STATE"
fi

# sudo nixos-rebuild создаёт/обновляет flake.lock от root — иначе следующий
# запуск установщика или `git pull` упрётся в Permission denied.
sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

# Собрать пиксельные иконки сразу после переключения (первый раз долго).
for PI in "$HOME/.nix-profile/bin/pixel-icons" \
          "/etc/profiles/per-user/$(id -un)/bin/pixel-icons"; do
  if [ -x "$PI" ]; then
    say INFO "Building pixel icons" "STARTED"
    run_step "Pixel icons" "$PI" || true
    break
  fi
done

# Анимированные обои (Perlin + mpvpaper) отключены в конфиге. Если mpvpaper
# остался запущен с прошлого раза — гасим, чтобы вернулся обычный чёрный фон.
pkill -x mpvpaper 2>/dev/null || true

# Noctalia хранит настройки из GUI в ~/.local/state/noctalia/settings.toml,
# и этот файл перекрывает наш ~/.config/noctalia/config.toml. Один раз
# убираем старые настройки (с бэкапом), иначе новая панель снизу и тема
# не применятся. Маркер не даёт стирать настройки при каждом обновлении.
NOCTALIA_STATE="$HOME/.local/state/noctalia/settings.toml"
NOCTALIA_MARK="$HOME/.local/state/nixos-config/noctalia-reset-v9"
if [ -f "$NOCTALIA_STATE" ] && [ ! -f "$NOCTALIA_MARK" ]; then
  say ALERT "Resetting Noctalia settings" "BACKUP: $NOCTALIA_STATE.bak"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

# GUI Noctalia пишет свои радиусы (background_radius, input_radius, ...)
# в settings.toml поверх config.toml. Принудительно зануляем их при каждом
# обновлении, иначе углы снова становятся круглыми после похода в настройки.
if [ -f "$NOCTALIA_STATE" ]; then
  if grep -Eq '^[[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=[[:space:]]*([1-9]|[0-9]*\.0*[1-9])' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Noctalia corner radii zeroed" "DONE"
    sed -i -E 's/^([[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=)[[:space:]]*[0-9.]+/\1 0.0/' "$NOCTALIA_STATE" 2>/dev/null || true
  fi
  # Панель/шрифт из GUI тоже перекрывают config.toml. Удаляем только ключи,
  # которыми управляет конфиг, остальные настройки пользователя не трогаем.
  sed -i -E '/^[[:space:]]*(control_center_position|control_center_placement|open_near_click_control_center|font_family)[[:space:]]*=/d' "$NOCTALIA_STATE" 2>/dev/null || true

  # Кнопка «Пуск»: если в state остались старые custom_label/actions для
  # [widget.launcher], они перекроют config.toml. Виджет launcher целиком
  # задаётся конфигом, поэтому выкидываем его секции из state (остальные
  # настройки пользователя не трогаем).
  if grep -Eq '^\[widget\.launcher(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing old Start button from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[widget\.launcher(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  # Док слева отключён: вычищаем его секции из state, иначе старые
  # GUI-настройки могут снова включить его поверх config.toml.
  if grep -Eq '^\[dock(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing dock settings from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[dock(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  # В state мог остаться старый pinned без pcmanfm — конфиг важнее.
  if grep -Eq '^\[widget\.taskbar\]' "$NOCTALIA_STATE" 2>/dev/null; then
    awk '
      /^\[/ { in_taskbar = ($0 ~ /^\[widget\.taskbar\]/) }
      in_taskbar && /^[[:space:]]*pinned[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi
fi

# Noctalia и dicons теперь systemd user services (home/eblan/default.nix):
# они сами перезапускаются при падении и пишут логи в journal. После switch
# в живой сессии перезапускаем их, чтобы применилась новая сборка/конфиг.
# Пакеты обёрнуты makeWrapper (bin/foo -> .foo-wrapped), поэтому pgrep/pkill
# по имени процесса ненадёжны — ищем по пути в cmdline ('/bin/foo').
if [ -n "${WAYLAND_DISPLAY:-}" ]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat noctalia.service >/dev/null 2>&1; then
    say INFO "Restarting Noctalia (systemd)" "RESTART"
    systemctl --user stop noctalia.service >/dev/null 2>&1 || true
    pkill -x noctalia 2>/dev/null || true
    pkill -f '/bin/noctalia' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/noctalia' >/dev/null 2>&1 || break
      sleep 1
    done
    systemctl --user reset-failed noctalia.service >/dev/null 2>&1 || true
    systemctl --user start noctalia.service >/dev/null 2>&1 || true
  elif command -v noctalia >/dev/null 2>&1 \
       && { pgrep -x noctalia >/dev/null 2>&1 || pgrep -f '/bin/noctalia' >/dev/null 2>&1; }; then
    say INFO "Restarting Noctalia" "RESTART"
    pkill -x noctalia 2>/dev/null || true
    pkill -f '/bin/noctalia' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/noctalia' >/dev/null 2>&1 || break
      sleep 1
    done
    setsid noctalia >/dev/null 2>&1 < /dev/null &
  fi

  # Old Caja desktop service/process from previous builds: stop it so it does
  # not conflict with dicons.
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat caja-desktop.service >/dev/null 2>&1; then
    systemctl --user stop caja-desktop.service >/dev/null 2>&1 || true
    systemctl --user disable caja-desktop.service >/dev/null 2>&1 || true
  fi
  pkill -f '/bin/caja --desktop' 2>/dev/null || true

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat dicons.service >/dev/null 2>&1; then
    say INFO "Restarting dicons (systemd)" "RESTART"
    systemctl --user stop dicons.service >/dev/null 2>&1 || true
    pkill -x dicons 2>/dev/null || true
    pkill -f '/bin/dicons' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/dicons' >/dev/null 2>&1 || break
      sleep 1
    done
    systemctl --user reset-failed dicons.service >/dev/null 2>&1 || true
    systemctl --user start dicons.service >/dev/null 2>&1 || true
  elif command -v dicons >/dev/null 2>&1 \
       && ! pgrep -f '/bin/dicons' >/dev/null 2>&1; then
    say INFO "Starting dicons" "START"
    setsid dicons >/dev/null 2>&1 < /dev/null &
  fi
fi

# Старый кастомный desktop-icons удалён: если процесс ещё висит с прошлой
# сессии, гасим его, чтобы он не перекрывал окна до перезахода.
if pgrep -x desktop-icons >/dev/null 2>&1; then
  say INFO "Stopping old desktop-icons" "STOP"
  pkill -x desktop-icons 2>/dev/null || true
fi

# После успешной сборки чистим старые поколения и неиспользуемые копии
# конфигурации в store: на 20 ГБ они копятся быстрее всего.
if command -v home-manager >/dev/null 2>&1; then
  say INFO "Deleting old home-manager generations" "GC"
  home-manager expire-generations "-3 days" >/dev/null 2>&1 || true
fi
say INFO "Deleting old NixOS generations" "GC"
sudo nix-collect-garbage --delete-older-than 3d >/dev/null 2>&1 || true
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 6291456 ]; then
  say ALERT "Low disk space after build" "FULL GC"
  sudo nix-collect-garbage -d >/dev/null 2>&1 || true
  sudo nix store gc >/dev/null 2>&1 || true
fi

say OK "Installation complete: $DEST" "SUCCESSFUL"
if [ -n "${BUILD_THROTTLE:-}" ]; then
  say INFO "$BUILD_THROTTLE" "DONE"
fi
if [ "$EXTRAS" = 1 ]; then
  say INFO "Steam: launch once, then install LuaTools with luatools-moon-setup" "OPTIONAL"
fi

# Финал: 1 - reboot, 2 - relogin, 3 - do nothing. В графической сессии через
# AUTO_RELOGIN_TIMEOUT секунд (по умолчанию 20) автоматически делаем relogin:
# после switch оболочка может упасть/не подхватить новое окружение, а relogin
# возвращает чистый вход в систему. Любой выбор 1/2/3 прерывает ожидание.
# AUTO_RELOGIN_TIMEOUT=0 отключает автоматический relogin.
# В неинтерактивном запуске (pipe/CI) ничего не трогаем.
if [ -t 0 ] && [ -t 1 ]; then
  AUTO_RELOGIN_TIMEOUT="${AUTO_RELOGIN_TIMEOUT:-20}"
  case "$AUTO_RELOGIN_TIMEOUT" in
    ''|*[!0-9]*) AUTO_RELOGIN_TIMEOUT=20 ;;
  esac
  FINAL_DEFAULT=3
  if [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ] \
     || [ "${XDG_SESSION_TYPE:-}" = "wayland" ] \
     || [ "${XDG_SESSION_TYPE:-}" = "x11" ]; then
    FINAL_DEFAULT=2
  fi

  while :; do
    printf '\n'
    if [ "$FINAL_DEFAULT" = 2 ] && [ "$AUTO_RELOGIN_TIMEOUT" -gt 0 ]; then
      say INFO "Completion: 1 - reboot, 2 - relogin, 3 - do nothing (auto-relogin in ${AUTO_RELOGIN_TIMEOUT}s)" "SELECT"
      printf '  Choice [1/2/3] (Enter = relogin): '
    else
      say INFO "Completion: 1 - reboot, 2 - relogin (exit to login screen), 3 - do nothing" "SELECT"
      printf '  Choice [1/2/3]: '
    fi

    action=""
    timed_out=0
    if [ "$FINAL_DEFAULT" = 2 ] && [ "$AUTO_RELOGIN_TIMEOUT" -gt 0 ]; then
      if ! IFS= read -r -t "$AUTO_RELOGIN_TIMEOUT" action; then
        timed_out=1
      fi
    elif ! IFS= read -r action; then
      action=3
    fi

    if [ "$timed_out" -eq 1 ]; then
      printf '\n'
      say INFO "No choice in ${AUTO_RELOGIN_TIMEOUT}s - automatic relogin" "TIMEOUT"
      action=2
    else
      action="${action:-$FINAL_DEFAULT}"
    fi

    case "$action" in
      1|r|R|reboot|REBOOT)
        say OK "Rebooting system" "REBOOT"
        sudo systemctl reboot
        exit 0
        ;;
      2|l|L|relogin|RELOGIN|logout)
        say OK "Logging out (relogin)" "RELOGIN"
        loginctl terminate-user "$(id -un)"
        exit 0
        ;;
      3|n|N|none|NONE|"")
        say OK "Skipped reboot and relogin" "SKIPPED"
        exit 0
        ;;
      *)
        say WARN "Unknown choice: $action" "RETRY"
        ;;
    esac
  done
else
  say INFO "Relogin or reboot may be required after kernel, bootloader, or session variable changes" "OPTIONAL"
fi

# WIN98_INSTALLER_EOF
