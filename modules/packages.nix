{
  pkgs,
  lib,
  ...
}:
let
  # LD_PRELOAD-шим для CEF: Spotify рисует собственную белую полосу заголовка
  # ("Spotify Premium") на тайловых WM без server-side decorations. Шим
  # перехватывает cef_window_create_top_level и включает frameless-окно.
  cefNoframe = pkgs.stdenv.mkDerivation {
    pname = "cef-noframe";
    version = "1";
    src = ./spotify-cef-noframe.c;
    dontUnpack = true;
    buildPhase = ''
      runHook preBuild
      $CC -shared -fPIC -O2 -Wall -Wextra "$src" -o cef_noframe.so -ldl
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 cef_noframe.so "$out/lib/cef_noframe.so"
      runHook postInstall
    '';
    meta = {
      description = "LD_PRELOAD shim making Spotify's CEF window frameless";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
  };
in
{
  # Единый Win98-патч foot: тонкий красный крестик close и центрированный
  # заголовок в CSD. Патчим пакет глобально, чтобы и системный foot, и
  # home-manager использовали одну и ту же сборку.
  nixpkgs.overlays = [
    (final: prev: {
      foot = prev.foot.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ../home/eblan/foot-win98.patch ];
      });

      # Spotify: убираем белую CEF-полосу заголовка через LD_PRELOAD.
      # postFixup spicetify-обёртки выполняется после её fixupPhase (там есть
      # runHook postFixup), поэтому preload попадает в финальный wrapper.
      spotify = prev.spotify.overrideAttrs (old: {
        postFixup = (old.postFixup or "") + ''
          wrapProgramShell "$out/share/spotify/spotify" \
            --prefix LD_PRELOAD : "${cefNoframe}/lib/cef_noframe.so"
        '';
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
    # Аудит Wi-Fi (aircrack-ng, airmon-ng, airodump-ng, aircrack-ng, aireplay-ng).
    aircrack-ng

    # --- рантаймы -----------------------------------------------------------
    nodejs       # node + npm + npx
    lua5_4
    jdk          # javac + java
    python3
  ];

  # Mod+колесо перелистывает вкладки/страницы в приложениях через ydotool
  # (uinput): ydotoold — системный сервис, сокет /run/ydotoold/socket.
  # Группа сокета — input (она уже активна в сессии пользователя, в отличие
  # от новой группы ydotool, которой до перелогина нет в текущем сеансе).
  hardware.uinput.enable = true;
  programs.ydotool.enable = true;
  programs.ydotool.group = "input";

  # Throne: прокси-клиент, TUN-режим через setcap (модуль NixOS).
  programs.throne = {
    enable = true;
    tunMode.enable = true;
  };
}
