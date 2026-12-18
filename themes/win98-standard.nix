# Единый стандарт внешнего вида окон Win98Dark.
#
# Из этого файла собираются GTK-тема (GTK3/GTK4/libadwaita), Firefox
# (userChrome.css), терминал foot и Niri (рамки/индикаторы вкладок).
# Меняешь цвет или высоту заголовка здесь — меняется во всех приложениях,
# поэтому окна выглядят одинаково.
#
# Стандарт окна:
#   * фон окна/контента      #101010  (bg)
#   * панели/неактивный тайтл #1a1a1a (bg2)
#   * активный заголовок      #242424 (bg3)
#   * текст                   #ffffff (fg), приглушённый #a0a0a0 (dim)
#   * рамки/разделитель       #3a3a3a (blight), внутренний пунктир #ffffff (line)
#   * заголовок окна 26 px, название по центру и не жирное, квадратные
#     кнопки: свернуть, квадрат (развернуть), close — простая тонкая
#     строчная x (буквальный символ Monocraft); красная заливка только
#     при наведении
#   * шрифт Monocraft 12, без скруглений, теней и синих оттенков;
#     fullscreen-окна (видео/игры) — исключение: без клиппинга и рамок.
rec {
  colors = {
    bg = "#101010";
    bg2 = "#1a1a1a";
    bg3 = "#242424";
    fg = "#ffffff";
    dim = "#a0a0a0";
    mid = "#555555";
    line = "#ffffff";
    blight = "#3a3a3a";
    bdark = "#000000";
    red = "#aa0000";
    red2 = "#ff5555";
    close = "#7a0d0d";
    closeBorder = "#8f1a1a";
    closeHover = "#9a1010";
    closeFg = "#e8d0d0";
  };

  metrics = {
    titlebarHeight = 26;
    titlebarPaddingY = 2;
    titlebarBorder = 1;
    # Размер содержимого кнопки заголовка (gtk); с рамкой 1px и отступом
    # получается квадрат 20x20, как button-width у foot.
    titleButton = 18;
    borderWidth = 1;
  };

  font = "Monocraft";
  fontSize = 12;

  # Плоская карта подстановок для CSS-шаблонов: {{bg}}, {{titlebarHeight}}...
  tokens = colors // {
    titlebarHeight = toString metrics.titlebarHeight;
    headerbarMinHeight = toString (
      metrics.titlebarHeight - metrics.titlebarPaddingY * 2 - metrics.titlebarBorder
    );
    titleButtonSize = toString metrics.titleButton;
    titleButtonOuter = toString (metrics.titleButton + 2);
    borderWidth = toString metrics.borderWidth;
    font = font;
    fontSize = toString fontSize;
  };
}
