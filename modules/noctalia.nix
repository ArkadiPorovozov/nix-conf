{
  pkgs,
  ...
}:
let
  # Noctalia закреплена на 5.6.0 НАМЕРЕННО.
  # src и version прописаны здесь жёстко, поэтому `nix flake update`
  # (обновление nixpkgs) не сдвинет Noctalia: обновление только ручной
  # правкой этого файла. Патч ниже рассчитан ровно на исходники 5.6.0.
  noctalia = pkgs.noctalia.overrideAttrs (old: {
    version = "5.6.0";
    src = pkgs.fetchFromGitHub {
      owner = "noctalia-dev";
      repo = "noctalia";
      tag = "v5.6.0";
      hash = "sha256-3Bt4df3TM7shQGxQbSDBjYk74oemNvRl4KT3DmLZGF4=";
    };
    # Квадратит слайдеры, тоглы, скроллбары и прогресс-бары:
    # их радиусы были захардкожены как «пилюли» и игнорировали
    # corner_radius_scale = 0 (upstream issue #5322).
    #
    # Патч заворачиваем в builtins.toFile: путь внутри flake-source меняется
    # от любого коммита в репозитории, и тогда Nix считал derivation новой и
    # пересобирал Noctalia КАЖДЫЙ раз. toFile адресует файл по содержимому —
    # пересборка только когда реально меняется сам патч.
    patches = (old.patches or [ ]) ++ [
      (builtins.toFile "noctalia-square.patch" (builtins.readFile ../pkgs/noctalia-square.patch))
    ];
    # nixpkgs собирает Noctalia вместе со всем набором тестов (~1200 целей)
    # и ещё прогоняет их в checkPhase. На VM это очень долго и забивает диск,
    # из-за чего линковка падала с "No space left on device". Нам тесты не
    # нужны — отключаем.
    mesonFlags = [ "-Dtests=disabled" ];
    doCheck = false;
  });
in
{
  # Noctalia — Wayland-шелл (бар, лаунчер, уведомления, локскрин, обои).
  # Автозапуск прописан в home/eblan/niri.nix.
  environment.systemPackages = [ noctalia ];
}
