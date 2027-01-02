{
  lib,
  pkgs,
  ...
}:
# Zapret2 (github.com/bol-van/zapret2) — обход DPI-блокировок РКН.
# Работает через NFQUEUE: nfqws2 с Lua-скриптами подменяет/дробит первые
# пакеты TLS/QUIC, поэтому блокировка по SNI не срабатывает.
#
# Профили и списки повторяют стратегию `general (ALT).bat` из
# Flowseal/zapret-discord-youtube (WinDivert + winws2). Нужные Lua-скрипты,
# списки и fake-блобы лежат в zapret/ (источник: Flowseal/zapret-discord-youtube,
# commit fa154614d65b663928d8d83d5349fa538ede7713).
#
# Если сайты из списков всё ещё не открываются — подбери стратегию от root:
#
#   sudo nix-shell -p zapret2 --command blockcheck2
#
# и поправь параметры профилей в services.zapret2.profiles ниже.
let
  assets = ../zapret;

  listGoogle = "${assets}/lists/list-google.txt";
  listGeneral = "${assets}/lists/list-general.txt";
  listExtra = "${assets}/lists/list-extra.txt";
  listExclude = "${assets}/lists/list-exclude.txt";
  ipsetAll = "${assets}/lists/ipset-all.txt";
  ipsetExclude = "${assets}/lists/ipset-exclude.txt";

  # Шаблон h из Flowseal импортирует и исключения хостов, и исключения IP.
  excludeLists = [
    "--hostlist-exclude=${listExclude}"
    "--ipset-exclude=${ipsetExclude}"
  ];

  # fake-блобы подключаются штатным --blob вместо Flowseal blobs.lua.
  # fake_default_tls встроен в nfqws2. ACTIVE_GAME оставлен на случай
  # включения GameFilter.
  blobFiles = {
    ACTIVE_DISCORD = "ACTIVE_DISCORD_UDP.bin";
    ACTIVE_GAME = "ACTIVE_GAME_UDP.bin";
    quic_google = "quic_initial_www_google_com.bin";
    quic_google2 = "quic_initial_www_google_com_2.bin";
    quic_google3 = "quic_initial_www_google_com_3.bin";
    stun2 = "stun2.bin";
    tls_google2 = "tls_clienthello_www_google_com_2.bin";
    tls_sferum = "tls_clienthello_www_sferum_ru.bin";
  };
  blobArgs = lib.mapAttrsToList (
    name: file: "--blob=${name}:@${assets}/blobs/${file}"
  ) blobFiles;

  # В pinned nixpkgs лежит zapret2 1.0.7, а Lua-скрипты в zapret/lua —
  # из 1.0.9. Берём 1.0.9 и сам движок: в нём wssize_fixer/wssize и фиксы
  # wssize, нужные для GooglevideoWS.
  zapret2 = pkgs.zapret2.overrideAttrs (old: {
    version = "1.0.9";
    src = pkgs.fetchFromGitHub {
      owner = "bol-van";
      repo = "zapret2";
      tag = "v1.0.9";
      hash = "sha256-OpaseykaTLx+HAHWnqVfJH9NHy2dQkzmQG/KP6bh8a4=";
      leaveDotGit = true;
      postFetch = ''
        cd "$out"
        git rev-parse --short=12 HEAD > COMMIT
        find "$out" -name .git -print0 | xargs -0 rm -rf
      '';
    };
    preBuild = ''
      makeFlagsArray+=("CFLAGS=-DZAPRET_GH_VER=v1.0.9 -DZAPRET_GH_HASH=`cat $src/COMMIT`")
    '';
  });

  # Общие действия профилей Domain TLS и IP TLS (TLS ClientHello + HTTP).
  tlsHttpDesync = [
    "--payload=tls_client_hello"
    "--lua-desync=fake:blob=stun2:tcp_ts=-600000:repeats=6"
    "--lua-desync=fake:blob=tls_google2:tcp_ts=-600000:repeats=6"
    "--lua-desync=fakedsplit:tcp_ts=-600000:repeats=6"
    "--payload=http_req"
    "--lua-desync=fake:blob=tls_sferum:tcp_ts=-600000:repeats=6"
    "--lua-desync=fakedsplit:tcp_ts=-600000:repeats=6"
  ];
in
{
  services.zapret2 = {
    enable = true;
    package = zapret2;

    files = [
      "${assets}/lua/zapret-lib.lua"
      "${assets}/lua/zapret-antidpi.lua"
      "${assets}/lua/wssize-compensate.lua"
      "${assets}/lua/wssize-retry.lua"
    ];

    # Порядок важен: первый совпавший профиль выигрывает.
    # GameFilter из general (ALT) отключён, как и по умолчанию у Flowseal
    # (его порты 1024-65535 в firewall не заведены).
    #
    # GooglevideoWS — штатный профиль Flowseal (режим ws-disorder): лечит
    # зависание/обрывы видео YouTube на googlevideo.com. В отличие от прошлой
    # попытки использует wssize_first_retry + wssize_compensate из
    # wssize-retry.lua/wssize-compensate.lua и встроенный wssize движка,
    # а не wssize_fixer.
    profiles = {
      "GooglevideoWS" = {
        priority = 15;
        parameters = [
          "--filter-tcp=443"
          "--hostlist-domains=googlevideo.com"
          "--payload=all"
          "--in-range=-s1"
          "--lua-desync=wssize_first_retry"
          "--lua-desync=wssize_compensate"
          "--in-range=x"
          "--lua-desync=wssize:wsize=1:scale=1"
          "--payload=tls_client_hello"
          "--lua-desync=multidisorder:pos=1,midsld-1:ip_id=zero"
        ];
      };

      "Domain Quic" = {
        priority = 20;
        parameters =
          [
            "--filter-udp=443"
            "--hostlist=${listGeneral}"
            "--hostlist=${listExtra}"
          ]
          ++ excludeLists
          ++ [
            "--payload=quic_initial"
            "--lua-desync=fake:blob=quic_google2:repeats=4"
            "--lua-desync=fake:blob=quic_google3:repeats=1"
            "--lua-desync=send:repeats=1:dir=out"
          ];
      };

      "Discord Voice" = {
        priority = 30;
        parameters = [
          "--filter-udp=19294-19344,50000-50100"
          "--filter-l7=discord,stun"
          "--payload=discord_ip_discovery,stun"
          "--lua-desync=fake:blob=ACTIVE_DISCORD:repeats=6"
          "--lua-desync=fake:blob=quic_google2:repeats=3"
        ];
      };

      "Discord Media" = {
        priority = 40;
        parameters = [
          "--filter-tcp=2053,2083,2087,2096,8443"
          "--hostlist-domains=discord.media"
          "--payload=tls_client_hello"
          "--lua-desync=fake:blob=fake_default_tls:tls_mod=rnd,dupsid,sni=www.google.com:tcp_ts=-600000:ip_id=zero:repeats=5"
          "--lua-desync=fakedsplit:pos=1,sld+1,midsld+1:tcp_ts=-600000:nofake4:ip_id=zero:repeats=5"
        ];
      };

      "Youtube" = {
        priority = 50;
        parameters = [
          "--filter-tcp=443"
          "--hostlist=${listGoogle}"
          "--payload=tls_client_hello"
          "--lua-desync=fake:blob=fake_default_tls:tls_mod=rnd,dupsid,sni=www.google.com:tcp_ts=-600000:ip_id=zero:repeats=6"
          "--lua-desync=fakedsplit:pos=1,sld+1,midsld+1:tcp_ts=-600000:seqovl=620:nofake4:ip_id=zero:repeats=5"
        ];
      };

      "Domain TLS" = {
        priority = 60;
        parameters =
          [
            "--filter-tcp=80,443"
            "--hostlist=${listGeneral}"
            "--hostlist=${listExtra}"
          ]
          ++ excludeLists
          ++ tlsHttpDesync;
      };

      "IP Quic" = {
        priority = 70;
        parameters =
          [
            "--filter-udp=443"
            "--ipset=${ipsetAll}"
          ]
          ++ excludeLists
          ++ [
            "--payload=quic_initial"
            "--lua-desync=fake:blob=quic_google:repeats=6"
          ];
      };

      "IP TLS" = {
        priority = 80;
        parameters =
          [
            "--filter-tcp=80,443,8443"
            "--ipset=${ipsetAll}"
          ]
          ++ excludeLists
          ++ tlsHttpDesync;
      };
    };

    # --ipcache-hostname нужен wssize-retry.lua (b_ipcache_hostname), как в
    # Flowseal при включённом YouTube WS.
    extraOptions = [ "--ipcache-hostname=1" ] ++ blobArgs;

    firewall = {
      tcpPorts = [
        80
        443
        2053
        2083
        2087
        2096
        8443
      ];
      udpPorts = [ 443 ] ++ lib.range 19294 19344 ++ lib.range 50000 50100;

      # Не ограничиваем обработку первыми 16 пакетами соединения: TLS-сессия
      # с googlevideo может начаться не сразу (редиректы/повторные хендшейки).
      maxPackets = null;
    };
  };

  # nfqws2 иногда падает/перезапускается — не ждём долго между попытками.
  systemd.services."nfqws2@default".serviceConfig.RestartSec = lib.mkDefault 2;
}
