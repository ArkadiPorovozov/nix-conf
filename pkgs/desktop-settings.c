/*
 * desktop-settings — настройки рабочего стола Win98 (GTK3, Win98Dark).
 *
 * Обычный процесс (не layer-shell): открывается из контекстного меню
 * рабочего стола («Desktop Settings...»). Пишет ~/.config/win98-desktop/desktop.conf;
 * dicons следит за файлом и применяет размеры/сетку на лету. Обои применяются
 * здесь же через `noctalia msg` и mpvpaper. С ключом --apply-wallpaper
 * применяет сохранённые обои без GUI (systemd user service на входе).
 */
#include <gtk/gtk.h>
#include <glib/gstdio.h>
#include <string.h>
#include "desktop-config.h"

#ifndef NOCTALIA_BIN
#define NOCTALIA_BIN "noctalia"
#endif
#ifndef MPVPAPER_BIN
#define MPVPAPER_BIN "mpvpaper"
#endif
#ifndef PKILL_BIN
#define PKILL_BIN "pkill"
#endif
#ifndef PERLIN_WALLPAPER_BIN
#define PERLIN_WALLPAPER_BIN "perlin-wallpaper"
#endif

typedef struct SettingsUi SettingsUi;
typedef struct PerlinJob PerlinJob;

struct SettingsUi {
    DesktopConfig cfg;
    gboolean loading;
    gboolean dirty;
    gboolean wp_dirty;
    GtkWidget *window;
    PerlinJob *perlin_job;

    GtkWidget *icon_size_spin;
    GtkWidget *label_size_spin;
    GtkWidget *grid_w_spin;
    GtkWidget *grid_h_spin;
    GtkWidget *grid_check;
    GtkWidget *snap_check;
    GtkWidget *labels_check;
    GtkWidget *icons_status;

    GtkWidget *wp_mode_combo;
    GtkWidget *wp_color_box;
    GtkWidget *wp_color_button;
    GtkWidget *wp_color_label;
    GtkWidget *wp_image_box;
    GtkWidget *wp_image_entry;
    GtkWidget *wp_video_box;
    GtkWidget *wp_video_entry;
    GtkWidget *wp_perlin_box;
    GtkWidget *wp_perlin_button;
    GtkWidget *wp_fill_combo;
    GtkWidget *wp_mute_check;
    GtkWidget *wp_hwdec_check;
    GtkWidget *wp_status;
    GtkWidget *apply_status;
};

struct PerlinJob {
    SettingsUi *ui;
};

static SettingsUi *g_ui = NULL;

/* --- запуск внешних команд ------------------------------------------------ */

static gboolean run_argv_sync(const gchar *const *argv, gchar **err_out)
{
    gchar *out = NULL;
    gchar *errbuf = NULL;
    gint wait_status = 0;
    GError *err = NULL;
    gboolean ok = g_spawn_sync(NULL, (gchar **) argv, NULL,
        G_SPAWN_SEARCH_PATH, NULL, NULL, &out, &errbuf, &wait_status, &err);
    if (!ok) {
        if (err_out)
            *err_out = g_strdup(err ? err->message : "не удалось запустить команду");
        if (err)
            g_error_free(err);
        g_free(out);
        g_free(errbuf);
        return FALSE;
    }
    if (!g_spawn_check_wait_status(wait_status, &err)) {
        if (err_out) {
            gchar *msg = NULL;
            if (errbuf && *errbuf)
                msg = g_strstrip(g_strdup(errbuf));
            if (msg && *msg)
                *err_out = msg;
            else
                *err_out = g_strdup(err ? err->message : "команда завершилась с ошибкой");
        }
        if (err)
            g_error_free(err);
        g_free(out);
        g_free(errbuf);
        return FALSE;
    }
    g_free(out);
    g_free(errbuf);
    return TRUE;
}

static gboolean run_noctalia(const gchar *const *args, gint attempts,
    gchar **err_out)
{
    const gchar *argv[16];
    gint n = 0;
    argv[n++] = NOCTALIA_BIN;
    argv[n++] = "msg";
    for (gint i = 0; args && args[i] && n < 15; i++)
        argv[n++] = args[i];
    argv[n] = NULL;

    gchar *last_err = NULL;
    gboolean ok = FALSE;
    if (attempts < 1)
        attempts = 1;
    for (gint i = 0; i < attempts; i++) {
        gchar *err = NULL;
        if (run_argv_sync(argv, &err)) {
            ok = TRUE;
            g_free(err);
            break;
        }
        g_free(last_err);
        last_err = err;
        if (i + 1 < attempts)
            g_usleep(250000);
    }
    if (!ok && err_out)
        *err_out = last_err;
    else
        g_free(last_err);
    return ok;
}

static gboolean noctalia_config_set(const gchar *path, const gchar *toml_value,
    gint attempts, gchar **err_out)
{
    const gchar *args[] = { "config-set", path, toml_value, NULL };
    return run_noctalia(args, attempts, err_out);
}

static gchar *expand_home_path(const gchar *path)
{
    if (!path || !*path)
        return g_strdup("");
    if (g_str_has_prefix(path, "~/"))
        return g_build_filename(g_get_home_dir(), path + 2, NULL);
    if (g_strcmp0(path, "~") == 0)
        return g_strdup(g_get_home_dir());
    return g_strdup(path);
}

static void kill_mpvpaper(void)
{
    const gchar *argv[] = { PKILL_BIN, "-x", "mpvpaper", NULL };
    gchar *err = NULL;
    run_argv_sync(argv, &err);
    g_free(err);
}

static gboolean launch_mpvpaper(const DesktopConfig *cfg, const gchar *path,
    gchar **err_out)
{
    GString *opts = g_string_new("loop-file=inf no-osc panscan=1.0");
    if (cfg->wp_mute)
        g_string_append(opts, " no-audio");
    if (cfg->wp_hwdec)
        g_string_append(opts, " hwdec=auto");
    const gchar *argv[] = {
        MPVPAPER_BIN, "-f", "-l", "background", "-o", opts->str, "ALL", path, NULL
    };
    GError *err = NULL;
    gboolean ok = g_spawn_async(NULL, (gchar **) argv, NULL,
        G_SPAWN_SEARCH_PATH | G_SPAWN_STDOUT_TO_DEV_NULL
            | G_SPAWN_STDERR_TO_DEV_NULL,
        NULL, NULL, NULL, &err);
    if (!ok) {
        if (err_out)
            *err_out = g_strdup(err ? err->message : "не удалось запустить mpvpaper");
        if (err)
            g_error_free(err);
    }
    g_string_free(opts, TRUE);
    return ok;
}

/* Применяет сохранённые настройки обоев. attempts — число попыток достучаться
 * до Noctalia (GUI — быстро, вход в сессию — ждём запуск оболочки). */
static gboolean wallpaper_apply(const DesktopConfig *cfg, gint attempts,
    gchar **err_out)
{
    const gchar *mode = (cfg->wp_mode && *cfg->wp_mode) ? cfg->wp_mode : "color";
    gchar *err = NULL;

    if (g_strcmp0(mode, "perlin") == 0 || g_strcmp0(mode, "video") == 0) {
        gboolean perlin = g_strcmp0(mode, "perlin") == 0;
        gchar *path = perlin
            ? desktop_perlin_path()
            : expand_home_path(cfg->wp_video);
        if (!path || !*path) {
            if (err_out)
                *err_out = g_strdup(perlin
                    ? "не задан путь к Perlin-обоям"
                    : "не выбран видеофайл для обоев");
            g_free(path);
            return FALSE;
        }
        if (!g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
            if (perlin) {
                const gchar *gen_argv[] = { PERLIN_WALLPAPER_BIN, NULL };
                gchar *gen_err = NULL;
                if (!run_argv_sync(gen_argv, &gen_err)) {
                    if (err_out)
                        *err_out = g_strdup_printf(
                            "не удалось сгенерировать Perlin-обои: %s",
                            gen_err ? gen_err : "ошибка");
                    g_free(gen_err);
                    g_free(path);
                    return FALSE;
                }
                g_free(gen_err);
            }
        }
        if (!g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
            if (err_out)
                *err_out = g_strdup_printf("файл обоев не найден: %s", path);
            g_free(path);
            return FALSE;
        }

        if (!noctalia_config_set("wallpaper.enabled", "false", attempts, &err)) {
            if (err_out)
                *err_out = g_strdup_printf("Noctalia недоступна: %s",
                    err ? err : "нет ответа");
            g_free(err);
            g_free(path);
            return FALSE;
        }
        g_free(err);
        kill_mpvpaper();
        g_usleep(120000);
        gchar *launch_err = NULL;
        if (!launch_mpvpaper(cfg, path, &launch_err)) {
            if (err_out)
                *err_out = g_strdup_printf("не удалось запустить mpvpaper: %s",
                    launch_err ? launch_err : "ошибка");
            g_free(launch_err);
            /* Не оставлять рабочий стол чёрным: вернуть фон Noctalia. */
            gchar *rb_err = NULL;
            noctalia_config_set("wallpaper.enabled", "true", 1, &rb_err);
            g_free(rb_err);
            g_free(path);
            return FALSE;
        }
        g_free(launch_err);
        g_free(path);
        return TRUE;
    }

    /* Статичные обои: цвет или изображение через Noctalia. */
    gchar *wp_path = NULL;
    if (g_strcmp0(mode, "image") == 0) {
        wp_path = expand_home_path(cfg->wp_image);
        if (!wp_path || !*wp_path) {
            g_free(wp_path);
            if (err_out)
                *err_out = g_strdup("не выбрано изображение для обоев");
            return FALSE;
        }
        if (!g_file_test(wp_path, G_FILE_TEST_IS_REGULAR)) {
            if (err_out)
                *err_out = g_strdup_printf("файл обоев не найден: %s", wp_path);
            g_free(wp_path);
            return FALSE;
        }
    } else {
        wp_path = g_strdup_printf("color:#%s",
            (cfg->wp_color && *cfg->wp_color) ? cfg->wp_color : "000000");
    }

    gchar *quoted_fill = g_strdup_printf("\"%s\"",
        (cfg->wp_fill && *cfg->wp_fill) ? cfg->wp_fill : "crop");
    gboolean ok_fill = noctalia_config_set("wallpaper.fill_mode", quoted_fill,
        attempts, &err);
    g_free(quoted_fill);
    if (!ok_fill) {
        if (err_out)
            *err_out = g_strdup_printf("Noctalia недоступна: %s",
                err ? err : "нет ответа");
        g_free(err);
        g_free(wp_path);
        return FALSE;
    }
    g_free(err);
    err = NULL;

    const gchar *set_args[] = { "wallpaper-set", wp_path, NULL };
    if (!run_noctalia(set_args, attempts, &err)) {
        if (err_out)
            *err_out = g_strdup_printf("не удалось установить обои: %s",
                err ? err : "ошибка Noctalia");
        g_free(err);
        g_free(wp_path);
        return FALSE;
    }
    g_free(err);
    err = NULL;

    if (!noctalia_config_set("wallpaper.enabled", "true", attempts, &err)) {
        if (err_out)
            *err_out = g_strdup_printf("Noctalia недоступна: %s",
                err ? err : "нет ответа");
        g_free(err);
        g_free(wp_path);
        return FALSE;
    }
    g_free(err);
    kill_mpvpaper();
    g_free(wp_path);
    return TRUE;
}

static gboolean wallpaper_apply_cli(void)
{
    DesktopConfig cfg;
    desktop_config_load(&cfg);
    gchar *err = NULL;
    gboolean ok = wallpaper_apply(&cfg, 80, &err);
    if (!ok)
        g_printerr("desktop-settings: %s\n", err ? err : "не удалось применить обои");
    g_free(err);
    desktop_config_clear(&cfg);
    return ok;
}

/* --- интерфейс настроек --------------------------------------------------- */

/* Принудительно перерисовать окно и изменённый контрол: состояние
 * чекбоксов/переключателей/полей должно обновляться сразу по клику, а не
 * только после переоткрытия окна настроек. */
static void settings_redraw(SettingsUi *ui, GtkWidget *widget)
{
    if (widget)
        gtk_widget_queue_draw(widget);
    if (ui && ui->window) {
        gtk_widget_queue_draw(ui->window);
        GdkWindow *gw = gtk_widget_get_window(ui->window);
        if (gw)
            gdk_window_invalidate_rect(gw, NULL, TRUE);
    }
}

static void settings_set_apply_status(SettingsUi *ui, const gchar *text,
    gboolean highlight)
{
    if (!ui || !ui->apply_status)
        return;
    gchar *markup = g_markup_printf_escaped(
        "<span foreground=\"%s\">%s</span>",
        highlight ? "#ffffff" : "#a0a0a0", text ? text : "");
    gtk_label_set_markup(GTK_LABEL(ui->apply_status), markup);
    g_free(markup);
}

static void settings_mark_dirty(SettingsUi *ui, gboolean wallpaper)
{
    if (!ui || ui->loading)
        return;
    ui->dirty = TRUE;
    if (wallpaper)
        ui->wp_dirty = TRUE;
    settings_set_apply_status(ui,
        "Есть неприменённые изменения — нажмите «Применить».", TRUE);
}

static GtkWidget *section_label(const gchar *text)
{
    GtkWidget *label = gtk_label_new(NULL);
    gchar *markup = g_markup_printf_escaped(
        "<span foreground=\"#a0a0a0\">%s</span>", text);
    gtk_label_set_markup(GTK_LABEL(label), markup);
    g_free(markup);
    gtk_label_set_xalign(GTK_LABEL(label), 0.0f);
    return label;
}

static GtkWidget *hint_label(const gchar *text)
{
    GtkWidget *label = gtk_label_new(NULL);
    gchar *markup = g_markup_printf_escaped(
        "<span foreground=\"#a0a0a0\">%s</span>", text);
    gtk_label_set_markup(GTK_LABEL(label), markup);
    g_free(markup);
    gtk_label_set_xalign(GTK_LABEL(label), 0.0f);
    gtk_label_set_line_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_max_width_chars(GTK_LABEL(label), 56);
    return label;
}

static GtkWidget *spin_row(GtkWidget *grid, gint row, const gchar *label,
    gint min, gint max, gint step, gint value)
{
    GtkWidget *l = gtk_label_new(label);
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    GtkWidget *spin = gtk_spin_button_new_with_range(min, max, step);
    gtk_spin_button_set_value(GTK_SPIN_BUTTON(spin), value);
    gtk_entry_set_width_chars(GTK_ENTRY(spin), 6);
    gtk_widget_set_halign(spin, GTK_ALIGN_START);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), spin, 1, row, 1, 1);
    return spin;
}

static void icon_spin_changed_cb(GtkSpinButton *spin, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    gint v = gtk_spin_button_get_value_as_int(spin);
    GtkWidget *w = GTK_WIDGET(spin);
    if (w == ui->icon_size_spin)
        ui->cfg.icon_size = v;
    else if (w == ui->label_size_spin)
        ui->cfg.label_size = v;
    else if (w == ui->grid_w_spin)
        ui->cfg.grid_w = v;
    else if (w == ui->grid_h_spin)
        ui->cfg.grid_h = v;
    settings_mark_dirty(ui, FALSE);
    settings_redraw(ui, w);
}

static void icon_toggle_changed_cb(GtkToggleButton *toggle, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    gboolean active = gtk_toggle_button_get_active(toggle);
    GtkWidget *w = GTK_WIDGET(toggle);
    if (w == ui->grid_check)
        ui->cfg.grid_enabled = active;
    else if (w == ui->snap_check)
        ui->cfg.snap_enabled = active;
    else if (w == ui->labels_check)
        ui->cfg.show_labels = active;
    settings_mark_dirty(ui, FALSE);
    settings_redraw(ui, w);
}

static void action_button_clicked_cb(GtkButton *button, gpointer data)
{
    (void) button;
    SettingsUi *ui = data;
    const gchar *action = GPOINTER_TO_INT(
        g_object_get_data(G_OBJECT(button), "desktop-action")) == 1
        ? "reset" : "arrange";
    gboolean ok = desktop_config_write_action(action);
    if (!ui->icons_status)
        return;
    if (ok)
        gtk_label_set_text(GTK_LABEL(ui->icons_status),
            g_strcmp0(action, "reset") == 0
                ? "Расстановка сброшена." : "Значки упорядочены.");
    else
        gtk_label_set_text(GTK_LABEL(ui->icons_status),
            "Не удалось передать команду dicons.");
    settings_redraw(ui, NULL);
}

static gboolean hex_to_rgba(const gchar *hex, GdkRGBA *rgba)
{
    gchar *str = g_strdup_printf("#%s",
        (hex && *hex) ? hex : "000000");
    gboolean ok = gdk_rgba_parse(rgba, str);
    g_free(str);
    if (!ok) {
        rgba->red = 0;
        rgba->green = 0;
        rgba->blue = 0;
        rgba->alpha = 1;
    }
    rgba->alpha = 1.0;
    return ok;
}

static void rgba_to_hex(const GdkRGBA *rgba, gchar out[7])
{
    gint r = (gint) (CLAMP(rgba->red, 0.0, 1.0) * 255.0 + 0.5);
    gint g = (gint) (CLAMP(rgba->green, 0.0, 1.0) * 255.0 + 0.5);
    gint b = (gint) (CLAMP(rgba->blue, 0.0, 1.0) * 255.0 + 0.5);
    g_snprintf(out, 7, "%02x%02x%02x", r & 0xff, g & 0xff, b & 0xff);
}

static void update_wp_sensitivity(SettingsUi *ui)
{
    const gchar *mode = ui->cfg.wp_mode ? ui->cfg.wp_mode : "color";
    gboolean is_color = g_strcmp0(mode, "color") == 0;
    gboolean is_image = g_strcmp0(mode, "image") == 0;
    gboolean is_video = g_strcmp0(mode, "video") == 0;
    gboolean is_perlin = g_strcmp0(mode, "perlin") == 0;

    gtk_widget_set_sensitive(ui->wp_color_box, is_color);
    gtk_widget_set_sensitive(ui->wp_image_box, is_image);
    gtk_widget_set_sensitive(ui->wp_video_box, is_video);
    gtk_widget_set_sensitive(ui->wp_perlin_box, is_perlin);
    gtk_widget_set_sensitive(ui->wp_fill_combo, is_color || is_image);
    /* «Без звука» и «Аппаратное декодирование» остаются кликабельными всегда:
     * они сохраняются для анимированных обоев, даже если сейчас выбран
     * статичный фон. */
    settings_redraw(ui, NULL);
}

static void apply_wallpaper_ui(SettingsUi *ui)
{
    if (!ui)
        return;
    if (!desktop_config_save(&ui->cfg)) {
        settings_set_apply_status(ui, "Не удалось сохранить настройки.", TRUE);
        settings_redraw(ui, NULL);
        return;
    }
    ui->dirty = FALSE;
    if (ui->wp_dirty) {
        gtk_label_set_text(GTK_LABEL(ui->wp_status), "Применение обоев...");
        settings_redraw(ui, NULL);
        gchar *err = NULL;
        gboolean ok = wallpaper_apply(&ui->cfg, 12, &err);
        if (ok) {
            gtk_label_set_text(GTK_LABEL(ui->wp_status), "Обои применены.");
            ui->wp_dirty = FALSE;
            settings_set_apply_status(ui, "Настройки применены.", FALSE);
        } else {
            gchar *msg = g_strdup_printf("Ошибка: %s",
                err ? err : "не удалось применить обои");
            gtk_label_set_text(GTK_LABEL(ui->wp_status), msg);
            g_free(msg);
            settings_set_apply_status(ui,
                "Настройки сохранены, но обои не применены.", TRUE);
        }
        g_free(err);
    } else {
        settings_set_apply_status(ui, "Настройки применены.", FALSE);
    }
    settings_redraw(ui, NULL);
}

static gboolean wp_mode_is_animated(const SettingsUi *ui)
{
    const gchar *mode = ui->cfg.wp_mode ? ui->cfg.wp_mode : "color";
    return g_strcmp0(mode, "perlin") == 0 || g_strcmp0(mode, "video") == 0;
}

static void wp_mode_changed_cb(GtkComboBox *combo, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    const gchar *id = gtk_combo_box_get_active_id(combo);
    if (!id)
        return;
    g_free(ui->cfg.wp_mode);
    ui->cfg.wp_mode = g_strdup(id);
    update_wp_sensitivity(ui);
    gtk_label_set_text(GTK_LABEL(ui->wp_status),
        "Нажмите «Применить», чтобы сохранить и переключить обои.");
    settings_mark_dirty(ui, TRUE);
    settings_redraw(ui, NULL);
}

static void wp_color_set_cb(GtkColorButton *button, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    GdkRGBA rgba;
    gtk_color_chooser_get_rgba(GTK_COLOR_CHOOSER(button), &rgba);
    gchar hex[7];
    rgba_to_hex(&rgba, hex);
    g_free(ui->cfg.wp_color);
    ui->cfg.wp_color = g_strdup(hex);
    gchar *disp = g_strdup_printf("#%s", hex);
    gtk_label_set_text(GTK_LABEL(ui->wp_color_label), disp);
    g_free(disp);
    settings_mark_dirty(ui,
        g_strcmp0(ui->cfg.wp_mode, "color") == 0);
    settings_redraw(ui, GTK_WIDGET(button));
}

static void wp_entry_changed_cb(GtkEditable *editable, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    const gchar *text = gtk_entry_get_text(GTK_ENTRY(editable));
    GtkWidget *w = GTK_WIDGET(editable);
    gboolean active = FALSE;
    if (w == ui->wp_image_entry) {
        g_free(ui->cfg.wp_image);
        ui->cfg.wp_image = g_strdup(text ? text : "");
        active = g_strcmp0(ui->cfg.wp_mode, "image") == 0;
    } else if (w == ui->wp_video_entry) {
        g_free(ui->cfg.wp_video);
        ui->cfg.wp_video = g_strdup(text ? text : "");
        active = g_strcmp0(ui->cfg.wp_mode, "video") == 0;
    }
    settings_mark_dirty(ui, active);
    settings_redraw(ui, w);
}

static void wp_fill_changed_cb(GtkComboBox *combo, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    const gchar *id = gtk_combo_box_get_active_id(combo);
    if (!id)
        return;
    g_free(ui->cfg.wp_fill);
    ui->cfg.wp_fill = g_strdup(id);
    const gchar *mode = ui->cfg.wp_mode ? ui->cfg.wp_mode : "color";
    settings_mark_dirty(ui,
        g_strcmp0(mode, "color") == 0 || g_strcmp0(mode, "image") == 0);
    settings_redraw(ui, GTK_WIDGET(combo));
}

static void wp_toggle_changed_cb(GtkToggleButton *toggle, gpointer data)
{
    SettingsUi *ui = data;
    if (ui->loading)
        return;
    gboolean active = gtk_toggle_button_get_active(toggle);
    if (GTK_WIDGET(toggle) == ui->wp_mute_check)
        ui->cfg.wp_mute = active;
    else if (GTK_WIDGET(toggle) == ui->wp_hwdec_check)
        ui->cfg.wp_hwdec = active;
    settings_mark_dirty(ui, wp_mode_is_animated(ui));
    settings_redraw(ui, GTK_WIDGET(toggle));
}

static gchar *choose_path_dialog(SettingsUi *ui, const gchar *title,
    gboolean video)
{
    GtkWidget *dialog = gtk_file_chooser_dialog_new(title,
        GTK_WINDOW(ui->window), GTK_FILE_CHOOSER_ACTION_OPEN,
        "Отмена", GTK_RESPONSE_CANCEL,
        "Выбрать", GTK_RESPONSE_ACCEPT, NULL);
    GtkFileFilter *filter = gtk_file_filter_new();
    if (video) {
        gtk_file_filter_set_name(filter, "Видео");
        static const gchar *const patterns[] = {
            "*.mp4", "*.webm", "*.mkv", "*.mov", "*.gif", "*.avi", "*.m4v", NULL
        };
        for (gint i = 0; patterns[i]; i++)
            gtk_file_filter_add_pattern(filter, patterns[i]);
    } else {
        gtk_file_filter_set_name(filter, "Изображения");
        static const gchar *const patterns[] = {
            "*.png", "*.jpg", "*.jpeg", "*.webp", "*.bmp", "*.gif",
            "*.avif", "*.jxl", NULL
        };
        for (gint i = 0; patterns[i]; i++)
            gtk_file_filter_add_pattern(filter, patterns[i]);
    }
    gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(dialog), filter);
    gchar *result = NULL;
    if (gtk_dialog_run(GTK_DIALOG(dialog)) == GTK_RESPONSE_ACCEPT)
        result = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
    gtk_widget_destroy(dialog);
    return result;
}

static void wp_image_browse_cb(GtkButton *button, gpointer data)
{
    (void) button;
    SettingsUi *ui = data;
    gchar *path = choose_path_dialog(ui, "Выберите изображение для обоев", FALSE);
    if (!path)
        return;
    gtk_entry_set_text(GTK_ENTRY(ui->wp_image_entry), path);
    g_free(path);
    gtk_label_set_text(GTK_LABEL(ui->wp_status),
        "Изображение выбрано. Нажмите «Применить».");
    settings_redraw(ui, NULL);
}

static void wp_video_browse_cb(GtkButton *button, gpointer data)
{
    (void) button;
    SettingsUi *ui = data;
    gchar *path = choose_path_dialog(ui, "Выберите видео для обоев", TRUE);
    if (!path)
        return;
    gtk_entry_set_text(GTK_ENTRY(ui->wp_video_entry), path);
    g_free(path);
    gtk_label_set_text(GTK_LABEL(ui->wp_status),
        "Видео выбрано. Нажмите «Применить».");
    settings_redraw(ui, NULL);
}

static void wp_apply_clicked_cb(GtkButton *button, gpointer data)
{
    (void) button;
    apply_wallpaper_ui(data);
}

static void wp_noctalia_clicked_cb(GtkButton *button, gpointer data)
{
    (void) button;
    (void) data;
    const gchar *args[] = { "settings-open", NULL };
    gchar *err = NULL;
    if (!run_noctalia(args, 2, &err)) {
        if (g_ui && g_ui->wp_status) {
            gchar *msg = g_strdup_printf("Не удалось открыть настройки Noctalia: %s",
                err ? err : "ошибка");
            gtk_label_set_text(GTK_LABEL(g_ui->wp_status), msg);
            g_free(msg);
        }
    }
    g_free(err);
    settings_redraw(g_ui, NULL);
}

static void perlin_watch_cb(GPid pid, gint wait_status, gpointer data)
{
    PerlinJob *job = data;
    SettingsUi *ui = job ? job->ui : NULL;
    GError *err = NULL;
    gboolean ok = g_spawn_check_wait_status(wait_status, &err);
    if (ui) {
        ui->perlin_job = NULL;
        if (ui->window && ui->wp_perlin_button)
            gtk_widget_set_sensitive(ui->wp_perlin_button, TRUE);
        if (ui->window && ok) {
            if (ui->wp_status)
                gtk_label_set_text(GTK_LABEL(ui->wp_status),
                    "Perlin-обои пересозданы. Нажмите «Применить».");
            settings_mark_dirty(ui, TRUE);
            settings_redraw(ui, NULL);
        } else if (ui->window) {
            gchar *msg = g_strdup_printf("Ошибка генерации Perlin: %s",
                err ? err->message : "perlin-wallpaper завершился с ошибкой");
            if (ui->wp_status)
                gtk_label_set_text(GTK_LABEL(ui->wp_status), msg);
            g_free(msg);
            settings_redraw(ui, NULL);
        }
    }
    if (err)
        g_error_free(err);
    g_spawn_close_pid(pid);
    g_free(job);
}

static void wp_perlin_regen_cb(GtkButton *button, gpointer data)
{
    (void) button;
    SettingsUi *ui = data;
    if (!ui || ui->perlin_job)
        return;
    gtk_widget_set_sensitive(ui->wp_perlin_button, FALSE);
    gtk_label_set_text(GTK_LABEL(ui->wp_status), "Генерация Perlin-обоев...");
    settings_redraw(ui, NULL);
    const gchar *argv[] = { PERLIN_WALLPAPER_BIN, "--force", NULL };
    GPid pid = 0;
    GError *err = NULL;
    if (!g_spawn_async(NULL, (gchar **) argv, NULL,
            G_SPAWN_SEARCH_PATH | G_SPAWN_DO_NOT_REAP_CHILD,
            NULL, NULL, &pid, &err)) {
        gtk_widget_set_sensitive(ui->wp_perlin_button, TRUE);
        gchar *msg = g_strdup_printf("Ошибка генерации Perlin: %s",
            err ? err->message : "не удалось запустить perlin-wallpaper");
        gtk_label_set_text(GTK_LABEL(ui->wp_status), msg);
        g_free(msg);
        if (err)
            g_error_free(err);
        settings_redraw(ui, NULL);
        return;
    }
    PerlinJob *job = g_new0(PerlinJob, 1);
    job->ui = ui;
    ui->perlin_job = job;
    g_child_watch_add(pid, perlin_watch_cb, job);
}

static void setup_icons_page(SettingsUi *ui, GtkWidget *notebook)
{
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_container_set_border_width(GTK_CONTAINER(page), 12);
    gtk_box_pack_start(GTK_BOX(page), section_label("Значки на рабочем столе"),
        FALSE, FALSE, 0);

    GtkWidget *grid = gtk_grid_new();
    gtk_grid_set_row_spacing(GTK_GRID(grid), 8);
    gtk_grid_set_column_spacing(GTK_GRID(grid), 14);
    gtk_box_pack_start(GTK_BOX(page), grid, FALSE, FALSE, 0);

    ui->icon_size_spin = spin_row(grid, 0, "Размер значков, px",
        16, 128, 4, ui->cfg.icon_size);
    ui->label_size_spin = spin_row(grid, 1, "Размер подписей, px",
        8, 32, 1, ui->cfg.label_size);
    ui->grid_w_spin = spin_row(grid, 2, "Шаг сетки по X, px",
        48, 320, 4, ui->cfg.grid_w);
    ui->grid_h_spin = spin_row(grid, 3, "Шаг сетки по Y, px",
        48, 320, 4, ui->cfg.grid_h);
    g_signal_connect(ui->icon_size_spin, "value-changed",
        G_CALLBACK(icon_spin_changed_cb), ui);
    g_signal_connect(ui->label_size_spin, "value-changed",
        G_CALLBACK(icon_spin_changed_cb), ui);
    g_signal_connect(ui->grid_w_spin, "value-changed",
        G_CALLBACK(icon_spin_changed_cb), ui);
    g_signal_connect(ui->grid_h_spin, "value-changed",
        G_CALLBACK(icon_spin_changed_cb), ui);

    ui->grid_check = gtk_check_button_new_with_label("Сетка значков");
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(ui->grid_check),
        ui->cfg.grid_enabled);
    gtk_box_pack_start(GTK_BOX(page), ui->grid_check, FALSE, FALSE, 0);
    g_signal_connect(ui->grid_check, "toggled",
        G_CALLBACK(icon_toggle_changed_cb), ui);

    ui->snap_check = gtk_check_button_new_with_label(
        "Привязка к сетке при перетаскивании");
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(ui->snap_check),
        ui->cfg.snap_enabled);
    gtk_box_pack_start(GTK_BOX(page), ui->snap_check, FALSE, FALSE, 0);
    g_signal_connect(ui->snap_check, "toggled",
        G_CALLBACK(icon_toggle_changed_cb), ui);

    ui->labels_check = gtk_check_button_new_with_label(
        "Показывать подписи под значками");
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(ui->labels_check),
        ui->cfg.show_labels);
    gtk_box_pack_start(GTK_BOX(page), ui->labels_check, FALSE, FALSE, 0);
    g_signal_connect(ui->labels_check, "toggled",
        G_CALLBACK(icon_toggle_changed_cb), ui);

    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_box_pack_start(GTK_BOX(page), buttons, FALSE, FALSE, 4);
    GtkWidget *arrange = gtk_button_new_with_label("Упорядочить значки");
    g_object_set_data(G_OBJECT(arrange), "desktop-action", GINT_TO_POINTER(0));
    g_signal_connect(arrange, "clicked",
        G_CALLBACK(action_button_clicked_cb), ui);
    gtk_box_pack_start(GTK_BOX(buttons), arrange, FALSE, FALSE, 0);
    GtkWidget *reset = gtk_button_new_with_label("Сбросить расстановку");
    g_object_set_data(G_OBJECT(reset), "desktop-action", GINT_TO_POINTER(1));
    g_signal_connect(reset, "clicked",
        G_CALLBACK(action_button_clicked_cb), ui);
    gtk_box_pack_start(GTK_BOX(buttons), reset, FALSE, FALSE, 0);

    ui->icons_status = hint_label(
        "Размеры, подписи и сетка применяются кнопкой «Применить» внизу окна; "
        "шаг сетки не меньше значков и подписей. Сетка выравнивает новые значки "
        "и «Упорядочить значки», привязка притягивает значки к сетке при "
        "перетаскивании.");
    gtk_box_pack_start(GTK_BOX(page), ui->icons_status, FALSE, FALSE, 0);

    gtk_notebook_append_page(GTK_NOTEBOOK(notebook), page,
        gtk_label_new("Значки"));
}

static GtkWidget *entry_with_button(GtkWidget *entry, GtkWidget *button)
{
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_hexpand(entry, TRUE);
    gtk_box_pack_start(GTK_BOX(box), entry, TRUE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
    return box;
}

static void setup_wallpaper_page(SettingsUi *ui, GtkWidget *notebook)
{
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_container_set_border_width(GTK_CONTAINER(page), 12);
    gtk_box_pack_start(GTK_BOX(page), section_label("Обои рабочего стола"),
        FALSE, FALSE, 0);

    GtkWidget *grid = gtk_grid_new();
    gtk_grid_set_row_spacing(GTK_GRID(grid), 8);
    gtk_grid_set_column_spacing(GTK_GRID(grid), 14);
    gtk_box_pack_start(GTK_BOX(page), grid, FALSE, FALSE, 0);

    gint row = 0;
    GtkWidget *l = gtk_label_new("Тип обоев");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_mode_combo = gtk_combo_box_text_new();
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_mode_combo),
        "color", "Сплошной цвет");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_mode_combo),
        "image", "Изображение");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_mode_combo),
        "perlin", "Perlin-анимация");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_mode_combo),
        "video", "Видеофайл");
    gtk_combo_box_set_active_id(GTK_COMBO_BOX(ui->wp_mode_combo),
        ui->cfg.wp_mode ? ui->cfg.wp_mode : "color");
    gtk_widget_set_halign(ui->wp_mode_combo, GTK_ALIGN_START);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_mode_combo, 1, row, 1, 1);
    g_signal_connect(ui->wp_mode_combo, "changed",
        G_CALLBACK(wp_mode_changed_cb), ui);
    row++;

    l = gtk_label_new("Цвет фона");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_color_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GdkRGBA rgba;
    hex_to_rgba(ui->cfg.wp_color, &rgba);
    ui->wp_color_button = gtk_color_button_new_with_rgba(&rgba);
    gtk_color_chooser_set_use_alpha(GTK_COLOR_CHOOSER(ui->wp_color_button), FALSE);
    ui->wp_color_label = gtk_label_new(NULL);
    gchar *disp = g_strdup_printf("#%s",
        (ui->cfg.wp_color && *ui->cfg.wp_color) ? ui->cfg.wp_color : "000000");
    gtk_label_set_text(GTK_LABEL(ui->wp_color_label), disp);
    g_free(disp);
    gtk_box_pack_start(GTK_BOX(ui->wp_color_box), ui->wp_color_button, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(ui->wp_color_box), ui->wp_color_label, FALSE, FALSE, 0);
    g_signal_connect(ui->wp_color_button, "color-set",
        G_CALLBACK(wp_color_set_cb), ui);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_color_box, 1, row, 1, 1);
    row++;

    l = gtk_label_new("Изображение");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_image_entry = gtk_entry_new();
    gtk_entry_set_text(GTK_ENTRY(ui->wp_image_entry),
        ui->cfg.wp_image ? ui->cfg.wp_image : "");
    gtk_entry_set_placeholder_text(GTK_ENTRY(ui->wp_image_entry),
        "/путь/к/картинке.jpg");
    GtkWidget *img_btn = gtk_button_new_with_label("Обзор...");
    g_signal_connect(img_btn, "clicked",
        G_CALLBACK(wp_image_browse_cb), ui);
    ui->wp_image_box = entry_with_button(ui->wp_image_entry, img_btn);
    g_signal_connect(ui->wp_image_entry, "changed",
        G_CALLBACK(wp_entry_changed_cb), ui);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_image_box, 1, row, 1, 1);
    row++;

    l = gtk_label_new("Видеофайл");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_video_entry = gtk_entry_new();
    gtk_entry_set_text(GTK_ENTRY(ui->wp_video_entry),
        ui->cfg.wp_video ? ui->cfg.wp_video : "");
    gtk_entry_set_placeholder_text(GTK_ENTRY(ui->wp_video_entry),
        "/путь/к/видео.mp4");
    GtkWidget *vid_btn = gtk_button_new_with_label("Обзор...");
    g_signal_connect(vid_btn, "clicked",
        G_CALLBACK(wp_video_browse_cb), ui);
    ui->wp_video_box = entry_with_button(ui->wp_video_entry, vid_btn);
    g_signal_connect(ui->wp_video_entry, "changed",
        G_CALLBACK(wp_entry_changed_cb), ui);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_video_box, 1, row, 1, 1);
    row++;

    l = gtk_label_new("Perlin-анимация");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_perlin_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *perlin_info = hint_label("perlin.mp4 · плавный серый шум");
    ui->wp_perlin_button = gtk_button_new_with_label("Пересоздать");
    gtk_box_pack_start(GTK_BOX(ui->wp_perlin_box), perlin_info, TRUE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(ui->wp_perlin_box), ui->wp_perlin_button,
        FALSE, FALSE, 0);
    g_signal_connect(ui->wp_perlin_button, "clicked",
        G_CALLBACK(wp_perlin_regen_cb), ui);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_perlin_box, 1, row, 1, 1);
    row++;

    l = gtk_label_new("Заполнение");
    gtk_label_set_xalign(GTK_LABEL(l), 0.0f);
    ui->wp_fill_combo = gtk_combo_box_text_new();
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "crop", "Заполнить (crop)");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "fit", "Вписать (fit)");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "stretch", "Растянуть (stretch)");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "center", "По центру (center)");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "repeat", "Повтор (repeat)");
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(ui->wp_fill_combo),
        "span", "Панорама (span)");
    gtk_combo_box_set_active_id(GTK_COMBO_BOX(ui->wp_fill_combo),
        ui->cfg.wp_fill ? ui->cfg.wp_fill : "crop");
    gtk_widget_set_halign(ui->wp_fill_combo, GTK_ALIGN_START);
    g_signal_connect(ui->wp_fill_combo, "changed",
        G_CALLBACK(wp_fill_changed_cb), ui);
    gtk_grid_attach(GTK_GRID(grid), l, 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), ui->wp_fill_combo, 1, row, 1, 1);
    row++;

    GtkWidget *opts = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 16);
    ui->wp_mute_check = gtk_check_button_new_with_label("Без звука");
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(ui->wp_mute_check),
        ui->cfg.wp_mute);
    g_signal_connect(ui->wp_mute_check, "toggled",
        G_CALLBACK(wp_toggle_changed_cb), ui);
    ui->wp_hwdec_check = gtk_check_button_new_with_label(
        "Аппаратное декодирование");
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(ui->wp_hwdec_check),
        ui->cfg.wp_hwdec);
    g_signal_connect(ui->wp_hwdec_check, "toggled",
        G_CALLBACK(wp_toggle_changed_cb), ui);
    gtk_box_pack_start(GTK_BOX(opts), ui->wp_mute_check, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(opts), ui->wp_hwdec_check, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(page), opts, FALSE, FALSE, 2);

    gtk_box_pack_start(GTK_BOX(page), hint_label(
        "Анимированные обои (Perlin или видео) играют через mpvpaper под "
        "иконками и панелью. При смене обоев mpvpaper останавливается. "
        "«Без звука» и «Аппаратное декодирование» применяются к ним."),
        FALSE, FALSE, 0);

    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_box_pack_start(GTK_BOX(page), buttons, FALSE, FALSE, 4);
    GtkWidget *noct_btn = gtk_button_new_with_label("Настройки Noctalia");
    g_signal_connect(noct_btn, "clicked",
        G_CALLBACK(wp_noctalia_clicked_cb), ui);
    gtk_box_pack_start(GTK_BOX(buttons), noct_btn, FALSE, FALSE, 0);

    ui->wp_status = hint_label(
        "Настройки обоев сохраняются кнопкой «Применить» внизу окна.");
    gtk_box_pack_start(GTK_BOX(page), ui->wp_status, FALSE, FALSE, 0);

    update_wp_sensitivity(ui);

    gtk_notebook_append_page(GTK_NOTEBOOK(notebook), page,
        gtk_label_new("Обои"));
}

static void settings_ui_free(gpointer data)
{
    SettingsUi *ui = data;
    if (!ui)
        return;
    if (ui->perlin_job) {
        ui->perlin_job->ui = NULL;
        ui->perlin_job = NULL;
    }
    desktop_config_clear(&ui->cfg);
    if (g_ui == ui)
        g_ui = NULL;
    g_free(ui);
}

static void close_clicked_cb(GtkButton *button, gpointer data)
{
    (void) button;
    SettingsUi *ui = data;
    if (ui && ui->window)
        gtk_widget_destroy(ui->window);
}

static void activate(GtkApplication *app, gpointer user_data)
{
    (void) user_data;
    if (g_ui && g_ui->window) {
        gtk_window_present(GTK_WINDOW(g_ui->window));
        return;
    }

    SettingsUi *ui = g_new0(SettingsUi, 1);
    g_ui = ui;
    ui->loading = TRUE;
    desktop_config_load(&ui->cfg);

    ui->window = gtk_application_window_new(app);
    gtk_window_set_title(GTK_WINDOW(ui->window), "Настройки рабочего стола");
    gtk_window_set_default_size(GTK_WINDOW(ui->window), 640, 610);
    gtk_window_set_position(GTK_WINDOW(ui->window), GTK_WIN_POS_CENTER);
    gtk_container_set_border_width(GTK_CONTAINER(ui->window), 10);
    g_object_set_data_full(G_OBJECT(ui->window), "settings-ui", ui,
        settings_ui_free);

    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_container_add(GTK_CONTAINER(ui->window), root);

    GtkWidget *notebook = gtk_notebook_new();
    gtk_box_pack_start(GTK_BOX(root), notebook, TRUE, TRUE, 0);
    setup_icons_page(ui, notebook);
    setup_wallpaper_page(ui, notebook);

    GtkWidget *bottom = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_box_pack_start(GTK_BOX(root), bottom, FALSE, FALSE, 0);
    GtkWidget *spacer = gtk_label_new(NULL);
    gtk_widget_set_hexpand(spacer, TRUE);
    gtk_box_pack_start(GTK_BOX(bottom), spacer, TRUE, TRUE, 0);
    ui->apply_status = hint_label(
        "Изменения применяются кнопкой «Применить».");
    gtk_box_pack_start(GTK_BOX(bottom), ui->apply_status, FALSE, FALSE, 0);
    GtkWidget *apply = gtk_button_new_with_label("Применить");
    g_signal_connect(apply, "clicked", G_CALLBACK(wp_apply_clicked_cb), ui);
    gtk_box_pack_start(GTK_BOX(bottom), apply, FALSE, FALSE, 0);
    GtkWidget *close = gtk_button_new_with_label("Закрыть");
    g_signal_connect(close, "clicked", G_CALLBACK(close_clicked_cb), ui);
    gtk_box_pack_start(GTK_BOX(bottom), close, FALSE, FALSE, 0);

    ui->loading = FALSE;
    gtk_widget_show_all(ui->window);
}

int main(int argc, char **argv)
{
    if (argc > 1 && g_strcmp0(argv[1], "--apply-wallpaper") == 0)
        return wallpaper_apply_cli() ? 0 : 1;

    GtkApplication *app = gtk_application_new("dev.orangerot.desktop-settings",
        G_APPLICATION_DEFAULT_FLAGS);
    g_signal_connect(app, "activate", G_CALLBACK(activate), NULL);
    int status = g_application_run(G_APPLICATION(app), argc, argv);
    g_object_unref(app);
    return status;
}
