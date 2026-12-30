{
  lib,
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
{
  services.zapret = {
    enable = true;

    # Набор из документации zapret для TLS 1.2/1.3: fake-пакет с битой
    # последовательностью + дробление ClientHello по SNI.
    params = [
      "--dpi-desync=fake,multidisorder"
      "--dpi-desync-split-pos=1,midsld"
      "--dpi-desync-fooling=badseq,md5sig"
    ];

    # Обходим только то, что реально блокируется. Остальной трафик идёт
    # напрямую (zapret не трогает чужие соединения).
    whitelist = [
      # YouTube / Google video CDN
      "youtube.com"
      "youtu.be"
      "youtube-nocookie.com"
      "ytimg.com"
      "googlevideo.com"
      "ggpht.com"
      "googleusercontent.com"
      # Discord
      "discord.com"
      "discordapp.com"
      "discordapp.net"
      "discordcdn.com"
      "discordstatus.com"
      "discord.gg"
      "discord.media"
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
