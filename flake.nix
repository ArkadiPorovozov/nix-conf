{
  description = "eblan's NixOS + Niri + Noctalia flake";

  inputs = {
    # Входы тянем тарболлами с codeload, а не через github:.
    # github:-фечинг резолвит ветки через api.github.com, а на VM с общим
    # IP хостинга этот API постоянно отдаёт 403 "rate limit exceeded".
    # codeload отдаёт тот же архив без API; flake.lock фиксирует narHash.
    nixpkgs.url = "tarball+https://codeload.github.com/NixOS/nixpkgs/tar.gz/refs/heads/nixos-26.11";

    home-manager = {
      url = "tarball+https://codeload.github.com/nix-community/home-manager/tar.gz/refs/heads/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Spotify со Spicetify: собирает пропатченный Spotify в home-manager.
    spicetify-nix = {
      url = "tarball+https://codeload.github.com/Gerg-L/spicetify-nix/tar.gz/refs/heads/master";
      inputs.nixpkgs.follows = "nixpkgs";
      # у spicetify-nix свой github:-инпут systems — тоже уводим с API.
      inputs.systems.url = "tarball+https://codeload.github.com/nix-systems/default/tar.gz/refs/heads/main";
    };

    # crane: сборка Rust частями. Зависимости (gtk4/glib/...) собираются
    # отдельной деривацией и кэшируются, поэтому правка main.rs не требует
    # пересборки всех 70+ крейтов.
    crane.url = "tarball+https://codeload.github.com/ipetkov/crane/tar.gz/refs/tags/v0.24.0";
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      spicetify-nix,
      crane,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # desktop-icons в две деривации: deps (кэш) + сам бинарник.
      desktopIconsPkg =
        p:
        p.callPackage ./pkgs/desktop-icons.nix {
          craneLib = crane.mkLib p;
        };
      desktopIconsFor = p: (desktopIconsPkg p).package;
      desktopIconsDepsFor = p: (desktopIconsPkg p).deps;

      # `nix run .#install` / `curl ... | bash` -> один и тот же скрипт
      installer = pkgs.writeShellScriptBin "install" (
        ''
          export FLAKE_SRC=${self}
        ''
        + builtins.readFile ./install.sh
      );

      installApp = {
        type = "app";
        program = "${installer}/bin/install";
      };
      mkSystem =
        extraModules:
        nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            ./hosts/nixos
            home-manager.nixosModules.home-manager
            {
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.backupFileExtension = "bak";
              home-manager.sharedModules = [ spicetify-nix.homeManagerModules.default ];
              home-manager.users.eblan = import ./home/eblan;
            }
            {
              nixpkgs.overlays = [
                (_final: _prev: {
                  desktop-icons = desktopIconsFor _final;
                })
              ];
            }
          ]
          ++ extraModules;
        };
    in
    {
      # обычная машина с NVIDIA
      nixosConfigurations.nixos = mkSystem [ ];

      # VM / железо без NVIDIA (virtio-gpu, vmwgfx, Intel/AMD)
      nixosConfigurations.vm = mkSystem [
        {
          my.nvidia.enable = false;
        }
      ];

      apps.${system} = {
        install = installApp;
        default = installApp;
      };

      # Отдельная сборка рабочего стола: nix build .#desktop-icons
      packages.${system}.desktop-icons = desktopIconsFor pkgs;
      # Кэш зависимостей (gtk4/glib/...), закрепляется установщиком.
      packages.${system}.desktop-icons-deps = desktopIconsDepsFor pkgs;

      formatter.${system} = pkgs.nixfmt-rfc-style;
    };
}
