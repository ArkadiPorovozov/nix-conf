{
  config,
  pkgs,
  lib,
  ...
}:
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
      background_opacity = "0.92";
      window_padding_width = 8;
      confirm_os_window_close = 0;
      enable_audio_bell = "no";
      cursor_shape = "beam";
      tab_bar_style = "powerline";
    };
  };

  # --- внешний вид ----------------------------------------------------------
  gtk = {
    enable = true;
    theme.name = "Adwaita-dark";
    iconTheme.name = "Papirus-Dark";
    font.name = "Noto Sans";
    font.size = 11;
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
