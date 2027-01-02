{ lib, stdenv, pkg-config, glib, json-glib }:

# Игры из Steam всегда открываются на рабочем столе "2" в Niri: лёгкий
# C-демон (GLib + json-glib) слушает Niri IPC EventStream, определяет
# игровые окна по окружению Steam в /proc/<pid> (SteamAppId/SteamGameId/
# STEAM_COMPAT_APP_ID) и переносит их на стол "2" через MoveWindowToWorkspace.
stdenv.mkDerivation {
  pname = "win98-steamws";
  version = "win98-1";

  src = ./steamws.c;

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
      -o win98-steamws $src \
      $(pkg-config --libs glib-2.0 json-glib-1.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 win98-steamws $out/bin/win98-steamws
    runHook postInstall
  '';

  meta = {
    description = "Open Steam game windows on Niri workspace \"2\"";
    license = lib.licenses.mit;
    mainProgram = "win98-steamws";
    platforms = lib.platforms.linux;
  };
}
