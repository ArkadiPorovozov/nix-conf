# nixos-config

NixOS 26.11 + Niri + [Noctalia](https://noctalia.dev) + NVIDIA, одной командой.
Рассчитан на **уже установленную** NixOS. Загрузчик определяется автоматически:
UEFI + ESP в `/boot` → systemd-boot, BIOS → GRUB, UEFI с ESP в `/boot/efi` → GRUB.

## Что внутри

| Путь | Что это |
|---|---|
| `flake.nix` | входная точка, `nixosConfigurations.nixos` |
| `hosts/nixos/default.nix` | хост: hostname, юзер, загрузчик, nix, локаль |
| `hosts/nixos/boot.nix` | загрузчик; генерируется установщиком под машину (BIOS/UEFI, dual-boot) |
| `hosts/nixos/hardware-configuration.nix` | заглушка, перезаписывается установщиком |
| `hosts/nixos/data.nix` | общий NTFS-раздел (D:) для dual-boot; генерируется установщиком |
| `modules/nvidia.nix` | проприетарный NVIDIA + Wayland-переменные |
| `modules/desktop.nix` | Niri, pipewire, greetd/tuigreet, bluetooth, шрифты |
| `modules/noctalia.nix` | пакет Noctalia |
| `modules/packages.nix` | системные пакеты |
| `modules/extras.nix` | необязательные приложения (Steam, Discord, PineconeMC, LuaTools, VSCord) |
| `modules/zapret.nix` | обход DPI-блокировок (zapret / nfqws) |
| `home/eblan/default.nix` | home-manager: git, foot, bash, starship, gtk, PCManFM, dicons (рабочий стол) |
| `home/eblan/niri.nix` | конфиг Niri и бинды (Noctalia/dicons — systemd user services) |
| `themes/win98-standard.nix` | единый стандарт окна (цвета, высота заголовка, шрифт) |
| `themes/win98-dark` | тёмная GTK-тема в стиле Windows 98 (шаблоны стандарта) |
| `pkgs/dicons.nix` | упаковка рабочего стола с иконками ~/Desktop (dicons, прозрачный слой) |
| `install.sh` | установщик: копирует конфиг, подхватывает железо, делает switch |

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

### Dual-boot с Windows: диск 60 / 100 / 600 ГБ

Пример раскладки: 60 ГБ — Linux, 100 ГБ — Windows (C:), 600 ГБ — общий
NTFS-том (D:), плюс существующий Windows ESP (обычно 100–260 МиБ, vfat).
**Не форматируй Windows, D: и ESP** — форматируется только раздел под Linux.

В ручном разбиении установщика NixOS:

* раздел Linux 60 ГБ (ext4) → точка монтирования `/` (форматировать);
* Windows ESP **не форматировать**, смонтировать в `/boot/efi` (рекомендуется)
  или в `/boot` (если ESP достаточно большая);
  при установке NixOS с ESP в `/boot/efi` выбирай загрузчик **GRUB**
  (systemd-boot требует vfat именно в `/boot`);
* D: 600 ГБ не трогать и в установщике не монтировать — конфиг сам подключит его
  в `/mnt/d` (см. ниже). Если D: уже описан в
  `/etc/nixos/hardware-configuration.nix`, установщик его не задублирует.

Какой загрузчик выберет `install.sh`:

* **UEFI, ESP смонтирован в `/boot/efi`, `/boot` на ext4** (рекомендуется для
  dual-boot) → GRUB ставится в EFI как обычный NixOS-загрузчик, не трогает
  Windows fallback, а `useOSProber` добавляет пункт Windows в меню. Ядра лежат
  на корневом разделе, крошечный ESP не переполняется.
* **UEFI, ESP смонтирован в `/boot`** (vfat) → systemd-boot; Windows Boot Manager
  на том же ESP определяется автоматически. Если ESP меньше 512 МиБ,
  установщик предупредит и ограничит число поколений до 2 — но надёжнее
  перемонтировать ESP в `/boot/efi`.
* **BIOS** → GRUB на диск с `useOSProber = true`.

Windows: выключи «Быстрый запуск» (Fast Startup) и гибернацию, иначе NTFS
D: останется в «грязном» состоянии и Linux не смонтирует его. Если D: под
BitLocker — отключи или разблокируй его перед установкой (Linux без ключа том
не прочитает).

Общий том D: установщик находит сам: берёт самый большой NTFS-раздел
≥ 150 ГиБ (C: на 100 ГБ не подходит) и генерирует `hosts/nixos/data.nix` с
монтированием в `/mnt/d` (ntfs3, `uid`/`gid` пользователя eblan, `umask=022`,
`noatime`, `nofail` — если том грязный, загрузка не встанет). В PCManFM есть
закладка `D:`. Управление:

```bash
NO_DATA=1 bash ~/nixos-config/install.sh              # не монтировать D:
DATA_DEVICE=/dev/nvme0n1p4 DATA_MOUNT=/mnt/d \
  bash ~/nixos-config/install.sh                      # выбрать раздел вручную
```

Игры/большие файлы из Steam лучше ставить в библиотеку на `/mnt/d`, а не на
60-гиговый корень.

## 3. Установка конфига одной командой

После первого входа в установленную систему — одной строкой:

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | bash
```

`get.sh` — крошечный загрузчик (сам кэш jsDelivr ему не мешает): качает
актуальный `install.sh` с зеркал (raw, githack, jsdelivr, ghproxy), проверяет
`bash -n` и маркер конца `# WIN98_INSTALLER_EOF`, затем запускает его.

Если хочется без загрузчика — та же установка одним блоком:

```bash
bash -c '
set -u
f="$(mktemp)"
# jsDelivr кэширует файлы ветки надолго: сбрасываем кэш, иначе можно скачать
# старый install.sh. Ошибка purge не критична — сработают другие зеркала.
curl -fsS --max-time 15 \
  https://purge.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh \
  >/dev/null 2>&1 || true
sleep 1
for u in \
  https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://raw.githack.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh \
  https://ghproxy.net/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh
do
  if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 \
       --connect-timeout 15 --max-time 120 "$u" -o "$f" \
     && bash -n "$f" \
     && [ "$(tail -n 1 "$f")" = "# WIN98_INSTALLER_EOF" ]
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
ретраями по трём зеркалам, проверяет синтаксис (`bash -n`) и маркер конца
`# WIN98_INSTALLER_EOF` и только потом запускает.

Необязательные приложения (Steam, Discord, PineconeMC/ElyPrismLauncher,
LuaTools для Steam, VSCord) ставятся тем же способом с `EXTRAS=1` перед
`bash -c '...'`:

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/get.sh | EXTRAS=1 bash
```

или без загрузчика:

```bash
EXTRAS=1 bash -c '
set -u
f="$(mktemp)"
curl -fsS --max-time 15 \
  https://purge.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh \
  >/dev/null 2>&1 || true
sleep 1
for u in \
  https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://raw.githack.com/ArkadiPorovozov/nix-conf/main/install.sh \
  https://cdn.jsdelivr.net/gh/ArkadiPorovozov/nix-conf@main/install.sh \
  https://ghproxy.net/https://raw.githubusercontent.com/ArkadiPorovozov/nix-conf/main/install.sh
do
  if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 \
       --connect-timeout 15 --max-time 120 "$u" -o "$f" \
     && bash -n "$f" \
     && [ "$(tail -n 1 "$f")" = "# WIN98_INSTALLER_EOF" ]
  then exec bash "$f"; fi
done
echo "Не удалось скачать install.sh — проверь сеть и повтори." >&2
exit 1
'
```

Выбор запоминается: повторный запуск установщика без `EXTRAS` и команда
`rebuild` остаются на профиле с extras. Чтобы убрать их, запусти один раз
`EXTRAS=0 bash ~/nixos-config/install.sh`.

`raw.githubusercontent.com` — основной источник свежего файла (без долгого
кэша), `raw.githack.com` — его CDN-зеркало; jsDelivr отдаёт закэшированный
`install.sh` (purge выше помогает, но может быть throttled), поэтому он
запасной. Установщик при старте сам проверяет последний коммит ветки, скачивает `install.sh` этой ревизии и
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
4. генерирует `hosts/nixos/data.nix` для общего NTFS-тома (D:), если находит его;
5. генерирует `hosts/nixos/boot.nix` под BIOS/UEFI и dual-boot;
6. делает `nixos-rebuild switch --flake ~/nixos-config#<vm|nixos>`.

Перед сборкой установщик ничего не удаляет из Nix store (GC отложен до
успешного `switch`). Если места критически не хватает, он останавливается и
просит освободить место вручную, а не удаляет скачанный кэш.

Первый билд долгий (NVIDIA, Niri, Noctalia). `switch` применяет конфиг сразу,
без перезагрузки. В конце установщик спрашивает, что сделать дальше:
`1` — reboot, `2` — relogin (выйти в экран входа), `3` — ничего не делать.
В графической сессии, если ничего не выбрать, через **20 секунд** установщик
сам делает relogin (чтобы оболочка поднялась с чистым окружением, даже если
после switch успела упасть). Таймаут меняется переменной
`AUTO_RELOGIN_TIMEOUT` (например `AUTO_RELOGIN_TIMEOUT=40`), `0` отключает
авто-перезаход. В неинтерактивном запуске (не TTY) он просто завершается и
ничего не трогает. Reboot нужен, если менял ядро/загрузчик, relogin — если
менялись переменные сессии или GTK-тема.

На слабых машинах и VM с RAM меньше 4 ГиБ установщик сам ограничивает
параллелизм сборки (`max-jobs = 1`, 1–2 потока), чтобы локальные пакеты
(Noctalia, dicons) не ушли в OOM.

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
установщика, поколение NixOS, профиль, валидность конфига Niri, фокусное окно;
вывод на английском):

```bash
/info            # = win98-info
```

`switch` **не** перезапускает greetd (это выключено в `modules/desktop.nix`),
поэтому сессия Niri и терминал остаются живы. `rebuild` сам запускает
`pixel-icons` в фоне (лог `~/.cache/pixel-icons.log`), так что после
обновления иконки пересобираются один раз. Новые переменные сессии / GTK-тему
применяй перезаходом (`relogin`). Ребут — только после смены ядра, initrd или
загрузчика.

### VirtualBox

Для Niri в VM обязательно: **Display → Graphics Controller = VMSVGA,
Video Memory = 128 MB, Enable 3D Acceleration = ON**. Niri принципиально
не запускается на программном рендере (`software EGL renderers are skipped`),
поэтому с выключенным 3D будет чёрный экран.

## 4. Вход в систему

* В tuigreet логинишься под **eblan** (пароль тот, что задал при установке).
* Должен подняться Niri, снизу — таскбар Noctalia (закреплённые ярлыки,
  кнопки окон, часы/трей; кнопки «Пуск» нет, лаунчер открывается по `Mod + D`).
* Рабочий стол с иконками и файлами: содержимое `~/Desktop` рисует `dicons`
  (GTK3 + gtk-layer-shell, слой BOTTOM, прозрачный фон поверх обоев Noctalia,
  без серой заливки). Файловый менеджер — **PCManFM**.
* Общий с Windows том D: смонтирован в `/mnt/d` (если найден при установке).
* `Mod` — это **Win/Super** (задан явно в `niri.nix`), `Mod + Return` — foot,
  `Mod + E` — проводник PCManFM.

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
`userChrome.css`, foot (CSD 26 px, патч: центрированный заголовок и close,
который рисует глиф `x` шрифтом Monocraft), Niri (квадратные окна/попапы,
`tiled-state`, тонкая рамка 1px `#3a3a3a` вокруг всех окон и индикаторы
вкладок в палитре стандарта); VSCodium (custom title bar, centered title,
весь UI принудительно на Monocraft патчем workbench CSS, DOM-кнопки с
буквальной `x` в close) и Spotify (XWayland, весь UI на Monocraft, верхняя
полоса и палитра Encore, белая CEF-полоса заголовка убрана LD_PRELOAD-шимом
`cef_noframe`) приведены к тем же цветам.
Fullscreen-окна (видео в Firefox, игры) — исключение: Niri отключает
clip-to-geometry, клиенты убирают заголовок сами. Меняешь стандарт в одном
файле — подтягивается везде. Иконки — аутентичная тема Windows 98 `Chicago95`
(`pkgs.chicago95`) в `gtk.iconTheme` (PCManFM, рабочий стол, GTK-приложения).
Утилита `pixel-icons` по-прежнему умеет собирать пиксельную тему `Pixel` из
всех установленных тем (hicolor, Papirus, Adwaita, Chicago95), PNG и SVG,
кладёт в `~/.local/share/icons/Pixel`. Для каждого имени берётся источник самого
высокого разрешения (иконка 16×16 из hicolor больше не перебивает 256×256 из
Papirus), SVG рендерится в 256 px, а в сетку пикселей цвета усредняются (а не
берутся «самым непрозрачным» пикселем), поэтому нет цветной ряби. Блоки
2×2 — заметные, но не «пять квадратов», и без мыла при отрисовке. Цвета
сводятся к адаптивной палитре (≤16 на иконку) со слиянием близких оттенков —
без дизеринга и полос.
Мягкие тени не расширяют кадр, так что иконка не «плавает» в пустом квадрате.
Размеры 16–64 px подобраны под реальные запросы, приложения не растягивают
иконки. Тема собирается в `Pixel.new` и подменяется атомарно. Крупнее пиксели:
`PIXEL_SCALE=3 pixel-icons --force`.
После обновления конфига тема один раз пересобирается автоматически
(версия в `~/.local/share/icons/Pixel/.version`). Курсоры
Chicago95, шрифт Monocraft без сглаживания. Обои — сплошной чёрный.
Генератор анимированных Perlin-обоев (`perlin-wallpaper`) остался в системе,
но в Niri отключён — включить можно, вернув `mpvpaper` в автозапуск.
Панель Noctalia снизу, толщиной 48 px,
радиусы 0, без обводки и без кнопки «Пуск»; лаунчер — только по `Mod + D`
(центр управления — `Mod + S`). В нижнем таскбаре закреплены ярлыки
(`pcmanfm`, Firefox, VSCodium, foot, Spotify): порядок меняется
перетаскиванием и сохраняется. Отдельного дока слева нет.

Терминал — **foot** (Wayland-нативный, без OpenGL/GPU, один поток рендера):
лёгкий на VM, запускается по `Mod + Return` и с иконки в таскбаре. Оформлен
под Win98Dark: Monocraft, квадратная рамка/заголовок, тёмный фон `#101010`,
живая ANSI-палитра (красный/зелёный/янтарный/синий/пурпурный/бирюзовый и
яркие варианты, жирный текст подсвечивается яркими цветами), непрозрачный
фон. `Ctrl+Shift+T` переключает тёмную и классическую светлую палитру Win98.
Настройки — в `home/eblan/default.nix` (`programs.foot.settings`).

Рабочий стол с иконками и файлами — **dicons** (`pkgs/dicons.nix`,
исходник `pkgs/dicons.c` — форк [Geronymos/desktop-icons](https://github.com/Geronymos/desktop-icons)):
GTK3 + gtk-layer-shell, слой BOTTOM с прозрачным фоном — над обоями Noctalia
и под окнами, раскладке Niri не мешает, серого фона нет. Показывает файлы,
папки и ярлыки `.desktop` из `~/Desktop` (XDG user dir), сам обновляет список,
запуск двойным кликом, drag-and-drop с рабочего стола и на него, выделение
мышью/рамкой. ПКМ по столу: «Create» → папка или файл (`.txt`, `.png`, `.md`, `.json`,
`.html`, `.css`, `.sh`), «Вставить», «Открыть терминал здесь», «Открыть в
PCManFM»; ПКМ по иконке: «Открыть», «Копировать», «Вырезать»,
«Переименовать…», «В корзину», «Удалить», «Свойства» (координаты ПКМ
считаются в bin-window, поэтому меню иконки открывается). Создание — без диалогов и
выбора имени: папка/файл сразу создаётся с уникальным именем по умолчанию
(`New Folder`, `New Text.txt` и т.п.) и выделяется. Переименование — тоже
без окна, встроенным полем поверх иконки (ПКМ → «Переименовать…», Enter —
сохранить, Esc — отмена, клик мимо — сохранить). Иконки на столе можно
перетаскивать и менять порядок (порядок сохраняется в
`~/.config/dicons/order`); перетаскивание на иконку папки перемещает файл
в неё, перетаскивание с/на стол — move/copy.
Файловый менеджер — **PCManFM** (`Mod + E`, `inode/directory`,
ярлык в таскбаре). Выделение в PCManFM (список/иконки) и на рабочем столе —
общий стиль Win98Dark: белый фон, красноватый текст, рамка выделения мышью.
Иконки — аутентичная тема Windows 98 **Chicago95** (`pkgs.chicago95`,
она же даёт курсоры): папки, «Мой компьютер», корзина, файлы и GTK-приложения
выглядят как в Win98; тема `Pixel` (`pixel-icons`) остаётся утилитой
пикселизации, но в `gtk.iconTheme` выбрана `Chicago95`. GVfs для
корзины/сети/дисков включён в `modules/desktop.nix`.

Noctalia и `dicons` запускаются как **systemd user services**
(`noctalia.service`, `dicons.service`), а не через `spawn-at-startup`.
Если графическая оболочка упадёт, systemd перезапустит её через 2 секунды.
Если Noctalia упала/не стартовала (не при штатном stop/restart), её
`ExecStopPost` запускает `win98-shell-fallback`: в живой сессии Niri
открывается терминал foot `Win98 recovery` с последними строками
`journalctl --user -u noctalia` — можно починить и пересобрать без ребута.
Терминал открывается только один за раз и не открывается при обычном
перезапуске установщиком или выходе из сессии. Посмотреть статус и причину
падения:

```bash
systemctl --user status noctalia dicons
journalctl --user -u noctalia -b
journalctl --user -u dicons -b
systemctl --user restart noctalia   # перезапустить вручную
```

На VM оболочка может падать из-за нестабильного 3D-ускорения/OpenGL
(особенно VirtualBox VMSVGA); на реальном NVIDIA-железе драйвер уже
настроен в `modules/nvidia.nix`. Если после падения сервис не поднялся —
смотри `journalctl --user -u noctalia -b` и `coredumpctl list`.

Spotify идёт со Spicetify-темой `Win98` и принудительно через XWayland:
рамка квадратная от Niri, без синих Wayland-CSD; весь интерфейс на Monocraft
(включая Encore-токены `SpotifyMixUI`/`CircularSp`), всё квадратное, палитра
и токены Encore ч/б/серый/красный, тёмная основа без белых вспышек. Белая
CEF-полоса заголовка `Spotify Premium` (её рисует сам CEF на тайловых WM,
а не GTK/DOM) убрана LD_PRELOAD-шимом `cef_noframe` из `modules/packages.nix`.
Размер окна:
`Mod+F` — полный
экран, `Mod+Shift+F` — половина, `Mod+Ctrl+F` — на всю колонку,
`Mod+Shift+колесо` — ширина окна ±5%.

Предустановлено: VSCodium, Spotify со Spicetify, Throne (TUN через
`programs.throne`), OpenCode (AI-агент в терминале), foot, PCManFM, mousepad, imv,
nodejs/npm, lua 5.4, JDK, python3.

Тема VSCodium теперь своя: `Win98 X` — это палитра расширения Xscriptor `X`,
перенесённая прямо в конфиг (`home/eblan/vscode-theme`) и наложенная на мои
переопределения цветов + подсветку Lua из `vscodium-settings.json`. Поэтому
расширение **Xscriptor Themes больше не нужно** — его можно удалить, вид не
изменится. Весь UI (включая заголовок и панели) принудительно на Monocraft
через патч workbench CSS, кнопки окна рисуются в DOM (`window.controlsStyle`
= `custom`): заголовок не жирный, close — буквальная тонкая `x`.

### Оптимизация под слабое железо и VM

* **zram swap** (`zramSwap`, zstd, 50% RAM) + `vm.swappiness = 180`,
  `vm.page-cluster = 0` — сжатый swap в памяти вместо диска;
* **Niri без анимаций** (`animations { off }`) — мгновенные переключения без
  лишней нагрузки на CPU/GPU;
* **Noctalia**: выключены анимации, тени, системный монитор (опрос CPU/RAM/
  сети/GPU/диска), визуализатор звука, опрос Lock-клавиш, анимации/блюр
  локскрина, запрос курсов валют и community-шаблонов;
* **огонь на иконках**: `pixel-icons` при входе в сессию запускается только
  если темы `Pixel` ещё нет, а при повторном запуске не пересобирает кэш GTK,
  если ничего не изменилось;
* **32-битные библиотеки** (`hardware.graphics.enable32Bit`,
  `pipewire.alsa.support32Bit`) включаются только в профиле с `EXTRAS=1`;
* **Firefox**: ограничено число контент-процессов (4) и реже пишется сессия
  на диск; **VSCodium**: выключены плавные прокрутка и анимация курсора;
* урезаны журналы systemd (200 МиБ system / 64 МиБ runtime) и раз в сутки
  чистится Nix store.

### Необязательные приложения (extras)

Профиль `nixos-extras` / `vm-extras` добавляет:

* **Steam** (`programs.steam.enable`) — с 32-битной графикой и Steam Runtime;
* **Discord** — обычный клиент из nixpkgs;
* **PineconeMC** — форк PrismLauncher с Ely.by (пакет `pkgs.pineconemc`);
* **VSCord** — Discord Rich Presence для VSCodium (расширение ставится
  декларативно, нужен запущенный Discord);
* **LuaTools** — установщик `luatools-moon-setup`, который ставит
  slsteam-moon + Lumen + плагин LuaTools в домашний каталог.

Steam и Minecraft занимают много места: extras лучше включать не на 20-гиговой
VM, а на обычном диске.

LuaTools ставится после первого запуска Steam (иначе установщик не найдёт
нативный Steam). Перед запуском закрой Steam — установщик не стартует его
автоматически (`--nolaunch`):

```bash
luatools-moon-setup
```

Скрипт запускается от обычного пользователя, ничего в NixOS не меняет и
ставит стек в `~/.local/share/Lumen` + конфиг SLSsteam в `~/.config`.

### Обход блокировок: zapret

`modules/zapret.nix` включает [`services.zapret`](https://github.com/bol-van/zapret)
из nixpkgs — DPI-обход через NFQUEUE (`nfqws`). Обходятся только домены из
`whitelist` (YouTube/googlevideo, Discord, rutracker), остальной трафик идёт
напрямую. Параметры десинка зависят от провайдера: если не работает —
подбери их от root и вставь в `services.zapret.params`:

```bash
sudo nix-shell -p zapret iptables --command blockcheck
systemctl status zapret
journalctl -u zapret -f
```

### Общий диск D: и dual-boot

Установщик сам создаёт `hosts/nixos/data.nix` для самого большого NTFS-раздела
≥ 150 ГиБ и монтирует его в `/mnt/d` (`ntfs3`, `nofail`). Требования к Windows:

* «Быстрый запуск» (Fast Startup) и гибернация выключены — иначе NTFS грязный;
* BitLocker на D: выключен (или том разблокирован);
* после обновления конфига `data.nix` перегенерируется; ручные правки там не
  сохранятся.

Если хочешь примонтировать другой раздел или другое имя точки монтирования:

```bash
DATA_DEVICE=/dev/sdX DATA_MOUNT=/mnt/data bash ~/nixos-config/install.sh
NO_DATA=1 bash ~/nixos-config/install.sh   # отключить автомонт
```

Учти: при `EXTRAS=1` Steam ставится в корень (60 ГБ хватит на клиент и
несколько небольших игр); большие игры добавляй в Steam как отдельную
библиотеку на `/mnt/d`.

### Firefox

Расширения из моего профиля ставятся декларативно политикой Firefox
`ExtensionSettings` (при первом запуске скачиваются с addons.mozilla.org и
включаются): uBlock Origin, Dark Reader, Return YouTube Dislike, YouTube
NonStop, To Google Translate, TWP, Auto Tab Discard, FrankerFaceZ, Mod Portal
Radar, AiBlock for YouTube. HTTP/3 в Firefox выключен (`network.http.http3.enable
= false`), чтобы YouTube шёл по TCP 443, который обходит zapret.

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
| `Mod + D` | лаунчер Noctalia |
| `Mod + E` | проводник PCManFM |
| `Mod + S` | control center |
| `Mod + Shift + C` | история буфера обмена |
| `Mod + Esc` | заблокировать |
| `Mod + Shift + Esc` | меню выхода |
| `Mod + Shift + S` | скриншот области |
| `Mod + 1..9` | рабочие столы |
| `Mod + Ctrl + 1..9` | перенести колонку на стол |
| `Mod + U / I` | стол вниз / вверх |
| `Mod + Comma` | собрать окна в одну колонку (нужно для вкладок) |
| `Mod + W` | включить/выключить вкладки в текущей колонке |
| `Mod + Up / Down` | вкладки в колонке, а если вкладок нет — стол вниз / вверх |
| `Mod + колесо / тачпад вверх-вниз` | вкладки Niri: окна текущей колонки по кругу (`focus-window-down/up`) |
| `Mod + Shift + E` | выйти из Niri |
| `Alt + Shift` | переключение ru/en |

`Mod + колесо / тачпад` — встроенные бинды Niri (`focus-window-down/up`):
переключают окна в текущей колонке (в tabbed-режиме `Mod + W` это вкладки Niri)
по кругу. Никаких скриптов, `ydotool` и виртуальных нажатий `Super` нет —
`Mod` не залипает. Вкладки внутри приложений (Firefox/VSCodium) колесом не
листаются: у Niri нет действия «нажать клавишу в приложении».

Внутри терминала foot:

| Клавиши | Действие |
|---|---|
| `Ctrl + Shift + C` / `Ctrl + Shift + V` | копировать / вставить |
| `Ctrl + Shift + T` | тёмная ↔ светлая палитра Win98 |
| `Ctrl + Shift + R` | поиск по истории |
| `Ctrl + Shift + O` | открыть URL под курсором |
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

Входы — ветки, а ветка двигается: тогда `narHash` в `flake.lock` перестаёт
совпадать и nix падает с `mismatch in field 'narhash' of input`. Установщик
ловит это дважды: сначала `nix flake archive` (только скачивает входы и
проверяет хэши, без сборки), затем — по тексту ошибки самого
`nixos-rebuild`. В обоих случаях обновляется **только** тот вход, на который
ругается (`nix flake update home-manager --flake ...`), а не весь lock: иначе
сдвинулся бы nixpkgs и весь кэш зависимостей пришлось бы собирать
заново. Ход долгих шагов виден: строка
`[INFO ] <step> (Nm Ms · 123/228 MB) :: <last nix action>` обновляется
на месте раз в 5 секунд, без новых строк (MB — фактически принятый трафик из
`/proc/net/dev`, 228 — объём, который nix объявил к загрузке). Полный лог
остаётся в `/tmp` при ошибке. Сообщения установщика — на английском в формате
`[TYPE] message :: STATUS`.

## 6. Откат

* В меню systemd-boot выбери предыдущую генерацию.
* Или из работающей системы: `rollback` (алиас) / `sudo nixos-rebuild switch --rollback`.

## Частые правки

**Загрузчик** — ничего менять не нужно: `install.sh` сам генерирует
`hosts/nixos/boot.nix`: BIOS → GRUB на корневой диск; UEFI + ESP в `/boot` →
systemd-boot; UEFI + ESP в `/boot/efi` → GRUB с `os-prober` для Windows.
Если правишь вручную — правь этот файл, а не `default.nix`.

**Другая видеокарта** — убери `modules/nvidia.nix` из импортов и поставь
`hardware.graphics.enable = true;` в `desktop.nix`.

**Ноутбук** — в `modules/nvidia.nix` поставь `powerManagement.enable = true;`.

**Другой ник** — `users.users.<ник>` в хосте и `home.username`/`homeDirectory`
в `home/<ник>/default.nix`, плюс `home-manager.users.<ник>` в `flake.nix`.

**Noctalia** настраивается в рантайме, конфиг лежит в `~/.config/noctalia/`
(TOML) и создаётся при первом запуске. Хочешь держать его в git — добавь
`xdg.configFile` в `home/eblan/default.nix`.
