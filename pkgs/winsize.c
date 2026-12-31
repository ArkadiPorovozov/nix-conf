/*
 * win98-winsize - remember and restore Niri window sizes per application.
 *
 * Listens to Niri IPC EventStream. For every toplevel window it tracks the
 * actual window size from WindowLayout/WindowLayoutsChanged and persists the
 * last non-maximized size keyed by app_id (fallback: title) in
 * ~/.local/state/win98-winsize.state. When a new window opens later, its
 * saved size is applied with SetWindowWidth/SetWindowHeight (SetFixed).
 *
 * Guards:
 *   - windows from the initial WindowsChanged snapshot are never restored;
 *   - fullscreen / maximized-to-edges sizes are never saved;
 *   - floating dialogs are ignored when a tiled sibling with the same app_id
 *     is open (so a dialog cannot overwrite the main window size);
 *   - sizes are not saved during the short restore settle window, which
 *     prevents restore feedback loops;
 *   - layout changes are debounced before writing the state file; the size
 *     is also committed on window close, compositor disconnect and SIGTERM.
 *
 * Uses only GLib + json-glib (no GTK, no Python).
 */
#define _GNU_SOURCE

#include <glib.h>
#include <glib-unix.h>
#include <glib/gstdio.h>
#include <json-glib/json-glib.h>

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#define RECONNECT_MS 1000
#define MAX_READ_BUFFER (1024 * 1024)
#define STATE_VERSION "# win98-winsize v1"
#define RESTORE_DELAY_MS 180
#define SAVE_DEBOUNCE_MS 700
#define RESTORE_SUPPRESS_US (900 * 1000)
#define MIN_SAVED_W 120
#define MIN_SAVED_H 80
#define MAX_SAVED_DIM 16384

typedef struct WinsizeState WinsizeState;

typedef struct {
    guint64 id;
    char *output;
} WsInfo;

typedef struct {
    char *name;
    int width;
    int height;
} OutInfo;

typedef struct {
    int width;
    int height;
} SavedSize;

typedef struct {
    guint64 id;
    char *app_id;
    char *title;
    char *key;
    gboolean has_workspace;
    guint64 workspace_id;
    gboolean is_floating;
    int width;
    int height;
    gboolean initial;
    gboolean save_allowed;
    gboolean restore_done;
    guint restore_id;
    gint64 suppress_until_us;
} WinInfo;

typedef struct {
    WinsizeState *s;
    guint64 id;
} RestoreCtx;

struct WinsizeState {
    GPtrArray *workspaces;
    GPtrArray *windows;
    GPtrArray *outputs;
    GHashTable *saved;

    gboolean got_initial_windows;
    gboolean stream_established;

    int niri_fd;
    guint niri_watch;
    guint reconnect_id;
    guint save_timer;
    GByteArray *inbuf;

    char *state_path;
};

static void niri_connect(WinsizeState *s);
static void niri_disconnect(WinsizeState *s, gboolean from_callback,
    gboolean reconnect);
static void schedule_save(WinsizeState *s);
static void cancel_restore(WinInfo *win);
static void schedule_restore(WinsizeState *s, WinInfo *win);
static void save_state(WinsizeState *s);
static void load_state(WinsizeState *s);

static gboolean winsize_debug(void)
{
    return g_getenv("WIN98_WINSIZE_DEBUG") != NULL;
}

/* ------------------------------------------------------------------------- */
/* helpers                                                                    */
/* ------------------------------------------------------------------------- */

static void ws_free(gpointer data)
{
    WsInfo *ws = data;
    if (!ws)
        return;
    g_free(ws->output);
    g_free(ws);
}

static void out_free(gpointer data)
{
    OutInfo *out = data;
    if (!out)
        return;
    g_free(out->name);
    g_free(out);
}

static void saved_size_free(gpointer data)
{
    g_free(data);
}

static void win_free(gpointer data)
{
    WinInfo *win = data;
    if (!win)
        return;
    g_free(win->app_id);
    g_free(win->title);
    g_free(win->key);
    g_free(win);
}

static void restore_ctx_free(gpointer data)
{
    g_free(data);
}

static gboolean json_member_is_null(JsonObject *obj, const char *key)
{
    if (!obj || !json_object_has_member(obj, key))
        return TRUE;
    JsonNode *node = json_object_get_member(obj, key);
    return node == NULL || JSON_NODE_HOLDS_NULL(node);
}

static gboolean node_get_u64(JsonNode *node, guint64 *out)
{
    if (!node || !out || !JSON_NODE_HOLDS_VALUE(node))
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

static gboolean json_get_u64(JsonObject *obj, const char *key, guint64 *out)
{
    if (!obj || !out || json_member_is_null(obj, key))
        return FALSE;
    return node_get_u64(json_object_get_member(obj, key), out);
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

static char *window_key(const char *app_id, const char *title)
{
    if (app_id && *app_id)
        return g_strdup(app_id);
    if (title && *title)
        return g_strdup_printf("title:%s", title);
    return NULL;
}

/* Terminal must always open at its standard Niri size (65% width, full
 * height), never at a tiny size accidentally saved by a previous run. */
static gboolean key_is_terminal(const char *key)
{
    if (!key || !*key)
        return FALSE;
    gchar *lower = g_ascii_strdown(key, -1);
    gboolean terminal = strstr(lower, "xfce4-terminal") != NULL
        || strstr(lower, "org.xfce.terminal") != NULL
        || strstr(lower, "xfce-terminal") != NULL;
    g_free(lower);
    return terminal;
}

static gboolean parse_window_size_object(JsonObject *layout, int *out_w,
    int *out_h)
{
    if (!layout || !out_w || !out_h)
        return FALSE;
    if (!json_object_has_member(layout, "window_size"))
        return FALSE;
    JsonNode *size_node = json_object_get_member(layout, "window_size");
    if (!size_node || !JSON_NODE_HOLDS_ARRAY(size_node))
        return FALSE;
    JsonArray *arr = json_node_get_array(size_node);
    if (json_array_get_length(arr) < 2)
        return FALSE;
    guint64 w = 0, h = 0;
    if (!node_get_u64(json_array_get_element(arr, 0), &w)
        || !node_get_u64(json_array_get_element(arr, 1), &h))
        return FALSE;
    if (w == 0 || h == 0 || w > 100000 || h > 100000)
        return FALSE;
    *out_w = (int) w;
    *out_h = (int) h;
    return TRUE;
}

static WsInfo *find_workspace(WinsizeState *s, guint64 id)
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

static WinInfo *find_window(WinsizeState *s, guint64 id)
{
    if (!s->windows || id == 0)
        return NULL;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win && win->id == id)
            return win;
    }
    return NULL;
}

static WinInfo *take_window(WinsizeState *s, guint64 id)
{
    if (!s->windows || id == 0)
        return NULL;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win && win->id == id) {
            g_ptr_array_index(s->windows, i) = NULL;
            return win;
        }
    }
    return NULL;
}

static OutInfo *find_output(WinsizeState *s, const char *name)
{
    if (!s->outputs || !name || !*name)
        return NULL;
    for (guint i = 0; i < s->outputs->len; i++) {
        OutInfo *out = g_ptr_array_index(s->outputs, i);
        if (g_strcmp0(out->name, name) == 0)
            return out;
    }
    return NULL;
}

static gboolean window_output_dims(WinsizeState *s, WinInfo *win, int *w,
    int *h)
{
    if (!s || !win || !w || !h)
        return FALSE;
    if (win->has_workspace) {
        WsInfo *ws = find_workspace(s, win->workspace_id);
        if (ws && ws->output) {
            OutInfo *out = find_output(s, ws->output);
            if (out) {
                *w = out->width;
                *h = out->height;
                return TRUE;
            }
        }
    }
    if (s->outputs && s->outputs->len == 1) {
        OutInfo *out = g_ptr_array_index(s->outputs, 0);
        if (out) {
            *w = out->width;
            *h = out->height;
            return TRUE;
        }
    }
    return FALSE;
}

static gboolean window_has_tiled_sibling(WinsizeState *s, WinInfo *win)
{
    if (!s || !win || !win->key)
        return FALSE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *other = g_ptr_array_index(s->windows, i);
        if (!other || other == win || !other->key)
            continue;
        if (!other->is_floating && g_strcmp0(other->key, win->key) == 0)
            return TRUE;
    }
    return FALSE;
}

static gboolean window_is_maximized_like(WinsizeState *s, WinInfo *win)
{
    int ow = 0, oh = 0;
    if (!window_output_dims(s, win, &ow, &oh))
        return FALSE;
    /* Fullscreen is exactly output-sized; maximize-to-edges fills the working
     * area (a top bar may take 30-60 px, plus gaps). Requiring both nearly
     * full width and nearly full height avoids treating a wide normal window
     * as maximized. */
    return win->width >= ow - 16 && win->height >= oh - 128;
}

/* ------------------------------------------------------------------------- */
/* Niri IPC                                                                   */
/* ------------------------------------------------------------------------- */

static int unix_connect(const char *path)
{
    if (!path || !*path)
        return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path))
        return -1;
    addr.sun_family = AF_UNIX;
    g_strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return -1;
    if (connect(fd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static gboolean send_all(int fd, const char *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (n > 0) {
            off += (size_t) n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        return FALSE;
    }
    return TRUE;
}

static void niri_send_action(const char *json)
{
    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || !*path)
        return;
    int fd = unix_connect(path);
    if (fd < 0)
        return;
    /* Separate connection per action: closing right away is safe because Niri
     * applies an action before writing its reply. */
    send_all(fd, json, strlen(json));
    close(fd);
}

static void niri_set_size(guint64 id, int width, int height)
{
    char req[256];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"SetWindowWidth\":{\"id\":%" G_GUINT64_FORMAT ","
        "\"change\":{\"SetFixed\":%d}}}}\n",
        id, width);
    if (len > 0 && (gsize) len < sizeof(req)) {
        if (winsize_debug())
            fprintf(stderr, "[win98-winsize] set width %" G_GUINT64_FORMAT
                " -> %d\n", id, width);
        niri_send_action(req);
    }
    len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"SetWindowHeight\":{\"id\":%" G_GUINT64_FORMAT ","
        "\"change\":{\"SetFixed\":%d}}}}\n",
        id, height);
    if (len > 0 && (gsize) len < sizeof(req)) {
        if (winsize_debug())
            fprintf(stderr, "[win98-winsize] set height %" G_GUINT64_FORMAT
                " -> %d\n", id, height);
        niri_send_action(req);
    }
}

static void refresh_outputs(WinsizeState *s)
{
    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || !*path)
        return;
    int fd = unix_connect(path);
    if (fd < 0)
        return;
    if (!send_all(fd, "\"Outputs\"\n", 10)) {
        close(fd);
        return;
    }

    struct timeval tv;
    tv.tv_sec = 1;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    GString *buf = g_string_new(NULL);
    char tmp[4096];
    for (;;) {
        ssize_t n = read(fd, tmp, sizeof(tmp));
        if (n > 0) {
            g_string_append_len(buf, tmp, n);
            if (memchr(tmp, '\n', (size_t) n))
                break;
            if (buf->len > MAX_READ_BUFFER)
                break;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);

    if (buf->len == 0) {
        g_string_free(buf, TRUE);
        return;
    }
    char *newline = strchr(buf->str, '\n');
    if (newline)
        *newline = '\0';

    JsonParser *parser = json_parser_new();
    GError *error = NULL;
    if (!json_parser_load_from_data(parser, buf->str, -1, &error)) {
        if (error)
            g_error_free(error);
        g_object_unref(parser);
        g_string_free(buf, TRUE);
        return;
    }
    g_string_free(buf, TRUE);

    GPtrArray *next = g_ptr_array_new_with_free_func(out_free);
    JsonNode *root = json_parser_get_root(parser);
    if (root && JSON_NODE_HOLDS_OBJECT(root)) {
        JsonObject *obj = json_node_get_object(root);
        if (json_object_has_member(obj, "Ok")) {
            JsonNode *ok_node = json_object_get_member(obj, "Ok");
            if (ok_node && JSON_NODE_HOLDS_OBJECT(ok_node)) {
                JsonObject *ok = json_node_get_object(ok_node);
                if (json_object_has_member(ok, "Outputs")) {
                    JsonNode *outs_node = json_object_get_member(ok,
                        "Outputs");
                    if (outs_node && JSON_NODE_HOLDS_OBJECT(outs_node)) {
                        JsonObject *outs = json_node_get_object(outs_node);
                        GList *members = json_object_get_members(outs);
                        for (GList *l = members; l; l = l->next) {
                            const char *name = l->data;
                            JsonNode *on = json_object_get_member(outs,
                                name);
                            if (!on || !JSON_NODE_HOLDS_OBJECT(on))
                                continue;
                            JsonObject *out_obj = json_node_get_object(on);
                            if (!json_object_has_member(out_obj, "logical"))
                                continue;
                            JsonNode *ln = json_object_get_member(out_obj,
                                "logical");
                            if (!ln || !JSON_NODE_HOLDS_OBJECT(ln))
                                continue;
                            JsonObject *logical = json_node_get_object(ln);
                            guint64 w = 0, h = 0;
                            if (!json_get_u64(logical, "width", &w)
                                || !json_get_u64(logical, "height", &h))
                                continue;
                            if (w == 0 || h == 0)
                                continue;
                            OutInfo *out = g_new0(OutInfo, 1);
                            out->name = g_strdup(name);
                            out->width = (int) w;
                            out->height = (int) h;
                            g_ptr_array_add(next, out);
                        }
                        g_list_free(members);
                    }
                }
            }
        }
    }
    g_object_unref(parser);

    if (next->len > 0) {
        g_ptr_array_unref(s->outputs);
        s->outputs = next;
    } else {
        g_ptr_array_unref(next);
    }
    if (winsize_debug())
        fprintf(stderr, "[win98-winsize] outputs refreshed: %u\n",
            s->outputs->len);
}

/* ------------------------------------------------------------------------- */
/* persistence                                                                */
/* ------------------------------------------------------------------------- */

static void save_state(WinsizeState *s)
{
    GString *out = g_string_new(STATE_VERSION "\n");
    GHashTableIter iter;
    gpointer key, value;
    g_hash_table_iter_init(&iter, s->saved);
    while (g_hash_table_iter_next(&iter, &key, &value)) {
        const char *k = key;
        SavedSize *sz = value;
        gchar *b64 = g_base64_encode((const guchar *) k, strlen(k));
        g_string_append_printf(out, "%s %d %d\n", b64, sz->width,
            sz->height);
        g_free(b64);
    }

    gchar *dir = g_path_get_dirname(s->state_path);
    g_mkdir_with_parents(dir, 0700);
    g_free(dir);
    GError *error = NULL;
    if (!g_file_set_contents(s->state_path, out->str, (gssize) out->len,
            &error)) {
        if (winsize_debug())
            fprintf(stderr, "[win98-winsize] save state failed: %s\n",
                error ? error->message : "?");
        if (error)
            g_error_free(error);
    } else if (winsize_debug()) {
        fprintf(stderr, "[win98-winsize] saved %u entries to %s\n",
            g_hash_table_size(s->saved), s->state_path);
    }
    g_string_free(out, TRUE);
}

static void load_state(WinsizeState *s)
{
    gchar *data = NULL;
    gsize len = 0;
    if (!g_file_get_contents(s->state_path, &data, &len, NULL))
        return;

    gchar **lines = g_strsplit(data, "\n", -1);
    if (!lines[0] || g_strcmp0(lines[0], STATE_VERSION) != 0) {
        g_strfreev(lines);
        g_free(data);
        return;
    }
    for (guint i = 1; lines[i]; i++) {
        if (lines[i][0] == '\0' || lines[i][0] == '#')
            continue;
        gchar **raw = g_strsplit_set(lines[i], " \t\r", -1);
        const char *tokens[3] = { NULL, NULL, NULL };
        guint ntok = 0;
        for (guint j = 0; raw[j] && ntok < 3; j++) {
            if (raw[j][0] != '\0')
                tokens[ntok++] = raw[j];
        }
        if (ntok == 3) {
            gsize decoded_len = 0;
            guchar *decoded = g_base64_decode(tokens[0], &decoded_len);
            char *end = NULL;
            long w = strtol(tokens[1], &end, 10);
            gboolean w_ok = end && *end == '\0';
            long h = strtol(tokens[2], &end, 10);
            gboolean h_ok = end && *end == '\0';
            if (decoded && decoded_len > 0 && decoded_len < 2048
                && w_ok && h_ok && w >= MIN_SAVED_W && h >= MIN_SAVED_H
                && w <= MAX_SAVED_DIM && h <= MAX_SAVED_DIM) {
                char *key = g_strndup((const char *) decoded, decoded_len);
                if (!key_is_terminal(key)) {
                    SavedSize *sz = g_new(SavedSize, 1);
                    sz->width = (int) w;
                    sz->height = (int) h;
                    g_hash_table_replace(s->saved, key, sz);
                    key = NULL;
                }
                g_free(key);
            }
            g_free(decoded);
        }
        g_strfreev(raw);
    }
    g_strfreev(lines);
    g_free(data);
    if (winsize_debug())
        fprintf(stderr, "[win98-winsize] loaded %u entries\n",
            g_hash_table_size(s->saved));
}

static gboolean maybe_record_window(WinsizeState *s, WinInfo *win)
{
    if (!s || !win || !win->key || !win->save_allowed)
        return FALSE;
    if (key_is_terminal(win->key))
        return FALSE;
    if (win->restore_id != 0)
        return FALSE;
    if (win->suppress_until_us != 0
        && g_get_monotonic_time() < win->suppress_until_us)
        return FALSE;
    if (win->width < MIN_SAVED_W || win->height < MIN_SAVED_H
        || win->width > MAX_SAVED_DIM || win->height > MAX_SAVED_DIM)
        return FALSE;
    if (window_is_maximized_like(s, win))
        return FALSE;
    if (win->is_floating && window_has_tiled_sibling(s, win))
        return FALSE;

    SavedSize *old = g_hash_table_lookup(s->saved, win->key);
    if (old && old->width == win->width && old->height == win->height)
        return FALSE;

    SavedSize *sz = g_new(SavedSize, 1);
    sz->width = win->width;
    sz->height = win->height;
    g_hash_table_replace(s->saved, g_strdup(win->key), sz);
    if (winsize_debug())
        fprintf(stderr, "[win98-winsize] remember '%s' %dx%d\n",
            win->key, win->width, win->height);
    return TRUE;
}

static void flush_save_all(WinsizeState *s)
{
    if (!s || !s->windows)
        return;
    gboolean changed = FALSE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (maybe_record_window(s, win))
            changed = TRUE;
    }
    if (changed)
        save_state(s);
}

static gboolean save_timer_cb(gpointer data)
{
    WinsizeState *s = data;
    s->save_timer = 0;
    gboolean changed = FALSE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (maybe_record_window(s, win))
            changed = TRUE;
    }
    if (changed)
        save_state(s);
    return G_SOURCE_REMOVE;
}

static void schedule_save(WinsizeState *s)
{
    if (!s || s->save_timer != 0)
        return;
    s->save_timer = g_timeout_add(SAVE_DEBOUNCE_MS, save_timer_cb, s);
}

/* ------------------------------------------------------------------------- */
/* restore                                                                    */
/* ------------------------------------------------------------------------- */

static void cancel_restore(WinInfo *win)
{
    if (win && win->restore_id != 0) {
        g_source_remove(win->restore_id);
        win->restore_id = 0;
    }
}

static gboolean restore_cb(gpointer data)
{
    RestoreCtx *ctx = data;
    WinsizeState *s = ctx->s;
    guint64 id = ctx->id;
    WinInfo *win = find_window(s, id);
    if (!win)
        return G_SOURCE_REMOVE;

    win->restore_id = 0;
    win->restore_done = TRUE;

    if (key_is_terminal(win->key))
        return G_SOURCE_REMOVE;

    SavedSize *saved = win->key ? g_hash_table_lookup(s->saved,
        win->key) : NULL;
    if (!saved)
        return G_SOURCE_REMOVE;

    if (win->is_floating && window_has_tiled_sibling(s, win)) {
        if (winsize_debug())
            fprintf(stderr, "[win98-winsize] skip floating dialog restore "
                "'%s'\n", win->key);
        return G_SOURCE_REMOVE;
    }

    int w = saved->width;
    int h = saved->height;
    int ow = 0, oh = 0;
    if (window_output_dims(s, win, &ow, &oh)) {
        if (w > ow)
            w = ow;
        if (h > oh)
            h = oh;
    }
    if (w < 1 || h < 1)
        return G_SOURCE_REMOVE;

    win->suppress_until_us = g_get_monotonic_time() + RESTORE_SUPPRESS_US;
    if (winsize_debug())
        fprintf(stderr, "[win98-winsize] restore '%s' %dx%d (id %"
            G_GUINT64_FORMAT ", current %dx%d)\n",
            win->key, w, h, id, win->width, win->height);

    if (win->width != w || win->height != h)
        niri_set_size(id, w, h);
    return G_SOURCE_REMOVE;
}

static void schedule_restore(WinsizeState *s, WinInfo *win)
{
    if (!s || !win || win->initial || win->restore_done || win->restore_id)
        return;
    if (!win->key)
        return;
    if (key_is_terminal(win->key)) {
        win->restore_done = TRUE;
        return;
    }
    if (!g_hash_table_contains(s->saved, win->key)) {
        win->restore_done = TRUE;
        return;
    }
    RestoreCtx *ctx = g_new(RestoreCtx, 1);
    ctx->s = s;
    ctx->id = win->id;
    win->restore_id = g_timeout_add_full(G_PRIORITY_DEFAULT,
        RESTORE_DELAY_MS, restore_cb, ctx, restore_ctx_free);
}

/* ------------------------------------------------------------------------- */
/* window state parsing                                                       */
/* ------------------------------------------------------------------------- */

static WinInfo *win_from_json(JsonObject *obj)
{
    WinInfo *win = g_new0(WinInfo, 1);
    if (!json_get_u64(obj, "id", &win->id) || win->id == 0) {
        win_free(win);
        return NULL;
    }
    win->title = json_get_string_dup(obj, "title");
    win->app_id = json_get_string_dup(obj, "app_id");
    win->key = window_key(win->app_id, win->title);
    win->has_workspace = json_get_u64(obj, "workspace_id",
        &win->workspace_id);
    win->is_floating = json_get_bool(obj, "is_floating");
    if (json_object_has_member(obj, "layout")) {
        JsonNode *layout_node = json_object_get_member(obj, "layout");
        if (layout_node && JSON_NODE_HOLDS_OBJECT(layout_node))
            parse_window_size_object(json_node_get_object(layout_node),
                &win->width, &win->height);
    }
    return win;
}

static void update_existing_window(WinsizeState *s, WinInfo *win,
    WinInfo *fresh)
{
    gboolean key_changed = g_strcmp0(win->key, fresh->key) != 0;
    gboolean old_has_app = win->app_id && win->app_id[0] != '\0';
    gboolean new_has_app = fresh->app_id && fresh->app_id[0] != '\0';
    gboolean size_changed = FALSE;

    if (fresh->width > 0 && fresh->height > 0) {
        if (win->width != fresh->width || win->height != fresh->height)
            size_changed = TRUE;
        win->width = fresh->width;
        win->height = fresh->height;
    }

    if (g_strcmp0(win->app_id, fresh->app_id) != 0) {
        g_free(win->app_id);
        win->app_id = g_strdup(fresh->app_id);
    }
    if (g_strcmp0(win->title, fresh->title) != 0) {
        g_free(win->title);
        win->title = g_strdup(fresh->title);
    }
    if (key_changed) {
        cancel_restore(win);
        g_free(win->key);
        win->key = g_strdup(fresh->key);
        /* If app_id appeared after the first map (we initially keyed the
         * window by title), give restore another chance with the stable
         * app_id key. Title-only changes must not trigger re-restores. */
        if (!win->initial && !old_has_app && new_has_app)
            win->restore_done = FALSE;
    }
    win->has_workspace = fresh->has_workspace;
    win->workspace_id = fresh->workspace_id;
    win->is_floating = fresh->is_floating;

    if (size_changed) {
        if (win->initial)
            win->save_allowed = TRUE;
        schedule_save(s);
    }
}

static void parse_workspaces_changed(WinsizeState *s, JsonNode *payload)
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
        JsonObject *wo = json_node_get_object(item);
        guint64 id = 0;
        if (!json_get_u64(wo, "id", &id) || id == 0)
            continue;
        WsInfo *ws = g_new0(WsInfo, 1);
        ws->id = id;
        ws->output = json_get_string_dup(wo, "output");
        g_ptr_array_add(next, ws);
    }
    g_ptr_array_unref(s->workspaces);
    s->workspaces = next;
}

static void parse_windows_changed(WinsizeState *s, JsonNode *payload)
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

    gboolean initial_snapshot = !s->got_initial_windows;
    GPtrArray *next = g_ptr_array_new_with_free_func(win_free);
    guint len = json_array_get_length(arr);
    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(arr, i);
        if (!item || !JSON_NODE_HOLDS_OBJECT(item))
            continue;
        WinInfo *fresh = win_from_json(json_node_get_object(item));
        if (!fresh)
            continue;

        WinInfo *old = take_window(s, fresh->id);
        if (old) {
            update_existing_window(s, old, fresh);
            g_ptr_array_add(next, old);
            win_free(fresh);
            continue;
        }

        if (initial_snapshot) {
            fresh->initial = TRUE;
            fresh->restore_done = TRUE;
            fresh->save_allowed = FALSE;
        } else {
            fresh->initial = FALSE;
            fresh->restore_done = FALSE;
            fresh->save_allowed = TRUE;
        }
        g_ptr_array_add(next, fresh);
    }

    /* Any entries left in the old array were closed/removed. */
    gboolean changed = FALSE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (!win)
            continue;
        if (maybe_record_window(s, win))
            changed = TRUE;
        cancel_restore(win);
    }
    g_ptr_array_unref(s->windows);
    s->windows = next;
    if (changed)
        save_state(s);

    s->got_initial_windows = TRUE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (!win->initial && !win->restore_done)
            schedule_restore(s, win);
    }
}

static void parse_window_opened_or_changed(WinsizeState *s, JsonNode *payload)
{
    if (!payload || !JSON_NODE_HOLDS_OBJECT(payload))
        return;
    JsonObject *obj = json_node_get_object(payload);
    if (!json_object_has_member(obj, "window"))
        return;
    JsonNode *win_node = json_object_get_member(obj, "window");
    if (!win_node || !JSON_NODE_HOLDS_OBJECT(win_node))
        return;
    WinInfo *fresh = win_from_json(json_node_get_object(win_node));
    if (!fresh)
        return;

    WinInfo *old = find_window(s, fresh->id);
    if (old) {
        update_existing_window(s, old, fresh);
        win_free(fresh);
        if (!old->initial && !old->restore_done && !old->restore_id)
            schedule_restore(s, old);
        return;
    }

    if (!s->got_initial_windows) {
        fresh->initial = TRUE;
        fresh->restore_done = TRUE;
        fresh->save_allowed = FALSE;
        g_ptr_array_add(s->windows, fresh);
        return;
    }

    fresh->initial = FALSE;
    fresh->restore_done = FALSE;
    fresh->save_allowed = TRUE;
    g_ptr_array_add(s->windows, fresh);
    schedule_restore(s, fresh);
}

static void handle_window_closed(WinsizeState *s, guint64 id)
{
    if (!s->windows || id == 0)
        return;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (!win || win->id != id)
            continue;
        /* If the window was closed before the delayed restore fired, keep the
         * previously saved size instead of recording the fresh default size. */
        gboolean restore_pending = win->restore_id != 0;
        cancel_restore(win);
        gboolean changed = !restore_pending && maybe_record_window(s, win);
        g_ptr_array_remove_index(s->windows, i);
        if (changed)
            save_state(s);
        return;
    }
}

static void parse_window_layouts_changed(WinsizeState *s, JsonNode *payload)
{
    if (!payload || !JSON_NODE_HOLDS_OBJECT(payload))
        return;
    JsonObject *obj = json_node_get_object(payload);
    if (!json_object_has_member(obj, "changes"))
        return;
    JsonNode *changes_node = json_object_get_member(obj, "changes");
    if (!changes_node || !JSON_NODE_HOLDS_ARRAY(changes_node))
        return;
    JsonArray *changes = json_node_get_array(changes_node);
    guint len = json_array_get_length(changes);
    gboolean any_changed = FALSE;

    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(changes, i);
        if (!item || !JSON_NODE_HOLDS_ARRAY(item))
            continue;
        JsonArray *pair = json_node_get_array(item);
        if (json_array_get_length(pair) < 2)
            continue;
        guint64 id = 0;
        if (!node_get_u64(json_array_get_element(pair, 0), &id) || id == 0)
            continue;
        JsonNode *layout_node = json_array_get_element(pair, 1);
        if (!layout_node || !JSON_NODE_HOLDS_OBJECT(layout_node))
            continue;
        int w = 0, h = 0;
        if (!parse_window_size_object(json_node_get_object(layout_node),
                &w, &h))
            continue;
        WinInfo *win = find_window(s, id);
        if (!win)
            continue;
        if (win->width != w || win->height != h) {
            win->width = w;
            win->height = h;
            if (win->initial)
                win->save_allowed = TRUE;
            any_changed = TRUE;
        }
    }
    if (any_changed)
        schedule_save(s);
}

static void handle_event(WinsizeState *s, const char *key, JsonNode *payload)
{
    s->stream_established = TRUE;

    if (strcmp(key, "WorkspacesChanged") == 0) {
        parse_workspaces_changed(s, payload);
    } else if (strcmp(key, "WindowsChanged") == 0) {
        parse_windows_changed(s, payload);
    } else if (strcmp(key, "WindowOpenedOrChanged") == 0) {
        parse_window_opened_or_changed(s, payload);
    } else if (strcmp(key, "WindowClosed") == 0) {
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)) {
            guint64 id = 0;
            if (json_get_u64(json_node_get_object(payload), "id", &id))
                handle_window_closed(s, id);
        }
    } else if (strcmp(key, "WindowLayoutsChanged") == 0) {
        parse_window_layouts_changed(s, payload);
    } else if (strcmp(key, "ConfigLoaded") == 0) {
        refresh_outputs(s);
    }
}

static void handle_line(WinsizeState *s, const char *line)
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
        if (!json_object_has_member(obj, "Ok")
            && !json_object_has_member(obj, "Err")) {
            GList *members = json_object_get_members(obj);
            if (members && !members->next) {
                const char *key = members->data;
                JsonNode *payload = json_object_get_member(obj, key);
                handle_event(s, key, payload);
            }
            g_list_free(members);
        }
    }
    g_object_unref(parser);
}

static void process_lines(WinsizeState *s)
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

static void niri_clear_state(WinsizeState *s)
{
    if (s->save_timer != 0) {
        g_source_remove(s->save_timer);
        s->save_timer = 0;
    }
    if (s->windows) {
        for (guint i = 0; i < s->windows->len; i++) {
            WinInfo *win = g_ptr_array_index(s->windows, i);
            if (win)
                cancel_restore(win);
        }
        g_ptr_array_set_size(s->windows, 0);
    }
    if (s->workspaces)
        g_ptr_array_set_size(s->workspaces, 0);
    if (s->inbuf)
        g_byte_array_set_size(s->inbuf, 0);
    s->got_initial_windows = FALSE;
}

static gboolean niri_fd_cb(gint fd, GIOCondition cond, gpointer data)
{
    WinsizeState *s = data;
    (void) fd;
    gboolean failed = FALSE;

    if (cond & G_IO_IN) {
        for (;;) {
            guint8 buf[8192];
            ssize_t n = read(s->niri_fd, buf, sizeof(buf));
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
    WinsizeState *s = data;
    s->reconnect_id = 0;
    niri_connect(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconnect(WinsizeState *s)
{
    if (s->reconnect_id == 0)
        s->reconnect_id = g_timeout_add(RECONNECT_MS, reconnect_cb, s);
}

static void niri_disconnect(WinsizeState *s, gboolean from_callback,
    gboolean reconnect)
{
    if (s->niri_watch != 0) {
        if (!from_callback)
            g_source_remove(s->niri_watch);
        s->niri_watch = 0;
    }
    if (s->niri_fd >= 0) {
        close(s->niri_fd);
        s->niri_fd = -1;
    }
    if (s->stream_established) {
        s->stream_established = FALSE;
        flush_save_all(s);
    }
    niri_clear_state(s);
    if (reconnect)
        schedule_reconnect(s);
}

static void niri_connect(WinsizeState *s)
{
    if (s->niri_fd >= 0)
        return;

    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || path[0] == '\0') {
        schedule_reconnect(s);
        return;
    }

    refresh_outputs(s);

    int fd = unix_connect(path);
    if (fd < 0) {
        schedule_reconnect(s);
        return;
    }

    const char *request = "\"EventStream\"\n";
    if (!send_all(fd, request, strlen(request))) {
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

    s->niri_fd = fd;
    niri_clear_state(s);
    s->niri_watch = g_unix_fd_add(fd,
        G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL, niri_fd_cb, s);
    if (s->niri_watch == 0) {
        niri_disconnect(s, FALSE, TRUE);
        return;
    }
}

/* ------------------------------------------------------------------------- */
/* main                                                                       */
/* ------------------------------------------------------------------------- */

static char *state_path(void)
{
    const char *xdg = g_getenv("XDG_STATE_HOME");
    if (xdg && *xdg)
        return g_build_filename(xdg, "win98-winsize.state", NULL);
    return g_build_filename(g_get_home_dir(), ".local", "state",
        "win98-winsize.state", NULL);
}

static gboolean quit_cb(gpointer data)
{
    GMainLoop *loop = data;
    g_main_loop_quit(loop);
    return G_SOURCE_REMOVE;
}

static void state_free(WinsizeState *s)
{
    if (s->niri_watch != 0)
        g_source_remove(s->niri_watch);
    if (s->reconnect_id != 0)
        g_source_remove(s->reconnect_id);
    if (s->save_timer != 0)
        g_source_remove(s->save_timer);
    if (s->niri_fd >= 0)
        close(s->niri_fd);
    if (s->windows) {
        for (guint i = 0; i < s->windows->len; i++) {
            WinInfo *win = g_ptr_array_index(s->windows, i);
            if (win)
                cancel_restore(win);
        }
        g_ptr_array_unref(s->windows);
    }
    if (s->workspaces)
        g_ptr_array_unref(s->workspaces);
    if (s->outputs)
        g_ptr_array_unref(s->outputs);
    if (s->saved)
        g_hash_table_unref(s->saved);
    if (s->inbuf)
        g_byte_array_unref(s->inbuf);
    g_free(s->state_path);
}

int main(int argc, char **argv)
{
    if (argc > 1) {
        if ((strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)
            && argc == 2) {
            printf("usage: win98-winsize\n");
            return 0;
        }
        fprintf(stderr, "win98-winsize: unknown argument '%s'\n", argv[1]);
        return 2;
    }

    WinsizeState *s = g_new0(WinsizeState, 1);
    s->workspaces = g_ptr_array_new_with_free_func(ws_free);
    s->windows = g_ptr_array_new_with_free_func(win_free);
    s->outputs = g_ptr_array_new_with_free_func(out_free);
    s->saved = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
        saved_size_free);
    s->inbuf = g_byte_array_new();
    s->niri_fd = -1;
    s->state_path = state_path();

    load_state(s);

    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_unix_signal_add(SIGTERM, quit_cb, loop);
    g_unix_signal_add(SIGINT, quit_cb, loop);
    niri_connect(s);

    if (winsize_debug())
        fprintf(stderr, "[win98-winsize] daemon started (state %s)\n",
            s->state_path);

    g_main_loop_run(loop);

    flush_save_all(s);
    state_free(s);
    g_main_loop_unref(loop);
    g_free(s);
    return 0;
}
