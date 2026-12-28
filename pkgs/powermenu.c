/*
 * win98-powermenu - Win98-style shutdown dialog for Niri.
 *
 * GTK3 + gtk-layer-shell (layer OVERLAY, full-screen transparent surface).
 * Opens centered on Mod+Shift+Delete; repeating the same combo closes the
 * already-open dialog through a short-lived UNIX socket (the process exits
 * when the dialog hides, so there is no idle daemon and updates always take
 * effect next launch).
 *
 * Restart needs one confirmation click (label turns red, next activation
 * reboots). Shut Down needs two confirmations: first turns "Shut Down" red,
 * second turns it into red "Request Shut Down", and only the third activation
 * runs poweroff. Changing the selected option or closing resets the confirm.
 *
 * Palette/font follow themes/win98-standard.nix (Win98Dark, Monocraft):
 * square elements, no blue, grey non-bold title bar, thin close x, dashed
 * white focus rectangle.
 */
#define _GNU_SOURCE

#include <gtk/gtk.h>
#include <gtk-layer-shell/gtk-layer-shell.h>
#include <glib-unix.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef NOCTALIA_BIN
#define NOCTALIA_BIN "noctalia"
#endif
#ifndef NIRI_BIN
#define NIRI_BIN "niri"
#endif
#ifndef SYSTEMCTL_BIN
#define SYSTEMCTL_BIN "systemctl"
#endif

#define DLG_W 384
#define TITLE_H 26
#define DLG_PAD 18
#define PROMPT_H 20
#define PROMPT_GAP 12
#define ROW_H 26
#define ROW_GAP 2
#define ROWS_GAP 16
#define BTN_W 76
#define BTN_H 26
#define BTN_GAP 8
#define CLOSE_W 28
#define N_OPTIONS 5

#define FONT_TITLE "Monocraft 12"
#define FONT_BODY "Monocraft 12"
#define FONT_BUTTON "Monocraft 11"

/* Win98Dark palette (themes/win98-standard.nix). */
#define COL_BG 0x101010
#define COL_BG2 0x1a1a1a
#define COL_BG3 0x242424
#define COL_FG 0xffffff
#define COL_DIM 0xa0a0a0
#define COL_BLIGHT 0x3a3a3a
#define COL_BLACK 0x000000
#define COL_RED2 0xff5555
#define COL_CLOSE 0x7a0d0d

static const char *const option_labels[N_OPTIONS] = {
    "Lock",
    "Log Off",
    "Suspend",
    "Restart",
    "Shut Down",
};

typedef struct {
    GtkWidget *window;
    GtkWidget *canvas;

    int selected;
    int confirm; /* 0 = idle, 1 = first warning, 2 = shutdown request */
    int hover_row;
    int hover_close;
    int hover_btn; /* 0 = none, 1 = OK, 2 = Cancel */

    int sock_fd;
    guint sock_watch;
} PowerMenu;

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

static void compute_geometry(PowerMenu *m, int *out_x, int *out_y,
    int *out_w, int *out_h)
{
    int aw = 0, ah = 0;
    if (m->canvas) {
        aw = gtk_widget_get_allocated_width(m->canvas);
        ah = gtk_widget_get_allocated_height(m->canvas);
    }
    if (aw <= 1 || ah <= 1) {
        GdkDisplay *display = gdk_display_get_default();
        GdkMonitor *monitor = display ? gdk_display_get_primary_monitor(display) : NULL;
        if (!monitor && display && gdk_display_get_n_monitors(display) > 0)
            monitor = gdk_display_get_monitor(display, 0);
        GdkRectangle geo = { 0, 0, 1280, 720 };
        if (monitor) {
            GdkRectangle mg;
            gdk_monitor_get_geometry(monitor, &mg);
            if (mg.width > 0 && mg.height > 0)
                geo = mg;
        }
        aw = geo.width;
        ah = geo.height;
    }

    int rows_h = N_OPTIONS * ROW_H + (N_OPTIONS - 1) * ROW_GAP;
    int dh = TITLE_H + DLG_PAD + PROMPT_H + PROMPT_GAP + rows_h
        + ROWS_GAP + BTN_H + DLG_PAD;
    int dw = MIN(DLG_W, MAX(260, aw - 32));
    *out_w = dw;
    *out_h = dh;
    *out_x = MAX(0, (aw - dw) / 2);
    *out_y = MAX(0, (ah - dh) / 2);
}

static int row_y_at(int dy, int index)
{
    return dy + TITLE_H + DLG_PAD + PROMPT_H + PROMPT_GAP
        + index * (ROW_H + ROW_GAP);
}

static void button_rects(int dx, int dy, int dw, int dh,
    int *ok_x, int *cancel_x, int *btn_y)
{
    int by = dy + dh - DLG_PAD - BTN_H;
    int cx = dx + dw - DLG_PAD - BTN_W;
    *cancel_x = cx;
    *ok_x = cx - BTN_GAP - BTN_W;
    *btn_y = by;
}

static int hit_row(PowerMenu *m, double x, double y)
{
    int dx, dy, dw, dh;
    compute_geometry(m, &dx, &dy, &dw, &dh);
    int rx = dx + DLG_PAD;
    int rw = dw - 2 * DLG_PAD;
    if (x < rx || x >= rx + rw)
        return -1;
    for (int i = 0; i < N_OPTIONS; i++) {
        int ry = row_y_at(dy, i);
        if (y >= ry && y < ry + ROW_H)
            return i;
    }
    return -1;
}

static gboolean hit_close(PowerMenu *m, double x, double y)
{
    int dx, dy, dw, dh;
    compute_geometry(m, &dx, &dy, &dw, &dh);
    int cx = dx + dw - CLOSE_W;
    return x >= cx && x < dx + dw && y >= dy && y < dy + TITLE_H;
}

static int hit_button(PowerMenu *m, double x, double y)
{
    int dx, dy, dw, dh, ok_x, cancel_x, btn_y;
    compute_geometry(m, &dx, &dy, &dw, &dh);
    button_rects(dx, dy, dw, dh, &ok_x, &cancel_x, &btn_y);
    if (y >= btn_y && y < btn_y + BTN_H) {
        if (x >= ok_x && x < ok_x + BTN_W)
            return 1;
        if (x >= cancel_x && x < cancel_x + BTN_W)
            return 2;
    }
    return 0;
}

static gboolean point_in_dialog(PowerMenu *m, double x, double y)
{
    int dx, dy, dw, dh;
    compute_geometry(m, &dx, &dy, &dw, &dh);
    return x >= dx && x < dx + dw && y >= dy && y < dy + dh;
}

static const char *option_label(PowerMenu *m, int index)
{
    if (m->selected == index && m->confirm > 0) {
        if (index == 4 && m->confirm >= 2)
            return "Request Shut Down";
    }
    return option_labels[index];
}

static guint32 option_color(PowerMenu *m, int index)
{
    if (m->selected == index && m->confirm > 0
        && (index == 3 || index == 4))
        return COL_RED2;
    return COL_FG;
}

/* ------------------------------------------------------------------------- */
/* drawing                                                                    */
/* ------------------------------------------------------------------------- */

static gboolean draw_cb(GtkWidget *widget, cairo_t *cr, gpointer data)
{
    PowerMenu *m = data;

    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 0, 0, 0, 0);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

    int dx, dy, dw, dh;
    compute_geometry(m, &dx, &dy, &dw, &dh);
    if (dw < 8 || dh < 8)
        return FALSE;

    int tw = 0, th = 0;

    /* Dialog body and 1 px Win98Dark border (no blue, no rounded corners). */
    set_rgb(cr, COL_BG2);
    cairo_rectangle(cr, dx, dy, dw, dh);
    cairo_fill(cr);
    set_rgb(cr, COL_BLIGHT);
    cairo_set_line_width(cr, 1.0);
    cairo_rectangle(cr, dx + 0.5, dy + 0.5, dw - 1.0, dh - 1.0);
    cairo_stroke(cr);

    /* Grey non-bold title bar. */
    set_rgb(cr, COL_BG3);
    cairo_rectangle(cr, dx + 1, dy + 1, dw - 2, TITLE_H - 1);
    cairo_fill(cr);
    set_rgb(cr, COL_BLIGHT);
    cairo_rectangle(cr, dx + 1, dy + TITLE_H, dw - 2, 1);
    cairo_fill(cr);

    const char *title = "Shut Down Windows";
    measure_text(widget, title, FONT_TITLE, &tw, &th);
    draw_text(widget, cr, title, FONT_TITLE, dx + 10,
        dy + (TITLE_H - th) / 2, COL_FG, dw - CLOSE_W - 20);

    /* Thin close x (red normally, white on hover like GTK titlebuttons). */
    int close_x = dx + dw - CLOSE_W;
    if (m->hover_close) {
        set_rgb(cr, COL_CLOSE);
        cairo_rectangle(cr, close_x, dy + 1, CLOSE_W - 1, TITLE_H - 1);
        cairo_fill(cr);
    }
    {
        double cx = close_x + (CLOSE_W - 1) / 2.0;
        double cy = dy + TITLE_H / 2.0;
        double r = 4.5;
        set_rgb(cr, m->hover_close ? COL_FG : COL_RED2);
        cairo_set_line_width(cr, 1.0);
        cairo_move_to(cr, cx - r, cy - r);
        cairo_line_to(cr, cx + r, cy + r);
        cairo_move_to(cr, cx + r, cy - r);
        cairo_line_to(cr, cx - r, cy + r);
        cairo_stroke(cr);
    }

    /* Prompt. */
    int prompt_y = dy + TITLE_H + DLG_PAD;
    draw_text(widget, cr, "What do you want the computer to do?",
        FONT_BODY, dx + DLG_PAD, prompt_y, COL_FG, dw - 2 * DLG_PAD);

    /* Option rows with square radio markers. */
    int row_x = dx + DLG_PAD;
    int row_w = dw - 2 * DLG_PAD;
    for (int i = 0; i < N_OPTIONS; i++) {
        int ry = row_y_at(dy, i);
        gboolean hovered = m->hover_row == i;
        gboolean selected = m->selected == i;
        const char *label = option_label(m, i);
        guint32 label_color = option_color(m, i);

        if (hovered) {
            set_rgb(cr, COL_BG3);
            cairo_rectangle(cr, row_x, ry, row_w, ROW_H);
            cairo_fill(cr);
        }

        /* Square radio marker (no rounded corners). */
        int mark_x = row_x + 8;
        int mark_y = ry + (ROW_H - 12) / 2;
        set_rgb(cr, COL_BG2);
        cairo_rectangle(cr, mark_x, mark_y, 12, 12);
        cairo_fill(cr);
        set_rgb(cr, selected ? COL_FG : COL_DIM);
        cairo_set_line_width(cr, 1.0);
        cairo_rectangle(cr, mark_x + 0.5, mark_y + 0.5, 11.0, 11.0);
        cairo_stroke(cr);
        if (selected) {
            set_rgb(cr, COL_FG);
            cairo_rectangle(cr, mark_x + 3, mark_y + 3, 6, 6);
            cairo_fill(cr);
        }

        measure_text(widget, label, FONT_BODY, &tw, &th);
        draw_text(widget, cr, label, FONT_BODY,
            row_x + 30, ry + (ROW_H - th) / 2, label_color, row_w - 38);

        if (selected) {
            double dashes[] = { 2.0, 2.0 };
            set_rgb(cr, COL_FG);
            cairo_set_line_width(cr, 1.0);
            cairo_set_dash(cr, dashes, 2, 0.0);
            cairo_rectangle(cr, row_x + 1.5, ry + 1.5,
                row_w - 3.0, ROW_H - 3.0);
            cairo_stroke(cr);
            cairo_set_dash(cr, NULL, 0, 0.0);
        }
    }

    /* OK / Cancel buttons. */
    int ok_x, cancel_x, btn_y;
    button_rects(dx, dy, dw, dh, &ok_x, &cancel_x, &btn_y);
    const char *btn_labels[2] = { "OK", "Cancel" };
    int btn_xs[2] = { ok_x, cancel_x };
    int btn_ids[2] = { 1, 2 };
    for (int i = 0; i < 2; i++) {
        int bx = btn_xs[i];
        gboolean hovered = m->hover_btn == btn_ids[i];
        set_rgb(cr, hovered ? COL_BG3 : COL_BG2);
        cairo_rectangle(cr, bx, btn_y, BTN_W, BTN_H);
        cairo_fill(cr);
        set_rgb(cr, hovered ? COL_FG : COL_BLIGHT);
        cairo_set_line_width(cr, 1.0);
        cairo_rectangle(cr, bx + 0.5, btn_y + 0.5,
            BTN_W - 1.0, BTN_H - 1.0);
        cairo_stroke(cr);
        measure_text(widget, btn_labels[i], FONT_BUTTON, &tw, &th);
        draw_text(widget, cr, btn_labels[i], FONT_BUTTON,
            bx + (BTN_W - tw) / 2, btn_y + (BTN_H - th) / 2,
            COL_FG, BTN_W - 8);
    }

    return FALSE;
}

/* ------------------------------------------------------------------------- */
/* actions and visibility                                                     */
/* ------------------------------------------------------------------------- */

static void quit_menu(PowerMenu *m)
{
    if (m->window)
        gtk_widget_hide(m->window);
    gtk_main_quit();
}

static void spawn_action(PowerMenu *m, int index)
{
    if (index < 0 || index >= N_OPTIONS)
        return;

    gchar *argv[7];
    int n = 0;
    switch (index) {
    case 0: /* Lock */
        argv[n++] = (gchar *) NOCTALIA_BIN;
        argv[n++] = (gchar *) "msg";
        argv[n++] = (gchar *) "session";
        argv[n++] = (gchar *) "lock";
        break;
    case 1: /* Log Off */
        argv[n++] = (gchar *) NIRI_BIN;
        argv[n++] = (gchar *) "msg";
        argv[n++] = (gchar *) "action";
        argv[n++] = (gchar *) "quit";
        argv[n++] = (gchar *) "--skip-confirmation";
        break;
    case 2: /* Suspend */
        argv[n++] = (gchar *) NOCTALIA_BIN;
        argv[n++] = (gchar *) "msg";
        argv[n++] = (gchar *) "session";
        argv[n++] = (gchar *) "lock-and-suspend";
        break;
    case 3: /* Restart */
        argv[n++] = (gchar *) SYSTEMCTL_BIN;
        argv[n++] = (gchar *) "reboot";
        break;
    case 4: /* Shut Down */
        argv[n++] = (gchar *) SYSTEMCTL_BIN;
        argv[n++] = (gchar *) "poweroff";
        break;
    default:
        return;
    }
    argv[n] = NULL;

    if (m->window)
        gtk_widget_hide(m->window);

    GError *error = NULL;
    if (!g_spawn_async(NULL, argv, NULL,
            G_SPAWN_DEFAULT | G_SPAWN_STDOUT_TO_DEV_NULL
                | G_SPAWN_STDERR_TO_DEV_NULL,
            NULL, NULL, NULL, &error)) {
        if (error)
            g_error_free(error);
    }
    gtk_main_quit();
}

static void select_option(PowerMenu *m, int index)
{
    if (index < 0 || index >= N_OPTIONS)
        return;
    if (m->selected != index)
        m->confirm = 0;
    m->selected = index;
    gtk_widget_queue_draw(m->canvas);
}

static void activate_selected(PowerMenu *m)
{
    int index = m->selected;
    if (index == 3) { /* Restart: one confirmation */
        if (m->confirm < 1) {
            m->confirm = 1;
            gtk_widget_queue_draw(m->canvas);
            return;
        }
        spawn_action(m, index);
        return;
    }
    if (index == 4) { /* Shut Down: two confirmations */
        if (m->confirm < 2) {
            m->confirm++;
            gtk_widget_queue_draw(m->canvas);
            return;
        }
        spawn_action(m, index);
        return;
    }
    spawn_action(m, index);
}

/* ------------------------------------------------------------------------- */
/* events                                                                     */
/* ------------------------------------------------------------------------- */

static gboolean key_press_cb(GtkWidget *widget, GdkEventKey *event,
    gpointer data)
{
    (void) widget;
    PowerMenu *m = data;
    guint key = event->keyval;

    if (key == GDK_KEY_Escape) {
        quit_menu(m);
        return TRUE;
    }
    if (key == GDK_KEY_Up || key == GDK_KEY_KP_Up || key == GDK_KEY_k) {
        select_option(m, (m->selected + N_OPTIONS - 1) % N_OPTIONS);
        return TRUE;
    }
    if (key == GDK_KEY_Down || key == GDK_KEY_KP_Down || key == GDK_KEY_j
        || key == GDK_KEY_Tab) {
        select_option(m, (m->selected + 1) % N_OPTIONS);
        return TRUE;
    }
    if (key == GDK_KEY_Return || key == GDK_KEY_KP_Enter
        || key == GDK_KEY_space || key == GDK_KEY_KP_Space) {
        activate_selected(m);
        return TRUE;
    }
    return FALSE;
}

static gboolean button_press_cb(GtkWidget *widget, GdkEventButton *event,
    gpointer data)
{
    (void) widget;
    PowerMenu *m = data;
    if (event->type != GDK_BUTTON_PRESS || event->button != 1)
        return TRUE;

    if (!point_in_dialog(m, event->x, event->y)) {
        quit_menu(m);
        return TRUE;
    }
    if (hit_close(m, event->x, event->y)) {
        quit_menu(m);
        return TRUE;
    }
    int row = hit_row(m, event->x, event->y);
    if (row >= 0) {
        if (m->selected != row)
            m->confirm = 0;
        m->selected = row;
        activate_selected(m);
        return TRUE;
    }
    int btn = hit_button(m, event->x, event->y);
    if (btn == 1) {
        activate_selected(m);
        return TRUE;
    }
    if (btn == 2) {
        quit_menu(m);
        return TRUE;
    }
    return TRUE;
}

static gboolean motion_cb(GtkWidget *widget, GdkEventMotion *event,
    gpointer data)
{
    (void) widget;
    PowerMenu *m = data;
    int new_row = hit_row(m, event->x, event->y);
    int new_close = hit_close(m, event->x, event->y) ? 1 : 0;
    int new_btn = hit_button(m, event->x, event->y);
    if (new_row != m->hover_row || new_close != m->hover_close
        || new_btn != m->hover_btn) {
        m->hover_row = new_row;
        m->hover_close = new_close;
        m->hover_btn = new_btn;
        gtk_widget_queue_draw(m->canvas);
    }
    return TRUE;
}

static gboolean leave_cb(GtkWidget *widget, GdkEventCrossing *event,
    gpointer data)
{
    (void) widget;
    (void) event;
    PowerMenu *m = data;
    if (m->hover_row != -1 || m->hover_close || m->hover_btn) {
        m->hover_row = -1;
        m->hover_close = 0;
        m->hover_btn = 0;
        gtk_widget_queue_draw(m->canvas);
    }
    return FALSE;
}

static gboolean socket_cb(gint fd, GIOCondition cond, gpointer data)
{
    (void) cond;
    PowerMenu *m = data;
    for (;;) {
        int cfd = accept(fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        close(cfd);
        quit_menu(m);
        return TRUE;
    }
    return TRUE;
}

static void on_destroy(GtkWidget *widget, gpointer data)
{
    (void) widget;
    (void) data;
    gtk_main_quit();
}

/* ------------------------------------------------------------------------- */
/* setup                                                                      */
/* ------------------------------------------------------------------------- */

static void install_css(void)
{
    static const char *css =
        "#win98-powermenu, #win98-powermenu-canvas {\n"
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

static PowerMenu *powermenu_new(void)
{
    PowerMenu *m = g_new0(PowerMenu, 1);
    m->selected = N_OPTIONS - 1; /* Shut Down */
    m->hover_row = -1;
    m->sock_fd = -1;

    GdkDisplay *display = gdk_display_get_default();
    GdkMonitor *monitor = display ? gdk_display_get_primary_monitor(display) : NULL;
    if (!monitor && display && gdk_display_get_n_monitors(display) > 0)
        monitor = gdk_display_get_monitor(display, 0);
    GdkRectangle geo = { 0, 0, 1280, 720 };
    if (monitor) {
        GdkRectangle mg;
        gdk_monitor_get_geometry(monitor, &mg);
        if (mg.width > 0 && mg.height > 0)
            geo = mg;
    }

    install_css();

    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Shut Down Windows");
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_resizable(GTK_WINDOW(window), FALSE);
    gtk_window_set_skip_taskbar_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_skip_pager_hint(GTK_WINDOW(window), TRUE);
    gtk_window_set_accept_focus(GTK_WINDOW(window), TRUE);
    gtk_window_set_focus_on_map(GTK_WINDOW(window), TRUE);
    gtk_window_set_default_size(GTK_WINDOW(window), geo.width, geo.height);
    gtk_widget_set_name(window, "win98-powermenu");
    gtk_widget_set_app_paintable(window, TRUE);

    GdkScreen *screen = gdk_screen_get_default();
    GdkVisual *visual = screen ? gdk_screen_get_rgba_visual(screen) : NULL;
    if (visual)
        gtk_widget_set_visual(window, visual);

    gtk_layer_init_for_window(GTK_WINDOW(window));
    gtk_layer_set_namespace(GTK_WINDOW(window), "win98-powermenu");
    gtk_layer_set_layer(GTK_WINDOW(window), GTK_LAYER_SHELL_LAYER_OVERLAY);
    gtk_layer_set_keyboard_mode(GTK_WINDOW(window),
        GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE);
    gtk_layer_set_anchor(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_LEFT, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_RIGHT, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_TOP, TRUE);
    gtk_layer_set_anchor(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_BOTTOM, TRUE);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_LEFT, 0);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_RIGHT, 0);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_TOP, 0);
    gtk_layer_set_margin(GTK_WINDOW(window), GTK_LAYER_SHELL_EDGE_BOTTOM, 0);
    if (monitor)
        gtk_layer_set_monitor(GTK_WINDOW(window), monitor);

    GtkWidget *canvas = gtk_drawing_area_new();
    gtk_widget_set_name(canvas, "win98-powermenu-canvas");
    gtk_widget_set_app_paintable(canvas, TRUE);
    if (visual)
        gtk_widget_set_visual(canvas, visual);
    gtk_widget_set_can_focus(canvas, TRUE);
    gtk_widget_set_size_request(canvas, geo.width, geo.height);
    gtk_widget_add_events(canvas,
        GDK_BUTTON_PRESS_MASK | GDK_POINTER_MOTION_MASK
            | GDK_LEAVE_NOTIFY_MASK | GDK_KEY_PRESS_MASK);
    g_signal_connect(canvas, "draw", G_CALLBACK(draw_cb), m);
    g_signal_connect(canvas, "button-press-event",
        G_CALLBACK(button_press_cb), m);
    g_signal_connect(canvas, "motion-notify-event",
        G_CALLBACK(motion_cb), m);
    g_signal_connect(canvas, "leave-notify-event",
        G_CALLBACK(leave_cb), m);
    gtk_container_add(GTK_CONTAINER(window), canvas);

    g_signal_connect(window, "key-press-event", G_CALLBACK(key_press_cb), m);
    g_signal_connect(window, "destroy", G_CALLBACK(on_destroy), NULL);

    GdkRGBA transparent = { 0.0, 0.0, 0.0, 0.0 };
    gtk_widget_override_background_color(window, GTK_STATE_FLAG_NORMAL,
        &transparent);
    gtk_widget_override_background_color(canvas, GTK_STATE_FLAG_NORMAL,
        &transparent);

    m->window = window;
    m->canvas = canvas;
    gtk_widget_show_all(window);
    gtk_window_set_focus(GTK_WINDOW(window), canvas);
    gtk_widget_grab_focus(canvas);
    return m;
}

static int try_toggle_existing(const char *path)
{
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return 0;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        close(fd);
        return 0;
    }
    g_strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    if (connect(fd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(fd);
        return 0;
    }

    const char *msg = "toggle\n";
    ssize_t n = send(fd, msg, strlen(msg), MSG_NOSIGNAL);
    (void) n;
    close(fd);
    return 1;
}

int main(int argc, char **argv)
{
    const char *runtime = g_getenv("XDG_RUNTIME_DIR");
    char *sock_path;
    if (runtime && runtime[0] != '\0') {
        sock_path = g_build_filename(runtime, "win98-powermenu.sock", NULL);
    } else {
        sock_path = g_strdup_printf("/tmp/win98-powermenu-%u.sock",
            (unsigned) getuid());
    }

    /* Second Mod+Shift+Delete while the dialog is open: close and exit fast. */
    if (try_toggle_existing(sock_path)) {
        g_free(sock_path);
        return 0;
    }

    gtk_init(&argc, &argv);

    unlink(sock_path);
    int sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (sfd < 0) {
        g_free(sock_path);
        return 1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        close(sfd);
        g_free(sock_path);
        return 1;
    }
    g_strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    if (bind(sfd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(sfd);
        if (try_toggle_existing(sock_path)) {
            g_free(sock_path);
            return 0;
        }
        g_free(sock_path);
        return 1;
    }
    if (listen(sfd, 8) < 0) {
        close(sfd);
        unlink(sock_path);
        g_free(sock_path);
        return 1;
    }

    PowerMenu *m = powermenu_new();
    m->sock_fd = sfd;
    m->sock_watch = g_unix_fd_add(sfd,
        G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL, socket_cb, m);

    gtk_main();

    if (m->sock_watch != 0)
        g_source_remove(m->sock_watch);
    if (sfd >= 0)
        close(sfd);
    unlink(sock_path);
    g_free(sock_path);
    g_free(m);
    return 0;
}
