{
  config,
  pkgs,
  lib,
  ...
}:
let
  # Единый стандарт окна (цвета, высота заголовка, шрифт). Из него собираются
  # GTK-тема, Firefox, foot и Niri — см. themes/win98-standard.nix.
  std = import ../../themes/win98-standard.nix;

  # Подстановка {{токенов}} в CSS-шаблоны.
  renderCss =
    text:
    lib.replaceStrings (
      map (k: "{{${k}}}") (builtins.attrNames std.tokens)
    ) (map (k: toString std.tokens.${k}) (builtins.attrNames std.tokens)) text;

  # Цвет для foot: без '#' и с альфой ff (AARRGGBB).
  footHex = color: lib.removePrefix "#" color;
  footColor = color: "ff" + footHex color;

  # foot с Win98-патчем подключается оверлеем в modules/packages.nix:
  # центрированный заголовок (не жирный) и буквальная строчная x close в CSD.

  # Тёмная Win98-тема: CSS-шаблоны из ./themes/win98-dark собираются
  # со значениями стандарта и кладутся в share/themes/Win98Dark.
  win98Dark = pkgs.runCommand "win98-dark-theme" { } ''
    mkdir -p $out/share/themes/Win98Dark/gtk-3.0 $out/share/themes/Win98Dark/gtk-4.0
    cp ${../../themes/win98-dark/index.theme} $out/share/themes/Win98Dark/index.theme
    cp ${../../themes/win98-dark/close-x-red.svg} $out/share/themes/Win98Dark/gtk-3.0/close-x-red.svg
    cp ${../../themes/win98-dark/close-x-white.svg} $out/share/themes/Win98Dark/gtk-3.0/close-x-white.svg
    cp ${../../themes/win98-dark/close-x-red.svg} $out/share/themes/Win98Dark/gtk-4.0/close-x-red.svg
    cp ${../../themes/win98-dark/close-x-white.svg} $out/share/themes/Win98Dark/gtk-4.0/close-x-white.svg
    cat >"$out/share/themes/Win98Dark/gtk-3.0/gtk.css" <<'WIN98_GTK3_CSS'
    ${renderCss (builtins.readFile ../../themes/win98-dark/gtk-3.0/gtk.css)}
    WIN98_GTK3_CSS
    cat >"$out/share/themes/Win98Dark/gtk-4.0/gtk.css" <<'WIN98_GTK4_CSS'
    ${renderCss (builtins.readFile ../../themes/win98-dark/gtk-4.0/gtk.css)}
    WIN98_GTK4_CSS
  '';

  # Исходники Chicago95 тянем напрямую с codeload (как и nixpkgs-инпут),
  # чтобы не зависеть от наличия pkgs.chicago95 в выбранной ветке nixpkgs.
  chicago95Src = pkgs.fetchzip {
    url = "https://codeload.github.com/grassmunk/Chicago95/tar.gz/refs/tags/v3.0.1";
    hash = "sha256-EHcDIct2VeTsjbQWnKB2kwSFNb97dxuydAu+i/VquBA=";
  };

  # Пиксельные курсоры из Chicago95 (в самом пакете они не ставятся).
  # В теге v3.0.1 папка называется с пробелами, поэтому берём по маске.
  # Имя Chicago95-Cursors, чтобы не пересекаться с иконками Chicago95.
  win98Cursors = pkgs.runCommand "chicago95-cursors" { } ''
    mkdir -p $out/share/icons
    cp -r "${chicago95Src}"/Cursors/*Hourglass* $out/share/icons/Chicago95-Cursors
  '';

  # Иконки Windows 98 (Chicago95) без пересборки и пикселизации:
  # оригинальный набор как есть, плюс фолбэк на Adwaita/hicolor для
  # иконок, которых в Chicago95 нет.
  win98Icons = pkgs.runCommand "win98-icons" {
    nativeBuildInputs = [ pkgs.gtk3 ];
  } ''
    mkdir -p "$out/share/icons"
    cp -r "${chicago95Src}/Icons/Chicago95" "$out/share/icons/Chicago95"
    chmod -R u+w "$out/share/icons/Chicago95"
    rm -f "$out/share/icons/Chicago95/icon-theme.cache"
    printf "\nInherits=Adwaita,hicolor\n" >> "$out/share/icons/Chicago95/index.theme"
    gtk-update-icon-cache -f -t "$out/share/icons/Chicago95" >/dev/null 2>&1 || true
  '';

  # Тёмная схема GtkSourceView для Mousepad: серый фон, белые буквы.
  mousepadScheme = ''
    <?xml version="1.0" encoding="UTF-8"?>
    <style-scheme id="win98-dark" name="Win98 Dark" version="1.0">
      <author>Win98 config</author>
      <description>Dark gray background with white text</description>
      <style name="text" foreground="#ffffff" background="#242424"/>
      <style name="selection" foreground="#aa0000" background="#ffffff"/>
      <style name="cursor" foreground="#ffffff"/>
      <style name="current-line" background="#2e2e2e"/>
      <style name="line-numbers" foreground="#a0a0a0" background="#1a1a1a"/>
      <style name="bracket-match" foreground="#ffffff" background="#3a3a3a" bold="true"/>
      <style name="search-match" foreground="#ffffff" background="#555555"/>
      <style name="def:comment" foreground="#a0a0a0" italic="true"/>
      <style name="def:keyword" foreground="#ffffff" bold="true"/>
      <style name="def:string" foreground="#ff5555"/>
      <style name="def:number" foreground="#ff5555"/>
      <style name="def:operator" foreground="#ffffff"/>
      <style name="def:identifier" foreground="#ffffff"/>
      <style name="def:type" foreground="#ffffff" bold="true"/>
      <style name="def:function" foreground="#ffffff"/>
      <style name="def:constant" foreground="#ff5555"/>
      <style name="def:preprocessor" foreground="#ff5555"/>
      <style name="def:builtin" foreground="#ffffff"/>
      <style name="def:error" foreground="#aa0000"/>
      <style name="def:warning" foreground="#ff5555"/>
    </style-scheme>
  '';

  # Шаблоны PCManFM («Create New»): те же типы файлов, что в меню dicons.
  pcmanfmTemplates = pkgs.runCommand "pcmanfm-templates" { } ''
    mkdir -p "$out"
    : > "$out/New Text.txt"
    printf '%s\n' '{}' > "$out/New File.json"
    printf '%s\n' '# New document' "" > "$out/New Document.md"
    cat > "$out/New Page.html" <<'HTML'
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <title>New page</title>
    </head>
    <body>
    </body>
    </html>
    HTML
    printf '%s\n' '/* New stylesheet */' > "$out/New Stylesheet.css"
    printf '%s\n' '#!/usr/bin/env bash' "" > "$out/New Script.sh"
    chmod +x "$out/New Script.sh"
    printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==' | base64 -d > "$out/New Image.png"
  '';

  # Генератор анимированных обоев (Perlin noise -> mp4 для mpvpaper).
  perlinWallpaper = pkgs.writeShellScriptBin "perlin-wallpaper" ''
    export PATH="${lib.makeBinPath (with pkgs; [ nodejs ffmpeg ])}:$PATH"
    exec ${pkgs.nodejs}/bin/node ${./perlin-wallpaper.js} "$@"
  '';

  # `/info` — сводка о системе, железе и установленной версии конфига.
  infoCmd = pkgs.writeShellScriptBin "win98-info" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        coreutils
        gnugrep
        gawk
        gnused
        procps
        pciutils
        jq
        niri
        systemd
        util-linux
      ])
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./win98-info.sh} "$@"
  '';

  # Recovery terminal: ExecStopPost of noctalia.service opens foot in the
  # running Niri session when the desktop shell crashes (not on clean
  # stop/restart by the installer or logout).
  shellFallback = pkgs.writeShellScriptBin "win98-shell-fallback" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        foot
        procps
        coreutils
      ])
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./shell-fallback.sh} "$@"
  '';

  # Рабочий стол с иконками ~/Desktop (Geronymos/desktop-icons): GTK3 +
  # gtk-layer-shell, слой BOTTOM с прозрачным фоном поверх обоев Noctalia.
  desktopIcons = pkgs.callPackage ../../pkgs/dicons.nix { };

  # Пакеты, пропущенные установщиком после 10 ошибок (генерируется install.sh).
  skippedPkgs = import ../../hosts/nixos/skip-packages.nix;
  keepPkg =
    p:
    let
      n = p.name or "";
      pn = p.pname or "";
    in
    !(builtins.any (s: s == n || s == pn) skippedPkgs);

  # Firefox userChrome.css тоже собирается из стандарта (цвета/высота
  # заголовка), чтобы окно Firefox было таким же, как GTK-окна.
  firefoxUserChrome = pkgs.writeText "win98-userChrome.css" (
    renderCss (builtins.readFile ./firefox/userChrome.css)
  );

  # Слой стандарта поверх темы: его получают и GTK3, и GTK4/libadwaita.
  # libadwaita игнорирует gtk-theme-name и рисует свои круглые окна/попапы,
  # поэтому здесь жёстко закрепляем квадраты, заголовок 26px, кнопки и close.
  win98StandardCss = ''
    * {
      border-radius: 0px !important;
    }

    window,
    window.csd,
    window.solid-csd,
    window.background,
    .background,
    decoration,
    .csd,
    .ssd {
      background-color: ${std.colors.bg};
      color: ${std.colors.fg};
      border: none;
      outline: none;
      border-radius: 0px !important;
      box-shadow: none !important;
    }

    headerbar,
    .titlebar,
    window.csd > .titlebar,
    window.csd > headerbar,
    window.solid-csd > .titlebar {
      min-height: ${std.tokens.headerbarMinHeight}px;
      padding: ${toString std.metrics.titlebarPaddingY}px 4px;
      background-image: none;
      background-color: ${std.colors.bg3};
      color: ${std.colors.fg};
      border: none;
      border-radius: 0px !important;
      box-shadow: none !important;
    }

    headerbar:backdrop,
    .titlebar:backdrop {
      background-color: ${std.colors.bg2};
    }

    headerbar .title,
    headerbar:backdrop .title,
    .titlebar .title,
    .titlebar:backdrop .title {
      color: ${std.colors.fg};
      font-weight: 400 !important;
      text-align: center;
    }

    headerbar button.titlebutton,
    .titlebar button.titlebutton,
    windowcontrols button,
    windowcontrols > button {
      min-width: ${std.tokens.titleButtonSize}px;
      min-height: ${std.tokens.titleButtonSize}px;
      padding: 0;
      margin: 1px 1px;
      background-image: none;
      background-color: transparent;
      color: ${std.colors.fg};
      border: none;
      border-radius: 0px !important;
      box-shadow: none !important;
      -gtk-icon-shadow: none;
    }

    headerbar button.titlebutton:hover,
    .titlebar button.titlebutton:hover,
    windowcontrols button:hover,
    windowcontrols > button:hover {
      background-color: ${std.colors.bg2};
    }

    headerbar button.titlebutton:active,
    .titlebar button.titlebutton:active,
    windowcontrols button:active,
    windowcontrols > button:active {
      background-color: ${std.colors.bg};
    }

    /* Как в foot: буквальный строчный x, не жирный, заливка только при наведении. */
    headerbar button.titlebutton.close,
    .titlebar button.titlebutton.close,
    windowcontrols button.close,
    windowcontrols > button.close {
      background-color: transparent;
      background-image: url("file://${../../themes/win98-dark/close-x-red.svg}");
      background-repeat: no-repeat;
      background-position: center;
      background-size: 14px 14px;
      color: ${std.colors.red2};
    }

    headerbar button.titlebutton.close image,
    .titlebar button.titlebutton.close image,
    windowcontrols button.close image,
    windowcontrols > button.close image {
      opacity: 0;
    }

    headerbar button.titlebutton.close:hover,
    .titlebar button.titlebutton.close:hover,
    windowcontrols button.close:hover,
    windowcontrols > button.close:hover {
      background-color: ${std.colors.close};
      background-image: url("file://${../../themes/win98-dark/close-x-white.svg}");
      color: ${std.colors.fg};
    }

    popover,
    popover.background,
    popover > contents,
    popover.background > contents,
    popover.menu,
    popover.menu > contents,
    menu,
    .menu,
    .context-menu,
    tooltip,
    entry,
    button,
    switch,
    scale,
    progressbar,
    scrollbar,
    scrollbar slider,
    .card,
    .osd,
    toast,
    window.dialog,
    window.dialog.message {
      border-radius: 0px !important;
      box-shadow: none !important;
    }
  '';

  # VSCodium: Linux-workbench в CSS жёстко ставит system-ui первым шрифтом,
  # поэтому один editor.fontFamily не спасает UI. Дописываем свой CSS в
  # собранный workbench: весь интерфейс на Monocraft + заголовок/кнопки в
  # стиле foot (серый, заголовок не жирный, close — буквальный строчный x).
  # Кнопки из DOM рисуются при window.controlsStyle = "custom" (см. settings).
  vscodiumWin98 = pkgs.vscodium.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      for css in "$out"/lib/*/resources/app/out/vs/workbench/workbench*.css; do
        [ -f "$css" ] || continue
        cat >> "$css" <<'VSC_WIN98_CSS'

/* Win98/foot: весь UI на Monocraft, заголовок и кнопки как у foot. */
.monaco-workbench,
.monaco-workbench.linux,
.monaco-workbench.windows {
  font-family: "Monocraft", monospace !important;
}
.monaco-workbench .part.titlebar {
  background-color: #242424 !important;
  color: #ffffff !important;
  border: none !important;
  box-shadow: none !important;
}
.monaco-workbench .part.titlebar.inactive {
  background-color: #1a1a1a !important;
  color: #a0a0a0 !important;
}
.monaco-workbench .part.titlebar .window-title {
  font-family: "Monocraft", monospace !important;
  font-weight: 400 !important;
  color: #ffffff !important;
}
.monaco-workbench .part.titlebar.inactive .window-title {
  color: #a0a0a0 !important;
}
.monaco-workbench .part.titlebar .window-controls-container {
  width: auto !important;
  flex: 0 0 auto !important;
  align-items: center !important;
  padding-right: 2px !important;
}
.monaco-workbench .part.titlebar .window-controls-container > .window-icon {
  width: 20px !important;
  height: 20px !important;
  margin: 1px 1px !important;
  display: flex !important;
  align-items: center !important;
  justify-content: center !important;
  background-color: transparent !important;
  border: none !important;
  box-shadow: none !important;
  color: #ffffff !important;
  font-size: 13px !important;
  font-weight: 400 !important;
  line-height: 20px !important;
}
.monaco-workbench .part.titlebar .window-controls-container > .window-icon:hover {
  background-color: #1a1a1a !important;
}
.monaco-workbench .part.titlebar .window-controls-container > .window-icon.window-close {
  color: #ff5555 !important;
}
.monaco-workbench .part.titlebar .window-controls-container > .window-icon.window-close::before {
  content: "x" !important;
  font-family: "Monocraft", monospace !important;
  font-size: 15px !important;
  font-weight: 400 !important;
  line-height: 1 !important;
}
.monaco-workbench .part.titlebar .window-controls-container > .window-icon.window-close:hover {
  background-color: #7a0d0d !important;
  color: #ffffff !important;
}
VSC_WIN98_CSS
      done
    '';
  });
in
{
  imports = [ ./niri.nix ];

  home.username = "eblan";
  home.homeDirectory = "/home/eblan";
  home.stateVersion = "26.11";

  programs.home-manager.enable = true;

  home.packages = lib.filter keepPkg (with pkgs; [
    git
    starship
    fastfetch
    btop
    htop
    jq
    ripgrep
    fd
    fzf
    wget
    unzip
    opencode
    pavucontrol
    polkit_gnome
    papirus-icon-theme
    # Фолбэк для иконок, которых нет в Chicago95.
    adwaita-icon-theme
    # Аутентичные иконки Windows 98 (папки, «Мой компьютер», корзина, файлы).
    win98Icons
    perlinWallpaper
    infoCmd
    shellFallback
    desktopIcons
    brightnessctl
    playerctl
    # Файловый менеджер в стиле Проводника 98 и просмотрщики для рабочего стола.
    pcmanfm
    mousepad
    imv
  ]);

  home.sessionVariables = {
    EDITOR = "nano";
    BROWSER = "firefox";
    TERMINAL = "foot";
  };

  # --- git ------------------------------------------------------------------
  programs.git = {
    enable = true;
    settings = {
      user = {
        name = "eblan";
        email = "eblan@nixos";
      };
      init.defaultBranch = "main";
    };
  };

  # --- shell ----------------------------------------------------------------
  programs.bash = {
    enable = true;
    shellAliases = {
      rollback = "sudo nixos-rebuild switch --rollback";
      ll = "ls -alF";
      grep = "grep --color=auto";
    };
    initExtra = ''
      if [ "''${WIN98_RECOVERY:-0}" = "1" ]; then
        printf '\n  Noctalia shell crashed - recovery terminal in Niri session.\n'
        printf '  Last log lines (journalctl --user -u noctalia -b):\n\n'
        journalctl --user -u noctalia -n 12 --no-pager 2>/dev/null | sed 's/^/  /'
        printf '\n  After fixing: rebuild  (or systemctl --user start noctalia)\n\n'
        unset WIN98_RECOVERY
      fi
      _nixos_host() {
        local host
        if systemd-detect-virt --quiet 2>/dev/null; then host=vm; else host=nixos; fi
        # Маркер ставит install.sh при EXTRAS=1. Без него rebuild вернул бы
        # профиль без Steam/Discord/PineconeMC/LuaTools/VSCord.
        [ -f "$HOME/.config/nixos-config/extras" ] && host="$host-extras"
        echo "$host"
      }
      rebuild() {
        sudo nixos-rebuild switch --flake "$HOME/nixos-config#$(_nixos_host)" || return
        echo "Gotovo: pereklyucheno bez reboota, sessiyu ne trogali."
        systemctl --user restart dicons.service >/dev/null 2>&1 || true
      }
      boot() { sudo nixos-rebuild boot --flake "$HOME/nixos-config#$(_nixos_host)"; }
      relogin() { loginctl terminate-user "$USER"; }
      # Сводка о системе и версии установленного конфига (см. win98-info).
      function /info { win98-info "$@"; }
    '';
  };

  programs.starship.enable = true;

  # --- терминал: foot -------------------------------------------------------
  # Лёгкий Wayland-нативный терминал без GPU/OpenGL: идеально для VM и
  # слабого железа (kitty тянул Python + OpenGL). Настраивается целиком здесь.
  programs.foot = {
    enable = true;
    settings = {
      main = {
        font = "${std.font}:size=${toString std.fontSize}";
        dpi-aware = "no";
        pad = "10x10";
        initial-color-theme = "dark";
        # Выделение сразу копирует в системный буфер (как в Windows).
        selection-target = "clipboard";
        resize-delay-ms = "50";
        # Один поток рендера: меньше памяти и нагрузки на слабом CPU.
        workers = "1";
        # Жирный текст берёт яркие цвета из палитры — контрастнее на тёмном фоне.
        bold-text-in-bright = "palette-based";
      };

      scrollback = {
        lines = "4000";
        multiplier = "3.0";
      };

      cursor = {
        style = "block";
        blink = "no";
        unfocused-style = "hollow";
      };

      mouse = {
        hide-when-typing = "yes";
        alternate-scroll-mode = "yes";
      };

      bell = {
        system = "no";
        urgent = "yes";
        notify = "no";
        visual = "no";
      };

      security = {
        # OSC52 — копирование в буфер даже изнутри SSH/OpenCode.
        osc52 = "enabled";
      };

      # Тёмная палитра Win98/DOS: фон как у окон (#101010), но ANSI-цвета
      # живые — иначе промпт, ls, git и ошибки выглядят серо-белой кашей.
      colors-dark = {
        alpha = "1.0";
        background = "101010";
        foreground = "f0f0f0";
        cursor = "101010 ffffff";
        selection-foreground = "101010";
        selection-background = "ffd75f";
        regular0 = "2a2a2a";
        regular1 = "d64545";
        regular2 = "4fae5a";
        regular3 = "d6a52e";
        regular4 = "4f8fd6";
        regular5 = "b06ad6";
        regular6 = "3fb0b0";
        regular7 = "c8c8c8";
        bright0 = "6e6e6e";
        bright1 = "ff6b6b";
        bright2 = "7ee787";
        bright3 = "ffd75f";
        bright4 = "7ab8ff";
        bright5 = "e39ff6";
        bright6 = "6be5e5";
        bright7 = "ffffff";
        scrollback-indicator = "101010 ffd75f";
        search-box-no-match = "ffffff aa0000";
        search-box-match = "101010 ffd75f";
        urls = "ffd75f";
        flash = "242424";
        flash-alpha = "0.5";
      };

      # Классическая светлая палитра Win98 — переключается Ctrl+Shift+T.
      colors-light = {
        alpha = "1.0";
        background = "ffffff";
        foreground = "000000";
        cursor = "ffffff 000000";
        selection-foreground = "ffffff";
        selection-background = "000080";
        regular0 = "000000";
        regular1 = "800000";
        regular2 = "008000";
        regular3 = "808000";
        regular4 = "000080";
        regular5 = "800080";
        regular6 = "008080";
        regular7 = "c0c0c0";
        bright0 = "808080";
        bright1 = "ff0000";
        bright2 = "00ff00";
        bright3 = "ffff00";
        bright4 = "0000ff";
        bright5 = "ff00ff";
        bright6 = "00ffff";
        bright7 = "ffffff";
        scrollback-indicator = "ffffff 000080";
        search-box-no-match = "ffffff aa0000";
        search-box-match = "000000 ffff00";
        urls = "000080";
        flash = "c0c0c0";
        flash-alpha = "0.5";
      };

      # Рамка/заголовок по единому стандарту окна (themes/win98-standard.nix):
      # 26 px, тёмно-серый, квадратный; тонкая строчная x у close и
      # квадрат maximize. Текст заголовка рисуется по центру, не жирный.
      # Внешнюю рамку 1px #3a3a3a рисует Niri для всех окон одинаково,
      # поэтому у foot собственная рамка отключена (не двоится).
      csd = {
        preferred = "client";
        size = std.tokens.titlebarHeight;
        font = std.font;
        color = footColor std.colors.bg3;
        button-width = std.tokens.titleButtonOuter;
        button-color = footColor std.colors.fg;
        button-minimize-color = footColor std.colors.bg2;
        button-maximize-color = footColor std.colors.bg2;
        button-close-color = footColor std.colors.close;
        border-width = "0";
        border-color = footColor std.colors.blight;
        hide-when-maximized = "no";
        double-click-to-maximize = "yes";
      };

      key-bindings = {
        clipboard-copy = "Control+Shift+c XF86Copy";
        clipboard-paste = "Control+Shift+v XF86Paste";
        primary-paste = "Shift+Insert";
        search-start = "Control+Shift+r";
        font-increase = "Control+plus Control+equal Control+KP_Add";
        font-decrease = "Control+minus Control+KP_Subtract";
        font-reset = "Control+0 Control+KP_0";
        spawn-terminal = "Control+Shift+n";
        fullscreen = "F11";
        color-theme-toggle = "Control+Shift+t";
        quit = "Control+Shift+q";
        show-urls-launch = "Control+Shift+o";
      };

      mouse-bindings = {
        selection-override-modifiers = "Shift";
        primary-paste = "BTN_MIDDLE";
        scrollback-up-mouse = "BTN_WHEEL_BACK";
        scrollback-down-mouse = "BTN_WHEEL_FORWARD";
        font-increase = "Control+BTN_WHEEL_BACK";
        font-decrease = "Control+BTN_WHEEL_FORWARD";
      };
    };
  };

  # --- внешний вид ----------------------------------------------------------
  gtk = {
    enable = true;
    theme = {
      name = "Win98Dark";
      package = win98Dark;
    };
    # С stateVersion 26.11 home-manager больше не наследует gtk.theme в gtk4,
    # так что задаём обе версии явно. Для GTK4 это ещё и импорт темы в
    # ~/.config/gtk-4.0/gtk.css (libadwaita иначе рисует дефолтную Adwaita).
    gtk3.theme = {
      name = "Win98Dark";
      package = win98Dark;
    };
    gtk4.theme = {
      name = "Win98Dark";
      package = win98Dark;
    };
    iconTheme = {
      # Просто иконки Windows 98: Chicago95 как есть (фолбэк Adwaita/hicolor).
      name = "Chicago95";
      package = win98Icons;
    };
    font = {
      name = std.font;
      size = std.fontSize;
    };
    gtk3.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
      # Все три кнопки справа: свернуть, квадрат (развернуть), крестик.
      gtk-decoration-layout = ":minimize,maximize,close";
    };
    gtk4.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
      gtk-decoration-layout = ":minimize,maximize,close";
    };
    gtk3.extraCss = win98StandardCss;
    gtk4.extraCss = win98StandardCss;
  };

  # Qt-приложения (Throne) тоже берут GTK-тему и пиксельный шрифт.
  qt = {
    enable = true;
    platformTheme.name = "gtk3";
  };

  # dconf нужен, чтобы gsettings (в т.ч. тема иконок для Noctalia) обновились.
  dconf.enable = true;
  dconf.settings = {
    "org/gnome/desktop/interface" = {
      icon-theme = "Chicago95";
    };
    # Mousepad: тёмная схема GtkSourceView + пиксельный шрифт.
    "org/xfce/mousepad/preferences/view" = {
      color-scheme = "win98-dark";
      use-default-monospace-font = false;
      font-name = "${std.font} ${toString std.fontSize}";
    };
  };

  # Схема GtkSourceView для Mousepad (GTK3/GTK4) и шаблоны для PCManFM.
  xdg.dataFile."gtksourceview-4/styles/win98-dark.xml".text = mousepadScheme;
  xdg.dataFile."gtksourceview-3.0/styles/win98-dark.xml".text = mousepadScheme;
  xdg.dataFile."gtksourceview-5/styles/win98-dark.xml".text = mousepadScheme;
  home.file."Templates/New Text.txt".source = "${pcmanfmTemplates}/New Text.txt";
  home.file."Templates/New Image.png".source = "${pcmanfmTemplates}/New Image.png";
  home.file."Templates/New Document.md".source = "${pcmanfmTemplates}/New Document.md";
  home.file."Templates/New File.json".source = "${pcmanfmTemplates}/New File.json";
  home.file."Templates/New Page.html".source = "${pcmanfmTemplates}/New Page.html";
  home.file."Templates/New Stylesheet.css".source = "${pcmanfmTemplates}/New Stylesheet.css";
  home.file."Templates/New Script.sh".source = "${pcmanfmTemplates}/New Script.sh";

  # Noctalia: тёмная тема, квадратные углы, панель снизу как в Win98.
  # Пользовательские настройки из GUI пишутся в ~/.local/state/noctalia
  # и перекрывают этот файл.
  xdg.configFile."noctalia/config.toml".text = ''
    [shell]
    corner_radius_scale = 0.0
    font_family = "Monocraft"
    panel_anchor_bar = "main"
    telemetry_enabled = false

    # Без анимаций и теней: мгновенные панели, меньше работы GPU/CPU
    # (особенно на VM и слабом железе), и это ближе к Win98.
    [shell.animation]
    enabled = false

    [shell.shadow]
    alpha = 0.0

    [shell.launcher]
    # Не ходить в сеть за курсами валют при открытии лаунчера.
    fetch_exchange_rates = false

    [shell.panel]
    open_near_click_launcher = true
    open_near_click_control_center = false
    # центр управления — слева, как меню «Пуск»/поиск в Windows
    control_center_placement = "attached"
    control_center_position = "bottom_left"
    transparency_mode = "solid"
    borders = true
    border_color = "#333333"
    border_width = 1.0

    [theme]
    mode = "dark"
    source = "custom"
    custom_palette = "Win98"
    pure_black_dark = false

    # Не тянуть список community-шаблонов с api.noctalia.dev.
    [theme.templates]
    enable_builtin_templates = true
    enable_community_templates = false

    # Обои — сплошной чёрный (анимированные Perlin-обои отключены).
    [wallpaper]
    enabled = true
    fill_mode = "crop"
    fill_color = "#000000"
    transition_on_startup = false

    [wallpaper.default]
    path = "color:#000000"

    [bar.main]
    position = "bottom"
    thickness = 48
    background_opacity = 1.0
    compositor_blur = false
    radius = 0
    margin_ends = 0
    margin_edge = 0
    padding = 4
    widget_spacing = 4
    scale = 1.0
    font_scale = 1.0
    shadow = false
    auto_hide = false
    reserve_space = true
    capsule = true
    capsule_fill = "surface_container"
    capsule_radius = 0.0
    capsule_border = "#333333"
    capsule_border_width = 0.0
    start = ["taskbar"]
    center = []
    end = ["tray", "volume", "network", "battery", "clock"]

    # Виджеты Noctalia на рабочем столе не нужны: остаются обои и таскбар.
    [desktop_widgets]
    enabled = false

    # Сбор CPU/RAM/сети/GPU/диска каждые 2-10 секунд нам не нужен — виджетов
    # системного монитора нет. Отключаем фоновый опрос целиком.
    [system.monitor]
    enabled = false

    # Caps/Num/Scroll Lock не опрашиваем (виджета/индикатора нет).
    [osd.kinds]
    lock_keys = false

    # Визуализатор звука в центре управления не рисуем.
    [control_center.media]
    show_visualizer = false

    # Локскрин без анимаций и блюра.
    [lockscreen]
    transition = []
    blurred_desktop = false
    blur_intensity = 0.0

    # Кнопки окон: только иконки, название всплывает при наводке.
    # Закреплённые ярлыки — в нижнем таскбаре (Win98), отдельный док не нужен.
    [widget.taskbar]
    pinned = ["pcmanfm", "firefox", "codium", "foot", "spotify"]
    show_window_title = false
    item_spacing = 14
    # 1.0 — без дробного масштабирования: иконки не мылятся, тема уже
    # содержит все нужные размеры (16..64).
    icon_scale = 1.0
    show_active_indicator = true
    color = "#c0c0c0"

    # Правая часть бара — белая, чтобы читалась на серой полосе.
    [widget.tray]
    color = "#ffffff"

    [widget.volume]
    color = "#ffffff"

    [widget.network]
    color = "#ffffff"

    [widget.battery]
    color = "#ffffff"

    [widget.clock]
    color = "#ffffff"
  '';

  # Палитра Noctalia: только чёрный, белый, серый, красный.
  xdg.configFile."noctalia/palettes/Win98.json".source = ./noctalia-palette.json;

  # Spotify со Spicetify (пропатченный клиент через home-manager).
  # Своя тема Win98: верхняя полоса серая (Spotify красит её в цвет страницы,
  # из-за чего заголовок был синим), всё квадратное, палитра — ч/б/серый/красный.
  # Весь UI на Monocraft (spicetify/user.css), белая CEF-полоса заголовка
  # убрана LD_PRELOAD-шимом cef_noframe (modules/packages.nix).
  programs.spicetify = {
    enable = true;
    # CEF/Spotify под Niri: явно X11 (XWayland), как VSCodium. На нативном
    # Wayland окно рисует свои CSD со скруглениями и синей рамкой, а на X11
    # оно прямоугольное и попадает под общий стиль Niri/Win98.
    wayland = false;

    theme = {
      name = "Win98";
      src = ./spicetify;
    };

    customColorScheme = {
      text = "FFFFFF";
      subtext = "A0A0A0";
      main = "101010";
      sidebar = "101010";
      player = "101010";
      card = "1A1A1A";
      shadow = "000000";
      selected-row = "242424";
      button = "C0C0C0";
      button-active = "FFFFFF";
      button-disabled = "3A3A3A";
      tab-active = "FFFFFF";
      notification = "1A1A1A";
      notification-error = "AA0000";
      misc = "101010";
    };
  };

  # VSCodium: сюда перенесён рабочий settings.json (Monocraft, тёмные цвета,
  # подсветка Lua и т.д.). mutableUserSettings — чтобы можно было править из GUI.
  programs.vscodium = {
    enable = true;
    package = vscodiumWin98;
    # Каталог расширений остаётся изменяемым, чтобы рядом с declarative-расширениями
    # (VSCord из extras) лежала и наша встроенная тема.
    mutableExtensionsDir = true;
    profiles.default = {
      userSettings = ./vscodium-settings.json;
      mutableUserSettings = true;
    };
  };

  # Тема VSCodium "Win98 X" (палитра расширения Xscriptor X) лежит прямо в конфиге,
  # поэтому само расширение Xscriptor Themes больше не нужно. home.file кладёт
  # распакованное расширение в каталог расширений VSCodium (~/.vscode-oss/extensions).
  home.file.".vscode-oss/extensions/win98-x-theme".source = ./vscode-theme;

  # Firefox: системный заголовок (квадратный), userChrome убирает скругления,
  # меню серые, тулбар чёрный.
  programs.firefox = {
    enable = true;

    # Расширения из моего профиля. Ставим политикой Firefox (ExtensionSettings):
    # при первом запуске они скачиваются с addons.mozilla.org и включаются.
    # normal_installed — можно потом отключить/удалить вручную.
    policies.ExtensionSettings = {
      "uBlock0@raymondhill.net" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/ublock-origin/latest.xpi";
      };
      "addon@darkreader.org" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/darkreader/latest.xpi";
      };
      "{762f9885-5a13-4abd-9c77-433dcd38b8fd}" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/return-youtube-dislikes/latest.xpi";
      };
      "{0d7cafdd-501c-49ca-8ebb-e3341caaa55e}" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/youtube-nonstop/latest.xpi";
      };
      "jid1-93WyvpgvxzGATw@jetpack" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/to-google-translate/latest.xpi";
      };
      "{036a55b4-5e72-4d05-a06c-cba2dfcc134a}" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/traduzir-paginas-web/latest.xpi";
      };
      "{c2c003ee-bd69-42a2-b0e9-6f34222cb046}" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/auto-tab-discard/latest.xpi";
      };
      "frankerfacez@frankerfacez.com" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/frankerfacez/latest.xpi";
      };
      "ModPortalRadar@github.com" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/mod-portal-radar/latest.xpi";
      };
      "ai-channel-blocker@aiblock.extension" = {
        installation_mode = "normal_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/ai-channel-blocker-for-youtube/latest.xpi";
      };
    };

    profiles.default = {
      userChrome = firefoxUserChrome;
      userContent = ./firefox/userContent.css;
      settings = {
        "ui.systemUsesDarkTheme" = 1;
        "browser.theme.content-theme" = 0;
        "browser.theme.toolbar-theme" = 0;
        "browser.tabs.inTitlebar" = 0;
        # Без QUIC/HTTP3: YouTube пойдёт по TCP 443, где zapret обходит DPI.
        "network.http.http3.enable" = false;
        # Слабое железо: меньше процессов контента и реже запись сессии на диск.
        "dom.ipc.processCount" = 4;
        "browser.sessionstore.interval" = 60000;
      };
    };
  };

  home.pointerCursor = {
    enable = true;
    name = "Chicago95-Cursors";
    package = win98Cursors;
    size = 24;
    gtk.enable = true;
  };

  # Стандартные папки пользователя, в первую очередь ~/Desktop.
  xdg.userDirs.enable = true;
  # Не делать .bak при обновлении этих файлов: иначе старый .bak от прошлого
  # переключения блокирует активацию home-manager ("would be clobbered").
  xdg.configFile."user-dirs.dirs".force = true;
  xdg.configFile."user-dirs.conf".force = true;

  # Общий с Windows NTFS-том (D:) установщик монтирует в /mnt/d.
  # Ярлык в PCManFM/GTK-диалогах; если раздела нет — просто нерабочий пункт.
  xdg.configFile."gtk-3.0/bookmarks".text = ''
    file:///mnt/d D:
  '';

  # Noctalia и dicons — systemd user services, а не spawn-at-startup:
  # при падении systemd перезапускает их через 2 секунды, а логи пишутся
  # в journal (journalctl --user -u noctalia / -u dicons).
  systemd.user.services.noctalia = {
    Unit = {
      Description = "Noctalia Wayland desktop shell";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
    };
    Service = {
      ExecStart = "${pkgs.noctalia}/bin/noctalia";
      # If Noctalia crashes, open a recovery foot terminal in the Niri
      # session (the script ignores clean stops/restarts).
      ExecStopPost = "${shellFallback}/bin/win98-shell-fallback";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # dicons — прозрачный слой BOTTOM поверх обоев Noctalia: иконки ~/Desktop
  # (без серого фона и без XWayland-окна). Файловик — PCManFM.
  systemd.user.services.dicons = {
    Unit = {
      Description = "Desktop icons for ~/Desktop (dicons)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
    };
    Service = {
      # На случай, если старый Caja desktop ещё жив в текущей сессии.
      ExecStartPre = "-${pkgs.procps}/bin/pkill -f '/bin/caja --desktop'";
      ExecStart = "${desktopIcons}/bin/dicons";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "inode/directory" = "pcmanfm.desktop";
      "text/plain" = "mousepad.desktop";
      "image/png" = "imv.desktop";
      "image/jpeg" = "imv.desktop";
      "image/gif" = "imv.desktop";
      "image/webp" = "imv.desktop";
      "image/svg+xml" = "imv.desktop";
      "text/html" = "firefox.desktop";
      "x-scheme-handler/http" = "firefox.desktop";
      "x-scheme-handler/https" = "firefox.desktop";
      "application/pdf" = "firefox.desktop";
    };
  };
}
