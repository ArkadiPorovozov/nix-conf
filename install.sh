#!/usr/bin/env bash
# Установка/обновление этого конфига на уже установленной NixOS.
# Запускать обычным пользователем. Использование:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh)
# или:
#   nix run github:ArkadiPorovozov/nix-conf#install
# Установщик сам проверяет последний коммит ветки и перезапускается свежим.
set -euo pipefail


REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

DEST="${DEST:-$HOME/nixos-config}"
SRC="${FLAKE_SRC:-}"

# --- профиль: VM или обычное железо -----------------------------------------
# На VM нельзя включать проприетарный NVIDIA (его там нет) — берём #vm.
HOST="${HOST:-}"
if [ -z "$HOST" ]; then
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --quiet; then
    HOST="vm"
  else
    HOST="nixos"
  fi
fi

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31moshibka:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Zapusti kak obychnyi polzovatel, ne cherez sudo."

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
    sha="$(curl -fsSL --retry 1 --connect-timeout 10 "$api" 2>/dev/null \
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
      if curl -fsSL --retry 1 --connect-timeout 15 "$url" -o "$tmp_self" 2>/dev/null \
         && head -n1 "$tmp_self" | grep -q '^#!/usr/bin/env bash'; then
        got=1
        break
      fi
    done
    if [ "$got" -eq 1 ]; then
      if [ -f "$0" ] && cmp -s "$tmp_self" "$0"; then
        log "Ustanovshchik aktualen: $new_rev"
        rm -f "$tmp_self"
      else
        log "Naiden novyi kommit $new_rev — zapuskayu svezhii ustanovshchik"
        INSTALLER_REV="$new_rev" SKIP_SELF_UPDATE=1 exec bash "$tmp_self" "$@"
      fi
    else
      log "Ne smog proverit obnovlenie, prodolzhayu tekushchei versiei"
      rm -f "$tmp_self"
    fi
  fi
fi

# Если запускаем из скачанного tarball'а или из nix run — SRC уже задан,
# иначе качаем репозиторий с GitHub.
if [ -z "$SRC" ]; then
  if [ -f "./flake.nix" ]; then
    SRC="$PWD"
  else
    command -v curl >/dev/null || die "Nuzhen curl."
    command -v tar >/dev/null || die "Nuzhen tar."
    SRC="$(mktemp -d)"
    # raw.githubusercontent.com в РФ периодически отдаёт HTML-заглушку вместо
    # файла, поэтому пробуем несколько путей к одному и тому же архиву.
    fetched=0
    for url in \
      "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" \
      "https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz" \
      "https://ghproxy.net/https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz"
    do
      log "Kachayu $REPO@$BRANCH: $url"
      if curl -fsSL --retry 2 --connect-timeout 15 "$url" \
           | tar -xz -C "$SRC" --strip-components=1 2>/dev/null; then
        fetched=1
        break
      fi
    done
    [ "$fetched" -eq 1 ] || die "Ne smog skachat arkhiv. Prover set ili sdelai: git clone https://github.com/$REPO \"\$DEST\""
  fi
fi

[ -f "$SRC/flake.nix" ] || die "V $SRC net flake.nix"

if [ "$SRC" != "$DEST" ]; then
  log "Kopiruyu konfig v $DEST"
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
    log "Ubirayu staruyu kopiyu cherez sudo (v nei root-ovye faily)"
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
  log "Beru zhelezo iz /etc/nixos/hardware-configuration.nix"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  log "Generiruyu hardware-configuration.nix"
  sudo nixos-generate-config --show-hardware-config > "$HW"
fi

# --- загрузчик ---------------------------------------------------------------
# systemd-boot ставится только если /boot — смонтированный vfat ESP (UEFI).
# На BIOS (дефолт VirtualBox) /boot — обычный каталог, и systemd-boot падает
# с "is not a mounted partition". Тогда нужен GRUB на диск.
BOOT="$DEST/hosts/nixos/boot.nix"

if [ ! -d /sys/firmware/efi ]; then
  ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
  ROOT_DISK=""
  if [ -n "$ROOT_SRC" ]; then
    ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)"
  fi
  [ -n "$ROOT_DISK" ] || ROOT_DISK="sda"
  log "BIOS-zagruzka: GRUB na /dev/$ROOT_DISK"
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
  log "UEFI: systemd-boot (ESP smontirovan v /boot)"
  cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
EOF
else
  log "UEFI bez ESP v /boot: GRUB s efiInstallAsRemovable"
  cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.grub = {
    enable = true;
    device = "nodev";
    efiSupport = true;
    efiInstallAsRemovable = true;
    efiSysMountPoint = "/boot/efi";
  };
}
EOF
fi

# Если конфиг — git-клон, flake увидит только отслеживаемые файлы,
# поэтому добавляем hardware-configuration.nix и правки в индекс.
if [ -d "$DEST/.git" ]; then
  log "Indeksiruyu izmeneniya dlya flake"
  git -C "$DEST" add -A
fi

log "Zaprashivayu sudo..."
sudo -v

# Nix падает с "No space left on device" на линковке, если /nix/store забит.
# Если свободно меньше ~6 GiB — чистим старые поколения и мусор в store.
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 6291456 ]; then
  log "Malo mesta na /nix/store (~$((AVAIL_KB / 1024)) MiB) - chishchu starye pokoleniya..."
  sudo nix-collect-garbage --delete-older-than 7d >/dev/null 2>&1 || true
  AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 3145728 ]; then
    log "Vse eshe malo mesta - udalyayu vse starye pokoleniya..."
    sudo nix-collect-garbage -d >/dev/null 2>&1 || true
    sudo nix store gc >/dev/null 2>&1 || true
  fi
fi

# /etc/nix/nix.conf на NixOS — symlink в read-only store, писать туда нельзя.
# Включаем flakes через NIX_CONFIG, который nix читает из окружения.
log "Sobirayu i pereklyuchayu sistemu (profil: $HOST, pervyi raz eto dolgo)"
if ! sudo env NIX_CONFIG="experimental-features = nix-command flakes" \
      nixos-rebuild switch --flake "$DEST#$HOST"; then
  log "Povtoryayu s --option experimental-features..."
  sudo nixos-rebuild switch --flake "$DEST#$HOST" \
    --option experimental-features "nix-command flakes"
fi

# sudo nixos-rebuild создаёт/обновляет flake.lock от root — иначе следующий
# запуск установщика или `git pull` упрётся в Permission denied.
sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

# Собрать пиксельные иконки сразу после переключения (первый раз долго).
for PI in "$HOME/.nix-profile/bin/pixel-icons" \
          "/etc/profiles/per-user/$(id -un)/bin/pixel-icons"; do
  if [ -x "$PI" ]; then
    log "Sobirayu pikselynye ikonki (pervyi raz dolgo)..."
    "$PI" >/dev/null 2>&1 || true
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
NOCTALIA_MARK="$HOME/.local/state/nixos-config/noctalia-reset-v8"
if [ -f "$NOCTALIA_STATE" ] && [ ! -f "$NOCTALIA_MARK" ]; then
  log "Sbrasyvayu starye nastroiki Noctalia (bekap: $NOCTALIA_STATE.bak)"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

# GUI Noctalia пишет свои радиусы (background_radius, input_radius, ...)
# в settings.toml поверх config.toml. Принудительно зануляем их при каждом
# обновлении, иначе углы снова становятся круглыми после похода в настройки.
if [ -f "$NOCTALIA_STATE" ]; then
  if grep -Eq '^[[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=[[:space:]]*([1-9]|[0-9]*\.0*[1-9])' "$NOCTALIA_STATE" 2>/dev/null; then
    log "Ubirau skrugleniya v Noctalia (radiusy -> 0)"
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
    log "Ubirau staruyu nastroyku knopki Pusk v Noctalia state"
    awk '
      /^\[/ { skip = ($0 ~ /^\[widget\.launcher(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi
fi

# Noctalia zapushchen niri pri starte sessii i sam ne perezagruzitsya posle
# nixos-rebuild: bez etogo staraya sborka s kruglymi uglami prodolzhit rabotat.
if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v noctalia >/dev/null 2>&1 \
   && pgrep -x noctalia >/dev/null 2>&1; then
  log "Perezapuskayu Noctalia..."
  pkill -x noctalia 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    pgrep -x noctalia >/dev/null 2>&1 || break
    sleep 1
  done
  setsid noctalia >/dev/null 2>&1 < /dev/null &
fi

# Рабочий стол desktop-icons запускается вместе с сессией niri. После
# пересборки поднимаем свежий бинарник, не дожидаясь перезахода.
if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v desktop-icons >/dev/null 2>&1; then
  log "Perezapuskayu desktop-icons..."
  pkill -x desktop-icons 2>/dev/null || true
  sleep 1
  setsid desktop-icons >/dev/null 2>&1 < /dev/null &
fi

log "Gotovo. Konfig lezhit v $DEST"
log "Switch uzhe primenen: reboot NE nuzhen, sessiyu ne trogali."
log "Esli menyali yadro/zagruzchik ili hoteli primenit novye sessionVariables —"
log "prosto vyidi i zaydi snova (ili relogin), libo reboot."
