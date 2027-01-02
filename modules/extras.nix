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

  # OpenH264 2.7.0 для Discord. Discord ждёт именно ABI .8 (soversion 8 в
  # meson.build 2.7.0), но скачать официальный бинарник с
  # ciscobinary.openh264.org не получается (403), а без него в libffmpeg нет
  # H.264-декодера (только обёртка libopenh264). Собираем библиотеку в Nix,
  # подменяем её sha256 в OpenH264 pin внутри _app.asar и кладём тот же файл
  # в кэш Discord через activation в home-manager (см. sharedModules ниже).
  openh264 = pkgs.openh264.overrideAttrs (old: {
    version = "2.7.0";
    src = pkgs.fetchFromGitHub {
      owner = "cisco";
      repo = "openh264";
      rev = "v2.7.0";
      hash = "sha256-Elcd//UfC928mFXBwYN3L/+XegZ5aXoa/he/2Qw7YaQ=";
    };
    # FreeBSD-патч из nixpkgs уже есть в 2.7.0.
    patches = [ ];
  });

  discordBase = pkgs.discord.override { withVencord = true; };
  discordUnwrapped = discordBase.passthru.unwrappedDiscord.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      # Патчим sha256 OpenH264 pin в _app.asar (он лежит там после
      # withVencord: app.asar — shim, оригинал — _app.asar).
      openh264_hash="$(${pkgs.coreutils}/bin/sha256sum ${openh264}/lib/libopenh264.so.8 | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
      for asar in $out/opt/*/resources/_app.asar; do
        ${pkgs.nodejs}/bin/node - "$asar" "$openh264_hash" <<'JS'
const fs = require("fs");
const [path, newHash] = process.argv.slice(2);
const needle = Buffer.from("1522f873a482923c5ec018a4415e1866898197528828c50f90fd300c94620df3");
const data = fs.readFileSync(path);
const at = data.indexOf(needle);
if (at < 0 || data.indexOf(needle, at + 1) >= 0) {
  throw new Error(`expected exactly one OpenH264 pin hash in ''${path}`);
}
fs.writeFileSync(
  path,
  Buffer.concat([
    data.subarray(0, at),
    Buffer.from(newHash.trim()),
    data.subarray(at + needle.length),
  ]),
);
JS
      done
    '';
  });
  discord = pkgs.discord.override {
    withVencord = true;
    unwrappedDiscord = discordUnwrapped;
  };
in
{
  # Маркер для базовых модулей: 32-битные библиотеки (Mesa/ALSA) нужны только
  # с extras, без них образ/загрузка заметно легче.
  my.extras.enable = true;

  # Steam сам включает 32-битную графику и steam-hardware.
  programs.steam.enable = true;

  environment.systemPackages = pkgs.lib.filter keepPkg (with pkgs; [
    # Патченный Discord с Vencord (плагины, темы, фиксы) и OpenH264 2.7.0
    # из Nix (см. let выше). Обычный pkgs.discord — ванильный клиент без модов.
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
    (
      { config, lib, pkgs, ... }:
      {
        programs.vscodium.profiles.default.extensions = [
          pkgs.vscode-extensions.leonardssh.vscord
        ];

        # OpenH264 в кэше Discord: приложение проверяет sha256 (пропатчен в
        # _app.asar на эту же библиотеку) и только тогда передаёт
        # --enable-libopenh264 --openh264-library-path. Файл должен быть
        # обычным (не symlink): GNU install сам разыменовывает источник
        # (опции -L у install нет).
        home.activation.installDiscordOpenH264 =
          lib.hm.dag.entryAfter [ "linkGeneration" ] ''
            openh264_file="${config.xdg.configHome}/discord/discord_asset_cache/openh264/libopenh264-2.7.0-linux64.8.so"
            ${pkgs.coreutils}/bin/rm -f "$openh264_file"
            ${pkgs.coreutils}/bin/install -Dm444 \
              ${openh264}/lib/libopenh264.so.8 \
              "$openh264_file"
          '';

        # Манифесты LuaTools, перенесённые с Windows (luatools/manifests/):
        # докладываем отсутствующие <appid>.lua в config/stplug-in нативного
        # Steam. Существующие файлы не трогаем — их может обновлять плагин.
        home.activation.installLuaToolsManifests =
          lib.hm.dag.entryAfter [ "linkGeneration" ] ''
            for steam_dir in "$HOME/.steam/steam" "$HOME/.steam/debian-installation" "$HOME/.local/share/Steam"; do
              [ -d "$steam_dir" ] || continue
              ${pkgs.coreutils}/bin/mkdir -p "$steam_dir/config/stplug-in"
              for src in ${../luatools/manifests}/*.lua; do
                [ -f "$src" ] || continue
                dst="$steam_dir/config/stplug-in/$(${pkgs.coreutils}/bin/basename "$src")"
                if [ ! -e "$dst" ]; then
                  ${pkgs.coreutils}/bin/cp "$src" "$dst"
                fi
              done
            done
          '';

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
