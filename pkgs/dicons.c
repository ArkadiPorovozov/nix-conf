/*
 * dicons - desktop icons layer for wlroots/Niri (gtk-layer-shell).
 *
 * Based on Geronymos/desktop-icons (dicons.c, GPL-3.0), extended for Win98:
 *   - right-click menu on desktop: Create Folder/File, Paste, Open Terminal
 *     Here, Open in File Manager;
 *   - right-click menu on an icon: Open, Copy, Cut, Rename, Move to Trash,
 *     Delete, Properties;
 *   - transparent BOTTOM layer over the wallpaper, icons from ~/Desktop;
 *   - duplicate-safe file monitoring, rubber-band / multi-selection.
 */
#include <gtk/gtk.h>
#include <gio/gdesktopappinfo.h>
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <gtk-layer-shell/gtk-layer-shell.h>
#include <errno.h>
#include <string.h>

#ifndef TERMINAL_BIN
#define TERMINAL_BIN "foot"
#endif
#ifndef FILE_MANAGER_BIN
#define FILE_MANAGER_BIN "pcmanfm"
#endif

enum
{
    COL_PIXBUF,
    COL_DISPLAY_NAME,
    COL_FILE,
    NUM_COLS
};

static GtkTargetEntry targets[] =
{
    { "text/uri-list", 0, 0 }
};

static GtkIconTheme *theme;
static gboolean cut_mode = FALSE;
static gchar *desktop_dir_cached = NULL;

typedef struct {
    gboolean press_active;
    gboolean dragging;
    gint press_x;
    gint press_y;
    gint cur_x;
    gint cur_y;
    GdkPixbuf *pixbuf;
} DesktopDrag;

static void drag_state_free(gpointer data)
{
    DesktopDrag *drag = data;
    if (!drag)
        return;
    if (drag->pixbuf)
        g_object_unref(drag->pixbuf);
    g_free(drag);
}

static gchar *unique_dest_in_dir(const gchar *dir, const gchar *name);
static void show_error(GtkWidget *parent, const gchar *primary,
    const gchar *secondary);
static gboolean start_inline_rename(GtkWidget *icon_view, GFile *file);
static void order_save(GtkTreeModel *model);
static GtkTreePath *find_path_for_file(GtkWidget *icon_view, GFile *file);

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

static gboolean store_has_file(GtkListStore *store, GFile *file)
{
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(GTK_TREE_MODEL(store), &iter);
    while (valid) {
        GFile *it_file = NULL;
        gtk_tree_model_get(GTK_TREE_MODEL(store), &iter, COL_FILE, &it_file, -1);
        gboolean same = it_file && g_file_equal(file, it_file);
        if (it_file)
            g_object_unref(it_file);
        if (same)
            return TRUE;
        valid = gtk_tree_model_iter_next(GTK_TREE_MODEL(store), &iter);
    }
    return FALSE;
}

static void remove_row_by_file(GtkListStore *store, GFile *file)
{
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(GTK_TREE_MODEL(store), &iter);

    while (valid) {
        GFile *file_iter = NULL;
        gtk_tree_model_get(GTK_TREE_MODEL(store), &iter, COL_FILE, &file_iter, -1);
        gboolean same = file_iter && g_file_equal(file, file_iter);
        if (file_iter)
            g_object_unref(file_iter);
        if (same) {
            gtk_list_store_remove(store, &iter);
            return;
        }
        valid = gtk_tree_model_iter_next(GTK_TREE_MODEL(store), &iter);
    }
}

static void append_row_from_file(GtkListStore *store, GFile *file)
{
    GtkTreeIter iter;
    GFileInfo *file_info;
    GdkPixbuf *pixbuf = NULL;
    GAppInfo *app = NULL;
    GKeyFile *keyfile;
    gchar *path;
    const gchar *display_name = NULL;
    GIcon *icon = NULL;

    if (store_has_file(store, file))
        return;

    file_info = g_file_query_info(file, "standard::*", G_FILE_QUERY_INFO_NONE, NULL, NULL);
    if (!file_info)
        return;

    keyfile = g_key_file_new();
    path = g_file_get_path(file);
    if (path && g_file_test(path, G_FILE_TEST_IS_REGULAR)
        && g_key_file_load_from_file(keyfile, path, G_KEY_FILE_NONE, NULL)) {
        app = (GAppInfo *) g_desktop_app_info_new_from_keyfile(keyfile);
    }
    if (app) {
        display_name = g_app_info_get_display_name(app);
        icon = g_app_info_get_icon(app);
    }

    if (!display_name)
        display_name = g_file_info_get_display_name(file_info);
    if (!display_name)
        display_name = g_file_get_basename(file);
    if (!icon)
        icon = g_file_info_get_icon(file_info);

    if (icon) {
        GtkIconInfo *ii = gtk_icon_theme_lookup_by_gicon(
            theme, icon, 48, GTK_ICON_LOOKUP_FORCE_SIZE);
        if (ii) {
            pixbuf = gtk_icon_info_load_icon(ii, NULL);
            g_object_unref(ii);
        }
    }
    if (!pixbuf)
        pixbuf = gtk_icon_theme_load_icon(theme, "text-x-generic", 48, 0, NULL);

    gtk_list_store_append(store, &iter);
    gtk_list_store_set(store, &iter,
        COL_PIXBUF, pixbuf,
        COL_DISPLAY_NAME, display_name,
        COL_FILE, file,
        -1);

    if (pixbuf)
        g_object_unref(pixbuf);
    if (app)
        g_object_unref(app);
    g_key_file_free(keyfile);
    g_free(path);
    g_object_unref(file_info);
}

static gchar *order_file_path(void)
{
    return g_build_filename(g_get_user_config_dir(), "dicons", "order", NULL);
}

static GHashTable *order_load_ranks(void)
{
    GHashTable *ranks = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    gchar *path = order_file_path();
    gchar *contents = NULL;
    if (g_file_get_contents(path, &contents, NULL, NULL)) {
        gchar **lines = g_strsplit(contents, "\n", -1);
        gint rank = 1;
        for (gchar **l = lines; *l; l++) {
            gchar *line = g_strstrip(*l);
            if (*line && !g_hash_table_contains(ranks, line))
                g_hash_table_insert(ranks, g_strdup(line), GINT_TO_POINTER(rank++));
        }
        g_strfreev(lines);
    }
    g_free(contents);
    g_free(path);
    return ranks;
}

static gint compare_names_by_order(gconstpointer a, gconstpointer b, gpointer user_data)
{
    const gchar *na = *(const gchar * const *) a;
    const gchar *nb = *(const gchar * const *) b;
    GHashTable *ranks = (GHashTable *) user_data;
    gint ra = GPOINTER_TO_INT(g_hash_table_lookup(ranks, na));
    gint rb = GPOINTER_TO_INT(g_hash_table_lookup(ranks, nb));
    if (ra && rb)
        return ra - rb;
    if (ra)
        return -1;
    if (rb)
        return 1;
    return g_strcmp0(na, nb);
}

static void order_save(GtkTreeModel *model)
{
    GString *out = g_string_new(NULL);
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(model, &iter);

    while (valid) {
        GFile *file = NULL;
        gtk_tree_model_get(model, &iter, COL_FILE, &file, -1);
        if (file) {
            gchar *base = g_file_get_basename(file);
            g_string_append(out, base);
            g_string_append_c(out, '\n');
            g_free(base);
            g_object_unref(file);
        }
        valid = gtk_tree_model_iter_next(model, &iter);
    }
    gchar *path = order_file_path();
    gchar *dir = g_path_get_dirname(path);
    if (g_mkdir_with_parents(dir, 0755) == 0) {
        GError *err = NULL;
        if (!g_file_set_contents(path, out->str, (gssize) out->len, &err) && err)
            g_error_free(err);
    }
    g_free(dir);
    g_free(path);
    g_string_free(out, TRUE);
}

static void reload_store(GtkListStore *store)
{
    GDir *dir;
    const gchar *file_name;
    GPtrArray *names;
    GHashTable *ranks;

    gtk_list_store_clear(store);
    dir = g_dir_open(desktop_dir(), 0, NULL);
    if (!dir)
        return;
    names = g_ptr_array_new_with_free_func(g_free);
    while ((file_name = g_dir_read_name(dir)))
        g_ptr_array_add(names, g_strdup(file_name));
    g_dir_close(dir);
    ranks = order_load_ranks();
    g_ptr_array_sort_with_data(names, compare_names_by_order, ranks);
    for (guint i = 0; i < names->len; i++) {
        gchar *path = g_build_filename(desktop_dir(),
            (const gchar *) g_ptr_array_index(names, i), NULL);
        GFile *file = g_file_new_for_path(path);
        append_row_from_file(store, file);
        g_object_unref(file);
        g_free(path);
    }
    g_hash_table_destroy(ranks);
    g_ptr_array_free(names, TRUE);
}

static void file_changed_cb(GFileMonitor *monitor, GFile *file, GFile *other_file,
    GFileMonitorEvent evtype, gpointer user_data)
{
    (void) monitor;
    (void) other_file;
    GtkListStore *store = GTK_LIST_STORE(user_data);

    switch (evtype) {
    case G_FILE_MONITOR_EVENT_DELETED:
    case G_FILE_MONITOR_EVENT_MOVED_OUT:
        remove_row_by_file(store, file);
        break;
    case G_FILE_MONITOR_EVENT_CREATED:
    case G_FILE_MONITOR_EVENT_MOVED_IN:
        append_row_from_file(store, file);
        break;
    case G_FILE_MONITOR_EVENT_RENAMED:
        remove_row_by_file(store, file);
        if (other_file)
            append_row_from_file(store, other_file);
        break;
    default:
        break;
    }
}

static GFile *first_selected_file(GtkWidget *icon_view)
{
    GtkTreeModel *model = gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view));
    GList *selected = gtk_icon_view_get_selected_items(GTK_ICON_VIEW(icon_view));
    GFile *file = NULL;

    if (selected) {
        GtkTreeIter iter;
        if (gtk_tree_model_get_iter(model, &iter, (GtkTreePath *) selected->data))
            gtk_tree_model_get(model, &iter, COL_FILE, &file, -1);
    }
    g_list_free_full(selected, (GDestroyNotify) gtk_tree_path_free);
    return file;
}

static GList *selected_files(GtkWidget *icon_view)
{
    GtkTreeModel *model = gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view));
    GList *selected = gtk_icon_view_get_selected_items(GTK_ICON_VIEW(icon_view));
    GList *files = NULL;

    for (GList *l = selected; l; l = l->next) {
        GtkTreeIter iter;
        GFile *file = NULL;
        if (gtk_tree_model_get_iter(model, &iter, (GtkTreePath *) l->data)
            && (gtk_tree_model_get(model, &iter, COL_FILE, &file, -1), file)) {
            files = g_list_append(files, file);
        }
    }
    g_list_free_full(selected, (GDestroyNotify) gtk_tree_path_free);
    return files;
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
    gchar *uri = g_file_get_uri(desktop_file);
    g_app_info_launch_default_for_uri(uri, NULL, NULL);
    g_free(uri);
    g_free(path);
    g_key_file_free(keyfile);
}

static void activate_cb(GtkIconView *icon_view, GtkTreePath *tree_path,
    gpointer user_data)
{
    (void) icon_view;
    GtkTreeModel *model = GTK_TREE_MODEL(user_data);
    GtkTreeIter iter;
    GFile *file = NULL;

    if (gtk_tree_model_get_iter(model, &iter, tree_path)) {
        gtk_tree_model_get(model, &iter, COL_FILE, &file, -1);
        if (file) {
            launch_default_or_app_for_file(file);
            g_object_unref(file);
        }
    }
}

static void drag_data_cb(GtkWidget *widget, GdkDragContext *context,
    GtkSelectionData *data, guint info, guint time, gpointer user_data)
{
    (void) context;
    (void) info;
    (void) time;
    (void) user_data;
    GtkTreeModel *model = gtk_icon_view_get_model(GTK_ICON_VIEW(widget));
    GList *selected_items = gtk_icon_view_get_selected_items(GTK_ICON_VIEW(widget));
    gchar **uris = g_new0(gchar *, g_list_length(selected_items) + 1);
    guint index = 0;

    for (GList *iter = selected_items; iter; iter = iter->next) {
        GtkTreeIter tree_iter;
        GFile *file = NULL;
        if (gtk_tree_model_get_iter(model, &tree_iter, (GtkTreePath *) iter->data)) {
            gtk_tree_model_get(model, &tree_iter, COL_FILE, &file, -1);
            if (file) {
                uris[index++] = g_file_get_uri(file);
                g_object_unref(file);
            }
        }
    }
    gtk_selection_data_set_uris(data, uris);
    g_strfreev(uris);
    g_list_free_full(selected_items, (GDestroyNotify) gtk_tree_path_free);
}

static gboolean file_in_list(GList *files, GFile *file)
{
    for (GList *l = files; l; l = l->next) {
        if (g_file_equal(G_FILE(l->data), file))
            return TRUE;
    }
    return FALSE;
}

static gboolean row_is_excluded(GtkTreeModel *model, GtkTreeIter *iter,
    GList *exclude)
{
    if (!exclude)
        return FALSE;
    GFile *row_file = NULL;
    gtk_tree_model_get(model, iter, COL_FILE, &row_file, -1);
    gboolean skip = row_file && file_in_list(exclude, row_file);
    if (row_file)
        g_object_unref(row_file);
    return skip;
}

static gdouble point_rect_dist2(gint x, gint y, const GdkRectangle *r)
{
    gdouble dx = 0.0;
    gdouble dy = 0.0;
    if (x < r->x)
        dx = r->x - x;
    else if (x > r->x + r->width)
        dx = x - (r->x + r->width);
    if (y < r->y)
        dy = r->y - y;
    else if (y > r->y + r->height)
        dy = y - (r->y + r->height);
    return dx * dx + dy * dy;
}

/* GtkIconView has two windows: the widget window and the scrolled
 * bin_window. GDK Wayland delivers pointer events on bin_window, while
 * gtk_icon_view_get_cell_rect() reports widget coordinates. Everything in
 * the drag/drop code below works in widget coordinates. */
static void icon_view_bin_offset(GtkIconView *iv, gint *off_x, gint *off_y)
{
    gint bx = 0;
    gint by = 0;
    gtk_icon_view_convert_widget_to_bin_window_coords(iv, 0, 0, &bx, &by);
    if (off_x)
        *off_x = -bx;
    if (off_y)
        *off_y = -by;
}

static void event_widget_pos(GtkWidget *widget, GdkEvent *event,
    gdouble ex, gdouble ey, gint *wx, gint *wy)
{
    if (event && event->any.window == gtk_widget_get_window(widget)) {
        *wx = (gint) ex;
        *wy = (gint) ey;
        return;
    }
    gint off_x = 0;
    gint off_y = 0;
    icon_view_bin_offset(GTK_ICON_VIEW(widget), &off_x, &off_y);
    *wx = (gint) ex + off_x;
    *wy = (gint) ey + off_y;
}

static GtkTreePath *icon_path_at_widget_pos(GtkIconView *iv, gint wx, gint wy)
{
    gint bx = 0;
    gint by = 0;
    gtk_icon_view_convert_widget_to_bin_window_coords(iv, wx, wy, &bx, &by);
    return gtk_icon_view_get_path_at_pos(iv, bx, by);
}

/* Dragging an icon onto another icon moves it to that icon's slot: when
 * dragged rightwards it lands after the target, leftwards - before it.
 * Multi-selection falls back to the horizontal half of the target cell. */
static gboolean insert_after_for_drop(GtkIconView *iv, GList *files,
    GtkTreePath *target_path, gint wx)
{
    GtkTreeModel *model = gtk_icon_view_get_model(iv);
    if (!model || !target_path || gtk_tree_path_get_depth(target_path) < 1)
        return FALSE;
    gint anchor_row = gtk_tree_path_get_indices(target_path)[0];
    gint moving_before = 0;
    gint moving_after = 0;
    gint moving_count = 0;
    gint idx = 0;
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(model, &iter);
    while (valid) {
        if (idx != anchor_row) {
            GFile *file = NULL;
            gtk_tree_model_get(model, &iter, COL_FILE, &file, -1);
            if (file && files && file_in_list(files, file)) {
                moving_count++;
                if (idx < anchor_row)
                    moving_before++;
                else
                    moving_after++;
            }
            if (file)
                g_object_unref(file);
        }
        valid = gtk_tree_model_iter_next(model, &iter);
        idx++;
    }
    if (moving_count == 1)
        return moving_before > 0;
    if (moving_count > 1 && moving_after == 0)
        return TRUE;
    if (moving_count > 1 && moving_before == 0)
        return FALSE;
    GdkRectangle cell;
    if (gtk_icon_view_get_cell_rect(iv, target_path, NULL, &cell))
        return wx > cell.x + cell.width / 2;
    return FALSE;
}

/* x/y are widget coordinates. */
static gboolean drop_target_at(GtkIconView *iv, gint x, gint y,
    GList *exclude, GtkTreePath **path_out, gboolean *after_out,
    gboolean *direct_out)
{
    *path_out = NULL;
    *after_out = FALSE;
    *direct_out = FALSE;

    GtkTreeModel *model = gtk_icon_view_get_model(iv);
    if (!model)
        return FALSE;

    GtkTreePath *hit_path = icon_path_at_widget_pos(iv, x, y);
    GtkTreePath *target_path = NULL;
    GdkRectangle target_cell = { 0, 0, 0, 0 };
    gboolean direct = FALSE;

    if (hit_path) {
        GtkTreeIter hit_iter;
        gboolean excluded = FALSE;
        if (gtk_tree_model_get_iter(model, &hit_iter, hit_path))
            excluded = row_is_excluded(model, &hit_iter, exclude);
        if (!excluded && gtk_icon_view_get_cell_rect(iv, hit_path, NULL,
                &target_cell)) {
            target_path = hit_path;
            hit_path = NULL;
            direct = TRUE;
        }
        if (hit_path)
            gtk_tree_path_free(hit_path);
    }

    if (!target_path) {
        GtkTreeIter iter;
        gboolean valid = gtk_tree_model_get_iter_first(model, &iter);
        gdouble best_dist = G_MAXDOUBLE;
        while (valid) {
            if (!row_is_excluded(model, &iter, exclude)) {
                GtkTreePath *p = gtk_tree_model_get_path(model, &iter);
                GdkRectangle cell;
                if (gtk_icon_view_get_cell_rect(iv, p, NULL, &cell)) {
                    gdouble dist = point_rect_dist2(x, y, &cell);
                    if (dist < best_dist) {
                        if (target_path)
                            gtk_tree_path_free(target_path);
                        target_path = p;
                        p = NULL;
                        best_dist = dist;
                        target_cell = cell;
                    }
                }
                if (p)
                    gtk_tree_path_free(p);
            }
            valid = gtk_tree_model_iter_next(model, &iter);
        }
    }

    if (!target_path)
        return FALSE;

    *path_out = target_path;
    *direct_out = direct;
    *after_out = x > target_cell.x + target_cell.width / 2;
    return TRUE;
}

typedef struct {
    GdkPixbuf *pixbuf;
    gchar *name;
    GFile *file;
} DesktopRow;

static void reorder_rows(GtkListStore *store, GList *moving_files,
    gint anchor_row, gboolean insert_after)
{
    GtkTreeModel *model = GTK_TREE_MODEL(store);
    gint n = gtk_tree_model_iter_n_children(model, NULL);
    if (n <= 0)
        return;

    DesktopRow *rows = g_new0(DesktopRow, n);
    gboolean *moving = g_new0(gboolean, n);
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(model, &iter);
    gint i = 0;
    while (valid && i < n) {
        gtk_tree_model_get(model, &iter,
            COL_PIXBUF, &rows[i].pixbuf,
            COL_DISPLAY_NAME, &rows[i].name,
            COL_FILE, &rows[i].file,
            -1);
        moving[i] = rows[i].file && file_in_list(moving_files, rows[i].file);
        valid = gtk_tree_model_iter_next(model, &iter);
        i++;
    }

    gboolean noop = anchor_row >= 0 && anchor_row < n && moving[anchor_row];
    if (anchor_row < 0 || anchor_row >= n) {
        anchor_row = n;
        insert_after = FALSE;
    }

    if (!noop) {
        GArray *order = g_array_new(FALSE, FALSE, sizeof(gint));
        for (i = 0; i < n; i++) {
            if (anchor_row < n && i == anchor_row && !insert_after) {
                for (gint j = 0; j < n; j++)
                    if (moving[j])
                        g_array_append_val(order, j);
            }
            if (!moving[i])
                g_array_append_val(order, i);
            if (anchor_row < n && i == anchor_row && insert_after) {
                for (gint j = 0; j < n; j++)
                    if (moving[j])
                        g_array_append_val(order, j);
            }
        }
        if (anchor_row >= n) {
            for (gint j = 0; j < n; j++)
                if (moving[j])
                    g_array_append_val(order, j);
        }
        if ((gint) order->len == n) {
            gtk_list_store_clear(store);
            for (guint k = 0; k < order->len; k++) {
                gint idx = g_array_index(order, gint, k);
                DesktopRow *r = &rows[idx];
                gtk_list_store_append(store, &iter);
                gtk_list_store_set(store, &iter,
                    COL_PIXBUF, r->pixbuf,
                    COL_DISPLAY_NAME, r->name,
                    COL_FILE, r->file,
                    -1);
            }
        }
        g_array_free(order, TRUE);
    }

    for (i = 0; i < n; i++) {
        if (rows[i].pixbuf)
            g_object_unref(rows[i].pixbuf);
        g_free(rows[i].name);
        if (rows[i].file)
            g_object_unref(rows[i].file);
    }
    g_free(rows);
    g_free(moving);
}

static void select_files_in_view(GtkWidget *icon_view, GList *files)
{
    GtkIconView *iv = GTK_ICON_VIEW(icon_view);
    gtk_icon_view_unselect_all(iv);
    for (GList *l = files; l; l = l->next) {
        GtkTreePath *path = find_path_for_file(icon_view, G_FILE(l->data));
        if (path) {
            gtk_icon_view_select_path(iv, path);
            gtk_tree_path_free(path);
        }
    }
}

static void move_files_into_dir(GtkWidget *icon_view, GList *files, GFile *dest_dir)
{
    GtkListStore *store = GTK_LIST_STORE(
        gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view)));
    gchar *dest_path_dir = g_file_get_path(dest_dir);
    if (!dest_path_dir)
        return;

    gboolean any = FALSE;
    gchar *error_msg = NULL;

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
        reload_store(store);
        order_save(GTK_TREE_MODEL(store));
    }
    if (error_msg) {
        show_error(icon_view, "Failed to move file", error_msg);
        g_free(error_msg);
    }
}

static void perform_internal_drop(GtkWidget *widget, gint x, gint y)
{
    GtkIconView *iv = GTK_ICON_VIEW(widget);
    GtkListStore *store = GTK_LIST_STORE(gtk_icon_view_get_model(iv));

    GList *files = selected_files(widget);
    GtkTreePath *target_path = NULL;
    gboolean insert_after = FALSE;
    gboolean direct_hit = FALSE;
    gboolean has_target = drop_target_at(iv, x, y, files, &target_path,
        &insert_after, &direct_hit);
    GFile *target_file = NULL;
    if (has_target) {
        GtkTreeIter ti;
        if (gtk_tree_model_get_iter(GTK_TREE_MODEL(store), &ti, target_path))
            gtk_tree_model_get(GTK_TREE_MODEL(store), &ti, COL_FILE, &target_file, -1);
    }
    gboolean target_is_dir = FALSE;
    if (target_file) {
        GFileInfo *ti = g_file_query_info(target_file, "standard::type",
            G_FILE_QUERY_INFO_NONE, NULL, NULL);
        if (ti) {
            target_is_dir = g_file_info_get_file_type(ti) == G_FILE_TYPE_DIRECTORY;
            g_object_unref(ti);
        }
    }

    gboolean target_selected = target_file && file_in_list(files, target_file);
    g_printerr("dicons: drop at %d,%d files=%u target=%s direct=%d dir=%d "
        "selected=%d\n", x, y, g_list_length(files),
        target_file ? "yes" : "no", direct_hit, target_is_dir, target_selected);
    if (files) {
        if (direct_hit && target_is_dir && !target_selected) {
            gchar *tname = target_file ? g_file_get_basename(target_file) : NULL;
            g_printerr("dicons: move into folder %s\n", tname ? tname : "?");
            g_free(tname);
            move_files_into_dir(widget, files, target_file);
        } else if (!(direct_hit && target_is_dir)
            && !(target_selected && has_target)) {
            gint anchor_row = -1;
            if (has_target && target_path)
                anchor_row = gtk_tree_path_get_indices(target_path)[0];
            if (has_target && target_path)
                insert_after = insert_after_for_drop(iv, files, target_path, x);
            g_printerr("dicons: reorder anchor=%d after=%d\n",
                anchor_row, insert_after);
            reorder_rows(store, files, anchor_row, insert_after);
            order_save(GTK_TREE_MODEL(store));
            select_files_in_view(widget, files);
        }
    }
    g_list_free_full(files, g_object_unref);
    if (target_path)
        gtk_tree_path_free(target_path);
    if (target_file)
        g_object_unref(target_file);
}

static void drag_cursor_set(GtkWidget *widget, const gchar *name)
{
    GdkWindow *win = gtk_widget_get_window(widget);
    if (!win)
        return;
    GdkCursor *cursor = name
        ? gdk_cursor_new_from_name(gdk_window_get_display(win), name)
        : NULL;
    if (name && !cursor)
        cursor = gdk_cursor_new_from_name(gdk_window_get_display(win), "move");
    if (!name || cursor) {
        gdk_window_set_cursor(win, cursor);
        if (cursor)
            g_object_unref(cursor);
    }
}

static void drag_state_clear_visual(GtkWidget *widget, DesktopDrag *drag)
{
    drag->press_active = FALSE;
    drag->dragging = FALSE;
    drag_cursor_set(widget, NULL);
    if (drag->pixbuf) {
        g_object_unref(drag->pixbuf);
        drag->pixbuf = NULL;
    }
    gtk_widget_queue_draw(widget);
}

static gboolean icon_view_motion_cb(GtkWidget *widget, GdkEventMotion *event,
    gpointer user_data)
{
    (void) user_data;
    DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
    if (!drag || !drag->press_active)
        return FALSE;
    gint wx = 0;
    gint wy = 0;
    event_widget_pos(widget, (GdkEvent *) event, event->x, event->y,
        &wx, &wy);
    drag->cur_x = wx;
    drag->cur_y = wy;
    if (!drag->dragging) {
        gint dx = wx - drag->press_x;
        gint dy = wy - drag->press_y;
        if (dx * dx + dy * dy < 25)
            return FALSE;
        drag->dragging = TRUE;
        drag_cursor_set(widget, "grabbing");
        g_printerr("dicons: drag start at %d,%d\n", wx, wy);
    }
    gtk_widget_queue_draw(widget);
    return TRUE;
}

static gboolean icon_view_button_release_cb(GtkWidget *widget,
    GdkEventButton *event, gpointer user_data)
{
    (void) user_data;
    if (event->button != 1)
        return FALSE;
    DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
    if (!drag || !drag->press_active)
        return FALSE;
    gint wx = 0;
    gint wy = 0;
    event_widget_pos(widget, (GdkEvent *) event, event->x, event->y,
        &wx, &wy);
    drag->cur_x = wx;
    drag->cur_y = wy;
    gboolean was_dragging = drag->dragging;
    drag_state_clear_visual(widget, drag);
    if (!was_dragging)
        return FALSE;
    perform_internal_drop(widget, wx, wy);
    return FALSE;
}

static gboolean icon_view_grab_broken_cb(GtkWidget *widget,
    GdkEventGrabBroken *event, gpointer user_data)
{
    (void) event;
    (void) user_data;
    DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
    if (drag && drag->press_active)
        drag_state_clear_visual(widget, drag);
    return FALSE;
}

static gboolean icon_view_key_press_cb(GtkWidget *widget, GdkEventKey *event,
    gpointer user_data)
{
    (void) user_data;
    DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
    if (event->keyval == GDK_KEY_Escape && drag && drag->press_active) {
        drag_state_clear_visual(widget, drag);
        return TRUE;
    }
    return FALSE;
}

static gboolean icon_view_draw_cb(GtkWidget *widget, cairo_t *cr,
    gpointer user_data)
{
    (void) user_data;
    DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
    if (!drag || !drag->dragging)
        return FALSE;
    GtkIconView *iv = GTK_ICON_VIEW(widget);
    GtkTreeModel *model = gtk_icon_view_get_model(iv);

    if (model) {
        GList *files = selected_files(widget);
        GtkTreePath *target = NULL;
        gboolean after = FALSE;
        gboolean direct = FALSE;
        if (drop_target_at(iv, drag->cur_x, drag->cur_y, files, &target,
                &after, &direct) && target) {
            GdkRectangle cell;
            if (gtk_icon_view_get_cell_rect(iv, target, NULL, &cell)) {
                gboolean is_dir = FALSE;
                GFile *target_file = NULL;
                GtkTreeIter iter;
                if (gtk_tree_model_get_iter(model, &iter, target))
                    gtk_tree_model_get(model, &iter, COL_FILE, &target_file, -1);
                if (target_file) {
                    GFileInfo *info = g_file_query_info(target_file,
                        "standard::type", G_FILE_QUERY_INFO_NONE, NULL, NULL);
                    if (info) {
                        is_dir = g_file_info_get_file_type(info)
                            == G_FILE_TYPE_DIRECTORY;
                        g_object_unref(info);
                    }
                    g_object_unref(target_file);
                }
                cairo_save(cr);
                if (direct && is_dir) {
                    cairo_set_source_rgba(cr, 0.2, 0.2, 0.2, 0.20);
                    cairo_rectangle(cr, cell.x + 1.0, cell.y + 1.0,
                        cell.width - 2.0, cell.height - 2.0);
                    cairo_fill_preserve(cr);
                    cairo_set_source_rgba(cr, 0.67, 0.0, 0.0, 0.90);
                    cairo_set_line_width(cr, 2.0);
                    cairo_stroke(cr);
                } else {
                    gboolean ins_after = insert_after_for_drop(iv, files,
                        target, drag->cur_x);
                    gdouble lx = ins_after ? cell.x + cell.width - 1.0
                                           : cell.x + 1.0;
                    cairo_set_source_rgba(cr, 0.67, 0.0, 0.0, 0.90);
                    cairo_set_line_width(cr, 2.0);
                    cairo_move_to(cr, lx, cell.y);
                    cairo_line_to(cr, lx, cell.y + cell.height);
                    cairo_stroke(cr);
                }
                cairo_restore(cr);
            }
            gtk_tree_path_free(target);
        }
        g_list_free_full(files, g_object_unref);
    }

    if (drag->pixbuf) {
        gint w = gdk_pixbuf_get_width(drag->pixbuf);
        gint h = gdk_pixbuf_get_height(drag->pixbuf);
        cairo_save(cr);
        gdk_cairo_set_source_pixbuf(cr, drag->pixbuf,
            drag->cur_x - w / 2.0, drag->cur_y - h / 2.0);
        cairo_paint_with_alpha(cr, 0.75);
        cairo_restore(cr);
    }
    return FALSE;
}

static void drop_data_cb(GtkWidget *widget, GdkDragContext *context, gint x,
    gint y, GtkSelectionData *data, guint info, guint time, gpointer user_data)
{
    (void) info;
    GtkIconView *iv = GTK_ICON_VIEW(widget);
    GtkListStore *store = GTK_LIST_STORE(user_data);
    gboolean internal = (gtk_drag_get_source_widget(context) == widget);

    gpointer saved_x = g_object_get_data(G_OBJECT(widget), "drop-x");
    gpointer saved_y = g_object_get_data(G_OBJECT(widget), "drop-y");
    if (saved_x && saved_y) {
        x = GPOINTER_TO_INT(saved_x) - 1;
        y = GPOINTER_TO_INT(saved_y) - 1;
    }
    g_object_set_data(G_OBJECT(widget), "drop-x", NULL);
    g_object_set_data(G_OBJECT(widget), "drop-y", NULL);

    GtkTreePath *target_path = NULL;
    gboolean insert_after = FALSE;
    gboolean direct_hit = FALSE;
    gboolean has_target = drop_target_at(iv, x, y, NULL, &target_path,
        &insert_after, &direct_hit);
    GFile *target_file = NULL;
    if (has_target) {
        GtkTreeIter ti;
        if (gtk_tree_model_get_iter(GTK_TREE_MODEL(store), &ti, target_path))
            gtk_tree_model_get(GTK_TREE_MODEL(store), &ti, COL_FILE, &target_file, -1);
    }
    gboolean target_is_dir = FALSE;
    if (target_file) {
        GFileInfo *ti = g_file_query_info(target_file, "standard::type",
            G_FILE_QUERY_INFO_NONE, NULL, NULL);
        if (ti) {
            target_is_dir = g_file_info_get_file_type(ti) == G_FILE_TYPE_DIRECTORY;
            g_object_unref(ti);
        }
    }

    if (internal) {
        perform_internal_drop(widget, x, y);
        gtk_drag_finish(context, TRUE, FALSE, time);
    } else {
        GFile *dest_dir = (direct_hit && target_is_dir && target_file)
            ? g_object_ref(target_file)
            : g_file_new_for_path(desktop_dir());
        GdkDragAction action = gdk_drag_context_get_selected_action(context);
        if (action != GDK_ACTION_MOVE)
            action = GDK_ACTION_COPY;
        gchar *dest_path_dir = g_file_get_path(dest_dir);
        gchar **uris = gtk_selection_data_get_uris(data);
        gchar *error_msg = NULL;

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
                if (action == GDK_ACTION_MOVE) {
                    if (!g_file_move(src, dest, G_FILE_COPY_NOFOLLOW_SYMLINKS,
                            NULL, NULL, NULL, &err) && !error_msg)
                        error_msg = g_strdup(err ? err->message : "Move failed");
                } else {
                    if (!g_file_copy(src, dest, G_FILE_COPY_NONE,
                            NULL, NULL, NULL, &err) && !error_msg)
                        error_msg = g_strdup(err ? err->message : "Copy failed");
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
        reload_store(store);
        order_save(GTK_TREE_MODEL(store));
        g_object_unref(dest_dir);
        gtk_drag_finish(context, TRUE, action == GDK_ACTION_MOVE, time);
        if (error_msg) {
            show_error(widget, "File operation failed", error_msg);
            g_free(error_msg);
        }
    }

    if (target_path)
        gtk_tree_path_free(target_path);
    if (target_file)
        g_object_unref(target_file);
}

static gboolean drag_motion_cb(GtkWidget *widget, GdkDragContext *context,
    gint x, gint y, guint time, gpointer user_data)
{
    (void) x;
    (void) y;
    (void) user_data;
    GdkDragAction action;
    if (gtk_drag_get_source_widget(context) == widget) {
        action = GDK_ACTION_MOVE;
    } else {
        action = gdk_drag_context_get_suggested_action(context);
        if (action != GDK_ACTION_MOVE && action != GDK_ACTION_COPY)
            action = GDK_ACTION_COPY;
        if (action == GDK_ACTION_COPY
            && (gdk_drag_context_get_actions(context) & GDK_ACTION_COPY) == 0
            && (gdk_drag_context_get_actions(context) & GDK_ACTION_MOVE) != 0)
            action = GDK_ACTION_MOVE;
    }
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

/* --- dialogs and helpers -------------------------------------------------- */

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

/* --- inline rename (no dialog windows, Win98-like) ------------------------ */

static GtkTreePath *find_path_for_file(GtkWidget *icon_view, GFile *file)
{
    GtkTreeModel *model = gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view));
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(model, &iter);

    while (valid) {
        GFile *it_file = NULL;
        gtk_tree_model_get(model, &iter, COL_FILE, &it_file, -1);
        gboolean same = it_file && file && g_file_equal(file, it_file);
        if (it_file)
            g_object_unref(it_file);
        if (same)
            return gtk_tree_model_get_path(model, &iter);
        valid = gtk_tree_model_iter_next(model, &iter);
    }
    return NULL;
}

static void select_file_in_view(GtkWidget *icon_view, GFile *file)
{
    GtkIconView *iv = GTK_ICON_VIEW(icon_view);
    GtkTreePath *path = find_path_for_file(icon_view, file);
    if (!path)
        return;
    gtk_icon_view_unselect_all(iv);
    gtk_icon_view_select_path(iv, path);
    gtk_icon_view_set_cursor(iv, path, NULL, FALSE);
    gtk_tree_path_free(path);
}

static void set_desktop_edit_mode(GtkWidget *icon_view, gboolean editing)
{
    GtkWidget *top = gtk_widget_get_toplevel(icon_view);
    if (!GTK_IS_WINDOW(top))
        return;
    GtkWindow *win = GTK_WINDOW(top);
    if (editing) {
        gtk_layer_set_layer(win, GTK_LAYER_SHELL_LAYER_TOP);
        gtk_layer_set_keyboard_mode(win, GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE);
    } else {
        gtk_layer_set_keyboard_mode(win, GTK_LAYER_SHELL_KEYBOARD_MODE_NONE);
        gtk_layer_set_layer(win, GTK_LAYER_SHELL_LAYER_BOTTOM);
        gtk_window_set_focus(win, NULL);
    }
}

static void finish_inline_rename(GtkWidget *icon_view, gboolean commit)
{
    GtkWidget *entry = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "rename-entry"));
    GFile *file = g_object_steal_data(G_OBJECT(icon_view), "renaming-file");
    if (entry)
        gtk_widget_hide(entry);
    set_desktop_edit_mode(icon_view, FALSE);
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
                    show_error(icon_view, "A file with that name already exists", new_name);
                } else {
                    GFile *dest = g_file_new_for_path(new_path);
                    GError *err = NULL;
                    if (!g_file_move(file, dest, G_FILE_COPY_NONE, NULL, NULL, NULL, &err)) {
                        show_error(icon_view, "Failed to rename", err ? err->message : NULL);
                        if (err)
                            g_error_free(err);
                    } else {
                        reload_store(GTK_LIST_STORE(
                            gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view))));
                        order_save(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view)));
                        select_file_in_view(icon_view, dest);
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
    gtk_widget_grab_focus(icon_view);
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

static gboolean start_inline_rename(GtkWidget *icon_view, GFile *file)
{
    GtkWidget *entry = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "rename-entry"));
    if (!entry || !file)
        return FALSE;
    if (g_object_get_data(G_OBJECT(icon_view), "renaming-file"))
        finish_inline_rename(icon_view, FALSE);

    GtkTreePath *path = find_path_for_file(icon_view, file);
    if (!path)
        return FALSE;
    GtkIconView *iv = GTK_ICON_VIEW(icon_view);
    gtk_icon_view_unselect_all(iv);
    gtk_icon_view_select_path(iv, path);
    gtk_icon_view_set_cursor(iv, path, NULL, FALSE);

    GdkRectangle cell = { 0, 0, 96, 80 };
    gtk_icon_view_get_cell_rect(iv, path, NULL, &cell);
    gtk_tree_path_free(path);

    gint width = cell.width > 96 ? cell.width : 96;
    gint top = cell.y + cell.height - 24;
    if (top < cell.y)
        top = cell.y;
    gtk_widget_set_size_request(entry, width, -1);
    gtk_widget_set_margin_start(entry, cell.x);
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

    g_object_set_data_full(G_OBJECT(icon_view), "renaming-file",
        g_object_ref(file), g_object_unref);
    set_desktop_edit_mode(icon_view, TRUE);
    gtk_widget_show(entry);
    GtkWidget *toplevel = gtk_widget_get_toplevel(icon_view);
    if (GTK_IS_WINDOW(toplevel))
        gtk_window_set_focus(GTK_WINDOW(toplevel), entry);
    gtk_widget_grab_focus(entry);
    gtk_editable_select_region(GTK_EDITABLE(entry), 0, sel_end);
    return TRUE;
}

static void spawn_in_desktop(const gchar *bin, gboolean pass_dir, GtkWidget *parent)
{
    gchar *argv[3];
    argv[0] = (gchar *) bin;
    argv[1] = pass_dir ? (gchar *) desktop_dir() : NULL;
    argv[2] = NULL;
    GError *err = NULL;
    if (!g_spawn_async(desktop_dir(), argv, NULL, G_SPAWN_SEARCH_PATH,
            NULL, NULL, NULL, &err)) {
        show_error(parent, "Failed to launch application", err ? err->message : NULL);
        if (err)
            g_error_free(err);
    }
}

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

static void paste_from_clipboard(GtkWidget *widget)
{
    gchar **uris = gtk_clipboard_wait_for_uris(desktop_clipboard(widget));
    if (!uris)
        return;
    GtkTreeModel *model = gtk_icon_view_get_model(GTK_ICON_VIEW(widget));
    for (gchar **uri = uris; *uri; uri++) {
        GFile *src = g_file_new_for_uri(*uri);
        gchar *base_name = g_file_get_basename(src);
        gchar *dest_path = unique_dest_path(base_name);
        GFile *dest = g_file_new_for_path(dest_path);
        GError *err = NULL;
        if (cut_mode)
            g_file_move(src, dest, G_FILE_COPY_NONE, NULL, NULL, NULL, &err);
        else
            g_file_copy(src, dest, G_FILE_COPY_NONE, NULL, NULL, NULL, &err);
        if (err) {
            show_error(widget, "Failed to paste file", err->message);
            g_error_free(err);
        }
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
    reload_store(GTK_LIST_STORE(model));
}

/* --- context menu actions ------------------------------------------------- */

static void new_folder_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *icon_view = GTK_WIDGET(data);
    gchar *name = unique_name("New Folder", "");
    gchar *path = g_build_filename(desktop_dir(), name, NULL);
    if (g_file_test(path, G_FILE_TEST_EXISTS)) {
        show_error(icon_view, "A file with that name already exists", name);
    } else if (g_mkdir_with_parents(path, 0755) != 0) {
        show_error(icon_view, "Failed to create folder", g_strerror(errno));
    } else {
        GFile *file = g_file_new_for_path(path);
        reload_store(GTK_LIST_STORE(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view))));
        order_save(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view)));
        select_file_in_view(icon_view, file);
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
static const gchar html_content[] =
    "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n"
    "<title>New page</title>\n</head>\n<body>\n</body>\n</html>\n";
static const gchar css_content[] = "/* New stylesheet */\n";
static const gchar sh_content[] = "#!/usr/bin/env bash\n\n";

static const CreateFileSpec create_specs[] = {
    { "Text File (.txt)", "New Text", ".txt", (const unsigned char *) "", 0 },
    { "PNG Image (.png)", "New Image", ".png", png_1x1, sizeof(png_1x1) },
    { "Markdown (.md)", "New Document", ".md", (const unsigned char *) md_content, sizeof(md_content) - 1 },
    { "JSON (.json)", "New File", ".json", (const unsigned char *) json_content, sizeof(json_content) - 1 },
    { "HTML (.html)", "New Page", ".html", (const unsigned char *) html_content, sizeof(html_content) - 1 },
    { "CSS (.css)", "New Stylesheet", ".css", (const unsigned char *) css_content, sizeof(css_content) - 1 },
    { "Shell Script (.sh)", "New Script", ".sh", (const unsigned char *) sh_content, sizeof(sh_content) - 1 },
};

static void new_typed_file_cb(GtkWidget *item, gpointer data)
{
    const CreateFileSpec *spec = (const CreateFileSpec *) data;
    GtkWidget *icon_view = GTK_WIDGET(g_object_get_data(G_OBJECT(item), "icon_view"));
    if (!icon_view || !spec)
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
        show_error(icon_view, "Failed to create file", err->message);
        g_error_free(err);
    } else {
        reload_store(GTK_LIST_STORE(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view))));
        order_save(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view)));
        select_file_in_view(icon_view, file);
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
    spawn_in_desktop(TERMINAL_BIN, FALSE, GTK_WIDGET(data));
}

static void open_fm_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    spawn_in_desktop(FILE_MANAGER_BIN, TRUE, GTK_WIDGET(data));
}

static void open_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *icon_view = GTK_WIDGET(data);
    GFile *file = first_selected_file(icon_view);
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
    GtkWidget *icon_view = GTK_WIDGET(data);
    GFile *file = first_selected_file(icon_view);
    if (!file)
        return;
    start_inline_rename(icon_view, file);
    g_object_unref(file);
}

static void trash_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *icon_view = GTK_WIDGET(data);
    GList *files = selected_files(icon_view);
    for (GList *l = files; l; l = l->next) {
        GError *err = NULL;
        if (!g_file_trash(G_FILE(l->data), NULL, &err)) {
            show_error(icon_view, "Failed to move to Trash", err ? err->message : NULL);
            if (err)
                g_error_free(err);
        }
    }
    g_list_free_full(files, g_object_unref);
    reload_store(GTK_LIST_STORE(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view))));
}

static void delete_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *icon_view = GTK_WIDGET(data);
    GList *files = selected_files(icon_view);
    if (!files)
        return;
    guint n = g_list_length(files);
    gchar *msg = g_strdup_printf("Delete %u item(s) permanently?", n);
    gboolean ok = confirm_dialog(icon_view, msg);
    g_free(msg);
    if (ok) {
        for (GList *l = files; l; l = l->next) {
            GError *err = NULL;
            if (!g_file_delete(G_FILE(l->data), NULL, &err)) {
                show_error(icon_view, "Failed to delete", err ? err->message : NULL);
                if (err)
                    g_error_free(err);
            }
        }
        reload_store(GTK_LIST_STORE(gtk_icon_view_get_model(GTK_ICON_VIEW(icon_view))));
    }
    g_list_free_full(files, g_object_unref);
}

static void properties_cb(GtkWidget *item, gpointer data)
{
    (void) item;
    GtkWidget *icon_view = GTK_WIDGET(data);
    GFile *file = first_selected_file(icon_view);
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

static void hide_desktop_menu(GtkWidget *icon_view)
{
    GtkWidget *box = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-box"));
    if (box)
        gtk_widget_hide(box);
}

static void menu_action_proxy(GtkButton *button, gpointer user_data)
{
    MenuAction *action = (MenuAction *) user_data;
    GtkWidget *icon_view = GTK_WIDGET(g_object_get_data(G_OBJECT(button), "icon_view"));
    if (icon_view)
        hide_desktop_menu(icon_view);
    if (action && action->cb) {
        void (*fn)(GtkWidget *, gpointer) = (void (*)(GtkWidget *, gpointer)) action->cb;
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
    gpointer data, GtkWidget *icon_view)
{
    GtkWidget *button = gtk_model_button_new();
    g_object_set(button, "text", label, NULL);
    g_object_set_data(G_OBJECT(button), "icon_view", icon_view);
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

static void menu_fill_common(GtkWidget *box, GtkWidget *icon_view)
{
    GtkWidget *stack = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-stack"));
    menu_page_button_add(box, "Create", "create", stack);
    menu_sep_add(box);
    menu_button_add(box, "Paste", G_CALLBACK(paste_cb), icon_view, icon_view);
    menu_sep_add(box);
    menu_button_add(box, "Open Terminal Here", G_CALLBACK(terminal_here_cb), icon_view, icon_view);
    menu_button_add(box, "Open in File Manager", G_CALLBACK(open_fm_cb), icon_view, icon_view);
}

static void menu_fill_create(GtkWidget *box, GtkWidget *icon_view)
{
    GtkWidget *stack = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-stack"));
    menu_page_button_add(box, "< Back", "main", stack);
    menu_sep_add(box);
    menu_button_add(box, "Folder", G_CALLBACK(new_folder_cb), icon_view, icon_view);
    for (guint i = 0; i < G_N_ELEMENTS(create_specs); i++) {
        GtkWidget *button = gtk_model_button_new();
        g_object_set(button, "text", create_specs[i].label, NULL);
        g_object_set_data(G_OBJECT(button), "icon_view", icon_view);
        MenuAction *action = g_new0(MenuAction, 1);
        action->cb = G_CALLBACK(new_typed_file_cb);
        action->data = (gpointer) &create_specs[i];
        g_object_set_data_full(G_OBJECT(button), "menu-action", action, g_free);
        g_signal_connect(button, "clicked", G_CALLBACK(menu_action_proxy), action);
        gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
    }
}

static void menu_fill_item(GtkWidget *box, GtkWidget *icon_view)
{
    menu_button_add(box, "Open", G_CALLBACK(open_cb), icon_view, icon_view);
    menu_sep_add(box);
    menu_button_add(box, "Copy", G_CALLBACK(copy_cb), icon_view, icon_view);
    menu_button_add(box, "Cut", G_CALLBACK(cut_cb), icon_view, icon_view);
    menu_sep_add(box);
    menu_button_add(box, "Rename...", G_CALLBACK(rename_cb), icon_view, icon_view);
    menu_button_add(box, "Move to Trash", G_CALLBACK(trash_cb), icon_view, icon_view);
    menu_button_add(box, "Delete", G_CALLBACK(delete_cb), icon_view, icon_view);
    menu_sep_add(box);
    menu_button_add(box, "Properties", G_CALLBACK(properties_cb), icon_view, icon_view);
}

static void show_desktop_menu(GtkWidget *icon_view, gboolean item,
    gint x, gint y)
{
    GtkWidget *menu_box = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-box"));
    GtkWidget *stack = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-stack"));
    GtkWidget *main_box = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-main"));
    GtkWidget *create_box = GTK_WIDGET(g_object_get_data(G_OBJECT(icon_view), "menu-create"));
    if (!menu_box || !stack || !main_box || !create_box)
        return;

    menu_clear_box(main_box);
    menu_clear_box(create_box);
    if (item) {
        menu_fill_item(main_box, icon_view);
    } else {
        menu_fill_common(main_box, icon_view);
        menu_fill_create(create_box, icon_view);
    }
    gtk_stack_set_visible_child_name(GTK_STACK(stack), "main");
    gtk_widget_set_margin_start(menu_box, x);
    gtk_widget_set_margin_top(menu_box, y);
    gtk_widget_show_all(menu_box);
}

static gboolean icon_view_button_press_cb(GtkWidget *widget, GdkEventButton *event,
    gpointer user_data)
{
    (void) user_data;
    if (g_object_get_data(G_OBJECT(widget), "renaming-file"))
        finish_inline_rename(widget, TRUE);
    GtkWidget *menu_box = GTK_WIDGET(g_object_get_data(G_OBJECT(widget), "menu-box"));
    if (menu_box && gtk_widget_get_visible(menu_box))
        gtk_widget_hide(menu_box);
    if (event->type != GDK_BUTTON_PRESS)
        return FALSE;

    GtkIconView *iv = GTK_ICON_VIEW(widget);
    gint wx = 0;
    gint wy = 0;
    event_widget_pos(widget, (GdkEvent *) event, event->x, event->y, &wx, &wy);
    if (event->button == 1) {
        DesktopDrag *drag = g_object_get_data(G_OBJECT(widget), "drag-state");
        if (drag) {
            drag_state_clear_visual(widget, drag);
            drag->press_x = wx;
            drag->press_y = wy;
            drag->cur_x = wx;
            drag->cur_y = wy;
            GtkTreePath *p = icon_path_at_widget_pos(iv, wx, wy);
            if (p) {
                drag->press_active = TRUE;
                GtkTreeModel *model = gtk_icon_view_get_model(iv);
                GtkTreeIter iter;
                if (model && gtk_tree_model_get_iter(model, &iter, p))
                    gtk_tree_model_get(model, &iter, COL_PIXBUF,
                        &drag->pixbuf, -1);
                gtk_tree_path_free(p);
            }
        }
        return FALSE;
    }
    if (event->button != 3)
        return FALSE;

    GtkTreePath *path = icon_path_at_widget_pos(iv, wx, wy);
    if (path) {
        if (!gtk_icon_view_path_is_selected(iv, path)) {
            gtk_icon_view_unselect_all(iv);
            gtk_icon_view_select_path(iv, path);
        }
        gtk_icon_view_set_cursor(iv, path, NULL, FALSE);
        gtk_tree_path_free(path);
        show_desktop_menu(widget, TRUE, wx, wy);
    } else {
        gtk_icon_view_unselect_all(iv);
        show_desktop_menu(widget, FALSE, wx, wy);
    }
    return TRUE;
}
/* --- window --------------------------------------------------------------- */

static GtkListStore *create_desktop_list(void)
{
    GtkListStore *store;
    GFile *dir_file;
    GFileMonitor *monitor;

    store = gtk_list_store_new(NUM_COLS,
        GDK_TYPE_PIXBUF,
        G_TYPE_STRING,
        G_TYPE_FILE);

    dir_file = g_file_new_for_path(desktop_dir());
    monitor = g_file_monitor_directory(dir_file, G_FILE_MONITOR_NONE, NULL, NULL);
    if (monitor)
        g_signal_connect(monitor, "changed", G_CALLBACK(file_changed_cb), store);
    g_object_unref(dir_file);
    reload_store(store);
    return store;
}

static GtkWidget *window_new(GtkApplication *app, GtkListStore *model)
{
    GtkWidget *window;
    GtkWidget *icon_view;

    window = gtk_application_window_new(app);
    gtk_window_set_title(GTK_WINDOW(window), "Desktop");

    gtk_layer_init_for_window(GTK_WINDOW(window));
    gtk_layer_set_namespace(GTK_WINDOW(window), "desktop-icons");
    gtk_layer_set_layer(GTK_WINDOW(window), GTK_LAYER_SHELL_LAYER_BOTTOM);
    for (int anchor = 0; anchor < 4; anchor++)
        gtk_layer_set_anchor(GTK_WINDOW(window), anchor, 1);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_TOP, 20);

    icon_view = gtk_icon_view_new_with_model(GTK_TREE_MODEL(model));

    GdkRGBA transparent = { 0, 0, 0, 0 };
    gtk_widget_override_background_color(icon_view, GTK_STATE_FLAG_NORMAL, &transparent);
    gtk_widget_override_background_color(window, GTK_STATE_FLAG_NORMAL, &transparent);

    gtk_icon_view_set_item_width(GTK_ICON_VIEW(icon_view), 96);
    gtk_icon_view_set_selection_mode(GTK_ICON_VIEW(icon_view), GTK_SELECTION_MULTIPLE);
    gtk_icon_view_set_text_column(GTK_ICON_VIEW(icon_view), COL_DISPLAY_NAME);
    gtk_icon_view_set_pixbuf_column(GTK_ICON_VIEW(icon_view), COL_PIXBUF);

    gtk_drag_dest_set(icon_view, 0, targets, G_N_ELEMENTS(targets),
        GDK_ACTION_COPY | GDK_ACTION_MOVE);

    DesktopDrag *drag_state = g_new0(DesktopDrag, 1);
    g_object_set_data_full(G_OBJECT(icon_view), "drag-state", drag_state,
        drag_state_free);
    gtk_widget_add_events(icon_view,
        GDK_POINTER_MOTION_MASK | GDK_BUTTON1_MOTION_MASK | GDK_BUTTON_RELEASE_MASK);

    g_signal_connect(icon_view, "item-activated", G_CALLBACK(activate_cb), model);
    g_signal_connect(icon_view, "drag-data-received", G_CALLBACK(drop_data_cb), model);
    g_signal_connect(icon_view, "drag-data-get", G_CALLBACK(drag_data_cb), model);
    g_signal_connect(icon_view, "drag-motion", G_CALLBACK(drag_motion_cb), NULL);
    g_signal_connect(icon_view, "drag-drop", G_CALLBACK(drag_drop_cb), NULL);
    g_signal_connect(icon_view, "motion-notify-event",
        G_CALLBACK(icon_view_motion_cb), NULL);
    g_signal_connect(icon_view, "button-release-event",
        G_CALLBACK(icon_view_button_release_cb), NULL);
    g_signal_connect(icon_view, "button-press-event",
        G_CALLBACK(icon_view_button_press_cb), NULL);
    g_signal_connect(icon_view, "grab-broken-event",
        G_CALLBACK(icon_view_grab_broken_cb), NULL);
    g_signal_connect(icon_view, "key-press-event",
        G_CALLBACK(icon_view_key_press_cb), NULL);
    g_signal_connect_after(icon_view, "draw",
        G_CALLBACK(icon_view_draw_cb), NULL);

    GtkWidget *overlay = gtk_overlay_new();
    GtkWidget *menu_box = gtk_event_box_new();
    gtk_event_box_set_visible_window(GTK_EVENT_BOX(menu_box), TRUE);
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
    g_object_set_data(G_OBJECT(icon_view), "menu-box", menu_box);
    g_object_set_data(G_OBJECT(icon_view), "menu-stack", menu_stack);
    g_object_set_data(G_OBJECT(icon_view), "menu-main", menu_main);
    g_object_set_data(G_OBJECT(icon_view), "menu-create", menu_create);

    GtkWidget *rename_entry = gtk_entry_new();
    gtk_widget_set_name(rename_entry, "win98-rename-entry");
    gtk_widget_set_halign(rename_entry, GTK_ALIGN_START);
    gtk_widget_set_valign(rename_entry, GTK_ALIGN_START);
    gtk_widget_set_no_show_all(rename_entry, TRUE);
    gtk_widget_hide(rename_entry);
    g_signal_connect(rename_entry, "activate",
        G_CALLBACK(rename_entry_activate_cb), icon_view);
    g_signal_connect(rename_entry, "focus-out-event",
        G_CALLBACK(rename_entry_focus_out_cb), icon_view);
    g_signal_connect(rename_entry, "key-press-event",
        G_CALLBACK(rename_entry_key_press_cb), icon_view);
    g_object_set_data(G_OBJECT(icon_view), "rename-entry", rename_entry);

    gtk_container_add(GTK_CONTAINER(overlay), icon_view);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), menu_box);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), rename_entry);
    gtk_container_add(GTK_CONTAINER(window), overlay);
    gtk_widget_grab_focus(icon_view);
    gtk_widget_show_all(window);
    gtk_widget_hide(menu_box);
    gtk_widget_hide(rename_entry);
    return window;
}

static void activate(GtkApplication *app, gpointer user_data)
{
    (void) user_data;
    GtkListStore *model;
    GdkDisplay *display = gdk_display_get_default();

    theme = gtk_icon_theme_get_default();
    model = create_desktop_list();

    for (int i = 0; i < gdk_display_get_n_monitors(display); i++) {
        GdkMonitor *monitor = gdk_display_get_monitor(display, i);
        GtkWidget *window = window_new(app, model);
        gtk_layer_set_monitor(GTK_WINDOW(window), monitor);
    }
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
    return status;
}
