{
  pkgs,
  ...
}:
{
  # Единый Win98-патч foot: тонкий красный крестик close и центрированный
  # заголовок в CSD. Патчим пакет глобально, чтобы и системный foot, и
  # home-manager использовали одну и ту же сборку.
  nixpkgs.overlays = [
    (final: prev: {
      foot = prev.foot.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ../home/eblan/foot-win98.patch ];
      });
    })
  ];

  environment.systemPackages = with pkgs; [
    git
    curl
    wget
    foot
    btop
    fastfetch
    wl-clipboard
    grim
    slurp
    pavucontrol
    networkmanagerapplet
    polkit_gnome
    adwaita-icon-theme
    papirus-icon-theme
    xdg-utils
    xdg-user-dirs
    unzip
    zip
    p7zip
    brightnessctl
    playerctl
    mpvpaper

    # --- рантаймы -----------------------------------------------------------
    nodejs       # node + npm + npx
    lua5_4
    jdk          # javac + java
    python3
  ];

  # Throne: прокси-клиент, TUN-режим через setcap (модуль NixOS).
  programs.throne = {
    enable = true;
    tunMode.enable = true;
  };
}
