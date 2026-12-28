{ lib, stdenv, pkg-config, wrapGAppsHook3, glib, gtk3, gtk-layer-shell, noctalia, niri, systemd }:

# Win98-style shutdown dialog for Niri on Mod+Shift+Delete:
# GTK3 + gtk-layer-shell (layer OVERLAY, fullscreen transparent surface with
# a centered dialog). Restart needs one red-label confirmation; Shut Down
# needs two (red "Shut Down" -> red "Request Shut Down" -> poweroff).
# Actions use absolute store paths (no shell/PATH dependence):
#   Lock         -> noctalia msg session lock
#   Log Off      -> niri msg action quit --skip-confirmation
#   Suspend      -> noctalia msg session lock-and-suspend
#   Restart      -> systemctl reboot
#   Shut Down    -> systemctl poweroff
stdenv.mkDerivation {
  pname = "win98-powermenu";
  version = "win98-1";

  src = ./powermenu.c;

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
    cp $src build/powermenu.c
    $CC $CFLAGS \
      -DNOCTALIA_BIN='"${noctalia}/bin/noctalia"' \
      -DNIRI_BIN='"${niri}/bin/niri"' \
      -DSYSTEMCTL_BIN='"${systemd}/bin/systemctl"' \
      $(pkg-config --cflags gtk+-3.0 gtk-layer-shell-0) \
      -o build/win98-powermenu build/powermenu.c \
      $(pkg-config --libs gtk+-3.0 gtk-layer-shell-0) $LDFLAGS
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/win98-powermenu $out/bin/win98-powermenu
    runHook postInstall
  '';

  meta = {
    description = "Win98-style shutdown menu dialog for Niri (GTK3 + gtk-layer-shell)";
    license = lib.licenses.mit;
    mainProgram = "win98-powermenu";
    platforms = lib.platforms.linux;
  };
}
