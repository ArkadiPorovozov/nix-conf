#!/usr/bin/env bash
# Mod+wheel / Mod+touchpad (Niri): перелистывание вкладок и страниц.
#
#  1) Если в колонке под фокусом больше одного окна Niri — переключаем окно
#     колонки (вкладки Niri) по кругу через Niri IPC:
#     focus-window-down-or-top / focus-window-up-or-bottom.
#  2) Если окно в колонке одно — шлём приложению Ctrl+PageDown / Ctrl+PageUp
#     (вкладки Firefox/VSCodium и т.п.), для Spotify — Alt+Right / Alt+Left.
#
# Клавиши шлются через wtype (zwp_virtual_keyboard_v1): виртуальная
# клавиатура отправляет приложению только Ctrl/Alt, поэтому физически
# зажатый Mod (Super) не попадает в приложение и не может «залипнуть».
# Аргумент: "down" (следующая вкладка) или "up" (предыдущая).

set -u

dir="${1:-down}"
case "$dir" in
  up|down) ;;
  *) dir="down" ;;
esac

# Строго по одному запуску: два одновременных wtype не должны пересекаться.
runtime="${XDG_RUNTIME_DIR:-/tmp}"
exec 9>"$runtime/win98-wheel.lock" 2>/dev/null || true
if ! flock -w 1 9 2>/dev/null; then
  exit 0
fi

json="$(niri msg --json windows 2>/dev/null)" || exit 0
[ -n "$json" ] || exit 0

info="$(printf '%s' "$json" | jq -r '
  ([ .[] | select(.is_focused) ][0]) as $f
  | if $f == null then empty
    else
      (if ($f.is_floating == true)
          or ((($f.layout.pos_in_scrolling_layout // null) | type) != "array")
       then 0
       else
         $f.layout.pos_in_scrolling_layout[0] as $col
         | ([ .[]
              | select(.workspace_id == $f.workspace_id)
              | select((.is_floating // false) == false)
              | select((.layout.pos_in_scrolling_layout // null) != null)
              | select(.layout.pos_in_scrolling_layout[0] == $col)
            ] | length)
       end) as $n
      | (($f.app_id // "") | ascii_downcase | contains("spotify")) as $sp
      | "\($f.id) \(if $sp then 1 else 0 end) \($n)"
    end
' 2>/dev/null)" || exit 0
[ -n "$info" ] || exit 0

read -r focused_id is_spotify col_count <<<"$info"
[ -n "${focused_id:-}" ] || exit 0

if [ "${col_count:-0}" -gt 1 ]; then
  if [ "$dir" = "up" ]; then
    niri msg action focus-window-up-or-bottom >/dev/null 2>&1 || true
  else
    niri msg action focus-window-down-or-top >/dev/null 2>&1 || true
  fi
  exit 0
fi

if [ "$is_spotify" = "1" ]; then
  if [ "$dir" = "up" ]; then
    wtype -M alt -k Left -m alt >/dev/null 2>&1 || true
  else
    wtype -M alt -k Right -m alt >/dev/null 2>&1 || true
  fi
else
  if [ "$dir" = "up" ]; then
    wtype -M ctrl -k Prior -m ctrl >/dev/null 2>&1 || true
  else
    wtype -M ctrl -k Next -m ctrl >/dev/null 2>&1 || true
  fi
fi
exit 0
