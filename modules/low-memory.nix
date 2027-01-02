# Профиль для старых ноутов/машин с 2-3 ГБ RAM (например HP 625).
# Включается установщиком автоматически (hosts/nixos/local.nix) или вручную:
#   my.lowMemory.enable = true;
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.lowMemory;
in
{
  options.my.lowMemory.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Профиль для машин с 2-3 ГБ RAM: zram 100%, earlyoom, сборка Nix в 1 поток.";
  };

  config = lib.mkIf cfg.enable {
    # Сжатый swap в RAM на весь объём памяти (zstd): на 2 ГБ реально даёт
    # несколько гигабайт эффективной памяти под браузер и сборки.
    zramSwap.memoryPercent = 100;

    # Страховка от зависания: earlyoom убивает самый прожорливый процесс,
    # пока система ещё отвечает, а не после жёсткого OOM.
    services.earlyoom = {
      enable = true;
      freeMemThreshold = 8;
      freeSwapThreshold = 10;
      enableNotifications = false;
      # При нехватке памяти не убивать графическую сессию и терминал:
      # лучше пусть earlyoom завершит сборку/тяжёлое приложение.
      extraArgs = [
        "--avoid" "(^|/)(niri|noctalia|dicons|wswitcher|win98-pin|win98-winsize|win98-steamws|mpvpaper|xfce4-terminal|xfconfd)$"
      ];
    };

    # systemd-oomd по умолчанию включён, но два OOM-киллера одновременно
    # не нужны: на слабой машине оставляем earlyoom.
    systemd.oomd.enable = lib.mkForce false;

    # Nix: не запускать параллельные сборки на 2 ГБ, иначе rebuild уйдёт в OOM.
    nix.settings = {
      max-jobs = lib.mkDefault 1;
      cores = lib.mkDefault 1;
    };

    # Агрессивнее отдавать холодные страницы в zram и не устраивать лишний
    # boost/reclaim-шторм при нехватке памяти.
    boot.kernel.sysctl = {
      "vm.watermark_boost_factor" = lib.mkDefault 0;
      "vm.watermark_scale_factor" = lib.mkDefault 125;
    };

    # Меньше журнал в RAM/на диске.
    services.journald.settings.Journal = {
      SystemMaxUse = lib.mkDefault "100M";
      RuntimeMaxUse = lib.mkDefault "32M";
    };
  };
}
