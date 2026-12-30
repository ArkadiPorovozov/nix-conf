{
  lib,
  stdenv,
  fetchurl,
  glibc,
  wayland,
  ripgrep,
}:
# Official Linux x64 release of OpenCode. Nixpkgs in this flake is pinned to
# 2.3.0, but the Windows chat database is written by 2.6.6 (event-sourced
# schema); use the matching 2.6.6 release so all chats open on NixOS.
#
# The upstream binary has interpreter /lib64/ld-linux-x86-64.so.2. Instead of
# patching its ELF (the bun binary has an embedded payload), the wrapper
# invokes it through NixOS glibc's loader with the needed libraries.
let
  version = "2.6.6";
  libs = lib.makeLibraryPath [
    glibc
    stdenv.cc.cc.lib
    wayland
  ];
in
stdenv.mkDerivation {
  pname = "opencode";
  inherit version;

  src = fetchurl {
    url = "https://github.com/anomalyco/opencode/releases/download/v${version}/opencode-linux-x64.tar.gz";
    hash = "sha256-Zsk5UFovAxJK++RyUBvkGasSxBRYVjrgmTLIvGqlBy4=";
  };

  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  dontPatchELF = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 opencode "$out/libexec/opencode"
    runHook postInstall
  '';

  postInstall = ''
    mkdir -p "$out/bin"
    cat > "$out/bin/opencode" <<'EOF'
#!/bin/sh
export OPENCODE_DISABLE_AUTOUPDATE=true
export PATH="@RIPGREP@/bin:$PATH"
exec @GLIBC@/lib/ld-linux-x86-64.so.2 --library-path "@LIBS@" "@OUT@/libexec/opencode" "$@"
EOF
    chmod +x "$out/bin/opencode"
    substituteInPlace "$out/bin/opencode" \
      --replace-fail "@RIPGREP@" "${ripgrep}" \
      --replace-fail "@GLIBC@" "${glibc}" \
      --replace-fail "@LIBS@" "${libs}" \
      --replace-fail "@OUT@" "$out"
  '';

  meta = {
    description = "AI coding agent for the terminal (official Linux x64 release)";
    homepage = "https://github.com/anomalyco/opencode";
    license = lib.licenses.mit;
    mainProgram = "opencode";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
