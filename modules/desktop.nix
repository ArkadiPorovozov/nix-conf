{
  config,
  lib,
  pkgs,
  ...
}:
{
  # --- Hyprland -------------------------------------------------------------
  programs.hyprland = {
    enable = true;
    xwayland.enable = true;
  };

  # файловые пикеры и прочее для gtk-приложений
  xdg.portal = {
    enable = true;
    extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
    config.common.default = "*";
  };

  security.rtkit.enable = true;

  # --- звук -----------------------------------------------------------------
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # --- логин ----------------------------------------------------------------
  # текстовый greeter, после входа поднимается Hyprland
  services.greetd = {
    enable = true;
    settings = {
      default_session = {
        command = "${pkgs.tuigreet}/bin/tuigreet --time --remember --remember-user-session --cmd start-hyprland";
        user = "greeter";
      };
    };
  };

  # --- периферия ------------------------------------------------------------
  services.upower.enable = true;
  services.power-profiles-daemon.enable = true;

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.blueman.enable = true;

  # --- шрифты / окружение ---------------------------------------------------
  fonts.packages = with pkgs; [
    nerd-fonts.jetbrains-mono
    noto-fonts
    noto-fonts-color-emoji
  ];

  programs.dconf.enable = true;
  # запускать обычные linux-бинарники без упаковки
  programs.nix-ld.enable = true;

  # Noctalia открывает терминальные .desktop-файлы через $TERMINAL
  environment.sessionVariables.TERMINAL = "kitty";
}
