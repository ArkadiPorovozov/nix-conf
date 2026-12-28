{
  description = "eblan's NixOS + Niri + Noctalia flake";

  inputs = {
    # Входы тянем тарболлами с codeload, а не через github:.
    # github:-фечинг резолвит ветки через api.github.com, а на VM с общим
    # IP хостинга этот API постоянно отдаёт 403 "rate limit exceeded".
    # codeload отдаёт тот же архив без API.
    #
    # Входы закреплены на конкретных commit SHA, а не на ветках: обновление
    # конфига (install.sh/rebuild) не тянет новый nixpkgs и не запускает
    # массовую пересборку на VM с диском 20 ГБ. Обновлять NixOS-пакеты нужно
    # осознанно — вручную заменив SHA ниже.
    nixpkgs.url = "tarball+https://codeload.github.com/NixOS/nixpkgs/tar.gz/6aa7b2cef3e53e8098d6f01a7dc8f54b350f4957";

    home-manager = {
      url = "tarball+https://codeload.github.com/nix-community/home-manager/tar.gz/c122f642a321c80f75ddc9d0748c347c5c77b03c";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Spotify со Spicetify: собирает пропатченный Spotify в home-manager.
    spicetify-nix = {
      url = "tarball+https://codeload.github.com/Gerg-L/spicetify-nix/tar.gz/b2b934c6e904ef3dfb7096f5f3be625f5fe579f5";
      inputs.nixpkgs.follows = "nixpkgs";
      # у spicetify-nix свой github:-инпут systems — тоже уводим с API.
      inputs.systems.url = "tarball+https://codeload.github.com/nix-systems/default/tar.gz/d36eeed142f88b5a636f2e3856a53c61654cf29b";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      spicetify-nix,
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
        {
          extras ? false,
          modules ? [ ],
        }:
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
          ]
          ++ nixpkgs.lib.optionals extras [ ./modules/extras.nix ]
          ++ modules;
        };
    in
    {
      # обычная машина (NVIDIA/AMD/Intel; профиль железа генерирует install.sh
      # в hosts/nixos/local.nix: RAM и наличие NVIDIA)
      nixosConfigurations.nixos = mkSystem { };

      # обычная машина + необязательные приложения
      nixosConfigurations.nixos-extras = mkSystem { extras = true; };

      # VM / железо без NVIDIA (virtio-gpu, vmwgfx, Intel/AMD)
      nixosConfigurations.vm = mkSystem {
        modules = [
          {
            my.nvidia.enable = false;
          }
        ];
      };

      # VM / железо без NVIDIA + необязательные приложения
      nixosConfigurations.vm-extras = mkSystem {
        extras = true;
        modules = [
          {
            my.nvidia.enable = false;
          }
        ];
      };

      apps.${system} = {
        install = installApp;
        default = installApp;
      };

      formatter.${system} = pkgs.nixfmt-rfc-style;
    };
}
