# Shared Windows disk D: mounted by standard NixOS fileSystems.
# install.sh regenerates this file on the target machine with the exact
# UUID/PARTUUID (detected from the NTFS partition labelled «Новый том» /
# "New Volume"), e.g.:
#
#   fileSystems."/mnt/d" = {
#     device = "/dev/disk/by-uuid/XXXXXXXX-XXXXXXXX";
#     fsType = "ntfs3";
#     options = [
#       "rw"
#       "force"
#       "uid=1000"
#       "gid=100"
#       "umask=022"
#       "nofail"
#       "x-systemd.device-timeout=30s"
#     ];
#   };
#
# The empty default keeps the repo portable; it is replaced on the machine
# by install.sh (which preserves the identity across updates).
{ ... }:
{
}
