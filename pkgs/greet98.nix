{ lib, stdenv, sessionCommand ? "/run/current-system/sw/bin/niri-session" }:

# greet98 — лёгкий консольный greeter для greetd на чистом C (без Rust):
# Win98-рамка +--+, Monocraft TTY-шрифт, часы и ASCII-фон (стили 4/6/10).
# Собирается одним вызовом cc за секунды и не тянет cargo/rustc.
stdenv.mkDerivation {
  pname = "greet98";
  version = "1.0";

  src = ./greet98.c;

  dontUnpack = true;

  buildPhase = ''
    runHook preBuild
    $CC $CFLAGS -std=gnu11 -Wall -Wextra \
      -DSESSION_CMD='"${sessionCommand}"' \
      -o greet98 $src $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 greet98 $out/bin/greet98
    runHook postInstall
  '';

  meta = {
    description = "Tiny Win98-style console greeter for greetd with NixOS ASCII snowflake";
    license = lib.licenses.mit;
    mainProgram = "greet98";
    platforms = lib.platforms.linux;
  };
}
