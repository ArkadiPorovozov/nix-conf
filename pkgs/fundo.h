/*
 * Shared, persistent undo journal for file moves between dicons and libfm.
 *
 * The journal lives in ~/.local/share/nixos-config/file-undo.log and is
 * protected by an exclusive flock.  Each entry is one user action containing
 * one or more moves (src -> dest).  A cursor separates applied history from
 * the redo tail, so both processes undo/redo the same chronological stack.
 *
 * This is a static implementation header: it is included by exactly one
 * translation unit in dicons and by libfm's fm-file-undo.c.
 */

#ifndef FUNDO_H
#define FUNDO_H

#include <glib.h>
#include <glib/gstdio.h>
#include <gio/gio.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>

typedef struct {
    gchar *src;
    gchar *dest;
} FundoMove;

typedef struct {
    GPtrArray *moves;
    gint64 ts;
} FundoAction;

static G_GNUC_UNUSED FundoMove *fundo_move_new(const gchar *src, const gchar *dest)
{
    FundoMove *m = g_new0(FundoMove, 1);
    m->src = g_strdup(src);
    m->dest = g_strdup(dest);
    return m;
}

static G_GNUC_UNUSED void fundo_move_free(gpointer data)
{
    FundoMove *m = data;
    if (!m)
        return;
    g_free(m->src);
    g_free(m->dest);
    g_free(m);
}

static G_GNUC_UNUSED FundoAction *fundo_action_new(void)
{
    FundoAction *a = g_new0(FundoAction, 1);
    a->moves = g_ptr_array_new_with_free_func(fundo_move_free);
    return a;
}

static G_GNUC_UNUSED FundoAction *fundo_action_copy(const FundoAction *src)
{
    if (!src)
        return NULL;
    FundoAction *a = fundo_action_new();
    a->ts = src->ts;
    for (guint i = 0; i < src->moves->len; i++) {
        FundoMove *m = g_ptr_array_index(src->moves, i);
        g_ptr_array_add(a->moves, fundo_move_new(m->src, m->dest));
    }
    return a;
}

static G_GNUC_UNUSED void fundo_action_free(gpointer data)
{
    FundoAction *a = data;
    if (!a)
        return;
    if (a->moves)
        g_ptr_array_free(a->moves, TRUE);
    g_free(a);
}

static G_GNUC_UNUSED gchar *fundo_journal_path(void)
{
    return g_build_filename(g_get_user_data_dir(), "nixos-config",
        "file-undo.log", NULL);
}

static G_GNUC_UNUSED int fundo_open_locked(void)
{
    gchar *dir = g_build_filename(g_get_user_data_dir(), "nixos-config", NULL);
    g_mkdir_with_parents(dir, 0700);
    g_free(dir);
    gchar *path = fundo_journal_path();
    int fd = g_open(path, O_RDWR | O_CREAT, 0600);
    g_free(path);
    if (fd < 0)
        return -1;
    while (flock(fd, LOCK_EX) < 0) {
        if (errno != EINTR) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

static G_GNUC_UNUSED gchar *fundo_read_fd(int fd)
{
    if (lseek(fd, 0, SEEK_SET) < 0)
        return NULL;
    GString *s = g_string_new(NULL);
    gchar buf[4096];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            g_string_append_len(s, buf, (gssize) n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0) {
            g_string_free(s, TRUE);
            return NULL;
        }
        break;
    }
    return g_string_free(s, FALSE);
}

static G_GNUC_UNUSED GPtrArray *fundo_parse(const gchar *data, gint *cursor_out,
    guint64 *epoch_out)
{
    GPtrArray *actions = g_ptr_array_new_with_free_func(fundo_action_free);
    gint cursor = 0;
    guint64 epoch = 0;
    if (cursor_out)
        *cursor_out = 0;
    if (epoch_out)
        *epoch_out = 0;
    if (!data || !*data)
        return actions;
    gchar **lines = g_strsplit(data, "\n", -1);
    gint start = 0;
    if (lines[0] && g_str_has_prefix(lines[0], "v1 ")) {
        gchar **hdr = g_strsplit(lines[0], " ", 4);
        if (hdr[0] && hdr[1] && hdr[2] && hdr[3]
            && strcmp(hdr[0], "v1") == 0) {
            cursor = (gint) g_ascii_strtoll(hdr[1], NULL, 10);
            epoch = g_ascii_strtoull(hdr[3], NULL, 10);
            start = 1;
        }
        g_strfreev(hdr);
    }
    for (gint i = start; lines[i]; i++) {
        if (!lines[i][0])
            continue;
        gchar **tok = g_strsplit(lines[i], " ", -1);
        guint ntok = g_strv_length(tok);
        if (ntok >= 3 && g_strcmp0(tok[0], "A") == 0) {
            gint64 ts = g_ascii_strtoll(tok[1], NULL, 10);
            gint n = (gint) g_ascii_strtoll(tok[2], NULL, 10);
            if (n >= 0 && ntok == (guint) (3 + 2 * n)) {
                FundoAction *a = fundo_action_new();
                a->ts = ts;
                for (gint j = 0; j < n; j++) {
                    gsize slen = 0, dlen = 0;
                    guchar *sb = g_base64_decode(tok[3 + 2 * j], &slen);
                    guchar *db = g_base64_decode(tok[4 + 2 * j], &dlen);
                    if (sb && db && slen > 0 && dlen > 0) {
                        gchar *src = g_strndup((const gchar *) sb, slen);
                        gchar *dest = g_strndup((const gchar *) db, dlen);
                        g_ptr_array_add(a->moves, fundo_move_new(src, dest));
                        g_free(src);
                        g_free(dest);
                    }
                    g_free(sb);
                    g_free(db);
                }
                if (a->moves->len > 0)
                    g_ptr_array_add(actions, a);
                else
                    fundo_action_free(a);
            }
        }
        g_strfreev(tok);
    }
    g_strfreev(lines);
    if (cursor < 0)
        cursor = 0;
    if (cursor > (gint) actions->len)
        cursor = (gint) actions->len;
    if (cursor_out)
        *cursor_out = cursor;
    if (epoch_out)
        *epoch_out = epoch;
    return actions;
}

static G_GNUC_UNUSED gchar *fundo_serialize(GPtrArray *actions, gint cursor, guint64 epoch)
{
    GString *out = g_string_new(NULL);
    g_string_append_printf(out, "v1 %d %u %" G_GUINT64_FORMAT "\n",
        cursor, actions->len, epoch);
    for (guint i = 0; i < actions->len; i++) {
        FundoAction *a = g_ptr_array_index(actions, i);
        g_string_append_printf(out, "A %" G_GINT64_FORMAT " %u",
            a->ts, a->moves->len);
        for (guint j = 0; j < a->moves->len; j++) {
            FundoMove *m = g_ptr_array_index(a->moves, j);
            gchar *sb = g_base64_encode((const guchar *) m->src, strlen(m->src));
            gchar *db = g_base64_encode((const guchar *) m->dest, strlen(m->dest));
            g_string_append_printf(out, " %s %s", sb, db);
            g_free(sb);
            g_free(db);
        }
        g_string_append_c(out, '\n');
    }
    return g_string_free(out, FALSE);
}

static G_GNUC_UNUSED gboolean fundo_save_fd(int fd, GPtrArray *actions, gint cursor,
    guint64 epoch)
{
    gchar *text = fundo_serialize(actions, cursor, epoch);
    gsize left = strlen(text);
    const gchar *p = text;
    gboolean ok = ftruncate(fd, 0) == 0 && lseek(fd, 0, SEEK_SET) >= 0;
    while (ok && left > 0) {
        ssize_t n = write(fd, p, left);
        if (n > 0) {
            p += n;
            left -= (gsize) n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            ok = FALSE;
        }
    }
    if (ok)
        fsync(fd);
    g_free(text);
    return ok;
}

static G_GNUC_UNUSED gint64 fundo_max_ts(GPtrArray *actions)
{
    gint64 max_ts = 0;
    for (guint i = 0; i < actions->len; i++) {
        FundoAction *a = g_ptr_array_index(actions, i);
        if (a->ts > max_ts)
            max_ts = a->ts;
    }
    return max_ts;
}

/* Record one undoable action containing one or more src->dest moves. */
static G_GNUC_UNUSED gboolean fundo_record_moves(GPtrArray *moves, gint64 after_ts)
{
    if (!moves || moves->len == 0)
        return FALSE;
    int fd = fundo_open_locked();
    if (fd < 0)
        return FALSE;
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    guint64 epoch = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, &epoch);
    g_free(data);

    /* A new action discards the redo tail and invalidates local redo. */
    if (cursor < (gint) actions->len)
        g_ptr_array_set_size(actions, (guint) cursor);

    FundoAction *a = fundo_action_new();
    for (guint i = 0; i < moves->len; i++) {
        FundoMove *m = g_ptr_array_index(moves, i);
        if (!m || !m->src || !m->dest || !m->src[0] || !m->dest[0])
            continue;
        if (strcmp(m->src, m->dest) == 0)
            continue;
        g_ptr_array_add(a->moves, fundo_move_new(m->src, m->dest));
    }
    if (a->moves->len == 0) {
        fundo_action_free(a);
        g_ptr_array_free(actions, TRUE);
        close(fd);
        return FALSE;
    }
    gint64 now = g_get_real_time();
    gint64 max_ts = fundo_max_ts(actions);
    gint64 ts = now;
    if (max_ts >= ts)
        ts = max_ts + 1;
    if (after_ts >= ts)
        ts = after_ts + 1;
    a->ts = ts;
    g_ptr_array_add(actions, a);
    while (actions->len > 64)
        g_ptr_array_remove_index(actions, 0);
    cursor = (gint) actions->len;
    epoch++;
    gboolean ok = fundo_save_fd(fd, actions, cursor, epoch);
    g_ptr_array_free(actions, TRUE);
    close(fd);
    return ok;
}

/* Invalidate the redo tail (called when a local, non-journal action happens). */
static G_GNUC_UNUSED void fundo_clear_redo(void)
{
    int fd = fundo_open_locked();
    if (fd < 0)
        return;
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    guint64 epoch = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, &epoch);
    g_free(data);
    if (cursor < (gint) actions->len)
        g_ptr_array_set_size(actions, (guint) cursor);
    epoch++;
    fundo_save_fd(fd, actions, cursor, epoch);
    g_ptr_array_free(actions, TRUE);
    close(fd);
}

/* Peek timestamp of the action that undo/redo would visit next. */
static G_GNUC_UNUSED gboolean fundo_peek(gboolean undo, gint64 *ts_out, guint64 *epoch_out)
{
    int fd = fundo_open_locked();
    if (fd < 0) {
        if (ts_out)
            *ts_out = 0;
        if (epoch_out)
            *epoch_out = 0;
        return FALSE;
    }
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    guint64 epoch = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, &epoch);
    g_free(data);
    gboolean ok = FALSE;
    if (undo && cursor > 0) {
        FundoAction *a = g_ptr_array_index(actions, (guint) cursor - 1);
        if (ts_out)
            *ts_out = a->ts;
        ok = TRUE;
    } else if (!undo && cursor < (gint) actions->len) {
        FundoAction *a = g_ptr_array_index(actions, (guint) cursor);
        if (ts_out)
            *ts_out = a->ts;
        ok = TRUE;
    }
    if (epoch_out)
        *epoch_out = epoch;
    g_ptr_array_free(actions, TRUE);
    close(fd);
    return ok;
}

static G_GNUC_UNUSED guint64 fundo_get_epoch(void)
{
    int fd = fundo_open_locked();
    if (fd < 0)
        return 0;
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    guint64 epoch = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, &epoch);
    g_free(data);
    g_ptr_array_free(actions, TRUE);
    close(fd);
    return epoch;
}

/* Newest timestamp ever recorded in the journal (including undone tail). */
static G_GNUC_UNUSED gint64 fundo_newest_ts(void)
{
    int fd = fundo_open_locked();
    if (fd < 0)
        return 0;
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, NULL);
    g_free(data);
    gint64 ts = fundo_max_ts(actions);
    g_ptr_array_free(actions, TRUE);
    close(fd);
    return ts;
}

static G_GNUC_UNUSED gboolean fundo_copy_recursive(GFile *src, GFile *dest, GError **error)
{
    GError *err = NULL;
    GFileInfo *fi = g_file_query_info(src, "standard::type",
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, NULL, &err);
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
        gboolean ok = g_file_copy(src, dest,
            G_FILE_COPY_NOFOLLOW_SYMLINKS, NULL, NULL, NULL, &err);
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
        "standard::name,standard::type", G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
        NULL, &err);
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
        ok = fundo_copy_recursive(csrc, cdest, &err);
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

static G_GNUC_UNUSED void fundo_delete_recursive(GFile *file)
{
    GFileInfo *fi = g_file_query_info(file, "standard::type",
        G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, NULL, NULL);
    gboolean is_dir = fi && g_file_info_get_file_type(fi) == G_FILE_TYPE_DIRECTORY;
    if (fi)
        g_object_unref(fi);
    if (is_dir) {
        GFileEnumerator *en = g_file_enumerate_children(file, "standard::name",
            G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, NULL, NULL);
        if (en) {
            GFileInfo *info;
            while ((info = g_file_enumerator_next_file(en, NULL, NULL))) {
                GFile *ch = g_file_get_child(file, g_file_info_get_name(info));
                fundo_delete_recursive(ch);
                g_object_unref(ch);
                g_object_unref(info);
            }
            g_object_unref(en);
        }
    }
    g_file_delete(file, NULL, NULL);
}

static G_GNUC_UNUSED gboolean fundo_move_path_abs(const gchar *src, const gchar *dest)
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
        ok = fundo_copy_recursive(s, d, &err);
        if (err) {
            g_error_free(err);
            err = NULL;
        }
        if (ok)
            fundo_delete_recursive(s);
    }
    g_object_unref(s);
    g_object_unref(d);
    return ok;
}

static G_GNUC_UNUSED gboolean fundo_apply_action(FundoAction *a, gboolean undo)
{
    if (!a)
        return FALSE;
    if (!undo) {
        guint done = 0;
        for (; done < a->moves->len; done++) {
            FundoMove *m = g_ptr_array_index(a->moves, done);
            if (!fundo_move_path_abs(m->src, m->dest))
                break;
        }
        if (done < a->moves->len) {
            for (gint j = (gint) done - 1; j >= 0; j--) {
                FundoMove *m = g_ptr_array_index(a->moves, (guint) j);
                fundo_move_path_abs(m->dest, m->src);
            }
            return FALSE;
        }
        return TRUE;
    }
    gint i = (gint) a->moves->len - 1;
    for (; i >= 0; i--) {
        FundoMove *m = g_ptr_array_index(a->moves, (guint) i);
        if (!fundo_move_path_abs(m->dest, m->src))
            break;
    }
    if (i >= 0) {
        for (guint j = (guint) i + 1; j < a->moves->len; j++) {
            FundoMove *m = g_ptr_array_index(a->moves, j);
            fundo_move_path_abs(m->src, m->dest);
        }
        return FALSE;
    }
    return TRUE;
}

static G_GNUC_UNUSED gboolean fundo_perform(gboolean undo, FundoAction **performed_out)
{
    if (performed_out)
        *performed_out = NULL;
    int fd = fundo_open_locked();
    if (fd < 0)
        return FALSE;
    gchar *data = fundo_read_fd(fd);
    gint cursor = 0;
    guint64 epoch = 0;
    GPtrArray *actions = fundo_parse(data, &cursor, &epoch);
    g_free(data);
    gboolean performed = FALSE;
    if (undo && cursor > 0) {
        FundoAction *a = g_ptr_array_index(actions, (guint) cursor - 1);
        if (fundo_apply_action(a, TRUE)) {
            cursor--;
            fundo_save_fd(fd, actions, cursor, epoch);
            if (performed_out)
                *performed_out = fundo_action_copy(a);
            performed = TRUE;
        }
    } else if (!undo && cursor < (gint) actions->len) {
        FundoAction *a = g_ptr_array_index(actions, (guint) cursor);
        if (fundo_apply_action(a, FALSE)) {
            cursor++;
            fundo_save_fd(fd, actions, cursor, epoch);
            if (performed_out)
                *performed_out = fundo_action_copy(a);
            performed = TRUE;
        }
    }
    g_ptr_array_free(actions, TRUE);
    close(fd);
    return performed;
}

#endif /* FUNDO_H */
