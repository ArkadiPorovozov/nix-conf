{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.nvidia;
in
{
  options.my.nvidia.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Включить проприетарный драйвер NVIDIA (установщик сам выключает его на машинах без NVIDIA через hosts/nixos/local.nix).";
  };

  config = {
    # Графический стек нужен и на NVIDIA, и на VM (virtio-gpu/vmwgfx).
    # 32-битные библиотеки — только с extras (Steam/Wine), чтобы базовый
    # профиль и VM не тянули лишний гигабайтный пласт.
    hardware.graphics = {
      enable = true;
      enable32Bit = config.my.extras.enable;
    };

    # общие Wayland-переменные для Electron/Chromium/Firefox
    environment.sessionVariables = {
      NIXOS_OZONE_WL = "1";
      MOZ_ENABLE_WAYLAND = "1";
    } // lib.optionalAttrs cfg.enable {
      LIBVA_DRIVER_NAME = "nvidia";
      GBM_BACKEND = "nvidia-drm";
      __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    };

    services.xserver.videoDrivers = lib.mkIf cfg.enable [ "nvidia" ];

    hardware.nvidia = lib.mkIf cfg.enable {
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

    boot.kernelParams = lib.mkIf cfg.enable [
      "nvidia-drm.modeset=1"
      "nvidia_drm.fbdev=1"
    ];

    # niri на NVIDIA: драйвер иначе копит VRAM (баг egl-wayland).
    # Профиль ставит GLVidHeapReuseRatio=0 только для процесса niri.
    environment.etc = lib.mkIf cfg.enable {
      "nvidia/nvidia-application-profiles-rc.d/50-niri-vram.json".text = ''
        {
          "rules": [
            {
              "pattern": { "feature": "procname", "matches": "niri" },
              "profile": "Limit Free Buffer Pool On Wayland Compositors"
            }
          ],
          "profiles": [
            {
              "name": "Limit Free Buffer Pool On Wayland Compositors",
              "settings": [
                { "key": "GLVidHeapReuseRatio", "value": 0 }
              ]
            }
          ]
        }
      '';
    };
  };
}
