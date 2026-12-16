{ lib, stdenv, fetchurl, pkg-config, wrapGAppsHook3, glib, gtk3, gtk-layer-shell }:

# Готовый рабочий стол с иконками из ~/Desktop: Geronymos/desktop-icons (dicons).
# Однофайловое C-приложение на GTK3 + gtk-layer-shell, рисует слой BOTTOM
# (под окнами, над обоями Noctalia) и не забирает клавиатуру.
stdenv.mkDerivation {
  pname = "dicons";
  version = "0-unstable-2025-10-04";

  src = fetchurl {
    url = "https://raw.githubusercontent.com/Geronymos/desktop-icons/b7428f479fcb87c81618185fe75f28429aa566f0/dicons.c";
    hash = "sha256-sPyPnOJsfW3KpMfb4ImuHFHU/wigL9JIAe0FyDaNvb0=";
  };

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
    cd build
    $CC $CFLAGS $(pkg-config --cflags gtk+-3.0 gtk-layer-shell-0 gio-2.0 gio-unix-2.0) \
      -o dicons dicons.c \
      $(pkg-config --libs gtk+-3.0 gtk-layer-shell-0 gio-2.0 gio-unix-2.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/dicons $out/bin/dicons
    runHook postInstall
  '';

  meta = {
    description = "Show files from the Desktop directory as icons on the desktop (wlroots layer-shell)";
    homepage = "https://github.com/Geronymos/desktop-icons";
    license = lib.licenses.gpl3Only;
    mainProgram = "dicons";
    platforms = lib.platforms.linux;
  };
}
