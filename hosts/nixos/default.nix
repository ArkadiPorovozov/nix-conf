{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./boot.nix
    ./local.nix
    ../../modules/profile.nix
    ../../modules/low-memory.nix
    ../../modules/nvidia.nix
    ../../modules/desktop.nix
    ../../modules/noctalia.nix
    ../../modules/packages.nix
    ../../modules/zapret.nix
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
  # hosts/nixos/boot.nix генерируется install.sh под конкретную машину:
  # UEFI+ESP в /boot -> systemd-boot, BIOS -> GRUB, UEFI с ESP в /boot/efi ->
  # GRUB (не removable, с os-prober для Windows). В репозитории дефолт (systemd-boot).
  boot.loader.timeout = 5;
  # 20 ГБ на VM: держим максимум 3 системных поколения, иначе store
  # забивается быстрее, чем успевает чиститься. mkDefault — чтобы install.sh
  # мог уменьшить лимит для маленького общего с Windows ESP.
  boot.loader.systemd-boot.configurationLimit = lib.mkDefault 3;
  boot.loader.grub.configurationLimit = lib.mkDefault 3;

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
    # VM с диском 20 ГБ: если свободно меньше 4 ГиБ, Nix сам запускает GC
    # и освобождает до 10 ГиБ. Иначе сборка падает с "No space left".
    min-free = 4294967296;
    max-free = 10737418240;
    # Сетевые таймауты демона: зависшая загрузка с зеркала не висит вечно,
    # а обрывается через полминуты и повторяется. Запасные зеркала бинарного
    # кэша (тот же официальный cache.nixos.org, подписанный его ключом)
    # используются, если основной кэш недоступен или тормозит.
    connect-timeout = 8;
    stalled-download-timeout = 30;
    download-attempts = 5;
    http-connections = 50;
    # Установщик замеряет скорость зеркал и переопределяет этот список
    # через local.nix (лучшее зеркало получает priority=1). Здесь — разумный
    # дефолт для ручного запуска без install.sh.
    substituters = [
      "https://cache.nixos.org?priority=1"
      "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store?priority=2"
      "https://mirrors.bfsu.edu.cn/nix-channels/store?priority=3"
      "https://mirror.sjtu.edu.cn/nix-channels/store?priority=4"
      "https://mirrors.zju.edu.cn/nix-channels/store?priority=5"
      "https://mirror.nju.edu.cn/nix-channels/store?priority=6"
      "https://mirrors.cernet.edu.cn/nix-channels/store?priority=7"
    ];
  };

  # Дедупликация store раз в неделю: одни и те же файлы не занимают место
  # по несколько раз в разных поколениях.
  nix.optimise.automatic = true;

  nix.gc = {
    automatic = true;
    dates = "daily";
    options = "--delete-older-than 7d";
  };

  # Ограничиваем журнал: на 20 ГБ systemd не должен съедать гигабайты.
  # В 26.11 extraConfig удалён, настройки идут через settings.Journal.
  services.journald.settings.Journal = {
    SystemMaxUse = lib.mkDefault "200M";
    RuntimeMaxUse = lib.mkDefault "64M";
  };

  # --- слабое железо / VM ---------------------------------------------------
  # zram: сжатый swap в RAM (zstd). На слабой машине с 2-4 ГБ RAM и в VM с
  # малым объёмом памяти спасает от OOM и тормозов диска; на мощных машинах
  # почти незаметен (zstd — хороший баланс степени сжатия и скорости).
  # На 2-3 ГБ RAM modules/low-memory.nix поднимает memoryPercent до 100.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = lib.mkDefault 50;
    priority = 100;
  };

  # Настройки ядра под zram: агрессивнее выгружать холодные страницы и
  # читать их одним кластером (page-cluster=0 — по одной странице).
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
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
  # Общий диск D: — внутренний NTFS-раздел: udisks2 по умолчанию требует
  # пароль администратора (filesystem-mount-system). Разрешаем eblan
  # монтировать/отмонтировать файловые системы через udisks2 без пароля
  # (только действия udisks2 над ФС, не произвольный root-доступ).
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (subject.user == "eblan" &&
          action.id.indexOf("org.freedesktop.udisks2.filesystem-") === 0) {
        return polkit.Result.YES;
      }
    });
  '';

  # wifi/bt/видео-прошивки
  hardware.enableRedistributableFirmware = true;
  # Микрокод AMD (Ryzen 5 5600 и другие); mkDefault, чтобы не спорить с
  # hardware-configuration.nix, который установщик копирует с машины.
  hardware.cpu.amd.updateMicrocode = lib.mkDefault true;
  # NTFS-раздел, общий с Windows: монтирование через ntfs3/ntfs-3g.
  boot.supportedFilesystems = [ "ntfs" ];
  boot.kernelModules = [ "ntfs3" ];

  # Общий диск D: доступен как обычная рабочая директория /mnt/d.
  # Его монтирует mount-d-boot.sh (systemd oneshot), а не fileSystems.label:
  # udev кодирует пробел в /dev/disk/by-label как \x20, а NixOS fstab как
  # \040, из-за чего label="Новый том" не находил устройство и D: оставался
  # несмонтированным. Скрипт сам находит NTFS-раздел D: по метке/udev,
  # монтирует на запись (ntfs3 force, затем ntfs-3g recover/remove_hiberfile),
  # проверяет реальную запись от eblan и никогда не оставляет read-only.
  # Udisks2 этот раздел игнорирует, чтобы NTFS не оказался смонтирован дважды.
  systemd.services.mount-d-nixos = {
    description = "Mount shared Windows disk D: read-write at /mnt/d";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    path = with pkgs; [
      bash
      coreutils
      util-linux
      gnused
      ntfs3g
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.bash}/bin/bash ${../../mount-d-boot.sh}";
      TimeoutStartSec = 90;
    };
  };
  services.udev.extraRules = ''
    SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_FS_LABEL}=="Новый том", ENV{UDISKS_IGNORE}="1"
    SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_FS_LABEL}=="New Volume", ENV{UDISKS_IGNORE}="1"
  '';

  system.stateVersion = "26.11";
}
