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
in
{
  # Маркер для базовых модулей: 32-битные библиотеки (Mesa/ALSA) нужны только
  # с extras, без них образ/загрузка заметно легче.
  my.extras.enable = true;

  # Steam сам включает 32-битную графику и steam-hardware.
  programs.steam.enable = true;

  environment.systemPackages = with pkgs; [
    discord
    pineconemc
    luatoolsMoon
  ];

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
