{
  lib,
  craneLib,
  pkg-config,
  wrapGAppsHook4,
  gtk4,
  gtk4-layer-shell,
  # Сколько rustc запускать параллельно. На слабой VM (2-4 ГБ) больше 2
  # уводит сборку в swap и она становится дольше. Поднять: передать
  #   cargoJobs = "8"
  cargoJobs ? "2",
}:

let
  # Общая часть для обеих дериваций. crane сам выкидывает из src всё, кроме
  # Cargo.toml/Cargo.lock, поэтому правка src/main.rs не инвалидирует
  # кэш зависимостей.
  common = {
    pname = "desktop-icons";
    version = "0.1.0";

    src = lib.cleanSource ./desktop-icons;
    cargoLock = ./desktop-icons/Cargo.lock;

    nativeBuildInputs = [
      pkg-config
    ];

    buildInputs = [
      gtk4
      gtk4-layer-shell
    ];

    doCheck = false;

    env.CARGO_BUILD_JOBS = cargoJobs;

    meta = {
      description = "Win98-style desktop icons for niri (layer-shell)";
      license = lib.licenses.mit;
      mainProgram = "desktop-icons";
      platforms = lib.platforms.linux;
    };
  };

  # Шаг 1: только зависимости. Лежит в /nix/store и переиспользуется, пока
  # не меняются Cargo.toml/Cargo.lock.
  deps = craneLib.buildDepsOnly common;
in
{
  inherit deps;

  # Шаг 2: сам бинарник. При изменении main.rs компилируется только он,
  # gtk4/glib/serde из deps уже готовы.
  package = craneLib.buildPackage (
    common
    // {
      cargoArtifacts = deps;
      # hook нужен только финальному бинарнику, не кэшу зависимостей
      nativeBuildInputs = common.nativeBuildInputs ++ [ wrapGAppsHook4 ];
    }
  );
}