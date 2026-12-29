/*
 * wswitcher - Win98-style Alt+Tab / Mod+Tab HUD for Niri.
 *
 * GTK3 + gtk-layer-shell (layer TOP, centred on the monitor, never takes
 * keyboard focus). Reads the Niri IPC event stream and shows a compact card
 * with the focused workspace header and a vertical list of tiles.
 *
 * Alt+Tab cycles windows of the current workspace in most-recently-used
 * order (Shift+Tab goes backwards, Esc cancels), release Alt to focus the
 * selected window. Mod+Tab cycles workspaces of the current output in index
 * order (Shift+Tab goes backwards, Esc cancels), release Mod to focus the
 * selected workspace. Both lists are vertical (one tile per row) with
 * application icons and titles for windows. Modifier and key state is read
 * from /dev/input/event*; Niri binds Alt+Tab/Alt+Shift+Tab and
 * Mod+Tab/Mod+Shift+Tab to a no-op so the keys never reach applications.
 * Focus is committed through the Niri IPC socket. If evdev is not readable,
 * falls back to showing the HUD for ~1.8 s after a workspace switch.
 *
 * The earlier hold-Mod HUD variant is preserved in branch
 * variant/hold-mod-hud (tag wswitcher-hold-mod, commit 4b2af54).
 *
 * Colours and font follow themes/win98-standard.nix (Win98Dark, Monocraft):
 * #101010 / #1a1a1a / #242424 backgrounds, #ffffff text, #a0a0a0 dim,
 * #3a3a3a borders, #aa0000 / #ff5555 only for urgent marks. No blue, no
 * rounded corners, no animations.
 */
#define _GNU_SOURCE

#include <gtk/gtk.h>
#include <gtk-layer-shell/gtk-layer-shell.h>
#include <glib-unix.h>
#include <json-glib/json-glib.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define HUD_MIN_W 320
#define HUD_MAX_W 520
#define HUD_BORDER 1
#define HUD_PAD_X 8
#define HUD_PAD_Y 6
#define HUD_HEADER_H 22
#define HUD_ROW_H 22
#define HUD_SEP_GAP 4
#define TILE_H 28
#define TILE_GAP 4
#define TILE_PAD_X 6
#define ICON_SIZE 16
#define ICON_GAP 6
#define SHOW_MS 1800
#define RECONNECT_MS 2000
#define RESCAN_MS 2000
#define ALT_TAB_DELAY_MS 400
#define ALT_TAB_REPEAT_MS 90
#define MAX_READ_BUFFER (1024 * 1024)

#define FONT_WS "Monocraft 11"

/* Win98Dark palette (themes/win98-standard.nix). */
#define COL_BG 0x101010
#define COL_BG2 0x1a1a1a
#define COL_BG3 0x242424
#define COL_FG 0xffffff
#define COL_DIM 0xa0a0a0
#define COL_BLIGHT 0x3a3a3a
#define COL_BLACK 0x000000
#define COL_RED 0xaa0000
#define COL_RED2 0xff5555

typedef struct {
    guint64 id;
    guint64 idx;
    char *name;
    char *output;
    gboolean is_urgent;
    gboolean is_active;
    gboolean is_focused;
    gboolean has_active_window;
    guint64 active_window_id;
} WsInfo;

typedef struct {
    guint64 id;
    char *title;
    char *app_id;
    gboolean has_workspace;
    guint64 workspace_id;
    gboolean is_focused;
    gboolean is_urgent;
    gboolean pos_valid;
    gint64 pos_col;
    gint64 pos_row;
} WinInfo;

typedef enum {
    SWITCH_NONE = 0,
    SWITCH_WINDOWS,
    SWITCH_WORKSPACES,
} SwitchMode;

typedef struct {
    GtkWidget *window;
    GtkWidget *canvas;
    GdkDisplay *display;
    GdkMonitor *monitor;

    GPtrArray *workspaces;
    GPtrArray *windows;
    GHashTable *icons;

    GPtrArray *input_devs;
    guint rescan_id;
    gboolean evdev_ready;
    gboolean evdev_warned;

    GArray *mru;
    GArray *switch_ids;
    gboolean switching;
    SwitchMode switch_mode;
    int switch_index;
    guint repeat_id;

    int panel_w;
    int panel_h;

    gboolean has_state;
    guint64 last_focused;

    int fd;
    guint watch_id;
    guint reconnect_id;
    guint hide_id;
    GByteArray *inbuf;
} Switcher;

typedef struct {
    Switcher *s;
    int fd;
    guint watch_id;
    gboolean alt_l;
    gboolean alt_r;
    gboolean meta_l;
    gboolean meta_r;
    gboolean shift_l;
    gboolean shift_r;
    gboolean tab;
    char *path;
} InputDev;

static void refresh_popup(Switcher *s);
static void show_popup(Switcher *s, gboolean timed);
static void after_state_update(Switcher *s);
static void niri_connect(Switcher *s);
static void niri_disconnect(Switcher *s, gboolean from_callback, gboolean reconnect);

/* ------------------------------------------------------------------------- */
/* helpers                                                                    */
/* ------------------------------------------------------------------------- */

static void set_rgb(cairo_t *cr, guint32 hex)
{
    cairo_set_source_rgb(cr,
        ((hex >> 16) & 0xff) / 255.0,
        ((hex >> 8) & 0xff) / 255.0,
        (hex & 0xff) / 255.0);
}

static void ws_free(gpointer data)
{
    WsInfo *ws = data;
    if (!ws)
        return;
    g_free(ws->name);
    g_free(ws->output);
    g_free(ws);
}

static void win_free(gpointer data)
{
    WinInfo *win = data;
    if (!win)
        return;
    g_free(win->title);
    g_free(win->app_id);
    g_free(win);
}

static gboolean json_member_is_null(JsonObject *obj, const char *key)
{
    if (!obj || !json_object_has_member(obj, key))
        return TRUE;
    JsonNode *node = json_object_get_member(obj, key);
    return node == NULL || JSON_NODE_HOLDS_NULL(node);
}

static gboolean json_get_u64(JsonObject *obj, const char *key, guint64 *out)
{
    if (!obj || !out || json_member_is_null(obj, key))
        return FALSE;
    JsonNode *node = json_object_get_member(obj, key);
    if (!node || !JSON_NODE_HOLDS_VALUE(node))
        return FALSE;
    GType type = json_node_get_value_type(node);
    if (type == G_TYPE_INT64) {
        gint64 value = json_node_get_int(node);
        if (value < 0)
            return FALSE;
        *out = (guint64) value;
        return TRUE;
    }
    if (type == G_TYPE_DOUBLE) {
        gdouble value = json_node_get_double(node);
        if (value < 0)
            return FALSE;
        *out = (guint64) value;
        return TRUE;
    }
    return FALSE;
}

static char *json_get_string_dup(JsonObject *obj, const char *key)
{
    if (!obj || json_member_is_null(obj, key))
        return NULL;
    JsonNode *node = json_object_get_member(obj, key);
    if (!node || !JSON_NODE_HOLDS_VALUE(node))
        return NULL;
    if (json_node_get_value_type(node) != G_TYPE_STRING)
        return NULL;
    const gchar *value = json_node_get_string(node);
    if (!value || value[0] == '\0')
        return NULL;
    return g_strdup(value);
}

static gboolean json_get_bool(JsonObject *obj, const char *key)
{
    if (!obj || json_member_is_null(obj, key))
        return FALSE;
    JsonNode *node = json_object_get_member(obj, key);
    if (!node || !JSON_NODE_HOLDS_VALUE(node))
        return FALSE;
    if (json_node_get_value_type(node) != G_TYPE_BOOLEAN)
        return FALSE;
    return json_node_get_boolean(node);
}

static WsInfo *find_workspace(Switcher *s, guint64 id)
{
    if (!s->workspaces || id == 0)
        return NULL;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (ws->id == id)
            return ws;
    }
    return NULL;
}

static WinInfo *find_window(Switcher *s, guint64 id)
{
    if (!s->windows || id == 0)
        return NULL;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->id == id)
            return win;
    }
    return NULL;
}

static WsInfo *focused_workspace(Switcher *s)
{
    if (!s->workspaces)
        return NULL;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (ws->is_focused)
            return ws;
    }
    return NULL;
}

static guint64 current_focused_id(Switcher *s)
{
    WsInfo *focused = focused_workspace(s);
    if (focused)
        return focused->id;
    if (!s->workspaces)
        return 0;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (ws->is_active)
            return ws->id;
    }
    return 0;
}

static WsInfo *hud_workspace(Switcher *s)
{
    WsInfo *ws = focused_workspace(s);
    if (ws)
        return ws;
    guint64 id = current_focused_id(s);
    return id ? find_workspace(s, id) : NULL;
}

static gboolean hud_workspace_mode(Switcher *s)
{
    return s->switching && s->switch_mode == SWITCH_WORKSPACES;
}

static gboolean has_hud_content(Switcher *s)
{
    if (hud_workspace_mode(s))
        return s->workspaces && s->workspaces->len > 0;
    return hud_workspace(s) != NULL;
}

static guint64 switcher_selected_id(Switcher *s)
{
    if (!s->switching || !s->switch_ids || s->switch_ids->len == 0)
        return 0;
    if (s->switch_index < 0 || (guint) s->switch_index >= s->switch_ids->len)
        return 0;
    return g_array_index(s->switch_ids, guint64, (guint) s->switch_index);
}

/* ------------------------------------------------------------------------- */
/* data collection                                                           */
/* ------------------------------------------------------------------------- */

static gint ws_cmp(gconstpointer a, gconstpointer b)
{
    const WsInfo *wa = *(WsInfo * const *) a;
    const WsInfo *wb = *(WsInfo * const *) b;
    if (wa->idx != wb->idx)
        return wa->idx < wb->idx ? -1 : 1;
    if (wa->id != wb->id)
        return wa->id < wb->id ? -1 : 1;
    return 0;
}

/* Workspaces of the output that hosts the focused workspace (all monitors
 * when the focused workspace has no output). Returned array is unsorted
 * pointers, no free function: unref only. */
static GPtrArray *visible_workspaces(Switcher *s)
{
    GPtrArray *out = g_ptr_array_new();
    if (!s->workspaces)
        return out;
    WsInfo *anchor = focused_workspace(s);
    if (!anchor) {
        for (guint i = 0; i < s->workspaces->len; i++) {
            WsInfo *ws = g_ptr_array_index(s->workspaces, i);
            if (ws->is_active) {
                anchor = ws;
                break;
            }
        }
    }
    const char *view_output = anchor ? anchor->output : NULL;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (view_output && g_strcmp0(ws->output, view_output) != 0)
            continue;
        g_ptr_array_add(out, ws);
    }
    if (out->len == 0) {
        for (guint i = 0; i < s->workspaces->len; i++)
            g_ptr_array_add(out, g_ptr_array_index(s->workspaces, i));
    }
    g_ptr_array_sort(out, ws_cmp);
    return out;
}

static guint workspace_window_count(Switcher *s, guint64 workspace_id)
{
    guint n = 0;
    if (!s->windows || workspace_id == 0)
        return 0;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->has_workspace && win->workspace_id == workspace_id)
            n++;
    }
    return n;
}

static char *workspace_count_label(guint n)
{
    if (n == 1)
        return g_strdup("1 workspace");
    return g_strdup_printf("%u workspaces", n);
}

/* Workspaces shown by the Mod+Tab list (switch order), or visible ones when
 * no workspace switcher is active. Returned array holds pointers owned by
 * Switcher: unref only. */
static GPtrArray *hud_display_workspaces(Switcher *s)
{
    if (hud_workspace_mode(s) && s->switch_ids
        && s->switch_ids->len > 0) {
        GPtrArray *out = g_ptr_array_new();
        for (guint i = 0; i < s->switch_ids->len; i++) {
            guint64 id = g_array_index(s->switch_ids, guint64, i);
            WsInfo *ws = find_workspace(s, id);
            if (ws)
                g_ptr_array_add(out, ws);
        }
        return out;
    }
    return visible_workspaces(s);
}

static guint workspace_position(Switcher *s, WsInfo *ws)
{
    if (!ws)
        return 1;
    if (ws->idx > 0)
        return (guint) ws->idx;
    GPtrArray *vis = visible_workspaces(s);
    guint pos = 1;
    for (guint i = 0; i < vis->len; i++) {
        if (g_ptr_array_index(vis, i) == ws) {
            pos = i + 1;
            break;
        }
    }
    g_ptr_array_unref(vis);
    return pos;
}

static char *workspace_label(const WsInfo *ws, guint position)
{
    if (ws->idx > 0)
        return g_strdup_printf("%" G_GUINT64_FORMAT, ws->idx);
    if (ws->name && ws->name[0] != '\0')
        return g_strdup(ws->name);
    return g_strdup_printf("%u", position);
}

static gint win_cmp(gconstpointer a, gconstpointer b)
{
    const WinInfo *wa = *(WinInfo * const *) a;
    const WinInfo *wb = *(WinInfo * const *) b;
    if (wa->pos_valid != wb->pos_valid)
        return wa->pos_valid ? -1 : 1;
    if (wa->pos_valid) {
        if (wa->pos_col != wb->pos_col)
            return wa->pos_col < wb->pos_col ? -1 : 1;
        if (wa->pos_row != wb->pos_row)
            return wa->pos_row < wb->pos_row ? -1 : 1;
    }
    if (wa->is_focused != wb->is_focused)
        return wa->is_focused ? -1 : 1;
    if (wa->id != wb->id)
        return wa->id < wb->id ? -1 : 1;
    return 0;
}

/* Windows of one workspace, sorted by layout position. Pointers stay owned
 * by Switcher: returned array only needs unref. */
static GPtrArray *hud_windows(Switcher *s, guint64 workspace_id)
{
    GPtrArray *out = g_ptr_array_new();
    if (!s->windows || workspace_id == 0)
        return out;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->has_workspace && win->workspace_id == workspace_id)
            g_ptr_array_add(out, win);
    }
    g_ptr_array_sort(out, win_cmp);
    return out;
}

static GPtrArray *hud_display_windows(Switcher *s)
{
    if (s->switching && s->switch_mode == SWITCH_WINDOWS
        && s->switch_ids->len > 0) {
        GPtrArray *out = g_ptr_array_new();
        for (guint i = 0; i < s->switch_ids->len; i++) {
            guint64 id = g_array_index(s->switch_ids, guint64, i);
            WinInfo *win = find_window(s, id);
            if (win)
                g_ptr_array_add(out, win);
        }
        return out;
    }
    WsInfo *ws = hud_workspace(s);
    return hud_windows(s, ws ? ws->id : 0);
}

static const char *window_display_title(const WinInfo *win)
{
    if (win->title && win->title[0] != '\0')
        return win->title;
    if (win->app_id && win->app_id[0] != '\0')
        return win->app_id;
    return "Window";
}

static char *win_count_label(guint n)
{
    if (n == 1)
        return g_strdup("1 window");
    return g_strdup_printf("%u windows", n);
}

/* --- application icons ---------------------------------------------------- */

static void icon_cache_free(gpointer data)
{
    if (data && data != GINT_TO_POINTER(1))
        g_object_unref(data);
}

static GdkPixbuf *icon_try_name(GtkIconTheme *theme, const char *name)
{
    if (!name || name[0] == '\0')
        return NULL;
    if (name[0] == '/')
        return gdk_pixbuf_new_from_file_at_size(name, ICON_SIZE,
            ICON_SIZE, NULL);
    return gtk_icon_theme_load_icon(theme, name, ICON_SIZE,
        GTK_ICON_LOOKUP_FORCE_SIZE, NULL);
}

static GdkPixbuf *icon_from_desktop_dir(GtkIconTheme *theme,
    const char *dir, const char *file)
{
    if (!dir || dir[0] == '\0')
        return NULL;
    char *path = g_build_filename(dir, "applications", file, NULL);
    GdkPixbuf *pix = NULL;
    GKeyFile *kf = g_key_file_new();
    if (g_key_file_load_from_file(kf, path, G_KEY_FILE_NONE, NULL)) {
        char *icon = g_key_file_get_string(kf, "Desktop Entry", "Icon",
            NULL);
        if (icon) {
            pix = icon_try_name(theme, icon);
            g_free(icon);
        }
    }
    g_key_file_free(kf);
    g_free(path);
    return pix;
}

/* Read Icon= from <desktop_id>.desktop without pulling in GIO headers. */
static GdkPixbuf *icon_try_desktop(GtkIconTheme *theme, const char *desktop_id)
{
    if (!desktop_id || desktop_id[0] == '\0')
        return NULL;
    char *file = g_strconcat(desktop_id, ".desktop", NULL);
    GdkPixbuf *pix = icon_from_desktop_dir(theme,
        g_get_user_data_dir(), file);
    const char * const *dirs = g_get_system_data_dirs();
    for (guint i = 0; !pix && dirs && dirs[i]; i++)
        pix = icon_from_desktop_dir(theme, dirs[i], file);
    g_free(file);
    return pix;
}

static GdkPixbuf *window_icon(Switcher *s, const char *app_id)
{
    if (!s->icons || !app_id || app_id[0] == '\0')
        return NULL;
    gpointer cached = NULL;
    if (g_hash_table_lookup_extended(s->icons, app_id, NULL, &cached)) {
        if (cached == GINT_TO_POINTER(1))
            return NULL;
        return GDK_PIXBUF(cached);
    }

    GtkIconTheme *theme = gtk_icon_theme_get_default();
    GdkPixbuf *pix = NULL;
    char *lower = g_ascii_strdown(app_id, -1);
    const char *desktop_ids[2] = { app_id, NULL };
    if (g_strcmp0(lower, app_id) != 0)
        desktop_ids[1] = lower;

    for (int i = 0; i < 2 && !pix; i++) {
        if (!desktop_ids[i] || desktop_ids[i][0] == '\0')
            continue;
        pix = icon_try_desktop(theme, desktop_ids[i]);
    }

    if (!pix) {
        const char *dot = strrchr(app_id, '.');
        const char *short_name = (dot && dot[1]) ? dot + 1 : NULL;
        char *short_lower = short_name ? g_ascii_strdown(short_name, -1)
                                       : NULL;
        const char *names[5];
        int n = 0;
        names[n++] = app_id;
        if (desktop_ids[1])
            names[n++] = desktop_ids[1];
        if (short_name)
            names[n++] = short_name;
        if (short_lower)
            names[n++] = short_lower;
        names[n++] = "application-x-executable";
        for (int i = 0; i < n && !pix; i++)
            pix = icon_try_name(theme, names[i]);
        g_free(short_lower);
    }
    g_free(lower);

    if (pix)
        g_hash_table_insert(s->icons, g_strdup(app_id), pix);
    else
        g_hash_table_insert(s->icons, g_strdup(app_id), GINT_TO_POINTER(1));
    return pix;
}

/* ------------------------------------------------------------------------- */
/* drawing                                                                   */
/* ------------------------------------------------------------------------- */

static void measure_text(GtkWidget *widget, const char *text, const char *font,
    int *width, int *height)
{
    PangoLayout *layout = gtk_widget_create_pango_layout(widget, text);
    PangoFontDescription *desc = pango_font_description_from_string(font);
    pango_layout_set_font_description(layout, desc);
    pango_font_description_free(desc);
    pango_layout_get_pixel_size(layout, width, height);
    g_object_unref(layout);
}

static void draw_text(GtkWidget *widget, cairo_t *cr, const char *text,
    const char *font, int x, int y, guint32 color, int max_width)
{
    PangoLayout *layout = gtk_widget_create_pango_layout(widget, text);
    PangoFontDescription *desc = pango_font_description_from_string(font);
    pango_layout_set_font_description(layout, desc);
    pango_font_description_free(desc);
    if (max_width > 0) {
        pango_layout_set_width(layout, max_width * PANGO_SCALE);
        pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_END);
        pango_layout_set_single_paragraph_mode(layout, TRUE);
    }
    set_rgb(cr, color);
    pango_cairo_update_layout(cr, layout);
    cairo_move_to(cr, x, y);
    pango_cairo_show_layout(cr, layout);
    g_object_unref(layout);
}

static void compute_layout(Switcher *s, int *out_w, int *out_h)
{
    gboolean ws_mode = hud_workspace_mode(s);
    char *header = NULL;
    char *count = NULL;
    guint n = 0;
    int row_need = 0;

    if (ws_mode) {
        GPtrArray *wss = hud_display_workspaces(s);
        n = wss->len;
        header = g_strdup("Workspaces");
        count = workspace_count_label(n);
        for (guint i = 0; i < n; i++) {
            WsInfo *ws = g_ptr_array_index(wss, i);
            char *label = workspace_label(ws, workspace_position(s, ws));
            char *row = g_strdup_printf("Workspace %s", label);
            g_free(label);
            int lw = 0, lh = 0, wcw = 0, wch = 0;
            measure_text(s->canvas, row, FONT_WS, &lw, &lh);
            char *wc = win_count_label(workspace_window_count(s, ws->id));
            measure_text(s->canvas, wc, FONT_WS, &wcw, &wch);
            g_free(row);
            g_free(wc);
            int need = lw + 16 + wcw + 2 * TILE_PAD_X;
            if (need > row_need)
                row_need = need;
        }
        g_ptr_array_unref(wss);
    } else {
        WsInfo *ws = hud_workspace(s);
        GPtrArray *wins = hud_display_windows(s);
        n = wins->len;
        char *label = ws ? workspace_label(ws, workspace_position(s, ws))
                         : g_strdup("?");
        header = g_strdup_printf("Workspace %s", label);
        g_free(label);
        count = win_count_label(n);
        for (guint i = 0; i < n; i++) {
            WinInfo *win = g_ptr_array_index(wins, i);
            int tw = 0, th = 0;
            measure_text(s->canvas, window_display_title(win), FONT_WS,
                &tw, &th);
            int need = tw + 2 * TILE_PAD_X + ICON_SIZE + ICON_GAP;
            if (need > row_need)
                row_need = need;
        }
        g_ptr_array_unref(wins);
    }

    int hw = 0, hh = 0, cw = 0, ch = 0;
    measure_text(s->canvas, header, FONT_WS, &hw, &hh);
    measure_text(s->canvas, count, FONT_WS, &cw, &ch);
    g_free(header);
    g_free(count);

    int inner_need = hw + 16 + cw;
    if (row_need > inner_need)
        inner_need = row_need;

    int w = inner_need + 2 * (HUD_BORDER + HUD_PAD_X);
    if (w < HUD_MIN_W)
        w = HUD_MIN_W;
    if (w > HUD_MAX_W)
        w = HUD_MAX_W;

    int rows_h;
    if (n == 0) {
        rows_h = HUD_ROW_H;
    } else {
        rows_h = (int) n * TILE_H + ((int) n - 1) * TILE_GAP;
    }
    int h = 2 * HUD_BORDER + 2 * HUD_PAD_Y + HUD_HEADER_H
        + 2 * HUD_SEP_GAP + 1 + rows_h;

    *out_w = w;
    *out_h = h;
}

static gboolean draw_cb(GtkWidget *widget, cairo_t *cr, gpointer data)
{
    Switcher *s = data;
    int w = s->panel_w;
    int h = s->panel_h;

    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 0, 0, 0, 0);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
    if (w < 4 || h < 4)
        return FALSE;

    /* HUD background. */
    set_rgb(cr, COL_BG2);
    cairo_rectangle(cr, 0, 0, w, h);
    cairo_fill(cr);

    gboolean ws_mode = hud_workspace_mode(s);
    GPtrArray *wins = NULL;
    GPtrArray *wss = NULL;
    char *header = NULL;
    char *count = NULL;
    guint n = 0;
    if (ws_mode) {
        wss = hud_display_workspaces(s);
        n = wss->len;
        header = g_strdup("Workspaces");
        count = workspace_count_label(n);
    } else {
        wins = hud_display_windows(s);
        n = wins->len;
        WsInfo *ws = hud_workspace(s);
        char *label = ws ? workspace_label(ws, workspace_position(s, ws))
                         : g_strdup("?");
        header = g_strdup_printf("Workspace %s", label);
        g_free(label);
        count = win_count_label(n);
    }

    guint64 selected_id = switcher_selected_id(s);
    int inner_x = HUD_BORDER + HUD_PAD_X;
    int inner_w = w - 2 * inner_x;
    int y = HUD_BORDER + HUD_PAD_Y;

    /* Header: grey non-bold label + count. */
    int cw = 0, ch = 0, hw = 0, hh = 0;
    measure_text(widget, count, FONT_WS, &cw, &ch);
    measure_text(widget, header, FONT_WS, &hw, &hh);
    int header_max = inner_w - cw - 12;
    if (header_max < 0)
        header_max = 0;
    if (header_max > 0)
        draw_text(widget, cr, header, FONT_WS, inner_x,
            y + (HUD_HEADER_H - hh) / 2, COL_DIM, header_max);
    draw_text(widget, cr, count, FONT_WS, inner_x + inner_w - cw,
        y + (HUD_HEADER_H - ch) / 2, COL_DIM, 0);
    g_free(header);
    g_free(count);
    y += HUD_HEADER_H + HUD_SEP_GAP;

    /* Thin separator under the header. */
    set_rgb(cr, COL_BLIGHT);
    cairo_rectangle(cr, inner_x, y, inner_w, 1);
    cairo_fill(cr);
    y += 1 + HUD_SEP_GAP;

    int tw = 0, th = 0;
    if (n == 0) {
        set_rgb(cr, COL_BG3);
        cairo_rectangle(cr, inner_x, y, inner_w, HUD_ROW_H);
        cairo_fill(cr);
        set_rgb(cr, COL_BLIGHT);
        cairo_set_line_width(cr, 1.0);
        cairo_rectangle(cr, inner_x + 0.5, y + 0.5,
            inner_w - 1.0, HUD_ROW_H - 1.0);
        cairo_stroke(cr);
        const char *empty = ws_mode ? "No workspaces" : "No windows";
        measure_text(widget, empty, FONT_WS, &tw, &th);
        draw_text(widget, cr, empty, FONT_WS, inner_x + (inner_w - tw) / 2,
            y + (HUD_ROW_H - th) / 2, COL_DIM, 0);
    }

    int tile_w = inner_w;
    if (tile_w < 1)
        tile_w = 1;
    int text_w = MAX(0, tile_w - 2 * TILE_PAD_X - ICON_SIZE - ICON_GAP);
    for (guint i = 0; i < n; i++) {
        int ty = y + (int) i * (TILE_H + TILE_GAP);
        if (ws_mode) {
            WsInfo *ws = g_ptr_array_index(wss, i);
            gboolean active = ws->id == selected_id;
            gboolean urgent = ws->is_urgent;
            /* Focused tile is inverted (white); no blue. */
            set_rgb(cr, active ? COL_FG : COL_BG3);
            cairo_rectangle(cr, inner_x, ty, tile_w, TILE_H);
            cairo_fill(cr);
            if (!active) {
                set_rgb(cr, COL_BLIGHT);
                cairo_set_line_width(cr, 1.0);
                cairo_rectangle(cr, inner_x + 0.5, ty + 0.5,
                    tile_w - 1.0, TILE_H - 1.0);
                cairo_stroke(cr);
            }
            if (urgent) {
                set_rgb(cr, COL_RED);
                cairo_rectangle(cr, inner_x, ty, 3, TILE_H);
                cairo_fill(cr);
            }

            char *label = workspace_label(ws, workspace_position(s, ws));
            char *row = g_strdup_printf("Workspace %s", label);
            g_free(label);
            char *wc = win_count_label(workspace_window_count(s, ws->id));
            int lw = 0, lh = 0, wcw = 0, wch = 0;
            measure_text(widget, row, FONT_WS, &lw, &lh);
            measure_text(widget, wc, FONT_WS, &wcw, &wch);
            guint32 color = active ? COL_BLACK : (urgent ? COL_RED2 : COL_FG);
            draw_text(widget, cr, row, FONT_WS,
                inner_x + TILE_PAD_X, ty + (TILE_H - lh) / 2, color,
                MAX(0, tile_w - 2 * TILE_PAD_X - wcw - 12));
            draw_text(widget, cr, wc, FONT_WS,
                inner_x + tile_w - TILE_PAD_X - wcw,
                ty + (TILE_H - wch) / 2,
                active ? COL_BLACK : COL_DIM, 0);
            g_free(row);
            g_free(wc);
        } else {
            WinInfo *win = g_ptr_array_index(wins, i);
            gboolean active = s->switching
                && s->switch_mode == SWITCH_WINDOWS
                ? (win->id == selected_id) : win->is_focused;
            gboolean urgent = win->is_urgent;
            /* Focused tile is inverted (white); no blue. */
            set_rgb(cr, active ? COL_FG : COL_BG3);
            cairo_rectangle(cr, inner_x, ty, tile_w, TILE_H);
            cairo_fill(cr);
            if (!active) {
                set_rgb(cr, COL_BLIGHT);
                cairo_set_line_width(cr, 1.0);
                cairo_rectangle(cr, inner_x + 0.5, ty + 0.5,
                    tile_w - 1.0, TILE_H - 1.0);
                cairo_stroke(cr);
            }
            if (urgent) {
                set_rgb(cr, COL_RED);
                cairo_rectangle(cr, inner_x, ty, 3, TILE_H);
                cairo_fill(cr);
            }

            GdkPixbuf *icon = window_icon(s, win->app_id);
            if (icon) {
                int iw = gdk_pixbuf_get_width(icon);
                int ih = gdk_pixbuf_get_height(icon);
                GdkPixbuf *scaled = NULL;
                if (iw > ICON_SIZE || ih > ICON_SIZE) {
                    double scale = MIN((double) ICON_SIZE / iw,
                        (double) ICON_SIZE / ih);
                    iw = MAX(1, (int) (iw * scale));
                    ih = MAX(1, (int) (ih * scale));
                    scaled = gdk_pixbuf_scale_simple(icon, iw, ih,
                        GDK_INTERP_BILINEAR);
                }
                GdkPixbuf *draw = scaled ? scaled : icon;
                iw = gdk_pixbuf_get_width(draw);
                ih = gdk_pixbuf_get_height(draw);
                gdk_cairo_set_source_pixbuf(cr, draw,
                    inner_x + TILE_PAD_X + (ICON_SIZE - iw) / 2,
                    ty + (TILE_H - ih) / 2);
                cairo_paint(cr);
                if (scaled)
                    g_object_unref(scaled);
            }

            const char *title = window_display_title(win);
            measure_text(widget, title, FONT_WS, &tw, &th);
            guint32 color = active ? COL_BLACK : (urgent ? COL_RED2 : COL_FG);
            draw_text(widget, cr, title, FONT_WS,
                inner_x + TILE_PAD_X + ICON_SIZE + ICON_GAP,
                ty + (TILE_H - th) / 2, color, text_w);
        }
    }
    if (wins)
        g_ptr_array_unref(wins);
    if (wss)
        g_ptr_array_unref(wss);

    /* Thin Win98Dark outer border (no solid white frame). */
    set_rgb(cr, COL_BLIGHT);
    cairo_set_line_width(cr, 1.0);
    cairo_rectangle(cr, 0.5, 0.5, w - 1.0, h - 1.0);
    cairo_stroke(cr);

    return FALSE;
}

/* ------------------------------------------------------------------------- */
/* popup visibility                                                          */
/* ------------------------------------------------------------------------- */

static void refresh_popup(Switcher *s)
{
    int w = 0, h = 0;
    compute_layout(s, &w, &h);
    s->panel_w = w;
    s->panel_h = h;

    GdkRectangle geo = { 0, 0, 1366, 768 };
    if (s->monitor) {
        GdkRectangle mgeo;
        gdk_monitor_get_geometry(s->monitor, &mgeo);
        if (mgeo.width > 0 && mgeo.height > 0)
            geo = mgeo;
    }
    /* Margins are relative to this layer surface's monitor. The window is
     * anchored to all four edges, so the compositor itself sizes it to the
     * area between the margins. Margins add up to the exact HUD w x h,
     * centred horizontally and vertically on the monitor. */
    int left_margin = MAX(0, (geo.width - w) / 2);
    int right_margin = MAX(0, geo.width - w - left_margin);
    int top_margin = MAX(0, (geo.height - h) / 2);
    int bottom_margin = MAX(0, geo.height - h - top_margin);

    if (s->window) {
        gtk_layer_set_margin(GTK_WINDOW(s->window),
            GTK_LAYER_SHELL_EDGE_LEFT, left_margin);
        gtk_layer_set_margin(GTK_WINDOW(s->window),
            GTK_LAYER_SHELL_EDGE_RIGHT, right_margin);
        gtk_layer_set_margin(GTK_WINDOW(s->window),
            GTK_LAYER_SHELL_EDGE_TOP, top_margin);
        gtk_layer_set_margin(GTK_WINDOW(s->window),
            GTK_LAYER_SHELL_EDGE_BOTTOM, bottom_margin);
        gtk_window_resize(GTK_WINDOW(s->window), w, h);
    }
    if (s->canvas) {
        gtk_widget_set_size_request(s->canvas, w, h);
        gtk_widget_queue_draw(s->canvas);
    }
}

static gboolean hide_popup_cb(gpointer data)
{
    Switcher *s = data;
    s->hide_id = 0;
    if (s->window && gtk_widget_get_visible(s->window))
        gtk_widget_hide(s->window);
    return G_SOURCE_REMOVE;
}

static void hide_popup_now(Switcher *s)
{
    if (s->hide_id != 0) {
        g_source_remove(s->hide_id);
        s->hide_id = 0;
    }
    if (s->window && gtk_widget_get_visible(s->window))
        gtk_widget_hide(s->window);
}

static void show_popup(Switcher *s, gboolean timed)
{
    if (!s->window)
        return;
    if (!has_hud_content(s)) {
        hide_popup_now(s);
        return;
    }
    gboolean was_visible = gtk_widget_get_visible(s->window);
    refresh_popup(s);
    if (!was_visible) {
        gtk_widget_show(s->window);
        refresh_popup(s);
    }
    if (s->hide_id != 0) {
        g_source_remove(s->hide_id);
        s->hide_id = 0;
    }
    if (timed)
        s->hide_id = g_timeout_add(SHOW_MS, hide_popup_cb, s);
}

/* --- Alt+Tab / Mod+Tab switcher state ------------------------------------- */

static gboolean input_any_alt(Switcher *s)
{
    if (!s->input_devs)
        return FALSE;
    for (guint i = 0; i < s->input_devs->len; i++) {
        InputDev *dev = g_ptr_array_index(s->input_devs, i);
        if (dev->alt_l || dev->alt_r)
            return TRUE;
    }
    return FALSE;
}

static gboolean input_any_meta(Switcher *s)
{
    if (!s->input_devs)
        return FALSE;
    for (guint i = 0; i < s->input_devs->len; i++) {
        InputDev *dev = g_ptr_array_index(s->input_devs, i);
        if (dev->meta_l || dev->meta_r)
            return TRUE;
    }
    return FALSE;
}

static gboolean input_any_shift(Switcher *s)
{
    if (!s->input_devs)
        return FALSE;
    for (guint i = 0; i < s->input_devs->len; i++) {
        InputDev *dev = g_ptr_array_index(s->input_devs, i);
        if (dev->shift_l || dev->shift_r)
            return TRUE;
    }
    return FALSE;
}

static gboolean input_any_tab(Switcher *s)
{
    if (!s->input_devs)
        return FALSE;
    for (guint i = 0; i < s->input_devs->len; i++) {
        InputDev *dev = g_ptr_array_index(s->input_devs, i);
        if (dev->tab)
            return TRUE;
    }
    return FALSE;
}

static gboolean switch_modifier_held(Switcher *s)
{
    if (!s->switching)
        return FALSE;
    if (s->switch_mode == SWITCH_WORKSPACES)
        return input_any_meta(s);
    if (s->switch_mode == SWITCH_WINDOWS)
        return input_any_alt(s);
    return FALSE;
}

static void mru_touch(Switcher *s, guint64 id)
{
    if (!s->mru || id == 0)
        return;
    for (guint i = 0; i < s->mru->len; i++) {
        if (g_array_index(s->mru, guint64, i) == id) {
            if (i == 0)
                return;
            g_array_remove_index(s->mru, i);
            break;
        }
    }
    g_array_prepend_val(s->mru, id);
}

static void mru_remove(Switcher *s, guint64 id)
{
    if (!s->mru || id == 0)
        return;
    for (guint i = 0; i < s->mru->len; i++) {
        if (g_array_index(s->mru, guint64, i) == id) {
            g_array_remove_index(s->mru, i);
            return;
        }
    }
}

static void mru_prune(Switcher *s)
{
    if (!s->mru)
        return;
    for (guint i = 0; i < s->mru->len;) {
        guint64 id = g_array_index(s->mru, guint64, i);
        if (find_window(s, id))
            i++;
        else
            g_array_remove_index(s->mru, i);
    }
}

static void switch_ids_add(Switcher *s, guint64 id)
{
    if (id == 0)
        return;
    for (guint i = 0; i < s->switch_ids->len; i++) {
        if (g_array_index(s->switch_ids, guint64, i) == id)
            return;
    }
    g_array_append_val(s->switch_ids, id);
}

static int switch_ids_index(Switcher *s, guint64 id)
{
    if (id == 0)
        return -1;
    for (guint i = 0; i < s->switch_ids->len; i++) {
        if (g_array_index(s->switch_ids, guint64, i) == id)
            return (int) i;
    }
    return -1;
}

static void switch_build_list(Switcher *s)
{
    g_array_set_size(s->switch_ids, 0);
    if (s->switch_mode == SWITCH_WORKSPACES) {
        GPtrArray *vis = visible_workspaces(s);
        for (guint i = 0; i < vis->len; i++) {
            WsInfo *ws = g_ptr_array_index(vis, i);
            switch_ids_add(s, ws->id);
        }
        g_ptr_array_unref(vis);
        return;
    }

    WsInfo *ws = hud_workspace(s);
    guint64 ws_id = ws ? ws->id : 0;

    guint64 focused_id = 0;
    if (s->windows) {
        for (guint i = 0; i < s->windows->len; i++) {
            WinInfo *win = g_ptr_array_index(s->windows, i);
            if (!win->is_focused)
                continue;
            if (ws_id == 0
                || (win->has_workspace && win->workspace_id == ws_id)) {
                focused_id = win->id;
                break;
            }
        }
    }
    if (focused_id != 0)
        switch_ids_add(s, focused_id);

    if (s->mru) {
        for (guint i = 0; i < s->mru->len; i++) {
            guint64 id = g_array_index(s->mru, guint64, i);
            WinInfo *win = find_window(s, id);
            if (!win)
                continue;
            if (ws_id != 0
                && (!win->has_workspace || win->workspace_id != ws_id))
                continue;
            switch_ids_add(s, id);
        }
    }
    if (ws_id != 0) {
        GPtrArray *all = hud_windows(s, ws_id);
        for (guint i = 0; i < all->len; i++) {
            WinInfo *win = g_ptr_array_index(all, i);
            switch_ids_add(s, win->id);
        }
        g_ptr_array_unref(all);
    }
}

static void niri_send_action(const char *req, size_t total)
{
    if (!req || total == 0)
        return;
    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || path[0] == '\0')
        return;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path))
        return;
    addr.sun_family = AF_UNIX;
    g_strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return;
    if (connect(fd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(fd);
        return;
    }
    size_t off = 0;
    while (off < total) {
        ssize_t n = send(fd, req + off, total - off, MSG_NOSIGNAL);
        if (n > 0) {
            off += (size_t) n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        break;
    }
    close(fd);
}

static void niri_focus_window(guint64 id)
{
    if (id == 0)
        return;
    char req[160];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"FocusWindow\":{\"id\":%" G_GUINT64_FORMAT "}}}\n",
        id);
    if (len > 0 && (gsize) len < sizeof(req))
        niri_send_action(req, (size_t) len);
}

static void niri_focus_workspace(guint64 id)
{
    if (id == 0)
        return;
    char req[200];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"FocusWorkspace\":{\"reference\":{\"Id\":%"
        G_GUINT64_FORMAT "}}}}\n", id);
    if (len > 0 && (gsize) len < sizeof(req))
        niri_send_action(req, (size_t) len);
}

static void tab_repeat_stop(Switcher *s);

static void switcher_cycle(Switcher *s, gboolean backward, SwitchMode mode)
{
    if (!s->switching) {
        s->switching = TRUE;
        s->switch_mode = mode;
        switch_build_list(s);
        if (s->switch_ids->len == 0) {
            s->switching = FALSE;
            s->switch_mode = SWITCH_NONE;
            hide_popup_now(s);
            return;
        }
        guint64 cur = 0;
        if (mode == SWITCH_WORKSPACES) {
            cur = current_focused_id(s);
        } else if (s->windows) {
            for (guint i = 0; i < s->windows->len; i++) {
                WinInfo *win = g_ptr_array_index(s->windows, i);
                if (win->is_focused) {
                    cur = win->id;
                    break;
                }
            }
        }
        int idx = switch_ids_index(s, cur);
        s->switch_index = idx >= 0 ? idx : 0;
    } else if (s->switch_mode != mode) {
        return;
    }
    int n = (int) s->switch_ids->len;
    if (n > 1) {
        if (backward)
            s->switch_index = (s->switch_index - 1 + n) % n;
        else
            s->switch_index = (s->switch_index + 1) % n;
    }
    show_popup(s, FALSE);
}

static void switcher_commit(Switcher *s)
{
    SwitchMode mode = s->switch_mode;
    gboolean was = s->switching;
    guint64 id = switcher_selected_id(s);
    s->switching = FALSE;
    s->switch_mode = SWITCH_NONE;
    s->switch_index = 0;
    tab_repeat_stop(s);
    hide_popup_now(s);
    if (was && id != 0) {
        if (mode == SWITCH_WORKSPACES) {
            if (find_workspace(s, id))
                niri_focus_workspace(id);
        } else if (mode == SWITCH_WINDOWS && find_window(s, id)) {
            niri_focus_window(id);
        }
    }
}

static void switcher_cancel(Switcher *s)
{
    s->switching = FALSE;
    s->switch_mode = SWITCH_NONE;
    s->switch_index = 0;
    tab_repeat_stop(s);
    hide_popup_now(s);
}

static gboolean tab_repeat_fast_cb(gpointer data)
{
    Switcher *s = data;
    if (!s->switching || !switch_modifier_held(s) || !input_any_tab(s)) {
        s->repeat_id = 0;
        return G_SOURCE_REMOVE;
    }
    switcher_cycle(s, input_any_shift(s), s->switch_mode);
    return G_SOURCE_CONTINUE;
}

static gboolean tab_repeat_delay_cb(gpointer data)
{
    Switcher *s = data;
    s->repeat_id = 0;
    if (!s->switching || !switch_modifier_held(s) || !input_any_tab(s))
        return G_SOURCE_REMOVE;
    switcher_cycle(s, input_any_shift(s), s->switch_mode);
    s->repeat_id = g_timeout_add(ALT_TAB_REPEAT_MS,
        tab_repeat_fast_cb, s);
    return G_SOURCE_REMOVE;
}

static void tab_repeat_start(Switcher *s)
{
    if (s->repeat_id != 0)
        g_source_remove(s->repeat_id);
    s->repeat_id = g_timeout_add(ALT_TAB_DELAY_MS,
        tab_repeat_delay_cb, s);
}

static void tab_repeat_stop(Switcher *s)
{
    if (s->repeat_id != 0) {
        g_source_remove(s->repeat_id);
        s->repeat_id = 0;
    }
}

/* --- input monitor (evdev) ------------------------------------------------ */

static void input_dev_free(gpointer data)
{
    InputDev *dev = data;
    if (!dev)
        return;
    if (dev->watch_id != 0)
        g_source_remove(dev->watch_id);
    if (dev->fd >= 0)
        close(dev->fd);
    g_free(dev->path);
    g_free(dev);
}

static gboolean input_fd_cb(gint fd, GIOCondition cond, gpointer data)
{
    InputDev *dev = data;
    Switcher *s = dev->s;
    gboolean failed = FALSE;

    if (cond & G_IO_IN) {
        for (;;) {
            struct input_event ev;
            ssize_t n = read(fd, &ev, sizeof(ev));
            if (n == (ssize_t) sizeof(ev)) {
                /* Key repeats are generated by our own Tab timer. */
                if (ev.type == EV_KEY && ev.value != 2) {
                    gboolean down = ev.value != 0;
                    switch (ev.code) {
                    case KEY_LEFTALT:
                        dev->alt_l = down;
                        break;
                    case KEY_RIGHTALT:
                        dev->alt_r = down;
                        break;
                    case KEY_LEFTMETA:
                        dev->meta_l = down;
                        break;
                    case KEY_RIGHTMETA:
                        dev->meta_r = down;
                        break;
                    case KEY_LEFTSHIFT:
                        dev->shift_l = down;
                        break;
                    case KEY_RIGHTSHIFT:
                        dev->shift_r = down;
                        break;
                    case KEY_TAB:
                        dev->tab = down;
                        break;
                    case KEY_ESC:
                        if (down && s->switching)
                            switcher_cancel(s);
                        break;
                    default:
                        break;
                    }
                    if (ev.code == KEY_TAB) {
                        if (down) {
                            if (input_any_alt(s)) {
                                switcher_cycle(s, input_any_shift(s),
                                    SWITCH_WINDOWS);
                                if (s->switching)
                                    tab_repeat_start(s);
                            } else if (input_any_meta(s)) {
                                switcher_cycle(s, input_any_shift(s),
                                    SWITCH_WORKSPACES);
                                if (s->switching)
                                    tab_repeat_start(s);
                            }
                        } else {
                            tab_repeat_stop(s);
                        }
                    } else if (ev.code == KEY_LEFTALT
                               || ev.code == KEY_RIGHTALT) {
                        if (!down && s->switching
                            && s->switch_mode == SWITCH_WINDOWS
                            && !input_any_alt(s))
                            switcher_commit(s);
                    } else if (ev.code == KEY_LEFTMETA
                               || ev.code == KEY_RIGHTMETA) {
                        if (!down && s->switching
                            && s->switch_mode == SWITCH_WORKSPACES
                            && !input_any_meta(s))
                            switcher_commit(s);
                    }
                }
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
                break;
            failed = TRUE;
            break;
        }
    }

    if (failed || (cond & (G_IO_ERR | G_IO_HUP | G_IO_NVAL))) {
        dev->watch_id = 0;
        close(dev->fd);
        dev->fd = -1;
        dev->alt_l = FALSE;
        dev->alt_r = FALSE;
        dev->meta_l = FALSE;
        dev->meta_r = FALSE;
        dev->shift_l = FALSE;
        dev->shift_r = FALSE;
        dev->tab = FALSE;
        g_ptr_array_remove(s->input_devs, dev);
        s->evdev_ready = s->input_devs->len > 0;
        if (!input_any_tab(s))
            tab_repeat_stop(s);
        if (s->switching) {
            if (s->switch_mode == SWITCH_WORKSPACES
                && !input_any_meta(s))
                switcher_commit(s);
            else if (s->switch_mode == SWITCH_WINDOWS
                && !input_any_alt(s))
                switcher_commit(s);
        }
        return FALSE;
    }
    return TRUE;
}

static gboolean input_dev_open(Switcher *s, const char *path)
{
    for (guint i = 0; i < s->input_devs->len; i++) {
        InputDev *dev = g_ptr_array_index(s->input_devs, i);
        if (g_strcmp0(dev->path, path) == 0)
            return FALSE;
    }
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        return FALSE;

    unsigned long keys[KEY_MAX / (8 * sizeof(unsigned long)) + 1];
    memset(keys, 0, sizeof(keys));
    if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys) < 0) {
        close(fd);
        return FALSE;
    }
#define INPUT_BIT_ISSET(arr, bit) \
    (((arr)[(bit) / (8 * sizeof(unsigned long))] \
      >> ((bit) % (8 * sizeof(unsigned long)))) & 1UL)
    gboolean has_keys = INPUT_BIT_ISSET(keys, KEY_LEFTALT)
        || INPUT_BIT_ISSET(keys, KEY_RIGHTALT)
        || INPUT_BIT_ISSET(keys, KEY_LEFTMETA)
        || INPUT_BIT_ISSET(keys, KEY_RIGHTMETA);
#undef INPUT_BIT_ISSET
    if (!has_keys) {
        close(fd);
        return FALSE;
    }

    InputDev *dev = g_new0(InputDev, 1);
    dev->s = s;
    dev->fd = fd;
    dev->path = g_strdup(path);
    dev->watch_id = g_unix_fd_add(fd,
        G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL, input_fd_cb, dev);
    if (dev->watch_id == 0) {
        close(fd);
        g_free(dev->path);
        g_free(dev);
        return FALSE;
    }
    g_ptr_array_add(s->input_devs, dev);
    return TRUE;
}

static void input_rescan(Switcher *s)
{
    DIR *dir = opendir("/dev/input");
    if (!dir) {
        if (!s->evdev_warned) {
            s->evdev_warned = TRUE;
            g_printerr("wswitcher: /dev/input not readable, "
                "using timed fallback\n");
        }
        return;
    }
    struct dirent *de;
    while ((de = readdir(dir))) {
        if (strncmp(de->d_name, "event", 5) != 0)
            continue;
        char *path = g_build_filename("/dev/input", de->d_name, NULL);
        input_dev_open(s, path);
        g_free(path);
    }
    closedir(dir);
    s->evdev_ready = s->input_devs->len > 0;
    if (s->input_devs->len == 0 && !s->evdev_warned) {
        s->evdev_warned = TRUE;
        g_printerr("wswitcher: no readable keyboard in /dev/input "
            "(input group/ACL?), using timed fallback\n");
    }
}

static gboolean input_rescan_cb(gpointer data)
{
    input_rescan((Switcher *) data);
    return G_SOURCE_CONTINUE;
}

static void input_monitor_start(Switcher *s)
{
    input_rescan(s);
    s->rescan_id = g_timeout_add(RESCAN_MS, input_rescan_cb, s);
}

static gboolean button_press_cb(GtkWidget *widget, GdkEventButton *event,
    gpointer data)
{
    (void) widget;
    (void) event;
    Switcher *s = data;
    hide_popup_now(s);
    return TRUE;
}

static void after_state_update(Switcher *s)
{
    guint64 focused_id = current_focused_id(s);
    gboolean switched = FALSE;

    if (focused_id != 0) {
        if (s->has_state && s->last_focused != 0
            && focused_id != s->last_focused)
            switched = TRUE;
        s->last_focused = focused_id;
        s->has_state = TRUE;
    }

    if (s->switching)
        return;

    if (s->evdev_ready) {
        /* Alt+Tab HUD is shown only by the switcher itself. */
        if (s->window && gtk_widget_get_visible(s->window))
            hide_popup_now(s);
        return;
    }

    /* Fallback when evdev is unavailable: short popup on switch. */
    if (switched) {
        show_popup(s, TRUE);
    } else if (s->window && gtk_widget_get_visible(s->window)) {
        if (has_hud_content(s))
            refresh_popup(s);
        else
            hide_popup_now(s);
    }
}

/* ------------------------------------------------------------------------- */
/* Niri IPC event handling                                                   */
/* ------------------------------------------------------------------------- */

static WsInfo *ws_from_json(JsonObject *obj)
{
    WsInfo *ws = g_new0(WsInfo, 1);
    if (!json_get_u64(obj, "id", &ws->id)) {
        ws_free(ws);
        return NULL;
    }
    json_get_u64(obj, "idx", &ws->idx);
    ws->name = json_get_string_dup(obj, "name");
    ws->output = json_get_string_dup(obj, "output");
    ws->is_urgent = json_get_bool(obj, "is_urgent");
    ws->is_active = json_get_bool(obj, "is_active");
    ws->is_focused = json_get_bool(obj, "is_focused");
    ws->has_active_window = json_get_u64(obj, "active_window_id",
        &ws->active_window_id);
    return ws;
}

static WinInfo *win_from_json(JsonObject *obj)
{
    WinInfo *win = g_new0(WinInfo, 1);
    if (!json_get_u64(obj, "id", &win->id)) {
        win_free(win);
        return NULL;
    }
    win->title = json_get_string_dup(obj, "title");
    win->app_id = json_get_string_dup(obj, "app_id");
    win->has_workspace = json_get_u64(obj, "workspace_id",
        &win->workspace_id);
    win->is_focused = json_get_bool(obj, "is_focused");
    win->is_urgent = json_get_bool(obj, "is_urgent");
    if (!json_member_is_null(obj, "layout")) {
        JsonNode *layout_node = json_object_get_member(obj, "layout");
        if (layout_node && JSON_NODE_HOLDS_OBJECT(layout_node)) {
            JsonObject *layout = json_node_get_object(layout_node);
            if (!json_member_is_null(layout, "pos_in_scrolling_layout")) {
                JsonNode *pos_node =
                    json_object_get_member(layout, "pos_in_scrolling_layout");
                if (pos_node && JSON_NODE_HOLDS_ARRAY(pos_node)) {
                    JsonArray *pos = json_node_get_array(pos_node);
                    if (json_array_get_length(pos) >= 2) {
                        JsonNode *col_node = json_array_get_element(pos, 0);
                        JsonNode *row_node = json_array_get_element(pos, 1);
                        if (col_node && row_node
                            && JSON_NODE_HOLDS_VALUE(col_node)
                            && JSON_NODE_HOLDS_VALUE(row_node)) {
                            win->pos_col = json_node_get_int(col_node);
                            win->pos_row = json_node_get_int(row_node);
                            win->pos_valid = TRUE;
                        }
                    }
                }
            }
        }
    }
    return win;
}

static void parse_workspaces_changed(Switcher *s, JsonNode *payload)
{
    if (!payload || !JSON_NODE_HOLDS_OBJECT(payload))
        return;
    JsonObject *obj = json_node_get_object(payload);
    if (!json_object_has_member(obj, "workspaces"))
        return;
    JsonNode *arr_node = json_object_get_member(obj, "workspaces");
    if (!arr_node || !JSON_NODE_HOLDS_ARRAY(arr_node))
        return;
    JsonArray *arr = json_node_get_array(arr_node);

    GPtrArray *next = g_ptr_array_new_with_free_func(ws_free);
    guint len = json_array_get_length(arr);
    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(arr, i);
        if (!item || !JSON_NODE_HOLDS_OBJECT(item))
            continue;
        WsInfo *ws = ws_from_json(json_node_get_object(item));
        if (ws)
            g_ptr_array_add(next, ws);
    }
    g_ptr_array_unref(s->workspaces);
    s->workspaces = next;
}

static void parse_windows_changed(Switcher *s, JsonNode *payload)
{
    if (!payload || !JSON_NODE_HOLDS_OBJECT(payload))
        return;
    JsonObject *obj = json_node_get_object(payload);
    if (!json_object_has_member(obj, "windows"))
        return;
    JsonNode *arr_node = json_object_get_member(obj, "windows");
    if (!arr_node || !JSON_NODE_HOLDS_ARRAY(arr_node))
        return;
    JsonArray *arr = json_node_get_array(arr_node);

    GPtrArray *next = g_ptr_array_new_with_free_func(win_free);
    guint len = json_array_get_length(arr);
    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(arr, i);
        if (!item || !JSON_NODE_HOLDS_OBJECT(item))
            continue;
        WinInfo *win = win_from_json(json_node_get_object(item));
        if (win)
            g_ptr_array_add(next, win);
    }
    g_ptr_array_unref(s->windows);
    s->windows = next;
    mru_prune(s);
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->is_focused) {
            mru_touch(s, win->id);
            break;
        }
    }
}

static void parse_window_opened_or_changed(Switcher *s, JsonNode *payload)
{
    if (!payload || !JSON_NODE_HOLDS_OBJECT(payload))
        return;
    JsonObject *obj = json_node_get_object(payload);
    if (!json_object_has_member(obj, "window"))
        return;
    JsonNode *win_node = json_object_get_member(obj, "window");
    if (!win_node || !JSON_NODE_HOLDS_OBJECT(win_node))
        return;
    WinInfo *win = win_from_json(json_node_get_object(win_node));
    if (!win)
        return;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *old = g_ptr_array_index(s->windows, i);
        if (old->id == win->id) {
            g_ptr_array_index(s->windows, i) = win;
            win_free(old);
            if (win->is_focused)
                mru_touch(s, win->id);
            return;
        }
    }
    g_ptr_array_add(s->windows, win);
    if (win->is_focused)
        mru_touch(s, win->id);
}

static void remove_window(Switcher *s, guint64 id)
{
    mru_remove(s, id);
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->id == id) {
            g_ptr_array_remove_index(s->windows, i);
            return;
        }
    }
}

static void set_window_focus(Switcher *s, gboolean has_id, guint64 id)
{
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        win->is_focused = has_id && win->id == id;
    }
    if (has_id && id != 0)
        mru_touch(s, id);
}

static void update_workspace_activated(Switcher *s, guint64 id,
    gboolean focused)
{
    WsInfo *target = find_workspace(s, id);
    if (!target)
        return;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (ws == target)
            continue;
        if (target->output && ws->output
            && g_strcmp0(ws->output, target->output) == 0)
            ws->is_active = FALSE;
        if (focused)
            ws->is_focused = FALSE;
    }
    target->is_active = TRUE;
    target->is_focused = focused;
}

static void update_workspace_active_window(Switcher *s, guint64 workspace_id,
    gboolean has_window, guint64 window_id)
{
    WsInfo *ws = find_workspace(s, workspace_id);
    if (!ws)
        return;
    ws->has_active_window = has_window;
    ws->active_window_id = has_window ? window_id : 0;
}

static void update_workspace_urgency(Switcher *s, guint64 id,
    gboolean urgent)
{
    WsInfo *ws = find_workspace(s, id);
    if (ws)
        ws->is_urgent = urgent;
}

static void update_window_urgency(Switcher *s, guint64 id, gboolean urgent)
{
    WinInfo *win = find_window(s, id);
    if (win)
        win->is_urgent = urgent;
}

static void handle_event(Switcher *s, const char *key, JsonNode *payload)
{
    gboolean known = TRUE;

    if (strcmp(key, "WorkspacesChanged") == 0) {
        parse_workspaces_changed(s, payload);
    } else if (strcmp(key, "WindowsChanged") == 0) {
        parse_windows_changed(s, payload);
    } else if (strcmp(key, "WindowOpenedOrChanged") == 0) {
        parse_window_opened_or_changed(s, payload);
    } else if (strcmp(key, "WindowClosed") == 0) {
        guint64 id = 0;
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)
            && json_get_u64(json_node_get_object(payload), "id", &id))
            remove_window(s, id);
    } else if (strcmp(key, "WindowFocusChanged") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            guint64 id = 0;
            gboolean has = json_get_u64(json_node_get_object(payload),
                "id", &id);
            set_window_focus(s, has, id);
        }
    } else if (strcmp(key, "WorkspaceActivated") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            JsonObject *obj = json_node_get_object(payload);
            guint64 id = 0;
            if (json_get_u64(obj, "id", &id))
                update_workspace_activated(s, id,
                    json_get_bool(obj, "focused"));
        }
    } else if (strcmp(key, "WorkspaceActiveWindowChanged") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            JsonObject *obj = json_node_get_object(payload);
            guint64 workspace_id = 0;
            guint64 window_id = 0;
            if (json_get_u64(obj, "workspace_id", &workspace_id)) {
                gboolean has = json_get_u64(obj, "active_window_id",
                    &window_id);
                update_workspace_active_window(s, workspace_id, has,
                    window_id);
            }
        }
    } else if (strcmp(key, "WorkspaceUrgencyChanged") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            JsonObject *obj = json_node_get_object(payload);
            guint64 id = 0;
            if (json_get_u64(obj, "id", &id))
                update_workspace_urgency(s, id, json_get_bool(obj, "urgent"));
        }
    } else if (strcmp(key, "WindowUrgencyChanged") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            JsonObject *obj = json_node_get_object(payload);
            guint64 id = 0;
            if (json_get_u64(obj, "id", &id))
                update_window_urgency(s, id, json_get_bool(obj, "urgent"));
        }
    } else {
        known = FALSE;
    }

    if (known)
        after_state_update(s);
}

static void handle_line(Switcher *s, const char *line)
{
    JsonParser *parser = json_parser_new();
    GError *error = NULL;
    if (!json_parser_load_from_data(parser, line, -1, &error)) {
        if (error)
            g_error_free(error);
        g_object_unref(parser);
        return;
    }

    JsonNode *root = json_parser_get_root(parser);
    if (root && JSON_NODE_HOLDS_OBJECT(root)) {
        JsonObject *obj = json_node_get_object(root);
        /* First line after EventStream is a {"Ok": ...} reply. Errors and
         * malformed non-event objects are ignored without dropping the
         * stream. */
        if (!json_object_has_member(obj, "Ok")
            && !json_object_has_member(obj, "Err")
            && json_object_get_size(obj) == 1) {
            GList *members = json_object_get_members(obj);
            if (members) {
                const char *key = members->data;
                JsonNode *payload = json_object_get_member(obj, key);
                handle_event(s, key, payload);
                g_list_free(members);
            }
        }
    }
    g_object_unref(parser);
}

static void process_lines(Switcher *s)
{
    for (;;) {
        guint8 *data = s->inbuf->data;
        guint len = s->inbuf->len;
        if (len == 0)
            break;
        guint8 *newline = memchr(data, '\n', len);
        if (!newline)
            break;
        guint line_len = (guint) (newline - data);
        char *line = g_strndup((const char *) data, line_len);
        g_byte_array_remove_range(s->inbuf, 0, line_len + 1);
        if (line_len > 0 && line[line_len - 1] == '\r')
            line[line_len - 1] = '\0';
        if (line[0] != '\0')
            handle_line(s, line);
        g_free(line);
    }
}

static void niri_clear_state(Switcher *s)
{
    if (s->workspaces)
        g_ptr_array_set_size(s->workspaces, 0);
    if (s->windows)
        g_ptr_array_set_size(s->windows, 0);
    if (s->inbuf)
        g_byte_array_set_size(s->inbuf, 0);
    s->has_state = FALSE;
    s->last_focused = 0;
}

static gboolean niri_fd_cb(gint fd, GIOCondition cond, gpointer data)
{
    Switcher *s = data;
    (void) fd;
    gboolean failed = FALSE;

    if (cond & G_IO_IN) {
        for (;;) {
            guint8 buf[8192];
            ssize_t n = read(s->fd, buf, sizeof(buf));
            if (n > 0) {
                g_byte_array_append(s->inbuf, buf, (guint) n);
                process_lines(s);
                if (s->inbuf->len > MAX_READ_BUFFER) {
                    failed = TRUE;
                    break;
                }
            } else if (n == 0) {
                failed = TRUE;
                break;
            } else {
                if (errno == EINTR)
                    continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK)
                    break;
                failed = TRUE;
                break;
            }
        }
    }

    if (failed || (cond & (G_IO_ERR | G_IO_HUP | G_IO_NVAL))) {
        niri_disconnect(s, TRUE, TRUE);
        return FALSE;
    }
    return TRUE;
}

static gboolean reconnect_cb(gpointer data)
{
    Switcher *s = data;
    s->reconnect_id = 0;
    niri_connect(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconnect(Switcher *s)
{
    if (s->reconnect_id == 0)
        s->reconnect_id = g_timeout_add(RECONNECT_MS, reconnect_cb, s);
}

static void niri_disconnect(Switcher *s, gboolean from_callback,
    gboolean reconnect)
{
    if (s->watch_id != 0) {
        if (!from_callback)
            g_source_remove(s->watch_id);
        s->watch_id = 0;
    }
    if (s->fd >= 0) {
        close(s->fd);
        s->fd = -1;
    }
    switcher_cancel(s);
    hide_popup_now(s);
    niri_clear_state(s);
    if (reconnect)
        schedule_reconnect(s);
}

static void niri_connect(Switcher *s)
{
    if (s->fd >= 0)
        return;

    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || path[0] == '\0') {
        schedule_reconnect(s);
        return;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path)) {
        schedule_reconnect(s);
        return;
    }
    addr.sun_family = AF_UNIX;
    g_strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        schedule_reconnect(s);
        return;
    }
    if (connect(fd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(fd);
        schedule_reconnect(s);
        return;
    }

    const char *request = "\"EventStream\"\n";
    size_t request_len = strlen(request);
    size_t offset = 0;
    while (offset < request_len) {
        ssize_t n = send(fd, request + offset, request_len - offset,
            MSG_NOSIGNAL);
        if (n > 0) {
            offset += (size_t) n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        close(fd);
        schedule_reconnect(s);
        return;
    }

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        schedule_reconnect(s);
        return;
    }

    s->fd = fd;
    niri_clear_state(s);
    s->watch_id = g_unix_fd_add(fd,
        G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL, niri_fd_cb, s);
    if (s->watch_id == 0) {
        niri_disconnect(s, FALSE, TRUE);
        return;
    }
}

/* ------------------------------------------------------------------------- */
/* GTK setup                                                                 */
/* ------------------------------------------------------------------------- */

static void install_css(void)
{
    static const char *css =
        "#win98-wswitcher, #win98-wswitcher-canvas {\n"
        "  background-color: transparent;\n"
        "  background-image: none;\n"
        "  border: none;\n"
        "  border-radius: 0;\n"
        "  box-shadow: none;\n"
        "  outline: none;\n"
        "}\n";
    GtkCssProvider *provider = gtk_css_provider_new();
    GError *error = NULL;
    gtk_css_provider_load_from_data(provider, css, -1, &error);
    if (error)
        g_error_free(error);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(),
        GTK_STYLE_PROVIDER(provider),
        GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
}

static void on_destroy(GtkWidget *widget, gpointer data)
{
    (void) widget;
    (void) data;
    gtk_main_quit();
}

static Switcher *switcher_new(void)
{
    Switcher *s = g_new0(Switcher, 1);
    s->fd = -1;
    s->workspaces = g_ptr_array_new_with_free_func(ws_free);
    s->windows = g_ptr_array_new_with_free_func(win_free);
    s->icons = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
        icon_cache_free);
    s->input_devs = g_ptr_array_new_with_free_func(input_dev_free);
    s->mru = g_array_new(FALSE, FALSE, sizeof(guint64));
    s->switch_ids = g_array_new(FALSE, FALSE, sizeof(guint64));
    s->inbuf = g_byte_array_new();
    s->display = gdk_display_get_default();
    s->monitor = gdk_display_get_primary_monitor(s->display);
    if (!s->monitor && gdk_display_get_n_monitors(s->display) > 0)
        s->monitor = gdk_display_get_monitor(s->display, 0);

    install_css();

    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Workspace switcher");
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_resizable(GTK_WINDOW(window), FALSE);
    gtk_window_set_skip_taskbar_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_skip_pager_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_accept_focus(GTK_WINDOW(window), FALSE);
    gtk_window_set_focus_on_map(GTK_WINDOW(window), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(window), HUD_MIN_W, 80);
    gtk_widget_set_name(window, "win98-wswitcher");
    gtk_widget_set_app_paintable(window, TRUE);

    GdkScreen *screen = gdk_screen_get_default();
    GdkVisual *visual = gdk_screen_get_rgba_visual(screen);
    if (visual)
        gtk_widget_set_visual(window, visual);

    gtk_layer_init_for_window(GTK_WINDOW(window));
    gtk_layer_set_namespace(GTK_WINDOW(window), "wswitcher");
    gtk_layer_set_layer(GTK_WINDOW(window), GTK_LAYER_SHELL_LAYER_TOP);
    gtk_layer_set_keyboard_mode(GTK_WINDOW(window),
        GTK_LAYER_SHELL_KEYBOARD_MODE_NONE);
    /* All edges anchored: margins set in refresh_popup() centre the HUD on
     * the monitor. */
    for (int edge = 0; edge < 4; edge++)
        gtk_layer_set_anchor(GTK_WINDOW(window), edge, TRUE);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_LEFT, 200);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_RIGHT, 200);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_TOP, 150);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_BOTTOM, 150);
    if (s->monitor)
        gtk_layer_set_monitor(GTK_WINDOW(window), s->monitor);

    GtkWidget *canvas = gtk_drawing_area_new();
    gtk_widget_set_name(canvas, "win98-wswitcher-canvas");
    gtk_widget_set_app_paintable(canvas, TRUE);
    if (visual)
        gtk_widget_set_visual(canvas, visual);
    gtk_widget_set_size_request(canvas, HUD_MIN_W, 80);
    gtk_widget_add_events(canvas, GDK_BUTTON_PRESS_MASK);
    g_signal_connect(canvas, "draw", G_CALLBACK(draw_cb), s);
    g_signal_connect(canvas, "button-press-event",
        G_CALLBACK(button_press_cb), s);
    gtk_container_add(GTK_CONTAINER(window), canvas);
    g_signal_connect(window, "destroy", G_CALLBACK(on_destroy), NULL);

    GdkRGBA transparent = { 0.0, 0.0, 0.0, 0.0 };
    gtk_widget_override_background_color(window, GTK_STATE_FLAG_NORMAL,
        &transparent);
    gtk_widget_override_background_color(canvas, GTK_STATE_FLAG_NORMAL,
        &transparent);

    s->window = window;
    s->canvas = canvas;
    gtk_widget_show(canvas);
    /* Stay hidden until Alt+Tab (or a workspace switch in fallback). */
    gtk_widget_hide(window);
    return s;
}

int main(int argc, char **argv)
{
    gtk_init(&argc, &argv);

    Switcher *s = switcher_new();
    input_monitor_start(s);
    niri_connect(s);
    gtk_main();

    niri_disconnect(s, FALSE, FALSE);
    if (s->reconnect_id != 0)
        g_source_remove(s->reconnect_id);
    if (s->rescan_id != 0)
        g_source_remove(s->rescan_id);
    if (s->repeat_id != 0)
        g_source_remove(s->repeat_id);
    g_ptr_array_unref(s->input_devs);
    g_array_unref(s->mru);
    g_array_unref(s->switch_ids);
    g_ptr_array_unref(s->workspaces);
    g_ptr_array_unref(s->windows);
    g_hash_table_unref(s->icons);
    g_byte_array_unref(s->inbuf);
    g_free(s);
    return 0;
}
