{
  config,
  lib,
  pkgs,
  ...
}:
let
  # tuigreet с Win98-рамкой +--+ (патч исходников nixpkgs-пакета).
  tuigreet = pkgs.callPackage ../pkgs/tuigreet-win98.nix { };
  # Monocraft для TTY: tuigreet рисует в консоли, а не через Wayland/fontconfig.
  monocraftConsole = pkgs.callPackage ../pkgs/monocraft-console.nix { };
  tuigreetConfig = pkgs.writeText "tuigreet-config.toml" ''
    [display]
    show_time = true
    time_format = "%a, %d %b %Y - %H:%M"
    show_title = true
    custom_title = "NixOS"

    [remember]
    username = true
    user_session = true

    [layout]
    width = 52
    window_padding = 1
    container_padding = 1
    prompt_padding = 1

    [layout.widgets]
    time_position = "top"
    status_position = "bottom"

    [layout.widgets.status_bar]
    show_session = false
    show_background = false
    show_session_status = false

    [theme]
    container = "#101010"
    border = "#3a3a3a"
    title = "#ffffff"
    greet = "#ffffff"
    time = "#a0a0a0"
    text = "#a0a0a0"
    prompt = "#a0a0a0"
    input = "#ffffff"
    action = "#a0a0a0"
    button = "#a0a0a0"

    # Фон экрана входа: статичная ASCII-снежинка NixOS тонкими серыми
    # линиями над окном логина. fps=2 — штатный минимум tuigreet,
    # без лишних перерисовок.
    [background]
    kind = "nixos"
    fps = 2

    [background.nixos]
    color = "#555555"
  '';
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
  # tuigreet спрашивает логин/пароль, затем от имени пользователя запускает
  # niri-session. Нельзя запускать niri-session напрямую от greeter —
  # тогда сессия открывается под системным пользователем greeter.
  services.greetd = {
    enable = true;
    settings = {
      default_session = {
        command = "${tuigreet}/bin/tuigreet --time --remember --remember-user-session --cmd ${config.programs.niri.package}/bin/niri-session";
        user = "greeter";
      };
    };
  };

  # Темы/раскладка tuigreet: чёрно-серый Win98Dark, без синего, компактное
  # окно 52 колонки, заголовок NixOS, рамка +--+ и ASCII-снежинка NixOS
  # над формой логина (из патча выше).
  environment.etc."tuigreet/config.toml".source = tuigreetConfig;

  # Консольный шрифт для TTY-логина: Monocraft 12x24 (PSF2), плюс палитра
  # консоли под Win98Dark: синие/голубые/фиолетовые слоты заменены серым,
  # чтобы в логине не было синих оттенков.
  console.packages = [ monocraftConsole ];
  console.font = "${monocraftConsole}/share/consolefonts/monocraft-12x24.psfu";
  console.colors = [
    "101010"
    "aa0000"
    "00a800"
    "a0a000"
    "555555"
    "a0a0a0"
    "a0a0a0"
    "a0a0a0"
    "3a3a3a"
    "ff5555"
    "55ff55"
    "ffff55"
    "555555"
    "ffffff"
    "ffffff"
    "ffffff"
  ];

  # `nixos-rebuild switch` не должен убивать текущую графическую сессию.
  # При каждом изменении systemPackages/шрифтов меняется окружение юнита
  # greetd, и по умолчанию его перезапускают — вместе с ним умирает tuigreet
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
  # Monocraft — пиксельный шрифт в стиле Minecraft (с кириллицей), теперь
  # основной системный шрифт. Terminus оставлен как fallback/для bitmap.
  fonts.packages = with pkgs; [
    terminus_font
    terminus_font_ttf
    monocraft
    nerd-fonts.jetbrains-mono
    noto-fonts
    noto-fonts-color-emoji
  ];

  # Никакого сглаживания: 1-битные буквы, как в Win98.
  fonts.fontconfig = {
    antialias = false;
    hinting.enable = true;
    hinting.style = "full";
    allowBitmaps = true;
    useEmbeddedBitmaps = true;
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
