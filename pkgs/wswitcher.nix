{ lib, stdenv, pkg-config, wrapGAppsHook3, glib, gtk3, gtk-layer-shell, json-glib }:

# Всплывающий переключатель рабочих столов Niri: GTK3 + gtk-layer-shell
# (слой TOP, правый край по центру экрана, клавиатуру не забирает).
# Читает Niri IPC EventStream и на смену стола на пару секунд показывает
# компактное Win98-меню: только номера занятых столов, без списка окон и
# без пустых столов.
stdenv.mkDerivation {
  pname = "wswitcher";
  version = "win98-1";

  src = ./wswitcher.c;

  dontUnpack = true;

  nativeBuildInputs = [
    pkg-config
    wrapGAppsHook3
  ];

  buildInputs = [
    glib
    gtk3
    gtk-layer-shell
    json-glib
  ];

  buildPhase = ''
    runHook preBuild
    mkdir -p build
    cp $src build/wswitcher.c
    $CC $CFLAGS \
      $(pkg-config --cflags gtk+-3.0 gtk-layer-shell-0 json-glib-1.0) \
      -o build/wswitcher build/wswitcher.c \
      $(pkg-config --libs gtk+-3.0 gtk-layer-shell-0 json-glib-1.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/wswitcher $out/bin/wswitcher
    runHook postInstall
  '';

  meta = {
    description = "Win98-style Alt+Tab / Mod+Tab switcher overlay for Niri (gtk-layer-shell)";
    license = lib.licenses.mit;
    mainProgram = "wswitcher";
    platforms = lib.platforms.linux;
  };
}
