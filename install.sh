
set -euo pipefail

REPO="${REPO:-ArkadiPorovozov/nix-conf}"
BRANCH="${BRANCH:-main}"

# Версия — дата и номер сборки за этот день (YYYY-MM-DD.N).
INSTALLER_BUILD="2027-01-02.2"

DEST="${DEST:-$HOME/nixos-config}"
SRC="${FLAKE_SRC:-}"
SRC_TEMP=0

cleanup_src() {
  if [ "$SRC_TEMP" -eq 1 ] && [ -n "${SRC:-}" ]; then
    rm -rf "$SRC"
  fi
}
trap cleanup_src EXIT

MEM_MB="$(awk '/^MemTotal:/ { printf "%.0f", $2 / 1024 }' /proc/meminfo 2>/dev/null || printf '0')"
MEM_MB="${MEM_MB:-0}"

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
    # Полная версия (extras с PhotoCraft, Steam, Discord и т.д.) ставится всегда.
    # Отключить можно только явно: EXTRAS=0.
    EXTRAS=1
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
    printf "${color}[%-5s]\033[0m %s \033[2m:: %s\033[0m\n" "$type" "$msg" "$res"
  else
    printf "${color}[%-5s]\033[0m %s\n" "$type" "$msg"
  fi
}

# Все строки печатаются целиком с переводом строки, без \r. Строка прогресса
# текущего шага может обновляться на месте через ANSI (курсор вверх +
# очистка строки), но только если она последняя на экране, относится к тому же
# шагу/типу сообщения и ширина терминала не изменилась; иначе печатается новая строка.
say() {
  LAST_PROGRESS_ERASABLE=0
  fmt_line "$@"
}

status() {
  fmt_line "$@"
}

die() { printf '\033[1;31m[%-5s]\033[0m %s \033[2m:: %s\033[0m\n' ERROR "$*" ABORTED >&2; exit 1; }

# --- интерактивное меню / TTY ----------------------------------------------
# get.sh запускает install.sh через pipe (stdin — не терминал), поэтому
# вопросы читаем с /dev/tty. Без терминала (CI, перенаправленный ввод) меню
# пропускается и выполняется обычная установка/обновление.
TTY_FD=""
open_tty() {
  if [ -n "${TTY_FD:-}" ]; then
    return 0
  fi
  if ( : </dev/tty >/dev/null 2>&1 ) 2>/dev/null; then
    TTY_FD=1
    return 0
  fi
  TTY_FD=""
  return 1
}
tty_read() {
  local __var="$1" __prompt="${2:-}" __line=""
  [ -n "${TTY_FD:-}" ] || return 1
  if [ -n "$__prompt" ]; then
    printf '%s' "$__prompt"
  fi
  IFS= read -r __line </dev/tty || return 1
  printf -v "$__var" '%s' "$__line"
}
d_mount_ready() {
  [ -d /mnt/d ] || return 1
  local fstype opts probe
  fstype="$(findmnt -n -o FSTYPE --mountpoint /mnt/d 2>/dev/null || true)"
  [ -n "$fstype" ] && [ "$fstype" != "autofs" ] || return 1
  opts="$(findmnt -n -o OPTIONS --mountpoint /mnt/d 2>/dev/null || true)"
  case ",$opts," in
    *,rw,*) ;;
    *) return 1 ;;
  esac
  probe="$(mktemp /mnt/d/.win98-menu-write.XXXXXX 2>/dev/null)" || return 1
  rm -f "$probe" 2>/dev/null || true
  return 0
}
opencode_running() {
  pgrep -u "$(id -un)" -f 'libexec/opencode' >/dev/null 2>&1
}
run_repo_script() {
  local name="$1"
  shift
  local stamp url tmp rc=0 ok=0
  if [ -n "${FLAKE_SRC:-}" ] && [ -f "$FLAKE_SRC/$name" ]; then
    bash "$FLAKE_SRC/$name" "$@" || rc=$?
    return "$rc"
  fi
  if [ -f "$DEST/$name" ] \
     && grep -q "^INSTALLER_BUILD=\"$INSTALLER_BUILD\"" "$DEST/install.sh" 2>/dev/null; then
    bash "$DEST/$name" "$@" || rc=$?
    return "$rc"
  fi
  command -v curl >/dev/null 2>&1 || { say ALERT "curl не найден" "ERROR"; return 1; }
  tmp="$(mktemp)"
  stamp="$(date +%s 2>/dev/null || printf '0')"
  for url in \
    "https://raw.githubusercontent.com/$REPO/$BRANCH/$name?cb=$stamp" \
    "https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/$BRANCH/$name?cb=$stamp" \
    "https://gh-proxy.org/https://raw.githubusercontent.com/$REPO/$BRANCH/$name?cb=$stamp" \
    "https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH/$name?cb=$stamp" \
    "https://github.com/$REPO/raw/$BRANCH/$name?cb=$stamp" \
    "https://raw.githack.com/$REPO/$BRANCH/$name?cb=$stamp" \
    "https://cdn.jsdelivr.net/gh/$REPO@$BRANCH/$name?cb=$stamp"
  do
    if curl -fsSL --connect-timeout 4 --max-time 90 \
         --speed-time 8 --speed-limit 512 "$url" -o "$tmp" 2>/dev/null \
       && bash -n "$tmp" 2>/dev/null; then
      ok=1
      break
    fi
  done
  if [ "$ok" = 1 ]; then
    bash "$tmp" "$@" || rc=$?
    rm -f "$tmp"
    return "$rc"
  fi
  rm -f "$tmp"
  if [ -f "$DEST/$name" ]; then
    say WARN "Не удалось скачать свежий $name; запускаю локальную копию" "LOCAL"
    bash "$DEST/$name" "$@" || rc=$?
    return "$rc"
  fi
  say ALERT "Не удалось скачать $name (проверь сеть)" "ERROR"
  return 1
}
open_path() {
  local target="$1"
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    say WARN "Не найдено: $target" "SKIP"
    return 0
  fi
  if [ -d "$target" ] && command -v pcmanfm >/dev/null 2>&1; then
    setsid pcmanfm "$target" >/dev/null 2>&1 </dev/null &
    say OK "Открываю: $target" "OPEN"
  elif command -v xdg-open >/dev/null 2>&1; then
    setsid xdg-open "$target" >/dev/null 2>&1 </dev/null &
    say OK "Открываю: $target" "OPEN"
  else
    say WARN "Нет xdg-open/pcmanfm для открытия $target" "SKIP"
  fi
}
launch_opencode_terminal() {
  if ! command -v xfce4-terminal >/dev/null 2>&1; then
    say WARN "Не найден xfce4-terminal" "SKIP"
    return 0
  fi
  if ! command -v opencode >/dev/null 2>&1; then
    say WARN "Не найден opencode (сначала обнови конфиг)" "SKIP"
    return 0
  fi
  setsid xfce4-terminal --title="OpenCode" -x opencode >/dev/null 2>&1 </dev/null &
  say OK "Запускаю OpenCode в новом терминале" "OPEN"
}
launch_terminal() {
  if command -v xfce4-terminal >/dev/null 2>&1; then
    setsid xfce4-terminal >/dev/null 2>&1 </dev/null &
    say OK "Открываю терминал" "OPEN"
  else
    say WARN "Не найден xfce4-terminal" "SKIP"
  fi
}
open_opencode_config() {
  local cfg="" f
  for f in "$HOME/.config/opencode/opencode.jsonc" "$HOME/.config/opencode/opencode.json"; do
    if [ -f "$f" ]; then
      cfg="$f"
      break
    fi
  done
  if [ -n "$cfg" ]; then
    open_path "$cfg"
  else
    say WARN "Конфиг OpenCode не найден" "SKIP"
  fi
}
open_files_menu() {
  if ! open_tty; then
    say WARN "Меню открытия файлов доступно только в терминале" "SKIP"
    return 0
  fi
  while :; do
    printf '\n'
    say INFO "Что открыть/запустить?" "MENU"
    printf '  1 - OpenCode (в новом терминале)\n'
    printf '  2 - Терминал (xfce4-terminal)\n'
    printf '  3 - Папка общего диска D: (/mnt/d)\n'
    printf '  4 - Папка конфига NixOS (%s)\n' "$DEST"
    printf '  5 - README с инструкцией\n'
    printf '  6 - Конфиг OpenCode (opencode.jsonc)\n'
    printf '  7 - Данные OpenCode на D: (/mnt/d/opencode)\n'
    printf '  0 - Назад\n'
    local choice=""
    printf '  Выбор [0-7] (Enter = назад): '
    if ! tty_read choice; then
      printf '\n'
      return 0
    fi
    choice="${choice%$'\r'}"
    case "$choice" in
      1|o|opencode) launch_opencode_terminal ;;
      2|t|terminal|term) launch_terminal ;;
      3|d|d:) open_path "/mnt/d" ;;
      4|c|config) open_path "$DEST" ;;
      5|r|readme) open_path "$DEST/README.md" ;;
      6|cfg|json) open_opencode_config ;;
      7|od|data) open_path "/mnt/d/opencode" ;;
      0|""|q|Q|back) return 0 ;;
      *) say WARN "Неизвестный выбор: $choice" "RETRY" ;;
    esac
  done
}
move_opencode_to_d_action() {
  if ! d_mount_ready; then
    say INFO "D: не смонтирован на запись — сначала чиню монтирование" "D:"
    run_repo_script mount-d.sh || true
  fi
  if ! d_mount_ready; then
    say ALERT "D: всё ещё не готов (/mnt/d не на запись)" "D:"
    return 1
  fi
  run_repo_script move-opencode-to-d.sh
}
fix_opencode_action() {
  if opencode_running; then
    say ALERT "OpenCode запущен — закрой его и повтори" "OPENCODE"
    return 1
  fi
  if ! d_mount_ready \
     && { [ -L "$HOME/.local/share/opencode" ] || [ -L "$HOME/.local/state/opencode" ]; }; then
    say INFO "Данные OpenCode на D:, но /mnt/d не готов — чиню монтирование" "D:"
    run_repo_script mount-d.sh || true
  fi
  local rc=0
  run_repo_script fix-opencode-workspace.sh || rc=$?
  run_repo_script fix-opencode-compaction.sh || rc=$?
  return "$rc"
}
import_opencode_action() {
  local rc=0
  if ! d_mount_ready; then
    say INFO "D: не смонтирован на запись — сначала чиню монтирование" "D:"
    run_repo_script mount-d.sh || true
  fi
  run_repo_script migrate-opencode.sh || rc=$?
  if [ "$rc" = 0 ]; then
    if d_mount_ready; then
      say INFO "Переношу импортированные данные OpenCode на D:..." "OPENCODE"
      run_repo_script move-opencode-to-d.sh \
        || say WARN "Импорт выполнен, но перенос на D: не удался — выбери пункт 3 позже" "OPENCODE"
    else
      say WARN "D: не готов — данные OpenCode остались локально; позже выбери пункт 3" "OPENCODE"
    fi
  fi
  return "$rc"
}
legacy_zapret_stop() {
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl cat zapret.service >/dev/null 2>&1 \
     && systemctl is-active --quiet zapret.service 2>/dev/null; then
    say INFO "Останавливаю старый zapret.service (nfqws)" "ZAPRET"
    sudo systemctl stop zapret.service >/dev/null 2>&1 || true
  fi
  if pgrep -x nfqws >/dev/null 2>&1; then
    say INFO "Останавливаю старый процесс nfqws (освобождаю NFQUEUE 200)" "ZAPRET"
    sudo pkill -TERM -x nfqws 2>/dev/null || true
    sleep 1
    sudo pkill -KILL -x nfqws 2>/dev/null || true
  fi
}
zapret2_restart() {
  if ! command -v systemctl >/dev/null 2>&1; then
    say ALERT "systemctl не найден" "ZAPRET"
    return 1
  fi
  if ! systemctl cat nfqws2@default.service >/dev/null 2>&1; then
    say ALERT "nfqws2@default не установлен — сначала установи/обнови систему (пункт 1)" "ZAPRET"
    return 1
  fi
  legacy_zapret_stop
  sudo systemctl daemon-reload >/dev/null 2>&1 || true
  sudo systemctl reset-failed nfqws2@default.service >/dev/null 2>&1 || true
  say INFO "Перезапускаю zapret2 (nfqws2@default)" "ZAPRET"
  if ! sudo systemctl restart nfqws2@default.service; then
    say ALERT "Не удалось запустить nfqws2@default" "ZAPRET"
    sudo systemctl status nfqws2@default.service --no-pager -l 2>/dev/null \
      | tail -n 15 | sed 's/^/    /' || true
    sudo journalctl -u nfqws2@default.service -n 15 --no-pager 2>/dev/null \
      | sed 's/^/    /' || true
    return 1
  fi
  local i state mainpid
  state=""
  for i in 1 2 3 4 5; do
    state="$(systemctl is-active nfqws2@default.service 2>/dev/null || true)"
    [ "$state" = active ] && break
    sleep 1
  done
  mainpid="$(systemctl show -p MainPID --value nfqws2@default.service 2>/dev/null || true)"
  if [ "$state" = active ] && [ -n "$mainpid" ] && [ "$mainpid" != 0 ]; then
    say OK "zapret2 работает (nfqws2@default, PID $mainpid)" "ZAPRET"
    return 0
  fi
  say ALERT "zapret2 не активен (state: ${state:-unknown})" "ZAPRET"
  sudo journalctl -u nfqws2@default.service -n 15 --no-pager 2>/dev/null \
    | sed 's/^/    /' || true
  return 1
}
zapret_ensure_action() {
  if ! command -v systemctl >/dev/null 2>&1; then
    say WARN "systemctl не найден — zapret2 не проверить" "ZAPRET"
    return 0
  fi
  if systemctl is-active --quiet nfqws2@default.service 2>/dev/null \
     && ! pgrep -x nfqws >/dev/null 2>&1 \
     && ! systemctl is-active --quiet zapret.service 2>/dev/null; then
    say OK "zapret2 работает (nfqws2@default)" "ZAPRET"
    return 0
  fi
  zapret2_restart
}
show_main_menu() {
  local choice
  while :; do
    printf '\n'
    say INFO "Win98Dark installer (build $INSTALLER_BUILD): что делать?" "MENU"
    printf '  1 - Установить/обновить систему (полная сборка)\n'
    printf '  2 - Починить/перемонтировать D: в /mnt/d\n'
    printf '  3 - Перенести сессию OpenCode на D:\n'
    printf '  4 - Починить OpenCode (пути, зависшие сессии, Compaction)\n'
    printf '  5 - Импортировать OpenCode с Windows (D:\\opencode-migration)\n'
    printf '  6 - Открыть файлы / запустить приложения\n'
    printf '  7 - Проверить/перезапустить zapret2 (обход YouTube/Discord)\n'
    printf '  0 - Выход\n'
    printf '  Выбор [0-7] (Enter = 1 — установить/обновить): '
    choice=""
    if ! tty_read choice; then
      printf '\n'
      return 1
    fi
    choice="${choice%$'\r'}"
    case "${choice:-1}" in
      1|i|install|update|rebuild)
        return 0
        ;;
      2|d|mount-d|d:)
        run_repo_script mount-d.sh || say ALERT "Не удалось починить D:" "D:"
        ;;
      3|o|opencode-to-d|move-opencode)
        move_opencode_to_d_action || say ALERT "Не удалось перенести OpenCode на D:" "OPENCODE"
        ;;
      4|f|fix-opencode|opencode-fix)
        fix_opencode_action || say ALERT "Не удалось починить OpenCode" "OPENCODE"
        ;;
      5|m|migrate-opencode|import)
        import_opencode_action || say ALERT "Импорт OpenCode не удался" "OPENCODE"
        ;;
      6|l|open|launch)
        open_files_menu
        ;;
      7|z|zapret|zapret-restart|fix-zapret)
        zapret2_restart || true
        ;;
      0|q|Q|exit|quit)
        return 1
        ;;
      *)
        say WARN "Неизвестный выбор: $choice" "RETRY"
        ;;
    esac
  done
}

NIX_CONF="experimental-features = nix-command flakes
connect-timeout = 8
stalled-download-timeout = 30
download-attempts = 5
http-connections = 50"
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-180}"

# Официальный кэш и зеркала того же cache.nixos.org (все подписаны
# cache.nixos.org-1). Установщик замеряет скорость зеркал параллельно и
# ставит самое быстрое первым: в РФ cache.nixos.org/GitHub бывают
# задушены, а китайские зеркала могут быть быстрее или наоборот.
NIX_CACHE_CANDIDATES=(
  "https://cache.nixos.org"
  "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store"
  "https://mirrors.bfsu.edu.cn/nix-channels/store"
  "https://mirror.sjtu.edu.cn/nix-channels/store"
  "https://mirrors.zju.edu.cn/nix-channels/store"
  "https://mirror.nju.edu.cn/nix-channels/store"
  "https://mirrors.cernet.edu.cn/nix-channels/store"
)
# Стабильный небольшой NAR (ripgrep 15.1.0, ~1.6 МиБ) из cache.nixos.org:
# читаем первые 192 КиБ range-запросом и меряем реальную скорость.
NIX_PROBE_NAR="nar/0bwyyrhihkhf56mavh4n8gv47l310kv11ppzh9l34c14r2g76bsj.nar.xz"
NIX_PROBE_RANGE="0-196607"
NIX_CACHE_ORDERED=()
NIX_CACHE_SUBSTITUTERS=""
NIX_CACHE_PROBE_OK=0

cache_priority_url() {
  case "$1" in
    *\?*) printf '%s&priority=%s' "$1" "$2" ;;
    *) printf '%s?priority=%s' "$1" "$2" ;;
  esac
}

build_nix_cache_list() {
  local base url rank=1
  NIX_CACHE_SUBSTITUTERS=""
  for base in "${NIX_CACHE_ORDERED[@]}"; do
    url="$(cache_priority_url "$base" "$rank")"
    if [ -n "$NIX_CACHE_SUBSTITUTERS" ]; then
      NIX_CACHE_SUBSTITUTERS="$NIX_CACHE_SUBSTITUTERS $url"
    else
      NIX_CACHE_SUBSTITUTERS="$url"
    fi
    rank=$((rank + 1))
  done
}

fallback_nix_caches() {
  NIX_CACHE_ORDERED=("${NIX_CACHE_CANDIDATES[@]}")
  build_nix_cache_list
}

probe_nix_caches() {
  local tmpdir i base stats code size tm speed score seen f
  local -a ordered=()
  tmpdir="$(mktemp -d)"
  i=0
  for base in "${NIX_CACHE_CANDIDATES[@]}"; do
    i=$((i + 1))
    (
      stats="$(curl -sS -L --connect-timeout 5 --max-time 8 \
        --range "$NIX_PROBE_RANGE" -o /dev/null \
        -w '%{http_code} %{size_download} %{time_total} %{speed_download}' \
        "$base/$NIX_PROBE_NAR" 2>/dev/null || true)"
      printf '%s\n' "$stats" >"$tmpdir/$i.stats"
    ) &
  done
  wait
  i=0
  for base in "${NIX_CACHE_CANDIDATES[@]}"; do
    i=$((i + 1))
    stats="$(cat "$tmpdir/$i.stats" 2>/dev/null || true)"
    code="" size="" tm="" speed=""
    read -r code size tm speed <<<"$stats" || true
    score="$(awk -v code="$code" -v sz="${size:-0}" -v tm="${tm:-0}" -v sp="${speed:-0}" '
      BEGIN {
        if ((code == 200 || code == 206) && sz + 0 > 0) {
          if (sp + 0 <= 0 && tm + 0 > 0) sp = sz / tm;
          if (sp + 0 > 0) printf "%.0f", sp;
        }
      }')"
    if [ -n "$score" ] && [ "$score" -gt 0 ] 2>/dev/null; then
      printf '%s\t%s\t%s\n' "$score" "$base" "$i" >"$tmpdir/$i.score"
    fi
  done
  for f in "$tmpdir"/*.score; do
    if [ -e "$f" ]; then cat "$f"; fi
  done >"$tmpdir/ranked"
  seen="|"
  if [ -s "$tmpdir/ranked" ]; then
    NIX_CACHE_PROBE_OK=1
    while IFS=$'\t' read -r score base i; do
      [ -n "$base" ] || continue
      case "$seen" in *"|$base|"*) continue ;; esac
      seen="$seen$base|"
      ordered+=("$base")
    done < <(sort -rn -k1,1 "$tmpdir/ranked")
  fi
  # Недоступные/не ответившие на пробу зеркала оставляем в конце как fallback.
  for base in "${NIX_CACHE_CANDIDATES[@]}"; do
    case "$seen" in *"|$base|"*) continue ;; esac
    seen="$seen$base|"
    ordered+=("$base")
  done
  NIX_CACHE_ORDERED=("${ordered[@]}")
  build_nix_cache_list
  rm -rf "$tmpdir"
}

LOW_MEM=0
BUILD_THROTTLE=""
if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 3072 ]; then
  LOW_MEM=1
  NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 1"
  BUILD_THROTTLE="Low RAM ${MEM_MB} MiB: 1 build thread + zram swap"
elif [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 4096 ]; then
  NIX_CONF="$NIX_CONF
max-jobs = 1
cores = 2"
  BUILD_THROTTLE="RAM ${MEM_MB} MiB: building with 1 job / 2 threads"
fi

net_rx() {
  awk '/:/ && $1 != "lo:" { s += $2 } END { printf "%.0f", s + 0 }' /proc/net/dev 2>/dev/null || printf '0'
}

expected_mb() {
  tr '\r' '\n' <"$1" 2>/dev/null \
    | grep -oE 'will be fetched \([0-9.]+ MiB download' \
    | sort -u \
    | awk -F'[() ]+' '{ s += $4 } END { printf "%.0f", s + 0 }' 2>/dev/null || printf '0'
}

BUILD_DONE_COUNT=0
BUILD_TOTAL_COUNT=0

# Производная готова, когда все её выходные пути уже появились в /nix/store:
# Nix регистрирует их только после успешной сборки. Пути outputs лежат в
# начале .drv (первый ATerm-список до ']'), файл целиком читать не нужно.
drv_is_built() {
  local drv="$1" headpart="" rest path n=0 ok=1
  [ -r "$drv" ] || return 1
  IFS= read -r -d ']' headpart <"$drv" 2>/dev/null || true
  rest="$headpart"
  while [[ "$rest" =~ \"(/nix/store/[a-z0-9]{32}-[^\"]+)\" ]]; do
    path="${BASH_REMATCH[1]}"
    n=$((n + 1))
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
      ok=0
    fi
    rest="${rest/"${BASH_REMATCH[0]}"/}"
  done
  [ "$n" -gt 0 ] && [ "$ok" -eq 1 ]
}

# Считает уникальные .drv из блоков Nix "these N derivations will be built:"
# (и "this derivation will be built:") в логе сборки и сколько из них уже
# собрано. Списки "will be fetched" не учитываются.
count_build_derivations() {
  local log="$1" drv done=0
  local -a drvs=()
  mapfile -t drvs < <(
    tr '\r' '\n' <"$log" 2>/dev/null | awk '
      /^(this derivation|these [0-9]+ derivations) will be built:$/ {
        left = ($0 ~ /^this /) ? 1 : $2
        next
      }
      left > 0 && /^[[:space:]]+\/nix\/store\/[a-z0-9]+-[^[:space:]]+\.drv[[:space:]]*$/ {
        p = $0
        sub(/^[[:space:]]+/, "", p)
        sub(/[[:space:]]+$/, "", p)
        if (!(p in seen)) { seen[p] = 1; print p }
        left--
        next
      }
      { left = 0 }
    '
  )
  BUILD_TOTAL_COUNT="${#drvs[@]}"
  BUILD_DONE_COUNT=0
  for drv in "${drvs[@]}"; do
    if drv_is_built "$drv"; then
      done=$((done + 1))
    fi
  done
  BUILD_DONE_COUNT="$done"
}

LAST_PROGRESS_KEY=""
LAST_PROGRESS_LINE_KEY=""
LAST_PROGRESS_WIDTH=""
LAST_PROGRESS_ERASABLE=0

term_cols() {
  local cols=""
  cols="$(stty size < /dev/tty 2>/dev/null | awk '{ print $2 }' || true)"
  if [ -z "$cols" ] || ! [ "$cols" -gt 0 ] 2>/dev/null; then
    cols="$(tput cols 2>/dev/null || true)"
  fi
  if [ -z "$cols" ] || ! [ "$cols" -gt 0 ] 2>/dev/null; then
    cols="${COLUMNS:-}"
  fi
  if [ -n "$cols" ] && [ "$cols" -gt 0 ] 2>/dev/null; then
    printf '%s' "$cols"
  fi
}

print_progress() {
  local label="$1" log="$2" rx0="$3" start="$4"
  local el last rx_now done_mb total_mb progress key left
  local line_key msg cols overhead max_res
  el=$((SECONDS - start))
  last="$(tr '\r' '\n' <"$log" 2>/dev/null \
    | grep -E '(downloading|copying path|building |unpacking|evaluating|fetching)' \
    | tail -n 1 | cut -c1-160 || true)"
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
  count_build_derivations "$log"
  if [ "$BUILD_TOTAL_COUNT" -gt 0 ]; then
    left=$((BUILD_TOTAL_COUNT - BUILD_DONE_COUNT))
    [ "$left" -ge 0 ] || left=0
    if [ "$left" -gt 0 ]; then
      progress="$progress · built $BUILD_DONE_COUNT/$BUILD_TOTAL_COUNT, $left left"
    else
      progress="$progress · built $BUILD_DONE_COUNT/$BUILD_TOTAL_COUNT"
    fi
  fi
  # Не спамим одинаковым прогрессом каждые 5 секунд: печатаем при
  # изменении состояния или раз в 30 секунд.
  key="$label|$last|$done_mb|$total_mb|$BUILD_DONE_COUNT|$BUILD_TOTAL_COUNT|$((el / 30))"
  if [ "$key" = "$LAST_PROGRESS_KEY" ]; then
    return 0
  fi
  LAST_PROGRESS_KEY="$key"
  # Однотипные строки прогресса (один и тот же шаг, например prefetching)
  # заменяют друг друга на месте, даже если Nix перебирает разные пакеты;
  # иначе копирование путей плодит десятки одинаковых строк подряд.
  line_key="$label"
  msg="$label ($((el / 60))m $((el % 60))s$progress)"
  if [ -z "$last" ]; then last="WORKING"; fi
  cols="$(term_cols)"
  # Обрезаем строку под ширину терминала (оставляя колонку до автопереноса),
  # чтобы курсор вверх никогда не попадал на перенесённую часть строки.
  if [ -n "$cols" ]; then
    overhead=$((12 + ${#msg}))
    max_res=$((cols - 1 - overhead))
    if [ "$max_res" -lt 8 ]; then max_res=8; fi
    if [ "${#last}" -gt "$max_res" ]; then
      last="${last:0:max_res}"
    fi
  fi
  # Переписываем прошлую строку только если она последняя на экране,
  # относится к тому же шагу/типу и ширина терминала не поменялась.
  if [ "$line_key" = "$LAST_PROGRESS_LINE_KEY" ] \
     && [ "$LAST_PROGRESS_ERASABLE" -eq 1 ] \
     && [ -n "$cols" ] && [ "$cols" = "$LAST_PROGRESS_WIDTH" ]; then
    printf '\033[1A\033[2K\033[G'
  fi
  fmt_line INFO "$msg" "$last"
  LAST_PROGRESS_LINE_KEY="$line_key"
  LAST_PROGRESS_WIDTH="$cols"
  LAST_PROGRESS_ERASABLE=1
}

run_step() {
  local quiet=0
  if [ "${1:-}" = "--quiet" ]; then quiet=1; shift; fi
  local label="$1"
  shift
  local log donef pid start rc tick rx0
  log="$(mktemp)"
  LAST_STEP_LOG="$log"
  donef="$log.done"
  LAST_PROGRESS_KEY=""
  LAST_PROGRESS_LINE_KEY=""
  LAST_PROGRESS_WIDTH=""
  LAST_PROGRESS_ERASABLE=0
  ( code=0; "$@" >"$log" 2>&1 || code=$?; printf '%s\n' "$code" >"$donef" ) &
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

# На машинах с 2-3 ГБ RAM сборка локальных пакетов (Noctalia, dicons) легко
# уходит в OOM. В live-окружении установщика обычно нет swap, поэтому создаём
# сжатый zram-swap на время сборки (после установки его заменит zramSwap из NixOS).
ensure_live_swap() {
  [ "$LOW_MEM" -eq 1 ] || return 0
  local swap_mb zsize zdev
  swap_mb="$(awk '/^SwapTotal:/ { printf "%.0f", $2 / 1024 }' /proc/meminfo 2>/dev/null || printf '0')"
  swap_mb="${swap_mb:-0}"
  [ "$swap_mb" -lt 512 ] || return 0
  if ! command -v zramctl >/dev/null 2>&1 \
     || ! command -v mkswap >/dev/null 2>&1 \
     || ! command -v swapon >/dev/null 2>&1; then
    say WARN "zramctl/mkswap/swapon not found; building without live swap" "SKIP"
    return 0
  fi
  zsize=$((MEM_MB * 2))
  [ "$zsize" -ge 1024 ] || zsize=1024
  [ "$zsize" -le 6144 ] || zsize=6144
  sudo modprobe zram 2>/dev/null || true
  zdev="$(sudo zramctl --find --size "${zsize}M" --algorithm zstd 2>/dev/null | head -n1 || true)"
  if [ -z "$zdev" ]; then
    say WARN "Live zram swap unavailable; build may be slow" "SKIP"
    return 0
  fi
  if sudo mkswap "$zdev" >/dev/null 2>&1 \
     && sudo swapon -p 100 "$zdev" >/dev/null 2>&1; then
    say OK "Enabled ${zsize} MiB zram swap for low-RAM build" "SWAP"
  else
    say WARN "Could not enable live zram swap" "SKIP"
  fi
}

[ "$(id -u)" -ne 0 ] || die "Run as a regular user, not via sudo."

NO_UPDATE="${NO_UPDATE:-0}"
INTERACTIVE="${INTERACTIVE:-}"
ACTION="${WIN98_ACTION:-${WIN98_MODE:-}}"
for arg in "$@"; do
  case "$arg" in
    --no-update|--no-check|--current) NO_UPDATE=1 ;;
    --yes|-y|--non-interactive|--auto) INTERACTIVE=0 ;;
    --menu|--interactive) INTERACTIVE=1 ;;
    --install|--update|--rebuild) ACTION="${ACTION:-install}" ;;
    --mount-d|--fix-d|--d) ACTION="${ACTION:-mount-d}" ;;
    --opencode-to-d|--move-opencode-to-d) ACTION="${ACTION:-opencode-to-d}" ;;
    --fix-opencode|--opencode-fix) ACTION="${ACTION:-fix-opencode}" ;;
    --migrate-opencode) ACTION="${ACTION:-migrate-opencode}" ;;
    --zapret|--restart-zapret|--fix-zapret) ACTION="${ACTION:-zapret}" ;;
    --open|--launch|--files) ACTION="${ACTION:-open}" ;;
    --help|-h)
      cat <<'USAGE'
Win98Dark installer:
  curl .../get.sh | bash                 интерактивное меню в терминале
  curl .../get.sh | bash -s -- --yes     сразу установка/обновление без меню
Флаги:
  --install / --yes      установить/обновить систему
  --mount-d              починить монтирование D: (/mnt/d)
  --opencode-to-d        перенести базу/сессию OpenCode на D:
  --fix-opencode         починить пути/зависшие сессии/Compaction OpenCode
  --migrate-opencode     импортировать OpenCode с Windows (D:\opencode-migration)
  --zapret               проверить/перезапустить zapret2 (nfqws2@default)
  --open                 меню открытия файлов/запуска приложений
  --no-update            не проверять свежий коммит (для локальной сборки)
  --menu                 принудительно показать меню
USAGE
      exit 0
      ;;
  esac
done

USE_MENU=0
if [ -z "$ACTION" ]; then
  if [ "$INTERACTIVE" = 0 ] \
     || [ "${WIN98_NONINTERACTIVE:-0}" = 1 ] \
     || [ "${NO_MENU:-0}" = 1 ]; then
    ACTION=install
  elif [ "$INTERACTIVE" = 1 ]; then
    open_tty || die "Для меню нужен терминал (запусти команду в интерактивном терминале)."
    USE_MENU=1
  elif open_tty; then
    USE_MENU=1
  else
    ACTION=install
  fi
fi

if [ "$USE_MENU" = 1 ]; then
  if ! show_main_menu; then
    exit 0
  fi
  ACTION=install
fi

case "$ACTION" in
  install) ;;
  mount-d)
    rc=0
    run_repo_script mount-d.sh || rc=$?
    exit "$rc"
    ;;
  opencode-to-d)
    rc=0
    move_opencode_to_d_action || rc=$?
    exit "$rc"
    ;;
  fix-opencode)
    rc=0
    fix_opencode_action || rc=$?
    exit "$rc"
    ;;
  migrate-opencode)
    rc=0
    import_opencode_action || rc=$?
    exit "$rc"
    ;;
  zapret)
    rc=0
    zapret2_restart || rc=$?
    exit "$rc"
    ;;
  open)
    open_tty || die "Для меню открытия файлов нужен терминал."
    open_files_menu
    exit 0
    ;;
  *)
    die "Неизвестное действие: $ACTION"
    ;;
esac

REV_STATE="$HOME/.config/nixos-config/revision"
REMOTE_REV="${REMOTE_REV:-}"
REV_TMP=""
REV_PID=""
if [ "$NO_UPDATE" != 1 ] && [ -z "$REMOTE_REV" ] && command -v git >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  REV_TMP="$(mktemp)"
  ( timeout 8 git ls-remote "https://github.com/$REPO.git" "refs/heads/$BRANCH" 2>/dev/null \
      | awk 'NR==1 { print $1 }' >"$REV_TMP" ) &
  REV_PID=$!
fi

# Фиксируем исходники на конкретном SHA из ls-remote ещё до скачивания:
# codeload/GitHub-архив ветки может отдавать закэшированную старую версию,
# и тогда установщик новой сборки молча собирал бы вчерашний конфиг.
if [ -z "${REMOTE_REV:-}" ] && [ -n "${REV_TMP:-}" ]; then
  if [ -n "${REV_PID:-}" ]; then wait "$REV_PID" 2>/dev/null || true; fi
  REMOTE_REV="$(head -n1 "$REV_TMP" 2>/dev/null | tr -d '[:space:]' || true)"
  rm -f "$REV_TMP"
  case "$REMOTE_REV" in
    *[!0-9a-f]*) REMOTE_REV="" ;;
  esac
  if [ -n "$REMOTE_REV" ]; then
    say INFO "Source revision pinned to ${REMOTE_REV:0:12}" "REVISION"
  fi
fi
# Запасной способ получить SHA, если git ls-remote недоступен (порт/прокси
# режет git-протокол): GitHub API. Без этого установщик качал архив ветки и
# оставлял в revision старый SHA, хотя пакет уже собирался из свежих исходников.
if [ -z "${REMOTE_REV:-}" ] && command -v curl >/dev/null 2>&1; then
  REMOTE_REV="$(curl -fsSL --connect-timeout 4 --max-time 8 \
      "https://api.github.com/repos/$REPO/commits/$BRANCH" 2>/dev/null \
      | sed -n 's/^[[:space:]]*"sha":[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' \
      | head -n1 || true)"
  case "$REMOTE_REV" in
    *[!0-9a-f]*|"") REMOTE_REV="" ;;
  esac
  if [ -n "$REMOTE_REV" ]; then
    say INFO "Source revision pinned to ${REMOTE_REV:0:12} (API)" "REVISION"
  fi
fi

say INFO "Installing configuration (build $INSTALLER_BUILD)" "STARTED"

if [ -z "$SRC" ]; then
  command -v curl >/dev/null || die "curl not found"
  command -v tar >/dev/null || die "tar not found"
  SRC="$(mktemp -d)"
  SRC_TEMP=1
  if [ -n "${REMOTE_REV:-}" ]; then
    SRC_REF="$REMOTE_REV"
    SRC_LABEL="$REPO@${REMOTE_REV:0:7}"
  else
    SRC_REF="refs/heads/$BRANCH"
    SRC_LABEL="$REPO@$BRANCH"
  fi
  say INFO "Source: $SRC_LABEL" "REMOTE"
  fetched=0
  archive="$(mktemp)"
  for url in \
    "https://codeload.github.com/$REPO/tar.gz/$SRC_REF" \
    "https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://gh-proxy.com/https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://gh-proxy.org/https://github.com/$REPO/archive/$SRC_REF.tar.gz" \
    "https://ghproxy.net/https://github.com/$REPO/archive/$SRC_REF.tar.gz"
  do
    say INFO "Downloading $SRC_LABEL: $url"
    rm -rf "$SRC"
    mkdir -p "$SRC"
    if curl -fsSL --connect-timeout 6 --max-time 600 \
         --speed-time 12 --speed-limit 1024 "$url" -o "$archive" \
       && tar -xz -f "$archive" -C "$SRC" --strip-components=1 2>/dev/null; then
      fetched=1
      break
    fi
    say WARN "Mirror failed/slow, trying next" "FALLBACK"
  done
  rm -f "$archive"
  [ "$fetched" -eq 1 ] || die "Archive unavailable. Check network or run: git clone https://github.com/$REPO \"\$DEST\""
fi

[ -f "$SRC/flake.nix" ] || die "flake.nix not found in $SRC"
if [ "$SRC_TEMP" -eq 1 ] && ! grep -q "^INSTALLER_BUILD=\"$INSTALLER_BUILD\"" "$SRC/install.sh" 2>/dev/null; then
  say ALERT "Downloaded source is older than installer build $INSTALLER_BUILD" "STALE SOURCE"
  die "Source archive did not match installer build; retry the update"
fi

# Save the D: UUID/PARTUUID from the previous install (new fileSystems or
# old service format) and from the legacy runtime cache before copying a
# fresh tree over $DEST. Even if the Windows label was changed, the
# regenerated disk-d.nix keeps the exact partition identity.
OLD_D_UUID=""
OLD_D_PARTUUID=""
if [ -f "$DEST/hosts/nixos/disk-d.nix" ]; then
  OLD_D_UUID="$(sed -n 's/^[[:space:]]*MOUNT_D_UUID = "\([A-Za-z0-9-]*\)".*/\1/p; s/^[[:space:]]*device = "\/dev\/disk\/by-uuid\/\([A-Za-z0-9-]*\)".*/\1/p' "$DEST/hosts/nixos/disk-d.nix" 2>/dev/null | sed -n '1p' || true)"
  OLD_D_PARTUUID="$(sed -n 's/^[[:space:]]*MOUNT_D_PARTUUID = "\([A-Za-z0-9-]*\)".*/\1/p; s/^[[:space:]]*device = "\/dev\/disk\/by-partuuid\/\([A-Za-z0-9-]*\)".*/\1/p' "$DEST/hosts/nixos/disk-d.nix" 2>/dev/null | sed -n '1p' || true)"
fi
if [ -z "$OLD_D_UUID$OLD_D_PARTUUID" ] && [ -r /var/lib/mount-d-nixos/d-identity ]; then
  OLD_D_UUID="$(sed -n 's/^MOUNT_D_UUID=//p' /var/lib/mount-d-nixos/d-identity 2>/dev/null | sed -n '1p' || true)"
  OLD_D_PARTUUID="$(sed -n 's/^MOUNT_D_PARTUUID=//p' /var/lib/mount-d-nixos/d-identity 2>/dev/null | sed -n '1p' || true)"
fi

if [ "$SRC" != "$DEST" ]; then
  say INFO "Copying configuration to $DEST" "CONFIRMED"
  LOCK_BAK=""
  if [ -f "$DEST/flake.lock" ]; then
    LOCK_BAK="$(mktemp)"
    cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || sudo cat "$DEST/flake.lock" > "$LOCK_BAK" 2>/dev/null \
      || LOCK_BAK=""
  fi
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
  rm -rf "$DEST/.git"
fi

# --- D: identity -----------------------------------------------------------
# Сохраняем UUID/PARTUUID общего NTFS-раздела D: в hosts/nixos/disk-d.nix
# как штатную NixOS-запись fileSystems."/mnt/d" (systemd сам монтирует её
# при загрузке, без отдельных сервисов и watchdog).
DISK_D_NIX="$DEST/hosts/nixos/disk-d.nix"
detect_d_identity() {
  local line dev label fstype uuid partuuid
  while IFS= read -r line; do
    dev="$(printf '%s\n' "$line" | sed -n 's/.*NAME="\([^"]*\)".*/\1/p')"
    label="$(printf '%s\n' "$line" | sed -n 's/.*LABEL="\([^"]*\)".*/\1/p')"
    fstype="$(printf '%s\n' "$line" | sed -n 's/.*FSTYPE="\([^"]*\)".*/\1/p')"
    [ -n "$dev" ] || continue
    case "$fstype" in
      ntfs|ntfs3|"") ;;
      *) continue ;;
    esac
    case "$label" in
      *\\x*) label="$(printf '%b' "$label")" ;;
    esac
    case "$label" in
      *"Новый том"*|*"Новый Том"*|*"новый том"*|*"New Volume"*|*"New volume"*|*"new volume"*) ;;
      *) continue ;;
    esac
    uuid="$(lsblk -nro UUID "$dev" 2>/dev/null | sed -n '1p' || true)"
    partuuid="$(lsblk -nro PARTUUID "$dev" 2>/dev/null | sed -n '1p' || true)"
    [ -n "$uuid$partuuid" ] || continue
    printf '%s\n%s\n' "$uuid" "$partuuid"
    return 0
  done < <(lsblk -P -p -n -o NAME,LABEL,FSTYPE 2>/dev/null || true)
  return 1
}
write_d_identity() {
  local ids uuid partuuid device
  [ -d "$DEST/hosts/nixos" ] && [ -w "$DEST/hosts/nixos" ] || return 0
  ids="$(detect_d_identity || true)"
  if [ -z "$ids" ]; then
    if [ -n "${OLD_D_UUID:-}${OLD_D_PARTUUID:-}" ]; then
      ids="$(printf '%s\n%s\n' "${OLD_D_UUID:-}" "${OLD_D_PARTUUID:-}")"
      say WARN "D: not detected by label; reusing saved UUID/PARTUUID" "D:"
    else
      say WARN "Shared disk D: not detected by label; /mnt/d is not configured (rerun install or edit hosts/nixos/disk-d.nix)" "D:"
      return 0
    fi
  fi
  uuid="$(printf '%s\n' "$ids" | sed -n '1p')"
  partuuid="$(printf '%s\n' "$ids" | sed -n '2p')"
  case "$uuid$partuuid" in
    *[!A-Za-z0-9-]*)
      say WARN "Unexpected D: UUID/PARTUUID; /mnt/d is not configured" "D:"
      return 0
      ;;
  esac
  if [ -n "$uuid" ]; then
    device="/dev/disk/by-uuid/$uuid"
  else
    device="/dev/disk/by-partuuid/$partuuid"
  fi
  {
    printf '# Generated by install.sh: standard NixOS mount of shared Windows D:.\n'
    printf '{ ... }:\n{\n'
    printf '  fileSystems."/mnt/d" = {\n'
    printf '    device = "%s";\n' "$device"
    printf '    fsType = "ntfs3";\n'
    printf '    options = [\n'
    printf '      "rw"\n'
    printf '      "force"\n'
    printf '      "uid=1000"\n'
    printf '      "gid=100"\n'
    printf '      "umask=022"\n'
    printf '      "nofail"\n'
    printf '      "x-systemd.device-timeout=30s"\n'
    printf '    ];\n'
    printf '  };\n}\n'
  } >"$DISK_D_NIX"
  say OK "Shared disk D: mount configured (UUID ${uuid:-$partuuid})" "D:"
}
write_d_identity

# Входы флейка теперь закреплены на commit SHA (без refs/heads/). Старый
# flake.lock от веток один раз сбрасываем: Nix пересоздаст его из
# закреплённых URL, и обновление конфига на VM больше не двигает nixpkgs.
if [ -f "$DEST/flake.lock" ] \
   && ! grep -q 'refs/heads/' "$DEST/flake.nix" 2>/dev/null \
   && grep -q 'refs/heads/' "$DEST/flake.lock" 2>/dev/null; then
  say INFO "Resetting branch flake.lock; flake inputs are pinned to commits" "LOCK"
  rm -f "$DEST/flake.lock"
fi

# Замер скорости бинарных кэшей: в РФ официальный cache.nixos.org и
# GitHub могут быть задушены/заблокированы, поэтому выбираем самое быстрое
# доступное зеркало из списка (остальные остаются fallback с низким
# приоритетом). Выбор сохраняется в local.nix и попадает в /etc/nix/nix.conf
# после switch — обычный rebuild тоже будет качать с быстрого зеркала.
say INFO "Selecting fastest Nix binary cache mirror" "PROBE"
if command -v curl >/dev/null 2>&1; then
  probe_nix_caches
else
  fallback_nix_caches
fi
if [ "$NIX_CACHE_PROBE_OK" -eq 1 ]; then
  say OK "Fastest Nix cache: ${NIX_CACHE_ORDERED[0]}" "MIRROR"
else
  say WARN "Nix cache probe failed; using fallback mirror order" "MIRROR"
fi
NIX_CONF="$NIX_CONF
substituters = $NIX_CACHE_SUBSTITUTERS"

HW="$DEST/hosts/nixos/hardware-configuration.nix"

if [ -f /etc/nixos/hardware-configuration.nix ]; then
  say INFO "Copying /etc/nixos/hardware-configuration.nix" "FOUND"
  install -m 0644 /etc/nixos/hardware-configuration.nix "$HW"
else
  say ALERT "/etc/nixos/hardware-configuration.nix not found" "GENERATED"
  sudo nixos-generate-config --show-hardware-config > "$HW"
fi

# Профиль конкретной машины: объём RAM (low-memory) и наличие NVIDIA.
# Установщик определяет это сам, чтобы на старом ноуте без NVIDIA не тянуть
# проприетарный драйвер, а на 2 ГБ RAM включить zram/earlyoom/сборку в 1 поток.
LOCAL="$DEST/hosts/nixos/local.nix"
HAS_NVIDIA=0
for dev in /sys/bus/pci/devices/*; do
  [ -r "$dev/vendor" ] || continue
  [ "$(cat "$dev/vendor" 2>/dev/null)" = "0x10de" ] || continue
  case "$(cat "$dev/class" 2>/dev/null || true)" in
    0x03*) HAS_NVIDIA=1; break ;;
  esac
done
if [ "$LOW_MEM" = 1 ]; then LOW_MEM_NIX=true; else LOW_MEM_NIX=false; fi
if [ "$HAS_NVIDIA" = 1 ]; then NVIDIA_NIX=true; else NVIDIA_NIX=false; fi
{
  cat <<EOF
# Generated by install.sh for this machine (RAM/GPU/network auto-detect).
{ lib, ... }:
{
  my.lowMemory.enable = $LOW_MEM_NIX;
  my.nvidia.enable = lib.mkDefault $NVIDIA_NIX;

  # Быстрейшее по замерам установщика зеркало cache.nixos.org — первым.
  # Остальные оставлены fallback'ами; все подписаны cache.nixos.org-1.
  nix.settings.substituters = lib.mkForce [
EOF
  cache_rank=1
  for cache_url in "${NIX_CACHE_ORDERED[@]}"; do
    printf '    "%s"\n' "$(cache_priority_url "$cache_url" "$cache_rank")"
    cache_rank=$((cache_rank + 1))
  done
  cat <<EOF
  ];
}
EOF
} > "$LOCAL"
if [ "$LOW_MEM" = 1 ]; then
  say OK "Machine profile: ${MEM_MB} MiB RAM (low-memory), NVIDIA=${NVIDIA_NIX}" "CONFIGURED"
else
  say INFO "Machine profile: ${MEM_MB:-?} MiB RAM, NVIDIA=${NVIDIA_NIX}" "CONFIGURED"
fi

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
    say WARN "Windows shares ESP at /boot; /boot/efi + GRUB is safer for dual-boot" "RECOMMENDED"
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
  if [ -d /boot/efi/EFI/Microsoft/Boot ]; then
    say INFO "UEFI: ESP at /boot/efi, Windows Boot Manager found, installing GRUB" "CONFIGURED"
  else
    say INFO "UEFI: ESP at /boot/efi, installing GRUB (os-prober enabled)" "CONFIGURED"
  fi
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

if [ -d /boot/EFI/Microsoft/Boot ] || [ -d /boot/efi/EFI/Microsoft/Boot ]; then
  say WARN "Windows dual-boot: disable Fast Startup/hibernation (powercfg /h off) and suspend BitLocker in Windows before reboot" "WINDOWS"
fi

if [ -d "$DEST/.git" ]; then
  say INFO "Indexing changes for flake" "CONFIRMED"
  git -C "$DEST" add -A
fi

say INFO "Requesting privileges" "SUDO"
sudo -v
ensure_live_swap

if command -v home-manager >/dev/null 2>&1; then
  say INFO "Deleting home-manager generations older than 7 days" "GC"
  home-manager expire-generations "-7 days" >/dev/null 2>&1 || true
fi

say INFO "GC deferred until successful build" "SKIP"
AVAIL_KB="$(df -Pk /nix/store 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${AVAIL_KB:-}" ] && [ "$AVAIL_KB" -lt 2097152 ]; then
  say ALERT "Critically low disk space (~$((AVAIL_KB / 1024)) MiB)" "NO GC BEFORE BUILD"
  die "Free up space manually (e.g. sudo nix-collect-garbage --delete-older-than 3d) and rerun; automatic GC before a successful build is disabled."
fi

LAST_STEP_LOG=""

lock_is_stale() {
  [ -n "${LAST_STEP_LOG:-}" ] && [ -f "$LAST_STEP_LOG" ] \
    && grep -qi "mismatch in field 'narhash'" "$LAST_STEP_LOG"
}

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

say INFO "Fetching flake inputs" "STARTED"
if step_with_lock_heal "Fetching flake inputs" \
     env NIX_CONFIG="$NIX_CONF" nix flake archive "$DEST"; then
  say OK "Flake inputs ready" "DONE"
else
  say WARN "Failed to fetch flake inputs" "CONTINUE"
fi

say INFO "Prefetching system dependencies" "STARTED"
# Запускаем от root: демон Nix принимает список substituters от клиента
# только для trusted-users (root), обычный пользователь на live-ISO получил бы
# обратно только cache.nixos.org. root также передаёт в демон NIX_CONFIG из
# установщика, поэтому префетч идёт с выбранного быстрого зеркала.
if step_with_lock_heal --quiet-fail "Prefetching system dependencies" \
     sudo env NIX_CONFIG="$NIX_CONF" \
     nix build --no-link --keep-going --option max-jobs 0 \
     "$DEST#nixosConfigurations.$HOST.config.system.build.toplevel"; then
  say OK "System dependencies fetched from cache" "DONE"
else
  say INFO "Only local components left to build" "EXPECTED"
fi
sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

rm -f "$HOME/.config/user-dirs.dirs.bak" "$HOME/.config/user-dirs.conf.bak" 2>/dev/null || true

say INFO "Building and switching system (profile: $HOST)" "STARTED"
sudo -v
REBUILD_LOG="$(mktemp)"
BUILD_LOG_OFF=0

# Печатает в терминал новые строки лога сборки. Пока идёт вывод сборки,
# строка прогресса не последняя на экране, поэтому её нельзя стирать.
flush_build_log() {
  local log="$1" final="${2:-0}" chunk complete line
  [ -f "$log" ] || return 0
  chunk="$(tail -c +$((BUILD_LOG_OFF + 1)) "$log" 2>/dev/null; printf x)"
  chunk="${chunk%x}"
  [ -n "$chunk" ] || return 0
  if [[ "$chunk" == *$'\n'* ]]; then
    complete="${chunk%$'\n'*}"$'\n'
  elif [ "$final" -eq 1 ]; then
    complete="$chunk"
  else
    return 0
  fi
  BUILD_LOG_OFF=$((BUILD_LOG_OFF + $(printf '%s' "$complete" | wc -c)))
  while IFS= read -r line || [ -n "$line" ]; do
    # В выводе сборки бывают CR (прогресс-бары): на экран — без них,
    # обычными строками, чтобы resize терминала не ломал вывод.
    printf '%s\n' "${line//$'\r'/}"
    LAST_PROGRESS_ERASABLE=0
  done < <(printf '%s' "$complete")
}

rebuild_system() {
  local rx0 start donef rc pid
  local now size rx last_size last_rx last_chg warned lastline tick
  sudo -v 2>/dev/null || true
  : >"$REBUILD_LOG"
  donef="$REBUILD_LOG.done"
  rm -f "$donef"
  rx0="$(net_rx)"
  start="$SECONDS"
  LAST_PROGRESS_KEY=""
  LAST_PROGRESS_LINE_KEY=""
  LAST_PROGRESS_WIDTH=""
  LAST_PROGRESS_ERASABLE=0
  BUILD_LOG_OFF=0
  last_size=0
  last_rx="$rx0"
  last_chg="$start"
  warned=0
  tick=0
  (
    code=0
    sudo env NIX_CONFIG="$NIX_CONF" \
      nixos-rebuild switch --flake "$DEST#$HOST" >"$REBUILD_LOG" 2>&1 || code=$?
    printf '%s\n' "$code" >"$donef"
  ) &
  pid=$!
  while [ ! -s "$donef" ]; do
    sleep 1
    tick=$((tick + 1))
    flush_build_log "$REBUILD_LOG" 0
    now="$SECONDS"
    size="$(wc -c <"$REBUILD_LOG" 2>/dev/null || printf '0')"
    rx="$(net_rx)"
    if [ "$size" -gt "$last_size" ] || [ "$rx" -gt "$last_rx" ]; then
      last_size="$size"
      last_rx="$rx"
      last_chg="$now"
    fi
    if [ $((tick % 5)) -eq 0 ]; then
      print_progress "Building system" "$REBUILD_LOG" "$rx0" "$start"
    fi
    if [ $((now - last_chg)) -ge "$DOWNLOAD_TIMEOUT" ] && [ "$warned" -eq 0 ]; then
      lastline="$(tr '\r' '\n' <"$REBUILD_LOG" 2>/dev/null \
        | grep -E '(downloading|copying path|fetching|unpacking)' \
        | tail -n 1 | cut -c1-80 || true)"
      if [ -n "$lastline" ]; then
        say ALERT "No download progress for ${DOWNLOAD_TIMEOUT}s: $lastline" "TIMEOUT"
        sudo -n pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
        pkill -TERM -f "nixos-rebuild switch --flake $DEST" 2>/dev/null || true
        warned=1
      fi
    fi
  done
  wait "$pid" 2>/dev/null || true
  rc="$(cat "$donef" 2>/dev/null || echo 1)"
  rm -f "$donef"
  flush_build_log "$REBUILD_LOG" 1
  return "${rc:-1}"
}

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

clean_build_log() {
  tr '\r' '\n' <"$1" 2>/dev/null \
    | sed -E $'s/\x1B\\[[0-9;]*[A-Za-z]//g'
}

failed_all_names() {
  clean_build_log "$1" | awk '
    /\/nix\/store\/[a-z0-9]+-[A-Za-z0-9+._?=-]+\.drv/ {
      line=$0
      if (line ~ /dependencies of derivation/) next
      if (line !~ /(Cannot build|Failed to build|failed to build|builder for|build of|error:)/) next
      while (match(line, /\/nix\/store\/[a-z0-9]+-[A-Za-z0-9+._?=-]+\.drv/)) {
        n=substr(line, RSTART, RLENGTH)
        sub(/^.*\/nix\/store\/[a-z0-9]+-/, "", n)
        sub(/\.drv$/, "", n)
        print n
        line=substr(line, RSTART+RLENGTH)
      }
    }
  ' | sort -u
}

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
      if [ "$cnt" -eq 1 ]; then
        say INFO "Last build log lines:" "LOG"
        clean_build_log "$REBUILD_LOG" \
          | grep -v '^[[:space:]]*$' | tail -n 25 | sed 's/^/    /' || true
      fi
      if clean_build_log "$REBUILD_LOG" \
        | grep -Eq 'error: (syntax error|undefined variable|infinite recursion|attribute .* missing|The option .* does not exist|Failed assertions|path .* does not exist)'; then
        say ALERT "Configuration/evaluation error (not a package build), aborting" "ABORT"
        fatal_reason="configuration/evaluation error"
      fi
      if [ "$cnt" -ge "$MAX_PKG_ATTEMPTS" ]; then
        fatal_reason="build failed $cnt times without a clear package name"
      fi
      continue
    fi

    if is_skipped_pkg "$pkg"; then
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

# Zapret2: останавливаем legacy zapret.service/nfqws (тот же NFQUEUE 200),
# проверяем nfqws2@default и при необходимости перезапускаем. Ошибка обхода
# DPI не должна прерывать установку — показываем статус/журнал и идём дальше.
if command -v systemctl >/dev/null 2>&1; then
  zapret_ensure_action || true
fi

# Общий диск D:: штатная запись fileSystems."/mnt/d" из disk-d.nix.
# После switch systemd обычно уже поднял mnt-d.mount; если нет — стартуем
# штатный mount unit (или обычный mount /mnt/d), ничего не перемонтируя,
# если /mnt/d уже доступен на запись.
if ! d_mount_ready && command -v systemctl >/dev/null 2>&1; then
  sudo systemctl daemon-reload >/dev/null 2>&1 || true
  sudo systemctl start mnt-d.mount >/dev/null 2>&1 || true
fi
if ! d_mount_ready && command -v mount >/dev/null 2>&1; then
  sudo mount /mnt/d >/dev/null 2>&1 || true
fi
if d_mount_ready; then
  say OK "Shared disk D: mounted read-write at /mnt/d" "D:"
else
  say WARN "D: is not mounted read-write at /mnt/d; showing mnt-d.mount status" "D:"
  if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl status mnt-d.mount --no-pager -l 2>/dev/null \
      | sed 's/^/    /' || true
  fi
fi

# OpenCode: база сессий и состояние TUI должны жить на общем D:, а
# ~/.local/share/opencode и ~/.local/state/opencode — быть ссылками на
# /mnt/d/opencode. Переносим локальные каталоги и чиним висячие ссылки,
# если OpenCode закрыт. Если OpenCode запущен, обёртка opencode сделает это
# при следующем запуске (когда процесс libexec/opencode уже не работает).
oc_data="$HOME/.local/share/opencode"
oc_state="$HOME/.local/state/opencode"
oc_on_d=0
oc_present=0
if [ -L "$oc_data" ] && [ -L "$oc_state" ] \
   && [ -d "$oc_data" ] && [ -d "$oc_state" ]; then
  oc_on_d=1
fi
if [ -L "$oc_data" ] || [ -L "$oc_state" ] \
   || [ -d "$oc_data" ] || [ -d "$oc_state" ]; then
  oc_present=1
fi
if [ "$oc_on_d" = 0 ] && [ "$oc_present" = 1 ]; then
  if ! d_mount_ready; then
    say WARN "D: не готов — перенос/починка OpenCode отложены (пункт 2/3 в меню)" "OPENCODE"
  elif opencode_running; then
    say WARN "OpenCode запущен — перенос/починка ссылок выполнится при следующем запуске (или пункт 3 в меню)" "OPENCODE"
  else
    say INFO "Переношу/проверяю данные OpenCode на D: (/mnt/d/opencode)..." "OPENCODE"
    run_repo_script move-opencode-to-d.sh --quiet \
      || say WARN "Не удалось перенести OpenCode на D: — выбери пункт 3 в установщике" "OPENCODE"
  fi
fi

# Spotify: дожимаем переустановку после пересборки. Гасим оставшийся старый
# процесс (из прошлого поколения/ручной установки) и проверяем, что ярлык
# ведёт на свежий spiced-бинарник, а не на старый Spotify.
SPOTIFY_KILL_RE='/(share/spotify|spicetify-Win98|extra/spotify)/|/spotify/spotify|spotify-launcher|com\.spotify\.Client|\.local/share/spotify'
if pgrep -f "$SPOTIFY_KILL_RE" >/dev/null 2>&1; then
  say INFO "Stopping old Spotify process" "REINSTALL"
  pkill -TERM -f "$SPOTIFY_KILL_RE" 2>/dev/null || true
  sleep 1
  pkill -KILL -f "$SPOTIFY_KILL_RE" 2>/dev/null || true
fi
rm -f "$HOME/.config/spotify/SingletonLock" \
      "$HOME/.config/spotify/SingletonSocket" \
      "$HOME/.config/spotify/SingletonCookie" \
      "$HOME/.cache/spotify/SingletonLock" \
      "$HOME/.cache/spotify/SingletonSocket" \
      "$HOME/.cache/spotify/SingletonCookie" 2>/dev/null || true
SPOTIFY_LAUNCHER="$HOME/.local/bin/spotify"
if [ -L "$SPOTIFY_LAUNCHER" ] || [ -x "$SPOTIFY_LAUNCHER" ]; then
  SPOTIFY_TARGET="$(readlink -f "$SPOTIFY_LAUNCHER" 2>/dev/null || printf '%s' "$SPOTIFY_LAUNCHER")"
  case "$SPOTIFY_TARGET" in
    *spicetify-Win98*)
      SPOTIFY_STORE="${SPOTIFY_TARGET%/bin/spotify}"
      if [ -f "$SPOTIFY_STORE/share/spotify/Apps/xpui/index.html" ] \
         && [ -s "$SPOTIFY_STORE/share/spotify/Apps/xpui/extensions/win98-titlebar.js" ] \
         && grep -q 'win98-titlebar.js' "$SPOTIFY_STORE/share/spotify/Apps/xpui/index.html" \
         && grep -q 'user.css' "$SPOTIFY_STORE/share/spotify/Apps/xpui/index.html" \
         && grep -q '#win98-spotify-titlebar' "$SPOTIFY_STORE/share/spotify/Apps/xpui/user.css" \
         && grep -q 'cef_noframe.so' "$SPOTIFY_STORE/bin/spotify"; then
        say OK "Spotify Win98 theme, titlebar and cef_noframe verified" "SPOTIFY"
      else
        say ALERT "Spotify package is missing Win98/cef_noframe patches: $SPOTIFY_TARGET" "SPOTIFY"
      fi
      ;;
    *) say ALERT "Spotify launcher points to unexpected binary: $SPOTIFY_TARGET" "SPOTIFY" ;;
  esac
else
  say ALERT "Spotify Win98 launcher was not created" "SPOTIFY"
fi

mkdir -p "$(dirname "$EXTRAS_STATE")"
if [ "$EXTRAS" = 1 ]; then
  printf 'extras\n' >"$EXTRAS_STATE"
  say OK "Optional apps enabled (Steam, Discord, PineconeMC, LuaTools, VSCord)" "ENABLED"
else
  rm -f "$EXTRAS_STATE"
fi
mkdir -p "$(dirname "$REV_STATE")"
printf '%s\n' "$INSTALLER_BUILD" >"$HOME/.config/nixos-config/build"
if [ -n "${REMOTE_REV:-}" ]; then
  printf '%s\n' "$REMOTE_REV" >"$REV_STATE"
else
  printf 'unpinned\n' >"$REV_STATE"
fi

sudo chown -R "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true

rm -rf "$HOME/.local/share/icons/Pixel" \
       "$HOME/.local/share/icons/Pixel.new" \
       "$HOME/.local/share/icons/Pixel.old"
if command -v gsettings >/dev/null 2>&1; then
  gsettings set org.gnome.desktop.interface icon-theme "Chicago95" >/dev/null 2>&1 || true
fi

# mpvpaper не трогаем: анимированные обои управляются настройками
# рабочего стола (desktop-wallpaper.service) и не должны гаснуть при сборке.
NOCTALIA_STATE="$HOME/.local/state/noctalia/settings.toml"
NOCTALIA_MARK="$HOME/.local/state/nixos-config/noctalia-reset-v9"
if [ -f "$NOCTALIA_STATE" ] && [ ! -f "$NOCTALIA_MARK" ]; then
  say ALERT "Resetting Noctalia settings" "BACKUP: $NOCTALIA_STATE.bak"
  mv "$NOCTALIA_STATE" "$NOCTALIA_STATE.bak"
  mkdir -p "$(dirname "$NOCTALIA_MARK")"
  touch "$NOCTALIA_MARK"
fi

if [ -f "$NOCTALIA_STATE" ]; then
  if grep -Eq '^[[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=[[:space:]]*([1-9]|[0-9]*\.0*[1-9])' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Noctalia corner radii zeroed" "DONE"
    sed -i -E 's/^([[:space:]]*[a-z_]*radius[a-z_]*[[:space:]]*=)[[:space:]]*[0-9.]+/\1 0.0/' "$NOCTALIA_STATE" 2>/dev/null || true
  fi
  sed -i -E '/^[[:space:]]*(control_center_position|control_center_placement|open_near_click_control_center|font_family)[[:space:]]*=/d' "$NOCTALIA_STATE" 2>/dev/null || true

  if grep -Eq '^\[widget\.launcher(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing old Start button from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[widget\.launcher(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  if grep -Eq '^\[dock(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing dock settings from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[dock(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  if grep -Eq '^\[widget\.taskbar\]' "$NOCTALIA_STATE" 2>/dev/null; then
    awk '
      /^\[/ { in_taskbar = ($0 ~ /^\[widget\.taskbar\]/) }
      in_taskbar && /^[[:space:]]*(pinned|pinned_opacity|active_opacity|inactive_opacity|show_active_indicator|capsule(_[a-z_]+)?)[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  # Старый settings.toml перекрывает config.toml: убираем сохранённую
  # раскладку бара и настройки виджета столов, чтобы после перезахода центр
  # нижнего бара остался пустым, без плашек с номерами рабочих столов.
  if grep -Eq '^\[bar\.main\]' "$NOCTALIA_STATE" 2>/dev/null; then
    awk '
      /^\[/ { in_bar = ($0 ~ /^\[bar\.main\]/) }
      in_bar && /^[[:space:]]*(start|center|end|hover_highlight)[[:space:]]*=/ { next }
      in_bar && /^[[:space:]]*capsule(_[a-z_]+)?[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  if grep -Eq '^\[widget\.workspaces(\]|\.)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing old workspaces widget settings from Noctalia state" "DONE"
    awk '
      /^\[/ { skip = ($0 ~ /^\[widget\.workspaces(\]|\.)/) }
      !skip { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  # В settings.toml могут остаться старые ширина/лимит уведомлений:
  # убираем их, чтобы действовали max_visible=5 и width=300 из config.toml.
  if grep -Eq '^[[:space:]]*(\[notification\]|notification\.(max_visible|width)[[:space:]]*=)' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing notification overrides from Noctalia state" "DONE"
    awk '
      /^[[:space:]]*\[/ { in_notif = ($0 ~ /^[[:space:]]*\[notification\]/) }
      in_notif && /^[[:space:]]*(max_visible|width)[[:space:]]*=/ { next }
      /^[[:space:]]*notification\.(max_visible|width)[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi

  # В settings.toml могут остаться старые переопределения вкладок Power/Weather:
  # убираем их, чтобы действовали hidden_tabs и weather.enabled=false из config.toml.
  if grep -Eq '^[[:space:]]*hidden_tabs[[:space:]]*=' "$NOCTALIA_STATE" 2>/dev/null \
     || grep -Eq '^[[:space:]]*\[weather\]' "$NOCTALIA_STATE" 2>/dev/null \
     || grep -Eq '^[[:space:]]*(control_center\.hidden_tabs|weather\.enabled)[[:space:]]*=' "$NOCTALIA_STATE" 2>/dev/null; then
    say INFO "Removing Power/Weather overrides from Noctalia state" "DONE"
    awk '
      /^[[:space:]]*(control_center\.hidden_tabs|weather\.enabled)[[:space:]]*=/ { next }
      /^[[:space:]]*\[/ {
        in_cc = ($0 ~ /^[[:space:]]*\[control_center\]/)
        in_weather = ($0 ~ /^[[:space:]]*\[weather\]/)
      }
      in_cc && /^[[:space:]]*hidden_tabs[[:space:]]*=/ { next }
      in_weather && /^[[:space:]]*enabled[[:space:]]*=/ { next }
      { print }
    ' "$NOCTALIA_STATE" > "$NOCTALIA_STATE.tmp" \
      && mv "$NOCTALIA_STATE.tmp" "$NOCTALIA_STATE" \
      || rm -f "$NOCTALIA_STATE.tmp"
  fi
fi

if [ -n "${WAYLAND_DISPLAY:-}" ]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi

  # Never stop/kill/restart a running shell or desktop icons: the installer
  # itself runs in a terminal that may belong to their cgroup, and the user
  # must not see a shell crash/restart during installation. New binaries and
  # unit settings apply after re-login (or on the next crash/manual restart).
  if pgrep -x noctalia >/dev/null 2>&1 || pgrep -f '/bin/noctalia' >/dev/null 2>&1; then
    say INFO "Noctalia left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat noctalia.service >/dev/null 2>&1; then
    say INFO "Starting Noctalia (systemd)" "START"
    systemctl --user reset-failed noctalia.service >/dev/null 2>&1 || true
    systemctl --user start noctalia.service >/dev/null 2>&1 || true
  elif command -v noctalia >/dev/null 2>&1; then
    say INFO "Starting Noctalia" "START"
    setsid noctalia >/dev/null 2>&1 < /dev/null &
  fi

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl --user cat caja-desktop.service >/dev/null 2>&1; then
    systemctl --user stop caja-desktop.service >/dev/null 2>&1 || true
    systemctl --user disable caja-desktop.service >/dev/null 2>&1 || true
  fi
  pkill -f '/bin/caja --desktop' 2>/dev/null || true

  if pgrep -x dicons >/dev/null 2>&1 || pgrep -f '/bin/dicons' >/dev/null 2>&1; then
    say INFO "dicons left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat dicons.service >/dev/null 2>&1; then
    say INFO "Starting dicons (systemd)" "START"
    systemctl --user reset-failed dicons.service >/dev/null 2>&1 || true
    systemctl --user start dicons.service >/dev/null 2>&1 || true
  elif command -v dicons >/dev/null 2>&1; then
    say INFO "Starting dicons" "START"
    setsid dicons >/dev/null 2>&1 < /dev/null &
  fi

  if pgrep -x wswitcher >/dev/null 2>&1 || pgrep -f '/bin/wswitcher' >/dev/null 2>&1; then
    say INFO "wswitcher left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat wswitcher.service >/dev/null 2>&1; then
    say INFO "Starting wswitcher (systemd)" "START"
    systemctl --user reset-failed wswitcher.service >/dev/null 2>&1 || true
    systemctl --user start wswitcher.service >/dev/null 2>&1 || true
  elif command -v wswitcher >/dev/null 2>&1; then
    say INFO "Starting wswitcher" "START"
    setsid wswitcher >/dev/null 2>&1 < /dev/null &
  fi

  if pgrep -x win98-pin >/dev/null 2>&1 || pgrep -f '/bin/win98-pin' >/dev/null 2>&1; then
    say INFO "win98-pin left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat win98-pin.service >/dev/null 2>&1; then
    say INFO "Starting win98-pin (systemd)" "START"
    systemctl --user reset-failed win98-pin.service >/dev/null 2>&1 || true
    systemctl --user start win98-pin.service >/dev/null 2>&1 || true
  elif command -v win98-pin >/dev/null 2>&1; then
    say INFO "Starting win98-pin" "START"
    setsid win98-pin >/dev/null 2>&1 < /dev/null &
  fi

  if pgrep -x win98-winsize >/dev/null 2>&1 || pgrep -f '/bin/win98-winsize' >/dev/null 2>&1; then
    say INFO "win98-winsize left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat win98-winsize.service >/dev/null 2>&1; then
    say INFO "Starting win98-winsize (systemd)" "START"
    systemctl --user reset-failed win98-winsize.service >/dev/null 2>&1 || true
    systemctl --user start win98-winsize.service >/dev/null 2>&1 || true
  elif command -v win98-winsize >/dev/null 2>&1; then
    say INFO "Starting win98-winsize" "START"
    setsid win98-winsize >/dev/null 2>&1 < /dev/null &
  fi

  if pgrep -x win98-steamws >/dev/null 2>&1 || pgrep -f '/bin/win98-steamws' >/dev/null 2>&1; then
    say INFO "win98-steamws left running (updates after re-login)" "KEEP"
  elif command -v systemctl >/dev/null 2>&1 \
       && systemctl --user cat win98-steamws.service >/dev/null 2>&1; then
    say INFO "Starting win98-steamws (systemd)" "START"
    systemctl --user reset-failed win98-steamws.service >/dev/null 2>&1 || true
    systemctl --user start win98-steamws.service >/dev/null 2>&1 || true
  elif command -v win98-steamws >/dev/null 2>&1; then
    say INFO "Starting win98-steamws" "START"
    setsid win98-steamws >/dev/null 2>&1 < /dev/null &
  fi
fi

if pgrep -x desktop-icons >/dev/null 2>&1; then
  say INFO "Stopping old desktop-icons" "STOP"
  pkill -x desktop-icons 2>/dev/null || true
fi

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

# Never auto-relogin/reboot: finishing the installer from a graphical terminal
# must leave Niri and the terminal alive until the user explicitly chooses.
if open_tty; then
  while :; do
    printf '\n'
    say INFO "Завершение: 1 - перезагрузка, 2 - выйти из сеанса (relogin), 3 - открыть файлы/приложения, 4 - ничего" "SELECT"
    printf '  Выбор [1/2/3/4] (Enter = ничего): '

    action=""
    if ! tty_read action; then
      action=4
    fi
    action="${action%$'\r'}"
    action="${action:-4}"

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
      3|o|O|open|OPEN)
        open_files_menu
        ;;
      4|n|N|none|NONE|"")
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
