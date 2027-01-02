{ pkgs, lib, ... }:
let
  # Единый стандарт окна: цвета индикаторов вкладок и квадратные окна.
  std = import ../../themes/win98-standard.nix;

  # Win98-диалог завершения работы на Mod+Shift+Delete (GTK3 + gtk-layer-shell).
  powerMenu = pkgs.callPackage ../../pkgs/powermenu.nix { };

  # Закрепление активного окна поверх остальных (floating) и на всех рабочих
  # столах: демон следит за Niri IPC и переносит закреплённые окна.
  windowPin = pkgs.callPackage ../../pkgs/winpin.nix { };

  # Mod+колесо/тачпад: окна Niri в колонке по кругу, иначе вкладки
  # приложения через wtype (виртуальная клавиатура, без ydotool/uinput).
  wheelFlip = pkgs.writeShellScriptBin "win98-wheel-flip" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        niri
        jq
        wtype
        util-linux
      ])
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./win98-wheel.sh} "$@"
  '';
in
{
  home.packages = [
    powerMenu
    wheelFlip
    windowPin
  ];

  xdg.configFile."niri/config.kdl".text = ''
    // Конфиг Niri. Полная документация:
    // https://niri-wm.github.io/niri/Configuration:-Introduction

    input {
        // Mod = Win/Super (по умолчанию niri берёт Alt при вложенном запуске)
        mod-key "Super"
        mod-key-nested "Alt"

        keyboard {
            xkb {
                layout "us,ru"
                options "grp:alt_shift_toggle"
            }
            numlock
        }

        touchpad {
            tap
            natural-scroll
        }

        mouse {
            accel-profile "flat"
        }
    }

    layout {
        gaps 4
        center-focused-column "on-overflow"
        default-column-width { proportion 0.65; }

        // Win98: без focus-ring (синей обводки), но с тонкой сплошной
        // рамкой 1px #3a3a3a вокруг каждого окна (и активного, и нет).
        // В fullscreen niri сам скрывает рамку.
        focus-ring {
            off
        }

        border {
            width 1
            active-color "${std.colors.blight}"
            inactive-color "${std.colors.blight}"
            urgent-color "${std.colors.red2}"
        }

        shadow {
            off
        }

        // Win98: квадратные индикаторы вкладок в цветах стандарта окна.
        tab-indicator {
            corner-radius 0
            active-color "${std.colors.fg}"
            inactive-color "${std.colors.mid}"
            urgent-color "${std.colors.red2}"
        }
    }

    // Win98: без обзора-предпросмотра рабочих столов. Niri по умолчанию
    // открывает overview при попадании курсора в левый верхний угол — при
    // входе в сессию курсор оказывался там, и рабочие столы открывались сами.
    gestures {
        hot-corners {
            off
        }
    }

    // Win98: никаких анимаций окон/воркспейсов — меньше нагрузки на CPU/GPU,
    // особенно на VM и слабом железе. Всё переключается мгновенно.
    animations {
        off
    }

    // Noctalia (бар, лаунчер, обои) и dicons (иконки ~/Desktop) запускаются
    // как systemd user services из home/eblan/default.nix — с автоперезапуском
    // при падении и логами в journal.
    // Анимированные обои (Perlin noise или видео + mpvpaper) включаются в
    // «Настройках рабочего стола» (правый клик по рабочему столу -> Desktop
    // Settings... -> Обои). Сохранённые обои применяет
    // desktop-wallpaper.service; генератор — perlin-wallpaper --force
    // (~/.local/share/wallpapers/perlin.mp4), видео выбирается в настройках.

    hotkey-overlay {
        skip-at-startup
    }

    screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"

    // Оставляем CSD — GTK-приложения рисуют заголовки, их красит тема Win98Dark

    // Единый стандарт окна (themes/win98-standard.nix): все окна и попапы
    // квадратные, без скруглённых углов, даже если клиент просит радиус.
    // tiled-state true сообщает приложениям, что окно тайловое — GTK/Qt/Electron
    // сами убирают скругления и CSD-тени. В fullscreen clip-to-geometry
    // отключается (niri сам это делает) — видео/игры на весь экран без рамок.
    window-rule {
        geometry-corner-radius 0
        clip-to-geometry true
        tiled-state true
        popups {
            geometry-corner-radius 0
        }
    }

    // Терминал всегда открывается стандартного размера: 65% ширины и вся
    // высота рабочей области. win98-winsize размеры терминала не запоминает
    // и не восстанавливает, чтобы случайно уменьшенное окно не застревало.
    window-rule {
        match app-id="xfce4-terminal"
        default-column-width { proportion 0.65; }
        default-window-height { proportion 1.0; }
        min-width 640
        min-height 400
    }

    // Окно настроек Noctalia — плавающее, а не колонкой
    window-rule {
        match app-id="dev.noctalia.Noctalia"
        open-floating true
        default-column-width { fixed 1080; }
        default-window-height { fixed 920; }
    }

    // Мини-плеер Firefox (Picture-in-Picture) всегда плавающий поверх других
    // окон. Mod+P закрепляет его (и любое активное окно) на всех столах.
    window-rule {
        match app-id=r#"firefox$"# title="^Picture-in-Picture$"
        open-floating true
    }

    // Steam-игры (лучшее усилие по app_id): сразу открывать на столе "2".
    // Для остальных игровых окон это делает win98-steamws по окружению Steam.
    window-rule {
        match app-id=r#"^steam_app_"#
        open-on-workspace "2"
    }

    // Нужен Noctalia для активации окон и действий из уведомлений
    debug {
        honor-xdg-activation-with-invalid-serial
    }

    // Девять постоянных рабочих столов: именованные столы Niri существуют
    // всегда, даже пустые, поэтому между ними можно переключаться в любом
    // состоянии — ничего не открыто на столе или открыто.
    workspace "1"
    workspace "2"
    workspace "3"
    workspace "4"
    workspace "5"
    workspace "6"
    workspace "7"
    workspace "8"
    workspace "9"

    binds {
        Mod+Shift+Slash { show-hotkey-overlay; }

        Mod+Return { spawn "xfce4-terminal"; }
        // Проводник, как Win+E в Windows.
        Mod+E { spawn "pcmanfm"; }
        Mod+Q repeat=false { close-window; }
        Alt+F4 repeat=false { close-window; }

        // --- Noctalia ---
        // Mod+Shift+Delete — Win98-меню выключения/перезагрузки/сна/выхода/
        // блокировки (случайно не нажать). Лаунчер Noctalia на Mod+D.
        Mod+Shift+Delete repeat=false { spawn "${powerMenu}/bin/win98-powermenu"; }
        Mod+D repeat=false { spawn "noctalia" "msg" "panel-toggle" "launcher"; }
        Mod+S { spawn "noctalia" "msg" "panel-toggle" "control-center"; }
        Mod+Shift+Comma { spawn "noctalia" "msg" "settings-toggle"; }
        Mod+Shift+C { spawn "noctalia" "msg" "panel-toggle" "clipboard"; }
        Mod+Escape { spawn "noctalia" "msg" "session" "lock"; }
        Mod+Shift+S { spawn "noctalia" "msg" "screenshot-region"; }

        // --- фокус ---
        // Mod+Left/Right — между колонками, Mod+Up/Down — между вкладками
        // (окнами внутри колонки, когда включён tabbed-режим Mod+W). Если
        // вкладок нет — переходим на соседний воркспейс, чтобы бинд всегда
        // давал видимый результат.
        Mod+Left { focus-column-left; }
        Mod+Down { focus-window-or-workspace-down; }
        Mod+Up { focus-window-or-workspace-up; }
        Mod+Right { focus-column-right; }
        Mod+H { focus-column-left; }
        Mod+J { focus-window-or-workspace-down; }
        Mod+K { focus-window-or-workspace-up; }
        Mod+L { focus-column-right; }

        Mod+Home { focus-column-first; }
        Mod+End { focus-column-last; }

        // --- перемещение окон/колонок ---
        Mod+Ctrl+Left { move-column-left; }
        Mod+Ctrl+Down { move-window-down; }
        Mod+Ctrl+Up { move-window-up; }
        Mod+Ctrl+Right { move-column-right; }
        Mod+Ctrl+H { move-column-left; }
        Mod+Ctrl+J { move-window-down; }
        Mod+Ctrl+K { move-window-up; }
        Mod+Ctrl+L { move-column-right; }

        Mod+Ctrl+Home { move-column-to-first; }
        Mod+Ctrl+End { move-column-to-last; }

        // --- размеры ---
        // Полный экран / половина экрана / разворот на всю колонку.
        Mod+F repeat=false { fullscreen-window; }
        Mod+Shift+F repeat=false { set-column-width "50%"; }
        Mod+Ctrl+F repeat=false { maximize-column; }
        Mod+M { maximize-window-to-edges; }
        Mod+R { switch-preset-column-width; }
        Mod+Shift+R { switch-preset-column-width-back; }
        Mod+Minus { set-column-width "-10%"; }
        Mod+Equal { set-column-width "+10%"; }
        Mod+Shift+Minus { set-window-height "-10%"; }
        Mod+Shift+Equal { set-window-height "+10%"; }

        // Win+Shift+колесо — ширина окна (в Niri нельзя сделать Win+F+scroll,
        // F не модификатор; Shift — ближайший аналог).
        Mod+Shift+WheelScrollUp { set-column-width "+5%"; }
        Mod+Shift+WheelScrollDown { set-column-width "-5%"; }
        Mod+Ctrl+Shift+WheelScrollUp { set-window-height "+5%"; }
        Mod+Ctrl+Shift+WheelScrollDown { set-window-height "-5%"; }

        // Размер закреплённого окна (Mod+P) по горизонтали и вертикали.
        // Mod+Alt работает и без фокуса на закреплённом окне; обычные
        // Mod+Minus/Equal и Mod+Shift+Minus/Equal меняют размер, когда
        // закреплённое окно в фокусе.
        Mod+Alt+Left { spawn "${windowPin}/bin/win98-pin" "resize" "width" "-10"; }
        Mod+Alt+Right { spawn "${windowPin}/bin/win98-pin" "resize" "width" "+10"; }
        Mod+Alt+Down { spawn "${windowPin}/bin/win98-pin" "resize" "height" "-10"; }
        Mod+Alt+Up { spawn "${windowPin}/bin/win98-pin" "resize" "height" "+10"; }
        Mod+Alt+Minus { spawn "${windowPin}/bin/win98-pin" "resize" "width" "-10"; }
        Mod+Alt+Equal { spawn "${windowPin}/bin/win98-pin" "resize" "width" "+10"; }
        Mod+Alt+Shift+Minus { spawn "${windowPin}/bin/win98-pin" "resize" "height" "-10"; }
        Mod+Alt+Shift+Equal { spawn "${windowPin}/bin/win98-pin" "resize" "height" "+10"; }

        // --- раскладка окон ---
        Mod+V { toggle-window-floating; }
        Mod+Shift+V { switch-focus-between-floating-and-tiling; }
        // Mod+P — закрепить/открепить активное окно: плавающее поверх
        // остальных и переезжающее на активный стол каждого воркспейса.
        Mod+P repeat=false { spawn "${windowPin}/bin/win98-pin" "toggle"; }
        Mod+W { toggle-column-tabbed-display; }
        Mod+BracketLeft { consume-or-expel-window-left; }
        Mod+BracketRight { consume-or-expel-window-right; }
        Mod+Comma { consume-window-into-column; }
        Mod+Period { expel-window-from-column; }

        // --- воркспейсы ---
        Mod+U { focus-workspace-down; }
        Mod+I { focus-workspace-up; }
        // Mod+Ctrl+U/I переносит активную вкладку/окно (в tabbed-колонке —
        // только текущую вкладку, остальные остаются). Mod+Ctrl+Shift+U/I
        // переносит всю колонку целиком.
        Mod+Ctrl+U { move-window-to-workspace-down; }
        Mod+Ctrl+I { move-window-to-workspace-up; }
        Mod+Ctrl+Shift+U { move-column-to-workspace-down; }
        Mod+Ctrl+Shift+I { move-column-to-workspace-up; }

        // Mod+Tab / Mod+Shift+Tab: HUD-переключатель рабочих столов wswitcher.
        // Niri только перехватывает клавиши (no-op), чтобы они не уходили
        // в приложения; выбор и фокус делает wswitcher по evdev + IPC.
        Mod+Tab repeat=false { spawn "true"; }
        Mod+Shift+Tab repeat=false { spawn "true"; }

        // Alt+Tab / Alt+Shift+Tab: HUD-переключатель окон wswitcher.
        // Niri только перехватывает клавиши (no-op), чтобы они не уходили
        // в приложения; выбор и фокус делает wswitcher по evdev + IPC.
        Alt+Tab repeat=false { spawn "true"; }
        Alt+Shift+Tab repeat=false { spawn "true"; }

        Mod+1 { focus-workspace "1"; }
        Mod+2 { focus-workspace "2"; }
        Mod+3 { focus-workspace "3"; }
        Mod+4 { focus-workspace "4"; }
        Mod+5 { focus-workspace "5"; }
        Mod+6 { focus-workspace "6"; }
        Mod+7 { focus-workspace "7"; }
        Mod+8 { focus-workspace "8"; }
        Mod+9 { focus-workspace "9"; }

        // Mod+Ctrl+1..9 переносит активную вкладку/окно на рабочий стол,
        // Mod+Ctrl+Shift+1..9 — всю колонку (вместе со всеми вкладками).
        Mod+Ctrl+1 { move-window-to-workspace "1"; }
        Mod+Ctrl+2 { move-window-to-workspace "2"; }
        Mod+Ctrl+3 { move-window-to-workspace "3"; }
        Mod+Ctrl+4 { move-window-to-workspace "4"; }
        Mod+Ctrl+5 { move-window-to-workspace "5"; }
        Mod+Ctrl+6 { move-window-to-workspace "6"; }
        Mod+Ctrl+7 { move-window-to-workspace "7"; }
        Mod+Ctrl+8 { move-window-to-workspace "8"; }
        Mod+Ctrl+9 { move-window-to-workspace "9"; }

        Mod+Ctrl+Shift+1 { move-column-to-workspace "1"; }
        Mod+Ctrl+Shift+2 { move-column-to-workspace "2"; }
        Mod+Ctrl+Shift+3 { move-column-to-workspace "3"; }
        Mod+Ctrl+Shift+4 { move-column-to-workspace "4"; }
        Mod+Ctrl+Shift+5 { move-column-to-workspace "5"; }
        Mod+Ctrl+Shift+6 { move-column-to-workspace "6"; }
        Mod+Ctrl+Shift+7 { move-column-to-workspace "7"; }
        Mod+Ctrl+Shift+8 { move-column-to-workspace "8"; }
        Mod+Ctrl+Shift+9 { move-column-to-workspace "9"; }

        // Mod+wheel / Mod+touchpad вверх-вниз: вкладки Niri в текущей
        // колонке по кругу (focus-window-down-or-top/up-or-bottom), а если
        // окно одно — вкладки приложения (Ctrl+PageDown/Up; Spotify —
        // Alt+Right/Left) через wtype. Без ydotool/uinput и без залипания Mod.
        // У тачпада горизонтальная ось без Ctrl не биндится: случайный
        // горизонтальный шум при вертикальном свайпе не переключает колонки.
        // Столы: Mod+U/I, Mod+1..9, Mod+Tab.
        Mod+WheelScrollDown cooldown-ms=150 { spawn "${wheelFlip}/bin/win98-wheel-flip" "down"; }
        Mod+WheelScrollUp cooldown-ms=150 { spawn "${wheelFlip}/bin/win98-wheel-flip" "up"; }
        Mod+TouchpadScrollDown cooldown-ms=150 { spawn "${wheelFlip}/bin/win98-wheel-flip" "down"; }
        Mod+TouchpadScrollUp cooldown-ms=150 { spawn "${wheelFlip}/bin/win98-wheel-flip" "up"; }
        // Mod+Ctrl+wheel/touchpad: двигать камеру по колонкам воркспейса.
        Mod+Ctrl+WheelScrollRight { focus-column-right; }
        Mod+Ctrl+WheelScrollLeft { focus-column-left; }
        Mod+Ctrl+TouchpadScrollRight { focus-column-right; }
        Mod+Ctrl+TouchpadScrollLeft { focus-column-left; }

        // --- мониторы ---
        Mod+Shift+Left { focus-monitor-left; }
        Mod+Shift+Down { focus-monitor-down; }
        Mod+Shift+Up { focus-monitor-up; }
        Mod+Shift+Right { focus-monitor-right; }

        // --- звук/яркость/медиа ---
        XF86AudioRaiseVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.05+ -l 1.0"; }
        XF86AudioLowerVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.05-"; }
        XF86AudioMute allow-when-locked=true { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"; }
        XF86AudioMicMute allow-when-locked=true { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"; }
        XF86AudioPlay allow-when-locked=true { spawn-sh "playerctl play-pause"; }
        XF86AudioNext allow-when-locked=true { spawn-sh "playerctl next"; }
        XF86AudioPrev allow-when-locked=true { spawn-sh "playerctl previous"; }
        XF86MonBrightnessUp allow-when-locked=true { spawn "brightnessctl" "set" "+5%"; }
        XF86MonBrightnessDown allow-when-locked=true { spawn "brightnessctl" "set" "5%-"; }

        // --- прочее ---
        Mod+Shift+P { power-off-monitors; }
        Mod+Alt+Escape allow-inhibiting=false { toggle-keyboard-shortcuts-inhibit; }
        Mod+Shift+E { quit; }
    }
  '';
}
