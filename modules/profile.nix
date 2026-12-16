# Общие опции профиля. Отдельный модуль, чтобы hosts/nixos/default.nix
# оставался обычным конфигом без блока options.
{ lib, ... }:
{
  options.my.extras.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Включены необязательные приложения (профиль *-extras).";
  };
}
