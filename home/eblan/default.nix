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

  # Python с Pillow — движок пикселизации иконок.
  pythonPillow = pkgs.python3.withPackages (ps: [ ps.pillow ]);

  # Наша реализация: собирает полную пиксельную тему Pixel из ВСЕХ
  # установленных тем (PNG + SVG через rsvg), кладёт в ~/.local/share/icons.
  pixelIcons = pkgs.writeShellScriptBin "pixel-icons" ''
    export PATH="${
      lib.makeBinPath (with pkgs; [ librsvg gtk3 glib coreutils ])
    }:$PATH"
    exec ${pythonPillow}/bin/python3 ${./pixel-icons.py} "$@"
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
    # чтобы тема Pixel могла наследовать Adwaita и ни одна иконка
    # не пропадала, даже если её нет в пиксельной теме
    adwaita-icon-theme
    pixelIcons
    brightnessctl
    playerctl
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
      rebuild() {
        sudo nixos-rebuild switch --flake "$HOME/nixos-config#$(_nixos_host)" || return
        echo "Gotovo: pereklyucheno bez reboota, sessiyu ne trogali."
        echo "Pikselyu ikonki v fone (log: ~/.cache/pixel-icons.log)..."
        mkdir -p "$HOME/.cache"
        nohup pixel-icons >"$HOME/.cache/pixel-icons.log" 2>&1 &
      }
      boot() { sudo nixos-rebuild boot --flake "$HOME/nixos-config#$(_nixos_host)"; }
      relogin() { loginctl terminate-user "$USER"; }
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
      name = "Pixel";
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
    # 1.0 — без дробного масштабирования: иконки не мылятся, тема уже
    # содержит все нужные размеры (16..64).
    icon_scale = 1.0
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
