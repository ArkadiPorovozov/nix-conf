{ lib, stdenv, pkg-config, wrapGAppsHook3, glib, gtk3, gtk-layer-shell, xfce4-terminal, pcmanfm, noctalia, mpvpaper, procps, perlinWallpaper }:

# Рабочий стол с иконками из ~/Desktop: GTK3 + gtk-layer-shell, слой BOTTOM
# с прозрачным фоном поверх обоев Noctalia. Исходник — форк Geronymos/desktop-icons
# (GPL-3.0) с ПКМ-меню (создать папку/файл, вставить, терминал здесь, открыть
# в PCManFM; переименовать, корзина, удалить, свойства, копировать/вырезать)
# и выделением как в проводнике.
stdenv.mkDerivation {
  pname = "dicons";
  version = "win98-1";

  src = ./dicons.c;

  dontUnpack = true;

  nativeBuildInputs = [
    pkg-config
    wrapGAppsHook3
  ];

  buildInputs = [
    glib
    gtk3
    gtk-layer-shell
  ];

  buildPhase = ''
    runHook preBuild
    mkdir -p build
    cp $src build/dicons.c
    cp ${./desktop-settings.c} build/desktop-settings.c
    cp ${./desktop-config.h} build/desktop-config.h
    cp ${./fundo.h} build/fundo.h
    $CC $CFLAGS \
      -DTERMINAL_BIN='"${xfce4-terminal}/bin/xfce4-terminal"' \
      -DFILE_MANAGER_BIN='"${pcmanfm}/bin/pcmanfm"' \
      -DDESKTOP_SETTINGS_BIN='"${placeholder "out"}/bin/desktop-settings"' \
      $(pkg-config --cflags gtk+-3.0 gtk-layer-shell-0 gio-2.0 gio-unix-2.0) \
      -o build/dicons build/dicons.c \
      $(pkg-config --libs gtk+-3.0 gtk-layer-shell-0 gio-2.0 gio-unix-2.0) $LDFLAGS
    $CC $CFLAGS \
      -DNOCTALIA_BIN='"${noctalia}/bin/noctalia"' \
      -DMPVPAPER_BIN='"${mpvpaper}/bin/mpvpaper"' \
      -DPKILL_BIN='"${procps}/bin/pkill"' \
      -DPERLIN_WALLPAPER_BIN='"${perlinWallpaper}/bin/perlin-wallpaper"' \
      $(pkg-config --cflags gtk+-3.0 gio-2.0 gio-unix-2.0) \
      -o build/desktop-settings build/desktop-settings.c \
      $(pkg-config --libs gtk+-3.0 gio-2.0 gio-unix-2.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/dicons $out/bin/dicons
    install -Dm755 build/desktop-settings $out/bin/desktop-settings
    runHook postInstall
  '';

  meta = {
    description = "Desktop icons layer for ~/Desktop (Win98/Niri layer-shell)";
    homepage = "https://github.com/Geronymos/desktop-icons";
    license = lib.licenses.gpl3Only;
    mainProgram = "dicons";
    platforms = lib.platforms.linux;
  };
}
