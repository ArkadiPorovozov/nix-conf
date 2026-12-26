{ lib, stdenv, fetchurl, pkg-config, unzip, freetype }:

# Monocraft для текстовой консоли (tuigreet работает в TTY, а не в Wayland,
# поэтому обычный TTF/fontconfig там не используется). Шрифт 12x24:
# при 18 px advance = 12 px; по вертикали все глифы Monocraft укладываются
# в ячейку 12x24 (базовая линия на строке 20), редкие широкие символы
# обрезаются по 12 px — буквы остаются пиксельными.
stdenv.mkDerivation {
  pname = "monocraft-console";
  version = "4.2.1";

  src = fetchurl {
    url = "https://github.com/IdreesInc/Monocraft/releases/download/v4.2.1/Monocraft-ttf.zip";
    hash = "sha256-iX+v+++Mwn+t0NWqUYcqtfkI4iqJu4+lsZE2YCXVA+A=";
  };

  nativeBuildInputs = [
    pkg-config
    unzip
  ];
  buildInputs = [ freetype ];

  dontUnpack = true;
  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    mkdir -p build share/consolefonts
    unzip -p "$src" Monocraft-ttf/Monocraft.ttf > build/Monocraft.ttf
    $CC $CFLAGS \
      $(pkg-config --cflags freetype2) \
      -o build/monocraft-psf ${./monocraft-psf.c} \
      $(pkg-config --libs freetype2) $LDFLAGS
    ./build/monocraft-psf build/Monocraft.ttf share/consolefonts/monocraft-12x24.psfu
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm644 share/consolefonts/monocraft-12x24.psfu \
      "$out/share/consolefonts/monocraft-12x24.psfu"
    runHook postInstall
  '';

  meta = {
    description = "Monocraft 12x24 PSF2 console font for the NixOS login TTY";
    homepage = "https://github.com/IdreesInc/Monocraft";
    license = lib.licenses.ofl;
    platforms = lib.platforms.linux;
  };
}
