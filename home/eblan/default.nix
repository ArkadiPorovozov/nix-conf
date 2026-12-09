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
      font_family = "JetBrainsMono Nerd Font";
      font_size = 11;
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
      name = "Noto Sans";
      size = 11;
    };
    gtk3.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
    };
    gtk4.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
    };
  };

  # Noctalia: тёмная тема и максимально чёрные поверхности.
  # Пользовательские настройки из GUI пишутся в ~/.local/state/noctalia.
  xdg.configFile."noctalia/config.toml".text = ''
    [theme]
    mode = "dark"
    source = "builtin"
    pure_black_dark = true
  '';

  # Spotify со Spicetify (пропатченный клиент через home-manager).
  programs.spicetify = {
    enable = true;
  };

  home.pointerCursor = {
    enable = true;
    name = "Adwaita";
    package = pkgs.adwaita-icon-theme;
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
