# Identity of the shared Windows D: partition.
# install.sh regenerates this file on the target machine with the real
# UUID/PARTUUID (detected from the NTFS partition labelled «Новый том» /
# "New Volume"). The empty default keeps the repo portable: mount-d-boot.sh
# then falls back to label/udev discovery.
{ ... }:
{
}
