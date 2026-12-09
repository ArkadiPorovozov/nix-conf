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
      # только чёрный / красный / синий / белый
      foreground = "#ffffff";
      background = "#000000";
      selection_foreground = "#ffffff";
      selection_background = "#0000aa";
      cursor = "#ffffff";
      color0 = "#000000";
      color8 = "#555555";
      color1 = "#aa0000";
      color9 = "#ff5555";
      color2 = "#0000aa";
      color10 = "#5555ff";
      color3 = "#ffffff";
      color11 = "#ffffff";
      color4 = "#0000aa";
      color12 = "#5555ff";
      color5 = "#aa0000";
      color13 = "#ff5555";
      color6 = "#0000aa";
      color14 = "#5555ff";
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
      name = "Chicago95";
      package = pkgs.chicago95;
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
    border_color = "#ffffff"
    border_width = 1.0

    [theme]
    mode = "dark"
    source = "custom"
    custom_palette = "Win98"
    pure_black_dark = true

    # Обои — сплошной чёрный, без картинки.
    [wallpaper]
    enabled = true
    fill_mode = "crop"
    fill_color = "#000000"

    [wallpaper.default]
    path = "color:#000000"

    [bar.main]
    position = "bottom"
    thickness = 34
    background_opacity = 1.0
    compositor_blur = false
    radius = 0
    margin_ends = 0
    margin_edge = 0
    padding = 2
    widget_spacing = 2
    scale = 1.0
    font_scale = 1.0
    shadow = false
    auto_hide = false
    reserve_space = true
    capsule = true
    capsule_fill = "surface_container"
    capsule_radius = 0.0
    capsule_border = "#ffffff"
    capsule_border_width = 1.0
    start = ["launcher", "taskbar"]
    center = []
    end = ["tray", "volume", "network", "battery", "clock"]

    # Кнопка "Пуск" слева, как в Win98.
    [widget.launcher]
    glyph = "brand-windows"
    custom_label = "Пуск"
    show_glyph = true

    # Кнопки окон: только иконки, название всплывает при наводке.
    [widget.taskbar]
    show_window_title = false
    item_spacing = 8
    show_active_indicator = true
    pinned = ["firefox", "codium", "kitty", "spotify"]
  '';

  # Палитра Noctalia: только чёрный, белый, синий, красный.
  xdg.configFile."noctalia/palettes/Win98.json".source = ./noctalia-palette.json;

  # Spotify со Spicetify (пропатченный клиент через home-manager).
  programs.spicetify = {
    enable = true;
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
