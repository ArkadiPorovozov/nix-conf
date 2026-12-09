{
  config,
  pkgs,
  lib,
  ...
}:
let
  # Тёмная Win98-тема лежит в ./themes/win98-dark и кладётся в share/themes.
  win98Dark = pkgs.runCommand "win98-dark-theme" { } ''
    mkdir -p $out/share/themes
    cp -r ${../../themes/win98-dark} $out/share/themes/Win98Dark
  '';

  # Пиксельные курсоры из Chicago95 (в самом пакете они не ставятся).
  # В теге v3.0.1 папка называется с пробелами, поэтому берём по маске.
  # Имя Chicago95-Cursors, чтобы не пересекаться с иконками Chicago95.
  win98Cursors = pkgs.runCommand "chicago95-cursors" { } ''
    mkdir -p $out/share/icons
    cp -r "${pkgs.chicago95.src}"/Cursors/*Hourglass* $out/share/icons/Chicago95-Cursors
  '';

  # Лёгкая утилита: уже на системе проходит по исходной теме иконок,
  # пикселизирует каждую (уменьшение вдвое + растяжка nearest-neighbor)
  # в ~/.local/share/icons/Pixel95. Уже готовые иконки пропускает,
  # недостающие делает из оригинала. Ничего не собирается в Nix заранее.
  pixelizeIcons = pkgs.writeShellScriptBin "pixelize-icons" ''
    set -euo pipefail

    export PATH="${
      lib.makeBinPath (with pkgs; [
        imagemagick
        findutils
        coreutils
        gnused
        gnugrep
        gtk3
        glib
      ])
    }:$PATH"

    cache_dir="''${XDG_CACHE_HOME:-$HOME/.cache}"
    mkdir -p "$cache_dir"
    log_file="$cache_dir/pixelize-icons.log"

    force=0
    if [ "''${1:-}" = "--force" ] || [ "''${1:-}" = "-f" ]; then
      force=1
      shift
    fi

    src="''${1:-${pkgs.chicago95}/share/icons/Chicago95}"
    dst="''${XDG_DATA_HOME:-$HOME/.local/share}/icons/Pixel95"

    if [ ! -d "$src" ]; then
      echo "pixelize-icons: исходная тема не найдена: $src" >&2
      exit 0
    fi

    if [ "$force" = 1 ]; then
      rm -rf "$dst"
    fi

    mkdir -p "$dst"

    # index.theme: имя + наследование Adwaita/hicolor, чтобы иконки,
    # которых нет в исходной теме, не пропадали (брались запасные).
    if [ -f "$src/index.theme" ]; then
      [ -f "$dst/index.theme" ] || cp "$src/index.theme" "$dst/index.theme"
      if grep -q '^Inherits=' "$dst/index.theme"; then
        sed -i 's/^Inherits=.*/Inherits=Adwaita,hicolor/' "$dst/index.theme"
      else
        sed -i '/^\[Icon Theme\]/a Inherits=Adwaita,hicolor' "$dst/index.theme"
      fi
      sed -i 's/^Name=.*/Name=Pixel95/' "$dst/index.theme"
    fi

    im="${pkgs.imagemagick}/bin/magick"
    [ -x "$im" ] || im="${pkgs.imagemagick}/bin/convert"

    before=$(find "$dst" -type f -name '*.png' | wc -l || true)

    # Пиксельный фильтр: nearest-neighbor 50% → 200% (крупные пиксели).
    export PIX_SRC="$src" PIX_DST="$dst" PIX_IM="$im"
    jobs="$(nproc 2>/dev/null || echo 2)"
    # shellcheck disable=SC2016
    find -L "$src" -type f -name '*.png' -print0 \
      | xargs -0 -r -P "$jobs" -n 1 bash -c '
          f="$1"
          rel="''${f#"$PIX_SRC"/}"
          out="$PIX_DST/$rel"
          [ -e "$out" ] && exit 0
          mkdir -p "$(dirname "$out")"
          "$PIX_IM" "$f" -scale 50% -scale 200% "$out" 2>/dev/null && exit 0
          cp -f "$f" "$out"
        ' _ 2>>"$log_file"

    # Всё не-PNG (svg, xpm и т.п.) просто копируем, чтобы тема была целой.
    while IFS= read -r -d "" f; do
      rel="''${f#"$src"/}"
      out="$dst/$rel"
      [ -e "$out" ] && continue
      mkdir -p "$(dirname "$out")"
      cp -f "$f" "$out"
    done < <(find -L "$src" -type f ! -name '*.png' ! -name 'index.theme' -print0)

    after=$(find "$dst" -type f -name '*.png' | wc -l || true)
    count=$((after - before))

    if [ "$count" -gt 0 ]; then
      gtk-update-icon-cache -f -t "$dst" >/dev/null 2>&1 || true
    fi
    echo "pixelize-icons: gotovo, novykh ikonok: $count -> $dst"
    echo "$(date '+%F %T') novykh=$count dst=$dst" >> "$log_file"

    if command -v gsettings >/dev/null 2>&1; then
      gsettings set org.gnome.desktop.interface icon-theme Pixel95 2>/dev/null || true
    fi
  '';
in
{
  imports = [ ./niri.nix ];

  home.username = "eblan";
  home.homeDirectory = "/home/eblan";
  home.stateVersion = "26.11";

  programs.home-manager.enable = true;

  home.packages = with pkgs; [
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
    pavucontrol
    polkit_gnome
    papirus-icon-theme
    brightnessctl
    playerctl
    pixelizeIcons
  ];

  home.sessionVariables = {
    EDITOR = "nano";
    BROWSER = "firefox";
    TERMINAL = "kitty";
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
      _nixos_host() {
        if systemd-detect-virt --quiet 2>/dev/null; then echo vm; else echo nixos; fi
      }
      rebuild() { sudo nixos-rebuild switch --flake "$HOME/nixos-config#$(_nixos_host)"; }
      boot() { sudo nixos-rebuild boot --flake "$HOME/nixos-config#$(_nixos_host)"; }
    '';
  };

  programs.starship.enable = true;

  # --- терминал -------------------------------------------------------------
  programs.kitty = {
    enable = true;
    settings = {
      font_family = "Terminus (TTF)";
      font_size = 12;
      background_opacity = "1.0";
      window_padding_width = 6;
      confirm_os_window_close = 0;
      enable_audio_bell = "no";
      cursor_shape = "block";
      tab_bar_style = "separator";
      tab_bar_edge = "top";
      # только чёрный / серый / белый / красный (без синего)
      foreground = "#ffffff";
      background = "#000000";
      selection_foreground = "#000000";
      selection_background = "#ffffff";
      cursor = "#ffffff";
      color0 = "#000000";
      color8 = "#555555";
      color1 = "#aa0000";
      color9 = "#ff5555";
      color2 = "#c0c0c0";
      color10 = "#ffffff";
      color3 = "#ffffff";
      color11 = "#ffffff";
      color4 = "#c0c0c0";
      color12 = "#ffffff";
      color5 = "#aa0000";
      color13 = "#ff5555";
      color6 = "#c0c0c0";
      color14 = "#ffffff";
      color7 = "#ffffff";
      color15 = "#ffffff";
    };
  };

  # --- внешний вид ----------------------------------------------------------
  gtk = {
    enable = true;
    theme = {
      name = "Win98Dark";
      package = win98Dark;
    };
    iconTheme = {
      name = "Pixel95";
    };
    font = {
      name = "Terminus";
      size = 9;
    };
    gtk3.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
    };
    gtk4.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
    };
  };

  # Qt-приложения (Throne) тоже берут GTK-тему и пиксельный шрифт.
  qt = {
    enable = true;
    platformTheme.name = "gtk3";
  };

  # dconf нужен, чтобы gsettings (в т.ч. тема иконок для Noctalia) обновились.
  dconf.enable = true;

  # Noctalia: тёмная тема, квадратные углы, панель снизу как в Win98.
  # Пользовательские настройки из GUI пишутся в ~/.local/state/noctalia
  # и перекрывают этот файл.
  xdg.configFile."noctalia/config.toml".text = ''
    [shell]
    corner_radius_scale = 0.0
    font_family = "Terminus (TTF)"
    panel_anchor_bar = "main"

    [shell.panel]
    open_near_click_launcher = true
    open_near_click_control_center = true
    transparency_mode = "solid"
    borders = true
    border_color = "#333333"
    border_width = 1.0

    [theme]
    mode = "dark"
    source = "custom"
    custom_palette = "Win98"
    pure_black_dark = false

    # Обои — сплошной чёрный, без картинки.
    [wallpaper]
    enabled = true
    fill_mode = "crop"
    fill_color = "#000000"

    [wallpaper.default]
    path = "color:#000000"

    [bar.main]
    position = "bottom"
    thickness = 56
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
    capsule_border_width = 1.0
    start = ["launcher", "taskbar"]
    center = []
    end = ["tray", "volume", "network", "battery", "clock"]

    # Кнопка "Пуск" слева: пиксельный логотип Nix вместо Windows.
    [widget.launcher]
    custom_image = "${config.home.homeDirectory}/.config/noctalia/assets/nixos-pixel.png"
    custom_image_colorize = false
    custom_label = "Пуск"
    show_glyph = false
    color = "#c0c0c0"

    # Кнопки окон: только иконки, название всплывает при наводке.
    [widget.taskbar]
    show_window_title = false
    item_spacing = 14
    icon_scale = 1.3
    show_active_indicator = true
    color = "#c0c0c0"
    pinned = ["firefox", "codium", "kitty", "spotify"]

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
  # Пиксельный логотип Nix для кнопки «Пуск».
  xdg.configFile."noctalia/assets/nixos-pixel.png".source = ./nixos-pixel.png;

  # Spotify со Spicetify (пропатченный клиент через home-manager).
  programs.spicetify = {
    enable = true;
  };

  # VSCodium: сюда перенесён рабочий settings.json (Monocraft, тёмные цвета,
  # подсветка Lua и т.д.). mutableUserSettings — чтобы можно было править из GUI.
  programs.vscodium = {
    enable = true;
    profiles.default = {
      userSettings = ./vscodium-settings.json;
      mutableUserSettings = true;
    };
  };

  # Firefox: системный заголовок (квадратный), userChrome убирает скругления,
  # меню серые, тулбар чёрный.
  programs.firefox = {
    enable = true;
    profiles.default = {
      userChrome = ./firefox/userChrome.css;
      userContent = ./firefox/userContent.css;
      settings = {
        "ui.systemUsesDarkTheme" = 1;
        "browser.theme.content-theme" = 0;
        "browser.theme.toolbar-theme" = 0;
        "browser.tabs.inTitlebar" = 0;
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

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "text/html" = "firefox.desktop";
      "x-scheme-handler/http" = "firefox.desktop";
      "x-scheme-handler/https" = "firefox.desktop";
      "application/pdf" = "firefox.desktop";
    };
  };
}
