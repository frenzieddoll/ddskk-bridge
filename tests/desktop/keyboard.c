/* A US keyboard for tests/desktop/type.py on Wayland: a virtual one that
 * stays plugged in and has all the usual keys, as a real one. (wtype's has
 * only the keys it types, so that fcitx5 cannot press others, like Left.)
 *
 * Reads lines of keysym names, modifiers first (`Control_L j`), presses
 * them together and answers `ok`; `? NAME` answers `ok` or `missing`.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>
#include "virtual-keyboard-client.h"

static struct wl_seat *seat;
static struct zwp_virtual_keyboard_manager_v1 *manager;
static struct zwp_virtual_keyboard_v1 *keyboard;
static struct xkb_keymap *keymap;
static struct xkb_state *state;

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
    (void)data, (void)version;
    if (strcmp(interface, wl_seat_interface.name) == 0) {
        seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
    } else if (strcmp(interface, zwp_virtual_keyboard_manager_v1_interface.name) == 0) {
        manager = wl_registry_bind(registry, name, &zwp_virtual_keyboard_manager_v1_interface, 1);
    }
}

static void global_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data, (void)registry, (void)name;
}

static const struct wl_registry_listener listener = {global, global_remove};

/* The key that types `name`, or 0; `shift` if only with Shift. */
static xkb_keycode_t find(const char *name, int *shift) {
    xkb_keysym_t sym = name[0] && !name[1] ? xkb_utf32_to_keysym((unsigned char)name[0])
                                           : xkb_keysym_from_name(name, XKB_KEYSYM_NO_FLAGS);
    for (int level = 0; level < 2; level++) {
        for (xkb_keycode_t code = xkb_keymap_min_keycode(keymap);
             code <= xkb_keymap_max_keycode(keymap); code++) {
            const xkb_keysym_t *syms;
            if (xkb_keymap_key_get_syms_by_level(keymap, code, 0, level, &syms) == 1 &&
                syms[0] == sym) {
                *shift = level;
                return code;
            }
        }
    }
    return 0;
}

static void key(xkb_keycode_t code, int down) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    zwp_virtual_keyboard_v1_key(keyboard, (uint32_t)(now.tv_sec * 1000 + now.tv_nsec / 1000000),
                                code - 8, down);
    if (xkb_state_update_key(state, code, down ? XKB_KEY_DOWN : XKB_KEY_UP)) {
        zwp_virtual_keyboard_v1_modifiers(
            keyboard, xkb_state_serialize_mods(state, XKB_STATE_MODS_DEPRESSED),
            xkb_state_serialize_mods(state, XKB_STATE_MODS_LATCHED),
            xkb_state_serialize_mods(state, XKB_STATE_MODS_LOCKED),
            xkb_state_serialize_layout(state, XKB_STATE_LAYOUT_EFFECTIVE));
    }
}

static int press(char *line) {
    xkb_keycode_t held[8];
    int count = 0, shift = 0, has_shift = 0;
    for (char *name = strtok(line, " "); name && count < 7; name = strtok(NULL, " ")) {
        has_shift |= strcmp(name, "Shift_L") == 0;
        if (!(held[count++] = find(name, &shift))) {
            return 0;
        }
    }
    if (count == 0) {
        return 0;
    }
    if (shift && !has_shift) {
        int unused;
        held[count] = held[count - 1];
        held[count - 1] = find("Shift_L", &unused);
        count++;
    }
    for (int i = 0; i < count; i++) {
        key(held[i], 1);
    }
    while (count > 0) {
        key(held[--count], 0);
    }
    return 1;
}

int main(void) {
    struct wl_display *display = wl_display_connect(NULL);
    if (!display) {
        fputs("keyboard: no Wayland display\n", stderr);
        return 1;
    }
    wl_registry_add_listener(wl_display_get_registry(display), &listener, NULL);
    wl_display_roundtrip(display);
    if (!seat || !manager) {
        fputs("keyboard: the compositor takes no virtual keyboards\n", stderr);
        return 1;
    }
    struct xkb_rule_names names = {.rules = "evdev", .model = "pc105", .layout = "us"};
    keymap = xkb_keymap_new_from_names(xkb_context_new(XKB_CONTEXT_NO_FLAGS), &names,
                                       XKB_KEYMAP_COMPILE_NO_FLAGS);
    char *text = keymap ? xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1) : NULL;
    int fd = memfd_create("keymap", MFD_CLOEXEC);
    if (!text || fd < 0 || write(fd, text, strlen(text) + 1) != (ssize_t)strlen(text) + 1) {
        fputs("keyboard: no keymap\n", stderr);
        return 1;
    }
    state = xkb_state_new(keymap);
    keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(manager, seat);
    zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd,
                                   (uint32_t)strlen(text) + 1);
    wl_display_roundtrip(display);
    puts("ready");
    fflush(stdout);
    char line[256];
    while (fgets(line, sizeof line, stdin)) {
        int unused;
        line[strcspn(line, "\n")] = 0;
        int ok = strncmp(line, "? ", 2) == 0 ? find(line + 2, &unused) != 0 : press(line);
        if (wl_display_roundtrip(display) < 0) {
            return 1;
        }
        puts(ok ? "ok" : "missing");
        fflush(stdout);
    }
    return 0;
}
