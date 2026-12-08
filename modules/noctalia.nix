{
  pkgs,
  ...
}:
{
  # Noctalia — Wayland-шелл (бар, лаунчер, уведомления, локскрин, обои).
  # Автозапуск прописан в home/eblan/niri.nix.
  environment.systemPackages = [ pkgs.noctalia ];
}
