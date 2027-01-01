/* The Rust side of the addon (crates/fcitx5/src/ffi.rs).
 *
 * All functions are for fcitx5's main thread and return quickly, except
 * that a key waits for Emacs's answer. Texts are UTF-8. */
#ifndef DDSKK_BRIDGE_H
#define DDSKK_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DdskkSession DdskkSession;

/* Results of ddskk_key, ddskk_select and ddskk_tick. */
enum {
    DDSKK_TAKEN = 1,   /* the application must not see the key */
    DDSKK_CHANGED = 2, /* commit the texts and show the view again */
};

/* What to show. Texts are NULL if there is nothing; cursors are in bytes. */
typedef struct DdskkView {
    const char *preedit;
    size_t preedit_cursor;
    /* What DDSKK asks for in the minibuffer: prompt, text so far, help. */
    const char *prompt;
    const char *input;
    size_t input_cursor;
    const char *help;
    const char *message;
    /* One character for the input mode; never NULL. */
    const char *mode;
    size_t candidates;
    const char *const *candidate_keys;
    const char *const *candidate_items;
    /* Candidates after these; `more`: and perhaps others. */
    uint32_t rest;
    bool more;
} DdskkView;

typedef struct DdskkCommit {
    const char *text;
    /* Where the caret goes, in characters; -1: to the end. */
    int64_t cursor;
} DdskkCommit;

/* How the personal settings want the panel; NULL and 0: not set. Colors
 * are "#rrggbb". */
typedef struct DdskkPanel {
    const char *font;
    uint32_t font_percent;
    const char *foreground;
    const char *background;
    const char *key_foreground;
    const char *key_background;
} DdskkPanel;

/* `launcher`: path of ddskk-bridge-server. NULL on failure. */
DdskkSession *ddskk_new(const char *launcher);
/* Also ends the Emacs that the session started. */
void ddskk_free(DdskkSession *session);

/* `read` is called with `data` when something is pasted. It returns the
 * clipboard's text, valid until it is called again; never NULL. */
void ddskk_set_clipboard(DdskkSession *session,
                         const char *(*read)(void *data), void *data);
/* Do an item of the menu ("restart", "open-settings", ...); show the view
 * afterwards. */
void ddskk_menu(DdskkSession *session, const char *command);

/* `program`: the application's name, or "". */
void ddskk_focus_in(DdskkSession *session, const char *program);
void ddskk_focus_out(DdskkSession *session);
/* The application ended the composition by itself. */
void ddskk_reset(DdskkSession *session);

/* `sym` with Shift applied, the character it types or 0, and
 * fcitx::KeyStates. */
uint32_t ddskk_key(DdskkSession *session, uint32_t sym, uint32_t unicode,
                   uint32_t states, bool release);
/* Choose a candidate shown. */
uint32_t ddskk_select(DdskkSession *session, size_t index);

/* Call ddskk_tick after this many milliseconds; -1: no need. Ask again
 * after every call above. */
int64_t ddskk_next_tick_ms(DdskkSession *session);
uint32_t ddskk_tick(DdskkSession *session);

/* The panel's look, if it has changed since the last call. What this and
 * the next two write is valid until the next call of any of them. */
bool ddskk_take_panel(DdskkSession *session, DdskkPanel *panel);
/* The next text to commit, before the view is shown. */
bool ddskk_take_commit(DdskkSession *session, DdskkCommit *commit);
bool ddskk_view(DdskkSession *session, DdskkView *view);

#ifdef __cplusplus
}
#endif

#endif
