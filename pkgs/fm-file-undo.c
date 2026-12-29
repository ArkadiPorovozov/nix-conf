/*
 *      fm-file-undo.c
 *
 *      Bridge between libfm file operations and the shared dicons/libfm
 *      move undo journal.
 */

#ifdef HAVE_CONFIG_H
#include <config.h>
#endif

#include "fm-utils.h"
#include "fundo.h"

struct _FmFileUndoBatch {
    GPtrArray *moves;
};

FmFileUndoBatch *fm_file_undo_batch_new(void)
{
    FmFileUndoBatch *batch = g_new0(FmFileUndoBatch, 1);
    batch->moves = g_ptr_array_new_with_free_func(fundo_move_free);
    return batch;
}

void fm_file_undo_batch_add(FmFileUndoBatch *batch, const char *src,
                            const char *dest)
{
    if (!batch || !src || !dest || !src[0] || !dest[0])
        return;
    if (strcmp(src, dest) == 0)
        return;
    g_ptr_array_add(batch->moves, fundo_move_new(src, dest));
}

void fm_file_undo_batch_add_file(FmFileUndoBatch *batch, GFile *src,
                                 GFile *dest)
{
    if (!batch || !src || !dest)
        return;
    gchar *src_path = g_file_get_path(src);
    gchar *dest_path = g_file_get_path(dest);
    if (src_path && dest_path)
        fm_file_undo_batch_add(batch, src_path, dest_path);
    g_free(src_path);
    g_free(dest_path);
}

void fm_file_undo_batch_free(FmFileUndoBatch *batch)
{
    if (!batch)
        return;
    if (batch->moves)
        g_ptr_array_free(batch->moves, TRUE);
    g_free(batch);
}

void fm_file_undo_batch_commit(FmFileUndoBatch *batch)
{
    if (!batch)
        return;
    if (batch->moves && batch->moves->len > 0)
        fundo_record_moves(batch->moves, 0);
    fm_file_undo_batch_free(batch);
}

gboolean fm_file_undo_perform(gboolean undo)
{
    return fundo_perform(undo, NULL);
}

gboolean fm_file_undo_can(gboolean undo)
{
    return fundo_peek(undo, NULL, NULL);
}
