{
  config,
  lib,
  pkgs,
  ...
}:
let
  # greet98 — консольный greeter на C вместо tuigreet (Rust): собирается
  # за секунды, рисует Win98-рамку +--+ и ASCII-фон (стили 4/6/10).
  greet98 = pkgs.callPackage ../pkgs/greet98.nix {
    sessionCommand = "${config.programs.niri.package}/bin/niri-session";
  };
  # Monocraft для TTY: greeter рисует в консоли, а не через Wayland/fontconfig.
  monocraftConsole = pkgs.callPackage ../pkgs/monocraft-console.nix { };
in
{
  # --- Niri ----------------------------------------------------------------
  programs.niri = {
    enable = true;
    # файловый пикер через gtk-портал, без nautilus
    useNautilus = false;
  };

  # X11-приложения через xwayland-satellite (niri >= 25.08 сам его поднимает)
  environment.systemPackages = [ pkgs.xwayland-satellite ];

  # GVfs: корзина, сеть, съёмные диски и метаданные в PCManFM/GTK.
  services.gvfs.enable = true;
  # udisks2: безопасное монтирование NTFS/exFAT (общий диск D: с Windows)
  # из PCManFM и через udisksctl; пакет udisks несёт ntfs-3g/exfat.
  services.udisks2.enable = true;

  # Мышь (09da:f613): боковые кнопки отдаются системе как F13/F14, чтобы их
  # можно было назначить на Push-to-Talk в Discord (сама Discord боковые
  # кнопки мыши в PTT не принимает). keyd: mouse2 = BTN_EXTRA (Mouse5) -> F13,
  # mouse1 = BTN_SIDE (Mouse4) -> F14. keyd работает на уровне evdev/uinput,
  # поэтому F13/F14 видят и XWayland, и нативный Wayland. Левая/правая/
  # средняя кнопки и прокрутка не меняются.
  services.keyd = {
    enable = true;
    keyboards.mouse = {
      ids = [ "m:09da:f613" ];
      settings.main = {
        mouse1 = "f14";
        mouse2 = "f13";
      };
    };
  };
  hardware.uinput.enable = true;

  security.rtkit.enable = true;

  # --- звук -----------------------------------------------------------------
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    # 32-битный ALSA-плагин нужен только 32-битным приложениям (Steam/Wine из extras).
    alsa.support32Bit = config.my.extras.enable;
    pulse.enable = true;
  };

  # --- логин ----------------------------------------------------------------
  # greet98 спрашивает логин/пароль, затем от имени пользователя запускает
  # niri-session. Нельзя запускать niri-session напрямую от greeter —
  # тогда сессия открывается под системным пользователем greeter.
  services.greetd = {
    enable = true;
    # Текстовый greeter на tty1: без системных boot-логов поверх TUI.
    useTextGreeter = true;
    settings = {
      default_session = {
        command = "${greet98}/bin/greet98";
        user = "greeter";
      };
    };
  };

  # Каталог для запоминания последнего логина (greet98 пишет его после
  # успешного StartSession). Пользователь greeter создаётся модулем greetd.
  systemd.tmpfiles.rules = [
    "d /var/cache/greet98 0755 greeter greeter -"
  ];

  # Консольный шрифт для TTY-логина: Monocraft 12x24 (PSF2), плюс палитра
  # консоли под Win98Dark: синие/голубые/фиолетовые слоты заменены серым,
  # чтобы в логине не было синих оттенков.
  console.packages = [ monocraftConsole ];
  console.font = "${monocraftConsole}/share/consolefonts/monocraft-12x24.psfu";
  # Слоты 5, 6, 12, 13 и 14 — оттенки серого/белого для снежинок
  # greet98 (от #ffffff до #555555), без синего.
  console.colors = [
    "000000"
    "aa0000"
    "00a800"
    "a0a000"
    "555555"
    "8a8a8a"
    "bdbdbd"
    "a0a0a0"
    "3a3a3a"
    "ff5555"
    "55ff55"
    "ffff55"
    "6f6f6f"
    "d8d8d8"
    "f0f0f0"
    "ffffff"
  ];

  # `nixos-rebuild switch` не должен убивать текущую графическую сессию.
  # При каждом изменении systemPackages/шрифтов меняется окружение юнита
  # greetd, и по умолчанию его перезапускают — вместе с ним умирает greeter
  # и весь niri, поэтому терминал выкидывает в TTY. Запрещаем рестарт:
  # новый greeter подхватится при следующем входе/ребуте.
  systemd.services.greetd.restartIfChanged = false;
  systemd.services.greetd.stopIfChanged = false;

  # Вторая консоль (Ctrl+Alt+F2) с обычным входом: greetd занимает tty1,
  # поэтому явно запускаем getty на tty2 — иначе переключиться некуда
  # и ввести команды/посмотреть `top` нельзя.
  systemd.targets.getty.wants = [ "getty@tty2.service" ];

  # --- периферия ------------------------------------------------------------
  services.upower.enable = true;
  services.power-profiles-daemon.enable = true;

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.blueman.enable = true;

  # --- шрифты / окружение ---------------------------------------------------
  # Monocraft — основной системный шрифт (с кириллицей). Terminus и прочие
  # битмап-шрифты убраны: именно они вместе с выключенным сглаживанием
  # давали «рваные» пиксельные буквы. Monocraft остаётся везде, но рисуется
  # с обычным сглаживанием FreeType, а не 1-битными bitmap-глифами.
  fonts.packages = with pkgs; [
    monocraft
    nerd-fonts.jetbrains-mono
    noto-fonts
    noto-fonts-color-emoji
  ];

  # Сглаживание включено, встроенные битмапы запрещены: буквы Monocraft
  # гладкие, без ступенек и без подмены на пиксельный bitmap-фолбэк.
  fonts.fontconfig = {
    antialias = true;
    hinting.enable = true;
    hinting.style = "slight";
    allowBitmaps = false;
    useEmbeddedBitmaps = false;
    defaultFonts = {
      sansSerif = [ "Monocraft" ];
      serif = [ "Monocraft" ];
      monospace = [ "Monocraft" ];
      emoji = [ "Noto Color Emoji" ];
    };
    # VSCodium/Electron рисует весь UI через font-family:
    # system-ui, "Ubuntu", "Droid Sans", sans-serif. Без явного алиаса
    # Chromium для system-ui берёт Noto Sans — часть интерфейса выпадает
    # из Monocraft. Этих семейств в системе нет, так что алиасы безопасны.
    aliases = {
      "system-ui".prefer = [ "Monocraft" ];
      "Ubuntu".prefer = [ "Monocraft" ];
      "Droid Sans".prefer = [ "Monocraft" ];
      # Остальные имена из CSS-стека Electron/Chromium и GTK-тем. Если
      # какого-то из них нет, Chromium рисует часть UI запасным шрифтом —
      # отсюда «не везде Monocraft».
      "Segoe UI".prefer = [ "Monocraft" ];
      "-apple-system".prefer = [ "Monocraft" ];
      "BlinkMacSystemFont".prefer = [ "Monocraft" ];
      "Roboto".prefer = [ "Monocraft" ];
      "Helvetica Neue".prefer = [ "Monocraft" ];
      "Helvetica".prefer = [ "Monocraft" ];
      "Arial".prefer = [ "Monocraft" ];
      "Liberation Sans".prefer = [ "Monocraft" ];
      "DejaVu Sans".prefer = [ "Monocraft" ];
      "Noto Sans".prefer = [ "Monocraft" ];
      "Cantarell".prefer = [ "Monocraft" ];
      "Inter".prefer = [ "Monocraft" ];
      # Spotify/Encore: его семейства тоже сводим к Monocraft (в CSS он
      # дополнительно принудительно задан в spicetify/user.css).
      "SpotifyMix".prefer = [ "Monocraft" ];
      "SpotifyMixUI".prefer = [ "Monocraft" ];
      "SpotifyMixUITitle".prefer = [ "Monocraft" ];
      "CircularSp".prefer = [ "Monocraft" ];
      "CircularSp-Arab".prefer = [ "Monocraft" ];
      "CircularSp-Hebr".prefer = [ "Monocraft" ];
      "CircularSp-Cyrl".prefer = [ "Monocraft" ];
      "CircularSp-Grek".prefer = [ "Monocraft" ];
      "CircularSp-Deva".prefer = [ "Monocraft" ];
    };
  };

  programs.dconf.enable = true;
  # запускать обычные linux-бинарники без упаковки
  programs.nix-ld.enable = true;

  # Noctalia открывает терминальные .desktop-файлы через $TERMINAL
  environment.sessionVariables.TERMINAL = "xfce4-terminal";
  # Electron/Chromium (VSCodium, Spotify) — через XWayland: на нативном
  # Wayland они рисуют свои скругления и синие CSD-рамки, а на X11 окно
  # прямоугольное и берёт GTK-тему (Win98Dark, без радиусов).
  environment.sessionVariables.ELECTRON_OZONE_PLATFORM_HINT = "x11";
  # принудительно тянем нашу тему в GTK-программы
  environment.sessionVariables.GTK_THEME = "Win98Dark";
}
