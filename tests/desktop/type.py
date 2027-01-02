#!/usr/bin/env python3
"""Type cases into a real text field through the running fcitx5.

Run by tests/run-desktop-test.sh; the counterpart of the window of
crates/tsf-harness on Windows. The window shows the field and the results
as they come. The keys are those of XTEST, or with WAYLAND_DISPLAY of
keyboard.c, or with UINPUT of a keyboard the kernel has, so they take the same way as from a keyboard; what is compared is what an application can know: its text, and
the preedit. The lists and messages of the panel are left to
tests/run-fcitx5-test.sh.

usage: type.py TOOLKIT GAP_MS RESET_KEYS CASES...
TOOLKIT: gtk3, gtk4 or qt6 (which input method module they use is up to
the environment). Ends with 1 if a case failed.
"""
import ctypes
import fcntl
import json
import os
import re
import struct
import subprocess
import sys
import time

TOOLKIT, GAP, RESET, *FILES = sys.argv[1:] if len(sys.argv) > 4 else ("", "0", "")
GAP = int(GAP) / 1000
SETTLE = 0.3
CHECK_FOCUS = bool(os.environ.get("CHECK_FOCUS"))
START_LIMIT = 60

KEYS = {
    "SPC": "space", "RET": "Return", "DEL": "BackSpace", "BS": "BackSpace",
    "TAB": "Tab", "ESC": "Escape", "<escape>": "Escape", "<left>": "Left",
    "<right>": "Right", "<up>": "Up", "<down>": "Down", "<home>": "Home",
    "<end>": "End", "<delete>": "Delete", "<backspace>": "BackSpace",
    "<henkan>": "Henkan_Mode", "<muhenkan>": "Muhenkan", "<f13>": "F13",
}
# The GTK 4 module of fcitx5 ignores forwarded keys, with which the addon
# moves the caret between the brackets.
KNOWN = {
    "<henkan> [ka": ("「」か", ""),
    "<henkan> [Kanji SPC <henkan> ka": ("「」漢字か", ""),
    "<henkan> Kanji SPC [ka": ("漢字「」か", ""),
    "<henkan> [ DEL ka": ("「か", ""),
} if os.environ.get("GTK_IM_MODULE") == "fcitx" and TOOLKIT == "gtk4" else {}
MODIFIERS = {"C-": "Control_L", "S-": "Shift_L"}


class Keyboard:
    """XTEST, on a connection of its own."""

    def __init__(self):
        self.x = ctypes.CDLL("libX11.so.6")
        self.test = ctypes.CDLL("libXtst.so.6")
        self.x.XOpenDisplay.restype = ctypes.c_void_p
        self.x.XStringToKeysym.restype = ctypes.c_ulong
        self.x.XkbKeycodeToKeysym.restype = ctypes.c_ulong
        self.display = ctypes.c_void_p(self.x.XOpenDisplay(None))

    def focus(self, window):
        # There is no window manager to do it. RevertToParent, CurrentTime.
        self.x.XSetInputFocus(self.display, ctypes.c_ulong(window), 2, ctypes.c_ulong(0))
        self.x.XSync(self.display, 0)

    def code(self, name):
        """The key code, and whether it takes Shift."""
        sym = self.x.XStringToKeysym(name.encode())
        if not sym and len(name) == 1:
            sym = ord(name)  # the same in Latin-1
        code = self.x.XKeysymToKeycode(self.display, ctypes.c_ulong(sym))
        if not code:
            return None
        plain = self.x.XkbKeycodeToKeysym(self.display, code, 0, 0)
        return code, plain != sym

    def event(self, code, down):
        self.test.XTestFakeKeyEvent(self.display, code, int(down), ctypes.c_ulong(0))

    def press(self, names):
        """`names`: modifiers, then the key."""
        code, shift = self.code(names[-1])
        held = [self.code(n)[0] for n in names[:-1]]
        if shift and "Shift_L" not in names:
            held.append(self.code("Shift_L")[0])
        for c in held:
            self.event(c, True)
        # Xwayland takes modifiers only from its compositor, not from XTEST.
        lock = 0
        if os.environ.get("XWAYLAND"):
            lock = (1 if shift or "Shift_L" in names else 0) | (4 if "Control_L" in names else 0)
        if lock:
            self.x.XkbLockModifiers(self.display, 0x100, lock, lock)
        self.event(code, True)
        self.event(code, False)
        if lock:
            self.x.XkbLockModifiers(self.display, 0x100, lock, 0)
        for c in reversed(held):
            self.event(c, False)
        self.x.XFlush(self.display)


class WaylandKeyboard:
    """keyboard.c, built by tests/run-desktop-test.sh."""

    def __init__(self):
        self.process = subprocess.Popen(
            [os.environ["KEYBOARD"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        if self.process.stdout.readline() != "ready\n":
            raise RuntimeError("no virtual keyboard")

    def focus(self, _):
        """The compositor does it."""

    def ask(self, line):
        print(line, file=self.process.stdin, flush=True)
        return self.process.stdout.readline() == "ok\n"

    def code(self, name):
        return self.ask("? " + name)

    def press(self, names):
        if not self.ask(" ".join(names)):
            raise RuntimeError(f"cannot press {names}")


class KernelKeyboard:
    """uinput: a US keyboard like a real one, for compositors that do not
    give the keys of a virtual keyboard to the input method (ewm). Its keys go
    to the screen that is shown, whichever session that is: so it stops when
    another one is switched to."""

    ACTIVE = "/sys/class/tty/tty0/active"
    PLAIN = {
        "Escape": 1, "BackSpace": 14, "Tab": 15, "Return": 28, "Control_L": 29,
        "Shift_L": 42, "space": 57, "Home": 102, "Up": 103, "Left": 105, "Right": 106,
        "End": 107, "Down": 108, "Delete": 111, "Henkan_Mode": 92, "Muhenkan": 94,
    }
    ROWS = [(2, "1234567890-=", "!@#$%^&*()_+"), (16, "qwertyuiop[]", "QWERTYUIOP{}"),
            (30, "asdfghjkl;'`", 'ASDFGHJKL:"~'), (43, "\\zxcvbnm,./", "|ZXCVBNM<>?")]

    def __init__(self):
        self.keys = {name: (code, False) for name, code in self.PLAIN.items()}
        for first, plain, shifted in self.ROWS:
            for i, (a, b) in enumerate(zip(plain, shifted)):
                self.keys[a], self.keys[b] = (first + i, False), (first + i, True)
        self.screen = self.active()
        session = os.environ.get("XDG_VTNR")
        if session and self.screen != "tty" + session:
            raise RuntimeError(f"{self.screen} is shown, not the tty{session} of this session")
        self.device = os.open("/dev/uinput", os.O_WRONLY)
        fcntl.ioctl(self.device, 0x40045564, 1)  # UI_SET_EVBIT, EV_KEY
        for code, _ in self.keys.values():
            fcntl.ioctl(self.device, 0x40045565, code)  # UI_SET_KEYBIT
        # struct uinput_setup: bus (virtual), vendor, product, version, name, ff
        fcntl.ioctl(self.device, 0x405C5503,
                    struct.pack("<4H80sI", 6, 1, 1, 1, b"ddskk-bridge test keyboard", 0))
        fcntl.ioctl(self.device, 0x5501)  # UI_DEV_CREATE
        time.sleep(1.5)  # for the compositor to find it

    def active(self):
        with open(self.ACTIVE, encoding="ascii") as file:
            return file.read().strip()

    def focus(self, _):
        """The compositor does it."""

    def code(self, name):
        return self.keys.get(name)

    def write(self, *events):
        for code, down in events:
            os.write(self.device, struct.pack("<qqHHi", 0, 0, 1, code, int(down)))
            os.write(self.device, struct.pack("<qqHHi", 0, 0, 0, 0, 0))

    def press(self, names):
        if self.active() != self.screen:
            raise RuntimeError("another screen was switched to; stopped")
        code, shift = self.keys[names[-1]]
        held = [self.keys[n][0] for n in names[:-1]]
        if shift and "Shift_L" not in names:
            held.append(self.keys["Shift_L"][0])
        self.write(*((c, True) for c in held), (code, True), (code, False),
                   *((c, False) for c in reversed(held)))


def make_keyboard():
    if os.environ.get("UINPUT"):
        return KernelKeyboard()
    return WaylandKeyboard() if os.environ.get("WAYLAND_DISPLAY") else Keyboard()


def parse_keys(notation):
    """Emacs-like notation, as ddskk-cli reads it."""
    for word in notation.split():
        held = []
        while len(word) > 2 and word[:2] in MODIFIERS:
            held.append(MODIFIERS[word[:2]])
            word = word[2:]
        if word in KEYS:
            yield held + [KEYS[word]]
        else:
            for c in word:
                yield held + [c]


class Gtk3:
    def __init__(self, title):
        import gi
        gi.require_version("Gtk", "3.0")
        gi.require_version("GdkX11", "3.0")
        from gi.repository import GdkX11, GLib, Gtk  # noqa: F401
        self.gtk, self.glib = Gtk, GLib
        self.preedit = ""
        self.window = Gtk.Window(title=title)
        self.window.set_default_size(800, 500)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.field, self.log = Gtk.TextView(), Gtk.TextView(editable=False)
        self.field.set_size_request(-1, 120)
        self.field.connect("preedit-changed", self.on_preedit)
        self.scroll = Gtk.ScrolledWindow()
        self.scroll.add(self.log)
        box.pack_start(self.field, False, True, 8)
        box.pack_start(self.scroll, True, True, 8)
        self.window.add(box)
        self.window.show_all()
        self.field.grab_focus()

    def on_preedit(self, _, text):
        self.preedit = text

    def xid(self):
        return self.window.get_window().get_xid()

    def focused(self):
        return self.window.is_active()

    def text(self):
        b = self.field.get_buffer()
        return b.get_text(b.get_start_iter(), b.get_end_iter(), True)

    def clear(self):
        self.field.get_buffer().set_text("")

    def say(self, line):
        b = self.log.get_buffer()
        b.insert(b.get_end_iter(), line + "\n")
        self.log.scroll_to_mark(b.create_mark(None, b.get_end_iter(), False), 0, False, 0, 0)

    def later(self, seconds, f):
        self.glib.timeout_add(max(1, int(seconds * 1000)), lambda: f() and False)

    def run(self):
        self.gtk.main()

    def quit(self):
        self.gtk.main_quit()


class Gtk4(Gtk3):
    def __init__(self, title):  # pylint: disable=super-init-not-called
        import gi
        gi.require_version("Gtk", "4.0")
        gi.require_version("GdkX11", "4.0")
        from gi.repository import GdkX11, GLib, Gtk  # noqa: F401
        Gtk.init()
        self.gtk, self.glib = Gtk, GLib
        self.preedit = ""
        self.window = Gtk.Window(title=title)
        self.window.set_default_size(800, 500)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.field, self.log = Gtk.TextView(), Gtk.TextView(editable=False)
        self.field.set_size_request(-1, 120)
        self.field.connect("preedit-changed", self.on_preedit)
        self.scroll = Gtk.ScrolledWindow(vexpand=True)
        self.scroll.set_child(self.log)
        box.append(self.field)
        box.append(self.scroll)
        self.window.set_child(box)
        self.window.present()
        self.field.grab_focus()
        self.loop = GLib.MainLoop()

    def xid(self):
        return self.window.get_surface().get_xid()

    def run(self):
        self.loop.run()

    def quit(self):
        self.loop.quit()


class Qt6:
    def __init__(self, title):
        from PyQt6 import QtCore, QtWidgets
        ui = self

        class Field(QtWidgets.QPlainTextEdit):
            def inputMethodEvent(self, event):  # noqa: N802
                ui.preedit = event.preeditString()
                super().inputMethodEvent(event)

        self.core = QtCore
        self.preedit = ""
        self.app = QtWidgets.QApplication([title])
        self.window = QtWidgets.QWidget()
        self.window.setWindowTitle(title)
        self.window.resize(800, 500)
        box = QtWidgets.QVBoxLayout(self.window)
        self.field, self.log = Field(), QtWidgets.QPlainTextEdit(readOnly=True)
        self.field.setFixedHeight(120)
        box.addWidget(self.field)
        box.addWidget(self.log)
        self.window.show()
        self.field.setFocus()

    def xid(self):
        return int(self.window.winId())

    def focused(self):
        return self.window.isActiveWindow()

    def text(self):
        return self.field.toPlainText()

    def clear(self):
        self.field.clear()

    def say(self, line):
        self.log.appendPlainText(line)

    def later(self, seconds, f):
        self.core.QTimer.singleShot(max(1, int(seconds * 1000)), f)

    def run(self):
        self.app.exec()

    def quit(self):
        self.app.quit()


def read_cases():
    for name in FILES:
        with open(name, encoding="utf-8") as file:
            for line in file:
                line = line.rstrip("\n")
                if line and not line.startswith("#"):
                    keys, expected = line.split("\t", 1)
                    # The strings are written as Rust's {:?}.
                    found = re.match(r'document: ("(?:[^"\\]|\\.)*")  preedit: ("(?:[^"\\]|\\.)*")', expected)
                    yield keys, json.loads(found[1]), json.loads(found[2])


class Test:
    def __init__(self, ui, keyboard):
        self.ui, self.keyboard = ui, keyboard
        self.failures = 0
        self.steps = self.script()

    def say(self, line):
        print(line, flush=True)
        self.ui.say(line)

    def step(self):
        try:
            wait = next(self.steps)
        except StopIteration:
            self.ui.quit()
            return
        except Exception:
            self.failures += 1
            self.ui.quit()
            raise
        self.ui.later(wait, self.step)

    def type(self, notation):
        for names in parse_keys(notation):
            # On the user's own screen the keys must not go elsewhere.
            if CHECK_FOCUS and not self.ui.focused():
                raise RuntimeError("the test window lost the focus; stopped")
            self.keyboard.press(names)
            yield GAP

    def script(self):
        """Yields how long to wait before the next step."""
        yield 1
        if isinstance(self.keyboard, Keyboard):
            self.keyboard.focus(self.ui.xid())
        yield 0.5
        limit = time.monotonic() + 20
        while CHECK_FOCUS and not self.ui.focused():
            if time.monotonic() > limit:
                raise RuntimeError("the test window did not get the focus")
            yield 0.1
        # Starts Emacs; what is typed meanwhile goes to the application.
        server = os.environ["XDG_RUNTIME_DIR"] + "/ddskk-bridge/server.json"
        yield from self.type("C-j")
        limit = time.monotonic() + START_LIMIT
        while not os.path.exists(server):
            if time.monotonic() > limit:
                self.say("FAIL  C-j starts Emacs")
                self.failures += 1
                return
            yield 0.1
        yield 1
        count = known = 0
        for keys, text, preedit in read_cases():
            count += 1
            yield from self.type(RESET)
            yield SETTLE
            self.ui.clear()
            yield 0.05
            missing = [n for names in parse_keys(keys) for n in names if not self.keyboard.code(n)]
            if missing:
                self.say(f"skip  {keys}  (the keyboard has no {missing[0]})")
                continue
            yield from self.type(keys)
            yield SETTLE
            actual = self.ui.text(), self.ui.preedit
            if actual == (text, preedit):
                self.say(f"ok    {keys}")
            elif "[" in keys and actual == KNOWN.get(keys):
                known += 1
                self.say(f"known {keys}  (the caret stays behind the brackets)")
            else:
                self.failures += 1
                self.say(f"FAIL  {keys}")
                self.say(f"  expected: {(text, preedit)}")
                self.say(f"  actual:   {actual}")
        self.say(f"{count} cases, {self.failures} failed, {known} known to differ")
        if not count:
            self.failures += 1
        yield SETTLE


def main():
    # Before the window, as on a desktop.
    keyboard = make_keyboard()
    ui = {"gtk3": Gtk3, "gtk4": Gtk4, "qt6": Qt6}[TOOLKIT]("DDSKK Bridge test: " + TOOLKIT)
    test = Test(ui, keyboard)
    ui.later(0, test.step)
    ui.run()
    return 1 if test.failures else 0


if __name__ == "__main__":
    sys.exit(main())
