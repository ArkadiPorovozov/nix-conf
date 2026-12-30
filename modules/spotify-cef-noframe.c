/*
 * cef_noframe - remove Spotify's CEF Views title bar ("Spotify Premium").
 *
 * Spotify creates its main window through CEF's Views API:
 *     cef_window_t *cef_window_create_top_level(cef_window_delegate_t *);
 * On tiling Wayland WMs (Niri/Sway/Hyprland) without server-side decorations
 * CEF draws its own white title bar. It is not GTK CSD and not part of the
 * xpui DOM, so neither the GTK theme nor Spicetify CSS can remove it.
 *
 * The shim interposes the exported CEF C API function and replaces two
 * callbacks in the delegate before calling the real implementation:
 *     is_frameless()                 -> 1 (CEF draws no frame)
 *     with_standard_window_buttons() -> 0 (CEF draws no window buttons)
 * Spotify already has its own drag region (.body-drag-top), and the Win98
 * title bar itself is rendered in the DOM by spicetify/win98-titlebar.js.
 *
 * cef_window_delegate_t layout (x86-64, 8-byte pointers, flattened C API):
 *   cef_base_ref_counted_t   40  (size_t size + 4 fn pointers)
 *   CefViewDelegate         +88  (11 methods)
 *   CefPanelDelegate         +0
 *   CefWindowDelegate:
 *     is_frameless                 @ +80  => 208
 *     with_standard_window_buttons @ +88  => 216
 *     (23 methods total => struct size 312)
 * Verified against Spotify 1.2.95.453.g0eeebbed with CEF 146.0.10
 * (chromium-146.0.7680.179): runtime delegate size is 312 and offsets
 * 208/216 are correct. The size check below makes a future CEF ABI change
 * fail safe (no patch) instead of corrupting callbacks.
 *
 * Runtime env vars:
 *   CEF_NOFRAME_DEBUG=1           log what it does to stderr
 *   CEF_NOFRAME_DISABLE=1         passthrough, patch nothing
 *   CEF_NOFRAME_OFFSET=<n>        override is_frameless byte offset
 *   CEF_NOFRAME_BTNS_OFFSET=<n>   override with_standard_window_buttons offset
 *   CEF_NOFRAME_ALLOW_ANY_SIZE=1  allow offsets on an unknown delegate size
 *
 * License: MIT (approach: AlpSha/spotify-no-titlebar).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#define CEF_NOFRAME_OFF_IS_FRAMELESS  208
#define CEF_NOFRAME_OFF_STD_BUTTONS   216
#define CEF_NOFRAME_KNOWN_SIZE        312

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
        int any_size = getenv("CEF_NOFRAME_ALLOW_ANY_SIZE") != NULL;

        if (!any_size && size != CEF_NOFRAME_KNOWN_SIZE) {
            fprintf(stderr,
                    "[cef-noframe] WARN: unsupported cef_window_delegate_t size=%zu (expected %d); "
                    "skipping patch to avoid memory corruption\n",
                    size, CEF_NOFRAME_KNOWN_SIZE);
        } else if ((long)size >= need && off_frameless > 0) {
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
