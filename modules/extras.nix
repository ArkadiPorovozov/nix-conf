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
    # Патченный Discord с Vencord (плагины, темы, фиксы). Обычный pkgs.discord —
    # ванильный клиент без модов; override включает встроенный Vencord.
    (discord.override { withVencord = true; })
    pineconemc
    # PhotoCraft — бесплатный фоторедактор в духе Photoshop на чистом Rust
    # (слои, маски, PSD/PSB, кисти, текст); из ArtCraft/Craft Apps.
    photocraft
    luatoolsMoon
  ]);

  # VSCord (Discord Rich Presence для VSCodium). Через sharedModules,
  # чтобы не трогать основной home-конфиг.
  home-manager.sharedModules = [
    (
      { config, lib, pkgs, ... }:
      {
        programs.vscodium.profiles.default.extensions = [
          pkgs.vscode-extensions.leonardssh.vscord
        ];

        # mutableExtensionsDir=true: Home Manager только кладёт symlink расширения,
        # а extensions.json с кэшем VSCodium должен пересобрать сам --list-extensions.
        # Штатный onChange в HM срабатывает не всегда (кэш уже совпал), поэтому
        # после линковки принудительно сбрасываем кэш и обновляем список
        # расширений — иначе VSCord лежит в каталоге, но VSCodium его не видит.
        home.activation.refreshVscodiumExtensions =
          lib.hm.dag.entryAfter [ "linkGeneration" ] ''
            codium="${config.programs.vscodium.package}/bin/codium"
            if [ -x "$codium" ]; then
              ${pkgs.coreutils}/bin/rm -f "$HOME/.vscode-oss/extensions/extensions.json" \
                "$HOME/.vscode-oss/extensions/.init-default-profile-extensions"
              ${pkgs.coreutils}/bin/timeout 20 "$codium" --list-extensions >/dev/null 2>&1 || true
            fi
          '';
      }
    )
  ];
}
