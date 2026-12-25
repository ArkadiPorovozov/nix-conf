/*
 * wswitcher - Win98-style workspace switcher overlay for Niri.
 *
 * GTK3 + gtk-layer-shell (layer TOP, anchored to the right edge and
 * vertically centered, never takes keyboard focus). Reads the Niri IPC
 * event stream and shows a compact vertical list for a short time whenever
 * the focused workspace changes:
 *   - every workspace has its number; the focused one is inverted;
 *   - nine named workspaces always exist, so even empty ones can be switched
 *     to with Mod+1..9, Mod+U/I or Mod+Tab;
 *   - only workspaces that really contain windows list those windows;
 *   - empty workspaces show just their number and nothing else.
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

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define PANEL_MIN_W 176
#define PANEL_MAX_W 300
#define PANEL_BORDER 1
#define PANEL_PAD_X 6
#define HEADER_H 22
#define WS_ROW_H 24
#define WS_ROW_GAP 2
#define WIN_ROW_H 20
#define MAX_WINDOWS_DEFAULT 5
#define SHOW_MS 1800
#define RECONNECT_MS 2000
#define MAX_READ_BUFFER (1024 * 1024)
#define EDGE_MARGIN_RIGHT 10

#define FONT_HEADER "Monocraft 10"
#define FONT_WS "Monocraft 12"
#define FONT_WIN "Monocraft 11"

/* Win98Dark palette (themes/win98-standard.nix). */
#define COL_BG 0x101010
#define COL_BG2 0x1a1a1a
#define COL_BG3 0x242424
#define COL_FG 0xffffff
#define COL_DIM 0xa0a0a0
#define COL_BLIGHT 0x3a3a3a
#define COL_BLACK 0x000000
#define COL_MID 0x555555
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
} WinInfo;

typedef struct {
    GtkWidget *window;
    GtkWidget *canvas;
    GdkDisplay *display;
    GdkMonitor *monitor;

    GPtrArray *workspaces;
    GPtrArray *windows;

    int panel_w;
    int panel_h;
    int win_limit;

    gboolean has_state;
    guint64 last_focused;

    int fd;
    guint watch_id;
    guint reconnect_id;
    guint hide_id;
    GByteArray *inbuf;
} Switcher;

static void refresh_popup(Switcher *s);
static void show_popup(Switcher *s);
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

static gint win_cmp(gconstpointer a, gconstpointer b)
{
    const WinInfo *wa = *(WinInfo * const *) a;
    const WinInfo *wb = *(WinInfo * const *) b;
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

static GPtrArray *windows_for_workspace(Switcher *s, guint64 workspace_id)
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

static char *workspace_label(const WsInfo *ws, guint position)
{
    if (ws->idx > 0)
        return g_strdup_printf("%" G_GUINT64_FORMAT, ws->idx);
    if (ws->name && ws->name[0] != '\0')
        return g_strdup(ws->name);
    return g_strdup_printf("%u", position);
}

static char *window_title(const WinInfo *win)
{
    if (win->title && win->title[0] != '\0')
        return g_strdup(win->title);
    if (win->app_id && win->app_id[0] != '\0')
        return g_strdup(win->app_id);
    return g_strdup("window");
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

static void compute_layout(Switcher *s, int *out_w, int *out_h, int *out_limit)
{
    int max_w = PANEL_MIN_W;
    int tw = 0, th = 0;
    measure_text(s->canvas, "Workspaces", FONT_HEADER, &tw, &th);
    max_w = MAX(max_w, tw + 2 * (PANEL_BORDER + PANEL_PAD_X) + 8);

    GPtrArray *vis = visible_workspaces(s);
    GArray *counts = g_array_new(FALSE, FALSE, sizeof(guint));

    for (guint i = 0; i < vis->len; i++) {
        WsInfo *ws = g_ptr_array_index(vis, i);
        char *label = workspace_label(ws, i + 1);
        measure_text(s->canvas, label, FONT_WS, &tw, &th);
        max_w = MAX(max_w, tw + 2 * (PANEL_BORDER + PANEL_PAD_X) + 16);
        g_free(label);

        guint count = 0;
        if (s->windows) {
            for (guint j = 0; j < s->windows->len; j++) {
                WinInfo *win = g_ptr_array_index(s->windows, j);
                if (!win->has_workspace || win->workspace_id != ws->id)
                    continue;
                count++;
                char *title = window_title(win);
                measure_text(s->canvas, title, FONT_WIN, &tw, &th);
                max_w = MAX(max_w, tw + 2 * (PANEL_BORDER + PANEL_PAD_X) + 28);
                g_free(title);
            }
        }
        g_array_append_val(counts, count);
    }

    int w = CLAMP(max_w, PANEL_MIN_W, PANEL_MAX_W);

    GdkRectangle geo = { 0, 0, 1366, 768 };
    if (s->monitor) {
        GdkRectangle mgeo;
        gdk_monitor_get_geometry(s->monitor, &mgeo);
        if (mgeo.width > 0 && mgeo.height > 0)
            geo = mgeo;
    }
    int avail_h = MAX(120, geo.height - 32);
    int limit = MAX_WINDOWS_DEFAULT;
    int h = 0;

    for (;;) {
        h = PANEL_BORDER + HEADER_H + 4;
        for (guint i = 0; i < vis->len; i++) {
            guint count = g_array_index(counts, guint, i);
            guint shown = MIN(count, (guint) limit);
            h += WS_ROW_H + WS_ROW_GAP;
            h += (int) shown * WIN_ROW_H;
            if (count > shown)
                h += WIN_ROW_H;
        }
        h += 2 + PANEL_BORDER;
        if (h <= avail_h || limit <= 1)
            break;
        limit--;
    }

    g_array_unref(counts);
    g_ptr_array_unref(vis);

    *out_w = w;
    *out_h = h;
    *out_limit = limit;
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

    /* Panel background. */
    set_rgb(cr, COL_BG2);
    cairo_rectangle(cr, 0, 0, w, h);
    cairo_fill(cr);

    /* Header strip. */
    set_rgb(cr, COL_BG3);
    cairo_rectangle(cr, PANEL_BORDER, PANEL_BORDER,
        w - 2 * PANEL_BORDER, HEADER_H);
    cairo_fill(cr);
    set_rgb(cr, COL_BLIGHT);
    cairo_rectangle(cr, PANEL_BORDER, PANEL_BORDER + HEADER_H - 1,
        w - 2 * PANEL_BORDER, 1);
    cairo_fill(cr);

    int tw = 0, th = 0;
    measure_text(widget, "Workspaces", FONT_HEADER, &tw, &th);
    draw_text(widget, cr, "Workspaces", FONT_HEADER,
        PANEL_BORDER + PANEL_PAD_X + 2,
        PANEL_BORDER + (HEADER_H - th) / 2, COL_DIM, 0);

    GPtrArray *vis = visible_workspaces(s);
    WsInfo *focused = focused_workspace(s);
    int inner_x = PANEL_BORDER + PANEL_PAD_X;
    int inner_w = w - 2 * inner_x;
    int y = PANEL_BORDER + HEADER_H + 4;

    for (guint i = 0; i < vis->len; i++) {
        WsInfo *ws = g_ptr_array_index(vis, i);
        GPtrArray *wins = windows_for_workspace(s, ws->id);
        gboolean active = focused ? (ws->id == focused->id) : ws->is_active;
        gboolean occupied = wins->len > 0;
        gboolean urgent = ws->is_urgent;

        /* Workspace row: active is an inverted white bar (no blue). */
        set_rgb(cr, active ? COL_FG : COL_BG3);
        cairo_rectangle(cr, inner_x, y, inner_w, WS_ROW_H);
        cairo_fill(cr);
        if (!active) {
            set_rgb(cr, COL_BLIGHT);
            cairo_set_line_width(cr, 1.0);
            cairo_rectangle(cr, inner_x + 0.5, y + 0.5,
                inner_w - 1.0, WS_ROW_H - 1.0);
            cairo_stroke(cr);
        }
        if (urgent) {
            set_rgb(cr, COL_RED);
            cairo_rectangle(cr, inner_x, y, 3, WS_ROW_H);
            cairo_fill(cr);
        }

        char *label = workspace_label(ws, i + 1);
        measure_text(widget, label, FONT_WS, &tw, &th);
        guint32 number_color;
        if (active)
            number_color = COL_BLACK;
        else if (urgent)
            number_color = COL_RED2;
        else if (occupied)
            number_color = COL_FG;
        else
            number_color = COL_DIM;
        draw_text(widget, cr, label, FONT_WS, inner_x + 9,
            y + (WS_ROW_H - th) / 2, number_color, 0);
        g_free(label);
        y += WS_ROW_H;

        /* Windows are listed only when this workspace really has them. */
        if (wins->len > 0) {
            guint limit = s->win_limit > 0 ? (guint) s->win_limit : 1;
            guint shown = wins->len < limit ? wins->len : limit;

            for (guint j = 0; j < shown; j++) {
                WinInfo *win = g_ptr_array_index(wins, j);
                char *title = window_title(win);
                gboolean win_active = ws->has_active_window
                    ? (win->id == ws->active_window_id) : win->is_focused;
                guint32 title_color;
                guint32 marker_color;
                if (win->is_urgent) {
                    title_color = COL_RED2;
                    marker_color = COL_RED2;
                } else if (win_active) {
                    title_color = COL_FG;
                    marker_color = COL_FG;
                } else {
                    title_color = COL_DIM;
                    marker_color = COL_MID;
                }

                set_rgb(cr, marker_color);
                cairo_rectangle(cr, inner_x + 9,
                    y + (WIN_ROW_H - 4) / 2, 4, 4);
                cairo_fill(cr);

                measure_text(widget, title, FONT_WIN, &tw, &th);
                draw_text(widget, cr, title, FONT_WIN, inner_x + 18,
                    y + (WIN_ROW_H - th) / 2, title_color, inner_w - 22);
                g_free(title);
                y += WIN_ROW_H;
            }

            if (wins->len > shown) {
                char *more = g_strdup_printf("+%u more", wins->len - shown);
                measure_text(widget, more, FONT_WIN, &tw, &th);
                draw_text(widget, cr, more, FONT_WIN, inner_x + 18,
                    y + (WIN_ROW_H - th) / 2, COL_DIM, inner_w - 22);
                g_free(more);
                y += WIN_ROW_H;
            }
        }

        g_ptr_array_unref(wins);
        y += WS_ROW_GAP;
    }
    g_ptr_array_unref(vis);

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
    int w = 0, h = 0, limit = 1;
    compute_layout(s, &w, &h, &limit);
    s->panel_w = w;
    s->panel_h = h;
    s->win_limit = limit;

    GdkRectangle geo = { 0, 0, 1366, 768 };
    if (s->monitor) {
        GdkRectangle mgeo;
        gdk_monitor_get_geometry(s->monitor, &mgeo);
        if (mgeo.width > 0 && mgeo.height > 0)
            geo = mgeo;
    }
    /* Margins are relative to this layer surface's monitor. The window is
     * anchored to all four edges, so the compositor itself sizes it to the
     * area between the margins. Margins add up to the exact panel w x h:
     * right-aligned 10 px from the edge and centered vertically. */
    int right_margin = EDGE_MARGIN_RIGHT;
    int left_margin = MAX(0, geo.width - w - right_margin);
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

static void show_popup(Switcher *s)
{
    if (!s->window)
        return;
    refresh_popup(s);
    gtk_widget_show(s->window);
    refresh_popup(s);
    if (s->hide_id != 0)
        g_source_remove(s->hide_id);
    s->hide_id = g_timeout_add(SHOW_MS, hide_popup_cb, s);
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

    if (switched) {
        show_popup(s);
    } else if (s->window && gtk_widget_get_visible(s->window)) {
        refresh_popup(s);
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
            return;
        }
    }
    g_ptr_array_add(s->windows, win);
}

static void remove_window(Switcher *s, guint64 id)
{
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
    s->inbuf = g_byte_array_new();
    s->display = gdk_display_get_default();
    s->monitor = gdk_display_get_primary_monitor(s->display);
    if (!s->monitor && gdk_display_get_n_monitors(s->display) > 0)
        s->monitor = gdk_display_get_monitor(s->display, 0);
    s->win_limit = MAX_WINDOWS_DEFAULT;

    install_css();

    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Workspace switcher");
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_resizable(GTK_WINDOW(window), FALSE);
    gtk_window_set_skip_taskbar_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_skip_pager_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_accept_focus(GTK_WINDOW(window), FALSE);
    gtk_window_set_focus_on_map(GTK_WINDOW(window), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(window), PANEL_MIN_W, 80);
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
    /* All edges anchored: margins set in refresh_popup() pin the panel to
     * the right edge and center it vertically on the monitor. */
    for (int edge = 0; edge < 4; edge++)
        gtk_layer_set_anchor(GTK_WINDOW(window), edge, TRUE);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_RIGHT, EDGE_MARGIN_RIGHT);
    gtk_layer_set_margin(GTK_WINDOW(window),
        GTK_LAYER_SHELL_EDGE_TOP, 100);
    if (s->monitor)
        gtk_layer_set_monitor(GTK_WINDOW(window), s->monitor);

    GtkWidget *canvas = gtk_drawing_area_new();
    gtk_widget_set_name(canvas, "win98-wswitcher-canvas");
    gtk_widget_set_app_paintable(canvas, TRUE);
    if (visual)
        gtk_widget_set_visual(canvas, visual);
    gtk_widget_set_size_request(canvas, PANEL_MIN_W, 80);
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
    /* Stay hidden until the first real workspace switch. */
    gtk_widget_hide(window);
    return s;
}

int main(int argc, char **argv)
{
    gtk_init(&argc, &argv);

    Switcher *s = switcher_new();
    niri_connect(s);
    gtk_main();

    niri_disconnect(s, FALSE, FALSE);
    if (s->reconnect_id != 0)
        g_source_remove(s->reconnect_id);
    g_ptr_array_unref(s->workspaces);
    g_ptr_array_unref(s->windows);
    g_byte_array_unref(s->inbuf);
    g_free(s);
    return 0;
}
