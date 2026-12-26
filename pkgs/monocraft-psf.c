/*
 * monocraft-psf - convert Monocraft.ttf into a PSF2 Linux console font.
 *
 * No Python: this runs at Nix build time with FreeType only. At 18 px the
 * Monocraft advance is 12 px and all glyph bitmaps fit the 12x24 console
 * cell with the baseline at row 20 (verified bounds: 0..16 x 0..24, clipped
 * to the 12 px advance for the few wide symbols). The glyph bitmap is 1-bit.
 * The PSF2 unicode table is UTF-8 codepoints followed by 0xFF separators
 * (kbd's PSF2 format), which lets the kernel map Unicode/UTF-8 output.
 */
#include <ft2build.h>
#include FT_FREETYPE_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CELL_WIDTH 12
#define CELL_HEIGHT 24
#define ROW_BYTES ((CELL_WIDTH + 7) / 8)
#define GLYPH_BYTES (ROW_BYTES * CELL_HEIGHT)
#define BASELINE 20
#define PIXEL_SIZE 18
#define MAX_GLYPHS 512

static void die(const char *msg)
{
    fprintf(stderr, "monocraft-psf: %s\n", msg);
    exit(1);
}

static void add_cp(FT_Face face, uint32_t *cps, int *count, uint32_t cp)
{
    int i;

    if (*count >= MAX_GLYPHS)
        return;
    if (FT_Get_Char_Index(face, cp) == 0)
        return;
    for (i = 0; i < *count; i++) {
        if (cps[i] == cp)
            return;
    }
    cps[(*count)++] = cp;
}

static void add_range(FT_Face face, uint32_t *cps, int *count,
                      uint32_t first, uint32_t last)
{
    uint32_t cp;

    for (cp = first; cp <= last; cp++)
        add_cp(face, cps, count, cp);
}

static int render_glyph(FT_Face face, uint32_t cp, unsigned char *glyph)
{
    FT_UInt index;
    FT_Error err;
    FT_GlyphSlot slot;
    FT_Bitmap *bmp;
    int base_x, base_y, y, x;
    int pitch;

    index = FT_Get_Char_Index(face, cp);
    if (index == 0)
        return 1;

    err = FT_Load_Glyph(
        face,
        index,
        FT_LOAD_RENDER | FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP |
            FT_LOAD_TARGET_MONO
    );
    if (err) {
        fprintf(stderr, "monocraft-psf: FT_Load_Glyph(U+%04X) failed: %d\n",
                (unsigned)cp, err);
        return 1;
    }

    slot = face->glyph;
    bmp = &slot->bitmap;
    if (bmp->width == 0 || bmp->rows == 0)
        return 0;

    if (bmp->pixel_mode != FT_PIXEL_MODE_MONO) {
        fprintf(stderr, "monocraft-psf: U+%04X is not monochrome (mode %d)\n",
                (unsigned)cp, bmp->pixel_mode);
        return 1;
    }

    base_x = slot->bitmap_left;
    base_y = BASELINE - slot->bitmap_top;
    pitch = bmp->pitch;

    for (y = 0; y < (int)bmp->rows; y++) {
        const unsigned char *src;
        int dy = base_y + y;

        if (pitch >= 0)
            src = bmp->buffer + y * pitch;
        else
            src = bmp->buffer + ((int)bmp->rows - 1 - y) * (-pitch);

        if (dy < 0 || dy >= CELL_HEIGHT)
            continue;

        for (x = 0; x < (int)bmp->width; x++) {
            int dx = base_x + x;
            if (dx < 0 || dx >= CELL_WIDTH)
                continue;
            if (src[x >> 3] & (0x80 >> (x & 7))) {
                glyph[dy * ROW_BYTES + (dx >> 3)] |=
                    (unsigned char)(0x80 >> (dx & 7));
            }
        }
    }

    return 0;
}

static void write_u32(FILE *out, uint32_t v)
{
    unsigned char b[4];

    b[0] = (unsigned char)(v & 0xff);
    b[1] = (unsigned char)((v >> 8) & 0xff);
    b[2] = (unsigned char)((v >> 16) & 0xff);
    b[3] = (unsigned char)((v >> 24) & 0xff);
    if (fwrite(b, 1, sizeof(b), out) != sizeof(b))
        die("failed to write PSF2 header");
}

static void write_unicode_entry(FILE *out, uint32_t cp)
{
    if (cp < 0x80) {
        if (fputc((int)cp, out) == EOF)
            die("failed to write unicode table");
    } else if (cp < 0x800) {
        if (fputc((int)(0xc0 | (cp >> 6)), out) == EOF ||
            fputc((int)(0x80 | (cp & 0x3f)), out) == EOF)
            die("failed to write unicode table");
    } else {
        if (fputc((int)(0xe0 | (cp >> 12)), out) == EOF ||
            fputc((int)(0x80 | ((cp >> 6) & 0x3f)), out) == EOF ||
            fputc((int)(0x80 | (cp & 0x3f)), out) == EOF)
            die("failed to write unicode table");
    }
    if (fputc(0xff, out) == EOF)
        die("failed to write unicode separator");
}

int main(int argc, char **argv)
{
    FT_Library library;
    FT_Face face;
    FT_Error err;
    uint32_t cps[MAX_GLYPHS];
    unsigned char *glyphs;
    int count = 0;
    int i, out_count = 0;
    FILE *out;

    if (argc != 3) {
        fprintf(stderr, "usage: %s Monocraft.ttf monocraft-12x24.psfu\n",
                argv[0]);
        return 2;
    }

    err = FT_Init_FreeType(&library);
    if (err)
        die("FT_Init_FreeType failed");
    err = FT_New_Face(library, argv[1], 0, &face);
    if (err) {
        fprintf(stderr, "monocraft-psf: cannot open %s: %d\n", argv[1], err);
        return 1;
    }
    err = FT_Set_Pixel_Sizes(face, 0, PIXEL_SIZE);
    if (err)
        die("FT_Set_Pixel_Sizes failed");

    /* ASCII, Latin-1, Cyrillic, punctuation, currency, arrows, box drawing,
     * block elements and a few geometric/UI symbols. At most 501 codepoints,
     * comfortably below the 512-glyph kernel console limit. */
    add_range(face, cps, &count, 0x0020, 0x007e);
    add_range(face, cps, &count, 0x00a0, 0x00ff);
    add_range(face, cps, &count, 0x0400, 0x045f);
    add_range(face, cps, &count, 0x2010, 0x2027);
    add_cp(face, cps, &count, 0x2030);
    add_cp(face, cps, &count, 0x2039);
    add_cp(face, cps, &count, 0x203a);
    add_cp(face, cps, &count, 0x20ac);
    add_cp(face, cps, &count, 0x20bd);
    add_cp(face, cps, &count, 0x2116);
    add_cp(face, cps, &count, 0x2122);
    add_range(face, cps, &count, 0x2190, 0x2199);
    add_cp(face, cps, &count, 0x25a0);
    add_cp(face, cps, &count, 0x25a1);
    add_cp(face, cps, &count, 0x25b2);
    add_cp(face, cps, &count, 0x25ba);
    add_cp(face, cps, &count, 0x25bc);
    add_cp(face, cps, &count, 0x25c4);
    add_cp(face, cps, &count, 0x25cb);
    add_cp(face, cps, &count, 0x25cf);
    add_cp(face, cps, &count, 0x25d8);
    add_cp(face, cps, &count, 0x25d9);
    add_cp(face, cps, &count, 0x25e6);
    add_cp(face, cps, &count, 0x2605);
    add_cp(face, cps, &count, 0x2606);
    add_range(face, cps, &count, 0x2500, 0x257f);
    add_range(face, cps, &count, 0x2580, 0x259f);

    if (count == 0)
        die("font has no usable glyphs");

    glyphs = calloc((size_t)count, GLYPH_BYTES);
    if (!glyphs)
        die("out of memory");

    /* Keep only glyphs that render successfully; preserve codepoint order. */
    for (i = 0; i < count; i++) {
        unsigned char tmp[GLYPH_BYTES];

        memset(tmp, 0, sizeof(tmp));
        if (render_glyph(face, cps[i], tmp) != 0)
            continue;
        memcpy(glyphs + (size_t)out_count * GLYPH_BYTES, tmp, GLYPH_BYTES);
        cps[out_count++] = cps[i];
    }

    if (out_count == 0)
        die("no glyphs rendered");

    out = fopen(argv[2], "wb");
    if (!out)
        die("cannot open output font");

    /* PSF2 header: magic, version, headersize, flags (unicode table),
     * glyph count, bytes per glyph, height, width. */
    write_u32(out, 0x72b54a86u);
    write_u32(out, 0);
    write_u32(out, 32);
    write_u32(out, 1);
    write_u32(out, (uint32_t)out_count);
    write_u32(out, GLYPH_BYTES);
    write_u32(out, CELL_HEIGHT);
    write_u32(out, CELL_WIDTH);

    if (fwrite(glyphs, GLYPH_BYTES, (size_t)out_count, out) !=
        (size_t)out_count)
        die("failed to write glyph bitmaps");

    for (i = 0; i < out_count; i++)
        write_unicode_entry(out, cps[i]);

    if (fclose(out) != 0)
        die("failed to close output font");

    free(glyphs);
    FT_Done_Face(face);
    FT_Done_FreeType(library);

    printf("monocraft-psf: wrote %d glyphs (%dx%d, %d bytes/glyph) to %s\n",
           out_count, CELL_WIDTH, CELL_HEIGHT, GLYPH_BYTES, argv[2]);
    return 0;
}
