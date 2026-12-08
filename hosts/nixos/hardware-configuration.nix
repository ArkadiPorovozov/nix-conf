# ЗАГЛУШКА. install.sh перезапишет этот файл настоящим
# /etc/nixos/hardware-configuration.nix с твоей машины.
# PLACEHOLDER
{
  lib,
  modulesPath,
  ...
}:
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  # Значения на случай, если файл так и не перезаписали: те же метки,
  # которые ставит стандартный установщик NixOS.
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/BOOT";
    fsType = "vfat";
  };

  swapDevices = [ ];
}
