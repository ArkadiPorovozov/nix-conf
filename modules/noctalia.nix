{
  pkgs,
  ...
}:
{
  # Noctalia закреплена на 5.6.0 НАМЕРЕННО.
  # src и version прописаны здесь жёстко, поэтому `nix flake update`
  # (обновление nixpkgs) не сдвинет Noctalia: обновление только ручной
  # правкой этого файла. Патч ниже рассчитан ровно на исходники 5.6.0.
  #
  # Overlay нужен, чтобы home-manager видел тот же самый пропатченный пакет
  # (из него собирается systemd user service noctalia.service).
  nixpkgs.overlays = [
    (
      final: prev:
      let
        noctalia = prev.noctalia.overrideAttrs (old: {
          version = "5.6.0";
          src = prev.fetchFromGitHub {
            owner = "noctalia-dev";
            repo = "noctalia";
            tag = "v5.6.0";
            hash = "sha256-3Bt4df3TM7shQGxQbSDBjYk74oemNvRl4KT3DmLZGF4=";
          };
          # Квадратит слайдеры, тоглы, скроллбары и прогресс-бары:
          # их радиусы были захардкожены как «пилюли» и игнорировали
          # corner_radius_scale = 0 (upstream issue #5322).
          # Плюс компактное уведомление о скриншоте: только путь и кнопка
          # «Открыть» (PCManFM с выделенным файлом), таймер 3 с, замена прошлого.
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
          # -O2 вместо -O3 из release: заметно быстрее и легче компиляция
          # (~1200 C++ файлов) на слабой VM при почти той же скорости UI.
          mesonFlags = [ "-Dtests=disabled" "-Doptimization=2" ];
          doCheck = false;
        });
        # libfm 1.4.1: ExoIconView в PCManFM не рисует рамку выделения
        # (используется только background-color рендерера текста). Патч
        # рисует Win98Dark-пунктирную белую рамку вокруг выбранного элемента.
        # Второй патч делает компактнее подпись вкладки и её кнопку закрытия
        # (тонкий x рисует тема Win98Dark).
        libfm = prev.libfm.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [
            (builtins.toFile "libfm-selection.patch" (builtins.readFile ../pkgs/libfm-selection.patch))
            (builtins.toFile "libfm-tabs.patch" (builtins.readFile ../pkgs/libfm-tabs.patch))
            (builtins.toFile "libfm-undo.patch" (builtins.readFile ../pkgs/libfm-undo.patch))
            (builtins.toFile "libfm-desktop-ini.patch" (builtins.readFile ../pkgs/libfm-desktop-ini.patch))
          ];
          # Shared file-move undo journal: dicons and libfm compile the same
          # header/source pair so Ctrl+Z in either app sees the same history.
          postPatch = (old.postPatch or "") + ''
            cp ${../pkgs/fundo.h} src/base/fundo.h
            cp ${../pkgs/fm-file-undo.c} src/base/fm-file-undo.c
          '';
        });
        # PCManFM 1.4.0 не умеет выделять файл из командной строки и не
        # поддерживает org.freedesktop.FileManager1. Патч добавляет
        # --select-file=FILE: открыть папку файла и выделить сам файл.
        pcmanfm = (prev.pcmanfm.override { inherit libfm; }).overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [
            (builtins.toFile "pcmanfm-select.patch" (builtins.readFile ../pkgs/pcmanfm-select.patch))
            (builtins.toFile "pcmanfm-undo.patch" (builtins.readFile ../pkgs/pcmanfm-undo.patch))
          ];
        });
      in
      {
        inherit libfm noctalia pcmanfm;
      }
    )
  ];

  # Noctalia — Wayland-шелл (бар, лаунчер, уведомления, локскрин, обои).
  # Автозапуск и автоперезапуск — systemd user service в home/eblan/default.nix.
  environment.systemPackages = [ pkgs.noctalia ];
}
