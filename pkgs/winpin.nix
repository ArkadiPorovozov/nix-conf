{ lib, stdenv, pkg-config, glib, json-glib }:

# Закрепление окна Niri поверх остальных (floating) и на всех рабочих столах:
# лёгкий C-демон (GLib + json-glib) слушает Niri IPC EventStream и переносит
# закреплённые плавающие окна на активный стол своего монитора. Команда
# `win98-pin toggle` (биндится на Mod+P) переключает закрепление активного окна.
stdenv.mkDerivation {
  pname = "win98-pin";
  version = "win98-1";

  src = ./winpin.c;

  dontUnpack = true;

  nativeBuildInputs = [
    pkg-config
  ];

  buildInputs = [
    glib
    json-glib
  ];

  buildPhase = ''
    runHook preBuild
    $CC $CFLAGS \
      $(pkg-config --cflags glib-2.0 json-glib-1.0) \
      -o win98-pin $src \
      $(pkg-config --libs glib-2.0 json-glib-1.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 win98-pin $out/bin/win98-pin
    runHook postInstall
  '';

  meta = {
    description = "Pin Niri window on top / all workspaces (always-on-top emulation)";
    license = lib.licenses.mit;
    mainProgram = "win98-pin";
    platforms = lib.platforms.linux;
  };
}
