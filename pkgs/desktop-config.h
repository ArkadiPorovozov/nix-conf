/*
 * Общие настройки рабочего стола Win98 (dicons + desktop-settings).
 *
 * Файл: ~/.config/win98-desktop/desktop.conf (INI через GKeyFile).
 * Команды для dicons (упорядочить/сбросить значки) пишутся в соседний
 * файл action; dicons следит за каталогом и выполняет действие.
 */
#ifndef WIN98_DESKTOP_CONFIG_H
#define WIN98_DESKTOP_CONFIG_H

#include <glib.h>
#include <glib/gstdio.h>
#include <string.h>

typedef struct {
    gint icon_size;
    gint label_size;
    gboolean show_labels;
    gboolean grid_enabled;
    gboolean snap_enabled;
    gint grid_w;
    gint grid_h;

    gchar *wp_mode;   /* color | image | perlin | video */
    gchar *wp_color;  /* RRGGBB без # */
    gchar *wp_image;
    gchar *wp_video;
    gchar *wp_fill;   /* crop | fit | stretch | center | repeat | span */
    gboolean wp_mute;
    gboolean wp_hwdec;
} DesktopConfig;

static gchar *desktop_config_dir(void)
{
    return g_build_filename(g_get_user_config_dir(), "win98-desktop", NULL);
}

static gchar *desktop_config_path(void)
{
    gchar *dir = desktop_config_dir();
    gchar *path = g_build_filename(dir, "desktop.conf", NULL);
    g_free(dir);
    return path;
}

static gchar *desktop_action_path(void)
{
    gchar *dir = desktop_config_dir();
    gchar *path = g_build_filename(dir, "action", NULL);
    g_free(dir);
    return path;
}

static gchar *desktop_perlin_path(void)
{
    return g_build_filename(g_get_home_dir(), ".local", "share", "wallpapers",
        "perlin.mp4", NULL);
}

static void desktop_config_clear(DesktopConfig *c)
{
    if (!c)
        return;
    g_free(c->wp_mode);
    g_free(c->wp_color);
    g_free(c->wp_image);
    g_free(c->wp_video);
    g_free(c->wp_fill);
    memset(c, 0, sizeof(*c));
}

static void desktop_config_init_defaults(DesktopConfig *c)
{
    memset(c, 0, sizeof(*c));
    c->icon_size = 32;
    c->label_size = 12;
    c->show_labels = TRUE;
    c->grid_enabled = TRUE;
    c->snap_enabled = TRUE;
    c->grid_w = 104;
    c->grid_h = 88;
    c->wp_mode = g_strdup("color");
    c->wp_color = g_strdup("000000");
    c->wp_image = g_strdup("");
    c->wp_video = g_strdup("");
    c->wp_fill = g_strdup("crop");
    c->wp_mute = TRUE;
    c->wp_hwdec = TRUE;
}

static gboolean desktop_string_in_list(const gchar *value,
    const gchar *const *list)
{
    if (!value)
        return FALSE;
    for (const gchar *const *p = list; *p; p++) {
        if (g_strcmp0(value, *p) == 0)
            return TRUE;
    }
    return FALSE;
}

static gint desktop_clamp_int(gint value, gint lo, gint hi)
{
    if (value < lo)
        return lo;
    if (value > hi)
        return hi;
    return value;
}

static void desktop_config_load(DesktopConfig *c)
{
    desktop_config_init_defaults(c);
    gchar *path = desktop_config_path();
    GKeyFile *kf = g_key_file_new();
    GError *err = NULL;
    if (!g_key_file_load_from_file(kf, path, G_KEY_FILE_NONE, &err)) {
        if (err)
            g_error_free(err);
        g_key_file_free(kf);
        g_free(path);
        return;
    }
    g_free(path);

    if (g_key_file_has_key(kf, "icons", "icon_size", NULL))
        c->icon_size = g_key_file_get_integer(kf, "icons", "icon_size", NULL);
    if (g_key_file_has_key(kf, "icons", "label_size", NULL))
        c->label_size = g_key_file_get_integer(kf, "icons", "label_size", NULL);
    if (g_key_file_has_key(kf, "icons", "show_labels", NULL))
        c->show_labels = g_key_file_get_boolean(kf, "icons", "show_labels", NULL);
    if (g_key_file_has_key(kf, "icons", "grid", NULL))
        c->grid_enabled = g_key_file_get_boolean(kf, "icons", "grid", NULL);
    if (g_key_file_has_key(kf, "icons", "snap", NULL))
        c->snap_enabled = g_key_file_get_boolean(kf, "icons", "snap", NULL);
    if (g_key_file_has_key(kf, "icons", "grid_w", NULL))
        c->grid_w = g_key_file_get_integer(kf, "icons", "grid_w", NULL);
    if (g_key_file_has_key(kf, "icons", "grid_h", NULL))
        c->grid_h = g_key_file_get_integer(kf, "icons", "grid_h", NULL);

    gchar *s = NULL;
    if ((s = g_key_file_get_string(kf, "wallpaper", "mode", NULL))) {
        g_free(c->wp_mode);
        c->wp_mode = s;
    }
    if ((s = g_key_file_get_string(kf, "wallpaper", "color", NULL))) {
        g_free(c->wp_color);
        c->wp_color = s;
    }
    if ((s = g_key_file_get_string(kf, "wallpaper", "image", NULL))) {
        g_free(c->wp_image);
        c->wp_image = s;
    }
    if ((s = g_key_file_get_string(kf, "wallpaper", "video", NULL))) {
        g_free(c->wp_video);
        c->wp_video = s;
    }
    if ((s = g_key_file_get_string(kf, "wallpaper", "fill", NULL))) {
        g_free(c->wp_fill);
        c->wp_fill = s;
    }
    if (g_key_file_has_key(kf, "wallpaper", "mute", NULL))
        c->wp_mute = g_key_file_get_boolean(kf, "wallpaper", "mute", NULL);
    if (g_key_file_has_key(kf, "wallpaper", "hwdec", NULL))
        c->wp_hwdec = g_key_file_get_boolean(kf, "wallpaper", "hwdec", NULL);
    g_key_file_free(kf);

    c->icon_size = desktop_clamp_int(c->icon_size, 16, 128);
    c->label_size = desktop_clamp_int(c->label_size, 8, 32);
    c->grid_w = desktop_clamp_int(c->grid_w, 48, 320);
    c->grid_h = desktop_clamp_int(c->grid_h, 48, 320);

    static const gchar *const modes[] = { "color", "image", "perlin", "video", NULL };
    if (!desktop_string_in_list(c->wp_mode, modes)) {
        g_free(c->wp_mode);
        c->wp_mode = g_strdup("color");
    }
    static const gchar *const fills[] = {
        "crop", "fit", "stretch", "center", "repeat", "span", NULL
    };
    if (!desktop_string_in_list(c->wp_fill, fills)) {
        g_free(c->wp_fill);
        c->wp_fill = g_strdup("crop");
    }
    if (!c->wp_color || !*c->wp_color) {
        g_free(c->wp_color);
        c->wp_color = g_strdup("000000");
    } else {
        gchar *clean = g_strdup(c->wp_color);
        gchar *p = clean;
        for (const gchar *q = c->wp_color; *q && (p - clean) < 6; q++) {
            if (g_ascii_isxdigit(*q))
                *p++ = g_ascii_tolower(*q);
        }
        *p = '\0';
        if (strlen(clean) == 6) {
            g_free(c->wp_color);
            c->wp_color = clean;
        } else {
            g_free(clean);
            g_free(c->wp_color);
            c->wp_color = g_strdup("000000");
        }
    }
}

static gboolean desktop_config_save(const DesktopConfig *c)
{
    if (!c)
        return FALSE;
    gchar *dir = desktop_config_dir();
    if (g_mkdir_with_parents(dir, 0755) != 0) {
        g_free(dir);
        return FALSE;
    }
    g_free(dir);
    gchar *path = desktop_config_path();

    GKeyFile *kf = g_key_file_new();
    g_key_file_set_integer(kf, "icons", "icon_size", c->icon_size);
    g_key_file_set_integer(kf, "icons", "label_size", c->label_size);
    g_key_file_set_boolean(kf, "icons", "show_labels", c->show_labels);
    g_key_file_set_boolean(kf, "icons", "grid", c->grid_enabled);
    g_key_file_set_boolean(kf, "icons", "snap", c->snap_enabled);
    g_key_file_set_integer(kf, "icons", "grid_w", c->grid_w);
    g_key_file_set_integer(kf, "icons", "grid_h", c->grid_h);
    g_key_file_set_string(kf, "wallpaper", "mode",
        c->wp_mode ? c->wp_mode : "color");
    g_key_file_set_string(kf, "wallpaper", "color",
        c->wp_color ? c->wp_color : "000000");
    g_key_file_set_string(kf, "wallpaper", "image",
        c->wp_image ? c->wp_image : "");
    g_key_file_set_string(kf, "wallpaper", "video",
        c->wp_video ? c->wp_video : "");
    g_key_file_set_string(kf, "wallpaper", "fill",
        c->wp_fill ? c->wp_fill : "crop");
    g_key_file_set_boolean(kf, "wallpaper", "mute", c->wp_mute);
    g_key_file_set_boolean(kf, "wallpaper", "hwdec", c->wp_hwdec);

    gsize len = 0;
    gchar *data = g_key_file_to_data(kf, &len, NULL);
    GError *err = NULL;
    gboolean ok = data && g_file_set_contents(path, data, (gssize) len, &err);
    if (err)
        g_error_free(err);
    g_free(data);
    g_key_file_free(kf);
    g_free(path);
    return ok;
}

static gboolean desktop_config_write_action(const gchar *action)
{
    if (!action || !*action)
        return FALSE;
    gchar *dir = desktop_config_dir();
    if (g_mkdir_with_parents(dir, 0755) != 0) {
        g_free(dir);
        return FALSE;
    }
    g_free(dir);
    gchar *path = desktop_action_path();
    GError *err = NULL;
    gboolean ok = g_file_set_contents(path, action, -1, &err);
    if (err)
        g_error_free(err);
    g_free(path);
    return ok;
}

#endif
