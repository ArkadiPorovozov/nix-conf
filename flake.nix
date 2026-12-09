{
  description = "eblan's NixOS + Niri + Noctalia flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Spotify со Spicetify: собирает пропатченный Spotify в home-manager.
    spicetify-nix = {
      url = "github:Gerg-L/spicetify-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Пиксельная тема иконок Pixora (16-bit, CC-BY-4.0).
    pixora-icons = {
      url = "github:tsora1603/pixora-icons";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      spicetify-nix,
      pixora-icons,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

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
              home-manager.extraSpecialArgs = { inherit pixora-icons; };
              home-manager.users.eblan = import ./home/eblan;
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

      formatter.${system} = pkgs.nixfmt-rfc-style;
    };
}
