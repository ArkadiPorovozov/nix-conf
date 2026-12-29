# Необязательные приложения. Модуль подключён только в профилях
# nixos-extras / vm-extras, поэтому без EXTRAS=1 ничего этого нет.
{
  pkgs,
  ...
}:
let
  # LuaTools под Linux — это не пакет из nixpkgs, а установщик
  # slsteam-moon + Lumen + плагина. Скрипт запускается уже после первого
  # старта Steam и ставит стек в домашний каталог пользователя.
  luatoolsMoon = pkgs.callPackage ../pkgs/luatools-moon.nix { };

  # Пакеты, пропущенные установщиком после 10 ошибок (генерируется install.sh).
  skippedPkgs = import ../hosts/nixos/skip-packages.nix;
  keepPkg =
    p:
    let
      n = p.name or "";
      pn = p.pname or "";
    in
    !(builtins.any (s: s == n || s == pn) skippedPkgs);
in
{
  # Маркер для базовых модулей: 32-битные библиотеки (Mesa/ALSA) нужны только
  # с extras, без них образ/загрузка заметно легче.
  my.extras.enable = true;

  # Steam сам включает 32-битную графику и steam-hardware.
  programs.steam.enable = true;

  environment.systemPackages = pkgs.lib.filter keepPkg (with pkgs; [
    discord
    pineconemc
    # PhotoCraft — бесплатный фоторедактор в духе Photoshop на чистом Rust
    # (слои, маски, PSD/PSB, кисти, текст); из ArtCraft/Craft Apps.
    photocraft
    luatoolsMoon
  ]);

  # VSCord (Discord Rich Presence для VSCodium). Через sharedModules,
  # чтобы не трогать основной home-конфиг.
  home-manager.sharedModules = [
    {
      programs.vscodium.profiles.default.extensions = [
        pkgs.vscode-extensions.leonardssh.vscord
      ];
    }
  ];
}
