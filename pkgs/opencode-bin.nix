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
# The upstream binary has interpreter /lib64/ld-linux-x86-64.so.2 (provided by
# programs.nix-ld in this config), so we execute it directly instead of
# invoking glibc's loader manually: direct exec keeps /proc/self/exe pointing
# at the real opencode binary, which is required when OpenCode spawns its
# background server (`opencode serve --service`). NIX_LD_LIBRARY_PATH is
# translated to LD_LIBRARY_PATH by nix-ld for the binary and its children.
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
# Do not block startup on fetching models.dev; the bundled 2.6.6 catalog is enough
# for OpenCode itself and keeps offline/filtered networks from stalling the TUI.
export OPENCODE_DISABLE_MODELS_FETCH="''${OPENCODE_DISABLE_MODELS_FETCH:-true}"
export PATH="@RIPGREP@/bin:$PATH"
export NIX_LD="@GLIBC@/lib/ld-linux-x86-64.so.2"
export NIX_LD_LIBRARY_PATH="@LIBS@''${NIX_LD_LIBRARY_PATH:+:$NIX_LD_LIBRARY_PATH}"
exec "@OUT@/libexec/opencode" "$@"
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
