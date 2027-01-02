# Shared Windows disk D: mounted by standard NixOS fileSystems.
# install.sh regenerates this file on the target machine with the exact
# UUID/PARTUUID (detected from the NTFS partition labelled «Новый том» /
# "New Volume"), e.g.:
#
#   fileSystems."/mnt/d" = {
#     device = "/dev/disk/by-uuid/XXXXXXXX-XXXXXXXX";
#     fsType = "ntfs-3g";
#     options = [
#       "rw"
#       "uid=1000"
#       "gid=100"
#       "umask=022"
#       "recover"
#       "nofail"
#       "x-systemd.device-timeout=30s"
#     ];
#   };
#
# ntfs-3g (recover) is used instead of ntfs3: ntfs3 refuses read-write on
# this Windows partition (RAW NTFS volume / filesystem size mismatch) and
# mounts it read-only.
#
# The empty default keeps the repo portable; it is replaced on the machine
# by install.sh (which preserves the identity across updates).
{ ... }:
{
}
