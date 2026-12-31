{ lib, stdenv, pkg-config, glib, json-glib }:

# Запоминание размеров окон Niri по app_id и восстановление их при следующем
# открытии. Лёгкий C-демон (GLib + json-glib) слушает Niri IPC EventStream,
# хранит состояние в ~/.local/state/win98-winsize.state.
stdenv.mkDerivation {
  pname = "win98-winsize";
  version = "win98-1";

  src = ./winsize.c;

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
      -o win98-winsize $src \
      $(pkg-config --libs glib-2.0 json-glib-1.0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 win98-winsize $out/bin/win98-winsize
    runHook postInstall
  '';

  meta = {
    description = "Remember and restore Niri window sizes per application";
    license = lib.licenses.mit;
    mainProgram = "win98-winsize";
    platforms = lib.platforms.linux;
  };
}
