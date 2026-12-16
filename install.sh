#!/usr/bin/env bash
# Установка/обновление этого конфига на уже установленной NixOS.
# Запускать обычным пользователем. Использование:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh)
# или:
#   nix run github:ArkadiPorovozov/nix-conf#install
# Необязательные приложения (Steam, Discord, PineconeMC, LuaTools, VSCord):
#   EXTRAS=1 bash <(curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh)
# Установщик сам проверяет последний коммит ветки и перезапускается свежим.
set -euo pipefail


REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

# Метка версии установщика — чтобы по логу было видно, что запустился
# свежий скрипт, а не закэшированная копия с CDN.
INSTALLER_BUILD="2026-12-16.2"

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

# Сетевые таймауты Nix. Без них загрузка с зеркала, которое просто не отвечает,
# висит бесконечно и выглядит как зависший установщик.
NIX_CONF="experimental-features = nix-command flakes
connect-timeout = 20
stalled-download-timeout = 60
download-attempts = 3"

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
    progress=" · $done_mb/$total_mb МБ"
  elif [ "$done_mb" -gt 0 ]; then
    progress=" · $done_mb МБ"
  fi
  status INFO "$label ($((el / 60))м $((el % 60))с$progress)" "${last:-WORKING}"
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

say INFO "Установка конфигурации (сборка $INSTALLER_BUILD)" "STARTED"

[ "$(id -u)" -ne 0 ] || die "Запустите как пользователь, не через sudo."

# --- самопроверка версии ------------------------------------------------------
# Установщик узнаёт последний коммит ветки и, если локальная копия отличается,
# перезапускает сам себя уже свежей версией. Дочерний процесс получает
# INSTALLER_REV и повторно не обновляется (защита от бесконечного цикла).
INSTALLER_REV="${INSTALLER_REV:-}"

latest_rev() {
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
  return 1
}

if [ -z "$INSTALLER_REV" ] && command -v curl >/dev/null 2>&1; then
  if new_rev="$(latest_rev)"; then
    tmp_self="$(mktemp)"
    got=0
    for url in \
      "https://cdn.jsdelivr.net/gh/$REPO@$new_rev/install.sh" \
      "https://raw.githack.com/$REPO/$new_rev/install.sh" \
      "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$new_rev/install.sh"
    do
      if curl -fsSL --retry 1 --connect-timeout 15 --max-time 60 \
           --speed-time 20 --speed-limit 512 "$url" -o "$tmp_self" 2>/dev/null \
         && head -n1 "$tmp_self" | grep -q '^#!/usr/bin/env bash'; then
        got=1
        break
      fi
    done
    if [ "$got" -eq 1 ]; then
      if [ -f "$0" ] && cmp -s "$tmp_self" "$0"; then
        say INFO "Версия установщика: $new_rev" "CONFIRMED"
        rm -f "$tmp_self"
      else
        say ALERT "Новая ревизия: $new_rev" "RESTART"
        INSTALLER_REV="$new_rev" SKIP_SELF_UPDATE=1 exec bash "$tmp_self" "$@"
      fi
    else
      say WARN "Проверка обновлений недоступна" "CONTINUE"
      rm -f "$tmp_self"
    fi
  else
    # API GitHub отдаёт 403 на общем IP. Тогда проверяем свежесть по
    # raw-источникам: они без CDN-кэша, в отличие от jsdelivr @main,
    # который может сутками отдавать старый install.sh.
    tmp_self="$(mktemp)"
    got=0
    for url in \
      "https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh" \
      "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH/install.sh"
    do
      if curl -fsSL --retry 1 --connect-timeout 15 --max-time 60 \
           --speed-time 20 --speed-limit 512 "$url" -o "$tmp_self" 2>/dev/null \
         && head -n1 "$tmp_self" | grep -q '^#!/usr/bin/env bash'; then
        got=1
        break
      fi
    done
    if [ "$got" -eq 1 ] && [ -f "$0" ] && ! cmp -s "$tmp_self" "$0"; then
      say ALERT "Найден свежий установщик" "RESTART"
      INSTALLER_REV="branch-head" SKIP_SELF_UPDATE=1 exec bash "$tmp_self" "$@"
    elif [ "$got" -eq 1 ]; then
      say INFO "Установщик актуален" "CONFIRMED"
    fi
    rm -f "$tmp_self"
  fi
fi

# Если запускаем из nix run — SRC уже задан. Во всех остальных случаях
# ВСЕГДА качаем свежий архив: локальная копия в ~/nixos-config легко
# оказывается старее репозитория и тянет старые ошибки.
if [ -z "$SRC" ]; then
  command -v curl >/dev/null || die "curl не найден"
  command -v tar >/dev/null || die "tar не найден"
  SRC="$(mktemp -d)"
  SRC_TEMP=1
  say INFO "Источник: $REPO@$BRANCH" "REMOTE"
  # raw.githubusercontent.com в РФ периодически отдаёт HTML-заглушку вместо
  # файла, поэтому пробуем несколько путей к одному и тому же архиву.
  fetched=0
  for url in \
    "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" \
    "https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz" \
    "https://ghproxy.net/https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz"
  do
    say INFO "Загрузка $REPO@$BRANCH: $url"
    if curl -fsSL --retry 2 --connect-timeout 15 --max-time 1800 \
         --speed-time 30 --speed-limit 1024 "$url" \
         | tar -xz -C "$SRC" --strip-components=1 2>/dev/null; then
      fetched=1
      break
    fi
  done
  [ "$fetched" -eq 1 ] || die "Архив недоступен. Проверьте сеть или выполните: git clone https://github.com/$REPO \"\$DEST\""
fi

[ -f "$SRC/flake.nix" ] || die "flake.nix не найден в $SRC"

if [ "$SRC" != "$DEST" ]; then
  say INFO "Копирование конфигурации в $DEST" "CONFIRMED"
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
    say ALERT "Старая копия содержит root-файлы" "SUDO CLEANUP"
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
  say INFO "Копирование /etc/nixos/hardware-configuration.nix" "FOUND"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  say ALERT "/etc/nixos/hardware-configuration.nix не найден" "GENERATED"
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
  say INFO "Автоподключение общего NTFS-раздела отключено (NO_DATA)" "SKIP"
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
          say WARN "DATA_DEVICE=$DATA_DEVICE не NTFS (${FSTYPE:-?})" "IGNORED"
          ;;
      esac
    else
      say WARN "DATA_DEVICE=$DATA_DEVICE не является блочным устройством" "IGNORED"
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
      say INFO "NTFS $DATA_DEV уже описан в hardware-configuration.nix" "SKIP"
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
      say OK "Общий NTFS $DATA_DEV (${DATA_GIB} ГиБ) → $DATA_MOUNT" "MOUNTED"
    fi
  elif [ -n "$DATA_DEV" ]; then
    say WARN "У NTFS $DATA_DEV нет UUID — пропускаю" "SKIP"
  else
    say INFO "Общий NTFS-раздел >= 150 ГиБ не найден" "SKIP"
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
  say INFO "BIOS: GRUB на /dev/$ROOT_DISK" "CONFIGURED"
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
    WIN_NOTE="; Windows Boot Manager на том же ESP — будет в меню systemd-boot"
  fi
  if [ -n "${BOOT_SIZE_KB:-}" ] && [ "$BOOT_SIZE_KB" -lt 524288 ]; then
    say ALERT "ESP в /boot всего $((BOOT_SIZE_KB / 1024)) МиБ — ядрам NixOS может не хватить места" "USE /boot/efi"
    say WARN "Для dual-boot надёжнее смонтировать Windows ESP в /boot/efi и перезапустить установщик (будет GRUB)" "RECOMMENDED"
    say INFO "UEFI: ESP смонтирован в /boot, ставим systemd-boot (лимит 2 поколения)$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ lib, ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = lib.mkForce 2;
}
EOF
  else
    say INFO "UEFI: ESP смонтирован в /boot, ставим systemd-boot$WIN_NOTE" "CONFIGURED"
    cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
EOF
  fi
elif [ "$(findmnt -no FSTYPE /boot/efi 2>/dev/null || true)" = "vfat" ]; then
  say INFO "UEFI: ESP в /boot/efi, ставим GRUB (Windows ищется os-prober)" "CONFIGURED"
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
  die "UEFI: ESP (vfat) не смонтирован ни в /boot, ни в /boot/efi. Смонтируй Windows ESP в /boot/efi (не форматируя) и запусти установщик снова."
fi

# Если конфиг — git-клон, flake увидит только отслеживаемые файлы,
# поэтому добавляем hardware-configuration.nix и правки в индекс.
if [ -d "$DEST/.git" ]; then
  say INFO "Индексирую изменения для flake" "CONFIRMED"
  git -C "$DEST" add -A
fi

say INFO "Запрашиваю привилегии" "SUDO"
sudo -v

# home-manager поколения — тоже GC-корни. Root-овый nix-collect-garbage их
# не трогает, поэтому store не освобождается. Просрочиваем как пользователь.
if command -v home-manager >/dev/null 2>&1; then
  say INFO "Удаление поколений home-manager старше 7 дней" "GC"
  home-manager expire-generations "-7 days" >/dev/null 2>&1 || true
fi
# nix-collect-garbage здесь НЕ вызываем: он удалит скачанные зависимости,
# и следующая попытка будет качать их заново. Только после успеха.

# GC перед сборкой НЕ запускаем: он удаляет скачанные из кэша зависимости,
# и следующая попытка качает их заново. Чистим только поколения (без
# nix store gc), а полный GC делаем после успешной сборки.
say INFO "GC отложен до успешной сборки" "SKIP"
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 2097152 ]; then
  say ALERT "Критически мало места (~$((AVAIL_KB / 1024)) МиБ)" "NO GC BEFORE BUILD"
  die "Освободи место вручную (например sudo nix-collect-garbage --delete-older-than 3d) и запусти снова; автоматический GC до успешной сборки отключён."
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
  if [ -n "$input" ] && run_step "Обновление входа $input" \
       env NIX_CONFIG="$NIX_CONF" nix flake update "$input" --flake "$DEST"; then
    say OK "flake.lock обновлён: $input" "DONE"
    return 0
  fi
  say ALERT "Точечное обновление не удалось" "REFRESH ALL"
  run_step "Обновление flake.lock" \
    env NIX_CONFIG="$NIX_CONF" nix flake update --flake "$DEST" || return 1
  say OK "flake.lock обновлён" "DONE"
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
say INFO "Загрузка входов флейка" "STARTED"
if step_with_lock_heal "Загрузка входов флейка" \
     env NIX_CONFIG="$NIX_CONF" nix flake archive "$DEST"; then
  say OK "Входы флейка на месте" "DONE"
else
  say WARN "Входы флейка загрузить не удалось" "CONTINUE"
fi

# Отдельный шаг загрузки: подставляем всё, что есть в cache.nixos.org,
# НЕ собирая локальные компоненты (max-jobs 0 = только substitution).
# Ошибка ожидаема: локальные пакеты (perlin-wallpaper и т.п.) в кэше нет,
# их соберём на шаге системы.
say INFO "Предзагрузка зависимостей системы" "STARTED"
if step_with_lock_heal --quiet-fail "Предзагрузка зависимостей системы" \
     env NIX_CONFIG="$NIX_CONF" \
     nix build --no-link --option max-jobs 0 \
     "$DEST#nixosConfigurations.$HOST.config.system.build.toplevel"; then
  say OK "Зависимости системы загружены из кэша" "DONE"
else
  say INFO "Осталось собрать только локальные компоненты" "EXPECTED"
fi

say INFO "Сборка и переключение системы (профиль: $HOST)" "STARTED"
# Долгие шаги выше могли истечь по sudo timestamp (по умолчанию 15 минут).
sudo -v
REBUILD_LOG="$(mktemp)"

# Вывод nixos-rebuild дублируем в лог: если сборка упадёт на устаревшем
# narHash, по этому тексту мы поймём, какой вход обновить, и повторим.
# Параллельно раз в 5 секунд обновляем строку со скачанным объёмом.
rebuild_system() {
  local rx0 start watcher rc
  : >"$REBUILD_LOG"
  rx0="$(net_rx)"
  start="$SECONDS"
  (
    while :; do
      sleep 5
      print_progress "Сборка системы" "$REBUILD_LOG" "$rx0" "$start"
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

if ! rebuild_system; then
  LAST_STEP_LOG="$REBUILD_LOG"
  if lock_is_stale; then
    refresh_lock
    rebuild_system || die "nixos-rebuild завершился с ошибкой"
  else
    say WARN "Повтор с явными flakes-флагами" "RETRY"
    rebuild_system || die "nixos-rebuild завершился с ошибкой"
  fi
fi
say OK "Система переключена" "SUCCESSFUL"

# Запоминаем выбор extras только после успешной сборки: при падении
# следующий запуск останется на прежнем профиле.
mkdir -p "$(dirname "$EXTRAS_STATE")"
if [ "$EXTRAS" = 1 ]; then
  printf 'extras\n' >"$EXTRAS_STATE"
  say OK "Необязательные приложения включены (Steam, Discord, PineconeMC, LuaTools, VSCord)" "ENABLED"
else
  rm -f "$EXTRAS_STATE"
fi

# sudo nixos-rebuild создаёт/обновляет flake.lock от root — иначе следующий
# запуск установщика или `git pull` упрётся в Permission denied.
sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

# Собрать пиксельные иконки сразу после переключения (первый раз долго).
for PI in "$HOME/.nix-profile/bin/pixel-icons" \
          "/etc/profiles/per-user/$(id -un)/bin/pixel-icons"; do
  if [ -x "$PI" ]; then
    say INFO "Сборка пиксельных иконок" "STARTED"
    run_step "Пиксельные иконки" "$PI" || true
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
  say ALERT "Сброс настроек Noctalia" "BACKUP: $NOCTALIA_STATE.bak"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

# GUI Noctalia пишет свои радиусы (background_radius, input_radius, ...)
# в settings.toml поверх config.toml. Принудительно зануляем их при каждом
# обновлении, иначе углы снова становятся круглыми после похода в настройки.
if [ -f "$NOCTALIA_STATE" ]; then
  if grep -Eq '^[[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=[[:space:]]*([1-9]|[0-9]*\.0*[1-9])' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Скругления Noctalia обнулены" "DONE"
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
    say INFO "Удаление старой кнопки «Пуск» из состояния Noctalia" "DONE"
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
    say INFO "Удаление настроек дока из состояния Noctalia" "DONE"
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
    say INFO "Перезапуск Noctalia (systemd)" "RESTART"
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
    say INFO "Перезапуск Noctalia" "RESTART"
    pkill -x noctalia 2>/dev/null || true
    pkill -f '/bin/noctalia' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -f '/bin/noctalia' >/dev/null 2>&1 || break
      sleep 1
    done
    setsid noctalia >/dev/null 2>&1 < /dev/null &
  fi

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat dicons.service >/dev/null 2>&1; then
    say INFO "Перезапуск dicons (systemd)" "RESTART"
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
       && ! { pgrep -x dicons >/dev/null 2>&1 || pgrep -f '/bin/dicons' >/dev/null 2>&1; }; then
    say INFO "Запуск dicons" "START"
    setsid dicons >/dev/null 2>&1 < /dev/null &
  fi
fi

# Старый кастомный desktop-icons удалён: если процесс ещё висит с прошлой
# сессии, гасим его, чтобы он не перекрывал окна до перезахода.
if pgrep -x desktop-icons >/dev/null 2>&1; then
  say INFO "Остановка старого desktop-icons" "STOP"
  pkill -x desktop-icons 2>/dev/null || true
fi

# После успешной сборки чистим старые поколения и неиспользуемые копии
# конфигурации в store: на 20 ГБ они копятся быстрее всего.
if command -v home-manager >/dev/null 2>&1; then
  say INFO "Удаление старых поколений home-manager" "GC"
  home-manager expire-generations "-3 days" >/dev/null 2>&1 || true
fi
say INFO "Удаление старых поколений NixOS" "GC"
sudo nix-collect-garbage --delete-older-than 3d >/dev/null 2>&1 || true
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 6291456 ]; then
  say ALERT "Мало места после сборки" "FULL GC"
  sudo nix-collect-garbage -d >/dev/null 2>&1 || true
  sudo nix store gc >/dev/null 2>&1 || true
fi

say OK "Установка завершена: $DEST" "SUCCESSFUL"
say INFO "Перезагрузка не требуется" "DONE"
say INFO "После смены ядра, загрузчика или переменных сессии нужен relogin или reboot" "OPTIONAL"
if [ "$EXTRAS" = 1 ]; then
  say INFO "Steam: запусти один раз, затем поставь LuaTools командой luatools-moon-setup" "OPTIONAL"
fi
