/*
 * cef_noframe - убирает белую CEF-полосу заголовка Spotify ("Spotify
 * Premium" с кнопкой закрытия), которую Chromium Embedded Framework рисует
 * сам на тайловых WM (Niri/Sway/Hyprland), когда композитор не даёт
 * server-side decorations. Это не GTK CSD и не DOM, поэтому ни GTK-тема,
 * ни Spicetify user.css её не убирают.
 *
 * Шим перехватывает экспортируемый CEF C API
 *     cef_window_t *cef_window_create_top_level(cef_window_delegate_t *)
 * и подменяет два колбэка в переданном делегате:
 *     is_frameless()                 -> 1 (окно без рамки CEF)
 *     with_standard_window_buttons() -> 0 (без кнопок окна CEF)
 *
 * Spotify сам рисует перетаскиваемую область (.body-drag-top), поэтому
 * frameless-окно остаётся управляемым.
 *
 * Раскладка cef_window_delegate_t (x86-64, 8-байтные указатели):
 *   cef_base_ref_counted_t  40  (size_t size + 4 указателя)
 *   cef_view_delegate_t    +88  (11 методов)
 *   cef_panel_delegate_t    +0
 *   cef_window_delegate_t: is_frameless = метод #11, +80
 *     => is_frameless                @ 208
 *     => with_standard_window_buttons @ 216
 * Смещения проверены на CEF 7559 (chromium-144) и 7922 (chromium-151).
 * Перед записью проверяем self-reported размер делегата: если CEF сменит
 * раскладку, шим молча ничего не делает, а не портит память.
 *
 * License: MIT (подход AlpSha/spotify-no-titlebar).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#define CEF_NOFRAME_OFF_IS_FRAMELESS  208
#define CEF_NOFRAME_OFF_STD_BUTTONS   216

typedef int (*cef_callback_t)(void *self, void *window);
typedef void *(*cef_create_top_level_t)(void *delegate);

static int cef_force_frameless(void *self, void *window) {
    (void)self;
    (void)window;
    return 1;
}

static int cef_force_no_buttons(void *self, void *window) {
    (void)self;
    (void)window;
    return 0;
}

static long cef_env_offset(const char *name, long fallback) {
    const char *value = getenv(name);
    char *end = NULL;
    long result;

    if (value == NULL || *value == '\0') {
        return fallback;
    }
    result = strtol(value, &end, 0);
    return (end != NULL && *end == '\0') ? result : fallback;
}

void *cef_window_create_top_level(void *delegate) {
    static cef_create_top_level_t real_create = NULL;
    int debug;

    if (real_create == NULL) {
        real_create = (cef_create_top_level_t)dlsym(RTLD_NEXT, "cef_window_create_top_level");
        if (real_create == NULL) {
            fprintf(stderr, "[cef-noframe] ERROR: original cef_window_create_top_level not found\n");
            return NULL;
        }
    }

    debug = getenv("CEF_NOFRAME_DEBUG") != NULL;

    if (delegate != NULL && getenv("CEF_NOFRAME_DISABLE") == NULL) {
        size_t size = *(size_t *)delegate;
        long off_frameless = cef_env_offset("CEF_NOFRAME_OFFSET", CEF_NOFRAME_OFF_IS_FRAMELESS);
        long off_buttons = cef_env_offset("CEF_NOFRAME_BTNS_OFFSET", CEF_NOFRAME_OFF_STD_BUTTONS);
        long need = (off_frameless > off_buttons ? off_frameless : off_buttons) + (long)sizeof(void *);

        if ((long)size >= need && off_frameless > 0) {
            *(cef_callback_t *)((char *)delegate + off_frameless) = cef_force_frameless;
            if (off_buttons > 0) {
                *(cef_callback_t *)((char *)delegate + off_buttons) = cef_force_no_buttons;
            }
            if (debug) {
                fprintf(stderr,
                        "[cef-noframe] frameless forced (delegate size=%zu, frameless@%ld, buttons@%ld)\n",
                        size, off_frameless, off_buttons);
            }
        } else if (debug) {
            fprintf(stderr,
                    "[cef-noframe] SKIP: delegate size=%zu < required %ld\n",
                    size, need);
        }
    } else if (debug) {
        fprintf(stderr, "[cef-noframe] passthrough\n");
    }

    return real_create(delegate);
}
