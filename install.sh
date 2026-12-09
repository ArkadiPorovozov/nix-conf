#!/usr/bin/env bash
# Установка/обновление этого конфига на уже установленной NixOS.
# Запускать обычным пользователем. Использование:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh)
# или:
#   nix run github:ArkadiPorovozov/nix-conf#install
# Установщик сам проверяет последний коммит ветки и перезапускается свежим.
set -euo pipefail

# >>> поменяй на свой репозиторий <<<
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
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Запусти как обычный пользователь, не через sudo."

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
        log "Установщик актуален: $new_rev"
        rm -f "$tmp_self"
      else
        log "Найден новый коммит $new_rev — запускаю свежий установщик"
        INSTALLER_REV="$new_rev" SKIP_SELF_UPDATE=1 exec bash "$tmp_self" "$@"
      fi
    else
      log "Не смог проверить обновление, продолжаю текущей версией"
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
    command -v curl >/dev/null || die "Нужен curl."
    command -v tar >/dev/null || die "Нужен tar."
    SRC="$(mktemp -d)"
    # raw.githubusercontent.com в РФ периодически отдаёт HTML-заглушку вместо
    # файла, поэтому пробуем несколько путей к одному и тому же архиву.
    fetched=0
    for url in \
      "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" \
      "https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz" \
      "https://ghproxy.net/https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz"
    do
      log "Качаю $REPO@$BRANCH: $url"
      if curl -fsSL --retry 2 --connect-timeout 15 "$url" \
           | tar -xz -C "$SRC" --strip-components=1 2>/dev/null; then
        fetched=1
        break
      fi
    done
    [ "$fetched" -eq 1 ] || die "Не смог скачать архив. Проверь сеть или сделай: git clone https://github.com/$REPO \"\$DEST\""
  fi
fi

[ -f "$SRC/flake.nix" ] || die "В $SRC нет flake.nix"

if [ "$SRC" != "$DEST" ]; then
  log "Копирую конфиг в $DEST"
  # Прошлый запуск мог оставить root-овые файлы: sudo nixos-rebuild пишет
  # flake.lock в каталог конфига. Тогда chmod/cp падают с EPERM.
  if [ -e "$DEST" ] && ! rm -rf "$DEST" 2>/dev/null; then
    log "Убираю старую копию через sudo (в ней root-овые файлы)"
    sudo rm -rf "$DEST"
  fi
  mkdir -p "$DEST"
  cp -a "$SRC"/. "$DEST"/
  chmod -R u+w "$DEST"
  # чтобы flake не игнорировал hardware-configuration.nix как untracked
  rm -rf "$DEST/.git"
fi

HW="$DEST/hosts/nixos/hardware-configuration.nix"

if [ -f /etc/nixos/hardware-configuration.nix ]; then
  log "Беру железо из /etc/nixos/hardware-configuration.nix"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  log "Генерирую hardware-configuration.nix"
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
  log "BIOS-загрузка: GRUB на /dev/$ROOT_DISK"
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
  log "UEFI: systemd-boot (ESP смонтирован в /boot)"
  cat > "$BOOT" <<'EOF'
{ ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
EOF
else
  log "UEFI без ESP в /boot: GRUB с efiInstallAsRemovable"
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
  log "Индексирую изменения для flake"
  git -C "$DEST" add -A
fi

log "Запрашиваю sudo..."
sudo -v

# /etc/nix/nix.conf на NixOS — symlink в read-only store, писать туда нельзя.
# Включаем flakes через NIX_CONFIG, который nix читает из окружения.
log "Собираю и переключаю систему (профиль: $HOST, первый раз это долго)"
if ! sudo env NIX_CONFIG="experimental-features = nix-command flakes" \
      nixos-rebuild switch --flake "$DEST#$HOST"; then
  log "Повторяю с --option experimental-features..."
  sudo nixos-rebuild switch --flake "$DEST#$HOST" \
    --option experimental-features "nix-command flakes"
fi

# sudo nixos-rebuild создаёт/обновляет flake.lock от root — иначе следующий
# запуск установщика или `git pull` упрётся в Permission denied.
sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

# Noctalia хранит настройки из GUI в ~/.local/state/noctalia/settings.toml,
# и этот файл перекрывает наш ~/.config/noctalia/config.toml. Один раз
# убираем старые настройки (с бэкапом), иначе новая панель снизу и тема
# не применятся. Маркер не даёт стирать настройки при каждом обновлении.
NOCTALIA_STATE="$HOME/.local/state/noctalia/settings.toml"
NOCTALIA_MARK="$HOME/.local/state/nixos-config/noctalia-reset-v7"
if [ -f "$NOCTALIA_STATE" ] && [ ! -f "$NOCTALIA_MARK" ]; then
  log "Сбрасываю старые настройки Noctalia (бэкап: $NOCTALIA_STATE.bak)"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

log "Готово. Конфиг лежит в $DEST"
log "Перезагрузись, залогинься под eblan — и должен подняться Niri + Noctalia."
