# LuaTools для нативного Steam под Linux.
#
# Официального Linux-пакета нет: проект ставится скриптом, который скачивает
# slsteam-moon, Lumen и плагин LuaTools, прописывает инъекцию в Steam и
# systemd-юнит Lumen. Здесь этот скрипт обёрнут в команду с уже готовыми
# зависимостями, чтобы на NixOS не пришлось ставить их вручную.
{
  lib,
  writeShellApplication,
  bash,
  cacert,
  coreutils,
  curl,
  findutils,
  gawk,
  gnugrep,
  gnused,
  gnutar,
  jq,
  libnotify,
  steam-run,
  unzip,
  xdg-utils,
  xz,
}:
writeShellApplication {
  name = "luatools-moon-setup";

  runtimeInputs = [
    bash
    cacert
    coreutils
    curl
    findutils
    gawk
    gnugrep
    gnused
    gnutar
    jq
    libnotify
    steam-run
    unzip
    xdg-utils
    xz
  ];

  text = ''
    installer_urls=(
      "https://git.salamithecat.com/luatools-linux/luatools-linux/raw/branch/main/install.sh"
      "https://gitlab.com/rafiekun-lab/luatools-moon/-/raw/main/install.sh"
    )
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT

    ok=0
    for url in "''${installer_urls[@]}"; do
      echo "==> download: $url"
      if curl -fsSL "$url" -o "$tmp"; then
        ok=1
        break
      fi
    done
    if [ "$ok" != 1 ]; then
      echo "error: could not download the LuaTools installer" >&2
      exit 1
    fi

    echo "==> install: slsteam-moon + Lumen + LuaTools"
    bash "$tmp" --unattended --nolaunch "$@"
  '';

  meta = {
    description = "Install the LuaTools (luatools-moon) stack for native Steam";
    homepage = "https://git.salamithecat.com/luatools-linux/luatools-linux";
    license = lib.licenses.agpl3Plus;
    platforms = [ "x86_64-linux" ];
    mainProgram = "luatools-moon-setup";
  };
}
