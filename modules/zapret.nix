{
  lib,
  pkgs,
  ...
}:
# Zapret (github.com/bol-van/zapret) — обход DPI-блокировок РКН.
# Работает через NFQUEUE: nfqws подменяет/дробит первые пакеты TLS,
# поэтому блокировка по SNI не срабатывает.
#
# Параметры зависят от провайдера. Если сайты из whitelist всё ещё не
# открываются — подбери набор автоматически (от root):
#
#   sudo nix-shell -p zapret iptables --command blockcheck
#
# и вставь найденные --dpi-desync-* в services.zapret.params ниже.
let
  # tls_clienthello_4pda_to.bin (284 байта) из пресета Flowseal
  # zapret-discord-youtube. Нужен как seqovl-паттерн для multisplit.
  tls4pda = pkgs.runCommand "zapret-tls-clienthello-4pda.bin" { } ''
    printf '%s' 'FgMBARcBAAETAwPVrVUrQsTGotVGIvMbPEH25dn0j4ZtNsRufaktQBDccCD5rt1UeZalto2N3roAq8BzXdZkQMGyarpm26D+zH8cMwAoEwITAcAswCvAMMAvwCTAI8AowCfACsAJwBTAEwCdAJwAPQA8ADUALwEAAKIAAAAMAAoAAAc0cGRhLnRvAAUABQEAAAAAACsABQQDBAMDAA0AGgAYCAQIBQgGBAEFAQIBBAMFAwIDAgIGAQYDACMAAAAKAAgABgAdABcAGAALAAIBAAAQAAsACQhodHRwLzEuMQAzACYAJAAdACDaD8GK2PFVoo8m0b5PMmHdPVk9qQXpr9vZFG31WHnWXgAxAAAAFwAA/wEAAQAALQACAQE=' | ${pkgs.coreutils}/bin/base64 -d > "$out"
  '';
in
{
  services.zapret = {
    enable = true;

    # Аналог профиля "Domain TLS" из Flowseal general.bat, переписанный
    # с zapret2/Lua (winws2.exe, Windows) на legacy nfqws (zapret1, Linux):
    #   --lua-desync=multisplit:pos=1:seqovl=568:seqovl_pattern=tls_4pda
    # -> multisplit с split-pos=1, перекрытием 568 байт и тем же паттерном.
    params = [
      "--dpi-desync=multisplit"
      "--dpi-desync-split-pos=1"
      "--dpi-desync-split-seqovl=568"
      "--dpi-desync-split-seqovl-pattern=@${tls4pda}"
    ];

    # Обходим только то, что реально блокируется. Остальной трафик идёт
    # напрямую (zapret не трогает чужие соединения). Список Discord/YouTube
    # расширен по list-general.txt / list-google.txt из Flowseal.
    whitelist = [
      # YouTube / Google video CDN
      "youtube.com"
      "youtu.be"
      "youtube-nocookie.com"
      "youtubekids.com"
      "ytimg.com"
      "googlevideo.com"
      "ggpht.com"
      "googleusercontent.com"
      "youtubei.googleapis.com"
      "youtube.googleapis.com"
      "youtubeembeddedplayer.googleapis.com"
      "jnn-pa.googleapis.com"
      "play.google.com"
      "fonts.googleapis.com"
      "gstatic.com"
      # Discord (включая CDN, gateway, вложения, активности и статус)
      "discord.com"
      "discord.app"
      "discord.co"
      "discord.dev"
      "discord.design"
      "discord.gift"
      "discord.gifts"
      "discord.new"
      "discord.store"
      "discord.status"
      "discord.gg"
      "discord.media"
      "discordapp.com"
      "discordapp.net"
      "discordcdn.com"
      "discordstatus.com"
      "discord-activities.com"
      "discordactivities.com"
      "discordmerch.com"
      "discordpartygames.com"
      "discordsays.com"
      "discordsez.com"
      "dis.gd"
      "discord-attachments-uploads-prd.storage.googleapis.com"
      # Эмодзи/медиа-встраивания, которые использует Discord
      "betterttv.net"
      "frankerfacez.com"
      "ffzap.com"
      "7tv.app"
      "7tv.io"
      "klipy.com"
      "localizeapi.com"
      "live-video.net"
      # Торренты
      "rutracker.org"
      # GitHub и NixOS: если провайдер режет SNI/замедляет загрузки
      # исходников/пакетов, установщик и rebuild идут через zapret.
      "github.com"
      "codeload.github.com"
      "raw.githubusercontent.com"
      "objects.githubusercontent.com"
      "release-assets.githubusercontent.com"
      "cache.nixos.org"
      "releases.nixos.org"
      "channels.nixos.org"
    ];

    # Порт 80 (plain http) не нужен, только 443.
    httpSupport = false;
  };

  # nfqws иногда падает/перезапускается — не ждём долго между попытками.
  systemd.services.zapret.serviceConfig.RestartSec = lib.mkDefault 2;
}
