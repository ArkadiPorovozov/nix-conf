/*
 * dicons - desktop icons layer for wlroots/Niri (gtk-layer-shell).
 *
 * Based on Geronymos/desktop-icons (dicons.c, GPL-3.0), extended for Win98:
 *   - free icon placement: drag any icon anywhere, positions persist in
 *     hidden ~/Desktop/desktop.ini (removed files -> hidden cache.ini);
 *   - create file/folder at the right-click point;
 *   - right-click menu on desktop: Create Folder/File, Paste, Open Terminal
 *     Here, Open in File Manager;
 *   - right-click menu on an icon: Open, Copy, Cut, Rename, Move to Trash,
 *     Delete, Properties;
 *   - transparent BOTTOM layer over the wallpaper, icons from ~/Desktop;
 *   - drag icon onto a folder icon to move it into that folder;
 *   - drag files from desktop into other apps (text/uri-list);
 *   - external drop of files from PCManFM etc. onto desktop/folder;
 *   - inline rename over the icon (Enter/Esc/click outside);
 *   - duplicate-safe file monitoring.
 */
#include <gtk/gtk.h>
#include <gio/gdesktopappinfo.h>
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <gtk-layer-shell/gtk-layer-shell.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include "fundo.h"
#include "desktop-config.h"

#ifndef TERMINAL_BIN
#define TERMINAL_BIN "xfce4-terminal"
#endif
#ifndef FILE_MANAGER_BIN
#define FILE_MANAGER_BIN "pcmanfm"
#endif
#ifndef DESKTOP_SETTINGS_BIN
#define DESKTOP_SETTINGS_BIN "desktop-settings"
#endif

#define GRID_ORIGIN_X 12
#define GRID_ORIGIN_Y 24
#define ITEM_TOP 4
#define ITEM_GAP 4

static DesktopConfig g_cfg;
static GFileMonitor *g_cfg_monitor = NULL;
static gboolean g_cfg_reload_scheduled = FALSE;
static gint64 g_cfg_stamp = -1;

static gint item_width(void)
{
    return MAX(96, g_cfg.icon_size + 16);
}

static gint min_item_height(void)
{
    gint h = ITEM_TOP + g_cfg.icon_size + ITEM_GAP + 4;
    if (g_cfg.show_labels)
        h += MAX(16, g_cfg.label_size * 3);
    return MAX(64, h);
}

static gint grid_step_x(void)
{
    return MAX(g_cfg.grid_w, item_width());
}

static gint grid_step_y(void)
{
    return MAX(g_cfg.grid_h, min_item_height());
}

static GtkTargetEntry targets[] =
{
    { "text/uri-list", 0, 0 }
};

static GtkTargetEntry drag_targets[] =
{
    { "text/uri-list", 0, 0 },
    { "text/plain;charset=utf-8", 0, 1 },
    { "UTF8_STRING", 0, 2 }
};

static GtkIconTheme *theme;
static gboolean cut_mode = FALSE;
static gchar *desktop_dir_cached = NULL;

#define DESKTOP_INI_NAME "desktop.ini"
#define DESKTOP_CACHE_INI_NAME "cache.ini"

static GHashTable *g_positions = NULL;
static GHashTable *g_cached_positions = NULL;
static gboolean positions_loaded = FALSE;
static gboolean positions_dirty = FALSE;
static gboolean positions_migrated = FALSE;

typedef struct {
    gint kind;      /* 'm' move, 'b' backup (copy/create), 'p' position, 't' trash */
    gchar *src;
    gchar *dest;
    gchar *backup;
    gboolean backed;
    gchar *base;
    gint x1;
    gint y1;
    gint x2;
    gint y2;
} UndoOp;

typedef struct {
    GPtrArray *ops;
    gint64 ts;
    guint64 epoch;
} UndoAction;

static GPtrArray *g_undo_stack = NULL;
static GPtrArray *g_redo_stack = NULL;
static GPtrArray *g_canvases = NULL;
static guint g_undo_seq = 0;
static gint64 g_local_last_ts = 0;

typedef struct {
    gint x;
    gint y;
} Pos;

typedef struct {
    GtkWidget *canvas;
    GdkPixbuf *pixbuf;
    PangoLayout *layout;
    PangoLayout *layout_full;
    gchar *name;
    gchar *basename;
    GFile *file;
    gint x;
    gint y;
    gint w;
    gint h;
    gint h_full;
    gboolean is_dir;
    gboolean selected;
    gboolean placed;
} DItem;

typedef struct {
    DItem *item;
    gint x;
    gint y;
} DragStart;

typedef struct {
    GtkWidget *widget;
    GPtrArray *items;
    GFileMonitor *monitor;
    gboolean press_active;
    gboolean dragging;
    gboolean press_ctrl;
    DItem *press_item;
    gint press_x;
    gint press_y;
    gint cur_x;
    gint cur_y;
    gint drag_off_x;
    gint drag_off_y;
    GArray *drag_start;
    gboolean rub_active;
    gboolean rub_ctrl;
    gint rub_x1;
    gint rub_y1;
    gint rub_x2;
    gint rub_y2;
    GArray *rub_init;
    gint menu_x;
    gint menu_y;
    gboolean have_menu_pos;
    gboolean gtk_dragging;
    gchar **drag_uris;
} DCanvas;

static gchar *unique_dest_in_dir(const gchar *dir, const gchar *name);
static void show_error(GtkWidget *parent, const gchar *primary,
    const gchar *secondary);
static gboolean start_inline_rename(GtkWidget *canvas, GFile *file);
static void finish_inline_rename(GtkWidget *canvas, gboolean commit);
static void canvas_reload(GtkWidget *widget);
static void drag_cursor_set(GtkWidget *widget, const gchar *name);
static void hide_desktop_menu(GtkWidget *canvas);
static GList *selected_files(GtkWidget *widget);
static GFile *first_selected_file(GtkWidget *widget);
static void select_file_in_view(GtkWidget *widget, GFile *file);
static void move_files_into_dir(GtkWidget *widget, GList *files,
    GFile *dest_dir);
static void launch_default_or_app_for_file(GFile *desktop_file);
static gboolean item_in_drag_start(DCanvas *c, DItem *it);
static void show_desktop_menu(GtkWidget *canvas, gboolean item,
    gint x, gint y);
static void copy_or_cut(GtkWidget *widget, gboolean cut);
static void paste_from_clipboard(GtkWidget *widget);
static void trash_selected(GtkWidget *widget);
static void delete_selected(GtkWidget *widget);
static gboolean canvas_undo(GtkWidget *widget);
static gboolean canvas_redo(GtkWidget *widget);
static gboolean copy_recursive(GFile *src, GFile *dest, GError **error);
static gboolean move_path_abs(const gchar *src, const gchar *dest);
static void delete_recursive(GFile *file);
static void clamp_desktop_pos(GtkWidget *widget, gint *x, gint *y);

static const gchar *desktop_dir(void)
{
    if (!desktop_dir_cached || !*desktop_dir_cached) {
        const gchar *p = g_get_user_special_dir(G_USER_DIRECTORY_DESKTOP);
        if (!p || !*p)
            p = g_build_filename(g_get_home_dir(), "Desktop", NULL);
        g_free(desktop_dir_cached);
        desktop_dir_cached = g_strdup(p);
    }
    return desktop_dir_cached;
}

/* --- icon positions ------------------------------------------------------- */
/* Existing files live in ~/Desktop/desktop.ini (hidden, like Windows).
 * Positions of removed files are kept in ~/Desktop/cache.ini (also hidden),
 * so a restored file lands back at its old place. Both files are hidden in
 * dicons and in libfm/PCManFM (patched fm-file-info.c). */

static gboolean is_desktop_meta_name(const gchar *name)
{
    return name
        && (g_strcmp0(name, DESKTOP_INI_NAME) == 0
            || g_strcmp0(name, DESKTOP_CACHE_INI_NAME) == 0);
}

static gboolean desktop_entry_hidden(const gchar *name)
{
    return !name || !*name || name[0] == '.' || is_desktop_meta_name(name);
}

static gchar *desktop_ini_path(void)
{
    return g_build_filename(desktop_dir(), DESKTOP_INI_NAME, NULL);
}

static gchar *desktop_cache_ini_path(void)
{
    return g_build_filename(desktop_dir(), DESKTOP_CACHE_INI_NAME, NULL);
}

static gchar *ini_encode_name(const gchar *name)
{
    GString *out = g_string_new(NULL);
    for (const guchar *p = (const guchar *) name; *p; p++) {
        if ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z')
            || (*p >= '0' && *p <= '9') || *p == '-' || *p == '_'
            || *p == '.' || *p >= 0x80) {
            g_string_append_c(out, (gchar) *p);
        } else {
            g_string_append_printf(out, "%%%02X", *p);
        }
    }
    return g_string_free(out, FALSE);
}

static gint ini_hex(gchar c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

static gchar *ini_decode_name(const gchar *text)
{
    GString *out = g_string_new(NULL);
    for (const gchar *p = text; *p; p++) {
        if (*p == '%' && p[1] && p[2]) {
            gint hi = ini_hex(p[1]);
            gint lo = ini_hex(p[2]);
            if (hi >= 0 && lo >= 0) {
                g_string_append_c(out, (gchar) ((hi << 4) | lo));
                p += 2;
                continue;
            }
        }
        g_string_append_c(out, *p);
    }
    return g_string_free(out, FALSE);
}

static gboolean ini_parse_xy(const gchar *value, Pos *pos)
{
    const gchar *p = value;
    while (*p == ' ' || *p == '\t')
        p++;
    gchar *end = NULL;
    gint64 x = g_ascii_strtoll(p, &end, 10);
    if (end == p)
        return FALSE;
    p = end;
    while (*p == ' ' || *p == '\t' || *p == ',')
        p++;
    gint64 y = g_ascii_strtoll(p, &end, 10);
    if (end == p)
        return FALSE;
    pos->x = (gint) x;
    pos->y = (gint) y;
    return TRUE;
}

static gint ini_compare_keys(gconstpointer a, gconstpointer b)
{
    const gchar *sa = *(const gchar * const *) a;
    const gchar *sb = *(const gchar * const *) b;
    return g_strcmp0(sa, sb);
}

static void ini_load_positions(const gchar *path, GHashTable *map)
{
    gchar *contents = NULL;
    if (!g_file_get_contents(path, &contents, NULL, NULL))
        return;
    gchar **lines = g_strsplit(contents, "\n", -1);
    for (gchar **l = lines; *l; l++) {
        gchar *line = g_strstrip(*l);
        if (!*line || *line == '[' || *line == ';' || *line == '#')
            continue;
        gchar *eq = strchr(line, '=');
        if (!eq)
            continue;
        *eq = '\0';
        if (!*line || !eq[1])
            continue;
        Pos pos = { 0, 0 };
        if (!ini_parse_xy(eq + 1, &pos))
            continue;
        gchar *name = ini_decode_name(line);
        if (!*name) {
            g_free(name);
            continue;
        }
        Pos *stored = g_new(Pos, 1);
        *stored = pos;
        g_hash_table_replace(map, name, stored);
    }
    g_strfreev(lines);
    g_free(contents);
}

static void ini_save_positions(const gchar *path, const gchar *section,
    GHashTable *map)
{
    GPtrArray *keys = g_ptr_array_new_with_free_func(g_free);
    GHashTableIter it;
    gpointer key = NULL;
    gpointer val = NULL;
    g_hash_table_iter_init(&it, map);
    while (g_hash_table_iter_next(&it, &key, &val))
        g_ptr_array_add(keys, g_strdup((const gchar *) key));
    g_ptr_array_sort(keys, ini_compare_keys);

    GString *out = g_string_new(NULL);
    g_string_append_printf(out, "[%s]\n", section);
    for (guint i = 0; i < keys->len; i++) {
        const gchar *name = g_ptr_array_index(keys, i);
        Pos *pos = g_hash_table_lookup(map, name);
        if (!pos)
            continue;
        gchar *enc = ini_encode_name(name);
        g_string_append_printf(out, "%s=%d,%d\n", enc, pos->x, pos->y);
        g_free(enc);
    }
    gchar *dir = g_path_get_dirname(path);
    if (g_mkdir_with_parents(dir, 0755) == 0) {
        GError *err = NULL;
        if (!g_file_set_contents(path, out->str, (gssize) out->len, &err)
            && err)
            g_error_free(err);
    }
    g_free(dir);
    g_string_free(out, TRUE);
    g_ptr_array_free(keys, TRUE);
}

static void positions_load_legacy(GHashTable *map)
{
    gchar *path = g_build_filename(g_get_user_config_dir(), "dicons",
        "positions", NULL);
    gchar *contents = NULL;
    if (g_file_get_contents(path, &contents, NULL, NULL)) {
        gchar **lines = g_strsplit(contents, "\n", -1);
        for (gchar **l = lines; *l; l++) {
            gchar *line = g_strstrip(*l);
            if (!*line)
                continue;
            gchar *end = NULL;
            gint64 x = g_ascii_strtoll(line, &end, 10);
            if (end == line)
                continue;
            gchar *p = end;
            while (*p == ' ' || *p == '\t')
                p++;
            gint64 y = g_ascii_strtoll(p, &end, 10);
            if (end == p)
                continue;
            p = end;
            while (*p == ' ' || *p == '\t')
                p++;
            if (!*p)
                continue;
            Pos *pos = g_new(Pos, 1);
            pos->x = (gint) x;
            pos->y = (gint) y;
            g_hash_table_replace(map, g_strdup(p), pos);
        }
        g_strfreev(lines);
        positions_migrated = TRUE;
    }
    g_free(contents);
    g_free(path);
}

static void positions_load(void)
{
    if (positions_loaded)
        return;
    positions_loaded = TRUE;
    g_positions = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
    g_cached_positions = g_hash_table_new_full(g_str_hash, g_str_equal,
        g_free, g_free);
    gchar *ini = desktop_ini_path();
    gchar *cache = desktop_cache_ini_path();
    gboolean have_ini = g_file_test(ini, G_FILE_TEST_EXISTS);
    if (have_ini)
        ini_load_positions(ini, g_positions);
    else
        positions_load_legacy(g_positions);
    ini_load_positions(cache, g_cached_positions);
    g_free(ini);
    g_free(cache);
}

static void positions_save(void)
{
    positions_load();
    gchar *dir = g_strdup(desktop_dir());
    g_mkdir_with_parents(dir, 0755);
    g_free(dir);
    gchar *ini = desktop_ini_path();
    gchar *cache = desktop_cache_ini_path();
    ini_save_positions(ini, "DesktopIcons", g_positions);
    ini_save_positions(cache, "DesktopCache", g_cached_positions);
    g_free(ini);
    g_free(cache);
    positions_dirty = FALSE;
}

static gboolean positions_get(const gchar *basename, gint *x, gint *y)
{
    if (!basename)
        return FALSE;
    positions_load();
    Pos *pos = g_hash_table_lookup(g_positions, basename);
    if (!pos) {
        Pos *cached = g_hash_table_lookup(g_cached_positions, basename);
        if (!cached)
            return FALSE;
        pos = g_new(Pos, 1);
        *pos = *cached;
        g_hash_table_replace(g_positions, g_strdup(basename), pos);
        g_hash_table_remove(g_cached_positions, basename);
        positions_dirty = TRUE;
    }
    if (x)
        *x = pos->x;
    if (y)
        *y = pos->y;
    return TRUE;
}

static void positions_set(const gchar *basename, gint x, gint y)
{
    if (!basename)
        return;
    positions_load();
    Pos *pos = g_new(Pos, 1);
    pos->x = x;
    pos->y = y;
    g_hash_table_replace(g_positions, g_strdup(basename), pos);
    g_hash_table_remove(g_cached_positions, basename);
    positions_dirty = TRUE;
}

static void positions_discard(const gchar *basename)
{
    if (!basename)
        return;
    positions_load();
    gboolean removed = g_hash_table_remove(g_positions, basename);
    removed = g_hash_table_remove(g_cached_positions, basename) || removed;
    if (removed)
        positions_dirty = TRUE;
}

static gboolean positions_cache(const gchar *basename)
{
    if (!basename)
        return FALSE;
    positions_load();
    Pos *pos = g_hash_table_lookup(g_positions, basename);
    if (!pos)
        return FALSE;
    Pos *cached = g_new(Pos, 1);
    *cached = *pos;
    g_hash_table_replace(g_cached_positions, g_strdup(basename), cached);
    g_hash_table_remove(g_positions, basename);
    positions_dirty = TRUE;
    return TRUE;
}

static gboolean positions_remove_file(GFile *file)
{
    if (!file)
        return FALSE;
    gchar *base = g_file_get_basename(file);
    gboolean removed = FALSE;
    if (base)
        removed = positions_cache(base);
    g_free(base);
    return removed;
}

static void transfer_position(const gchar *old_base, const gchar *new_base)
{
    gint px = 0;
    gint py = 0;
    if (positions_get(old_base, &px, &py)) {
        positions_discard(old_base);
        positions_set(new_base, px, py);
        positions_save();
    }
}

static void positions_forget_files(GList *files)
{
    gboolean any = FALSE;
    positions_load();
    for (GList *l = files; l; l = l->next) {
        if (positions_remove_file(G_FILE(l->data)))
            any = TRUE;
    }
    if (any)
        positions_save();
}

/* Sync desktop.ini/cache.ini with the actual contents of ~/Desktop:
 * positions of vanished files go to cache.ini, restored files get them back. */
static void positions_reconcile(void)
{
    positions_load();
    GDir *dir = g_dir_open(desktop_dir(), 0, NULL);
    if (!dir)
        return;
    GHashTable *present = g_hash_table_new_full(g_str_hash, g_str_equal,
        g_free, NULL);
    const gchar *name;
    while ((name = g_dir_read_name(dir))) {
        if (desktop_entry_hidden(name))
            continue;
        g_hash_table_add(present, g_strdup(name));
    }
    g_dir_close(dir);

    gboolean changed = positions_migrated || positions_dirty;
    positions_migrated = FALSE;

    GPtrArray *to_cache = g_ptr_array_new_with_free_func(g_free);
    GHashTableIter it;
    gpointer key = NULL;
    gpointer val = NULL;
    g_hash_table_iter_init(&it, g_positions);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        if (!g_hash_table_contains(present, (const gchar *) key))
            g_ptr_array_add(to_cache, g_strdup((const gchar *) key));
    }
    for (guint i = 0; i < to_cache->len; i++) {
        const gchar *base = g_ptr_array_index(to_cache, i);
        if (positions_cache(base))
            changed = TRUE;
    }
    g_ptr_array_free(to_cache, TRUE);

    GPtrArray *to_restore = g_ptr_array_new_with_free_func(g_free);
    g_hash_table_iter_init(&it, g_cached_positions);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        if (g_hash_table_contains(present, (const gchar *) key))
            g_ptr_array_add(to_restore, g_strdup((const gchar *) key));
    }
    for (guint i = 0; i < to_restore->len; i++) {
        const gchar *base = g_ptr_array_index(to_restore, i);
        Pos *cached = g_hash_table_lookup(g_cached_positions, base);
        if (!cached)
            continue;
        if (g_hash_table_contains(g_positions, base)) {
            g_hash_table_remove(g_cached_positions, base);
        } else {
            Pos *pos = g_new(Pos, 1);
            *pos = *cached;
            g_hash_table_replace(g_positions, g_strdup(base), pos);
            g_hash_table_remove(g_cached_positions, base);
        }
        changed = TRUE;
    }
    g_ptr_array_free(to_restore, TRUE);
    g_hash_table_destroy(present);

    /* Older startup clamping could save every icon at the same point. Treat
     * such a stack as corrupt and let canvas_place_pending lay out a grid. */
    gint pos_count = 0;
    gint first_x = 0;
    gint first_y = 0;
    gboolean all_same = TRUE;
    g_hash_table_iter_init(&it, g_positions);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        Pos *pos = val;
        if (pos_count == 0) {
            first_x = pos->x;
            first_y = pos->y;
        } else if (pos->x != first_x || pos->y != first_y) {
            all_same = FALSE;
        }
        pos_count++;
    }
    if (pos_count >= 2 && all_same) {
        g_hash_table_remove_all(g_positions);
        positions_dirty = TRUE;
        changed = TRUE;
    }

    if (changed)
        positions_save();
}

/* --- canvas and items ----------------------------------------------------- */

static DCanvas *canvas_data(GtkWidget *widget)
{
    if (!widget)
        return NULL;
    return g_object_get_data(G_OBJECT(widget), "canvas");
}

static void item_free(gpointer data)
{
    DItem *it = data;
    if (!it)
        return;
    if (it->pixbuf)
        g_object_unref(it->pixbuf);
    if (it->layout)
        g_object_unref(it->layout);
    if (it->layout_full)
        g_object_unref(it->layout_full);
    g_free(it->name);
    g_free(it->basename);
    if (it->file)
        g_object_unref(it->file);
    g_free(it);
}

static void canvas_free(gpointer data)
{
    DCanvas *c = data;
    if (!c)
        return;
    if (c->monitor) {
        g_file_monitor_cancel(c->monitor);
        g_object_unref(c->monitor);
        c->monitor = NULL;
    }
    if (g_canvases && c->widget) {
        guint idx = 0;
        if (g_ptr_array_find(g_canvases, c->widget, &idx))
            g_ptr_array_remove_index(g_canvases, idx);
    }
    if (c->items)
        g_ptr_array_free(c->items, TRUE);
    if (c->drag_start)
        g_array_free(c->drag_start, TRUE);
    if (c->rub_init)
        g_array_free(c->rub_init, TRUE);
    if (c->drag_uris)
        g_strfreev(c->drag_uris);
    g_free(c);
}

static void drag_cursor_set(GtkWidget *widget, const gchar *name)
{
    GdkWindow *win = gtk_widget_get_window(widget);
    if (!win)
        return;
    if (!name) {
        gdk_window_set_cursor(win, NULL);
        return;
    }
    GdkCursor *cursor = gdk_cursor_new_from_name(
        gdk_window_get_display(win), name);
    if (!cursor)
        cursor = gdk_cursor_new_from_name(
            gdk_window_get_display(win), "move");
    if (cursor) {
        gdk_window_set_cursor(win, cursor);
        g_object_unref(cursor);
    }
}

static gint item_height_for_label(gint label_h)
{
    gint h = ITEM_TOP + g_cfg.icon_size + ITEM_GAP + label_h + 4;
    if (h < MAX(64, g_cfg.icon_size + 40))
        h = MAX(64, g_cfg.icon_size + 40);
    return h;
}

static PangoLayout *item_layout_new(GtkWidget *canvas, const gchar *text,
    gboolean expanded, gint *height_out)
{
    PangoContext *ctx = gtk_widget_create_pango_context(canvas);
    PangoLayout *layout = pango_layout_new(ctx);
    g_object_unref(ctx);
    PangoFontDescription *fd = NULL;
    gchar *raw = g_strdup_printf("Monocraft %d", g_cfg.label_size);
    fd = pango_font_description_from_string(raw);
    g_free(raw);
    pango_layout_set_font_description(layout, fd);
    pango_font_description_free(fd);
    pango_layout_set_text(layout, text, -1);
    pango_layout_set_width(layout, (item_width() - 8) * PANGO_SCALE);
    pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR);
    pango_layout_set_alignment(layout, PANGO_ALIGN_CENTER);
    if (expanded) {
        /* Выбранная иконка показывает полное имя без обрезки и лимита строк. */
        pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_NONE);
    } else {
        pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_END);
        if (pango_layout_get_line_count(layout) > 2) {
            glong nchars = g_utf8_strlen(text, -1);
            glong lo = 1;
            glong hi = nchars > 1 ? nchars - 1 : 1;
            glong best = 1;
            while (lo <= hi) {
                glong mid = (lo + hi) / 2;
                gchar *prefix = g_utf8_substring(text, 0, mid);
                gchar *cand = g_strconcat(prefix, "\342\200\246", NULL);
                pango_layout_set_text(layout, cand, -1);
                if (pango_layout_get_line_count(layout) <= 2) {
                    best = mid;
                    lo = mid + 1;
                } else {
                    hi = mid - 1;
                }
                g_free(prefix);
                g_free(cand);
            }
            gchar *prefix = g_utf8_substring(text, 0, best);
            gchar *cand = g_strconcat(prefix, "\342\200\246", NULL);
            pango_layout_set_text(layout, cand, -1);
            g_free(prefix);
            g_free(cand);
        }
    }
    gint tw = 0;
    gint th = 0;
    pango_layout_get_pixel_size(layout, &tw, &th);
    if (height_out)
        *height_out = th;
    return layout;
}

static void item_ensure_expanded(DItem *it)
{
    if (!it || it->layout_full || !it->canvas || !it->name
        || !g_cfg.show_labels)
        return;
    gint label_h = 0;
    it->layout_full = item_layout_new(it->canvas, it->name, TRUE, &label_h);
    it->h_full = item_height_for_label(label_h);
}

static gint item_visual_height(DItem *it)
{
    if (!it)
        return 0;
    if (it->selected && g_cfg.show_labels) {
        item_ensure_expanded(it);
        if (it->layout_full)
            return it->h_full;
    }
    return it->h;
}

static DItem *item_new_from_file(GtkWidget *canvas, GFile *file)
{
    GFileInfo *fi = g_file_query_info(file, "standard::*",
        G_FILE_QUERY_INFO_NONE, NULL, NULL);
    if (!fi)
        return NULL;

    GdkPixbuf *pixbuf = NULL;
    GAppInfo *app = NULL;
    GKeyFile *keyfile = g_key_file_new();
    gchar *path = g_file_get_path(file);
    const gchar *display_name = NULL;
    GIcon *icon = NULL;

    if (path && g_file_test(path, G_FILE_TEST_IS_REGULAR)
        && g_key_file_load_from_file(keyfile, path, G_KEY_FILE_NONE, NULL)) {
        app = (GAppInfo *) g_desktop_app_info_new_from_keyfile(keyfile);
    }
    if (app) {
        display_name = g_app_info_get_display_name(app);
        icon = g_app_info_get_icon(app);
    }
    gchar *file_base = g_file_get_basename(file);
    if (!display_name)
        display_name = g_file_info_get_display_name(fi);
    if (!display_name)
        display_name = file_base;
    if (!display_name)
        display_name = "?";
    if (!icon)
        icon = g_file_info_get_icon(fi);

    if (icon) {
        GtkIconInfo *ii = gtk_icon_theme_lookup_by_gicon(
            theme, icon, g_cfg.icon_size, GTK_ICON_LOOKUP_FORCE_SIZE);
        if (ii) {
            pixbuf = gtk_icon_info_load_icon(ii, NULL);
            g_object_unref(ii);
        }
    }
    if (!pixbuf)
        pixbuf = gtk_icon_theme_load_icon(theme, "text-x-generic",
            g_cfg.icon_size, 0, NULL);

    DItem *it = g_new0(DItem, 1);
    it->canvas = canvas;
    it->pixbuf = pixbuf;
    it->name = g_strdup(display_name);
    it->basename = g_strdup(file_base);
    it->file = g_object_ref(file);
    it->is_dir = g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
    gint label_h = 0;
    if (g_cfg.show_labels)
        it->layout = item_layout_new(canvas, it->name, FALSE, &label_h);
    it->w = item_width();
    it->h = item_height_for_label(label_h);
    it->placed = positions_get(it->basename, &it->x, &it->y);

    if (app)
        g_object_unref(app);
    g_free(file_base);
    g_key_file_free(keyfile);
    g_free(path);
    g_object_unref(fi);
    return it;
}

static gboolean canvas_has_size(DCanvas *c, gint *w, gint *h)
{
    gint cw = gtk_widget_get_allocated_width(c->widget);
    gint ch = gtk_widget_get_allocated_height(c->widget);
    if (cw < 320 || ch < 240)
        return FALSE;
    /* Before the layer-shell configure the window can have a small default
     * allocation. Placing/saving positions then clamps every icon into the
     * same corner, so ignore anything much smaller than the monitor. */
    GtkWidget *top = gtk_widget_get_toplevel(c->widget);
    GdkWindow *gw = top ? gtk_widget_get_window(top) : NULL;
    if (gw) {
        GdkDisplay *display = gdk_window_get_display(gw);
        GdkMonitor *mon = gdk_display_get_monitor_at_window(display, gw);
        if (mon) {
            GdkRectangle geo;
            gdk_monitor_get_geometry(mon, &geo);
            if (geo.width > 0 && geo.height > 0
                && (cw < geo.width * 3 / 4 || ch < geo.height * 3 / 4))
                return FALSE;
        }
    }
    if (w)
        *w = cw;
    if (h)
        *h = ch;
    return TRUE;
}

static gboolean rects_overlap(gint ax, gint ay, gint aw, gint ah,
    gint bx, gint by, gint bw, gint bh)
{
    return ax < bx + bw && ax + aw > bx && ay < by + bh && ay + ah > by;
}

static void desktop_snap_to_grid(gint *x, gint *y)
{
    if (!g_cfg.grid_enabled)
        return;
    gint sx = grid_step_x();
    gint sy = grid_step_y();
    gint cx = *x - GRID_ORIGIN_X;
    gint cy = *y - GRID_ORIGIN_Y;
    if (cx < 0)
        cx = 0;
    if (cy < 0)
        cy = 0;
    cx = (cx + sx / 2) / sx;
    cy = (cy + sy / 2) / sy;
    *x = GRID_ORIGIN_X + cx * sx;
    *y = GRID_ORIGIN_Y + cy * sy;
}

static void canvas_place_pending(DCanvas *c)
{
    gint cw = 0;
    gint ch = 0;
    if (!canvas_has_size(c, &cw, &ch))
        return;
    gboolean changed = FALSE;
    gint step_x = grid_step_x();
    gint step_y = grid_step_y();
    gint rows = MAX(1, (ch - 48) / step_y);
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (it->placed)
            continue;
        gboolean found = FALSE;
        for (gint col = 0; col < 64 && !found; col++) {
            for (gint row = 0; row < rows && !found; row++) {
                gint x = GRID_ORIGIN_X + col * step_x;
                gint y = GRID_ORIGIN_Y + row * step_y;
                if (x + it->w > cw)
                    continue;
                gboolean overlap = FALSE;
                for (guint j = 0; j < c->items->len; j++) {
                    DItem *o = g_ptr_array_index(c->items, j);
                    if (o == it || !o->placed)
                        continue;
                    if (rects_overlap(x, y, it->w, it->h,
                            o->x, o->y, o->w, o->h)) {
                        overlap = TRUE;
                        break;
                    }
                }
                if (!overlap) {
                    it->x = x;
                    it->y = y;
                    it->placed = TRUE;
                    found = TRUE;
                }
            }
        }
        if (!found) {
            it->x = GRID_ORIGIN_X;
            it->y = GRID_ORIGIN_Y;
            it->placed = TRUE;
        }
        positions_set(it->basename, it->x, it->y);
        changed = TRUE;
    }
    if (changed)
        positions_save();
}

static DItem *item_by_basename(DCanvas *c, const gchar *base)
{
    if (!c || !base)
        return NULL;
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (g_strcmp0(it->basename, base) == 0)
            return it;
    }
    return NULL;
}

static DItem *item_by_file(DCanvas *c, GFile *file)
{
    if (!c || !file)
        return NULL;
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (g_file_equal(it->file, file))
            return it;
    }
    return NULL;
}

static void canvas_raise_item(DCanvas *c, DItem *it)
{
    guint idx = 0;
    if (g_ptr_array_find(c->items, it, &idx) && idx + 1 < c->items->len) {
        g_ptr_array_steal_index(c->items, idx);
        g_ptr_array_add(c->items, it);
    }
}

static DItem *canvas_item_at(DCanvas *c, gint x, gint y)
{
    for (gint i = (gint) c->items->len - 1; i >= 0; i--) {
        DItem *it = g_ptr_array_index(c->items, (guint) i);
        gint h = item_visual_height(it);
        if (x >= it->x && x < it->x + it->w
            && y >= it->y && y < it->y + h)
            return it;
    }
    return NULL;
}

static gboolean item_in_drag_start(DCanvas *c, DItem *it)
{
    if (!c->drag_start)
        return FALSE;
    for (guint i = 0; i < c->drag_start->len; i++) {
        DragStart *ds = &g_array_index(c->drag_start, DragStart, i);
        if (ds->item == it)
            return TRUE;
    }
    return FALSE;
}

static DItem *canvas_drop_dir_at(DCanvas *c, gint x, gint y)
{
    for (gint i = (gint) c->items->len - 1; i >= 0; i--) {
        DItem *it = g_ptr_array_index(c->items, (guint) i);
        if (item_in_drag_start(c, it))
            continue;
        if (!it->is_dir)
            continue;
        gint h = item_visual_height(it);
        if (x >= it->x && x < it->x + it->w
            && y >= it->y && y < it->y + h)
            return it;
    }
    return NULL;
}

static void canvas_reload(GtkWidget *widget)
{
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;

    GPtrArray *sel = g_ptr_array_new_with_free_func(g_free);
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (it->selected)
            g_ptr_array_add(sel, g_strdup(it->basename));
    }

    c->press_active = FALSE;
    c->dragging = FALSE;
    c->press_item = NULL;
    c->rub_active = FALSE;
    g_array_set_size(c->drag_start, 0);
    if (c->rub_init)
        g_array_set_size(c->rub_init, 0);
    drag_cursor_set(widget, NULL);

    g_ptr_array_set_size(c->items, 0);
    positions_reconcile();

    GDir *dir = g_dir_open(desktop_dir(), 0, NULL);
    if (dir) {
        const gchar *name;
        while ((name = g_dir_read_name(dir))) {
            if (desktop_entry_hidden(name))
                continue;
            gchar *path = g_build_filename(desktop_dir(), name, NULL);
            GFile *file = g_file_new_for_path(path);
            DItem *it = item_new_from_file(widget, file);
            if (it) {
                for (guint i = 0; i < sel->len; i++) {
                    if (g_strcmp0(it->basename,
                            (const gchar *) g_ptr_array_index(sel, i)) == 0) {
                        it->selected = TRUE;
                        break;
                    }
                }
                g_ptr_array_add(c->items, it);
            }
            g_object_unref(file);
            g_free(path);
        }
        g_dir_close(dir);
    }
    g_ptr_array_free(sel, TRUE);
    canvas_place_pending(c);
    gtk_widget_queue_draw(widget);
}

static void file_changed_cb(GFileMonitor *monitor, GFile *file,
    GFile *other_file, GFileMonitorEvent evtype, gpointer user_data)
{
    (void) monitor;
    (void) file;
    (void) other_file;
    GtkWidget *canvas = GTK_WIDGET(user_data);
    switch (evtype) {
    case G_FILE_MONITOR_EVENT_CREATED:
    case G_FILE_MONITOR_EVENT_DELETED:
    case G_FILE_MONITOR_EVENT_MOVED_IN:
    case G_FILE_MONITOR_EVENT_MOVED_OUT:
    case G_FILE_MONITOR_EVENT_RENAMED:
        canvas_reload(canvas);
        break;
    default:
        break;
    }
}

/* --- undo / redo ---------------------------------------------------------- */

static void undo_op_free(gpointer data)
{
    UndoOp *op = data;
    if (!op)
        return;
    g_free(op->src);
    g_free(op->dest);
    g_free(op->backup);
    g_free(op->base);
    g_free(op);
}

static void undo_action_free(gpointer data)
{
    UndoAction *a = data;
    if (!a)
        return;
    if (a->ops)
        g_ptr_array_free(a->ops, TRUE);
    g_free(a);
}

static void undo_stacks_init(void)
{
    if (!g_undo_stack)
        g_undo_stack = g_ptr_array_new_with_free_func(undo_action_free);
    if (!g_redo_stack)
        g_redo_stack = g_ptr_array_new_with_free_func(undo_action_free);
    if (!g_canvases)
        g_canvases = g_ptr_array_new();
}

static UndoAction *undo_action_new(void)
{
    UndoAction *a = g_new0(UndoAction, 1);
    a->ops = g_ptr_array_new_with_free_func(undo_op_free);
    return a;
}

static UndoOp *undo_action_add(UndoAction *a, gint kind)
{
    UndoOp *op = g_new0(UndoOp, 1);
    op->kind = kind;
    g_ptr_array_add(a->ops, op);
    return op;
}

static void undo_push(UndoAction *a)
{
    undo_stacks_init();
    if (!a || a->ops->len == 0) {
        if (a)
            undo_action_free(a);
        return;
    }
    gint64 jts = fundo_newest_ts();
    gint64 base = g_local_last_ts > jts ? g_local_last_ts : jts;
    gint64 now = g_get_real_time();
    a->ts = now > base ? now : base + 1;
    g_local_last_ts = a->ts;
    g_ptr_array_set_size(g_redo_stack, 0);
    fundo_clear_redo();
    g_ptr_array_add(g_undo_stack, a);
    while (g_undo_stack->len > 64)
        g_ptr_array_remove_index(g_undo_stack, 0);
}

static void record_moves(GPtrArray *moves)
{
    undo_stacks_init();
    if (!moves || moves->len == 0)
        return;
    if (fundo_record_moves(moves, g_local_last_ts))
        g_ptr_array_set_size(g_redo_stack, 0);
}

static gboolean move_path_abs(const gchar *src, const gchar *dest)
{
    if (!src || !dest)
        return FALSE;
    gchar *parent = g_path_get_dirname(dest);
    g_mkdir_with_parents(parent, 0755);
    g_free(parent);
    GFile *s = g_file_new_for_path(src);
    GFile *d = g_file_new_for_path(dest);
    GError *err = NULL;
    gboolean ok = g_file_move(s, d, G_FILE_COPY_NOFOLLOW_SYMLINKS,
        NULL, NULL, NULL, &err);
    if (!ok) {
        if (err) {
            g_error_free(err);
            err = NULL;
        }
        /* fallback for cross-filesystem moves (including directories) */
        ok = copy_recursive(s, d, &err);
        if (err) {
            g_error_free(err);
            err = NULL;
        }
        if (ok)
            delete_recursive(s);
    }
    g_object_unref(s);
    g_object_unref(d);
    return ok;
}

static gboolean copy_recursive(GFile *src, GFile *dest, GError **error)
{
    GError *err = NULL;
    GFileInfo *fi = g_file_query_info(src, "standard::type",
        G_FILE_QUERY_INFO_NONE, NULL, &err);
    if (!fi) {
        if (error && !*error)
            *error = err;
        else if (err)
            g_error_free(err);
        return FALSE;
    }
    gboolean is_dir = g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
    g_object_unref(fi);
    if (!is_dir) {
        gboolean ok = g_file_copy(src, dest, G_FILE_COPY_NONE,
            NULL, NULL, NULL, &err);
        if (!ok) {
            if (error && !*error)
                *error = err;
            else if (err)
                g_error_free(err);
        }
        return ok;
    }
    if (!g_file_make_directory(dest, NULL, &err)) {
        if (error && !*error)
            *error = err;
        else if (err)
            g_error_free(err);
        return FALSE;
    }
    GFileEnumerator *en = g_file_enumerate_children(src,
        "standard::name,standard::type", G_FILE_QUERY_INFO_NONE, NULL, &err);
    if (!en) {
        if (error && !*error)
            *error = err;
        else if (err)
            g_error_free(err);
        return FALSE;
    }
    gboolean ok = TRUE;
    GFileInfo *info = NULL;
    while (ok && (info = g_file_enumerator_next_file(en, NULL, &err))) {
        const gchar *name = g_file_info_get_name(info);
        GFile *csrc = g_file_get_child(src, name);
        GFile *cdest = g_file_get_child(dest, name);
        ok = copy_recursive(csrc, cdest, &err);
        g_object_unref(csrc);
        g_object_unref(cdest);
        g_object_unref(info);
        info = NULL;
    }
    if (!info && err)
        ok = FALSE;
    g_object_unref(en);
    if (!ok) {
        if (error && !*error)
            *error = err;
        else if (err)
            g_error_free(err);
    }
    return ok;
}

static void delete_recursive(GFile *file)
{
    GFileInfo *fi = g_file_query_info(file, "standard::type",
        G_FILE_QUERY_INFO_NONE, NULL, NULL);
    gboolean is_dir = fi && g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
    if (fi)
        g_object_unref(fi);
    if (is_dir) {
        GFileEnumerator *en = g_file_enumerate_children(file, "standard::name",
            G_FILE_QUERY_INFO_NONE, NULL, NULL);
        if (en) {
            GFileInfo *info;
            while ((info = g_file_enumerator_next_file(en, NULL, NULL))) {
                GFile *ch = g_file_get_child(file, g_file_info_get_name(info));
                delete_recursive(ch);
                g_object_unref(ch);
                g_object_unref(info);
            }
            g_object_unref(en);
        }
    }
    g_file_delete(file, NULL, NULL);
}

static gboolean trash_one_file(GFile *file, gchar **orig_path_out,
    gchar **trash_path_out, gchar **info_path_out)
{
    gchar *orig = g_file_get_path(file);
    if (!orig)
        return FALSE;
    gchar *base = g_file_get_basename(file);
    gchar *files_dir = g_build_filename(g_get_user_data_dir(),
        "Trash", "files", NULL);
    gchar *info_dir = g_build_filename(g_get_user_data_dir(),
        "Trash", "info", NULL);
    g_mkdir_with_parents(files_dir, 0700);
    g_mkdir_with_parents(info_dir, 0700);
    gchar *tpath = NULL;
    gchar *ipath = NULL;
    for (gint i = 1; i < 10000; i++) {
        gchar *cand = i == 1 ? g_strdup(base)
                             : g_strdup_printf("%s.%d", base, i);
        gchar *tp = g_build_filename(files_dir, cand, NULL);
        gchar *ip = g_build_filename(info_dir, cand, NULL);
        gchar *ipf = g_strconcat(ip, ".trashinfo", NULL);
        if (!g_file_test(tp, G_FILE_TEST_EXISTS)
            && !g_file_test(ipf, G_FILE_TEST_EXISTS)) {
            tpath = tp;
            ipath = ipf;
            g_free(cand);
            g_free(ip);
            break;
        }
        g_free(cand);
        g_free(tp);
        g_free(ip);
        g_free(ipf);
    }
    g_free(base);
    g_free(files_dir);
    g_free(info_dir);
    if (!tpath || !ipath) {
        g_free(tpath);
        g_free(ipath);
        g_free(orig);
        return FALSE;
    }
    gchar *uri = g_uri_escape_string(orig, "/", TRUE);
    GDateTime *now = g_date_time_new_now_local();
    gchar *date = g_date_time_format(now, "%Y-%m-%dT%H:%M:%S");
    gchar *info = g_strdup_printf("[Trash Info]\nPath=%s\nDeletionDate=%s\n",
        uri, date);
    gboolean wrote = g_file_set_contents(ipath, info, -1, NULL);
    g_free(info);
    g_free(date);
    g_date_time_unref(now);
    g_free(uri);
    if (!wrote || !move_path_abs(orig, tpath)) {
        g_unlink(ipath);
        g_free(tpath);
        g_free(ipath);
        g_free(orig);
        return FALSE;
    }
    *orig_path_out = orig;
    *trash_path_out = tpath;
    *info_path_out = ipath;
    return TRUE;
}

static void reload_all_canvases(void)
{
    if (!g_canvases)
        return;
    for (guint i = 0; i < g_canvases->len; i++) {
        GtkWidget *canvas = g_ptr_array_index(g_canvases, i);
        canvas_reload(canvas);
    }
}

static void icon_theme_changed_cb(GtkIconTheme *icon_theme, gpointer user_data)
{
    (void) icon_theme;
    (void) user_data;
    reload_all_canvases();
}

static gint item_name_compare(gconstpointer a, gconstpointer b)
{
    DItem *ia = *(DItem * const *) a;
    DItem *ib = *(DItem * const *) b;
    const gchar *na = (ia && ia->name) ? ia->name : "";
    const gchar *nb = (ib && ib->name) ? ib->name : "";
    return g_utf8_collate(na, nb);
}

static void canvas_arrange(DCanvas *c)
{
    if (!c || !c->items)
        return;
    gint cw = 0;
    gint ch = 0;
    if (!canvas_has_size(c, &cw, &ch))
        return;
    g_ptr_array_sort(c->items, item_name_compare);
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        it->placed = FALSE;
        it->x = GRID_ORIGIN_X;
        it->y = GRID_ORIGIN_Y;
    }
    canvas_place_pending(c);
    gtk_widget_queue_draw(c->widget);
}

static void arrange_all_canvases(void)
{
    if (!g_canvases)
        return;
    for (guint i = 0; i < g_canvases->len; i++) {
        GtkWidget *canvas = g_ptr_array_index(g_canvases, i);
        canvas_arrange(canvas_data(canvas));
    }
}

/* Re-clamp and (when grid snapping is on) re-snap existing icons after the
 * icon size, grid step or grid switches change. Custom positions are kept
 * relative to the grid instead of being reset or auto-arranged. */
static void resnap_all_canvases(void)
{
    if (!g_canvases)
        return;
    gboolean changed = FALSE;
    for (guint i = 0; i < g_canvases->len; i++) {
        GtkWidget *canvas = g_ptr_array_index(g_canvases, i);
        DCanvas *c = canvas_data(canvas);
        if (!c || !c->items)
            continue;
        gint cw = 0;
        gint ch = 0;
        if (!canvas_has_size(c, &cw, &ch))
            continue;
        for (guint j = 0; j < c->items->len; j++) {
            DItem *it = g_ptr_array_index(c->items, j);
            gint nx = it->x;
            gint ny = it->y;
            clamp_desktop_pos(canvas, &nx, &ny);
            if (g_cfg.grid_enabled && g_cfg.snap_enabled)
                desktop_snap_to_grid(&nx, &ny);
            clamp_desktop_pos(canvas, &nx, &ny);
            if (nx != it->x || ny != it->y) {
                it->x = nx;
                it->y = ny;
                positions_set(it->basename, nx, ny);
                changed = TRUE;
            }
        }
        gtk_widget_queue_draw(canvas);
    }
    if (changed)
        positions_save();
}

static void reset_all_positions(void)
{
    positions_load();
    g_hash_table_remove_all(g_positions);
    g_hash_table_remove_all(g_cached_positions);
    positions_dirty = TRUE;
    positions_save();
    reload_all_canvases();
}

static void handle_desktop_action(void)
{
    gchar *path = desktop_action_path();
    gchar *contents = NULL;
    if (g_file_get_contents(path, &contents, NULL, NULL)) {
        g_strstrip(contents);
        if (g_strcmp0(contents, "arrange") == 0) {
            arrange_all_canvases();
        } else if (g_strcmp0(contents, "reset") == 0) {
            reset_all_positions();
        }
        g_remove(path);
        g_free(contents);
    }
    g_free(path);
}

static gboolean desktop_startup_action_cb(gpointer user_data)
{
    (void) user_data;
    handle_desktop_action();
    return G_SOURCE_REMOVE;
}

static gint64 desktop_config_stamp(void)
{
    gchar *path = desktop_config_path();
    GStatBuf st;
    gint64 stamp = -1;
    if (g_stat(path, &st) == 0) {
        stamp = (gint64) st.st_mtime * 1000000000LL
            + (gint64) st.st_mtim.tv_nsec;
    }
    g_free(path);
    return stamp;
}

static void reload_desktop_config(void)
{
    gint old_icon = g_cfg.icon_size;
    gint old_label = g_cfg.label_size;
    gboolean old_labels = g_cfg.show_labels;
    gboolean old_grid = g_cfg.grid_enabled;
    gboolean old_snap = g_cfg.snap_enabled;
    gint old_grid_w = g_cfg.grid_w;
    gint old_grid_h = g_cfg.grid_h;

    DesktopConfig fresh;
    desktop_config_load(&fresh);
    gboolean metrics = fresh.icon_size != old_icon
        || fresh.label_size != old_label
        || fresh.show_labels != old_labels;
    gboolean grid_changed = fresh.grid_enabled != old_grid
        || fresh.snap_enabled != old_snap
        || fresh.grid_w != old_grid_w
        || fresh.grid_h != old_grid_h;
    desktop_config_clear(&g_cfg);
    g_cfg = fresh;

    if (metrics)
        reload_all_canvases();
    if (metrics || grid_changed)
        resnap_all_canvases();
    else if (g_canvases) {
        for (guint i = 0; i < g_canvases->len; i++) {
            GtkWidget *canvas = g_ptr_array_index(g_canvases, i);
            gtk_widget_queue_draw(canvas);
        }
    }
    handle_desktop_action();
    g_cfg_stamp = desktop_config_stamp();
}

static gboolean desktop_config_idle_cb(gpointer user_data)
{
    (void) user_data;
    g_cfg_reload_scheduled = FALSE;
    reload_desktop_config();
    return G_SOURCE_REMOVE;
}

/* Страховка на случай, если GFileMonitor пропустит событие атомарной
 * перезаписи desktop.conf: раз в секунду сверяем mtime/size файла. */
static gboolean desktop_config_poll_cb(gpointer user_data)
{
    (void) user_data;
    if (desktop_config_stamp() != g_cfg_stamp)
        reload_desktop_config();
    return G_SOURCE_CONTINUE;
}

static void desktop_config_changed_cb(GFileMonitor *monitor, GFile *file,
    GFile *other_file, GFileMonitorEvent evtype, gpointer user_data)
{
    (void) monitor;
    (void) file;
    (void) other_file;
    (void) evtype;
    (void) user_data;
    if (!g_cfg_reload_scheduled) {
        g_cfg_reload_scheduled = TRUE;
        g_timeout_add(120, desktop_config_idle_cb, NULL);
    }
}

static void desktop_config_watch_start(void)
{
    gchar *dir = desktop_config_dir();
    g_mkdir_with_parents(dir, 0755);
    GFile *file = g_file_new_for_path(dir);
    g_cfg_monitor = g_file_monitor_directory(file, G_FILE_MONITOR_NONE, NULL,
        NULL);
    if (g_cfg_monitor)
        g_signal_connect(g_cfg_monitor, "changed",
            G_CALLBACK(desktop_config_changed_cb), NULL);
    g_object_unref(file);
    g_free(dir);
}

static gboolean undo_apply_op(UndoOp *op, gboolean undo)
{
    if (!op)
        return FALSE;
    if (op->kind == 'p') {
        positions_set(op->base, undo ? op->x1 : op->x2,
            undo ? op->y1 : op->y2);
        return TRUE;
    }
    if (op->kind == 'm') {
        gboolean ok;
        if (undo) {
            ok = move_path_abs(op->dest, op->src);
            if (ok) {
                gchar *sd = g_path_get_dirname(op->src);
                gchar *dd = g_path_get_dirname(op->dest);
                if (g_strcmp0(sd, dd) == 0) {
                    gchar *sb = g_path_get_basename(op->src);
                    gchar *db = g_path_get_basename(op->dest);
                    if (g_strcmp0(sb, db) != 0)
                        transfer_position(db, sb);
                    g_free(sb);
                    g_free(db);
                }
                g_free(sd);
                g_free(dd);
            }
        } else {
            ok = move_path_abs(op->src, op->dest);
            if (ok) {
                gchar *sd = g_path_get_dirname(op->src);
                gchar *dd = g_path_get_dirname(op->dest);
                if (g_strcmp0(sd, dd) == 0) {
                    gchar *sb = g_path_get_basename(op->src);
                    gchar *db = g_path_get_basename(op->dest);
                    if (g_strcmp0(sb, db) != 0)
                        transfer_position(sb, db);
                    g_free(sb);
                    g_free(db);
                }
                g_free(sd);
                g_free(dd);
            }
        }
        return ok;
    }
    if (op->kind == 'b') {
        if (undo) {
            if (op->backed)
                return TRUE;
            gchar *cache = g_build_filename(g_get_user_cache_dir(),
                "dicons", "undo", NULL);
            g_mkdir_with_parents(cache, 0700);
            gchar *base = g_path_get_basename(op->dest);
            gchar *bk = g_strdup_printf("%s/%u-%s", cache, g_undo_seq++, base);
            gboolean ok = move_path_abs(op->dest, bk);
            g_free(base);
            g_free(cache);
            if (ok) {
                g_free(op->backup);
                op->backup = bk;
                op->backed = TRUE;
            } else {
                g_free(bk);
            }
            return ok;
        }
        if (!op->backed || !op->backup)
            return FALSE;
        gboolean ok = move_path_abs(op->backup, op->dest);
        if (ok)
            op->backed = FALSE;
        return ok;
    }
    if (op->kind == 't') {
        if (undo) {
            if (!op->dest)
                return FALSE;
            gboolean ok = move_path_abs(op->dest, op->src);
            if (ok && op->backup)
                g_unlink(op->backup);
            return ok;
        }
        if (!op->dest || !op->backup)
            return FALSE;
        gchar *parent = g_path_get_dirname(op->dest);
        g_mkdir_with_parents(parent, 0700);
        g_free(parent);
        parent = g_path_get_dirname(op->backup);
        g_mkdir_with_parents(parent, 0700);
        g_free(parent);
        gchar *uri = g_uri_escape_string(op->src, "/", TRUE);
        GDateTime *now = g_date_time_new_now_local();
        gchar *date = g_date_time_format(now, "%Y-%m-%dT%H:%M:%S");
        gchar *info = g_strdup_printf("[Trash Info]\nPath=%s\nDeletionDate=%s\n",
            uri, date);
        g_file_set_contents(op->backup, info, -1, NULL);
        g_free(info);
        g_free(date);
        g_date_time_unref(now);
        g_free(uri);
        return move_path_abs(op->src, op->dest);
    }
    return FALSE;
}

static void sync_desktop_positions(FundoAction *a, gboolean undo)
{
    if (!a || !a->moves)
        return;
    const gchar *desktop = desktop_dir();
    gboolean changed = FALSE;
    for (guint i = 0; i < a->moves->len; i++) {
        FundoMove *m = g_ptr_array_index(a->moves, i);
        const gchar *oldp = undo ? m->dest : m->src;
        const gchar *newp = undo ? m->src : m->dest;
        if (!oldp || !newp)
            continue;
        gchar *old_dir = g_path_get_dirname(oldp);
        gchar *new_dir = g_path_get_dirname(newp);
        if (g_strcmp0(old_dir, new_dir) == 0
            && g_strcmp0(old_dir, desktop) == 0) {
            gchar *old_base = g_path_get_basename(oldp);
            gchar *new_base = g_path_get_basename(newp);
            if (g_strcmp0(old_base, new_base) != 0) {
                transfer_position(old_base, new_base);
                changed = TRUE;
            }
            g_free(old_base);
            g_free(new_base);
        }
        g_free(old_dir);
        g_free(new_dir);
    }
    if (changed)
        positions_save();
}

static gboolean undo_redo(gboolean undo)
{
    undo_stacks_init();
    gint64 jts = 0;
    guint64 epoch = 0;
    gboolean jhas = fundo_peek(undo, &jts, &epoch);
    if (!undo && g_redo_stack->len > 0) {
        UndoAction *top = g_ptr_array_index(g_redo_stack,
            g_redo_stack->len - 1);
        if (top->epoch != epoch)
            g_ptr_array_set_size(g_redo_stack, 0);
    }
    GPtrArray *from = undo ? g_undo_stack : g_redo_stack;
    gboolean lhas = from->len > 0;
    gint64 lts = 0;
    if (lhas) {
        UndoAction *la = g_ptr_array_index(from, from->len - 1);
        lts = la->ts;
    }
    gboolean use_journal;
    if (undo)
        use_journal = jhas && (!lhas || jts > lts);
    else
        use_journal = jhas && (!lhas || jts < lts);
    if (!jhas && !lhas)
        return FALSE;
    if (use_journal) {
        FundoAction *fa = NULL;
        if (!fundo_perform(undo, &fa)) {
            if (fa)
                fundo_action_free(fa);
            return FALSE;
        }
        sync_desktop_positions(fa, undo);
        if (fa)
            fundo_action_free(fa);
        reload_all_canvases();
        return TRUE;
    }
    GPtrArray *to = undo ? g_redo_stack : g_undo_stack;
    UndoAction *a = g_ptr_array_steal_index(from, from->len - 1);
    gboolean all_ok = TRUE;
    if (undo) {
        for (gint i = (gint) a->ops->len - 1; i >= 0; i--) {
            UndoOp *op = g_ptr_array_index(a->ops, (guint) i);
            if (!undo_apply_op(op, TRUE))
                all_ok = FALSE;
        }
    } else {
        for (guint i = 0; i < a->ops->len; i++) {
            UndoOp *op = g_ptr_array_index(a->ops, i);
            if (!undo_apply_op(op, FALSE))
                all_ok = FALSE;
        }
    }
    positions_save();
    reload_all_canvases();
    if (all_ok) {
        if (undo)
            a->epoch = epoch;
        g_ptr_array_add(to, a);
    } else {
        undo_action_free(a);
    }
    return TRUE;
}

static gboolean canvas_undo(GtkWidget *widget)
{
    (void) widget;
    return undo_redo(TRUE);
}

static gboolean canvas_redo(GtkWidget *widget)
{
    (void) widget;
    return undo_redo(FALSE);
}

/* --- selection ------------------------------------------------------------ */

static GList *selected_files(GtkWidget *widget)
{
    DCanvas *c = canvas_data(widget);
    GList *files = NULL;
    if (!c)
        return NULL;
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (it->selected)
            files = g_list_append(files, g_object_ref(it->file));
    }
    return files;
}

static GFile *first_selected_file(GtkWidget *widget)
{
    DCanvas *c = canvas_data(widget);
    if (!c)
        return NULL;
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (it->selected)
            return g_object_ref(it->file);
    }
    return NULL;
}

static gboolean canvas_has_selection(DCanvas *c)
{
    if (!c || !c->items)
        return FALSE;
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (it->selected)
            return TRUE;
    }
    return FALSE;
}

static void canvas_unselect_all(DCanvas *c)
{
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        it->selected = FALSE;
    }
}

static void canvas_select_only(DCanvas *c, DItem *it)
{
    canvas_unselect_all(c);
    if (it)
        it->selected = TRUE;
}

static void select_file_in_view(GtkWidget *widget, GFile *file)
{
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;
    canvas_unselect_all(c);
    DItem *it = item_by_file(c, file);
    if (it)
        it->selected = TRUE;
    gtk_widget_queue_draw(widget);
}

/* --- launching files ------------------------------------------------------ */

static void json_append_escaped(GString *out, const gchar *value)
{
    g_string_append_c(out, '"');
    for (const unsigned char *p = (const unsigned char *) (value ? value : "");
            *p; p++) {
        switch (*p) {
        case '"':
            g_string_append(out, "\\\"");
            break;
        case '\\':
            g_string_append(out, "\\\\");
            break;
        case '\n':
            g_string_append(out, "\\n");
            break;
        case '\r':
            g_string_append(out, "\\r");
            break;
        case '\t':
            g_string_append(out, "\\t");
            break;
        default:
            if (*p < 0x20)
                g_string_append_printf(out, "\\u%04x", *p);
            else
                g_string_append_c(out, (gchar) *p);
            break;
        }
    }
    g_string_append_c(out, '"');
}

/* Запускает команду через Niri IPC Action::Spawn: Niri выдаёт ей activation
 * token и открывает новое окно на текущем (сфокусированном) рабочем столе. */
static gboolean niri_spawn_command(const gchar *const *argv)
{
    const gchar *sock_path = g_getenv("NIRI_SOCKET");
    if (!sock_path || !*sock_path || !argv || !argv[0])
        return FALSE;
    GString *request = g_string_new("{\"Action\":{\"Spawn\":{\"command\":[");
    for (guint i = 0; argv[i]; i++) {
        if (i > 0)
            g_string_append_c(request, ',');
        json_append_escaped(request, argv[i]);
    }
    g_string_append(request, "]}}}\n");

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        g_string_free(request, TRUE);
        return FALSE;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        g_string_free(request, TRUE);
        return FALSE;
    }
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sock_path, strlen(sock_path) + 1);
    gboolean ok = connect(fd, (struct sockaddr *) &addr, sizeof(addr)) == 0;
    if (ok) {
        const gchar *p = request->str;
        gsize left = request->len;
        while (left > 0) {
            ssize_t n = send(fd, p, left, MSG_NOSIGNAL);
            if (n < 0) {
                if (errno == EINTR)
                    continue;
                ok = FALSE;
                break;
            }
            p += n;
            left -= (gsize) n;
        }
    }
    if (ok) {
        struct timeval tv = { 1, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        char reply[512];
        ssize_t n;
        do {
            n = recv(fd, reply, sizeof(reply), 0);
        } while (n < 0 && errno == EINTR);
        if (n < 0)
            ok = FALSE;
    }
    close(fd);
    g_string_free(request, TRUE);
    return ok;
}

static void spawn_pcmanfm_path(const gchar *path)
{
    const gchar *target = (path && *path) ? path : desktop_dir();
    const gchar *niri_cmd[] = { FILE_MANAGER_BIN, "-n", target, NULL };
    if (niri_spawn_command(niri_cmd))
        return;
    gchar *argv[] = {
        (gchar *) FILE_MANAGER_BIN, (gchar *) "-n", (gchar *) target, NULL
    };
    g_spawn_async(desktop_dir(), argv, NULL, G_SPAWN_SEARCH_PATH,
        NULL, NULL, NULL, NULL);
}

static void launch_default_or_app_for_file(GFile *desktop_file)
{
    GAppInfo *app = NULL;
    GKeyFile *keyfile = g_key_file_new();
    gchar *path = g_file_get_path(desktop_file);

    if (path && g_file_test(path, G_FILE_TEST_IS_REGULAR)
        && g_key_file_load_from_file(keyfile, path, G_KEY_FILE_NONE, NULL)) {
        app = (GAppInfo *) g_desktop_app_info_new_from_keyfile(keyfile);
        if (app) {
            GAppLaunchContext *ctx = g_app_launch_context_new();
            g_app_info_launch(app, NULL, ctx, NULL);
            g_clear_object(&ctx);
            g_object_unref(app);
            g_free(path);
            g_key_file_free(keyfile);
            return;
        }
    }
    if (path && g_file_test(path, G_FILE_TEST_IS_DIR)) {
        spawn_pcmanfm_path(path);
        g_free(path);
        g_key_file_free(keyfile);
        return;
    }
    gchar *uri = g_file_get_uri(desktop_file);
    g_app_info_launch_default_for_uri(uri, NULL, NULL);
    g_free(uri);
    g_free(path);
    g_key_file_free(keyfile);
}

/* --- drag & drop on the canvas -------------------------------------------- */

static void canvas_cancel_drag(GtkWidget *widget)
{
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;
    if (c->gtk_dragging)
        return;
    c->press_active = FALSE;
    c->dragging = FALSE;
    c->press_item = NULL;
    c->rub_active = FALSE;
    g_array_set_size(c->drag_start, 0);
    if (c->rub_init)
        g_array_set_size(c->rub_init, 0);
    if (c->drag_uris) {
        g_strfreev(c->drag_uris);
        c->drag_uris = NULL;
    }
    drag_cursor_set(widget, NULL);
    gtk_widget_queue_draw(widget);
}

static void drag_begin_cb(GtkWidget *widget, GdkDragContext *context,
    gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c || !c->drag_start || c->drag_start->len == 0) {
        gtk_drag_set_icon_default(context);
        return;
    }
    DItem *drag_item = c->press_item;
    if (!drag_item || !drag_item->pixbuf) {
        DragStart *ds = &g_array_index(c->drag_start, DragStart, 0);
        drag_item = ds->item;
    }
    if (drag_item && drag_item->pixbuf)
        gtk_drag_set_icon_pixbuf(context, drag_item->pixbuf, 16, 16);
    else
        gtk_drag_set_icon_default(context);
}

static void drag_data_get_cb(GtkWidget *widget, GdkDragContext *context,
    GtkSelectionData *data, guint info, guint time, gpointer user_data)
{
    (void) context;
    (void) time;
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c || !c->drag_uris)
        return;
    if (info == 0) {
        gtk_selection_data_set_uris(data, c->drag_uris);
        return;
    }
    GString *text = g_string_new(NULL);
    for (gchar **uri = c->drag_uris; *uri; uri++) {
        gchar *path = g_filename_from_uri(*uri, NULL, NULL);
        if (path) {
            g_string_append(text, path);
            g_free(path);
        } else {
            g_string_append(text, *uri);
        }
        g_string_append_c(text, '\n');
    }
    gtk_selection_data_set_text(data, text->str, (gint) text->len);
    g_string_free(text, TRUE);
}

static void drag_end_cb(GtkWidget *widget, GdkDragContext *context,
    gpointer user_data)
{
    (void) context;
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;
    c->gtk_dragging = FALSE;
    c->press_active = FALSE;
    c->dragging = FALSE;
    c->press_item = NULL;
    c->rub_active = FALSE;
    g_array_set_size(c->drag_start, 0);
    if (c->rub_init)
        g_array_set_size(c->rub_init, 0);
    if (c->drag_uris) {
        g_strfreev(c->drag_uris);
        c->drag_uris = NULL;
    }
    drag_cursor_set(widget, NULL);
    gtk_widget_queue_draw(widget);
}

static gboolean canvas_start_drag(GtkWidget *widget, GdkEvent *event,
    gint x, gint y)
{
    DCanvas *c = canvas_data(widget);
    if (!c || c->drag_start->len == 0)
        return FALSE;

    GPtrArray *uris = g_ptr_array_new_with_free_func(g_free);
    for (guint i = 0; i < c->drag_start->len; i++) {
        DragStart *ds = &g_array_index(c->drag_start, DragStart, i);
        if (ds->item && ds->item->file)
            g_ptr_array_add(uris, g_file_get_uri(ds->item->file));
    }
    if (uris->len == 0) {
        g_ptr_array_free(uris, TRUE);
        return FALSE;
    }
    g_ptr_array_add(uris, NULL);
    if (c->drag_uris)
        g_strfreev(c->drag_uris);
    c->drag_uris = (gchar **) g_ptr_array_free(uris, FALSE);

    c->gtk_dragging = TRUE;
    c->dragging = TRUE;
    c->cur_x = x;
    c->cur_y = y;

    GtkTargetList *list = gtk_target_list_new(drag_targets,
        G_N_ELEMENTS(drag_targets));
    GdkDragContext *context = gtk_drag_begin_with_coordinates(widget, list,
        GDK_ACTION_COPY | GDK_ACTION_MOVE, 1, event, x, y);
    gtk_target_list_unref(list);
    if (!context) {
        c->gtk_dragging = FALSE;
        c->dragging = FALSE;
        c->press_active = FALSE;
        g_array_set_size(c->drag_start, 0);
        g_strfreev(c->drag_uris);
        c->drag_uris = NULL;
        drag_cursor_set(widget, NULL);
        return FALSE;
    }
    return TRUE;
}

static void rubberband_update(DCanvas *c)
{
    gint rx1 = MIN(c->rub_x1, c->rub_x2);
    gint ry1 = MIN(c->rub_y1, c->rub_y2);
    gint rx2 = MAX(c->rub_x1, c->rub_x2);
    gint ry2 = MAX(c->rub_y1, c->rub_y2);
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        gboolean in = it->x < rx2 && it->x + it->w > rx1
            && it->y < ry2 && it->y + it->h > ry1;
        it->selected = in;
    }
    if (c->rub_ctrl && c->rub_init) {
        for (guint i = 0; i < c->rub_init->len; i++) {
            DItem *it = g_array_index(c->rub_init, DItem *, i);
            it->selected = TRUE;
        }
    }
}

static gboolean canvas_draw_cb(GtkWidget *widget, cairo_t *cr,
    gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return FALSE;

    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 0, 0, 0, 0);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

    DItem *drop_dir = c->dragging
        ? canvas_drop_dir_at(c, c->cur_x, c->cur_y) : NULL;

    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (drop_dir == it) {
            cairo_set_source_rgba(cr, 1, 1, 1, 0.30);
            cairo_rectangle(cr, it->x + 1.5, it->y + 1.5,
                it->w - 3.0, it->h - 3.0);
            cairo_fill_preserve(cr);
            cairo_set_source_rgb(cr, 0xaa / 255.0, 0.0, 0.0);
            cairo_set_line_width(cr, 2.0);
            cairo_stroke(cr);
        }
        if (it->pixbuf) {
            gint pw = gdk_pixbuf_get_width(it->pixbuf);
            gint ph = gdk_pixbuf_get_height(it->pixbuf);
            gint px = it->x + (it->w - pw) / 2;
            gint py = it->y + ITEM_TOP + (g_cfg.icon_size - ph) / 2;
            gdk_cairo_set_source_pixbuf(cr, it->pixbuf, px, py);
            cairo_paint(cr);
        }
        if (it->layout && g_cfg.show_labels && !it->selected) {
            pango_cairo_update_layout(cr, it->layout);
            gint tx = it->x + (it->w - (item_width() - 8)) / 2;
            gint ty = it->y + ITEM_TOP + g_cfg.icon_size + ITEM_GAP;
            cairo_set_source_rgb(cr, 1, 1, 1);
            cairo_move_to(cr, tx, ty);
            pango_cairo_show_layout(cr, it->layout);
        }
    }
    /* Выбранные иконки рисуем поверх соседей: полное имя раскрывается
     * вниз без обрезки, вместе с пунктирной рамкой выделения. */
    for (guint i = 0; i < c->items->len; i++) {
        DItem *it = g_ptr_array_index(c->items, i);
        if (!it->selected)
            continue;
        gint h = item_visual_height(it);
        if (it->layout_full && g_cfg.show_labels) {
            PangoLayout *lay = it->layout_full;
            pango_cairo_update_layout(cr, lay);
            gint tx = it->x + (it->w - (item_width() - 8)) / 2;
            gint ty = it->y + ITEM_TOP + g_cfg.icon_size + ITEM_GAP;
            cairo_set_source_rgb(cr, 1, 1, 1);
            cairo_move_to(cr, tx, ty);
            pango_cairo_show_layout(cr, lay);
        }
        cairo_save(cr);
        cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
        cairo_set_line_width(cr, 1.0);
        const gdouble sdash[] = { 4.0, 4.0 };
        cairo_set_dash(cr, sdash, 2, 0);
        cairo_rectangle(cr, it->x + 1.5, it->y + 1.5,
            it->w - 3.0, h - 3.0);
        cairo_stroke(cr);
        cairo_restore(cr);
    }
    if (c->rub_active) {
        gint rx = MIN(c->rub_x1, c->rub_x2);
        gint ry = MIN(c->rub_y1, c->rub_y2);
        gint rw = ABS(c->rub_x2 - c->rub_x1);
        gint rh = ABS(c->rub_y2 - c->rub_y1);
        cairo_save(cr);
        cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
        cairo_set_line_width(cr, 1.0);
        const gdouble rdash[] = { 4.0, 4.0 };
        cairo_set_dash(cr, rdash, 2, 0);
        cairo_rectangle(cr, rx + 0.5, ry + 0.5, rw, rh);
        cairo_stroke(cr);
        cairo_restore(cr);
    }
    return FALSE;
}

static gboolean canvas_button_press_cb(GtkWidget *widget,
    GdkEventButton *event, gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return FALSE;

    if (g_object_get_data(G_OBJECT(widget), "renaming-file"))
        finish_inline_rename(widget, TRUE);
    GtkWidget *menu_box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(widget), "menu-box"));
    if (menu_box && gtk_widget_get_visible(menu_box))
        gtk_widget_hide(menu_box);

    gtk_widget_grab_focus(widget);

    if (event->type == GDK_2BUTTON_PRESS) {
        if (event->button == 1) {
            DItem *it = canvas_item_at(c, (gint) event->x, (gint) event->y);
            canvas_cancel_drag(widget);
            if (it)
                launch_default_or_app_for_file(it->file);
        }
        return TRUE;
    }
    if (event->type != GDK_BUTTON_PRESS)
        return FALSE;

    gint x = (gint) event->x;
    gint y = (gint) event->y;
    DItem *it = canvas_item_at(c, x, y);
    gboolean ctrl = (event->state & GDK_CONTROL_MASK) != 0;

    if (event->button == 1) {
        canvas_cancel_drag(widget);
        if (it) {
            if (ctrl) {
                it->selected = !it->selected;
            } else if (!it->selected) {
                canvas_select_only(c, it);
            }
            if (!it->selected) {
                gtk_widget_queue_draw(widget);
                return TRUE;
            }
            /* Сразу перерисовать: у выбранной иконки подпись раскрывается
             * полностью, не дожидаясь отпускания кнопки. */
            gtk_widget_queue_draw(widget);
            canvas_raise_item(c, it);
            c->press_active = TRUE;
            c->dragging = FALSE;
            c->press_ctrl = ctrl;
            c->press_item = it;
            c->press_x = x;
            c->press_y = y;
            c->cur_x = x;
            c->cur_y = y;
            c->drag_off_x = x - it->x;
            c->drag_off_y = y - it->y;
            g_array_set_size(c->drag_start, 0);
            for (guint i = 0; i < c->items->len; i++) {
                DItem *sel = g_ptr_array_index(c->items, i);
                if (sel->selected) {
                    DragStart ds = { sel, sel->x, sel->y };
                    g_array_append_val(c->drag_start, ds);
                }
            }
        } else {
            if (!ctrl)
                canvas_unselect_all(c);
            c->rub_active = TRUE;
            c->rub_ctrl = ctrl;
            c->rub_x1 = x;
            c->rub_y1 = y;
            c->rub_x2 = x;
            c->rub_y2 = y;
            g_array_set_size(c->rub_init, 0);
            if (ctrl) {
                for (guint i = 0; i < c->items->len; i++) {
                    DItem *sel = g_ptr_array_index(c->items, i);
                    if (sel->selected)
                        g_array_append_val(c->rub_init, sel);
                }
            }
            gtk_widget_queue_draw(widget);
        }
        return TRUE;
    }
    if (event->button == 3) {
        canvas_cancel_drag(widget);
        if (it) {
            if (!it->selected) {
                canvas_select_only(c, it);
                gtk_widget_queue_draw(widget);
            }
            show_desktop_menu(widget, TRUE, x, y);
        } else if (canvas_has_selection(c)) {
            /* ПКМ по пустому месту при выделенном файле: меню действий с
             * выделенными файлами, а не меню рабочего стола. */
            c->menu_x = x;
            c->menu_y = y;
            c->have_menu_pos = TRUE;
            gtk_widget_queue_draw(widget);
            show_desktop_menu(widget, TRUE, x, y);
        } else {
            canvas_unselect_all(c);
            c->menu_x = x;
            c->menu_y = y;
            c->have_menu_pos = TRUE;
            gtk_widget_queue_draw(widget);
            show_desktop_menu(widget, FALSE, x, y);
        }
        return TRUE;
    }
    return FALSE;
}

static gboolean canvas_motion_cb(GtkWidget *widget, GdkEventMotion *event,
    gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return FALSE;
    gint x = (gint) event->x;
    gint y = (gint) event->y;
    c->cur_x = x;
    c->cur_y = y;
    if (c->rub_active) {
        c->rub_x2 = x;
        c->rub_y2 = y;
        rubberband_update(c);
        gtk_widget_queue_draw(widget);
        return TRUE;
    }
    if (!c->press_active)
        return FALSE;
    gint dx = x - c->press_x;
    gint dy = y - c->press_y;
    if (dx * dx + dy * dy < 25)
        return FALSE;
    c->press_active = FALSE;
    c->cur_x = x;
    c->cur_y = y;
    if (!canvas_start_drag(widget, (GdkEvent *) event, x, y)) {
        c->dragging = FALSE;
        g_array_set_size(c->drag_start, 0);
        drag_cursor_set(widget, NULL);
        gtk_widget_queue_draw(widget);
        return TRUE;
    }
    gtk_widget_queue_draw(widget);
    return TRUE;
}

static gboolean canvas_button_release_cb(GtkWidget *widget,
    GdkEventButton *event, gpointer user_data)
{
    (void) user_data;
    if (event->button != 1)
        return FALSE;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return FALSE;
    if (c->rub_active) {
        c->rub_active = FALSE;
        g_array_set_size(c->rub_init, 0);
        gtk_widget_queue_draw(widget);
        return TRUE;
    }
    if (!c->press_active)
        return FALSE;
    DItem *press_item = c->press_item;
    gboolean ctrl = c->press_ctrl;

    c->press_active = FALSE;
    c->dragging = FALSE;
    c->press_item = NULL;
    drag_cursor_set(widget, NULL);
    if (press_item && !ctrl)
        canvas_select_only(c, press_item);
    g_array_set_size(c->drag_start, 0);
    gtk_widget_queue_draw(widget);
    return TRUE;
}

static gboolean canvas_grab_broken_cb(GtkWidget *widget,
    GdkEventGrabBroken *event, gpointer user_data)
{
    (void) event;
    (void) user_data;
    canvas_cancel_drag(widget);
    return FALSE;
}

static gboolean canvas_key_press_cb(GtkWidget *widget, GdkEventKey *event,
    gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return FALSE;
    guint key = gdk_keyval_to_lower(event->keyval);
    guint state = event->state & gtk_accelerator_get_default_mod_mask();
    gboolean ctrl = (state & GDK_CONTROL_MASK) != 0;
    gboolean shift = (state & GDK_SHIFT_MASK) != 0;

    if (event->keyval == GDK_KEY_Escape) {
        if (c->press_active || c->rub_active)
            canvas_cancel_drag(widget);
        hide_desktop_menu(widget);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_c) {
        copy_or_cut(widget, FALSE);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_x) {
        copy_or_cut(widget, TRUE);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_v) {
        c->menu_x = c->cur_x;
        c->menu_y = c->cur_y;
        c->have_menu_pos = TRUE;
        paste_from_clipboard(widget);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_a) {
        for (guint i = 0; i < c->items->len; i++) {
            DItem *it = g_ptr_array_index(c->items, i);
            it->selected = TRUE;
        }
        gtk_widget_queue_draw(widget);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_z) {
        if (shift)
            canvas_redo(widget);
        else
            canvas_undo(widget);
        return TRUE;
    }
    if (ctrl && key == GDK_KEY_y) {
        canvas_redo(widget);
        return TRUE;
    }
    if (event->keyval == GDK_KEY_Delete || event->keyval == GDK_KEY_KP_Delete) {
        if (shift)
            delete_selected(widget);
        else
            trash_selected(widget);
        return TRUE;
    }
    if (event->keyval == GDK_KEY_F2) {
        GFile *file = first_selected_file(widget);
        if (file) {
            start_inline_rename(widget, file);
            g_object_unref(file);
        }
        return TRUE;
    }
    if (event->keyval == GDK_KEY_Return || event->keyval == GDK_KEY_KP_Enter) {
        GFile *file = first_selected_file(widget);
        if (file) {
            launch_default_or_app_for_file(file);
            g_object_unref(file);
        }
        return TRUE;
    }
    return FALSE;
}

static gboolean canvas_size_allocate_cb(GtkWidget *widget,
    GdkRectangle *allocation, gpointer user_data)
{
    (void) allocation;
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (c) {
        canvas_place_pending(c);
        gtk_widget_queue_draw(widget);
    }
    return FALSE;
}

/* --- helper dialogs and unique names -------------------------------------- */

static void show_error(GtkWidget *parent, const gchar *primary,
    const gchar *secondary)
{
    (void) parent;
    GtkWidget *d = gtk_message_dialog_new(
        NULL,
        GTK_DIALOG_MODAL,
        GTK_MESSAGE_ERROR, GTK_BUTTONS_OK, "%s", primary);
    if (secondary)
        gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(d), "%s", secondary);
    gtk_dialog_run(GTK_DIALOG(d));
    gtk_widget_destroy(d);
}

static gboolean confirm_dialog(GtkWidget *parent, const gchar *text)
{
    (void) parent;
    GtkWidget *d = gtk_message_dialog_new(
        NULL,
        GTK_DIALOG_MODAL,
        GTK_MESSAGE_QUESTION, GTK_BUTTONS_YES_NO, "%s", text);
    gint r = gtk_dialog_run(GTK_DIALOG(d));
    gtk_widget_destroy(d);
    return r == GTK_RESPONSE_YES;
}

static gchar *unique_name(const gchar *base, const gchar *ext)
{
    gchar *candidate = g_strdup_printf("%s%s", base, ext);
    gchar *path = g_build_filename(desktop_dir(), candidate, NULL);
    for (int i = 2; g_file_test(path, G_FILE_TEST_EXISTS) && i < 10000; i++) {
        g_free(candidate);
        g_free(path);
        candidate = g_strdup_printf("%s (%d)%s", base, i, ext);
        path = g_build_filename(desktop_dir(), candidate, NULL);
    }
    g_free(path);
    return candidate;
}

static gchar *unique_dest_in_dir(const gchar *dir, const gchar *name)
{
    gchar *path = g_build_filename(dir, name, NULL);
    if (!g_file_test(path, G_FILE_TEST_EXISTS))
        return path;
    const gchar *dot = strrchr(name, '.');
    gchar *base;
    gchar *ext;
    if (dot && dot != name) {
        base = g_strndup(name, (gsize) (dot - name));
        ext = g_strdup(dot);
    } else {
        base = g_strdup(name);
        ext = g_strdup("");
    }
    for (int i = 2; i < 10000; i++) {
        g_free(path);
        gchar *cand = g_strdup_printf("%s (%d)%s", base, i, ext);
        path = g_build_filename(dir, cand, NULL);
        g_free(cand);
        if (!g_file_test(path, G_FILE_TEST_EXISTS))
            break;
    }
    g_free(base);
    g_free(ext);
    return path;
}

static gchar *unique_dest_path(const gchar *name)
{
    return unique_dest_in_dir(desktop_dir(), name);
}

static void move_files_into_dir(GtkWidget *widget, GList *files,
    GFile *dest_dir)
{
    gchar *dest_path_dir = g_file_get_path(dest_dir);
    if (!dest_path_dir)
        return;

    gboolean any = FALSE;
    gchar *error_msg = NULL;
    GPtrArray *moves = g_ptr_array_new_with_free_func(fundo_move_free);

    for (GList *l = files; l; l = l->next) {
        GFile *src = G_FILE(l->data);
        if (g_file_has_prefix(dest_dir, src))
            continue;
        gchar *src_path = g_file_get_path(src);
        gchar *src_parent = src_path ? g_path_get_dirname(src_path) : NULL;
        if (src_parent && g_strcmp0(src_parent, dest_path_dir) == 0) {
            g_free(src_parent);
            g_free(src_path);
            continue;
        }
        gchar *base = g_file_get_basename(src);
        gchar *uniq = unique_dest_in_dir(dest_path_dir, base);
        GFile *dest = g_file_new_for_path(uniq);
        GError *err = NULL;
        if (!g_file_move(src, dest, G_FILE_COPY_NOFOLLOW_SYMLINKS,
                NULL, NULL, NULL, &err)) {
            if (!error_msg)
                error_msg = g_strdup(err ? err->message : "Move failed");
        } else {
            any = TRUE;
            g_ptr_array_add(moves, fundo_move_new(src_path, uniq));
        }
        if (err)
            g_error_free(err);
        g_object_unref(dest);
        g_free(uniq);
        g_free(base);
        g_free(src_parent);
        g_free(src_path);
    }
    g_free(dest_path_dir);
    if (any) {
        record_moves(moves);
        canvas_reload(widget);
    }
    g_ptr_array_free(moves, TRUE);
    if (error_msg) {
        show_error(widget, "Failed to move file", error_msg);
        g_free(error_msg);
    }
}

/* --- internal drop of desktop icons (same canvas) ------------------------- */

static void canvas_internal_drop(GtkWidget *widget, gint x, gint y)
{
    DCanvas *c = canvas_data(widget);
    if (!c || !c->drag_start || c->drag_start->len == 0)
        return;

    DItem *drop_dir = canvas_drop_dir_at(c, x, y);
    if (drop_dir) {
        GList *files = NULL;
        for (guint i = 0; i < c->drag_start->len; i++) {
            DragStart *ds = &g_array_index(c->drag_start, DragStart, i);
            if (ds->item == drop_dir)
                continue;
            files = g_list_prepend(files, g_object_ref(ds->item->file));
        }
        GFile *dest = g_object_ref(drop_dir->file);
        g_array_set_size(c->drag_start, 0);
        if (files)
            move_files_into_dir(widget, files, dest);
        g_object_unref(dest);
        g_list_free_full(files, g_object_unref);
        return;
    }

    gint cw = gtk_widget_get_allocated_width(widget);
    gint ch = gtk_widget_get_allocated_height(widget);
    gint dx = x - c->press_x;
    gint dy = y - c->press_y;
    if (g_cfg.grid_enabled && g_cfg.snap_enabled) {
        DItem *primary = c->press_item;
        if (primary) {
            for (guint i = 0; i < c->drag_start->len; i++) {
                DragStart *pds = &g_array_index(c->drag_start, DragStart, i);
                if (pds->item == primary) {
                    gint tx = pds->x + dx;
                    gint ty = pds->y + dy;
                    desktop_snap_to_grid(&tx, &ty);
                    dx = tx - pds->x;
                    dy = ty - pds->y;
                    break;
                }
            }
        }
    }
    UndoAction *act = undo_action_new();
    for (guint i = 0; i < c->drag_start->len; i++) {
        DragStart *ds = &g_array_index(c->drag_start, DragStart, i);
        DItem *it = ds->item;
        gint nx = ds->x + dx;
        gint ny = ds->y + dy;
        if (cw > it->w) {
            if (nx > cw - it->w)
                nx = cw - it->w;
        } else {
            nx = 0;
        }
        if (ch > it->h) {
            if (ny > ch - it->h)
                ny = ch - it->h;
        } else {
            ny = 0;
        }
        if (nx < 0)
            nx = 0;
        if (ny < 0)
            ny = 0;
        it->x = nx;
        it->y = ny;
        positions_set(it->basename, nx, ny);
        if (nx != ds->x || ny != ds->y) {
            UndoOp *op = undo_action_add(act, 'p');
            op->base = g_strdup(it->basename);
            op->x1 = ds->x;
            op->y1 = ds->y;
            op->x2 = nx;
            op->y2 = ny;
        }
    }
    positions_save();
    if (act->ops->len)
        undo_push(act);
    else
        undo_action_free(act);
    g_array_set_size(c->drag_start, 0);
    c->cur_x = -1;
    c->cur_y = -1;
    gtk_widget_queue_draw(widget);
}

/* --- external drop (PCManFM etc. -> desktop / folder) --------------------- */

static void drop_data_cb(GtkWidget *widget, GdkDragContext *context, gint x,
    gint y, GtkSelectionData *data, guint info, guint time, gpointer user_data)
{
    (void) info;
    (void) user_data;
    DCanvas *c = canvas_data(widget);

    gpointer saved_x = g_object_get_data(G_OBJECT(widget), "drop-x");
    gpointer saved_y = g_object_get_data(G_OBJECT(widget), "drop-y");
    if (saved_x && saved_y) {
        x = GPOINTER_TO_INT(saved_x) - 1;
        y = GPOINTER_TO_INT(saved_y) - 1;
    }
    g_object_set_data(G_OBJECT(widget), "drop-x", NULL);
    g_object_set_data(G_OBJECT(widget), "drop-y", NULL);

    if (c && c->gtk_dragging) {
        canvas_internal_drop(widget, x, y);
        gtk_drag_finish(context, TRUE, FALSE, time);
        return;
    }
    GtkWidget *source = gtk_drag_get_source_widget(context);
    if (source && g_object_get_data(G_OBJECT(source), "canvas")) {
        gtk_drag_finish(context, TRUE, FALSE, time);
        return;
    }

    DItem *target = c ? canvas_item_at(c, x, y) : NULL;
    gboolean into_dir = target && target->is_dir;
    GFile *dest_dir = into_dir
        ? g_object_ref(target->file)
        : g_file_new_for_path(desktop_dir());
    GdkDragAction action = gdk_drag_context_get_selected_action(context);
    if (action != GDK_ACTION_MOVE)
        action = GDK_ACTION_COPY;
    gchar *dest_path_dir = g_file_get_path(dest_dir);
    gchar **uris = gtk_selection_data_get_uris(data);
    gchar *error_msg = NULL;
    gboolean pos_changed = FALSE;

    gint cw = gtk_widget_get_allocated_width(widget);
    gint ch = gtk_widget_get_allocated_height(widget);
    gint drop_index = 0;
    UndoAction *act = undo_action_new();
    GPtrArray *moves = g_ptr_array_new_with_free_func(fundo_move_free);

    if (uris && dest_path_dir) {
        for (gchar **uri = uris; *uri; uri++) {
            GFile *src = g_file_new_for_uri(*uri);
            gchar *src_path = g_file_get_path(src);
            gchar *src_parent = src_path ? g_path_get_dirname(src_path) : NULL;
            if (action == GDK_ACTION_MOVE && src_parent
                && g_strcmp0(src_parent, dest_path_dir) == 0) {
                g_free(src_parent);
                g_free(src_path);
                g_object_unref(src);
                continue;
            }
            gchar *base = g_file_get_basename(src);
            gchar *uniq = unique_dest_in_dir(dest_path_dir, base);
            GFile *dest = g_file_new_for_path(uniq);
            GError *err = NULL;
            gboolean ok = FALSE;
            if (action == GDK_ACTION_MOVE) {
                ok = g_file_move(src, dest, G_FILE_COPY_NOFOLLOW_SYMLINKS,
                    NULL, NULL, NULL, &err);
                if (!ok && !error_msg)
                    error_msg = g_strdup(err ? err->message : "Move failed");
            } else {
                ok = copy_recursive(src, dest, &err);
                if (!ok && !error_msg)
                    error_msg = g_strdup(err ? err->message : "Copy failed");
            }
            if (ok) {
                if (action == GDK_ACTION_MOVE) {
                    g_ptr_array_add(moves, fundo_move_new(src_path, uniq));
                } else {
                    UndoOp *op = undo_action_add(act, 'b');
                    op->src = g_strdup(src_path);
                    op->dest = g_strdup(uniq);
                }
                gchar *dbase = g_file_get_basename(dest);
                if (!into_dir) {
                    gint iw = item_width();
                    gint bx = x - iw / 2 + drop_index * 24;
                    gint by = y - 16 + drop_index * 24;
                    if (cw > iw) {
                        if (bx > cw - iw)
                            bx = cw - iw;
                    } else {
                        bx = 0;
                    }
                    gint max_y = ch > 90 ? ch - 90 : 0;
                    if (by > max_y)
                        by = max_y;
                    if (bx < 0)
                        bx = 0;
                    if (by < 0)
                        by = 0;
                    if (g_cfg.grid_enabled && g_cfg.snap_enabled) {
                        gint gx = bx;
                        gint gy = by;
                        desktop_snap_to_grid(&gx, &gy);
                        clamp_desktop_pos(widget, &gx, &gy);
                        bx = gx;
                        by = gy;
                    }
                    positions_set(dbase, bx, by);
                    pos_changed = TRUE;
                    drop_index++;
                }
                g_free(dbase);
            }
            if (err)
                g_error_free(err);
            g_object_unref(dest);
            g_free(uniq);
            g_free(base);
            g_free(src_parent);
            g_free(src_path);
            g_object_unref(src);
        }
    }
    if (uris)
        g_strfreev(uris);
    g_free(dest_path_dir);
    if (pos_changed)
        positions_save();
    record_moves(moves);
    g_ptr_array_free(moves, TRUE);
    undo_push(act);
    canvas_reload(widget);
    g_object_unref(dest_dir);
    gtk_drag_finish(context, TRUE, action == GDK_ACTION_MOVE, time);
    if (error_msg) {
        show_error(widget, "File operation failed", error_msg);
        g_free(error_msg);
    }
}

static gboolean drag_motion_cb(GtkWidget *widget, GdkDragContext *context,
    gint x, gint y, guint time, gpointer user_data)
{
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (c && c->gtk_dragging) {
        c->cur_x = x;
        c->cur_y = y;
        gtk_widget_queue_draw(widget);
        gdk_drag_status(context, GDK_ACTION_MOVE, time);
        return TRUE;
    }
    GdkDragAction action = gdk_drag_context_get_suggested_action(context);
    if (action != GDK_ACTION_MOVE && action != GDK_ACTION_COPY)
        action = GDK_ACTION_COPY;
    if (action == GDK_ACTION_COPY
        && (gdk_drag_context_get_actions(context) & GDK_ACTION_COPY) == 0
        && (gdk_drag_context_get_actions(context) & GDK_ACTION_MOVE) != 0)
        action = GDK_ACTION_MOVE;
    gdk_drag_status(context, action, time);
    return TRUE;
}

static gboolean drag_drop_cb(GtkWidget *widget, GdkDragContext *context,
    gint x, gint y, guint time, gpointer user_data)
{
    (void) user_data;
    GdkAtom target = gtk_drag_dest_find_target(widget, context, NULL);
    if (target == GDK_NONE)
        return FALSE;
    g_object_set_data(G_OBJECT(widget), "drop-x", GINT_TO_POINTER(x + 1));
    g_object_set_data(G_OBJECT(widget), "drop-y", GINT_TO_POINTER(y + 1));
    gtk_drag_get_data(widget, context, target, time);
    return TRUE;
}

static void drag_leave_cb(GtkWidget *widget, GdkDragContext *context,
    guint time, gpointer user_data)
{
    (void) context;
    (void) time;
    (void) user_data;
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;
    c->cur_x = -1;
    c->cur_y = -1;
    if (c->gtk_dragging)
        gtk_widget_queue_draw(widget);
}

/* --- inline rename (no dialog windows, Win98-like) ------------------------ */

static void set_desktop_edit_mode(GtkWidget *canvas, gboolean editing)
{
    GtkWidget *top = gtk_widget_get_toplevel(canvas);
    if (!GTK_IS_WINDOW(top))
        return;
    GtkWindow *win = GTK_WINDOW(top);
    if (editing) {
        gtk_layer_set_layer(win, GTK_LAYER_SHELL_LAYER_TOP);
        gtk_layer_set_keyboard_mode(win, GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE);
    } else {
        gtk_layer_set_keyboard_mode(win, GTK_LAYER_SHELL_KEYBOARD_MODE_ON_DEMAND);
        gtk_layer_set_layer(win, GTK_LAYER_SHELL_LAYER_BOTTOM);
        gtk_window_set_focus(win, NULL);
    }
}

static void finish_inline_rename(GtkWidget *canvas, gboolean commit)
{
    GtkWidget *entry = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "rename-entry"));
    GFile *file = g_object_steal_data(G_OBJECT(canvas), "renaming-file");
    if (entry)
        gtk_widget_hide(entry);
    set_desktop_edit_mode(canvas, FALSE);
    if (!entry || !file) {
        if (file)
            g_object_unref(file);
        return;
    }
    gchar *new_name = g_strdup(gtk_entry_get_text(GTK_ENTRY(entry)));

    if (commit && new_name) {
        g_strstrip(new_name);
        gchar *old_name = g_file_get_basename(file);
        gboolean same = new_name[0] == '\0' || g_strcmp0(new_name, old_name) == 0;
        gboolean invalid = strchr(new_name, '/') != NULL
            || g_strcmp0(new_name, ".") == 0 || g_strcmp0(new_name, "..") == 0;
        if (!same && !invalid) {
            gchar *old_path = g_file_get_path(file);
            if (old_path) {
                gchar *parent = g_path_get_dirname(old_path);
                gchar *new_path = g_build_filename(parent, new_name, NULL);
                if (g_file_test(new_path, G_FILE_TEST_EXISTS)) {
                    show_error(canvas, "A file with that name already exists", new_name);
                } else {
                    GFile *dest = g_file_new_for_path(new_path);
                    GError *err = NULL;
                    if (!g_file_move(file, dest, G_FILE_COPY_NONE, NULL, NULL, NULL, &err)) {
                        show_error(canvas, "Failed to rename", err ? err->message : NULL);
                        if (err)
                            g_error_free(err);
                    } else {
                        GPtrArray *moves = g_ptr_array_new_with_free_func(
                            fundo_move_free);
                        g_ptr_array_add(moves,
                            fundo_move_new(old_path, new_path));
                        record_moves(moves);
                        g_ptr_array_free(moves, TRUE);
                        transfer_position(old_name, new_name);
                        canvas_reload(canvas);
                        select_file_in_view(canvas, dest);
                    }
                    g_object_unref(dest);
                }
                g_free(new_path);
                g_free(parent);
                g_free(old_path);
            }
        }
        g_free(old_name);
    }
    g_free(new_name);
    gtk_widget_grab_focus(canvas);
    g_object_unref(file);
}

static void rename_entry_activate_cb(GtkEntry *entry, gpointer user_data)
{
    (void) entry;
    finish_inline_rename(GTK_WIDGET(user_data), TRUE);
}

static gboolean rename_entry_focus_out_cb(GtkWidget *widget, GdkEventFocus *event,
    gpointer user_data)
{
    (void) widget;
    (void) event;
    finish_inline_rename(GTK_WIDGET(user_data), TRUE);
    return FALSE;
}

static gboolean rename_entry_key_press_cb(GtkWidget *widget, GdkEventKey *event,
    gpointer user_data)
{
    (void) widget;
    if (event->keyval == GDK_KEY_Escape) {
        finish_inline_rename(GTK_WIDGET(user_data), FALSE);
        return TRUE;
    }
    if (event->keyval == GDK_KEY_Return || event->keyval == GDK_KEY_KP_Enter) {
        finish_inline_rename(GTK_WIDGET(user_data), TRUE);
        return TRUE;
    }
    return FALSE;
}

static gboolean start_inline_rename(GtkWidget *canvas, GFile *file)
{
    GtkWidget *entry = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "rename-entry"));
    if (!entry || !file)
        return FALSE;
    if (g_object_get_data(G_OBJECT(canvas), "renaming-file"))
        finish_inline_rename(canvas, FALSE);

    DCanvas *c = canvas_data(canvas);
    DItem *it = item_by_file(c, file);
    if (!it)
        return FALSE;
    canvas_select_only(c, it);
    gtk_widget_queue_draw(canvas);

    gint top = it->y + it->h - 26;
    if (top < it->y)
        top = it->y;
    gtk_widget_set_size_request(entry, item_width(), -1);
    gtk_widget_set_margin_start(entry, it->x);
    gtk_widget_set_margin_top(entry, top);

    gchar *base = g_file_get_basename(file);
    gtk_entry_set_text(GTK_ENTRY(entry), base);
    GFileInfo *fi = g_file_query_info(file, "standard::type",
        G_FILE_QUERY_INFO_NONE, NULL, NULL);
    gboolean is_dir = fi && g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
    if (fi)
        g_object_unref(fi);
    gint sel_end = (gint) g_utf8_strlen(base, -1);
    if (!is_dir) {
        const gchar *dot = strrchr(base, '.');
        if (dot && dot != base)
            sel_end = (gint) g_utf8_strlen(base, (gssize) (dot - base));
    }
    g_free(base);

    g_object_set_data_full(G_OBJECT(canvas), "renaming-file",
        g_object_ref(file), g_object_unref);
    set_desktop_edit_mode(canvas, TRUE);
    gtk_widget_show(entry);
    GtkWidget *toplevel = gtk_widget_get_toplevel(canvas);
    if (GTK_IS_WINDOW(toplevel))
        gtk_window_set_focus(GTK_WINDOW(toplevel), entry);
    gtk_widget_grab_focus(entry);
    gtk_editable_select_region(GTK_EDITABLE(entry), 0, sel_end);
    return TRUE;
}

/* --- clipboard and spawning ----------------------------------------------- */

static GtkClipboard *desktop_clipboard(GtkWidget *widget)
{
    return gtk_widget_get_clipboard(widget, GDK_SELECTION_CLIPBOARD);
}

static void clipboard_get_cb(GtkClipboard *clipboard, GtkSelectionData *data,
    guint info, gpointer user_data)
{
    (void) clipboard;
    (void) info;
    gtk_selection_data_set_uris(data, (gchar **) user_data);
}

static void clipboard_clear_cb(GtkClipboard *clipboard, gpointer user_data)
{
    (void) clipboard;
    g_strfreev((gchar **) user_data);
}

static void copy_or_cut(GtkWidget *widget, gboolean cut)
{
    GList *files = selected_files(widget);
    if (!files)
        return;
    gchar **uris = g_new0(gchar *, g_list_length(files) + 1);
    guint i = 0;
    for (GList *l = files; l; l = l->next)
        uris[i++] = g_file_get_uri(G_FILE(l->data));
    GtkTargetEntry uri_targets[] = {
        { "text/uri-list", 0, 0 }
    };
    if (!gtk_clipboard_set_with_data(desktop_clipboard(widget), uri_targets,
            G_N_ELEMENTS(uri_targets), clipboard_get_cb, clipboard_clear_cb, uris)) {
        g_strfreev(uris);
    }
    g_list_free_full(files, g_object_unref);
    cut_mode = cut;
}

static void clamp_desktop_pos(GtkWidget *widget, gint *x, gint *y)
{
    gint cw = gtk_widget_get_allocated_width(widget);
    gint ch = gtk_widget_get_allocated_height(widget);
    gint iw = item_width();
    if (cw > iw) {
        if (*x > cw - iw)
            *x = cw - iw;
    } else {
        *x = 0;
    }
    gint margin_y = MAX(90, min_item_height());
    gint max_y = ch > margin_y ? ch - margin_y : 0;
    if (*y > max_y)
        *y = max_y;
    if (*x < 0)
        *x = 0;
    if (*y < 0)
        *y = 0;
}

static void align_new_icon_pos(GtkWidget *widget, gint *x, gint *y)
{
    clamp_desktop_pos(widget, x, y);
    if (!g_cfg.grid_enabled)
        return;
    desktop_snap_to_grid(x, y);
    clamp_desktop_pos(widget, x, y);
}

static void paste_from_clipboard(GtkWidget *widget)
{
    DCanvas *c = canvas_data(widget);
    if (!c)
        return;
    gchar **uris = gtk_clipboard_wait_for_uris(desktop_clipboard(widget));
    if (!uris)
        return;
    gint paste_x = c->menu_x - item_width() / 2;
    gint paste_y = c->menu_y - 16;
    gboolean have_pos = c->have_menu_pos;
    gint index = 0;
    gboolean pos_changed = FALSE;
    GFile *last_dest = NULL;
    UndoAction *act = undo_action_new();
    GPtrArray *moves = g_ptr_array_new_with_free_func(fundo_move_free);

    for (gchar **uri = uris; *uri; uri++) {
        GFile *src = g_file_new_for_uri(*uri);
        gchar *base_name = g_file_get_basename(src);
        gchar *dest_path = unique_dest_path(base_name);
        gchar *src_path = g_file_get_path(src);
        GFile *dest = g_file_new_for_path(dest_path);
        GError *err = NULL;
        gboolean ok;
        if (cut_mode)
            ok = g_file_move(src, dest, G_FILE_COPY_NONE, NULL, NULL, NULL, &err);
        else
            ok = copy_recursive(src, dest, &err);
        if (err) {
            show_error(widget, "Failed to paste file", err->message);
            g_error_free(err);
        } else if (ok) {
            if (cut_mode) {
                g_ptr_array_add(moves,
                    fundo_move_new(src_path, dest_path));
            } else {
                UndoOp *op = undo_action_add(act, 'b');
                op->src = g_strdup(src_path);
                op->dest = g_strdup(dest_path);
            }
            if (have_pos) {
                gint px = paste_x + index * 24;
                gint py = paste_y + index * 24;
                align_new_icon_pos(widget, &px, &py);
                gchar *dbase = g_file_get_basename(dest);
                positions_set(dbase, px, py);
                g_free(dbase);
                pos_changed = TRUE;
                index++;
            }
            if (last_dest)
                g_object_unref(last_dest);
            last_dest = g_object_ref(dest);
        }
        g_free(src_path);
        g_object_unref(dest);
        g_free(dest_path);
        g_free(base_name);
        g_object_unref(src);
    }
    g_strfreev(uris);
    if (cut_mode) {
        gtk_clipboard_clear(desktop_clipboard(widget));
        cut_mode = FALSE;
    }
    if (pos_changed)
        positions_save();
    record_moves(moves);
    g_ptr_array_free(moves, TRUE);
    undo_push(act);
    canvas_reload(widget);
    if (last_dest) {
        select_file_in_view(widget, last_dest);
        g_object_unref(last_dest);
    }
}

static void set_click_position(GtkWidget *widget, const gchar *basename)
{
    DCanvas *c = canvas_data(widget);
    if (!c || !c->have_menu_pos || !basename)
        return;
    gint x = c->menu_x - item_width() / 2;
    gint y = c->menu_y - 16;
    align_new_icon_pos(widget, &x, &y);
    positions_set(basename, x, y);
    positions_save();
}

/* --- context menu actions ------------------------------------------------- */

static void arrange_icons_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    (void) data;
    arrange_all_canvases();
}

static void desktop_settings_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *canvas = GTK_WIDGET(data);
    gchar *argv[] = { (gchar *) DESKTOP_SETTINGS_BIN, NULL };
    GError *err = NULL;
    if (!g_spawn_async(NULL, argv, NULL, G_SPAWN_SEARCH_PATH, NULL, NULL,
            NULL, &err)) {
        show_error(canvas, "Failed to open desktop settings",
            err ? err->message : NULL);
        if (err)
            g_error_free(err);
    }
}

static void new_folder_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *canvas = GTK_WIDGET(data);
    gchar *name = unique_name("New Folder", "");
    gchar *path = g_build_filename(desktop_dir(), name, NULL);
    if (g_file_test(path, G_FILE_TEST_EXISTS)) {
        show_error(canvas, "A file with that name already exists", name);
    } else if (g_mkdir_with_parents(path, 0755) != 0) {
        show_error(canvas, "Failed to create folder", g_strerror(errno));
    } else {
        GFile *file = g_file_new_for_path(path);
        UndoAction *act = undo_action_new();
        UndoOp *op = undo_action_add(act, 'b');
        op->dest = g_strdup(path);
        set_click_position(canvas, name);
        canvas_reload(canvas);
        undo_push(act);
        select_file_in_view(canvas, file);
        g_object_unref(file);
    }
    g_free(path);
    g_free(name);
}

typedef struct {
    const gchar *label;
    const gchar *base;
    const gchar *ext;
    const unsigned char *data;
    gsize len;
} CreateFileSpec;

static const unsigned char png_1x1[] = {
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
    0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
    0x42, 0x60, 0x82
};

static const gchar md_content[] = "# New document\n";
static const gchar json_content[] = "{}\n";
static const gchar js_content[] = "// New script\n";
static const gchar lua_content[] = "-- New script\n";
static const gchar sh_content[] = "#!/usr/bin/env bash\n\n";

static const CreateFileSpec create_specs[] = {
    { "Text File (.txt)", "New Text", ".txt", (const unsigned char *) "", 0 },
    { "PNG Image (.png)", "New Image", ".png", png_1x1, sizeof(png_1x1) },
    { "Markdown (.md)", "New Document", ".md", (const unsigned char *) md_content, sizeof(md_content) - 1 },
    { "JSON (.json)", "New File", ".json", (const unsigned char *) json_content, sizeof(json_content) - 1 },
    { "JavaScript (.js)", "New Script", ".js", (const unsigned char *) js_content, sizeof(js_content) - 1 },
    { "Lua (.lua)", "New Script", ".lua", (const unsigned char *) lua_content, sizeof(lua_content) - 1 },
    { "Shell Script (.sh)", "New Script", ".sh", (const unsigned char *) sh_content, sizeof(sh_content) - 1 },
};

static void new_typed_file_cb(GtkWidget *item, gpointer data)
{
    const CreateFileSpec *spec = (const CreateFileSpec *) data;
    GtkWidget *canvas = GTK_WIDGET(
        g_object_get_data(G_OBJECT(item), "icon_view"));
    if (!canvas || !spec)
        return;
    gchar *name = unique_name(spec->base, spec->ext);
    gchar *path = g_build_filename(desktop_dir(), name, NULL);
    GFile *file = g_file_new_for_path(path);
    GError *err = NULL;
    GFileOutputStream *out = g_file_replace(file, NULL, FALSE,
        G_FILE_CREATE_NONE, NULL, &err);
    if (out) {
        if (spec->len > 0) {
            gsize written = 0;
            g_output_stream_write_all(G_OUTPUT_STREAM(out), spec->data,
                spec->len, &written, NULL, &err);
        }
        g_output_stream_close(G_OUTPUT_STREAM(out), NULL, NULL);
        g_object_unref(out);
    }
    if (err) {
        show_error(canvas, "Failed to create file", err->message);
        g_error_free(err);
    } else {
        UndoAction *act = undo_action_new();
        UndoOp *op = undo_action_add(act, 'b');
        op->dest = g_strdup(path);
        set_click_position(canvas, name);
        canvas_reload(canvas);
        undo_push(act);
        select_file_in_view(canvas, file);
    }
    g_object_unref(file);
    g_free(path);
    g_free(name);
}

static void paste_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    paste_from_clipboard(GTK_WIDGET(data));
}

static void terminal_here_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *parent = GTK_WIDGET(data);
    const gchar *dir = desktop_dir();
    gchar *wd = g_strdup_printf("--working-directory=%s", dir);
    gchar *argv[] = {
        (gchar *) TERMINAL_BIN,
        (gchar *) "--disable-server",
        wd,
        NULL
    };
    GError *err = NULL;
    if (!g_spawn_async(dir, argv, NULL, G_SPAWN_SEARCH_PATH,
            NULL, NULL, NULL, &err)) {
        show_error(parent, "Failed to launch application", err ? err->message : NULL);
        if (err)
            g_error_free(err);
    }
    g_free(wd);
}

static void open_fm_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    (void) data;
    spawn_pcmanfm_path(desktop_dir());
}

static void open_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *canvas = GTK_WIDGET(data);
    GFile *file = first_selected_file(canvas);
    if (file) {
        launch_default_or_app_for_file(file);
        g_object_unref(file);
    }
}

static void copy_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    copy_or_cut(GTK_WIDGET(data), FALSE);
}

static void cut_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    copy_or_cut(GTK_WIDGET(data), TRUE);
}

static void rename_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *canvas = GTK_WIDGET(data);
    GFile *file = first_selected_file(canvas);
    if (!file)
        return;
    start_inline_rename(canvas, file);
    g_object_unref(file);
}

static void trash_selected(GtkWidget *canvas)
{
    GList *files = selected_files(canvas);
    if (!files)
        return;
    UndoAction *act = undo_action_new();
    for (GList *l = files; l; l = l->next) {
        gchar *orig = NULL;
        gchar *tpath = NULL;
        gchar *ipath = NULL;
        if (trash_one_file(G_FILE(l->data), &orig, &tpath, &ipath)) {
            UndoOp *op = undo_action_add(act, 't');
            op->src = orig;
            op->dest = tpath;
            op->backup = ipath;
        } else {
            show_error(canvas, "Failed to move to Trash", NULL);
        }
    }
    undo_push(act);
    g_list_free_full(files, g_object_unref);
    canvas_reload(canvas);
}

static void delete_selected(GtkWidget *canvas)
{
    GList *files = selected_files(canvas);
    if (!files)
        return;
    guint n = g_list_length(files);
    gchar *msg = g_strdup_printf("Delete %u item(s) permanently?", n);
    gboolean ok = confirm_dialog(canvas, msg);
    g_free(msg);
    if (ok) {
        for (GList *l = files; l; l = l->next)
            delete_recursive(G_FILE(l->data));
        positions_forget_files(files);
        canvas_reload(canvas);
    }
    g_list_free_full(files, g_object_unref);
}

static void trash_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    trash_selected(GTK_WIDGET(data));
}

static void delete_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    delete_selected(GTK_WIDGET(data));
}

static void properties_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *canvas = GTK_WIDGET(data);
    GFile *file = first_selected_file(canvas);
    if (!file)
        return;
    GFileInfo *fi = g_file_query_info(file,
        "standard::display-name,standard::type,standard::size,standard::content-type",
        G_FILE_QUERY_INFO_NONE, NULL, NULL);
    gchar *path = g_file_get_path(file);
    if (fi) {
        const gchar *name = g_file_info_get_display_name(fi);
        gboolean is_dir = g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
        goffset size = g_file_info_get_size(fi);
        gchar *size_str = is_dir ? g_strdup("-") : g_format_size((guint64) size);
        const gchar *ctype = g_file_info_get_content_type(fi);
        gchar *text = g_strdup_printf(
            "Name: %s\nPath: %s\nType: %s\nSize: %s\nContent type: %s",
            name ? name : "?", path ? path : "?",
            is_dir ? "Folder" : "File", size_str,
            ctype ? ctype : "?");
        GtkWidget *d = gtk_message_dialog_new(
            NULL,
            GTK_DIALOG_MODAL,
            GTK_MESSAGE_INFO, GTK_BUTTONS_OK, "Properties");
        gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(d), "%s", text);
        gtk_dialog_run(GTK_DIALOG(d));
        gtk_widget_destroy(d);
        g_free(text);
        g_free(size_str);
        g_object_unref(fi);
    }
    g_free(path);
    g_object_unref(file);
}

/* --- in-window context menu (GtkOverlay, no popup grab issues) ------------ */

typedef struct {
    GCallback cb;
    gpointer data;
} MenuAction;

static void menu_clear_box(GtkWidget *box)
{
    GList *children = gtk_container_get_children(GTK_CONTAINER(box));
    for (GList *l = children; l; l = l->next)
        gtk_widget_destroy(GTK_WIDGET(l->data));
    g_list_free(children);
}

static void hide_desktop_menu(GtkWidget *canvas)
{
    GtkWidget *box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-box"));
    if (box)
        gtk_widget_hide(box);
    gtk_widget_grab_focus(canvas);
}

static void menu_action_proxy(GtkButton *button, gpointer user_data)
{
    MenuAction *action = (MenuAction *) user_data;
    GtkWidget *canvas = GTK_WIDGET(
        g_object_get_data(G_OBJECT(button), "icon_view"));
    if (canvas)
        hide_desktop_menu(canvas);
    if (action && action->cb) {
        void (*fn)(GtkWidget *, gpointer) =
            (void (*)(GtkWidget *, gpointer)) action->cb;
        fn(GTK_WIDGET(button), action->data);
    }
}

static void menu_page_button_cb(GtkButton *button, gpointer user_data)
{
    const gchar *page = (const gchar *) g_object_get_data(G_OBJECT(button), "page");
    GtkWidget *stack = GTK_WIDGET(user_data);
    if (page && stack)
        gtk_stack_set_visible_child_name(GTK_STACK(stack), page);
}

static void menu_button_add(GtkWidget *box, const gchar *label, GCallback cb,
    gpointer data, GtkWidget *canvas)
{
    GtkWidget *button = gtk_model_button_new();
    g_object_set(button, "text", label, NULL);
    g_object_set_data(G_OBJECT(button), "icon_view", canvas);
    if (cb) {
        MenuAction *action = g_new0(MenuAction, 1);
        action->cb = cb;
        action->data = data;
        g_object_set_data_full(G_OBJECT(button), "menu-action", action, g_free);
        g_signal_connect(button, "clicked", G_CALLBACK(menu_action_proxy), action);
    }
    gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
}

static void menu_page_button_add(GtkWidget *box, const gchar *label,
    const gchar *page, GtkWidget *stack)
{
    GtkWidget *button = gtk_model_button_new();
    g_object_set(button, "text", label, NULL);
    g_object_set_data(G_OBJECT(button), "page", (gpointer) page);
    g_signal_connect(button, "clicked", G_CALLBACK(menu_page_button_cb), stack);
    gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
}

static void menu_sep_add(GtkWidget *box)
{
    gtk_box_pack_start(GTK_BOX(box), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL),
        FALSE, FALSE, 0);
}

static void menu_fill_common(GtkWidget *box, GtkWidget *canvas)
{
    GtkWidget *stack = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-stack"));
    menu_page_button_add(box, "Create", "create", stack);
    menu_sep_add(box);
    menu_button_add(box, "Paste", G_CALLBACK(paste_cb), canvas, canvas);
    menu_sep_add(box);
    menu_button_add(box, "Arrange Icons", G_CALLBACK(arrange_icons_cb), canvas, canvas);
    menu_button_add(box, "Desktop Settings...", G_CALLBACK(desktop_settings_cb), canvas, canvas);
    menu_sep_add(box);
    menu_button_add(box, "Open Terminal Here", G_CALLBACK(terminal_here_cb), canvas, canvas);
    menu_button_add(box, "Open in File Manager", G_CALLBACK(open_fm_cb), canvas, canvas);
}

static void menu_fill_create(GtkWidget *box, GtkWidget *canvas)
{
    GtkWidget *stack = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-stack"));
    menu_page_button_add(box, "< Back", "main", stack);
    menu_sep_add(box);
    menu_button_add(box, "Folder", G_CALLBACK(new_folder_cb), canvas, canvas);
    for (guint i = 0; i < G_N_ELEMENTS(create_specs); i++) {
        GtkWidget *button = gtk_model_button_new();
        g_object_set(button, "text", create_specs[i].label, NULL);
        g_object_set_data(G_OBJECT(button), "icon_view", canvas);
        MenuAction *action = g_new0(MenuAction, 1);
        action->cb = G_CALLBACK(new_typed_file_cb);
        action->data = (gpointer) &create_specs[i];
        g_object_set_data_full(G_OBJECT(button), "menu-action", action, g_free);
        g_signal_connect(button, "clicked", G_CALLBACK(menu_action_proxy), action);
        gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
    }
}

static void menu_fill_item(GtkWidget *box, GtkWidget *canvas)
{
    menu_button_add(box, "Open", G_CALLBACK(open_cb), canvas, canvas);
    menu_sep_add(box);
    menu_button_add(box, "Copy", G_CALLBACK(copy_cb), canvas, canvas);
    menu_button_add(box, "Cut", G_CALLBACK(cut_cb), canvas, canvas);
    menu_sep_add(box);
    menu_button_add(box, "Rename...", G_CALLBACK(rename_cb), canvas, canvas);
    menu_button_add(box, "Move to Trash", G_CALLBACK(trash_cb), canvas, canvas);
    menu_button_add(box, "Delete", G_CALLBACK(delete_cb), canvas, canvas);
    menu_sep_add(box);
    menu_button_add(box, "Properties", G_CALLBACK(properties_cb), canvas, canvas);
}

static void show_desktop_menu(GtkWidget *canvas, gboolean item,
    gint x, gint y)
{
    GtkWidget *menu_box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-box"));
    GtkWidget *stack = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-stack"));
    GtkWidget *main_box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-main"));
    GtkWidget *create_box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-create"));
    if (!menu_box || !stack || !main_box || !create_box)
        return;

    menu_clear_box(main_box);
    menu_clear_box(create_box);
    if (item) {
        menu_fill_item(main_box, canvas);
    } else {
        menu_fill_common(main_box, canvas);
        menu_fill_create(create_box, canvas);
    }
    gtk_stack_set_visible_child_name(GTK_STACK(stack), "main");
    gtk_widget_set_margin_start(menu_box, x);
    gtk_widget_set_margin_top(menu_box, y);
    gtk_widget_show_all(menu_box);
}

/* --- window --------------------------------------------------------------- */

static void desktop_blur(GtkWidget *canvas)
{
    if (!canvas)
        return;
    if (g_object_get_data(G_OBJECT(canvas), "renaming-file"))
        finish_inline_rename(canvas, TRUE);
    GtkWidget *menu_box = GTK_WIDGET(
        g_object_get_data(G_OBJECT(canvas), "menu-box"));
    if (menu_box && gtk_widget_get_visible(menu_box))
        gtk_widget_hide(menu_box);
    DCanvas *c = canvas_data(canvas);
    if (c) {
        canvas_unselect_all(c);
        gtk_widget_queue_draw(canvas);
    }
}

static gboolean window_focus_out_cb(GtkWidget *widget, GdkEventFocus *event,
    gpointer user_data)
{
    (void) widget;
    (void) event;
    desktop_blur(GTK_WIDGET(user_data));
    return FALSE;
}

static void window_active_changed_cb(GObject *object, GParamSpec *pspec,
    gpointer user_data)
{
    (void) pspec;
    if (!gtk_window_is_active(GTK_WINDOW(object)))
        desktop_blur(GTK_WIDGET(user_data));
}

static void install_desktop_transparent_css(void)
{
    static gboolean installed = FALSE;
    if (installed)
        return;
    installed = TRUE;
    GtkCssProvider *css = gtk_css_provider_new();
    gtk_css_provider_load_from_data(css,
        "#win98-desktop-window, #win98-desktop-window.background, "
        "#win98-desktop-window overlay, #win98-desktop-canvas { "
        "background-color: transparent; background-image: none; "
        "border: none; box-shadow: none; }\n", -1, NULL);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(),
        GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_USER + 10);
    g_object_unref(css);
}

static GtkWidget *window_new(GtkApplication *app)
{
    GtkWidget *window = gtk_application_window_new(app);
    gtk_window_set_title(GTK_WINDOW(window), "Desktop");
    install_desktop_transparent_css();
    gtk_widget_set_name(window, "win98-desktop-window");
    gtk_widget_set_app_paintable(window, TRUE);
    GdkScreen *screen = gdk_screen_get_default();
    if (screen) {
        GdkVisual *visual = gdk_screen_get_rgba_visual(screen);
        if (visual)
            gtk_widget_set_visual(window, visual);
    }

    gtk_layer_init_for_window(GTK_WINDOW(window));
    gtk_layer_set_namespace(GTK_WINDOW(window), "desktop-icons");
    gtk_layer_set_layer(GTK_WINDOW(window), GTK_LAYER_SHELL_LAYER_BOTTOM);
    gtk_layer_set_keyboard_mode(GTK_WINDOW(window),
        GTK_LAYER_SHELL_KEYBOARD_MODE_ON_DEMAND);
    for (int anchor = 0; anchor < 4; anchor++)
        gtk_layer_set_anchor(GTK_WINDOW(window), anchor, 1);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_TOP, 20);

    GtkWidget *canvas = gtk_drawing_area_new();
    gtk_widget_set_name(canvas, "win98-desktop-canvas");
    gtk_widget_set_app_paintable(canvas, TRUE);
    gtk_widget_set_can_focus(canvas, TRUE);
    gtk_widget_set_hexpand(canvas, TRUE);
    gtk_widget_set_vexpand(canvas, TRUE);
    gtk_widget_add_events(canvas,
        GDK_BUTTON_PRESS_MASK | GDK_BUTTON_RELEASE_MASK |
        GDK_POINTER_MOTION_MASK | GDK_BUTTON1_MOTION_MASK |
        GDK_KEY_PRESS_MASK | GDK_ENTER_NOTIFY_MASK | GDK_LEAVE_NOTIFY_MASK);

    GdkRGBA transparent = { 0, 0, 0, 0 };
    gtk_widget_override_background_color(canvas, GTK_STATE_FLAG_NORMAL, &transparent);
    gtk_widget_override_background_color(window, GTK_STATE_FLAG_NORMAL, &transparent);

    DCanvas *c = g_new0(DCanvas, 1);
    c->widget = canvas;
    c->items = g_ptr_array_new_with_free_func(item_free);
    c->drag_start = g_array_new(FALSE, FALSE, sizeof(DragStart));
    c->rub_init = g_array_new(FALSE, FALSE, sizeof(DItem *));
    g_object_set_data_full(G_OBJECT(canvas), "canvas", c, canvas_free);
    undo_stacks_init();
    g_ptr_array_add(g_canvases, canvas);

    gtk_drag_dest_set(canvas, 0, targets, G_N_ELEMENTS(targets),
        GDK_ACTION_COPY | GDK_ACTION_MOVE);

    g_signal_connect(canvas, "draw", G_CALLBACK(canvas_draw_cb), NULL);
    g_signal_connect(canvas, "button-press-event",
        G_CALLBACK(canvas_button_press_cb), NULL);
    g_signal_connect(canvas, "button-release-event",
        G_CALLBACK(canvas_button_release_cb), NULL);
    g_signal_connect(canvas, "motion-notify-event",
        G_CALLBACK(canvas_motion_cb), NULL);
    g_signal_connect(canvas, "grab-broken-event",
        G_CALLBACK(canvas_grab_broken_cb), NULL);
    g_signal_connect(canvas, "key-press-event",
        G_CALLBACK(canvas_key_press_cb), NULL);
    g_signal_connect(canvas, "size-allocate",
        G_CALLBACK(canvas_size_allocate_cb), NULL);
    g_signal_connect(canvas, "drag-begin", G_CALLBACK(drag_begin_cb), NULL);
    g_signal_connect(canvas, "drag-data-get",
        G_CALLBACK(drag_data_get_cb), NULL);
    g_signal_connect(canvas, "drag-end", G_CALLBACK(drag_end_cb), NULL);
    g_signal_connect(canvas, "drag-motion", G_CALLBACK(drag_motion_cb), NULL);
    g_signal_connect(canvas, "drag-leave", G_CALLBACK(drag_leave_cb), NULL);
    g_signal_connect(canvas, "drag-drop", G_CALLBACK(drag_drop_cb), NULL);
    g_signal_connect(canvas, "drag-data-received",
        G_CALLBACK(drop_data_cb), NULL);

    GFile *dir_file = g_file_new_for_path(desktop_dir());
    c->monitor = g_file_monitor_directory(dir_file, G_FILE_MONITOR_NONE, NULL, NULL);
    if (c->monitor)
        g_signal_connect(c->monitor, "changed", G_CALLBACK(file_changed_cb), canvas);
    g_object_unref(dir_file);

    GtkWidget *overlay = gtk_overlay_new();
    GtkWidget *menu_box = gtk_event_box_new();
    /* Без собственного GdkWindow: меню рисует только текст пунктов. */
    gtk_event_box_set_visible_window(GTK_EVENT_BOX(menu_box), FALSE);
    GtkWidget *menu_inner = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_container_add(GTK_CONTAINER(menu_box), menu_inner);
    GtkWidget *menu_stack = gtk_stack_new();
    GtkWidget *menu_main = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    GtkWidget *menu_create = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_name(menu_box, "win98-desktop-menu");
    gtk_widget_set_halign(menu_box, GTK_ALIGN_START);
    gtk_widget_set_valign(menu_box, GTK_ALIGN_START);
    gtk_stack_add_named(GTK_STACK(menu_stack), menu_main, "main");
    gtk_stack_add_named(GTK_STACK(menu_stack), menu_create, "create");
    gtk_box_pack_start(GTK_BOX(menu_inner), menu_stack, FALSE, FALSE, 0);
    g_object_set_data(G_OBJECT(canvas), "menu-box", menu_box);
    g_object_set_data(G_OBJECT(canvas), "menu-stack", menu_stack);
    g_object_set_data(G_OBJECT(canvas), "menu-main", menu_main);
    g_object_set_data(G_OBJECT(canvas), "menu-create", menu_create);

    GtkWidget *rename_entry = gtk_entry_new();
    gtk_widget_set_name(rename_entry, "win98-rename-entry");
    gtk_widget_set_halign(rename_entry, GTK_ALIGN_START);
    gtk_widget_set_valign(rename_entry, GTK_ALIGN_START);
    gtk_widget_set_no_show_all(rename_entry, TRUE);
    gtk_widget_hide(rename_entry);
    g_signal_connect(rename_entry, "activate",
        G_CALLBACK(rename_entry_activate_cb), canvas);
    g_signal_connect(rename_entry, "focus-out-event",
        G_CALLBACK(rename_entry_focus_out_cb), canvas);
    g_signal_connect(rename_entry, "key-press-event",
        G_CALLBACK(rename_entry_key_press_cb), canvas);
    g_object_set_data(G_OBJECT(canvas), "rename-entry", rename_entry);

    gtk_container_add(GTK_CONTAINER(overlay), canvas);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), menu_box);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), rename_entry);
    gtk_container_add(GTK_CONTAINER(window), overlay);
    g_signal_connect(window, "focus-out-event",
        G_CALLBACK(window_focus_out_cb), canvas);
    g_signal_connect(window, "notify::is-active",
        G_CALLBACK(window_active_changed_cb), canvas);
    gtk_widget_show_all(window);
    gtk_widget_hide(menu_box);
    gtk_widget_hide(rename_entry);
    canvas_reload(canvas);
    gtk_widget_grab_focus(canvas);
    return window;
}

static void activate(GtkApplication *app, gpointer user_data)
{
    (void) user_data;
    GdkDisplay *display = gdk_display_get_default();

    desktop_config_load(&g_cfg);
    g_cfg_stamp = desktop_config_stamp();
    desktop_config_watch_start();
    g_timeout_add(1000, desktop_config_poll_cb, NULL);

    positions_load();
    theme = gtk_icon_theme_get_default();
    g_signal_connect(theme, "changed",
        G_CALLBACK(icon_theme_changed_cb), NULL);

    for (int i = 0; i < gdk_display_get_n_monitors(display); i++) {
        GdkMonitor *monitor = gdk_display_get_monitor(display, i);
        GtkWidget *window = window_new(app);
        gtk_layer_set_monitor(GTK_WINDOW(window), monitor);
    }
    /* Команда из настроек, отправленная пока dicons перезапускался. */
    g_timeout_add(600, desktop_startup_action_cb, NULL);
}

int main(int argc, char **argv)
{
    GtkApplication *app;
    int status;

    app = gtk_application_new("dev.orangerot.dicons", G_APPLICATION_DEFAULT_FLAGS);
    g_signal_connect(app, "activate", G_CALLBACK(activate), NULL);
    status = g_application_run(G_APPLICATION(app), argc, argv);
    g_object_unref(app);
    g_free(desktop_dir_cached);
    if (g_cfg_monitor) {
        g_file_monitor_cancel(g_cfg_monitor);
        g_object_unref(g_cfg_monitor);
        g_cfg_monitor = NULL;
    }
    desktop_config_clear(&g_cfg);
    if (g_positions)
        g_hash_table_destroy(g_positions);
    if (g_cached_positions)
        g_hash_table_destroy(g_cached_positions);
    return status;
}
