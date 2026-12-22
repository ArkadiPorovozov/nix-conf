{
  config,
  pkgs,
  lib,
  ...
}:
let
  # Единый стандарт окна: цвета индикаторов вкладок и квадратные окна.
  std = import ../../themes/win98-standard.nix;

  # Проверка физически зажатого Super через /dev/input/event* (EVIOCGKEY):
  # нужна, чтобы после Mod+колеса не остался виртуально зажатый Super.
  metaHeld = pkgs.stdenv.mkDerivation {
    pname = "win98-meta-held";
    version = "1";
    src = ./meta-held.c;
    dontUnpack = true;
    buildInputs = [ pkgs.linuxHeaders ];
    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -Wextra "$src" -o win98-meta-held
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 win98-meta-held "$out/bin/win98-meta-held"
      runHook postInstall
    '';
    meta = {
      description = "Checks whether Super is physically held (evdev EVIOCGKEY)";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
  };

  # Mod+колесо/тачпад: перелистывание вкладок Niri или вкладок/страниц
  # приложения (Ctrl+PageUp/Down, Spotify — Alt+Left/Right) через ydotool.
  # Сокет ydotoold доступен группе input (см. modules/packages.nix), ошибки
  # и ход работы пишутся в /tmp/win98-wheel.log. Бинд вызывает скрипт через
  # spawn (не spawn-sh) — так рекомендует документация Niri для колеса и не
  # нужен sh в PATH Niri.
  wheelFlip = pkgs.writeShellScriptBin "win98-wheel-flip" ''
    export PATH="${
      lib.makeBinPath (
        with pkgs;
        [
          niri
          jq
          ydotool
          coreutils
          util-linux
        ]
      )
    }:${metaHeld}/bin:$PATH"
    export YDOTOOL_SOCKET="''${YDOTOOL_SOCKET:-/run/ydotoold/socket}"
    exec ${pkgs.bash}/bin/bash ${./win98-wheel.sh} "$@"
  '';
in
{
  # win98-wheel-flip и win98-meta-held в PATH: можно проверить вручную из
  # терминала (`win98-wheel-flip down`, `win98-meta-held`), не вытаскивая
  # путь из config.kdl.
  home.packages = [
    wheelFlip
    metaHeld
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

        // Win98/foot: без focus-ring (синей обводки), но с тонкой сплошной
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

    // Win98: никаких анимаций окон/воркспейсов — меньше нагрузки на CPU/GPU,
    // особенно на VM и слабом железе. Всё переключается мгновенно.
    animations {
        off
    }

    // Пикселизация иконок нужна только один раз (после установки/rebuild —
    // установщик и функция rebuild запускают pixel-icons сами). Если тема уже
    // собрана, не запускаем Node.js и обход всех тем на каждый вход.
    spawn-sh-at-startup "test -f $HOME/.local/share/icons/Pixel/index.theme || pixel-icons >/dev/null 2>&1"
    // Noctalia (бар, лаунчер, обои) и dicons (иконки ~/Desktop) запускаются
    // как systemd user services из home/eblan/default.nix — с автоперезапуском
    // при падении и логами в journal.
    // Анимированные обои (Perlin noise + mpvpaper) отключены. Генератор
    // остался доступен: perlin-wallpaper --force, видео в
    // ~/.local/share/wallpapers/perlin.mp4. Включить — вернуть spawn ниже.
    // spawn-sh-at-startup "perlin-wallpaper >/dev/null 2>&1; mpvpaper -f -l bottom -o 'loop=inf no-audio no-osc panscan=1.0' ALL \"$HOME/.local/share/wallpapers/perlin.mp4\" >/dev/null 2>&1"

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

    // Окно настроек Noctalia — плавающее, а не колонкой
    window-rule {
        match app-id="dev.noctalia.Noctalia"
        open-floating true
        default-column-width { fixed 1080; }
        default-window-height { fixed 920; }
    }

    // Нужен Noctalia для активации окон и действий из уведомлений
    debug {
        honor-xdg-activation-with-invalid-serial
    }

    binds {
        Mod+Shift+Slash { show-hotkey-overlay; }

        Mod+Return { spawn "foot"; }
        // Проводник, как Win+E в Windows.
        Mod+E { spawn "pcmanfm"; }
        Mod+Q repeat=false { close-window; }
        Alt+F4 repeat=false { close-window; }

        // --- Noctalia ---
        Mod+D { spawn "noctalia" "msg" "panel-toggle" "launcher"; }
        Mod+S { spawn "noctalia" "msg" "panel-toggle" "control-center"; }
        Mod+Shift+Comma { spawn "noctalia" "msg" "settings-toggle"; }
        Mod+Shift+C { spawn "noctalia" "msg" "panel-toggle" "clipboard"; }
        Mod+Escape { spawn "noctalia" "msg" "session" "lock"; }
        Mod+Shift+Escape { spawn "noctalia" "msg" "panel-toggle" "session"; }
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

        // --- раскладка окон ---
        Mod+V { toggle-window-floating; }
        Mod+Shift+V { switch-focus-between-floating-and-tiling; }
        Mod+W { toggle-column-tabbed-display; }
        Mod+BracketLeft { consume-or-expel-window-left; }
        Mod+BracketRight { consume-or-expel-window-right; }
        Mod+Comma { consume-window-into-column; }
        Mod+Period { expel-window-from-column; }

        // --- воркспейсы ---
        Mod+U { focus-workspace-down; }
        Mod+I { focus-workspace-up; }
        Mod+Ctrl+U { move-column-to-workspace-down; }
        Mod+Ctrl+I { move-column-to-workspace-up; }
        Mod+Tab { focus-workspace-previous; }

        Mod+1 { focus-workspace 1; }
        Mod+2 { focus-workspace 2; }
        Mod+3 { focus-workspace 3; }
        Mod+4 { focus-workspace 4; }
        Mod+5 { focus-workspace 5; }
        Mod+6 { focus-workspace 6; }
        Mod+7 { focus-workspace 7; }
        Mod+8 { focus-workspace 8; }
        Mod+9 { focus-workspace 9; }

        Mod+Ctrl+1 { move-column-to-workspace 1; }
        Mod+Ctrl+2 { move-column-to-workspace 2; }
        Mod+Ctrl+3 { move-column-to-workspace 3; }
        Mod+Ctrl+4 { move-column-to-workspace 4; }
        Mod+Ctrl+5 { move-column-to-workspace 5; }
        Mod+Ctrl+6 { move-column-to-workspace 6; }
        Mod+Ctrl+7 { move-column-to-workspace 7; }
        Mod+Ctrl+8 { move-column-to-workspace 8; }
        Mod+Ctrl+9 { move-column-to-workspace 9; }

        // Колесо мыши / тачпад с Mod: перелистывание вкладок и страниц, не
        // рабочие столы. Сначала окна Niri в текущей колонке (вкладки Niri
        // по кругу), а если окно одно — Ctrl+PageDown/Up в приложении
        // (вкладки Firefox/VSCodium и т.п.; в Spotify — Alt+Right/Left).
        // Столы — Mod+U/I, Mod+1..9, Mod+Tab.
        Mod+WheelScrollDown cooldown-ms=200 { spawn "${wheelFlip}/bin/win98-wheel-flip" "down"; }
        Mod+WheelScrollUp cooldown-ms=200 { spawn "${wheelFlip}/bin/win98-wheel-flip" "up"; }
        Mod+WheelScrollRight { focus-column-right; }
        Mod+WheelScrollLeft { focus-column-left; }

        // На ноутбуке libinput отдаёт прокрутку тачпада отдельными событиями
        // (TouchpadScroll), поэтому одних WheelScroll недостаточно.
        Mod+TouchpadScrollDown cooldown-ms=200 { spawn "${wheelFlip}/bin/win98-wheel-flip" "down"; }
        Mod+TouchpadScrollUp cooldown-ms=200 { spawn "${wheelFlip}/bin/win98-wheel-flip" "up"; }
        Mod+TouchpadScrollRight { focus-column-right; }
        Mod+TouchpadScrollLeft { focus-column-left; }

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
