{
  config,
  lib,
  pkgs,
  ...
}:
# Zapret (github.com/bol-van/zapret) — обход DPI-блокировок РКН.
# Работает через NFQUEUE: nfqws подменяет/дробит первые пакеты TLS/QUIC,
# поэтому блокировка по SNI не срабатывает.
#
# Стратегия повторяет legacy general.bat из Flowseal/zapret-discord-youtube
# (winws.exe, без Lua): отдельные профили для YouTube/Google TLS, Discord
# media, общего Domain TLS, QUIC UDP 443 и голосового Discord UDP.
#
# Параметры зависят от провайдера. Если сайты из списков всё ещё не
# открываются — подбери набор автоматически (от root):
#
#   sudo nix-shell -p zapret iptables --command blockcheck
#
# и поправь --dpi-desync-* в services.zapret.params ниже.
let
  fakeDir = "${pkgs.zapret}/share/zapret/files/fake";

  # tls_clienthello_4pda_to.bin (284 байта) из legacy-ветки Flowseal:
  # в пакете nixpkgs этого файла нет, поэтому кладём его в store.
  tls4pda = pkgs.runCommand "zapret-tls-clienthello-4pda.bin" { } ''
    printf '%s' 'FgMBARcBAAETAwPVrVUrQsTGotVGIvMbPEH25dn0j4ZtNsRufaktQBDccCD5rt1UeZalto2N3roAq8BzXdZkQMGyarpm26D+zH8cMwAoEwITAcAswCvAMMAvwCTAI8AowCfACsAJwBTAEwCdAJwAPQA8ADUALwEAAKIAAAAMAAoAAAc0cGRhLnRvAAUABQEAAAAAACsABQQDBAMDAA0AGgAYCAQIBQgGBAEFAQIBBAMFAwIDAgIGAQYDACMAAAAKAAgABgAdABcAGAALAAIBAAAQAAsACQhodHRwLzEuMQAzACYAJAAdACDaD8GK2PFVoo8m0b5PMmHdPVk9qQXpr9vZFG31WHnWXgAxAAAAFwAA/wEAAQAALQACAQE=' | ${pkgs.coreutils}/bin/base64 -d > "$out"
  '';

  # ACTIVE_DISCORD_UDP.bin (1200 байт) из Flowseal general.bat: им же
  # подменяются STUN-пакеты голосового Discord (fake-discord/fake-stun).
  discordUdpFake = pkgs.runCommand "zapret-active-discord-udp.bin" { } ''
    printf '%s' 'xQAAAAEUVh93DRgo0u2XGqyFS2TKLaqd+swURITinVcRj8DjEGInusk86Gu9TfMAgAAEfJaoPPDyvT9zJbEiVwMGIw5Ys60gJn9QJ7/kp0KlkYWHOTFqiEucEyzVtRucADsK3x3CDdqJ8ldDvM5t13R9H0UiXhvBlhwPblimMjr7er2VOwnW4VhfgtiMmQeCB3ggCSFxwsTwonqDGjDyiV83LFNNlAVT5XkVa8SIjaNqNnLaiGY5+T6CKv/yA1Pi4VjaAGpI1Wil4sWxzBRmE3HHST3BIbCtmmcmpGCGbSaxnEUF1llZE15KbLx99uFy35osxJoC1/eoiuQJs85kOZWaSIHFaEfRxsPvpl4GXX/9mZ1JR14onVHcnMqOuF2yEULizWC6oxJ/J7kb6SjLyrbOUlM12SmiSEjpSM1pYuEy/3BKZK1qrQTftVsIlnzVEmCJhGmckXdaE3BU7pZ3pV8oPaGAVQ52wWhk9RBhDT+w0P1C7ZtyoPrrfidM18FqRl3xqQwrpkDhog/PokKqTu/rBo/rtIQYGEkOipxBNj/9FIOnni/+tM1efJtKYPa0uPa2/xCHHQuAgXTwlcawv/NmzRsV9e+1a1yk/vereIcqhya0UGc7Gn+vCmYjYdjD53doAgkmkR5H79zwbWbFMDI0J1kLJvi6w8XQwSAVHKcpB9/TTOXgd2+BnTchF5jSWGUrtPAbbdzp15kJtGKtz9w9xuj7VV2h7a934p/eKOIOdrXoVmKeH5cscGrHrNvvDCsr9brA00Z7vNmslNzBHWnagi5pXYBdaCc/JKTR+4sbpDe1a0vq4WXKOcACJ+9VJilDoRbgfEY7WazCSRsnqQgukZx0kTA8PqrtHZ3itvSYBLbd5toRdAYBFPyPsB7pszksZGwbqxRJCWx55txwXJl9FQ+cyKfawpC2BXDLbXRs6SQuew2AmajY7h5ZhYRxQgRSLDGYpjeQOvkF0mPi5dLBiHuoQX5gBHL5KWopjq6GlFusBNoX7w1zzrgc+J1VMvMCZ7Vdi2KwgOn2noKNfgVvHHxvCI6kKGpWRlH2mXXR3jF4k+q3Is3Am0Qm0WnMkMmnYsvWvnE3u1aZmwq8tNfSAK3q/myc1G62EsSersCx/AzpcFQbRecIuerm8dM9CsTtTVjCY4ZefCrfnh56RvNQA4O0R/Jt2ziZJL6qpGq2rHpJ/1mfL8QN4zSYPLiQ96pi1Sjon9XnXkdNO07klaEzVYGw4P1dA99a7QgpWtLJWim/VIYidAqlwFRGaSz49llb3veFWUSxgi1WXzel0z3XluNYt3Q/MnXU23C/YA1O90n3YFuCUJuNxK/8LDw8KAKSAh9HDcF7WlR/aEdHNu6MGY/sHj9RhqlhbtDGlkPyxhj1sZnw1Qon6XduojT/hpf8V/LSVqZ6j9wfJr2ikdZtWvebCdyStA5wUPP3px9q7oc4dt77sUZjGv3q7+8t5rDq1nSWtP2X/xMfngU4VVLLf+GMU0oOct0aocTLkDVxvl75FSFulQg5FDZSYtDScfw9ZYI7qoLd7zguGEXM/MyPgGT4BOEGwvJ7QsaEX1Nq4/F7F0bY6HS1touHSVGx' | ${pkgs.coreutils}/bin/base64 -d > "$out"
  '';

  hostsFile = name: domains:
    pkgs.writeText "zapret-hosts-${name}" (lib.concatStringsSep "\n" domains + "\n");

  googleDomains = [
    # YouTube / Google video CDN (list-google.txt из Flowseal)
    "youtube.com"
    "youtu.be"
    "youtube-nocookie.com"
    "youtubekids.com"
    "ytimg.com"
    "ytimg.l.google.com"
    "yt3.ggpht.com"
    "yt4.ggpht.com"
    "yt3.googleusercontent.com"
    "googlevideo.com"
    "ggpht.com"
    "googleusercontent.com"
    "youtubei.googleapis.com"
    "youtube.googleapis.com"
    "youtubeembeddedplayer.googleapis.com"
    "youtube-ui.l.google.com"
    "wide-youtube.l.google.com"
    "yt-video-upload.l.google.com"
    "jnn-pa.googleapis.com"
    "play.google.com"
    "fonts.googleapis.com"
    "gstatic.com"
    "www.gstatic.com"
    "google.ru"
    "stable.dl2.discordapp.net"
  ];

  generalDomains = [
    # Cloudflare / ECH из list-general.txt Flowseal
    "cloudflare-ech.com"
    "encryptedsni.com"
    "cloudflareaccess.com"
    "cloudflareapps.com"
    "cloudflarebolt.com"
    "cloudflareclient.com"
    "cloudflareinsights.com"
    "cloudflareok.com"
    "cloudflarepartners.com"
    "cloudflareportal.com"
    "cloudflarepreview.com"
    "cloudflareresolve.com"
    "cloudflaressl.com"
    "cloudflarestatus.com"
    "cloudflarestorage.com"
    "cloudflarestream.com"
    "cloudflaretest.com"
    "cloudfront.net"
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

  googleHosts = hostsFile "google" googleDomains;
  generalHosts = hostsFile "general" generalDomains;
  qnum = toString config.services.zapret.qnum;
in
{
  services.zapret = {
    enable = true;

    # Legacy nfqws умеет несколько профилей в одном процессе через --new.
    # Порядок важен: сначала более специфичные YouTube/Discord media,
    # затем общий Domain TLS, потом UDP QUIC и голос Discord.
    params = [
      # --- YouTube / Google, TCP 443 ---
      # Аналог профиля "Youtube" из Flowseal general.bat:
      # multisplit:pos=1:seqovl=681:seqovl_pattern=tls_google:ip_id=zero
      "--filter-tcp=443"
      "--hostlist=${googleHosts}"
      "--ip-id=zero"
      "--dpi-desync=multisplit"
      "--dpi-desync-split-pos=1"
      "--dpi-desync-split-seqovl=681"
      "--dpi-desync-split-seqovl-pattern=@${fakeDir}/tls_clienthello_www_google_com.bin"
      "--new"

      # --- Discord media, TLS ---
      # Альтернативные порты Discord (как в Flowseal); они ставятся в NFQUEUE
      # отдельными правилами firewall внизу модуля. На 443 discord.media
      # обрабатывается общим профилем Domain TLS.
      "--filter-tcp=2053,2083,2087,2096,8443"
      "--hostlist-domains=discord.media"
      "--dpi-desync=multisplit"
      "--dpi-desync-split-pos=1"
      "--dpi-desync-split-seqovl=681"
      "--dpi-desync-split-seqovl-pattern=@${fakeDir}/tls_clienthello_www_google_com.bin"
      "--new"

      # --- Domain TLS: остальные Discord/сайты, TCP 80/443 ---
      # Аналог профиля "Domain TLS":
      # multisplit:pos=1:seqovl=568:seqovl_pattern=tls_4pda
      "--filter-tcp=80,443"
      "--hostlist=${generalHosts}"
      "--dpi-desync=multisplit"
      "--dpi-desync-split-pos=1"
      "--dpi-desync-split-seqovl=568"
      "--dpi-desync-split-seqovl-pattern=@${tls4pda}"
      "--new"

      # --- QUIC UDP 443 ---
      # Аналог "Domain Quic": fake QUIC Initial 6 раз.
      # Важно: legacy nfqws выбирает профиль ДО разбора полезной нагрузки,
      # поэтому --filter-l7=quic или --hostlist для первого UDP-пакета не
      # сработают (L7/SNI ещё неизвестны). fakeknown сам применяет fake только
      # к распознанному QUIC Initial, остальные UDP 443 идут без изменений.
      "--filter-udp=443"
      "--dpi-desync=fakeknown"
      "--dpi-desync-repeats=6"
      "--dpi-desync-fake-quic=@${fakeDir}/quic_initial_www_google_com.bin"
      "--new"

      # --- Discord Voice / STUN UDP ---
      # Аналог "Discord Voice": fake Discord IP discovery / STUN 6 раз.
      # Без --filter-l7 по той же причине: иначе первый пакет голосового
      # соединения не попадёт в профиль. fakeknown применяет fake только к
      # распознанным Discord IP discovery и STUN, RTP/прочее не трогает.
      "--filter-udp=19294-19344,50000-50100"
      "--dpi-desync=fakeknown"
      "--dpi-desync-repeats=6"
      "--dpi-desync-fake-discord=@${discordUdpFake}"
      "--dpi-desync-fake-stun=@${discordUdpFake}"
    ];

    # Списки доменов заданы в самих профилях выше (у каждого профиля свой
    # --hostlist), поэтому общий whitelist модуля оставляем пустым.
    whitelist = [ ];

    # Профиль Domain TLS обрабатывает и HTTP (80), как в Flowseal general.bat.
    httpSupport = true;

    # Голос Discord идёт по UDP 50000-50100 / 19294-19344, QUIC — UDP 443.
    udpSupport = true;
    udpPorts = [
      "443"
      "19294:19344"
      "50000:50100"
    ];
  };

  # Модуль services.zapret ставит в NFQUEUE только TCP 443/80 и UDP из udpPorts.
  # Альтернативные TCP-порты Discord media (2053/2083/2087/2096/8443) нужно
  # добавить отдельно, иначе профиль Discord Media никогда не сработает.
  networking.firewall.extraCommands = lib.mkAfter ''
    ip46tables -t mangle -I POSTROUTING -p tcp -m multiport --dports 2053,2083,2087,2096,8443 -m mark ! --mark 0x40000000/0x40000000 -j NFQUEUE --queue-num ${qnum} --queue-bypass
  '';

  # nfqws иногда падает/перезапускается — не ждём долго между попытками.
  systemd.services.zapret.serviceConfig.RestartSec = lib.mkDefault 2;
}
