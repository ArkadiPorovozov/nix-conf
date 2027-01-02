# nixos-config

NixOS 26.11 + Niri + [Noctalia](https://noctalia.dev), одной командой.
Рассчитан на **уже установленную** NixOS (в том числе на старые ноуты с 2 ГБ RAM
вроде HP 625 — установщик сам включает low-memory профиль и выключает NVIDIA,
если её нет). Загрузчик определяется автоматически:
UEFI + ESP в `/boot` → systemd-boot, BIOS → GRUB, UEFI с ESP в `/boot/efi` → GRUB.

## Что внутри

| Путь | Что это |
|---|---|
| `flake.nix` | входная точка, `nixosConfigurations.nixos` |
| `hosts/nixos/default.nix` | хост: hostname, юзер, загрузчик, nix, локаль |
| `hosts/nixos/boot.nix` | загрузчик; генерируется установщиком под машину (BIOS/UEFI, dual-boot) |
| `hosts/nixos/hardware-configuration.nix` | заглушка, перезаписывается установщиком |
| `hosts/nixos/local.nix` | профиль машины (RAM/наличие NVIDIA); генерируется установщиком |
| `modules/low-memory.nix` | профиль для 2–3 ГБ RAM: zram 100%, earlyoom, сборка в 1 поток |
| `modules/nvidia.nix` | NVIDIA (открытые модули Turing+), suspend/resume и Wayland-переменные |
| `modules/desktop.nix` | Niri, pipewire, greetd/greet98, bluetooth, шрифты |
| `modules/noctalia.nix` | пакет Noctalia |
| `modules/packages.nix` | системные пакеты |
| `modules/extras.nix` | необязательные приложения (Steam, Discord с Vencord, PineconeMC, PhotoCraft, LuaTools, VSCord) |
| `modules/zapret.nix` | обход DPI-блокировок (zapret2 / nfqws2, стратегия Flowseal general (ALT)) |
| `zapret/` | Lua-скрипты, списки и fake-блобы для zapret2 из Flowseal/zapret-discord-youtube |
| `luatools/manifests/` | 107 манифестов `<appid>.lua` LuaTools, перенесённых с Windows (копируются в `config/stplug-in` нативного Steam) |
| `home/eblan/default.nix` | home-manager: git, xfce4-terminal, bash, starship, gtk, PCManFM, dicons (рабочий стол), wswitcher (переключатель столов), win98-pin (закрепление окна), win98-winsize (запоминание размеров окон), win98-steamws (игры Steam на столе 2) |
| `home/eblan/niri.nix` | конфиг Niri и бинды (Noctalia/dicons/wswitcher/win98-pin/win98-winsize/win98-steamws — systemd user services, Mod+P — закрепить окно, Mod+Shift+Delete — меню выключения) |
| `home/eblan/win98-wheel.sh` | Mod+колесо/тачпад: вкладки Niri по кругу или вкладки приложения через wtype |
| `themes/win98-standard.nix` | единый стандарт окна (цвета, высота заголовка, шрифт) |
| `themes/win98-dark` | тёмная GTK-тема в стиле Windows 98 (шаблоны стандарта) |
| `pkgs/dicons.nix` | упаковка рабочего стола с иконками ~/Desktop (dicons, прозрачный слой) |
| `pkgs/wswitcher.nix` | всплывающий переключатель рабочих столов Niri (wswitcher, GTK3 + gtk-layer-shell) |
| `pkgs/winpin.nix` | закрепление окна поверх остальных и на всех столах (win98-pin, GLib + json-glib, Mod+P) |
| `pkgs/winsize.nix` | запоминание и восстановление размеров окон Niri по app_id (win98-winsize, GLib + json-glib, состояние в `~/.local/state/win98-winsize.state`) |
| `pkgs/steamws.nix` | игры из Steam всегда открываются на рабочем столе «2» (win98-steamws, GLib + json-glib, окружение Steam в `/proc`) |
| `pkgs/powermenu.nix` | Win98-диалог «Shut Down Windows» на Mod+Shift+Delete (GTK3 + gtk-layer-shell, подтверждения для Restart/Shut Down) |
| `pkgs/opencode-bin.nix` | OpenCode 2.6.6 из официального Linux-релиза (совместим с базой чатов с Windows; nixpkgs закреплён на 2.3.0) |
| `pkgs/greet98.nix` | лёгкий C-greeter для greetd: Win98-рамка `+-----+` и ASCII-фон (снежинка / DOS / анимация) |
| `pkgs/monocraft-console.nix` | PSF2-шрифт Monocraft 12x24 для TTY-логина (C + FreeType) |
| `install.sh` | установщик: интерактивное меню (обновление/сборка, починка D:, возврат данных OpenCode с D: на локальный ext4, починка/импорт OpenCode, запуск файлов и приложений, проверка/перезапуск zapret2), копирует конфиг, подхватывает железо, делает switch |
| `mount-d.sh` | NixOS: ручная диагностика/ремонт D: в `/mnt/d` без ребута (если штатный `mnt-d.mount` не поднялся; ntfs-3g с `recover`) |
| `hosts/nixos/disk-d.nix` | NixOS: штатный `fileSystems."/mnt/d"` с точным UUID/PARTUUID общего D: (генерируется `install.sh` на машине; пустой дефолт) |
| `opencode-config-fix.js` | NixOS: автоматически чинит конфиг OpenCode при каждом rebuild (обе схемы V1/V2) |
| `opencode-state-fix.js` | NixOS: автопочинка состояния OpenCode (пути `D:/...` → `/mnt/d/...`, зависшие suspended/busy-сессии, прерывание in-flight jobs/инструментов/assistant/compaction, вкладки гигантских сессий) |
| `fix-opencode-workspace.sh` | NixOS: ручная починка путей и состояния OpenCode после переноса с Windows |
| `prepare-opencode-migration.js` | Windows: собирает бандл OpenCode (конфиг, ключи, online-backup базы чатов) в `D:\opencode-migration` |
| `migrate-opencode.sh` | NixOS: переносит бандл с D: в `~/.config/opencode`, `~/.local/share/opencode`, `~/.local/state/opencode` (если данные уже на D:, импортирует на локальный ext4) |
| `move-opencode-to-local.sh` | NixOS: возвращает базу/состояние OpenCode с D: (NTFS/FUSE) на локальный ext4 (`~/.local/share/opencode`, `~/.local/state/opencode`), копия на D: остаётся резервом |
| `fix-opencode-compaction.sh` | NixOS: ручная диагностика/починка зависания OpenCode на «Compacting» (обычно уже применено автоматически) |

## 1. Подготовка репозитория

```bash
cd nixos-config
git init -b main
git add .
git commit -m "initial"
git remote add origin https://github.com/ArkadiPorovozov/nix-conf.git
git push -u origin main
```

URL уже проставлен под репозиторий `ArkadiPorovozov/nix-conf`.
Если форкаешь или переименовываешь — поменяй `REPO` в `install.sh` и ссылки ниже.

Репозиторий должен быть **публичным**, иначе установщик не сможет его скачать.

## 2. Установка NixOS

Ставь обычный ISO 26.11 (графический или minimal) и проследи за этими вещами:

* пользователь — **eblan** (иначе поправь `hosts/nixos/default.nix` и `home/eblan/default.nix`);
* hostname — **nixos** (не критично, поменяешь в конфиге);
* Secure Boot **выключен** (иначе NVIDIA не заведётся).

### Dual-boot с Windows (один SSD, общий D:)

Схема «60 ГиБ под NixOS / 100 ГиБ под Windows / ~600 ГиБ D: на NTFS для обоих»
рабочая. Важно не дать Windows испугаться изменений загрузчика и не испортить
общий NTFS-раздел.

**Сделай в Windows до установки NixOS** (PowerShell/CMD от администратора):

```bat
powercfg /h off
manage-bde -status C:
```

* `powercfg /h off` выключает **быстрый запуск (Fast Startup) и гибернацию**.
  Без этого Windows держит NTFS-тома в «грязном»/гибернированном состоянии:
  Linux либо не сможет писать на D:, либо после загрузки Windows покажет
  «Scan and fix drive D:» / chkdsk. Это главная причина жалоб Windows на диск
  при dual-boot.
* Если `manage-bde -status` показывает **BitLocker/Device Encryption** на C: —
  сохрани ключ восстановления и либо отключи шифрование C: на время dual-boot,
  либо приостанови защиту (`manage-bde -protectors -disable C: -RebootCount 0`)
  перед установкой/сменой загрузчика: GRUB/выключенный Secure Boot может
  вызвать запрос recovery-ключа. D: лучше держать **обычным NTFS без BitLocker** —
  иначе NixOS его не увидит без отдельных инструментов.
* Не трогай раздел Windows и его ESP. 60 ГиБ оставь под корень NixOS (`ext4`),
  отдельный `/boot` можно не делать; swap можно не создавать — на 16 ГиБ RAM
  работает zram. **Второй ESP не создавай.**

**Разметка/монтирование в установщике NixOS:**

* Windows ESP **не форматировать**, смонтировать в `/boot/efi` (рекомендуется
  для dual-boot) — существующий EFI-раздел Windows.
* Корень NixOS — `ext4` на 60 ГиБ. `/boot/efi` = ESP Windows, `/boot` остаётся
  каталогом на корне.
* D: не форматировать и не монтировать во время установки.
* Существующий `/etc/nixos/hardware-configuration.nix` установщик копирует как
  есть.

Какой загрузчик выберет `install.sh`:

* **UEFI, ESP смонтирован в `/boot/efi`, `/boot` на ext4** (рекомендуется для
  dual-boot) → GRUB ставится в EFI как отдельная запись NixOS, не трогает
  Windows fallback, а `useOSProber` добавляет пункт Windows в меню. Ядра лежат
  на корневом разделе, ESP не переполняется.
* **UEFI, ESP смонтирован в `/boot`** (vfat) → systemd-boot; Windows Boot Manager
  на том же ESP определяется автоматически. Для Windows-диска это менее
  желательно: systemd-boot делит ESP с Windows, поэтому установщик
  предупреждает и советует `/boot/efi`. Если ESP меньше 512 МиБ, он ограничит
  число поколений до 2.
* **BIOS** → GRUB на диск с `useOSProber = true`.

**Общий D: в NixOS:**

* `services.udisks2` включён: D: виден в PCManFM и монтируется через
  `udisksctl mount -b /dev/disk/by-label/<метка>` (метку смотри `lsblk -f`).
  Для NTFS установлены `ntfs-3g`/`ntfsfix`, поддержка `ntfs` включена в NixOS.
* После обновления конфига D: монтируется при загрузке в `/mnt/d` штатной
  записью NixOS `fileSystems."/mnt/d"` (systemd-юнит `mnt-d.mount`):
  `ntfs-3g`, `rw,uid=1000,gid=100,umask=022,recover,nofail`, ожидание
  устройства до 30 с. `ntfs-3g` выбран потому, что `ntfs3` на этом разделе
  отказывается писать (`RAW NTFS volume: Filesystem size > volume size`) и
  монтирует его read-only. `recover` чинит dirty-флаг после Windows, `nofail`
  не блокирует загрузку, если диска нет. Отдельных сервисов, watchdog и
  udev-правил для D: нет.
* Перед выключением/перезагрузкой NixOS закрывай файлы на D: и делай
  штатное завершение (меню `Mod+Shift+Delete` → Shut Down/Restart), не
  выключай питание. Не гибернируй NixOS с примонтированным D:.
* `powercfg /h off` в Windows по-прежнему полезен, чтобы Windows не просила
  «Scan and fix D:» после быстрого запуска, но для монтирования D: на запись
  он больше не требуется. Если Windows показывает «Scan and fix», дай ей
  проверить D: один раз.
* Windows может показывать ext4-разделы NixOS как «неизвестные/неформатированные»
  в «Управлении дисками» — это нормально. Не нажимай «форматировать» и не
  назначай им букву.

**Почему Windows может жаловаться и что делать:**

* **chkdsk / «Scan and fix drive D:»** — быстрый запуск/гибернация Windows или
  аварийное выключение NixOS с примонтированным NTFS. Помогает `powercfg /h off`
  и штатное выключение; конфиг (`ntfs-3g` с `recover`) и `mount-d.sh`
  монтируют D: на запись даже после dirty-флага Windows.
* **Запрос BitLocker recovery key** — шифрование C: + смена загрузочной записи.
  Отключи/приостанови BitLocker до установки, ключ сохрани.
* **«Пропал Windows Boot Manager» / Windows Update поменял загрузку** — при
  установке GRUB в `/boot/efi` Windows-загрузчик не перезаписывается; если
  Windows Update переставил порядок в UEFI, выбери NixOS/GRUB через Boot Menu
  (F8/F11/F12) или поправь `efibootmgr`/порядок в BIOS.
* **«Мало места на C:»** — 100 ГиБ для Windows нормально, но обновлениям нужно
  ~20 ГиБ свободно; хранилище и игры держи на D:, а не на C: и не в корне
  NixOS (60 ГиБ под систему с extras — впритык, GC в конфиге уже включён).

Установщик не форматирует и не монтирует NTFS-разделы сам: `D:` останется
нетронутым, пока ты сам не смонтируешь его из NixOS.

## 3. Установка конфига одной командой

После первого входа в установленную систему — одной строкой (перебор зеркал
с короткими таймаутами, jsDelivr в РФ блокируется РКН и оставлен только
последним запасным):

```bash
bash -c '
set -u
f="$(mktemp)"
for u in \
  https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh \
  https://gh-proxy.com/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh \
  https://gh-proxy.org/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh \
  https://ghproxy.net/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh \
  https://github.com/ArkadiPorovozov/nix-conf/raw/main/get.sh \
  https://raw.githack.com/ArkadiPorovozov/nix-conf/main/get.sh \
  https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh
do
  if curl -fsSL --connect-timeout 4 --max-time 90 \
       --speed-time 8 --speed-limit 512 "$u" -o "$f" \
     && bash -n "$f" \
     && [ "$(tr -d '\r' <"$f" | tail -n 1)" = "# WIN98_GET_EOF" ]
  then exec bash "$f"; fi
done
echo "Не удалось скачать get.sh — проверь сеть и повтори." >&2
exit 1
'
```

Если `raw.githubusercontent.com` доступен, можно короче:

```bash
curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | bash
```

`get.sh` — крошечный загрузчик: качает актуальный `install.sh` с зеркал
(raw, gh-proxy.com, gh-proxy.org, ghproxy.net, github, githack,
jsdelivr последним), проверяет `bash -n` и маркер конца
`# WIN98_INSTALLER_EOF`, затем запускает его. Быстрый таймаут (4 с на
соединение и обрыв, если 8 с скорость ниже 512 Б/с) не даёт зависнуть на
заблокированном зеркале, но не убивает медленную рабочую загрузку.

На интерактивном терминале установщик показывает меню (вопросы читаются с
`/dev/tty`, поэтому работают и при запуске через `curl ... | bash`):

1. установить/обновить систему (полная сборка);
2. починить/перемонтировать D: в `/mnt/d`;
3. вернуть данные OpenCode с D: на локальный диск (ext4);
4. починить OpenCode (пути, зависшие сессии, Compaction);
5. импортировать OpenCode с Windows (`D:\opencode-migration`);
6. открыть файлы/запустить приложения (OpenCode, терминал, папки, README,
   конфиг OpenCode);
7. проверить/перезапустить zapret2 (`nfqws2@default`, обход YouTube/Discord).

Enter выбирает пункт 1 (обычное обновление). Для неинтерактивного запуска без
меню (скрипты/автоматизация) добавь `--yes` (или `WIN98_NONINTERACTIVE=1`):

```bash
curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/get.sh | bash -s -- --yes
```

Отдельные действия доступны флагами `--mount-d`, `--opencode-to-local`,
`--fix-opencode`, `--migrate-opencode`, `--zapret`, `--open` (`--help`
покажет список). После установки установщик спрашивает, перезагрузиться,
выйти из сеанса, открыть файлы/приложения или ничего не делать.
После `nixos-rebuild switch` установщик также останавливает старый
`zapret.service`/`nfqws` (тот же NFQUEUE 200), проверяет `nfqws2@default` и
перезапускает его при необходимости, показывая журнал при ошибке.

Если хочется без загрузчика — та же установка одним блоком:

```bash
bash -c '
set -u
f="$(mktemp)"
for u in \
  https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://gh-proxy.com/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://gh-proxy.org/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://ghproxy.net/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://github.com/ArkadiPorovozov/nix-conf/raw/main/install.sh \
  https://raw.githack.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh
do
  if curl -fsSL --connect-timeout 6 --max-time 90 \
       --speed-time 10 --speed-limit 1024 "$u" -o "$f" \
     && bash -n "$f" \
     && [ "$(tr -d '\r' <"$f" | tail -n 1)" = "# WIN98_INSTALLER_EOF" ]
  then exec bash "$f"; fi
done
echo "Не удалось скачать install.sh — проверь сеть и повтори." >&2
exit 1
'
```

Не запускай старой командой `bash <(curl ...)`: при обрыве соединения
(`curl: (56) Recv failure: Connection reset by peer`) bash получает обрезанный
скрипт, печатает `unexpected EOF while looking for matching` и успевает
выполнить только часть установщика. Команда выше качает скрипт в файл с
ретраями по нескольким зеркалам, проверяет синтаксис (`bash -n`) и маркер конца
`# WIN98_INSTALLER_EOF` и только потом запускает.

Необязательные приложения (Steam, Discord, PineconeMC/ElyPrismLauncher,
PhotoCraft, LuaTools для Steam, VSCord) устанавливаются всегда: установщик
всегда выбирает полный профиль `extras`. Отключить их можно только явно,
указав `EXTRAS=0` перед командой.

`raw.githubusercontent.com` — основной источник свежего файла (без долгого
кэша), gh-прокси (`gh-proxy.com`, `gh-proxy.org`, `ghproxy.net`) —
быстрые запасные зеркала, если РКН режет GitHub; `github.com/.../raw` и
`raw.githack.com` идут после них. jsDelivr оставлен последним: в РФ он
блокируется и вдобавок отдаёт закэшированный `install.sh`, поэтому основной
командой выше лучше не пользоваться. Установщик при старте сам проверяет последний коммит ветки, скачивает `install.sh` этой ревизии и
перезапускает установщик уже новой версией; дальше ставится ровно проверенная
ревизия. Если обновление не нужно
и надо поставить текущую копию скрипта без проверки, добавь флаг
`--no-update` (или `NO_UPDATE=1`):

```bash
bash ~/nixos-config/install.sh --no-update
```

Альтернатива без скачивания скрипта (всегда последний коммит):

```bash
NIX_CONFIG="experimental-features = nix-command flakes" nix run github:ArkadiPorovozov/nix-conf#install
```

Скрипт:

1. проверяет последний коммит ветки на GitHub (API, при 403 — atom-лента),
   перезапускает себя свежей версией и пишет `up to date` / `New config
   version ... available` (установленная ревизия хранится в
   `~/.config/nixos-config/revision`);
2. скачивает репозиторий в `~/nixos-config`;
3. копирует твой реальный `/etc/nixos/hardware-configuration.nix`;
4. замеряет скорость зеркал `cache.nixos.org` (официальный кэш + TUNA/BFSU/
   SJTU/ZJU/NJU/CERNET) и генерирует `hosts/nixos/local.nix`: low-memory
   профиль при RAM < 3 ГБ, `my.nvidia.enable` по наличию NVIDIA GPU и
   `nix.settings.substituters` с самым быстрым зеркалом первым (остальные —
   fallback'ами; выбор сохраняется для будущих `rebuild`);
5. генерирует `hosts/nixos/boot.nix` под BIOS/UEFI и dual-boot;
6. делает `nixos-rebuild switch --flake ~/nixos-config#<vm|nixos>`.

Перед сборкой установщик ничего не удаляет из Nix store (GC отложен до
успешного `switch`). Если места критически не хватает, он останавливается и
просит освободить место вручную, а не удаляет скачанный кэш.

Первый билд долгий (Niri, Noctalia и локальные пакеты). `switch` применяет
конфиг сразу, без перезагрузки. В конце установщик спрашивает, что сделать
дальше: `1` — reboot, `2` — relogin (выйти в экран входа), `3` — ничего не
делать (Enter = ничего). Авто-релогина и авто-перезагрузки нет — текущая
графическая сессия и терминал остаются живы. В неинтерактивном запуске (не
TTY) он просто завершается и ничего не трогает. Reboot нужен, если менял
ядро/загрузчик, relogin — если менялись переменные сессии или GTK-тема.

На слабых машинах установщик сам ограничивает параллелизм сборки:
при RAM < 3 ГБ — `max-jobs = 1`, `cores = 1`, плюс временный zram-swap в
live-окружении (если swap ещё не включён); при RAM < 4 ГБ — 1 job / 2 потока.
После установки на 2–3 ГБ RAM включается `modules/low-memory.nix`.
Перед загрузкой установщик параллельно проверяет скорость официального
`cache.nixos.org` и зеркал TUNA, BFSU, SJTU, ZJU, NJU, CERNET (все подписаны
ключом `cache.nixos.org`) и ставит самое быстрое первым через
`?priority=1`, остальные — с возрастающим приоритетом как fallback. Это
особенно заметно в РФ, где официальный кэш/GitHub могут быть задушены или
недоступны, а зеркала — наоборот. Выбор записывается в `local.nix` и
используется уже при префетче зависимостей от root (демон Nix принимает
`substituters` от trusted-пользователя), а после `switch` попадает в
`/etc/nix/nix.conf` — обычный `rebuild` тоже качает с быстрого зеркала.
Скрипт и архив репозитория перебирают GitHub-прокси с короткими таймаутами
(6 с на соединение и обрыв при скорости ниже 1 КБ/с), а не зависают на
заблокированном `codeload.github.com`. `http-connections = 50` качает больше
файлов параллельно; зависшая загрузка обрывается через 30 секунд
(`stalled-download-timeout`) и повторяется до 5 раз, а не висит минутами.
Для Noctalia в патче включена оптимизация `-Doptimization=2`
вместо `-O3` из release — компиляция ~1200 C++ файлов заметно легче и быстрее
на слабой VM. Полная пересборка Noctalia случается только когда меняется
`pkgs/noctalia-square.patch`; конфиг без правки патча использует уже
собранный пакет из store.
Сообщения и прогресс установщика выводятся обычными строками без `\r`;
строка текущего шага обновляется на месте ANSI-последовательностями
(курсор вверх + очистка строки) только если она последняя на экране и
относится к тому же шагу/типу сообщения (например, `Prefetching system
dependencies`), а при изменении ширины терминала печатается заново, поэтому
resize окна не сдвигает и не ломает вывод.

### Обновление без ребута

В `~/nixos-config` нет `.git` (установщик специально удаляет его, чтобы flake
не игнорировал `hardware-configuration.nix`), поэтому `git pull` там не
сработает. Чтобы подтянуть свежий конфиг из репозитория:

```bash
bash ~/nixos-config/install.sh
```

Если правишь файлы прямо в `~/nixos-config`:

```bash
rebuild          # = sudo nixos-rebuild switch --flake ~/nixos-config#<host>
```

Сводка о системе, железе и установленной версии конфига (коммит, билд
установщика в формате `YYYY-MM-DD.N` — дата и номер сборки за этот день,
поколение NixOS, профиль, валидность конфига Niri, фокусное окно;
вывод на английском):

```bash
/info            # = win98-info
```

`switch` **не** перезапускает greetd (это выключено в `modules/desktop.nix`) и
не трогает работающие `noctalia.service`, `dicons.service`,
`wswitcher.service`, `win98-pin.service`, `win98-winsize.service` и
`desktop-wallpaper.service` (mpvpaper): для них задан
`X-SwitchMethod = "keep-old"`, поэтому
установка/`rebuild` не роняют оболочку и не закрывают терминал. Новые
бинарники, иконки и настройки оболочки применятся после перезахода
(`relogin`); при желании можно вручную
`systemctl --user restart noctalia dicons wswitcher win98-pin win98-winsize`. Новые переменные сессии /
GTK-тему тоже применяй перезаходом (`relogin`). Ребут — только после смены
ядра, initrd или загрузчика.

### VirtualBox

Для Niri в VM обязательно: **Display → Graphics Controller = VMSVGA,
Video Memory = 128 MB, Enable 3D Acceleration = ON**. Niri принципиально
не запускается на программном рендере (`software EGL renderers are skipped`),
поэтому с выключенным 3D будет чёрный экран.

## 4. Вход в систему

* Через greet98 логинишься под **eblan** (пароль тот, что задал при установке).
  Экран входа оформлен в Win98Dark: консольный шрифт Monocraft 12x24,
  без синего, заголовок `NixOS`, ASCII-рамка `+-----+` (`+` на углах,
  `-` и `|` на сторонах). Активный стиль — `GREET98_STYLE 10`: белая ASCII-иконка
  NixOS над формой логина и лёгкая анимация фона — мелкие снежинки от
  полностью белых до серых, 8 FPS, без нагрузки; форма логина и часы поверх.
  В `pkgs/greet98.c` сохранены также стили `4` (статичная ASCII-снежинка
  NixOS) и `6` (DOS-терминал `C:\NIXOS> login`). Greeter написан на C (без
  Rust) и собирается за секунды; перерисовываются только изменившиеся ячейки,
  поэтому экран не мерцает, а после неверного пароля сессия входа корректно
  отменяется и можно повторить вход. Последний логин запоминается в
  `/var/cache/greet98/last-user`; если он есть, ввод сразу начинается с поля
  пароля (логин уже подставлен).
  После `switch` новый вид применится после перезагрузки, текущая сессия
  не рвётся.
  Вторая консоль (`Ctrl+Alt+F2`) остаётся обычным текстовым входом для
  диагностики и команд.
* Должен подняться Niri, снизу — таскбар Noctalia (закреплённые ярлыки,
  кнопки окон, часы/трей; кнопки «Пуск» нет: лаунчер открывается по `Mod + D`,
  а `Mod + Shift + Delete` открывает Win98-меню выключения).
* Рабочий стол с иконками и файлами: содержимое `~/Desktop` рисует `dicons`
  (GTK3 + gtk-layer-shell, слой BOTTOM, прозрачный фон поверх обоев Noctalia,
  без серой заливки). Файловый менеджер — **PCManFM**.
* `Mod` — это **Win/Super** (задан явно в `niri.nix`), `Mod + Return` — xfce4-terminal,
  `Mod + E` — проводник PCManFM.
* Обзор-предпросмотр рабочих столов (Niri overview) отключён: hot corner
  в левом верхнем углу выключен (`gestures { hot-corners { off } }`), поэтому
  при входе в сессию он не открывается сам.

Тема: Win98 на тёмно-сером (`themes/win98-dark`) — окна почти чёрные, без
сплошной белой рамки, внутри отступ и пунктир белых точек; кнопки/поля серые
с фаской. Синий не используется вообще, красный — close/ошибки.

Единый стандарт окна — `themes/win98-standard.nix`: цвета (`#101010` фон,
`#1a1a1a` панели/неактивный тайтл, `#242424` активный заголовок, `#ffffff`
текст, `#3a3a3a` рамки, тёмно-красный close), высота заголовка **26 px**,
название приложения по центру и **не жирное**, квадратные кнопки 20×20
(свернуть, квадрат «развернуть», close — простая тонкая строчная `x`,
буквальный символ Monocraft, а не жирная иконка) и шрифт Monocraft 12. Из него
собираются GTK3/GTK4 и libadwaita (`win98StandardCss`), Firefox
`userChrome.css`, xfce4-terminal (CSD 26 px: центрированный заголовок и close
с тонким `x`), Niri (квадратные окна/попапы,
`tiled-state`, тонкая рамка 1px `#3a3a3a` вокруг всех окон и индикаторы
вкладок в палитре стандарта); VSCodium (custom title bar, centered title,
весь UI принудительно на Monocraft патчем workbench CSS, DOM-кнопки с
буквальной `x` в close) и Spotify (XWayland, весь UI на Monocraft, верхняя
полоса и палитра Encore, белая CEF-полоса заголовка убрана LD_PRELOAD-шимом
`cef_noframe`) приведены к тем же цветам.
Fullscreen-окна (видео в Firefox, игры) — исключение: Niri отключает
clip-to-geometry, клиенты убирают заголовок сами. Меняешь стандарт в одном
файле — подтягивается везде. Иконки — оригинальная тема Windows 98 `Chicago95`
(исходники Chicago95 v3.0.1 через `fetchzip`, пакет `win98-icons`) в `gtk.iconTheme` и dconf: PCManFM,
рабочий стол и GTK-приложения показывают одни и те же иконки Win98 без
пересборки и пикселизации. Для иконок, которых нет в Chicago95, включён
фолбэк на Adwaita/hicolor. Курсоры Chicago95, везде (GTK3/GTK4/dconf, Niri,
терминал, Firefox, VSCodium, Spotify) шрифт Monocraft. Сглаживание FreeType
включено (`antialias = true`, `hinting = slight`), встроенные bitmap-глифы и
Terminus убраны — буквы не «рвутся» на ступеньки и не подменяются пиксельными
bitmap-фолбэками.
Обои выбираются в «Настройках рабочего стола» (ПКМ по столу → Desktop
Settings… → «Обои»): сплошной цвет, изображение, Perlin-анимация или видео
(через `mpvpaper`), режим заполнения, звук и аппаратное декодирование.
Генератор анимированных Perlin-обоев — `perlin-wallpaper` (кнопка
«Пересоздать» или `perlin-wallpaper --force`).
Панель Noctalia снизу, толщиной 48 px,
радиусы 0, без обводки и без кнопки «Пуск»; у системных виджетов справа (tray,
громкость, сеть, батарея, часы) остались подложки-капсулы и подсветка при
наведении, как раньше, а у иконок приложений в таскбаре капсулы нет (`capsule = false`
в `[widget.taskbar]`); лаунчер — по `Mod + D`
(центр управления — `Mod + S`; вкладки Power и Weather в нём скрыты, погода
полностью отключена). `Mod + Shift + Delete` открывает Win98-диалог
«Shut Down Windows» (`pkgs/powermenu.c`, GTK3 + gtk-layer-shell, слой OVERLAY):
Lock, Log Off, Suspend, Restart, Shut Down; серый не-жирный заголовок, тонкий
`x`, Monocraft, квадраты без синего, пунктирная белая рамка фокуса.
Управление: стрелки вверх/вниз + Enter или клик по пункту, Esc / крестик /
клик мимо / повторный `Mod + Shift + Delete` закрывают. Для Restart нужно
одно подтверждение: первое нажатие красит надпись в красный, второе
перезагружает. Для Shut Down подтверждений два: первое красит «Shut Down» в
красный, второе меняет надпись на красную «Request Shut Down», и только
третье нажатие выключает. Смена выбранного пункта/Esc/закрытие сбрасывают
подтверждение. Действия идут через `noctalia msg session lock` /
`lock-and-suspend`, `niri msg action quit --skip-confirmation` и
`systemctl reboot` / `poweroff`. В нижнем таскбаре закреплены ярлыки
(`pcmanfm`, Firefox, VSCodium, xfce4-terminal, Spotify): порядок меняется
перетаскиванием и сохраняется. Отдельного дока слева нет. Незапущенные
закреплённые ярлыки не затемняются и не подсвечиваются при наведении;
точка под иконкой отмечает только запущенные приложения. В контекстном
меню приложения в таскбаре (ПКМ) есть пункт «Открыть» — запускает ещё один
экземпляр/окно, даже если приложение уже запущено.

Уведомления Noctalia ограничены пятью видимыми карточками (`max_visible = 5`)
и шириной 300 px. Уведомление о сохранённом скриншоте (`category =
"screenshot"`, пропатчено в `pkgs/noctalia-square.patch`) показывается без
иконки, заголовка, имени приложения и полосы прогресса — только путь к файлу
и кнопки «Открыть» (открывает PCManFM в папке снимка с выделенным файлом).
Таймер — 3 секунды; повторный скриншот заменяет предыдущее такое уведомление
по `replacesId`, поэтому одинаковые сообщения не наслаиваются.

В нижнем баре номера рабочих столов не показываются (центр бара пустой).
В Niri объявлены девять постоянных именованных столов (`"1"`…`"9"`):
они существуют всегда, даже пустые, поэтому переключаться между ними
можно в любом состоянии (`Mod + 1..9`, `Mod + U / I`, `Mod + Tab`);
`Mod + Ctrl + 1..9` переносит активную вкладку/окно на выбранный стол, а
`Mod + Ctrl + Shift + 1..9` — всю колонку со всеми вкладками. **wswitcher**
(`pkgs/wswitcher.c`, GTK3 + gtk-layer-shell, слой TOP, клавиатуру и фокус
не забирает, клик просто скрывает) работает как классический Alt+Tab / Mod+Tab:
зажми Alt и нажимай Tab — по центру экрана появляется карточка с серым
заголовком `Workspace N` и числом окон, ниже — вертикальный список вкладок
(одно окно в строке): окна текущего стола в порядке недавнего использования,
у каждого иконка приложения (из темы иконок по `app_id`/`.desktop`) и
заголовок; выбранная строка инвертирована белым (срочные с красной меткой),
`Shift+Tab` идёт назад, удержание Tab прокручивает, `Esc` отменяет.
Отпустил Alt — выбранное окно получает фокус, карточка сразу исчезает.
`Mod+Tab` / `Mod+Shift+Tab` открывает такую же вертикальную карточку
`Workspaces` со списком рабочих столов текущего выхода (номер/название и
число окон); `Shift+Tab` листает назад, удержание Tab прокручивает, `Esc`
отменяет, отпустил Mod — выбранный стол получает фокус через Niri IPC.
`Alt+Tab`/`Alt+Shift+Tab` и `Mod+Tab`/`Mod+Shift+Tab` в Niri привязаны к
no-op (`spawn "true"`), чтобы клавиши не уходили в приложения; состояние
Alt/Meta/Shift/Tab/Esc читается из `/dev/input/event*` (пользователь
в группе `input`), фокус отправляется через Niri IPC. Если evdev недоступен,
HUD на 1.8 секунды показывается при переключении стола как fallback.
Предыдущий вариант «HUD только пока зажат Mod» сохранён в ветке
`variant/hold-mod-hud` (тег `wswitcher-hold-mod`, коммит `4b2af54`).
Это отдельный `wswitcher.service`, как и у dicons: пересборка его не
перезапускает, а при сбое systemd поднимает снова.

**Закрепление окна поверх остальных и на всех рабочих столах** — `win98-pin`
(`pkgs/winpin.c`, отдельный сервис `win98-pin.service`): `Mod + P` переключает
закрепление активного окна. Закреплённое окно принудительно переводится во
floating (Niri рисует плавающие окна поверх тайловых) и при смене активного
стола его монитора переносится на этот стол через Niri IPC с сохранением
размера и позиции (`focus=false`, фокус не крадётся). Работает и для нескольких
столов, и для нескольких мониторов (окно следует за активным столом своего
выхода). Мини-плеер Firefox (Picture-in-Picture) по window-rule сразу
открывается плавающим; `Mod + P` закрепляет его на всех столах. Повторное
`Mod + P` открепляет окно (оно остаётся плавающим на текущем столе). Размер
закреплённого окна настраивается по горизонтали и вертикали: когда оно в
фокусе — обычными `Mod + Minus/Equal` (ширина ±10%) и
`Mod + Shift + Minus/Equal` (высота ±10%); без передачи фокуса —
`Mod + Alt + Left/Right` (ширина) и `Mod + Alt + Up/Down` (высота), а также
`Mod + Alt + Minus/Equal` и `Mod + Alt + Shift + Minus/Equal`. Сервис
пересборка не перезапускает (`keep-old`), состояние закреплённых окон
переживает перезапуск сервиса в рамках одной сессии Niri; при выходе из Niri
список очищается.

**Запоминание размеров окон** — `win98-winsize` (`pkgs/winsize.c`, отдельный
сервис `win98-winsize.service`, GLib + json-glib): слушает Niri IPC EventStream
и для каждого приложения (ключ — `app_id`, fallback — заголовок окна) помнит
последний обычный размер окна. При следующем открытии окна размер
восстанавливается через `SetWindowWidth`/`SetWindowHeight` (`SetFixed`), в том
числе после закрытия приложения и после перезагрузки: состояние лежит в
`~/.local/state/win98-winsize.state`. Fullscreen/развёрнутые на весь экран
окна и плавающие диалоги с открытым основным окном того же приложения не
сохраняются, поэтому не затирают нормальный размер. Размер терминала
(`xfce4-terminal`) не запоминается: он всегда открывается стандартно — 65%
ширины и вся высота рабочей области, минимум 640×400 (window-rule в Niri,
плюс `misc-default-geometry=120x36` в Xfconf). Сервис `keep-old`,
пересборка его не перезапускает. Диагностика:

```bash
systemctl --user status win98-winsize
journalctl --user -u win98-winsize -b
WIN98_WINSIZE_DEBUG=1 win98-winsize   # отладочный лог (остановив сервис)
```

**Игры из Steam всегда на столе «2»** — `win98-steamws`
(`pkgs/steamws.c`, сервис `win98-steamws.service`, GLib + json-glib): слушает
Niri IPC EventStream, для новых окон читает окружение процесса и его
родителей в `/proc` (`SteamAppId`, `SteamGameId`, `STEAM_COMPAT_APP_ID`), и
если это игра Steam — переносит окно на рабочий стол `"2"` через
`MoveWindowToWorkspace` (`focus=false`, фокус не переключается). Дополнительно
Niri window-rule сразу открывает на столе `"2"` окна с `app_id`, начинающимся
на `steam_app_`. После переноса игру можно вручную перетащить на другой стол.
Диагностика:

```bash
systemctl --user status win98-steamws
journalctl --user -u win98-steamws -b
WIN98_STEAMWS_DEBUG=1 win98-steamws   # отладочный лог (остановив сервис)
```

Терминал — **xfce4-terminal** (GTK3/VTE, запускается по `Mod + Return` и с
иконки в таскбаре). Консольные приложения вроде `htop` и `btop` из лаунчера
и таскбара запускаются через `xfce4-terminal -x` (а не `-e`, который в
xfce4-terminal принимает только одну строку команды). Оформлен под
Win98Dark: Monocraft, квадратная
рамка/заголовок, тёмный фон `#101010`, живая ANSI-палитра
(красный/зелёный/янтарный/синий/пурпурный/бирюзовый и яркие варианты,
жирный текст подсвечивается яркими цветами), непрозрачный фон, меню и
панель инструментов скрыты. Настройки — в `home/eblan/default.nix`
(канал Xfconf `xfce4-terminal`, файл `~/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-terminal.xml`).

Рабочий стол с иконками и файлами — **dicons** (`pkgs/dicons.nix`,
исходник `pkgs/dicons.c` — форк [Geronymos/desktop-icons](https://github.com/Geronymos/desktop-icons)):
GTK3 + gtk-layer-shell, слой BOTTOM с полностью прозрачным фоном (CSS-окно,
overlay и canvas принудительно transparent, RGBA-visual) — над обоями Noctalia
и под окнами, раскладке Niri не мешает, серого фона нет и обои не перекрываются. Показывает файлы,
папки и ярлыки `.desktop` из `~/Desktop` (XDG user dir), сам обновляет список,
запуск двойным кликом, drag-and-drop с рабочего стола и на него, выделение
мышью/рамкой, иконки 32×32 по умолчанию. ПКМ по столу: «Create» → папка или файл (`.txt`, `.png`, `.md`, `.json`,
`.js`, `.lua`, `.sh`), «Вставить», «Arrange Icons» (разложить по сетке),
«Desktop Settings…» (размер значков и подписей, шаг сетки, сетка вкл/выкл,
привязка при перетаскивании, подписи, обои, включая анимированные),
«Открыть терминал здесь», «Открыть в PCManFM»; ПКМ по иконке: «Открыть»,
«Копировать», «Вырезать», «Переименовать…», «В корзину», «Удалить»,
«Свойства» (координаты ПКМ считаются в bin-window, поэтому меню иконки открывается).
Если файл(ы) выделены на рабочем столе, ПКМ по пустому месту открывает меню
действий с выделенными файлами, а не меню рабочего стола. Открытие папки с
рабочего стола (и «Открыть в PCManFM») открывает новое окно PCManFM на текущем
рабочем столе через Niri IPC (`spawn`). У контекстного
меню на рабочем столе нет фона, рамки и разделителей — только текст пунктов
(при наведении текст краснеет). Создание — без диалогов и
выбора имени: папка/файл сразу создаётся с уникальным именем по умолчанию
(`New Folder`, `New Text.txt` и т.п.) и выделяется. Переименование — тоже
без окна, встроенным полем поверх иконки (ПКМ → «Переименовать…», Enter —
сохранить, Esc — отмена, клик мимо — сохранить). Иконки на столе можно
перетаскивать (позиции хранятся в скрытом `~/Desktop/desktop.ini`, как в
Windows; позиции удалённых и перемещённых файлов — в скрытом
`~/Desktop/cache.ini`, поэтому восстановленный файл возвращается на старое
место; оба файла скрыты в dicons и PCManFM). При клике по иконке её подпись
разворачивается целиком (без обрезки в две строки) поверх соседних иконок.
Позиции не пересчитываются и не
сохраняются до получения полного размера экрана (защита от стартового
GTK-окна), а случайно «сложенные» в одну точку иконки автоматически
раскладываются заново; перетаскивание на иконку папки перемещает файл
в неё, перетаскивание с/на стол — move/copy, а перетаскивание файлов с
рабочего стола в другие программы (PCManFM, браузер, терминал и т.п.)
передаёт их через `text/uri-list` (copy/move). Перемещения файлов между
рабочим столом и PCManFM (перетаскиванием, вырезанием или переименованием)
пишутся в общий журнал `~/.local/share/nixos-config/file-undo.log`, поэтому
`Ctrl+Z` отменяет, а `Ctrl+Shift+Z` / `Ctrl+Y` повторяет их в обоих местах.
Курсор при перетаскивании больше не подменяется на «захват» с лишним плюсом.
Файловый менеджер — **PCManFM** (`Mod + E`, `inode/directory`,
ярлык в таскбаре). Вкладки компактные, в стиле Win98Dark: квадратные,
тонкая рамка, активная светлее, кнопка закрытия — тонкий `x`. Выделение в
PCManFM (список/иконки) и на рабочем столе —
общий стиль Win98Dark: прозрачный фон и пунктирная белая рамка; у рабочего
стола та же рамка и для выделения мышью. Иконки — оригинальная тема Windows 98
**Chicago95** (исходники v3.0.1, она же даёт курсоры): папки, «Мой компьютер»,
корзина, файлы (включая `.txt`) и GTK-приложения выглядят одинаково в PCManFM
и на рабочем столе. GVfs для корзины/сети/дисков включён в
`modules/desktop.nix`.

Настройки рабочего стола хранятся в `~/.config/win98-desktop/desktop.conf`;
`dicons` следит за файлом (плюс секундная проверка mtime как страховка) и
применяет размеры/сетку/подписи сразу, а окно настроек перерисовывает
чекбоксы и поля по клику без переоткрытия. Изменения в окне настроек
применяются кнопкой «Применить» внизу (обои — ей же); включённые чекбоксы
подсвечиваются белой заливкой с чёрной галочкой (при наведении/фокусе —
светлая рамка), поэтому состояние видно сразу.
Сохранённые обои
применяет `desktop-wallpaper.service` (`desktop-settings --apply-wallpaper`)
при входе; анимированные обои рисует `mpvpaper` на слое background под
иконками, а Noctalia на это время отключает свой фон.

Noctalia, `dicons`, `desktop-wallpaper`, `wswitcher`, `win98-pin` и
`win98-winsize` запускаются как **systemd user services** (`noctalia.service`,
`dicons.service`, `desktop-wallpaper.service`, `wswitcher.service`,
`win98-pin.service`, `win98-winsize.service`), а не через `spawn-at-startup`.
Упавшие Noctalia, `dicons`, `wswitcher`, `win98-pin` и `win98-winsize` systemd
перезапускает через 2 секунды. У них `KillMode=process` и
`OOMPolicy=continue`, а Noctalia
запускает приложения из лаунчера/таскбара через `systemd-run` в `app.slice`
(`launch_apps_as_systemd_services`): падение, OOM или перезапуск оболочки не
закрывает терминал, браузер и другие окна. Установщик и `rebuild` не
останавливают работающие Noctalia/dicons/wswitcher/win98-pin/win98-winsize
(`X-SwitchMethod = "keep-old"`).
Если Noctalia упала/не стартовала (не при штатном stop/restart), её
`ExecStopPost` запускает `win98-shell-fallback`: в живой сессии Niri
открывается терминал xfce4-terminal `Win98 recovery` с последними строками
`journalctl --user -u noctalia` — можно починить и пересобрать без ребута.
Терминал открывается только один за раз, не блокирует перезапуск сервиса и
не открывается при обычном stop/restart или выходе из сессии. Посмотреть
статус и причину падения:

```bash
systemctl --user status noctalia dicons wswitcher win98-pin win98-winsize
journalctl --user -u noctalia -b
journalctl --user -u dicons -b
journalctl --user -u wswitcher -b
journalctl --user -u win98-pin -b
journalctl --user -u win98-winsize -b
systemctl --user restart noctalia   # перезапустить вручную
```

На VM оболочка может падать из-за нестабильного 3D-ускорения/OpenGL
(особенно VirtualBox VMSVGA); на реальном NVIDIA-железе драйвер уже
настроен в `modules/nvidia.nix`. Если после падения сервис не поднялся —
смотри `journalctl --user -u noctalia -b` и `coredumpctl list`.

Spotify идёт со Spicetify-темой `Win98` и принудительно через XWayland:
рамка квадратная от Niri, без синих Wayland-CSD; весь интерфейс на Monocraft
(включая Encore-токены `SpotifyMixUI`/`CircularSp` и Shadow DOM), всё
квадратное, палитра и токены Encore ч/б/серый/красный, тёмная основа без
белых вспышек. Белая CEF-полоса заголовка `Spotify Premium` (её рисует сам
CEF на тайловых WM, а не GTK/DOM) убрана LD_PRELOAD-шимом `cef_noframe` из
`modules/packages.nix`, а вместо неё расширение Spicetify
`spicetify/win98-titlebar.js` добавляет стандартный 26px Win98-заголовок
окна (Monocraft, «Spotify» по центру, кнопки свернуть/развернуть/закрыть).
Оформление заголовка лежит в `user.css` (внешний файл не блокируется CSP,
в отличие от инлайнового `<style>`), а `body::before` рисует серую полосу
как аварийный вариант, пока расширение не добавило DOM с кнопками.
Диагностика Spotify: команда `info_spot` (версия конфига, ярлыки,
desktop-файлы, процессы, `cef_noframe`, содержимое установленного пакета).
Шрифт Monocraft задан и через системный `local()`-алиас `Win98Mono`, и
жёстко для всех элементов/Encore-переменных и всех Shadow DOM (перехват
`attachShadow`). Ярлык Spotify (`~/.local/share/applications/spotify.desktop`)
и `~/.local/bin/spotify` жёстко указывают на свежий `spicetify-Win98`, чтобы
не запускался старый бинарник из PATH/прошлого поколения. При пересборке
`home.activation.restartOldSpotify` завершает **все** процессы Spotify (включая
старые ручные/Flatpak/AppImage), удаляет stale `SingletonLock/Socket`, чистит
CEF-кэш и один раз удаляет старые `~/.config/spicetify`, `~/.local/share/spotify`
и Flatpak-данные Spotify; cookies/логин в `~/.config/spotify` сохраняются.
`cef_noframe` проверен на CEF 146.0.10 (Spotify 1.2.95): размер делегата 312,
смещения `is_frameless`/`with_standard_window_buttons` — 208/216; при другом
размере делегата шим теперь безопасно пропускает патч и пишет предупреждение
вместо порчи памяти. После обновления Spotify нужно запустить заново.
Размер окна:
`Mod+F` — полный
экран, `Mod+Shift+F` — половина, `Mod+Ctrl+F` — на всю колонку,
`Mod+Shift+колесо` — ширина окна ±5%.

Предустановлено: VSCodium, Spotify со Spicetify, Throne (TUN через
`programs.throne`), OpenCode (AI-агент в терминале), xfce4-terminal, PCManFM, mousepad, imv,
nodejs/npm, lua 5.4, JDK, python3.

Тема VSCodium теперь своя: `Win98 X` — это палитра расширения Xscriptor `X`,
перенесённая прямо в `home/eblan/vscodium-settings.json` без установки
расширения: цвета лежат в `workbench.colorCustomizations` поверх встроенной
`Visual Studio Dark`, синтаксис — в `editor.tokenColorCustomizations` (с
переопределениями функций/комментариев и подсветкой Lua), semantic highlighting
отключён. Локальное расширение `win98-x-theme` удалено, а его старый след в
`~/.vscode-oss/extensions` чистится при активации конфигурации. Поэтому
расширение **Xscriptor Themes больше не нужно** — его можно удалить, вид не
изменится. Весь UI (включая заголовок и панели) принудительно на Monocraft
через патч workbench CSS, кнопки окна рисуются в DOM (`window.controlsStyle`
= `custom`): заголовок не жирный, close — буквальная тонкая `x`.
После патча CSS пересчитываются `checksums` в `resources/app/product.json`
(MD5 → base64 без `=`), поэтому VSCodium не показывает жёлтое
«Your Code installation appears to be corrupt».

### Оптимизация под слабое железо и VM

* **low-memory профиль** (`modules/low-memory.nix`) включается автоматически
  при RAM < 3 ГБ (HP 625, 2 ГБ): zram swap 100% RAM (zstd), `earlyoom` вместо
  `systemd-oomd` (не убивает niri/noctalia/dicons/wswitcher/win98-pin/win98-winsize/mpvpaper/xfce4-terminal),
  сборка Nix в 1 job / 1 поток, журналы 100/32 МиБ;
* **zram swap** (`zramSwap`, zstd) + `vm.swappiness = 180`,
  `vm.page-cluster = 0`, `watermark_boost_factor = 0` — сжатый swap в памяти
  вместо диска; на обычных машинах 50% RAM, на low-memory — 100%;
* **live zram-swap в установщике** на RAM < 3 ГБ, чтобы локальные пакеты
  (Noctalia, dicons, wswitcher, win98-pin, win98-winsize) не ушли в OOM до первого `switch`;
* **NVIDIA автоматически выключается** на машинах без NVIDIA GPU (HP 625 —
  Radeon HD 4200 на свободном Mesa/radeon), не тянется лишний драйвер. На
  NVIDIA Turing+ (GTX 16xx/RTX 20xx, в том числе GTX 1660 Super) включены
  открытые модули ядра, `modesetting`/`fbdev`, VA-API и сохранение VRAM при
  suspend/resume;
* **микрокод AMD** (`hardware.cpu.amd.updateMicrocode`) включён по умолчанию
  для Ryzen и других AMD CPU;
* **Niri без анимаций** (`animations { off }`) — мгновенные переключения без
  лишней нагрузки на CPU/GPU;
* **Noctalia**: выключены анимации, тени, системный монитор (опрос CPU/RAM/
  сети/GPU/диска), визуализатор звука, опрос Lock-клавиш, анимации/блюр
  локскрина, запрос курсов валют и community-шаблонов;
* **GTK**: отключены анимации и переходы (Win98 + меньше нагрузки);
* **иконки**: оригинальный Chicago95 без генерации и пересборки темы;
* **32-битные библиотеки** (`hardware.graphics.enable32Bit`,
  `pipewire.alsa.support32Bit`) включаются только в профиле с `EXTRAS=1`;
* **Firefox**: на low-memory 1 контент-процесс, кэш 32 МиБ, реже запись
  сессии; на обычных машинах 4 процесса; **VSCodium**: выключены плавные
  прокрутка и анимация курсора;
* урезаны журналы systemd (200/64 МиБ, на low-memory 100/32 МиБ) и раз в
  сутки чистится Nix store.

### Необязательные приложения (extras)

Профиль `nixos-extras` / `vm-extras` выбирается всегда (отключить можно только
явно через `EXTRAS=0`) и добавляет:

* **Steam** (`programs.steam.enable`) — с 32-битной графикой и Steam Runtime;
* **Discord** — клиент из nixpkgs с патчем **Vencord**
  (`discord.override { withVencord = true; }`): плагины, темы, фиксы. Ванильный
  Discord не ставится. В `_app.asar` пропатчен sha256 OpenH264 на собранную в
  Nix библиотеку 2.7.0, а home-manager кладёт её в
  `~/.config/discord/discord_asset_cache/openh264/` — иначе Discord скачивает
  OpenH264 с `ciscobinary.openh264.org` (403) и не декодирует H.264 в звонках,
  трансляциях и видео-вложениях;
* **PineconeMC** — форк PrismLauncher с Ely.by (пакет `pkgs.pineconemc`);
* **PhotoCraft** — бесплатный открытый фоторедактор в духе Photoshop на Rust
  из ArtCraft/Craft Apps (слои, маски, корректирующие слои, PSD/PSB);
* **VSCord** — Discord Rich Presence для VSCodium (расширение ставится
  декларативно, нужен запущенный Discord). При активации home-manager
  сбрасывает кэш `extensions.json` и пересобирает его через
  `codium --list-extensions`, чтобы VSCord появился в уже существующем
  изменяемом каталоге расширений;
* **LuaTools** — установщик `luatools-moon-setup`, который ставит
  slsteam-moon + Lumen + плагин LuaTools в домашний каталог и докладывает
  перенесённые с Windows манифесты из `luatools/manifests/` (см. ниже).

Steam и Minecraft занимают много места: extras лучше включать не на 20-гиговой
VM, а на обычном диске.

**Мышь в Discord (Push-to-Talk):** боковые кнопки мыши (`09da:f613`) через
`services.keyd` отдаются системе как клавиши: Mouse5 (`BTN_EXTRA`, в keyd —
`mouse2`) → `F13`, Mouse4 (`BTN_SIDE`, `mouse1`) → `F14`. Выбери в Discord
«Настройки → Голос и видео → Режим рации» и нажми нужную боковую кнопку
(или назначь `F13`/`F14` вручную) — Discord увидит клавишу и запишет её в PTT.
Левая/правая/средняя кнопки и прокрутка не меняются.

**Частота экранов 60 Гц:** сервис `win98-display60` держит все выходы Niri
(физический монитор и виртуальные дисплеи) в режиме 60 Гц вместо
предпочтительных ~74.9 Гц. Это аналог выбора «60 Гц» в панели NVIDIA для
Wayland/Niri: он выбирает режим 60 Гц с тем же разрешением, что и текущий,
переключает через `niri msg output` и повторяет проверку каждые 3 секунды —
после переподключения монитора, появления нового выхода или перезагрузки
конфига Niri лок возвращается сам. Установщик сразу запускает сервис после
обновления — перелогин не нужен.

LuaTools ставится после первого запуска Steam (иначе установщик не найдёт
нативный Steam). Перед запуском закрой Steam — установщик не стартует его
автоматически (`--nolaunch`):

```bash
luatools-moon-setup
```

Скрипт запускается от обычного пользователя, ничего в NixOS не меняет и
ставит стек в `~/.local/share/Lumen` + конфиг SLSsteam в `~/.config`.
Манифесты игр `<appid>.lua` из Windows лежат в `luatools/manifests/` (107 шт.);
и активация home-manager, и `luatools-moon-setup` копируют отсутствующие файлы
в `<Steam>/config/stplug-in/` (`~/.steam/steam`, `~/.steam/debian-installation`,
`~/.local/share/Steam`), не перезаписывая уже существующие — их может обновлять
сам плагин LuaTools.

### OpenCode: перенос с Windows

OpenCode уже установлен в профиль (сборка 2.6.6 из официального релиза, как и
на Windows — чтобы открылись все сессии из новой схемы БД, а не только старые).
Конфиг, API-подключения и чаты с Windows переносятся через общий D:, без
секретов в git:

1. В Windows собери бандл в `D:\opencode-migration` (из папки репозитория):

   ```powershell
   node prepare-opencode-migration.js
   ```

   Скрипт копирует `opencode.jsonc`/плагины, `auth.json`, online-backup
   `opencode.db` (через `node:sqlite`, можно при запущенном OpenCode), нужное
   состояние TUI и известные API-переменные окружения в `env.sh`. В бандл не
   попадают `service.json`, Windows `node_modules`, логи, WAL/SHM, locks/pty.

2. В NixOS обнови конфиг (сборка `2027-01-02.6+`) и выполни:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/migrate-opencode.sh | bash
   ```

   Скрипт сам найдёт `D:\opencode-migration` на любом смонтированном томе
   (при необходимости смонтирует NTFS-том с меткой «Новый том» / «новый-том» / New Volume
   read-only через udisks2; если том уже смонтирован root-only и недоступен
   пользователю, перемонтирует его read-only с корректными `uid`/`gid`, а в
   крайнем случае сделает временный read-only монтаж через `sudo`), проверит
   `KEYSUMS`, остановится, если OpenCode запущен, сохранит старые каталоги как
   `*.bak-ГГГГММДД-ЧЧММСС` и перенесёт данные. Ключи попадают в
   `~/.config/opencode/env.sh` (`chmod 600`), который подхватывает обёртка
   `opencode`; поэтому они работают и из терминала, и из лаунчера Noctalia.
   Скрипт также убирает Windows `node_modules`, выключает фоновую
   компактизацию и задаёт явные лимиты моделей tokenharbor/cheapllm/ollama
   (вместо дефолтных 200k), чтобы бесплатные 4/4.5 МБ лимиты не вызывали
   бесконечное «Compacting». Эти же настройки (плюс ограничение inline-картинок
   до 2 МиБ, поддержка обеих схем `provider/options` и `providers/settings`)
   автоматически применяются к `~/.config/opencode/opencode.json(c)` при каждом
   rebuild/обновлении через home-manager activation — запущенный OpenCode не
   перезапускается, файл заменяется атомарно с резервной копией
   `*.bak-compaction`. Обёртка `opencode` отключает сетевую загрузку
   каталога models.dev при старте (`OPENCODE_DISABLE_MODELS_FETCH=true`).
   После переноса/обновления обёртка (а также home-manager activation при
   rebuild) автоматически чинит состояние: переписывает пути `D:/...` →
   `/mnt/d/...` в `opencode.db` и JSON-состоянии TUI, снимает зависшие
   `time_suspended`-маркеры (иначе OpenCode при старте сам продолжает
   последний прерванный чат и упирается в лимит бесплатной модели),
   останавливает in-flight состояние после аварийного закрытия/ребута
   (busy-сессии без `time_idle`, `job` со статусом `running`, tool-части
   `running`/`streaming`, незавершённые assistant-сообщения и compaction) —
   иначе TUI навсегда показывает «думает» — и убирает из автооткрываемых
   вкладок гигантские сессии (>2500 сообщений), не удаляя историю чатов.
   Если rebuild прошёл при открытом OpenCode, починка выполнится при
   следующем запуске. Исходные JSON сохраняются как `*.bak-workspace`.
   После проверки удали `D:\opencode-migration` — там лежат ключи и база чатов.

3. Если история уже перенесена, а OpenCode пишет, что не найден
   `D:\d\nix conf` (старые пути Windows в базе и состоянии TUI), закрой
   OpenCode и перепиши пути на `/mnt/d/...`:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/fix-opencode-workspace.sh | bash
   ```

   Скрипт сам смонтирует D: в `/mnt/d` (при необходимости через sudo),
   обновит проекты/сессии в `opencode.db`, ключи `cwd` в состоянии TUI,
   снимет зависшие suspended-сессии, прервёт зависшие busy-сессии,
   running-jobs/инструменты и незавершённые assistant/compaction и уберёт
   вкладки гигантских сессий (история чатов в базе сохраняется). Исходные
   JSON-файлы состояния сохраняются рядом как `*.bak-workspace`.

4. Если OpenCode всё ещё зависает на «Compacting» (например, конфиг не
   обновился или нужно поправить Windows `node_modules`), закрой его и примени
   безопасные настройки компактизации вручную (фоновая сводка выключена,
   свежий хвост не удерживается целиком, лимиты моделей явные, inline-картинки
   ограничены; исходный `opencode.jsonc` сохраняется как `*.bak-compaction`,
   Windows `node_modules` отодвигается в сторону):

   ```bash
   curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/fix-opencode-compaction.sh | bash
   ```

   После этого открой OpenCode; тяжёлый старый чат должен продолжиться после
   автоматической компактизации (или команды `/compact`). Если OpenCode
   по-прежнему зависает или не сохраняет чаты после старого импорта с NTFS,
   причина обычно в файлах без права записи или stale WAL/SHM. Импорт с
   `.14` удаляет WAL/SHM у standalone-копии БД, а home-manager при каждом
   переключении поколения возвращает `u+rwX` на
   `~/.config/opencode`, `~/.local/share/opencode`,
   `~/.local/state/opencode`. Для диагностики (OpenCode закрыт):

   ```bash
   ls -la ~/.local/share/opencode ~/.local/state/opencode ~/.config/opencode
   opencode --version
   opencode run "hi" 2>&1 | tee /tmp/opencode-test.log
   ```

#### OpenCode: данные на локальном ext4

База чатов и состояние TUI OpenCode должны жить на локальном ext4, а не на
NTFS/FUSE (D:): SQLite WAL на FUSE периодически подвисает, из-за чего агент
бесконечно «думает» и не отвечает на сообщения.

* `~/.local/share/opencode` — обычный локальный каталог (`opencode.db`, сессии);
* `~/.local/state/opencode` — обычный локальный каталог (состояние TUI);
* конфиг остаётся локально в `~/.config/opencode`;
* старая копия на D: (`/mnt/d/opencode`) остаётся только как резерв.

Если остались старые ссылки на `/mnt/d/opencode/data` и `/mnt/d/opencode/state`,
установщик после switch переносит данные обратно на локальный ext4, если
OpenCode закрыт; если OpenCode был запущен при обновлении, обёртка `opencode`
сделает это перед следующим запуском (когда процесс `libexec/opencode` уже не
работает). Вручную — пункт 3 меню установщика или:

```bash
curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/move-opencode-to-local.sh | bash
```

Скрипт требует закрытый OpenCode, копирует данные с D: во временный каталог на
локальном диске, сверяет sha256 `opencode.db` (и `opencode.db-wal`, если есть)
и число файлов, затем заменяет ссылки настоящими каталогами. Копия на D: не
удаляется. Повторный запуск безопасен (уже локальные данные пропускаются).

### Обход блокировок: zapret2

`modules/zapret.nix` включает [`services.zapret2`](https://github.com/bol-van/zapret2)
— DPI-обход через NFQUEUE (`nfqws2`, zapret2) с Lua. В pinned nixpkgs лежит
zapret2 1.0.7, поэтому пакет переопределён на 1.0.9 (в нём есть нужные
`wssize`/`wssize_fixer` и фиксы `wssize`). Профили повторяют
`general (ALT).bat` из
[`Flowseal/zapret-discord-youtube`](https://github.com/Flowseal/zapret-discord-youtube):
`GooglevideoWS` (штатный режим `ws-disorder`: `wssize_first_retry`,
`wssize_compensate`, `wssize:wsize=1:scale=1`, `multidisorder`), YouTube/Google
TLS, Discord media и voice, Domain TLS/QUIC, IP TLS/QUIC. Глобально включён
`--ipcache-hostname=1` (нужен `wssize-retry.lua`). GameFilter из Flowseal
отключён.
Lua-скрипты (включая `wssize-compensate.lua`), списки и нужные fake-блобы
скопированы из Flowseal (commit `fa154614d65b663928d8d83d5349fa538ede7713`)
в каталог `zapret/`; к общему списку доменов добавлены rutracker, GitHub и
NixOS-кэши (`list-extra.txt`). Остальной трафик идёт напрямую.

Сервис слушает `nfqws2@default`, firewall на nftables (модуль сам включает
`networking.nftables`): TCP 80/443/2053/2083/2087/2096/8443 и UDP
443/19294-19344/50000-50100. `maxPackets = null`, потому что `wssize`
для `GooglevideoWS` должен видеть пакеты на протяжении всего TCP-соединения,
а не только первые 16.
Параметры зависят от провайдера: если не работает — подбери стратегию от root
и поправь `services.zapret2.profiles`:

```bash
sudo nix-shell -p zapret2 --command blockcheck2
systemctl status nfqws2@default
journalctl -u nfqws2@default -f
```

### Dual-boot и диски

Установщик не трогает и не форматирует разделы Windows. Общий D: (метка
«Новый том») монтируется штатной NixOS-записью `fileSystems."/mnt/d"` —
никаких отдельных сервисов, watchdog, udev-правил и polkit для монтирования
нет. `install.sh` определяет UUID/PARTUUID NTFS-раздела D: и записывает в
`hosts/nixos/disk-d.nix`:

* `device = "/dev/disk/by-uuid/..."` (или `by-partuuid`, если UUID пуст) —
  метка с пробелом/кириллицей больше ни на что не влияет;
* `fsType = "ntfs-3g"`, опции `rw`, `uid=1000`, `gid=100`, `umask=022`,
  `recover`, `nofail`, `x-systemd.device-timeout=30s`;
* systemd сам создаёт `mnt-d.mount` и поднимает `/mnt/d` при загрузке до
  входа в сессию; `nofail` не блокирует загрузку, если диска нет;
* `recover` чинит dirty-флаг NTFS после Windows/Fast Startup;
* при обновлении установщик сохраняет UUID/PARTUUID из старого `disk-d.nix`,
  даже если метка изменилась или раздел не найден по метке.

Home-manager при каждом rebuild создаёт/обновляет ссылку `~/D:` → `/mnt/d`,
так что путь `~/D:/d/nix conf` указывает на тот же диск. После успешного
switch установщик, если `/mnt/d` ещё не смонтирован, запускает штатный
`mnt-d.mount`, `sudo mount /mnt/d` или `mount-d.sh` и выводит статус при
ошибке.

Обёртка `opencode` перед запуском переносит старые ссылки
`~/.local/share/opencode` и `~/.local/state/opencode` с `/mnt/d/opencode`
обратно на локальный ext4 (`move-opencode-to-local.sh`), если OpenCode закрыт.
Висячая ссылка не отдаётся OpenCode: выводится понятное сообщение вместо
`ENOENT ... mkdir .../opencode/log`. Никаких перезапусков сервисов обёртка не
делает.

Если D: уже смонтирован udisks в `/run/media/...` или штатный `mnt-d.mount`
не поднялся, можно вручную перемонтировать его в `/mnt/d` без ребута:

```bash
curl -fsSL https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/mount-d.sh | bash
```

Скрипт создаёт ссылку `~/D:` → `/mnt/d`, переносит занятое монтирование через
`mount --move`, не оставляет read-only: монтирует через `ntfs-3g` с `recover`,
затем `remove_hiberfile` и `force` (крайний случай для dirty/hibernated-тома),
проверяет реальную запись от пользователя и при неудаче отмонтирует раздел,
показав ошибки. Метка «Новый том»
ищется в `lsblk`/`blkid`/udev с декодированием `\xHH`; если автоопределение
не сработало, скрипт печатает `lsblk`, а раздел можно указать вручную:
`MOUNT_D_DEV=/dev/nvme0n1p3 bash <(curl -fsSL ...)`. `services.udisks2`,
`ntfs-3g`/`ntfsfix` и поддержка NTFS также включены; для пользователя `eblan`
правило polkit разрешает монтировать/отмонтировать другие файловые системы
через udisks2 без пароля.

### Firefox

Расширения из моего профиля ставятся декларативно политикой Firefox
`ExtensionSettings` (при первом запуске скачиваются с addons.mozilla.org и
включаются): uBlock Origin, Dark Reader, Return YouTube Dislike, YouTube
NonStop, To Google Translate, TWP, Auto Tab Discard, FrankerFaceZ, Mod Portal
Radar, AiBlock for YouTube. HTTP/3 в Firefox выключен (`network.http.http3.enable
= false`), чтобы YouTube шёл по TCP 443, который обходит zapret2.

Если панель осталась сверху или тема не применилась — значит GUI Noctalia
записал старые настройки в `~/.local/state/noctalia/settings.toml` (этот файл
перекрывает `~/.config/noctalia/config.toml`). Удали его и перезапусти сессию:

```bash
rm ~/.local/state/noctalia/settings.toml
```

Установщик делает это автоматически один раз (старый файл сохраняется рядом
как `settings.toml.bak`), чтобы новая панель и тема применились.

Основные бинды:

| Клавиши | Действие |
|---|---|
| `Mod + Return` | терминал |
| `Mod + Q` | закрыть окно |
| `Mod + F` | развернуть колонку |
| `Mod + Shift + F` | fullscreen |
| `Mod + Shift + Delete` | Win98-меню выключения (Lock / Log Off / Suspend / Restart / Shut Down; подтверждения для Restart/Shut Down) |
| `Mod + D` | лаунчер Noctalia |
| `Mod + E` | проводник PCManFM |
| `Mod + S` | control center |
| `Mod + Shift + C` | история буфера обмена |
| `Mod + Esc` | заблокировать |
| `Mod + Shift + S` | скриншот области (компактное уведомление с путём и кнопкой «Открыть» — PCManFM с выделенным файлом; гаснет через 3 с и заменяет прошлое такое же) |
| `Mod + P` | закрепить/открепить активное окно: плавающее поверх остальных + на всех рабочих столах (как мини-плеер Firefox; работает для любого окна) |
| `Mod + Alt + Left / Right` | ширина закреплённого окна −/+10% (без передачи фокуса) |
| `Mod + Alt + Up / Down` | высота закреплённого окна +/−10% (без передачи фокуса) |
| `Mod + Alt + Minus / Equal` | ширина закреплённого окна −/+10% |
| `Mod + Alt + Shift + Minus / Equal` | высота закреплённого окна −/+10% |
| `Mod + 1..9` | рабочие столы |
| `Mod + Ctrl + 1..9` | перенести активную вкладку/окно на стол |
| `Mod + Ctrl + Shift + 1..9` | перенести всю колонку (со всеми вкладками) на стол |
| `Mod + U / I` | стол вниз / вверх |
| `Mod + Ctrl + U / I` | перенести активную вкладку/окно на стол вниз / вверх |
| `Mod + Ctrl + Shift + U / I` | перенести всю колонку на стол вниз / вверх |
| `Mod + Comma` | собрать окна в одну колонку (нужно для вкладок) |
| `Mod + W` | включить/выключить вкладки в текущей колонке |
| `Mod + Up / Down` | вкладки в колонке, а если вкладок нет — стол вниз / вверх |
| `Mod + колесо / тачпад вверх-вниз` | вкладки Niri в текущей колонке по кругу, а если окно одно — вкладки приложения (`Ctrl+PageUp/Down`; Spotify — `Alt+Left/Right`) |
| `Mod + Ctrl + колесо / тачпад влево-вправо` | двигать камеру по колонкам воркспейса влево/вправо (`focus-column-left/right`) |
| `Mod + Shift + E` | выйти из Niri |
| `Alt + Shift` | переключение ru/en |

`Mod + колесо / тачпад` вызывает хелпер `win98-wheel-flip`
(`home/eblan/win98-wheel.sh`): он спрашивает окна у Niri IPC. Если в текущей
колонке больше одного окна Niri (в tabbed-режиме `Mod + W` это вкладки Niri),
переключает окно по кругу через `focus-window-down-or-top` /
`focus-window-up-or-bottom`. Если окно одно — шлёт приложению
`Ctrl+PageDown/Up` (вкладки Firefox/VSCodium и т.п.; для Spotify —
`Alt+Right/Left`) через `wtype` (`zwp_virtual_keyboard_v1`): виртуальная
клавиатура передаёт только Ctrl/Alt, поэтому `ydotool`/uinput не нужен и
физически зажатый `Mod` не залипает. `Mod + Ctrl + колесо / тачпад`
влево-вправо двигает камеру по колонкам (`focus-column-left/right`).
Горизонтальная прокрутка тачпада без Ctrl не биндится, чтобы случайный
горизонтальный шум при вертикальном свайпе не переключал колонки.

Внутри терминала xfce4-terminal:

| Клавиши | Действие |
|---|---|
| `Ctrl + Shift + C` / `Ctrl + Shift + V` | копировать / вставить |
| `Ctrl + Shift + T` | новая вкладка |
| `Ctrl + Shift + W` | закрыть вкладку |
| `Ctrl + Shift + F` | поиск по истории |
| `Ctrl + Shift + N` | новое окно терминала |
| `Ctrl + Shift + Q` | закрыть окно терминала |
| `F11` | fullscreen |
| `Ctrl + +` / `Ctrl + -` / `Ctrl + 0` | размер шрифта / сброс |
| `Ctrl + колесо` | размер шрифта |
| `Shift + PageUp / PageDown` | прокрутка истории (4000 строк) |
| выделение мышью | сразу копирует в системный буфер |

## 5. Обновление конфига

Меняешь файлы в репозитории, пушишь, потом на машине:

```bash
bash ~/nixos-config/install.sh   # сам подтянет последний коммит
```

или локально, если правил прямо в `~/nixos-config`:

```bash
rebuild          # функция из home-manager
```

На VM с диском 20 ГБ установщик **не** чистит store перед сборкой: иначе
уже скачанные зависимости удаляются и следующая попытка качает их заново.
Перед сборкой просрочиваются только поколения home-manager (`root`-овый GC
их не удаляет — это GC-корни), полный `nix-collect-garbage` идёт после
успешного `switch`. Сам Nix с `min-free = 4 GiB` запускает GC, если место
кончается во время сборки. Проверить вручную:

```bash
home-manager generations
home-manager expire-generations "-7 days"
sudo nix-collect-garbage -d
sudo nix store gc
```

Если при сборке вылезает `HTTP error 403 ... API rate limit exceeded` — это
не конфиг, а GitHub API (на VM общий IP хостинга). Входы флейка (nixpkgs,
home-manager, spicetify-nix) тянутся тарболлами с codeload, а `flake.lock`
переживает переустановку, поэтому API больше не дёргается. При первом
запуске после смены входов Nix один раз скачает архивы.

Входы флейка (nixpkgs, home-manager, spicetify-nix, nix-systems) закреплены
на конкретных commit SHA в `flake.nix`, а не на ветках. Поэтому обновление
конфига (в том числе на VM в профиле `vm` / `vm-extras`) **не обновляет
NixOS-пакеты**: `install.sh` и `rebuild` подтягивают только файлы конфига из
репозитория, nixpkgs остаётся тем же и массовой пересборки/докачки нет. Старый
`flake.lock` от веток установщик один раз сбрасывает и даёт Nix пересоздать
его из закреплённых URL. Чтобы осознанно обновить пакеты NixOS, нужно
вручную поменять SHA в `flake.nix` (после этого Nix один раз скачает новые
архивы). Авто-лечение `mismatch in field 'narhash' of input` в установщике
осталось только как страховка при повреждённом/устаревшем lock: при
закреплённых SHA само ничего не обновляется. Ход долгих шагов виден: на
каждый шаг/тип сообщения — одна строка
`[INFO ] <step> (Nm Ms · 123/228 MB · built 3/12, 9 left) :: <last nix action>`,
которая раз в 5 секунд обновляется на месте, пока шаг тот же (MB —
фактически принятый трафик из `/proc/net/dev`, 228 — объём, который nix
объявил к загрузке; `built 3/12, 9 left` — сколько производных из списка Nix
`these N derivations will be built:` уже собрано и сколько осталось, по
появившимся в `/nix/store` выходным путям). Даже если Nix перебирает разные
пакеты внутри `Prefetching system dependencies`, новая строка не печатается:
однотипное сообщение перезаписывает прошлое. Как только начинается другой
шаг (или между обновлениями напечатался вывод сборки), печатается новая
строка; прошлая стирается только если она последняя на экране и относится к
тому же шагу. Полный лог остаётся в `/tmp` при ошибке. Сообщения установщика —
на английском в формате `[TYPE] message :: STATUS`.

## 6. Откат

* В меню systemd-boot выбери предыдущую генерацию.
* Или из работающей системы: `rollback` (алиас) / `sudo nixos-rebuild switch --rollback`.

## Частые правки

**Загрузчик** — ничего менять не нужно: `install.sh` сам генерирует
`hosts/nixos/boot.nix`: BIOS → GRUB на корневой диск; UEFI + ESP в `/boot` →
systemd-boot; UEFI + ESP в `/boot/efi` → GRUB с `os-prober` для Windows.
Если правишь вручную — правь этот файл, а не `default.nix`.

**Другая видеокарта** — убери `modules/nvidia.nix` из импортов и поставь
`hardware.graphics.enable = true;` в `desktop.nix` (под AMD/Intel драйвер
Mesa подхватится сам). Для старой NVIDIA (GTX 9xx/10xx, Maxwell–Volta) в
`modules/nvidia.nix` нужны `open = false;` и ветка `legacy_580`.

**Ноутбук с NVIDIA** — в `modules/nvidia.nix` уже включён
`powerManagement.enable = true` (сохранение VRAM при suspend); для Optimus
дополнительно настрой `hardware.nvidia.prime.*`.

**Другой ник** — `users.users.<ник>` в хосте и `home.username`/`homeDirectory`
в `home/<ник>/default.nix`, плюс `home-manager.users.<ник>` в `flake.nix`.

**Noctalia** настраивается в рантайме, конфиг лежит в `~/.config/noctalia/`
(TOML) и создаётся при первом запуске. Хочешь держать его в git — добавь
`xdg.configFile` в `home/eblan/default.nix`.
