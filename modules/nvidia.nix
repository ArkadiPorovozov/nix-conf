{
  config,
  lib,
  pkgs,
  ...
}:
{
  # графический стек + 32-бит для wine/steam-подобного софта
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.nvidia = {
    modesetting.enable = true;

    # Ноутбук? Поставь true (сохранение VRAM при suspend).
    # На десктопе лучше false.
    powerManagement.enable = false;

    # open = true поддерживается на Turing/RTX 20xx и новее.
    # Для старых карт (GTX 10xx и древнее) оставляй false.
    open = false;

    nvidiaSettings = true;
    package = config.boot.kernelPackages.nvidiaPackages.stable;
  };

  boot.kernelParams = [
    "nvidia-drm.modeset=1"
    "nvidia_drm.fbdev=1"
  ];

  # чтобы Electron/Chromium/Firefox шли через Wayland и VA-API на NVIDIA
  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";
    MOZ_ENABLE_WAYLAND = "1";
    LIBVA_DRIVER_NAME = "nvidia";
    GBM_BACKEND = "nvidia-drm";
    __GLX_VENDOR_LIBRARY_NAME = "nvidia";
  };
}
