{
  pkgs,
  ...
}:
{
  environment.systemPackages = with pkgs; [
    git
    curl
    wget
    firefox
    kitty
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

    # --- приложения ---------------------------------------------------------
    vscodium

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
