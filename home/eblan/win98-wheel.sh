#!/usr/bin/env bash
# Mod+колесо / Mod+тачпад (Niri): перелистывание вкладок и страниц.
#
# Niri не умеет сам нажимать клавиши в приложениях, поэтому:
#  1) Если в колонке под фокусом больше одного окна Niri (вкладки/стек) —
#     фокусируем следующее/предыдущее окно колонки по кругу.
#  2) Если окно в колонке одно — шлём приложению Ctrl+PageDown / Ctrl+PageUp
#     (вкладки Firefox, редактора VSCodium и т.п.). Для Spotify — Alt+Right /
#     Alt+Left (вперёд/назад по страницам).
#
# Клавиши шлются через ydotool (uinput), т.к. в Niri 26.04 нет
# zwp_virtual_keyboard. Пока пользователь держит Mod (Super), приложение
# получало бы лишний модификатор Super+Ctrl+PageDown. Поэтому виртуально
# отпускаем оба Super (125 левый и 134 правый), шлём клавиши и возвращаем
# ровно тот, который всё ещё физически зажат (win98-meta-held различает
# left/right/both/none). Возврат — только после повторной проверки, плюс
# страховочная проверка через 40 мс: если пользователь отпустил Win сразу
# после прокрутки, виртуальный Super снимается и не «залипает» (иначе
# обычные цифры начинали бы переключать рабочие столы как Mod+цифра).
#
# Аргумент: "down" (колесо/свайп вниз, следующая вкладка) или "up".
#
# Все шаги пишутся в лог /tmp/win98-wheel.log — по нему видно, дошло ли
# событие до скрипта, что вернул niri/jq/ydotool. Путь фиксированный, чтобы
# не зависеть от XDG_RUNTIME_DIR в окружении Niri.

set -u

dir="${1:-down}"
case "$dir" in
  up|down) ;;
  *) dir="down" ;;
esac

# --- лог (не даём ему расти бесконечно) -------------------------------------
log="${WIN98_WHEEL_LOG:-/tmp/win98-wheel.log}"
log_max=65536
log_size=0
if [ -f "$log" ]; then
  log_size="$(wc -c <"$log" 2>/dev/null)" || log_size=0
fi
if [ "${log_size:-0}" -gt "$log_max" ]; then
  : >"$log" 2>/dev/null || true
fi

log_line() {
  printf '%s [%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || printf '?')" "$$" "$*" >>"$log" 2>/dev/null || true
}

log_line "start dir=$dir uid=$(id -u 2>/dev/null || printf '?') groups=$(id -nG 2>/dev/null || printf '?')"
log_line "NIRI_SOCKET=${NIRI_SOCKET:-<unset>} YDOTOOL_SOCKET=${YDOTOOL_SOCKET:-<unset>}"
sock="${YDOTOOL_SOCKET:-/run/ydotoold/socket}"
if [ -S "$sock" ]; then
  log_line "ydotool socket ok: $(ls -ld "$sock" 2>&1)"
else
  log_line "ydotool socket missing: $sock"
fi

# --- окна Niri --------------------------------------------------------------
json="$(niri msg --json windows 2>>"$log")" || {
  log_line "niri msg --json windows failed"
  exit 0
}
[ -n "$json" ] || {
  log_line "niri msg --json windows returned empty output"
  exit 0
}

# Без сфокусированного окна (оверлей, локскрин) ничего не делаем.
focused_id="$(printf '%s' "$json" | jq -r '[ .[] | select(.is_focused) ][0].id // empty' 2>>"$log")" || focused_id=""
if [ -z "$focused_id" ]; then
  log_line "no focused window"
  exit 0
fi

app_id="$(printf '%s' "$json" | jq -r '[ .[] | select(.is_focused) ][0].app_id // ""' 2>>"$log")" || app_id=""
log_line "focused_id=$focused_id app_id=${app_id:-<none>}"

# 1. Окна Niri в текущей колонке (вкладки Niri) — по кругу.
target="$(printf '%s' "$json" | jq -r --arg dir "$dir" '
  ([ .[] | select(.is_focused) ][0]) as $f
  | if ($f == null) or ($f.is_floating == true) then empty
    else
      ($f.layout.pos_in_scrolling_layout // null) as $pos
      | if ($pos | type) != "array" or ($pos | length) < 2 then empty
        else
          $pos[0] as $col
          | [ .[]
              | select(.workspace_id == $f.workspace_id)
              | select((.is_floating // false) == false)
              | select((.layout.pos_in_scrolling_layout // null) != null)
              | select(.layout.pos_in_scrolling_layout[0] == $col)
            ]
          | sort_by(.layout.pos_in_scrolling_layout[1]) as $sibs
          | ($sibs | length) as $n
          | select($n > 1)
          | ($sibs | map(.id) | index($f.id)) as $idx
          | if $idx == null then empty
            else
              (if $dir == "up" then (($idx - 1 + $n) % $n) else (($idx + 1) % $n) end) as $next
              | $sibs[$next].id
            end
        end
    end
' 2>>"$log")" || target=""

if [ -n "$target" ] && [ "$target" != "null" ]; then
  log_line "focus-window id=$target"
  niri msg action focus-window --id "$target" >>"$log" 2>&1 || log_line "focus-window action failed"
  exit 0
fi

# 2. Вкладки/страницы внутри приложения.
app_lc="$(printf '%s' "$app_id" | tr '[:upper:]' '[:lower:]')"

# Коды клавиш Linux (linux/input-event-codes.h).
META_L=125
META_R=134
CTRL=29
ALT=56
PAGEUP=104
PAGEDOWN=109
LEFT=105
RIGHT=106

if [ "$dir" = "up" ]; then
  app_dir="up"
else
  app_dir="down"
fi
case "$app_lc" in
  *spotify*)
    if [ "$app_dir" = "up" ]; then
      core=("${ALT}:1" "${LEFT}:1" "${LEFT}:0" "${ALT}:0")
    else
      core=("${ALT}:1" "${RIGHT}:1" "${RIGHT}:0" "${ALT}:0")
    fi
    ;;
  *)
    if [ "$app_dir" = "up" ]; then
      core=("${CTRL}:1" "${PAGEUP}:1" "${PAGEUP}:0" "${CTRL}:0")
    else
      core=("${CTRL}:1" "${PAGEDOWN}:1" "${PAGEDOWN}:0" "${CTRL}:0")
    fi
    ;;
esac

# Один вызов ydotool с -d 25: daemon выдержит 25 мс между событиями,
# чтобы модификатор и клавиша гарантированно пришли приложению разными
# кадрами (а не склеились в один).
send_key() {
  log_line "ydotool key $*"
  ydotool key -d 25 "$@" >>"$log" 2>&1 || log_line "ydotool key failed rc=$?"
}

held="$(win98-meta-held 2>>"$log")" || held="none"
case "$held" in
  left|right|both|none) ;;
  *) log_line "unexpected meta-held output: $held"; held="none" ;;
esac
log_line "meta-held=$held"

# Виртуально отпускаем ОБА Super ВСЕГДА: release безвреден, если клавиша не
# зажата, но снимает модификатор в Niri, даже если пользователь держит
# правый Win (134), и заодно чистит возможный залипший Super от прошлого раза.
send_key "${META_L}:0" "${META_R}:0"
sleep 0.02
send_key "${core[@]}"

restore_meta() {
  case "$1" in
    left) send_key "${META_L}:1" ;;
    right) send_key "${META_R}:1" ;;
    both) send_key "${META_L}:1" "${META_R}:1" ;;
  esac
}

release_meta() {
  case "$1" in
    left) send_key "${META_L}:0" ;;
    right) send_key "${META_R}:0" ;;
    both) send_key "${META_L}:0" "${META_R}:0" ;;
  esac
}

if [ "$held" != "none" ]; then
  # Возвращаем Super, только если он всё ещё физически зажат.
  sleep 0.02
  held2="$(win98-meta-held 2>>"$log")" || held2="none"
  log_line "meta-held after keys=$held2"
  case "$held2" in
    left|right|both)
      restore_meta "$held2"
      # Страховка от гонки: пользователь мог отпустить Win между проверками
      # или сразу после прокрутки — тогда снимаем виртуально зажатый Super.
      sleep 0.04
      held3="$(win98-meta-held 2>>"$log")" || held3="none"
      if [ "$held3" = "none" ]; then
        log_line "meta released by user, releasing virtual Super"
        release_meta "$held2"
      elif [ "$held3" != "$held2" ]; then
        log_line "meta changed ($held2 -> $held3), syncing virtual Super"
        release_meta "$held2"
        restore_meta "$held3"
      fi
      ;;
    *) : ;; # Super отпущен, пока шли клавиши — ничего не жмём
  esac
fi
log_line "done"
exit 0
