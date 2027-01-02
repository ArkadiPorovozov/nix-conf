/*
 * win98-steamws - always open Steam games on workspace "2" in Niri.
 *
 * Niri does not know which window belongs to a Steam game, and game app_ids
 * vary. This small daemon listens to Niri IPC EventStream, reads /proc/<pid>
 * environment (and ancestors) for SteamAppId/SteamGameId/STEAM_COMPAT_APP_ID,
 * and moves matching windows to the workspace named "2" the first time they
 * appear. User can still move the game away after it has been placed.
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
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#define RECONNECT_MS 1000
#define RECONCILE_MS 50
#define MAX_READ_BUFFER (1024 * 1024)
#define TARGET_WORKSPACE "2"

typedef struct {
    guint64 id;
    char *name;
} WsInfo;

typedef struct {
    guint64 id;
    gboolean has_workspace;
    guint64 workspace_id;
    gint64 pid;
    gboolean game_checked;
    gboolean is_game;
    gboolean placed;
} WinInfo;

typedef struct {
    GPtrArray *workspaces;
    GPtrArray *windows;

    gboolean have_ws_state;
    gboolean have_win_state;

    int niri_fd;
    guint niri_watch;
    guint reconnect_id;
    guint reconcile_id;
    GByteArray *inbuf;
} SteamWsState;

static void schedule_reconcile(SteamWsState *s);
static void niri_connect(SteamWsState *s);
static void niri_disconnect(SteamWsState *s, gboolean from_callback,
    gboolean reconnect);

static gboolean steamws_debug(void)
{
    return g_getenv("WIN98_STEAMWS_DEBUG") != NULL;
}

static void ws_free(gpointer data)
{
    WsInfo *ws = data;
    if (!ws)
        return;
    g_free(ws->name);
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

/* ------------------------------------------------------------------------- */
/* Steam game detection via /proc                                             */
/* ------------------------------------------------------------------------- */

static gboolean env_is_game_value(const char *entry, gsize len)
{
    const char *eq = memchr(entry, '=', len);
    if (!eq)
        return FALSE;
    gsize key_len = (gsize) (eq - entry);
    const char *val = eq + 1;
    gsize val_len = len - (gsize) (val - entry);
    if (val_len == 0)
        return FALSE;
    if (val_len == 1 && val[0] == '0')
        return FALSE;

#define KEY_IS(s) (key_len == sizeof(s) - 1 && memcmp(entry, s, sizeof(s) - 1) == 0)
    if (KEY_IS("SteamAppId") || KEY_IS("SteamGameId")
        || KEY_IS("STEAM_COMPAT_APP_ID"))
        return TRUE;
#undef KEY_IS
    return FALSE;
}

static gboolean proc_environ_is_game(pid_t pid)
{
    gchar *path = g_strdup_printf("/proc/%d/environ", (int) pid);
    gchar *data = NULL;
    gsize len = 0;
    gboolean result = FALSE;
    if (g_file_get_contents(path, &data, &len, NULL)) {
        gsize off = 0;
        while (off < len) {
            const gchar *entry = data + off;
            gsize remain = len - off;
            gsize elen = strnlen(entry, remain);
            if (elen > 0 && env_is_game_value(entry, elen)) {
                result = TRUE;
                break;
            }
            off += elen + 1;
        }
    }
    g_free(data);
    g_free(path);
    return result;
}

static gboolean proc_cmdline_is_game(pid_t pid)
{
    gchar *path = g_strdup_printf("/proc/%d/cmdline", (int) pid);
    gchar *data = NULL;
    gsize len = 0;
    gboolean result = FALSE;
    if (g_file_get_contents(path, &data, &len, NULL)) {
        for (gsize i = 0; i < len; i++) {
            if (data[i] == '\0')
                data[i] = ' ';
        }
        if ((len > 0 && strstr(data, "/steamapps/common/") != NULL)
            || (len > 0 && strstr(data, "/compatdata/") != NULL))
            result = TRUE;
    }
    g_free(data);
    g_free(path);
    return result;
}

static pid_t proc_ppid(pid_t pid)
{
    gchar *path = g_strdup_printf("/proc/%d/status", (int) pid);
    gchar *data = NULL;
    gsize len = 0;
    pid_t ppid = 0;
    if (g_file_get_contents(path, &data, &len, NULL)) {
        gchar **lines = g_strsplit(data, "\n", -1);
        for (guint i = 0; lines && lines[i]; i++) {
            if (g_str_has_prefix(lines[i], "PPid:")) {
                long value = strtol(lines[i] + 5, NULL, 10);
                if (value > 1 && value < G_MAXINT)
                    ppid = (pid_t) value;
                break;
            }
        }
        g_strfreev(lines);
    }
    g_free(data);
    g_free(path);
    return ppid;
}

static gboolean steam_pid_is_game(gint64 pid64)
{
    if (pid64 <= 1 || pid64 > G_MAXINT)
        return FALSE;
    pid_t pid = (pid_t) pid64;
    for (int depth = 0; depth < 12 && pid > 1; depth++) {
        if (proc_cmdline_is_game(pid) || proc_environ_is_game(pid))
            return TRUE;
        pid_t ppid = proc_ppid(pid);
        if (ppid <= 1 || ppid == pid)
            break;
        pid = ppid;
    }
    return FALSE;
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
        if (steamws_debug())
            fprintf(stderr,
                "[win98-steamws] move window %" G_GUINT64_FORMAT
                " to workspace %" G_GUINT64_FORMAT "\n",
                window_id, workspace_id);
        niri_send_action(req);
    }
}

/* ------------------------------------------------------------------------- */
/* state updates + reconciliation                                             */
/* ------------------------------------------------------------------------- */

static guint64 target_workspace_id(SteamWsState *s)
{
    if (!s->workspaces)
        return 0;
    for (guint i = 0; i < s->workspaces->len; i++) {
        WsInfo *ws = g_ptr_array_index(s->workspaces, i);
        if (ws->name && strcmp(ws->name, TARGET_WORKSPACE) == 0)
            return ws->id;
    }
    return 0;
}

static void reconcile_now(SteamWsState *s)
{
    if (!s->have_ws_state || !s->have_win_state)
        return;
    guint64 target = target_workspace_id(s);
    if (target == 0)
        return;

    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (!win->has_workspace || win->placed)
            continue;
        if (!win->game_checked) {
            if (win->pid <= 0)
                continue;
            win->is_game = steam_pid_is_game(win->pid);
            win->game_checked = TRUE;
            if (steamws_debug() && win->is_game)
                fprintf(stderr,
                    "[win98-steamws] window %" G_GUINT64_FORMAT
                    " pid %" G_GINT64_FORMAT " is a Steam game\n",
                    win->id, win->pid);
        }
        if (!win->is_game)
            continue;
        if (win->workspace_id == target) {
            win->placed = TRUE;
            continue;
        }
        niri_move_to_workspace(win->id, target);
        win->placed = TRUE;
    }
}

static gboolean reconcile_cb(gpointer data)
{
    SteamWsState *s = data;
    s->reconcile_id = 0;
    reconcile_now(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconcile(SteamWsState *s)
{
    if (s->reconcile_id == 0)
        s->reconcile_id = g_timeout_add(RECONCILE_MS, reconcile_cb, s);
}

static WsInfo *ws_from_json(JsonObject *obj)
{
    WsInfo *ws = g_new0(WsInfo, 1);
    if (!json_get_u64(obj, "id", &ws->id)) {
        ws_free(ws);
        return NULL;
    }
    ws->name = json_get_string_dup(obj, "name");
    return ws;
}

static WinInfo *win_from_json(JsonObject *obj)
{
    WinInfo *win = g_new0(WinInfo, 1);
    guint64 pid = 0;
    if (!json_get_u64(obj, "id", &win->id)) {
        win_free(win);
        return NULL;
    }
    win->has_workspace = json_get_u64(obj, "workspace_id", &win->workspace_id);
    if (json_get_u64(obj, "pid", &pid))
        win->pid = (gint64) pid;
    return win;
}

static void parse_workspaces_changed(SteamWsState *s, JsonNode *payload)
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
    s->have_ws_state = TRUE;
}

static void parse_windows_changed(SteamWsState *s, JsonNode *payload)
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
    s->have_win_state = TRUE;
}

static void parse_window_opened_or_changed(SteamWsState *s, JsonNode *payload)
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
            if (old->pid == win->pid) {
                win->game_checked = old->game_checked;
                win->is_game = old->is_game;
                win->placed = old->placed;
            }
            g_ptr_array_index(s->windows, i) = win;
            win_free(old);
            return;
        }
    }
    g_ptr_array_add(s->windows, win);
}

static void remove_window(SteamWsState *s, guint64 id)
{
    for (guint i = 0; i < s->windows->len; i++) {
        WinInfo *win = g_ptr_array_index(s->windows, i);
        if (win->id == id) {
            g_ptr_array_remove_index(s->windows, i);
            break;
        }
    }
}

static void handle_event(SteamWsState *s, const char *key, JsonNode *payload)
{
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
        }
    } else if (strcmp(key, "WindowFocusChanged") == 0) {
        /* no-op */
    }
}

static void handle_line(SteamWsState *s, const char *line)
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

static void process_lines(SteamWsState *s)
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

static void niri_clear_state(SteamWsState *s)
{
    if (s->workspaces)
        g_ptr_array_set_size(s->workspaces, 0);
    if (s->windows)
        g_ptr_array_set_size(s->windows, 0);
    if (s->inbuf)
        g_byte_array_set_size(s->inbuf, 0);
    s->have_ws_state = FALSE;
    s->have_win_state = FALSE;
    if (s->reconcile_id != 0) {
        g_source_remove(s->reconcile_id);
        s->reconcile_id = 0;
    }
}

static gboolean niri_fd_cb(gint fd, GIOCondition cond, gpointer data)
{
    SteamWsState *s = data;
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
    SteamWsState *s = data;
    s->reconnect_id = 0;
    niri_connect(s);
    return G_SOURCE_REMOVE;
}

static void schedule_reconnect(SteamWsState *s)
{
    if (s->reconnect_id == 0)
        s->reconnect_id = g_timeout_add(RECONNECT_MS, reconnect_cb, s);
}

static void niri_disconnect(SteamWsState *s, gboolean from_callback,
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
    if (reconnect)
        schedule_reconnect(s);
}

static void niri_connect(SteamWsState *s)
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

static gboolean quit_cb(gpointer data)
{
    GMainLoop *loop = data;
    g_main_loop_quit(loop);
    return G_SOURCE_REMOVE;
}

static void state_free(SteamWsState *s)
{
    if (s->niri_watch != 0)
        g_source_remove(s->niri_watch);
    if (s->reconnect_id != 0)
        g_source_remove(s->reconnect_id);
    if (s->reconcile_id != 0)
        g_source_remove(s->reconcile_id);
    if (s->niri_fd >= 0)
        close(s->niri_fd);
    if (s->workspaces)
        g_ptr_array_unref(s->workspaces);
    if (s->windows)
        g_ptr_array_unref(s->windows);
    if (s->inbuf)
        g_byte_array_unref(s->inbuf);
}

int main(int argc, char **argv)
{
    if (argc >= 2) {
        if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
            printf("usage: win98-steamws (no arguments; moves Steam game windows to workspace \"2\")\n");
            return 0;
        }
        fprintf(stderr, "win98-steamws: unknown argument '%s'\n", argv[1]);
        return 2;
    }

    SteamWsState *s = g_new0(SteamWsState, 1);
    s->workspaces = g_ptr_array_new_with_free_func(ws_free);
    s->windows = g_ptr_array_new_with_free_func(win_free);
    s->inbuf = g_byte_array_new();
    s->niri_fd = -1;

    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_unix_signal_add(SIGTERM, quit_cb, loop);
    g_unix_signal_add(SIGINT, quit_cb, loop);
    niri_connect(s);

    if (steamws_debug())
        fprintf(stderr, "[win98-steamws] daemon started\n");

    g_main_loop_run(loop);

    state_free(s);
    g_main_loop_unref(loop);
    g_free(s);
    return 0;
}
