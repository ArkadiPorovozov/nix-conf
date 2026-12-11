{
  lib,
  rustPlatform,
  pkg-config,
  wrapGAppsHook4,
  gtk4,
  gtk4-layer-shell,
}:

rustPlatform.buildRustPackage {
  pname = "desktop-icons";
  version = "0.1.0";

  src = lib.cleanSource ./desktop-icons;

  # importCargoLock берёт версии и контрольные суммы прямо из Cargo.lock,
  # поэтому отдельный cargoHash не нужен.
  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ./desktop-icons/Cargo.lock;
  };

  nativeBuildInputs = [
    pkg-config
    wrapGAppsHook4
  ];

  buildInputs = [
    gtk4
    gtk4-layer-shell
  ];

  doCheck = false;

  meta = {
    description = "Win98-style desktop icons for niri (layer-shell)";
    license = lib.licenses.mit;
    mainProgram = "desktop-icons";
    platforms = lib.platforms.linux;
  };
}
