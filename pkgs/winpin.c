/*
 * win98-pin - "always on top" + "on all workspaces" for Niri windows.
 *
 * Niri already renders floating windows above tiled windows, but it has no
 * sticky-window or always-on-top flag for regular toplevels. This small
 * daemon emulates both:
 *   - the pinned window is forced into the floating layout;
 *   - whenever the active workspace of its monitor changes, the window is
 *     moved to that workspace via Niri IPC with focus=false, keeping size
 *     and on-screen position (Niri stores both across moves).
 * The focused window can be toggled with `win98-pin toggle` (Mod+P).
 * `win98-pin resize width|height +/-PERCENT` resizes the pinned window on
 * the active workspace via Niri IPC even when it is not focused.
 *
 * The daemon watches Niri's IPC event stream and keeps the actual window and
 * workspace state; clients only talk to its Unix socket in XDG_RUNTIME_DIR.
 * Pinned ids are persisted per NIRI_SOCKET so a daemon/service restart while
 * the Niri session is alive restores them, while a new Niri session (new
 * socket path) starts clean.
 *
 * Uses only GLib + json-glib (no GTK, no Python).
 */
#define _GNU_SOURCE

#include <glib.h>
#include <glib-unix.h>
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
#define RECONCILE_MS 30
#define MAX_READ_BUFFER (1024 * 1024)
#define STATE_VERSION "# win98-pin v1"

typedef struct {
    guint64 id;
    char *output;
    gboolean is_active;
    gboolean is_focused;
} WsInfo;

typedef struct {
    guint64 id;
    gboolean has_workspace;
    guint64 workspace_id;
    gboolean is_focused;
    gboolean is_floating;
} WinInfo;

typedef struct {
    GPtrArray *workspaces;
    GPtrArray *windows;
    GHashTable *pinned;

    gboolean have_ws_state;
    gboolean have_win_state;
    gboolean stream_established;
    guint64 focused_ws;
    guint64 focused_win;
    guint64 last_pinned;

    int niri_fd;
    guint niri_watch;
    guint reconnect_id;
    guint reconcile_id;
    GByteArray *inbuf;

    int ctrl_fd;
    guint ctrl_watch;
    char *ctrl_path;
    char *state_path;
} PinState;

static void schedule_reconcile(PinState *s);
static void niri_connect(PinState *s);
static void niri_disconnect(PinState *s, gboolean from_callback,
    gboolean reconnect);

static gboolean pin_debug(void)
{
    return g_getenv("WIN98_PIN_DEBUG") != NULL;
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

static void win_free(gpointer data)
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

static WsInfo *find_workspace(PinState *s, guint64 id)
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

static WinInfo *find_window(PinState *s, guint64 id)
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

static WsInfo *find_active_workspace_for_output(PinState *s,
    const char *output)
{
    if (!s->workspaces || !output || !*output)
        return NULL;
    WsInfo *focused = NULL;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (g_strcmp0(ws->output, output) != 0)
            continue;
        if (ws->is_active)
            return ws;
        if (ws->is_focused)
            focused = ws;
    }
    return focused;
}

/* ------------------------------------------------------------------------- */
/* pinned window set + persistence                                            */
/* ------------------------------------------------------------------------- */

static gboolean pinned_contains(PinState *s, guint64 id)
{
    gint64 key = (gint64) id;
    return s->pinned && g_hash_table_contains(s->pinned, &key);
}

static void pinned_add(PinState *s, guint64 id)
{
    if (id == 0 || pinned_contains(s, id))
        return;
    gint64 *key = g_new(gint64, 1);
    *key = (gint64) id;
    g_hash_table_add(s->pinned, key);
}

static gboolean pinned_remove(PinState *s, guint64 id)
{
    gint64 key = (gint64) id;
    return s->pinned && g_hash_table_remove(s->pinned, &key);
}

static void save_pinned(PinState *s)
{
    const char *sock = g_getenv("NIRI_SOCKET");
    GString *out = g_string_new(NULL);
    g_string_append_printf(out, "%s\nsocket %s\n", STATE_VERSION,
        sock ? sock : "");

    if (s->pinned) {
        GHashTableIter iter;
        gpointer key;
        g_hash_table_iter_init(&iter, s->pinned);
        while (g_hash_table_iter_next(&iter, &key, NULL)) {
            gint64 id = *(gint64 *) key;
            g_string_append_printf(out, "%" G_GINT64_FORMAT "\n", id);
        }
    }

    gchar *dir = g_path_get_dirname(s->state_path);
    g_mkdir_with_parents(dir, 0700);
    g_free(dir);
    GError *error = NULL;
    if (!g_file_set_contents(s->state_path, out->str, (gssize) out->len,
            &error)) {
        if (pin_debug())
            fprintf(stderr, "[win98-pin] save state failed: %s\n",
                error ? error->message : "?");
        if (error)
            g_error_free(error);
    }
    g_string_free(out, TRUE);
}

static void load_pinned(PinState *s)
{
    const char *sock = g_getenv("NIRI_SOCKET");
    if (!sock || !*sock)
        return;
    gchar *data = NULL;
    gsize len = 0;
    if (!g_file_get_contents(s->state_path, &data, &len, NULL))
        return;

    gchar **lines = g_strsplit(data, "\n", -1);
    gchar *expected_socket = g_strdup_printf("socket %s", sock);
    if (lines[0] && g_strcmp0(lines[0], STATE_VERSION) == 0
        && lines[1] && g_strcmp0(lines[1], expected_socket) == 0) {
        for (guint i = 2; lines[i]; i++) {
            if (lines[i][0] == '\0')
                continue;
            char *end = NULL;
            guint64 id = g_ascii_strtoull(lines[i], &end, 10);
            if (end && *end == '\0' && id != 0)
                pinned_add(s, id);
        }
    }
    g_free(expected_socket);
    g_strfreev(lines);
    g_free(data);
}

static void prune_pinned(PinState *s)
{
    if (!s->pinned || g_hash_table_size(s->pinned) == 0)
        return;
    GArray *dead = g_array_new(FALSE, FALSE, sizeof(gint64));
    GHashTableIter iter;
    gpointer key;
    g_hash_table_iter_init(&iter, s->pinned);
    while (g_hash_table_iter_next(&iter, &key, NULL)) {
        gint64 id = *(gint64 *) key;
        if (!find_window(s, (guint64) id))
            g_array_append_val(dead, id);
    }
    if (dead->len > 0) {
        for (guint i = 0; i < dead->len; i++) {
            gint64 id = g_array_index(dead, gint64, i);
            g_hash_table_remove(s->pinned, &id);
            if (s->last_pinned == (guint64) id)
                s->last_pinned = 0;
        }
        save_pinned(s);
    }
    g_array_free(dead, TRUE);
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
    send_all(fd, json, strlen(json));
    close(fd);
}

static void niri_move_floating(guint64 id)
{
    char req[192];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"MoveWindowToFloating\":{\"id\":%"
        G_GUINT64_FORMAT "}}}\n", id);
    if (len > 0 && (gsize) len < sizeof(req)) {
        if (pin_debug())
            fprintf(stderr, "[win98-pin] float window %" G_GUINT64_FORMAT "\n",
                id);
        niri_send_action(req);
    }
}

static void niri_move_to_workspace(guint64 window_id, guint64 workspace_id)
{
    char req[256];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"MoveWindowToWorkspace\":{"
        "\"window_id\":%" G_GUINT64_FORMAT ","
        "\"reference\":{\"Id\":%" G_GUINT64_FORMAT "},"
        "\"focus\":false}}}\n",
        window_id, workspace_id);
    if (len > 0 && (gsize) len < sizeof(req)) {
        if (pin_debug())
            fprintf(stderr,
                "[win98-pin] move window %" G_GUINT64_FORMAT
                " to workspace %" G_GUINT64_FORMAT "\n",
                window_id, workspace_id);
        niri_send_action(req);
    }
}

static void niri_resize_window(guint64 id, gboolean height, int delta)
{
    char req[256];
    int len = g_snprintf(req, sizeof(req),
        "{\"Action\":{\"%s\":{\"id\":%" G_GUINT64_FORMAT ","
        "\"change\":{\"AdjustProportion\":%.1f}}}}\n",
        height ? "SetWindowHeight" : "SetWindowWidth", id, (double) delta);
    if (len > 0 && (gsize) len < sizeof(req)) {
        if (pin_debug())
            fprintf(stderr,
                "[win98-pin] resize window %" G_GUINT64_FORMAT
                " %s by %d%%\n",
                id, height ? "height" : "width", delta);
        niri_send_action(req);
    }
}

/* ------------------------------------------------------------------------- */
/* reconciliation: keep pinned windows floating on the active workspace      */
/* ------------------------------------------------------------------------- */

static void reconcile_now(PinState *s)
{
    if (!s->have_ws_state || !s->have_win_state || !s->pinned)
        return;
    if (g_hash_table_size(s->pinned) == 0)
        return;

    GArray *ids = g_array_new(FALSE, FALSE, sizeof(gint64));
    GHashTableIter iter;
    gpointer key;
    g_hash_table_iter_init(&iter, s->pinned);
    while (g_hash_table_iter_next(&iter, &key, NULL)) {
        gint64 id = *(gint64 *) key;
        g_array_append_val(ids, id);
    }

    for (guint i = 0; i < ids->len; i++) {
        guint64 id = (guint64) g_array_index(ids, gint64, i);
        WinInfo *win = find_window(s, id);
        if (!win || !win->has_workspace)
            continue;
        WsInfo *ws = find_workspace(s, win->workspace_id);
        if (!ws)
            continue;

        if (!win->is_floating)
            niri_move_floating(id);

        if (ws->output && *ws->output) {
            WsInfo *target = find_active_workspace_for_output(s, ws->output);
            if (target && target->id != win->workspace_id)
                niri_move_to_workspace(id, target->id);
        }
    }
    g_array_free(ids, TRUE);
}

static gboolean reconcile_cb(gpointer data)
{
    PinState *s = data;
    s->reconcile_id = 0;
    reconcile_now(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconcile(PinState *s)
{
    if (s->reconcile_id == 0)
        s->reconcile_id = g_timeout_add(RECONCILE_MS, reconcile_cb, s);
}

/* ------------------------------------------------------------------------- */
/* state updates                                                              */
/* ------------------------------------------------------------------------- */

static WsInfo *ws_from_json(JsonObject *obj)
{
    WsInfo *ws = g_new0(WsInfo, 1);
    if (!json_get_u64(obj, "id", &ws->id)) {
        ws_free(ws);
        return NULL;
    }
    ws->output = json_get_string_dup(obj, "output");
    ws->is_active = json_get_bool(obj, "is_active");
    ws->is_focused = json_get_bool(obj, "is_focused");
    return ws;
}

static WinInfo *win_from_json(JsonObject *obj)
{
    WinInfo *win = g_new0(WinInfo, 1);
    if (!json_get_u64(obj, "id", &win->id)) {
        win_free(win);
        return NULL;
    }
    win->has_workspace = json_get_u64(obj, "workspace_id", &win->workspace_id);
    win->is_focused = json_get_bool(obj, "is_focused");
    win->is_floating = json_get_bool(obj, "is_floating");
    return win;
}

static void set_window_focus(PinState *s, gboolean has_id, guint64 id)
{
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        win->is_focused = has_id && win->id == id;
    }
    s->focused_win = has_id ? id : 0;
}

static guint64 focused_window_id(PinState *s)
{
    if (s->windows) {
        for (guint i = 0; i < s->windows->len; i++) {
            WinInfo *win = g_ptr_array_index(s->windows, i);
            if (win->is_focused)
                return win->id;
        }
    }
    if (s->focused_win != 0 && find_window(s, s->focused_win))
        return s->focused_win;
    return 0;
}

static void parse_workspaces_changed(PinState *s, JsonNode *payload)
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
    guint64 focused = 0;
    guint len = json_array_get_length(arr);
    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(arr, i);
        if (!item || !JSON_NODE_HOLDS_OBJECT(item))
            continue;
        WsInfo *ws = ws_from_json(json_node_get_object(item));
        if (!ws)
            continue;
        if (ws->is_focused)
            focused = ws->id;
        g_ptr_array_add(next, ws);
    }
    g_ptr_array_unref(s->workspaces);
    s->workspaces = next;
    s->focused_ws = focused;
    s->have_ws_state = TRUE;
}

static void parse_windows_changed(PinState *s, JsonNode *payload)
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
    guint64 focused = 0;
    guint len = json_array_get_length(arr);
    for (guint i = 0; i < len; i++) {
        JsonNode *item = json_array_get_element(arr, i);
        if (!item || !JSON_NODE_HOLDS_OBJECT(item))
            continue;
        WinInfo *win = win_from_json(json_node_get_object(item));
        if (!win)
            continue;
        if (win->is_focused)
            focused = win->id;
        g_ptr_array_add(next, win);
    }
    g_ptr_array_unref(s->windows);
    s->windows = next;
    s->focused_win = focused;
    s->have_win_state = TRUE;
    prune_pinned(s);
}

static void parse_window_opened_or_changed(PinState *s, JsonNode *payload)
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

    gboolean replaced = FALSE;
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *old = g_ptr_array_index(s->windows, i);
        if (old->id == win->id) {
            g_ptr_array_index(s->windows, i) = win;
            win_free(old);
            replaced = TRUE;
            break;
        }
    }
    if (!replaced)
        g_ptr_array_add(s->windows, win);
    if (win->is_focused)
        set_window_focus(s, TRUE, win->id);
}

static void remove_window(PinState *s, guint64 id)
{
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->id == id) {
            g_ptr_array_remove_index(s->windows, i);
            break;
        }
    }
    if (s->focused_win == id)
        s->focused_win = 0;
}

static void update_workspace_activated(PinState *s, guint64 id,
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
    if (focused)
        s->focused_ws = id;
}

static void handle_event(PinState *s, const char *key, JsonNode *payload)
{
    s->stream_established = TRUE;

    if (strcmp(key, "WorkspacesChanged") == 0) {
        parse_workspaces_changed(s, payload);
        schedule_reconcile(s);
    } else if (strcmp(key, "WindowsChanged") == 0) {
        parse_windows_changed(s, payload);
        schedule_reconcile(s);
    } else if (strcmp(key, "WindowOpenedOrChanged") == 0) {
        parse_window_opened_or_changed(s, payload);
        schedule_reconcile(s);
    } else if (strcmp(key, "WindowClosed") == 0) {
        guint64 id = 0;
        if (payload && JSON_NODE_HOLDS_OBJECT(payload)
            && json_get_u64(json_node_get_object(payload), "id", &id)) {
            remove_window(s, id);
            if (pinned_remove(s, id))
                save_pinned(s);
        }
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
            schedule_reconcile(s);
        }
    }
}

static void handle_line(PinState *s, const char *line)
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

static void process_lines(PinState *s)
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

static void niri_clear_state(PinState *s)
{
    if (s->workspaces)
        g_ptr_array_set_size(s->workspaces, 0);
    if (s->windows)
        g_ptr_array_set_size(s->windows, 0);
    if (s->inbuf)
        g_byte_array_set_size(s->inbuf, 0);
    s->have_ws_state = FALSE;
    s->have_win_state = FALSE;
    s->focused_ws = 0;
    s->focused_win = 0;
    if (s->reconcile_id != 0) {
        g_source_remove(s->reconcile_id);
        s->reconcile_id = 0;
    }
}

static gboolean niri_fd_cb(gint fd, GIOCondition cond, gpointer data)
{
    PinState *s = data;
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
    PinState *s = data;
    s->reconnect_id = 0;
    niri_connect(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconnect(PinState *s)
{
    if (s->reconnect_id == 0)
        s->reconnect_id = g_timeout_add(RECONNECT_MS, reconnect_cb, s);
}

static void niri_disconnect(PinState *s, gboolean from_callback,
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
    niri_clear_state(s);
    if (s->stream_established) {
        s->stream_established = FALSE;
        if (s->pinned && g_hash_table_size(s->pinned) > 0) {
            g_hash_table_remove_all(s->pinned);
            save_pinned(s);
        }
    }
    if (reconnect)
        schedule_reconnect(s);
}

static void niri_connect(PinState *s)
{
    if (s->niri_fd >= 0)
        return;

    const char *path = g_getenv("NIRI_SOCKET");
    if (!path || path[0] == '\0') {
        schedule_reconnect(s);
        return;
    }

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
/* control socket: `win98-pin toggle`                                         */
/* ------------------------------------------------------------------------- */

static char *control_path(void)
{
    const char *runtime = g_get_user_runtime_dir();
    char *path = g_build_filename(runtime, "win98-pin.sock", NULL);
    if (path && strlen(path) < sizeof(((struct sockaddr_un *) 0)->sun_path))
        return path;
    g_free(path);
    return g_strdup_printf("/tmp/win98-pin-%u.sock", (unsigned) getuid());
}

static const char *toggle_pin(PinState *s)
{
    guint64 id = focused_window_id(s);
    if (id == 0) {
        if (pin_debug())
            fprintf(stderr, "[win98-pin] toggle: no focused window\n");
        return "none\n";
    }

    if (pinned_contains(s, id)) {
        pinned_remove(s, id);
        if (s->last_pinned == id)
            s->last_pinned = 0;
        save_pinned(s);
        if (pin_debug())
            fprintf(stderr, "[win98-pin] unpinned window %" G_GUINT64_FORMAT
                "\n", id);
        return "unpinned\n";
    }

    pinned_add(s, id);
    s->last_pinned = id;
    save_pinned(s);
    if (pin_debug())
        fprintf(stderr, "[win98-pin] pinned window %" G_GUINT64_FORMAT "\n",
            id);
    schedule_reconcile(s);
    return "pinned\n";
}

static guint64 resize_target_id(PinState *s)
{
    guint64 focused = focused_window_id(s);
    if (focused != 0 && pinned_contains(s, focused))
        return focused;

    WsInfo *focused_ws = find_workspace(s, s->focused_ws);
    guint64 active_ws = focused_ws ? focused_ws->id : 0;
    if (focused_ws) {
        WsInfo *active = find_active_workspace_for_output(s, focused_ws->output);
        if (active)
            active_ws = active->id;
    }

    if (s->last_pinned != 0 && pinned_contains(s, s->last_pinned)) {
        WinInfo *last = find_window(s, s->last_pinned);
        if (last && last->has_workspace && last->workspace_id == active_ws)
            return s->last_pinned;
    }

    if (active_ws != 0 && s->windows) {
        for (guint i = 0; i < s->windows->len; i++) {
            WinInfo *win = g_ptr_array_index(s->windows, i);
            if (win->has_workspace && win->workspace_id == active_ws
                && pinned_contains(s, win->id))
                return win->id;
        }
    }

    if (s->last_pinned != 0 && pinned_contains(s, s->last_pinned))
        return s->last_pinned;

    if (s->pinned && g_hash_table_size(s->pinned) > 0) {
        GHashTableIter iter;
        gpointer key;
        g_hash_table_iter_init(&iter, s->pinned);
        if (g_hash_table_iter_next(&iter, &key, NULL))
            return (guint64) *(gint64 *) key;
    }
    return 0;
}

static const char *resize_pinned(PinState *s, gboolean height, int delta)
{
    if (delta == 0)
        return "error\n";
    if (delta < -90)
        delta = -90;
    if (delta > 90)
        delta = 90;

    guint64 id = resize_target_id(s);
    if (id == 0) {
        if (pin_debug())
            fprintf(stderr, "[win98-pin] resize: no pinned window\n");
        return "none\n";
    }

    niri_resize_window(id, height, delta);
    return "resized\n";
}

static gboolean ctrl_cb(gint fd, GIOCondition cond, gpointer data)
{
    PinState *s = data;
    (void) fd;
    (void) cond;

    for (;;) {
        int cfd = accept(s->ctrl_fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 500000;
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

        char buf[128];
        ssize_t n = read(cfd, buf, sizeof(buf) - 1);
        if (n > 0) {
            buf[n] = '\0';
            g_strstrip(buf);
            if (strcmp(buf, "toggle") == 0) {
                const char *resp = toggle_pin(s);
                send_all(cfd, resp, strlen(resp));
            } else if (strcmp(buf, "unpin-all") == 0) {
                g_hash_table_remove_all(s->pinned);
                s->last_pinned = 0;
                save_pinned(s);
                const char *resp = "ok\n";
                send_all(cfd, resp, strlen(resp));
            } else if (strcmp(buf, "list") == 0) {
                GString *out = g_string_new(NULL);
                GHashTableIter iter;
                gpointer key;
                g_hash_table_iter_init(&iter, s->pinned);
                while (g_hash_table_iter_next(&iter, &key, NULL)) {
                    gint64 id = *(gint64 *) key;
                    g_string_append_printf(out, "%" G_GINT64_FORMAT "\n", id);
                }
                send_all(cfd, out->str, out->len);
                g_string_free(out, TRUE);
            } else if (g_str_has_prefix(buf, "resize ")) {
                char axis[16] = {0};
                int delta = 0;
                const char *resp = "error\n";
                if (sscanf(buf, "resize %15s %d", axis, &delta) == 2) {
                    if (strcmp(axis, "width") == 0)
                        resp = resize_pinned(s, FALSE, delta);
                    else if (strcmp(axis, "height") == 0)
                        resp = resize_pinned(s, TRUE, delta);
                }
                send_all(cfd, resp, strlen(resp));
            } else {
                const char *resp = "error\n";
                send_all(cfd, resp, strlen(resp));
            }
        }
        close(cfd);
    }
    return TRUE;
}

static gboolean setup_control_socket(PinState *s)
{
    unlink(s->ctrl_path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0)
        return FALSE;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(s->ctrl_path) >= sizeof(addr.sun_path)) {
        close(fd);
        return FALSE;
    }
    addr.sun_family = AF_UNIX;
    g_strlcpy(addr.sun_path, s->ctrl_path, sizeof(addr.sun_path));
    if (bind(fd, (struct sockaddr *) &addr, sizeof(addr)) < 0) {
        close(fd);
        return FALSE;
    }
    chmod(s->ctrl_path, 0600);
    if (listen(fd, 16) < 0) {
        close(fd);
        unlink(s->ctrl_path);
        return FALSE;
    }

    s->ctrl_fd = fd;
    s->ctrl_watch = g_unix_fd_add(fd, G_IO_IN | G_IO_ERR | G_IO_HUP,
        ctrl_cb, s);
    if (s->ctrl_watch == 0) {
        close(fd);
        s->ctrl_fd = -1;
        unlink(s->ctrl_path);
        return FALSE;
    }
    return TRUE;
}

static int run_client(const char *command)
{
    char *path = control_path();
    int fd = -1;
    for (int attempt = 0; attempt < 5; attempt++) {
        fd = unix_connect(path);
        if (fd >= 0)
            break;
        g_usleep(20000);
    }
    g_free(path);
    if (fd < 0)
        return 1;

    char request[64];
    int len = g_snprintf(request, sizeof(request), "%s\n", command);
    if (len <= 0 || (gsize) len >= sizeof(request)) {
        close(fd);
        return 1;
    }
    send_all(fd, request, (size_t) len);

    char response[256];
    ssize_t n = read(fd, response, sizeof(response) - 1);
    close(fd);
    if (n > 0) {
        response[n] = '\0';
        fputs(response, stdout);
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* main                                                                       */
/* ------------------------------------------------------------------------- */

static gboolean quit_cb(gpointer data)
{
    GMainLoop *loop = data;
    g_main_loop_quit(loop);
    return G_SOURCE_REMOVE;
}

static void state_free(PinState *s)
{
    if (s->niri_watch != 0)
        g_source_remove(s->niri_watch);
    if (s->reconnect_id != 0)
        g_source_remove(s->reconnect_id);
    if (s->reconcile_id != 0)
        g_source_remove(s->reconcile_id);
    if (s->niri_fd >= 0)
        close(s->niri_fd);
    if (s->ctrl_watch != 0)
        g_source_remove(s->ctrl_watch);
    if (s->ctrl_fd >= 0)
        close(s->ctrl_fd);
    if (s->ctrl_path)
        unlink(s->ctrl_path);
    if (s->workspaces)
        g_ptr_array_unref(s->workspaces);
    if (s->windows)
        g_ptr_array_unref(s->windows);
    if (s->pinned)
        g_hash_table_unref(s->pinned);
    if (s->inbuf)
        g_byte_array_unref(s->inbuf);
    g_free(s->ctrl_path);
    g_free(s->state_path);
}

int main(int argc, char **argv)
{
    if (argc >= 2) {
        if (strcmp(argv[1], "toggle") == 0 && argc == 2)
            return run_client("toggle");
        if (strcmp(argv[1], "unpin-all") == 0 && argc == 2)
            return run_client("unpin-all");
        if (strcmp(argv[1], "list") == 0 && argc == 2)
            return run_client("list");
        if (strcmp(argv[1], "resize") == 0) {
            if (argc == 4
                && (strcmp(argv[2], "width") == 0
                    || strcmp(argv[2], "height") == 0)) {
                char *end = NULL;
                long delta = strtol(argv[3], &end, 10);
                if (end && *end == '\0' && delta >= -90 && delta <= 90
                    && delta != 0) {
                    char command[64];
                    g_snprintf(command, sizeof(command), "resize %s %ld",
                        argv[2], delta);
                    return run_client(command);
                }
            }
            fprintf(stderr,
                "usage: win98-pin resize width|height +/-PERCENT\n");
            return 2;
        }
        if ((strcmp(argv[1], "--help") == 0
                || strcmp(argv[1], "-h") == 0)
            && argc == 2) {
            printf("usage: win98-pin [toggle|unpin-all|list|"
                "resize width|height +/-PERCENT]\n");
            return 0;
        }
        fprintf(stderr, "win98-pin: unknown command '%s'\n", argv[1]);
        return 2;
    }

    PinState *s = g_new0(PinState, 1);
    s->workspaces = g_ptr_array_new_with_free_func(ws_free);
    s->windows = g_ptr_array_new_with_free_func(win_free);
    s->pinned = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free,
        NULL);
    s->inbuf = g_byte_array_new();
    s->niri_fd = -1;
    s->ctrl_fd = -1;
    s->ctrl_path = control_path();
    s->state_path = g_build_filename(g_get_user_runtime_dir(),
        "win98-pin.state", NULL);

    load_pinned(s);

    if (!setup_control_socket(s)) {
        fprintf(stderr, "[win98-pin] failed to bind control socket %s: %s\n",
            s->ctrl_path, g_strerror(errno));
        state_free(s);
        g_free(s);
        return 1;
    }

    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_unix_signal_add(SIGTERM, quit_cb, loop);
    g_unix_signal_add(SIGINT, quit_cb, loop);
    niri_connect(s);

    if (pin_debug())
        fprintf(stderr, "[win98-pin] daemon started (socket %s)\n",
            s->ctrl_path);

    g_main_loop_run(loop);

    state_free(s);
    g_main_loop_unref(loop);
    g_free(s);
    return 0;
}
