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

  # Список пакетов, которые установщик временно/навсегда пропускает после
  # многократных ошибок загрузки/сборки (генерируется install.sh).
  skippedPkgs = import ../hosts/nixos/skip-packages.nix;
  keepPkg =
    p:
    let
      n = p.name or "";
      pn = p.pname or "";
    in
    !(builtins.any (s: s == n || s == pn) skippedPkgs);
in
{
  nixpkgs.overlays = [
    (final: prev: {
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

  environment.systemPackages = lib.filter keepPkg (with pkgs; [
    git
    curl
    wget
    xfce4-terminal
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
    # NTFS для общего диска с Windows (ntfs-3g, ntfsfix и т.д.).
    ntfs3g
    brightnessctl
    playerctl
    mpvpaper
    # Аудит Wi-Fi (aircrack-ng, airmon-ng, airodump-ng, aircrack-ng, aireplay-ng).
    aircrack-ng

    # --- рантаймы -----------------------------------------------------------
    nodejs       # node + npm + npx
    lua5_4
    python3
  ]);

  # Java 21 (java + javac + JAVA_HOME) и binfmt для .jar/.class: можно
  # запускать ./Mindustry.jar напрямую, а двойной клик по .jar в PCManFM
  # открывает игру через java-jar.desktop (см. home/eblan/default.nix).
  programs.java = {
    enable = true;
    binfmt = true;
  };

  # Throne: прокси-клиент, TUN-режим через setcap (модуль NixOS).
  programs.throne = {
    enable = true;
    tunMode.enable = true;
  };
}
