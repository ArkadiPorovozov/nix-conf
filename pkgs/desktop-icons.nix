{
  lib,
  rustPlatform,
  pkg-config,
  wrapGAppsHook4,
  gtk4,
  gtk4-layer-shell,
  # Сколько rustc запускать параллельно. На слабой VM (2-4 ГБ) больше 2
  # уводит сборку в swap и она становится дольше. Поднять: передать
  #   (pkgs.callPackage ./pkgs/desktop-icons.nix { cargoJobs = "8"; })
  cargoJobs ? "2",
}:

rustPlatform.buildRustPackage {
  pname = "desktop-icons";
  version = "0.1.0";

  src = lib.cleanSource ./desktop-icons;

  # Ограничиваем параллелизм cargo, иначе на VM кончается память.
  env.CARGO_BUILD_JOBS = cargoJobs;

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
