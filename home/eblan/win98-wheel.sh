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
# получало бы лишний модификатор Super+Ctrl+PageDown. Поэтому, если
# win98-meta-held подтверждает, что Super физически зажат, виртуально
# отпускаем левый Super (125), шлём клавиши и возвращаем Super обратно.
# Возврат — только после повторной проверки, плюс страховочная проверка
# через 30 мс: если пользователь отпустил Win сразу после прокрутки,
# виртуальный Super снимается и не «залипает».
#
# Аргумент: "down" (колесо/свайп вниз, следующая вкладка) или "up".

set -u

dir="${1:-down}"

json="$(niri msg --json windows 2>/dev/null)" || exit 0
[ -n "$json" ] || exit 0

# Без сфокусированного окна (оверлей, локскрин) ничего не делаем.
focused_id="$(printf '%s' "$json" | jq -r '[ .[] | select(.is_focused) ][0].id // empty' 2>/dev/null)" || exit 0
[ -n "$focused_id" ] || exit 0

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
' 2>/dev/null)" || target=""

if [ -n "$target" ] && [ "$target" != "null" ]; then
  niri msg action focus-window --id "$target" >/dev/null 2>&1
  exit 0
fi

# 2. Вкладки/страницы внутри приложения.
app_id="$(printf '%s' "$json" | jq -r '[ .[] | select(.is_focused) ][0].app_id // ""' 2>/dev/null)" || app_id=""
app_lc="$(printf '%s' "$app_id" | tr '[:upper:]' '[:lower:]')"

# Коды клавиш Linux (linux/input-event-codes.h).
META=125
CTRL=29
ALT=56
PAGEUP=104
PAGEDOWN=109
LEFT=105
RIGHT=106

case "$app_lc" in
  *spotify*)
    if [ "$dir" = "up" ]; then
      core="$ALT:1 $LEFT:1 $LEFT:0 $ALT:0"
    else
      core="$ALT:1 $RIGHT:1 $RIGHT:0 $ALT:0"
    fi
    ;;
  *)
    if [ "$dir" = "up" ]; then
      core="$CTRL:1 $PAGEUP:1 $PAGEUP:0 $CTRL:0"
    else
      core="$CTRL:1 $PAGEDOWN:1 $PAGEDOWN:0 $CTRL:0"
    fi
    ;;
esac

send_key() {
  # shellcheck disable=SC2086
  ydotool key $1 >/dev/null 2>&1 || true
}

held="$(win98-meta-held 2>/dev/null)" || held=0

if [ "$held" = "1" ]; then
  # Виртуально отпускаем Super, шлём клавиши и возвращаем Super, только
  # если он всё ещё физически зажат.
  send_key "$META:0 $core"
  held2="$(win98-meta-held 2>/dev/null)" || held2=0
  if [ "$held2" = "1" ]; then
    send_key "$META:1"
    # Страховка от гонки: пользователь мог отпустить Win между проверками
    # или сразу после прокрутки — тогда снимаем виртуально зажатый Super.
    sleep 0.03
    held3="$(win98-meta-held 2>/dev/null)" || held3=0
    if [ "$held3" != "1" ]; then
      send_key "$META:0"
    fi
  fi
else
  send_key "$core"
fi
exit 0
