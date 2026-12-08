{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nvidia.nix
    ../../modules/desktop.nix
    ../../modules/noctalia.nix
    ../../modules/packages.nix
  ];

  # --- базовая система -------------------------------------------------------
  networking.hostName = "nixos";
  networking.networkmanager.enable = lib.mkDefault true;

  time.timeZone = "Europe/Moscow";
  # dual-boot с Windows: часы в RTC хранятся по локальному времени
  time.hardwareClockInLocalTime = true;

  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_TIME = "ru_RU.UTF-8";
    LC_MONETARY = "ru_RU.UTF-8";
  };

  console.keyMap = "us";

  # --- загрузчик ------------------------------------------------------------
  # Ставим NixOS с systemd-boot (дефолт установщика 26.11). Windows
  # подхватывается автоматически, отдельный пункт меню создавать не надо.
  boot.loader = {
    systemd-boot = {
      enable = true;
      configurationLimit = 10;
    };
    efi.canTouchEfiVariables = true;
    timeout = 5;
  };

  # --- nix ------------------------------------------------------------------
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    auto-optimise-store = true;
    trusted-users = [
      "root"
      "@wheel"
    ];
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # NVIDIA и некоторые пакеты несвободные
  nixpkgs.config.allowUnfree = true;

  # --- пользователь ---------------------------------------------------------
  # Пользователь должен быть создан с ТАКИМ ЖЕ именем при установке,
  # иначе home-manager не соберётся.
  users.users.eblan = {
    isNormalUser = true;
    description = "eblan";
    extraGroups = [
      "wheel"
      "networkmanager"
      "video"
      "audio"
      "input"
    ];
  };

  security.sudo.wheelNeedsPassword = true;
  security.polkit.enable = true;

  # wifi/bt/видео-прошивки
  hardware.enableRedistributableFirmware = true;

  system.stateVersion = "26.11";
}
