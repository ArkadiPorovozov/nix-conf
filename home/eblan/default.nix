{
  config,
  pkgs,
  lib,
  nixosConfig ? null,
  ...
}:
let
  # Единый стандарт окна (цвета, высота заголовка, шрифт). Из него собираются
  # GTK-тема, Firefox, xfce4-terminal и Niri — см. themes/win98-standard.nix.
  std = import ../../themes/win98-standard.nix;

  # Профиль 2-3 ГБ RAM включается установщиком в hosts/nixos/local.nix.
  lowMemory = nixosConfig != null && nixosConfig.my.lowMemory.enable;

  # Подстановка {{токенов}} в CSS-шаблоны.
  renderCss =
    text:
    lib.replaceStrings (
      map (k: "{{${k}}}") (builtins.attrNames std.tokens)
    ) (map (k: toString std.tokens.${k}) (builtins.attrNames std.tokens)) text;

  # Тёмная Win98-тема: CSS-шаблоны из ./themes/win98-dark собираются
  # со значениями стандарта и кладутся в share/themes/Win98Dark.
  win98Dark = pkgs.runCommand "win98-dark-theme" { } ''
    mkdir -p $out/share/themes/Win98Dark/gtk-3.0 $out/share/themes/Win98Dark/gtk-4.0
    cp ${../../themes/win98-dark/index.theme} $out/share/themes/Win98Dark/index.theme
    cp ${../../themes/win98-dark/close-x-red.svg} $out/share/themes/Win98Dark/gtk-3.0/close-x-red.svg
    cp ${../../themes/win98-dark/close-x-white.svg} $out/share/themes/Win98Dark/gtk-3.0/close-x-white.svg
    cp ${../../themes/win98-dark/check-dark.svg} $out/share/themes/Win98Dark/gtk-3.0/check-dark.svg
    cp ${../../themes/win98-dark/close-x-red.svg} $out/share/themes/Win98Dark/gtk-4.0/close-x-red.svg
    cp ${../../themes/win98-dark/close-x-white.svg} $out/share/themes/Win98Dark/gtk-4.0/close-x-white.svg
    cp ${../../themes/win98-dark/check-dark.svg} $out/share/themes/Win98Dark/gtk-4.0/check-dark.svg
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
    printf '%s\n' '// New script' > "$out/New Script.js"
    printf '%s\n' '-- New script' > "$out/New Script.lua"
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

  # `info_spot` — диагностика Spotify Win98/Spicetify (версия, пути,
  # desktop-файлы, процессы, LD_PRELOAD/cef_noframe и содержимое пакета).
  infoSpotCmd = pkgs.writeShellScriptBin "info_spot" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        coreutils
        gnugrep
        gawk
        gnused
        procps
        jq
        niri
        util-linux
      ])
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./info-spot.sh} "$@"
  '';

  # Recovery terminal: ExecStopPost of noctalia.service opens xfce4-terminal
  # in the running Niri session when the desktop shell crashes (not on clean
  # stop/restart by the installer or logout).
  shellFallback = pkgs.writeShellScriptBin "win98-shell-fallback" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        xfce4-terminal
        procps
        coreutils
      ])
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./shell-fallback.sh} "$@"
  '';

  # Рабочий стол с иконками ~/Desktop (Geronymos/desktop-icons): GTK3 +
  # gtk-layer-shell, слой BOTTOM с прозрачным фоном поверх обоев Noctalia.
  desktopIcons = pkgs.callPackage ../../pkgs/dicons.nix {
    inherit perlinWallpaper;
    noctalia = pkgs.noctalia;
  };

  # Всплывающий Win98-переключатель рабочих столов у правого края: GTK3 +
  # gtk-layer-shell, читает Niri IPC EventStream. Показывается на ~1.8 с при
  # смене стола: номера всех столов, окна — только у занятых столов.
  workspaceSwitcher = pkgs.callPackage ../../pkgs/wswitcher.nix { };

  # Закрепление окна поверх остальных (floating) и на всех рабочих столах:
  # демон читает Niri IPC EventStream и переносит закреплённые окна на
  # активный стол своего монитора (Mod+P — toggle).
  windowPin = pkgs.callPackage ../../pkgs/winpin.nix { };

  # Запоминание размеров окон Niri по app_id и восстановление при открытии:
  # демон слушает Niri IPC EventStream, хранит размеры в
  # ~/.local/state/win98-winsize.state (переживает закрытие приложений и ребут).
  windowSize = pkgs.callPackage ../../pkgs/winsize.nix { };

  # Игры из Steam всегда открываются на рабочем столе "2": демон слушает
  # Niri IPC EventStream, находит игровые окна по окружению Steam в /proc
  # и переносит их на стол "2" (MoveWindowToWorkspace).
  steamWorkspace = pkgs.callPackage ../../pkgs/steamws.nix { };

  # Лок 60 Гц для монитора и виртуальных выходов (аналог выбора 60 Гц в
  # панели NVIDIA, но для Wayland/Niri): Niri выбирает предпочтительный режим
  # (~74.9 Гц), скрипт переключает на 60 Гц с тем же разрешением и следит,
  # чтобы режим не вернулся после переподключения.
  display60 = pkgs.writeShellScriptBin "win98-display60" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [
        niri
        nodejs
      ])
    }:$PATH"
    exec ${pkgs.nodejs}/bin/node ${./win98-display60.js} "$@"
  '';

  # OpenCode 2.6.6 (официальный Linux-релиз): в закреплённом nixpkgs 2.3.0,
  # а база чатов с Windows использует новую схему 2.6.6.
  opencodeBin = pkgs.callPackage ../../pkgs/opencode-bin.nix { };

  # OpenCode: обёртка подхватывает API-ключи, перенесённые с Windows в
  # ~/.config/opencode/env.sh (в git не попадают). Работает и из терминала,
  # и при запуске из лаунчера Noctalia. Перед каждым запуском при закрытом
  # OpenCode быстро чиним in-flight состояние (--quick): после аварийного
  # закрытия/падения иначе остаются busy-сессии и running-инструменты, и TUI
  # навсегда показывает «думает». Полная починка путей/вкладок остаётся в
  # activation при rebuild.
  opencodeWithEnv = pkgs.writeShellScriptBin "opencode" ''
    if [ -f "$HOME/.config/opencode/env.sh" ]; then
      set -a
      . "$HOME/.config/opencode/env.sh"
      set +a
    fi
    # База/состояние OpenCode должны жить на локальном ext4: SQLite WAL на
    # NTFS/FUSE (D:) периодически подвисает, из-за чего чаты «думают» вечно.
    # Если остались старые ссылки на /mnt/d/opencode — переносим данные
    # обратно на локальный диск при закрытом OpenCode (копия на D: остаётся
    # резервом). Сами ссылки на D: больше не создаём.
    oc_data="$HOME/.local/share/opencode"
    oc_state="$HOME/.local/state/opencode"
    if [ -L "$oc_data" ] || [ -L "$oc_state" ]; then
      if ! ${pkgs.procps}/bin/pgrep -u "$(${pkgs.coreutils}/bin/id -u)" -f 'libexec/opencode' >/dev/null 2>&1; then
        printf 'OpenCode: переношу данные с D: (NTFS/FUSE) на локальный диск...\n' >&2
        ${pkgs.bash}/bin/bash ${../../move-opencode-to-local.sh} --quiet \
          || printf 'OpenCode: не удалось перенести данные с D: на локальный диск, продолжаю как есть.\n' >&2
      fi
    fi
    # Не отдаём OpenCode висячую ссылку: вместо непонятного ENOENT показываем
    # причину. Если D: не смонтирован, данные на диске не трогаем.
    if { [ -L "$oc_data" ] && [ ! -d "$oc_data" ]; } \
       || { [ -L "$oc_state" ] && [ ! -d "$oc_state" ]; }; then
      printf 'OpenCode: ссылка на данные ведёт в пустоту (D: не смонтирован?).\n' >&2
      printf 'OpenCode: проверь: sudo systemctl status mnt-d.mount && sudo mount /mnt/d\n' >&2
      exit 1
    fi
    if { [ -L "$oc_data" ] && [ ! -w "$oc_data" ]; } \
       || { [ -L "$oc_state" ] && [ ! -w "$oc_state" ]; }; then
      printf 'OpenCode: каталог данных на D: недоступен для записи — проверь D: (пункт 2 в установщике).\n' >&2
      exit 1
    fi
    if ! ${pkgs.procps}/bin/pgrep -u "$(${pkgs.coreutils}/bin/id -u)" -f 'libexec/opencode' >/dev/null 2>&1; then
      ${pkgs.nodejs}/bin/node ${../../opencode-state-fix.js} --quiet --quick \
        "$HOME/.local/share/opencode/opencode.db" "$oc_state" "/mnt/d" \
        >/dev/null 2>&1 || true
    fi
    exec ${opencodeBin}/bin/opencode "$@"
  '';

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
      animation: none !important;
      transition: none !important;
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

    /* Слой иконок рабочего стола (dicons) должен быть полностью прозрачным:
       иначе окно слоя закрашивает обои сплошным фоном темы. */
    #win98-desktop-window,
    #win98-desktop-window.background,
    #win98-desktop-window overlay,
    #win98-desktop-canvas {
      background-color: transparent !important;
      background-image: none !important;
      border: none !important;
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

    /* Win98: буквальный строчный x, не жирный, заливка только при наведении. */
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
  # стиле Win98 (серый, заголовок не жирный, close — буквальный строчный x).
  # Кнопки из DOM рисуются при window.controlsStyle = "custom" (см. settings).
  vscodiumWin98 = pkgs.vscodium.overrideAttrs (old: {
    # Для пересчёта checksums в product.json (MD5 base64 без '=').
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
      pkgs.jq
      pkgs.openssl
    ];
    postInstall = (old.postInstall or "") + ''
      for css in "$out"/lib/*/resources/app/out/vs/workbench/workbench*.css; do
        [ -f "$css" ] || continue
        cat >> "$css" <<'VSC_WIN98_CSS'

/* Win98: весь UI на Monocraft, заголовок и кнопки по единому стандарту. */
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

      # Мы дописываем CSS в workbench, поэтому штатные checksums VSCodium
      # перестают совпадать и редактор показывает «Your Code installation
      # appears to be corrupt» (жёлтое предупреждение). Пересчитываем их в
      # product.json тем же способом, что и расширение Fix VSCode Checksums.
      for appDir in "$out"/lib/*/resources/app; do
        [ -f "$appDir/product.json" ] || continue
        checksumKeys="$(${pkgs.jq}/bin/jq -r '.checksums // {} | keys[]' "$appDir/product.json")"
        [ -n "$checksumKeys" ] || continue
        while IFS= read -r rel; do
          [ -n "$rel" ] || continue
          file="$appDir/out/$rel"
          [ -f "$file" ] || continue
          sum="$(${pkgs.openssl}/bin/openssl dgst -md5 -binary "$file" \
            | ${pkgs.coreutils}/bin/base64 -w0 | ${pkgs.gnused}/bin/sed 's/=*$//')"
          tmpJson="$(mktemp)"
          ${pkgs.jq}/bin/jq --arg key "$rel" --arg sum "$sum" \
            '.checksums[$key] = $sum' "$appDir/product.json" > "$tmpJson"
          mv "$tmpJson" "$appDir/product.json"
        done <<< "$checksumKeys"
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
    opencodeWithEnv
    pavucontrol
    polkit_gnome
    papirus-icon-theme
    # Фолбэк для иконок, которых нет в Chicago95.
    adwaita-icon-theme
    # Аутентичные иконки Windows 98 (папки, «Мой компьютер», корзина, файлы).
    win98Icons
    perlinWallpaper
    infoCmd
    infoSpotCmd
    shellFallback
    desktopIcons
    workspaceSwitcher
    windowPin
    windowSize
    steamWorkspace
    display60
    brightnessctl
    playerctl
    # Терминал и файловый менеджер в стиле Проводника 98 и просмотрщики.
    xfce4-terminal
    pcmanfm
    mousepad
    imv
  ]);

  home.sessionVariables = {
    EDITOR = "nano";
    BROWSER = "firefox";
    TERMINAL = "xfce4-terminal";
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
        echo "Gotovo: pereklyucheno bez reboota, sessiyu ne trogali (novye binarniki — posle relogin)."
      }
      boot() { sudo nixos-rebuild boot --flake "$HOME/nixos-config#$(_nixos_host)"; }
      relogin() { loginctl terminate-user "$USER"; }
      # Сводка о системе и версии установленного конфига (см. win98-info).
      function /info { win98-info "$@"; }
    '';
  };

  programs.starship.enable = true;

  # --- терминал: xfce4-terminal ---------------------------------------------
  # Настройки xfce4-terminal 1.2+ хранятся в Xfconf (канал xfce4-terminal).
  # Файл читается до запуска xfconfd, поэтому параметры применяются сразу.
  xdg.configFile."xfce4/xfconf/xfce-perchannel-xml/xfce4-terminal.xml" = {
    force = true;
    text = ''
      <?xml version="1.0" encoding="UTF-8"?>
      <channel name="xfce4-terminal" version="1.0">
        <!-- Имена свойств — это GObject-свойства TerminalPreferences. -->
        <property name="background-mode" type="string" value="TERMINAL_BACKGROUND_SOLID"/>
        <property name="color-use-theme" type="bool" value="false"/>
        <property name="color-foreground" type="string" value="#f0f0f0"/>
        <property name="color-background" type="string" value="#101010"/>
        <property name="color-cursor-foreground" type="string" value="#101010"/>
        <property name="color-cursor" type="string" value="#ffffff"/>
        <property name="color-cursor-use-default" type="bool" value="false"/>
        <property name="color-selection" type="string" value="#101010"/>
        <property name="color-selection-background" type="string" value="#ffd75f"/>
        <property name="color-selection-use-default" type="bool" value="false"/>
        <property name="color-bold-is-bright" type="bool" value="true"/>
        <property name="color-palette" type="string" value="#2a2a2a;#d64545;#4fae5a;#d6a52e;#4f8fd6;#b06ad6;#3fb0b0;#c8c8c8;#6e6e6e;#ff6b6b;#7ee787;#ffd75f;#7ab8ff;#e39ff6;#6be5e5;#ffffff"/>
        <property name="font-name" type="string" value="${std.font} ${toString std.fontSize}"/>
        <property name="font-use-system" type="bool" value="false"/>
        <property name="misc-always-show-tabs" type="bool" value="false"/>
        <property name="misc-confirm-close" type="bool" value="false"/>
        <property name="misc-copy-on-select" type="bool" value="true"/>
        <property name="misc-cursor-blinks" type="bool" value="false"/>
        <property name="misc-cursor-shape" type="string" value="TERMINAL_CURSOR_SHAPE_BLOCK"/>
        <property name="misc-default-geometry" type="string" value="120x36"/>
        <property name="misc-inherit-geometry" type="bool" value="false"/>
        <property name="misc-maximize-default" type="bool" value="false"/>
        <property name="misc-menubar-default" type="bool" value="false"/>
        <property name="misc-show-unsafe-paste-dialog" type="bool" value="false"/>
        <property name="misc-toolbar-default" type="bool" value="false"/>
        <property name="scrolling-bar" type="string" value="TERMINAL_SCROLLBAR_NONE"/>
        <property name="scrolling-lines" type="uint" value="${toString (if lowMemory then 2000 else 4000)}"/>
        <property name="title-initial" type="string" value="Terminal"/>
        <property name="title-mode" type="string" value="TERMINAL_TITLE_REPLACE"/>
      </channel>
    '';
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
      # Win98: без анимаций — мгновенные меню/переключатели и меньше нагрузки.
      gtk-enable-animations = 0;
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
      # GNOME/GTK4-приложения (в т.ч. libadwaita/Noctalia) берут шрифт из
      # dconf, а не только из gtk-font-name в settings.ini.
      font-name = "${std.font} ${toString std.fontSize}";
      document-font-name = "${std.font} ${toString std.fontSize}";
      monospace-font-name = "${std.font} ${toString std.fontSize}";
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
  home.file."Templates/New Script.js".source = "${pcmanfmTemplates}/New Script.js";
  home.file."Templates/New Script.lua".source = "${pcmanfmTemplates}/New Script.lua";
  home.file."Templates/New Script.sh".source = "${pcmanfmTemplates}/New Script.sh";

  # Бандлы OpenCode с NTFS могли привезти файлы без права записи. Без u+w
  # OpenCode не может писать WAL/состояние и зависает; чиним при каждом
  # переключении поколения (это безопасно и для запущенного процесса).
  home.activation.fixOpencodeWriteBits =
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      for dir in "$HOME/.config/opencode" "$HOME/.local/share/opencode" "$HOME/.local/state/opencode"; do
        if [ -L "$dir" ]; then
          target="$(${pkgs.coreutils}/bin/readlink -f "$dir" 2>/dev/null || true)"
          [ -n "$target" ] && dir="$target"
        fi
        if [ -e "$dir" ]; then
          chmod -R u+rwX "$dir" 2>/dev/null || true
        fi
      done
    '';

  # OpenCode: при каждом обновлении/rebuild автоматически чиним конфиг
  # (foreground-компактизация без хвоста, лимиты моделей для бесплатных
  # 4/4.5 МБ endpoint'ов, ограничение inline-картинок). Поддерживаются обе
  # схемы: V1 provider/options и V2 providers/settings. Запущенный OpenCode
  # не трогаем: файл заменяется атомарно, оригинал сохраняется в
  # opencode.jsonc.bak-compaction.
  home.activation.fixOpencodeCompaction =
    lib.hm.dag.entryAfter [ "linkGeneration" "fixOpencodeWriteBits" ] ''
      oc_cfg=""
      for oc_try in "$HOME/.config/opencode/opencode.jsonc" "$HOME/.config/opencode/opencode.json"; do
        if [ -f "$oc_try" ]; then oc_cfg="$oc_try"; break; fi
      done
      if [ -n "$oc_cfg" ]; then
        ${pkgs.nodejs}/bin/node ${../../opencode-config-fix.js} --quiet "$oc_cfg" >/dev/null 2>&1 \
          || printf 'home-manager: не удалось обновить %s (запусти fix-opencode-compaction.sh)\n' "$oc_cfg" >&2
      fi
    '';

  # OpenCode после переноса с Windows: автоматически переписываем пути
  # D:/... -> /mnt/d/... в базе и состоянии TUI, снимаем зависшие suspended-
  # маркеры (иначе OpenCode при старте сам продолжает последний прерванный чат
  # и упирается в лимит бесплатной модели), прерываем зависшее in-flight
  # состояние (busy-сессии, running jobs/инструменты, незавершённые assistant
  # и compaction — иначе TUI навсегда показывает «думает») и убираем из
  # автооткрываемых вкладок гигантские сессии (тысячи сообщений — TUI
  # зависает). Историю чатов не удаляем. Запущенный OpenCode не трогаем: если
  # он открыт, починка пропускается, а обёртка opencode выполнит её перед
  # следующим запуском.
  home.activation.fixOpencodeState =
    lib.hm.dag.entryAfter [
      "linkGeneration"
      "fixOpencodeWriteBits"
      "fixOpencodeCompaction"
    ] ''
      oc_user="$(${pkgs.coreutils}/bin/id -un)"
      oc_running=0
      if ${pkgs.procps}/bin/pgrep -u "$oc_user" -x opencode >/dev/null 2>&1 \
        || ${pkgs.procps}/bin/pgrep -u "$oc_user" -f 'libexec/opencode' >/dev/null 2>&1; then
        oc_running=1
      fi
      if [ "$oc_running" = 1 ]; then
        printf 'home-manager: OpenCode запущен — автопочинка путей/вкладок пропущена (выполнится при следующем запуске opencode)\n' >&2
      else
        ${pkgs.nodejs}/bin/node ${../../opencode-state-fix.js} --quiet \
          "$HOME/.local/share/opencode/opencode.db" \
          "$HOME/.local/state/opencode" \
          "/mnt/d" 2>/dev/null \
          || printf 'home-manager: не удалось починить состояние OpenCode (запусти fix-opencode-workspace.sh)\n' >&2
      fi
    '';

  # Постоянная ссылка ~/D: -> /mnt/d (общий диск D: с Windows) при каждом
  # переключении поколения, независимо от mount-d.sh.
  home.activation.ensureDDriveLink =
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      d_link="$HOME/D:"
      d_target="/mnt/d"
      if [ -L "$d_link" ]; then
        ${pkgs.coreutils}/bin/ln -sfn "$d_target" "$d_link" || true
      elif [ -e "$d_link" ]; then
        d_backup="$HOME/D:.local-$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)"
        if ${pkgs.coreutils}/bin/mv "$d_link" "$d_backup" 2>/dev/null; then
          ${pkgs.coreutils}/bin/ln -s "$d_target" "$d_link" || true
          printf 'home-manager: %s перенесён в %s, создана ссылка на %s\n' "$d_link" "$d_backup" "$d_target" >&2
        fi
      else
        ${pkgs.coreutils}/bin/ln -s "$d_target" "$d_link" || true
      fi
    '';

  # Убрать старые шаблоны HTML/CSS, оставшиеся от прошлых поколений.
  home.activation.removeOldPcmanfmTemplates =
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      for f in "New Page.html" "New Stylesheet.css"; do
        if [ -L "$HOME/Templates/$f" ]; then
          rm -f "$HOME/Templates/$f"
        fi
      done
    '';

  # Noctalia: тёмная тема, квадратные углы, панель снизу как в Win98.
  # Пользовательские настройки из GUI пишутся в ~/.local/state/noctalia
  # и перекрывают этот файл.
  xdg.configFile."noctalia/config.toml".text = ''
    [shell]
    corner_radius_scale = 0.0
    font_family = "Monocraft"
    panel_anchor_bar = "main"
    telemetry_enabled = false
    # Приложения из лаунчера/таскбара запускаются transient-сервисами
    # systemd в app.slice, а не внутри cgroup noctalia.service: падение,
    # OOM или перезапуск оболочки не закрывает терминал и другие окна.
    launch_apps_as_systemd_services = true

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
    # Подложки-капсулы как раньше: только у системных виджетов справа
    # (tray, громкость, сеть, батарея, часы). У таскбара капсула выключена
    # отдельно в [widget.taskbar], чтобы вокруг иконок приложений не было рамки.
    capsule = true
    capsule_fill = "surface_container"
    capsule_radius = 0.0
    capsule_border = "#333333"
    capsule_border_width = 0.0
    # Подсветка при наведении у системных виджетов; у таскбара её отключает
    # патч Noctalia.
    hover_highlight = true
    start = ["taskbar"]
    # Центр нижнего бара пустой: номера рабочих столов в баре не показываем.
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

    # В меню центра управления не показываем вкладки Power и Weather.
    [control_center]
    hidden_tabs = ["power", "weather"]

    # Погода выключена целиком: нет вкладки, строки погоды в Home и сетевых запросов.
    [weather]
    enabled = false

    # Уведомления: не больше 5 видимых карточек одновременно, ширина компактнее.
    # Сообщение о сохранённом скриншоте рисуется ещё компактнее (только путь и
    # кнопка «Открыть»), заменяет предыдущее такое же и гаснет за 3 с.
    [notification]
    max_visible = 5
    width = 300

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
    # Только у иконок приложений нет подложки-капсулы.
    capsule = false
    pinned = ["pcmanfm", "firefox", "codium", "xfce4-terminal", "spotify"]
    show_window_title = false
    item_spacing = 14
    # 1.0 — без дробного масштабирования: иконки не мылятся, тема уже
    # содержит все нужные размеры (16..64).
    icon_scale = 1.0
    show_active_indicator = true
    # Не затемнять незапущенные закреплённые ярлыки и не выделять активное
    # окно: отмечаются только запущенные приложения (точка под иконкой),
    # без hover/selection-подсветки.
    pinned_opacity = 1.0
    active_opacity = 1.0
    inactive_opacity = 1.0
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

  # Настройки рабочего стола (иконки/сетка/обои, включая анимированные) —
  # запускаются из меню приложений или ПКМ по столу → Desktop Settings...
  xdg.dataFile."applications/win98-desktop-settings.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Name=Desktop Settings
    Name[ru]=Настройки рабочего стола
    Exec=${desktopIcons}/bin/desktop-settings
    Icon=preferences-desktop
    Categories=Settings;DesktopSettings;
    Terminal=false
  '';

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

    # Расширение Spicetify: рисует 26px Win98-заголовок окна Spotify
    # (centered title + minimize/maximize/close) и принудительно держит
    # Monocraft во всём UI/Shadow DOM.
    enabledExtensions = [
      {
        src = ./spicetify;
        name = "win98-titlebar.js";
      }
    ];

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

  # Ярлык Spotify в меню/таскбаре всегда запускает именно свежий
  # spicetify-пакет по абсолютному пути, а не старый бинарник из PATH или
  # прошлого поколения. Лежит в XDG_DATA_HOME и перекрывает desktop-файл из
  # home.packages.
  xdg.dataFile."applications/spotify.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Version=1.0
    Name=Spotify
    GenericName=Music Player
    Comment=Spotify with Win98Dark theme (Spicetify)
    Exec=${config.programs.spicetify.spicedSpotify}/bin/spotify %U
    TryExec=${config.programs.spicetify.spicedSpotify}/bin/spotify
    Icon=spotify-client
    Terminal=false
    MimeType=x-scheme-handler/spotify;
    Categories=Audio;Music;Player;AudioVideo;
    StartupWMClass=spotify
  '';

  # .jar-игры (Mindustry и т.п.): двойной клик в PCManFM запускает java -jar.
  # Для запуска из терминала ./Game.jar работает через programs.java.binfmt,
  # либо обычный `java -jar Game.jar`.
  xdg.dataFile."applications/java-jar.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Version=1.0
    Name=Java Game (.jar)
    Comment=Run JAR archive with Java 21
    Exec=${pkgs.jdk}/bin/java -jar %f
    Icon=applications-games
    Terminal=false
    Categories=Game;
    MimeType=application/java-archive;
  '';

  # VSCodium: сюда перенесён рабочий settings.json (Monocraft, тёмные цвета,
  # подсветка Lua и т.д.). mutableUserSettings — чтобы можно было править из GUI.
  # Тема Win98 X целиком задаётся настройками поверх встроенной Visual Studio Dark:
  # workbench.colorCustomizations + editor.tokenColorCustomizations, без расширения.
  programs.vscodium = {
    enable = true;
    package = vscodiumWin98;
    # Каталог расширений остаётся изменяемым, чтобы рядом с declarative-расширениями
    # (VSCord из extras) можно было ставить/обновлять расширения вручную.
    mutableExtensionsDir = true;
    profiles.default = {
      userSettings = ./vscodium-settings.json;
      mutableUserSettings = true;
    };
  };

  # Убрать старое локальное расширение темы из прошлых поколений.
  home.activation.removeOldVscodeWin98Theme =
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      rm -rf "$HOME/.vscode-oss/extensions/win98-x-theme"
    '';

  # При пересборке полностью перезапускаем Spotify: старый процесс (в том
  # числе оставшийся в фоне или запущенный из другого поколения/старого
  # бинарника) держит старый интерфейс и не даёт запуститься новому. Гасим
  # все процессы Spotify, чистим CEF-кэш, один раз убираем старые
  # spicetify/spotify-данные и подменяем возможный старый ~/.local/bin/spotify
  # на свежий spiced-бинарник. Cookies/логин в ~/.config/spotify сохраняются.
  home.activation.restartOldSpotify =
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      spiced="${config.programs.spicetify.spicedSpotify}"

      kill_spotify() {
        local sig="$1" proc pid exe comm cmd killed=0
        for proc in /proc/[0-9]*; do
          pid="''${proc#/proc/}"
          [ "$pid" = "$$" ] && continue
          comm="$(${pkgs.coreutils}/bin/cat "$proc/comm" 2>/dev/null || true)"
          exe="$(${pkgs.coreutils}/bin/readlink -f "$proc/exe" 2>/dev/null || true)"
          cmd="$(${pkgs.coreutils}/bin/tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
          # Ловим любой Spotify: Nix-пакет, старый ручной/Flatpak/AppImage,
          # launcher и дочерние CEF-процессы (у них comm может быть обрезан).
          case "$comm $exe $cmd" in
            *[Ss]potify*|*[Ss]potify*/*|*/.spotify*|*spotify-launcher*|*com.spotify.Client*)
              kill "-$sig" "$pid" 2>/dev/null && killed=1 || true
              ;;
          esac
        done
        [ "$killed" = 1 ]
      }

      if kill_spotify TERM; then
        ${pkgs.coreutils}/bin/sleep 1
        kill_spotify KILL || true
      fi

      ${pkgs.coreutils}/bin/mkdir -p "$HOME/.local/bin" "$HOME/.local/state"
      ${pkgs.coreutils}/bin/ln -sfn "$spiced/bin/spotify" "$HOME/.local/bin/spotify"

      marker="$HOME/.local/state/win98-spotify-reinstall"
      if [ ! -e "$marker" ]; then
        ${pkgs.coreutils}/bin/rm -rf \
          "$HOME/.config/spicetify" \
          "$HOME/.local/share/spotify" \
          "$HOME/.cache/spotify" \
          "$HOME/.config/autostart/spotify.desktop" \
          "$HOME/.var/app/com.spotify.Client" 2>/dev/null || true
        if [ -e "$HOME/bin/spotify" ] && [ ! -L "$HOME/bin/spotify" ]; then
          ${pkgs.coreutils}/bin/rm -f "$HOME/bin/spotify" 2>/dev/null || true
        fi
        ${pkgs.coreutils}/bin/touch "$marker"
      fi

      ${pkgs.coreutils}/bin/rm -rf \
        "$HOME/.cache/spotify" \
        "$HOME/.config/spotify/Default/Cache" \
        "$HOME/.config/spotify/Default/Code Cache" \
        "$HOME/.config/spotify/Default/GPUCache" \
        "$HOME/.config/spotify/Default/GPU Cache" \
        "$HOME/.config/spotify/Default/DawnCache" \
        "$HOME/.config/spotify/Default/DawnGraphiteCache" \
        "$HOME/.config/spotify/Default/Service Worker" \
        "$HOME/.config/spotify/Default/Session Storage" \
        "$HOME/.config/spotify/Default/Shared Dictionary" \
        "$HOME/.config/spotify/Default/blob_storage" 2>/dev/null || true

      # Старый SingletonLock/Socket заставляет новый Spotify просто передать
      # URL уже запущенному старому процессу вместо создания своего окна.
      ${pkgs.coreutils}/bin/rm -f \
        "$HOME/.config/spotify/SingletonLock" \
        "$HOME/.config/spotify/SingletonSocket" \
        "$HOME/.config/spotify/SingletonCookie" \
        "$HOME/.cache/spotify/SingletonLock" \
        "$HOME/.cache/spotify/SingletonSocket" \
        "$HOME/.cache/spotify/SingletonCookie" 2>/dev/null || true

      if [ -d "$HOME/.local/share/applications" ]; then
        ${pkgs.coreutils}/bin/touch "$HOME/.local/share/applications" 2>/dev/null || true
      fi
    '';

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
        # На 2-3 ГБ RAM оставляем один контент-процесс и урезаем кэш.
        "dom.ipc.processCount" = if lowMemory then 1 else 4;
        "browser.sessionstore.interval" = if lowMemory then 120000 else 60000;
        "browser.tabs.unloadOnLowMemory" = true;
        "browser.cache.memory.capacity" = if lowMemory then 32768 else -1;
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
      # Home Manager (sd-switch) при switch/rebuild не перезапускает уже
      # работающую оболочку: установка не должна ронять графическую сессию
      # и закрывать терминал. Новый бинарник/настройки применятся после
      # re-login (или при следующем падении/ручном restart).
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${pkgs.noctalia}/bin/noctalia";
      # If Noctalia crashes, open a recovery xfce4-terminal in the Niri
      # session (the script ignores clean stops/restarts and does not block
      # the restart). KillMode=process: stopping/restarting/crashing the
      # shell must not kill terminals/browsers launched from it.
      ExecStopPost = "${shellFallback}/bin/win98-shell-fallback";
      KillMode = "process";
      OOMPolicy = "continue";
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
      # Как и noctalia.service: не перезапускать dicons при пересборке,
      # чтобы не трогать живую сессию и открытые окна.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      # На случай, если старый Caja desktop ещё жив в текущей сессии.
      ExecStartPre = "-${pkgs.procps}/bin/pkill -f '/bin/caja --desktop'";
      ExecStart = "${desktopIcons}/bin/dicons";
      # Не убивать PCManFM/терминал, запущенные с рабочего стола, при
      # перезапуске/падении dicons.
      KillMode = "process";
      OOMPolicy = "continue";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # Применение сохранённых обоев (цвет/картинка через Noctalia или
  # анимированные через mpvpaper) при входе в сессию. Пересборка сервис не
  # перезапускает; при выходе из сессии mpvpaper останавливается.
  systemd.user.services.desktop-wallpaper = {
    Unit = {
      Description = "Apply saved desktop wallpaper (static/animated)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" "noctalia.service" "dicons.service" ];
      Requisite = [ "graphical-session.target" ];
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      RemainAfterExit = true;
      Environment = [
        "PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.procps
            pkgs.noctalia
            pkgs.mpvpaper
            perlinWallpaper
          ]
        }"
      ];
      ExecStart = "${desktopIcons}/bin/desktop-settings --apply-wallpaper";
      ExecStopPost = "-${pkgs.procps}/bin/pkill -x mpvpaper";
      KillMode = "process";
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # wswitcher — временный попап рабочих столов у правого края по центру.
  # Отдельный сервис, как dicons: пересборка его не перезапускает, падение
  # не трогает окна/терминалы (KillMode=process), при сбое systemd поднимет.
  systemd.user.services.wswitcher = {
    Unit = {
      Description = "Workspace switcher overlay for Niri (wswitcher)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${workspaceSwitcher}/bin/wswitcher";
      KillMode = "process";
      OOMPolicy = "continue";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # win98-pin — закрепление активного окна поверх остальных (floating) и на
  # всех рабочих столах. Слушает Niri IPC EventStream и переносит закреплённые
  # окна на активный стол; Mod+P вызывает `win98-pin toggle`. Пересборка
  # сервис не перезапускает (keep-old), падение не трогает окна.
  systemd.user.services.win98-pin = {
    Unit = {
      Description = "Pin Niri window on top / all workspaces (win98-pin)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${windowPin}/bin/win98-pin";
      KillMode = "process";
      OOMPolicy = "continue";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # win98-winsize — запоминает размер окон по app_id и восстанавливает при
  # следующем открытии (после закрытия приложения и после ребута). Слушает
  # Niri IPC EventStream; состояние в ~/.local/state/win98-winsize.state.
  # Пересборка сервис не перезапускает (keep-old), падение не трогает окна.
  systemd.user.services.win98-winsize = {
    Unit = {
      Description = "Remember and restore Niri window sizes (win98-winsize)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${windowSize}/bin/win98-winsize";
      KillMode = "process";
      OOMPolicy = "continue";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # win98-steamws — игры из Steam всегда открываются на рабочем столе "2".
  # Демон слушает Niri IPC EventStream, проверяет /proc окружение окон на
  # SteamAppId/SteamGameId/STEAM_COMPAT_APP_ID и переносит игровое окно на
  # стол "2" (focus=false, чтобы не переключать пользователя).
  systemd.user.services.win98-steamws = {
    Unit = {
      Description = "Open Steam game windows on Niri workspace 2 (win98-steamws)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${steamWorkspace}/bin/win98-steamws";
      KillMode = "process";
      OOMPolicy = "continue";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "niri.service" ];
  };

  # win98-display60 — лок 60 Гц на всех выходах Niri (монитор + виртуальные):
  # переключает ~74.9 Гц на 60 Гц с тем же разрешением и проверяет снова,
  # если выход переподключили или конфиг Niri перезагрузился.
  systemd.user.services.win98-display60 = {
    Unit = {
      Description = "Lock monitor and virtual outputs at 60 Hz (win98-display60)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" "niri.service" ];
      Requisite = [ "graphical-session.target" ];
      StartLimitIntervalSec = 0;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      ExecStart = "${display60}/bin/win98-display60";
      KillMode = "process";
      OOMPolicy = "continue";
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
      "application/java-archive" = "java-jar.desktop";
    };
  };
}
