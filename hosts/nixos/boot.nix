{ ... }:
# Дефолт для UEFI, где ESP смонтирован в /boot.
# install.sh перезаписывает этот файл под конкретную машину:
#   BIOS                        -> GRUB на весь диск (/dev/sda, /dev/vda, ...)
#   UEFI, /boot = vfat          -> systemd-boot
#   UEFI, ESP в /boot/efi       -> GRUB с efiInstallAsRemovable
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
}
