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
      # тёмная палитра в духе Win98
      foreground = "#d8d8d8";
      background = "#0c0c0c";
      selection_foreground = "#ffffff";
      selection_background = "#0a246a";
      cursor = "#d8d8d8";
      color0 = "#1b1b1b";
      color8 = "#555555";
      color1 = "#b04a4a";
      color9 = "#d06a6a";
      color2 = "#4a8a4a";
      color10 = "#6bb36b";
      color3 = "#b08a3a";
      color11 = "#d0ab5a";
      color4 = "#3a6ea5";
      color12 = "#5a8fd0";
      color5 = "#8a5a9a";
      color13 = "#b07ac0";
      color6 = "#3a8a8a";
      color14 = "#5ab0b0";
      color7 = "#c0c0c0";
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
    border_color = "#4f4f4f"
    border_width = 1.0

    [theme]
    mode = "dark"
    source = "builtin"
    pure_black_dark = true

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
    capsule_border = "#4f4f4f"
    capsule_border_width = 1.0
    start = ["launcher", "taskbar"]
    center = []
    end = ["tray", "volume", "network", "battery", "clock"]

    # Кнопка "Пуск" слева, как в Win98.
    [widget.launcher]
    glyph = "brand-windows"
    custom_label = "Пуск"
    show_glyph = true

    # Кнопки запущенных окон с подписями, как в таскбаре Win98.
    [widget.taskbar]
    show_window_title = true
    window_title_max_width = 150
    item_spacing = 4
    show_active_indicator = true
    pinned = ["firefox", "codium", "kitty", "spotify"]
  '';

  # Spotify со Spicetify (пропатченный клиент через home-manager).
  programs.spicetify = {
    enable = true;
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
