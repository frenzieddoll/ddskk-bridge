//! The window that types into itself, and the DLL's trace.

use std::cell::{Cell, RefCell};
use std::sync::mpsc;
use std::time::Duration;

use crate::cases::Feature;
use ddskk_bridge_ipc_client::{discovery, pipe};
use ddskk_bridge_protocol::{Effect, ServerStats};
use windows::Win32::Foundation::{CloseHandle, HMODULE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Gdi::{DEFAULT_GUI_FONT, GetStockObject};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, CoCreateInstance, CoFreeUnusedLibrariesEx,
};
use windows::Win32::System::LibraryLoader::{GetModuleFileNameW, LoadLibraryW};
use windows::Win32::System::Ole::OleInitialize;
use windows::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};
use windows::Win32::System::ProcessStatus::{
    EnumProcessModules, GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS, PROCESS_MEMORY_COUNTERS_EX,
};
use windows::Win32::System::Threading::{
    GR_GDIOBJECTS, GR_USEROBJECTS, GetCurrentProcess, GetGuiResources, GetProcessHandleCount,
    OpenProcess, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE, TerminateProcess, WaitForSingleObject,
};
use windows::Win32::UI::Input::Ime::{ImmGetContext, ImmReleaseContext, ImmSetOpenStatus};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, HKL, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT,
    KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, MAPVK_VK_TO_VSC, MapVirtualKeyW, SendInput, SetFocus,
    VIRTUAL_KEY, VK_BACK, VK_CONTROL, VK_CONVERT, VK_DELETE, VK_DOWN, VK_END, VK_ESCAPE, VK_F1,
    VK_HOME, VK_LEFT, VK_NONCONVERT, VK_RETURN, VK_RIGHT, VK_SHIFT, VK_SPACE, VK_TAB, VK_UP,
};
use windows::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};
use windows::Win32::UI::TextServices::{
    CLSID_TF_InputProcessorProfiles, GUID_TFCAT_TIP_KEYBOARD, ITfInputProcessorProfileMgr,
    TF_INPUTPROCESSORPROFILE, TF_IPP_FLAG_ENABLED, TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
    TF_IPPMF_FORPROCESS, TF_PROFILETYPE_INPUTPROCESSOR, TF_PROFILETYPE_KEYBOARDLAYOUT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, ES_AUTOHSCROLL,
    ES_AUTOVSCROLL, ES_MULTILINE, ES_PASSWORD, GetClassNameW, GetClientRect, GetForegroundWindow,
    GetMessageW, GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, HMENU, MSG,
    MoveWindow, PostMessageW, PostQuitMessage, RegisterClassW, SW_SHOW, SendMessageW,
    SetForegroundWindow, SetWindowTextW, ShowWindow, TranslateMessage, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_APP, WM_CLOSE, WM_DESTROY, WM_PAINT, WM_SETFONT, WM_SIZE, WM_USER, WNDCLASSW,
    WS_CHILD, WS_EX_TOPMOST, WS_OVERLAPPEDWINDOW, WS_VISIBLE, WS_VSCROLL,
};
use windows_core::{GUID, PCWSTR, w};

/// CLSID and profile of the text service (crates/windows-tsf/src/tip/mod.rs).
const CLSID_TEXT_SERVICE: GUID = GUID::from_u128(0xf496280c_36c8_4eeb_8559_173078e759e5);
const GUID_PROFILE: GUID = GUID::from_u128(0x441e3222_0eb2_489b_b4b6_57e0eae381ea);

/// The input method a run types through.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tip {
    pub name: &'static str,
    clsid: GUID,
    profile: GUID,
    /// Part of the DLL's file name, lowercase, to count it in `Memory`.
    dll: &'static str,
    /// The DLL writes the trace (`DDSKK_BRIDGE_TRACE`). Without it, keys
    /// are only timed from outside (SendInput to the redraw).
    pub traced: bool,
}

pub const DDSKK_BRIDGE: Tip = Tip {
    name: "DDSKK Bridge",
    clsid: CLSID_TEXT_SERVICE,
    profile: GUID_PROFILE,
    dll: "ddskk_bridge_tsf",
    traced: true,
};

/// CorvusSKK (https://github.com/nathancorvussolis/corvusskk), for
/// comparison in `bench`.
pub const CORVUSSKK: Tip = Tip {
    name: "CorvusSKK",
    clsid: GUID::from_u128(0xeaea0e29_aa1e_48ef_b2df_46f4e24c6265),
    profile: GUID::from_u128(0x956f14b3_5310_4cef_9651_26710eb72f3a),
    dll: "imcrvtip",
    traced: false,
};

/// Microsoft IME, for comparison in `bench`.
pub const MSIME: Tip = Tip {
    name: "Microsoft IME",
    clsid: GUID::from_u128(0x03b5835f_f03c_411b_9ce2_aa23e1171e36),
    profile: GUID::from_u128(0xa76c93d9_5523_4e90_aafa_4db112f9ac76),
    dll: "imjptip",
    traced: false,
};

thread_local! {
    static TIP: RefCell<Tip> = const { RefCell::new(DDSKK_BRIDGE) };
    static KEEP_IME: Cell<bool> = const { Cell::new(false) };
}

/// Leave the input method as the user set it (the run's `Tip` then only
/// names it), instead of switching this process to it.
pub fn keep_ime(keep: bool) {
    KEEP_IME.with(|k| k.set(keep));
}

/// The driver is done (wparam 0) or gave up (wparam 1).
const WM_APP_DONE: u32 = WM_APP + 1;
/// Record the control's text (wparam: snapshot id).
const WM_APP_SNAPSHOT: u32 = WM_APP + 2;
/// Empty the control.
const WM_APP_CLEAR: u32 = WM_APP + 3;
/// Switch to DDSKK Bridge (wparam 1) or to the plain Japanese layout (0).
const WM_APP_PROFILE: u32 = WM_APP + 4;
/// Let COM unload DLLs no longer in use, then record (wparam: id).
const WM_APP_FREE: u32 = WM_APP + 5;
/// Record the process's resources (wparam: id).
const WM_APP_MEASURE: u32 = WM_APP + 6;
/// Turn the input method on (wparam 1) or off (0), as the application.
const WM_APP_IME_OPEN: u32 = WM_APP + 7;
/// Between a modifier and the key it modifies.
const MODIFIER_GAP: Duration = Duration::from_millis(10);
const EM_SETEDITSTYLE: u32 = WM_USER + 204;
const SES_USECTF: usize = 0x0001_0000;
const WM_CHAR: u32 = 0x0102;
const WM_IME_STARTCOMPOSITION: u32 = 0x010D;
const WM_IME_ENDCOMPOSITION: u32 = 0x010E;
const WM_IME_COMPOSITION: u32 = 0x010F;
const WM_IME_CHAR: u32 = 0x0286;

/// One key as typed: its label, the inputs and the key whose handling is
/// measured (modifiers around it are not).
pub struct Stroke {
    pub label: String,
    pub inputs: Vec<INPUT>,
    pub vk: u16,
}

// SAFETY: INPUT is plain data (its union holds no pointers we set).
unsafe impl Send for Stroke {}

fn key_input(vk: u16, up: bool) -> INPUT {
    // SAFETY: plain conversion of a virtual key to a scan code.
    let scan = unsafe { MapVirtualKeyW(u32::from(vk), MAPVK_VK_TO_VSC) } as u16;
    let extended = [
        VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_HOME, VK_END, VK_DELETE,
    ]
    .iter()
    .any(|k| k.0 == vk);
    let mut flags = KEYBD_EVENT_FLAGS(0);
    if up {
        flags |= KEYEVENTF_KEYUP;
    }
    if extended {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(vk),
                wScan: scan,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn stroke(label: String, modifier: Option<u16>, vk: u16) -> Stroke {
    let mut inputs = Vec::new();
    if let Some(m) = modifier {
        inputs.push(key_input(m, false));
    }
    inputs.push(key_input(vk, false));
    inputs.push(key_input(vk, true));
    if let Some(m) = modifier {
        inputs.push(key_input(m, true));
    }
    Stroke { label, inputs, vk }
}

/// Keys as `ddskk-cli` takes them: `C-j`, `C-;`, `SPC`, `S-SPC`, `RET`,
/// `<left>`, `<henkan>`, `<f13>`, ..., or characters typed one by one (US
/// layout). `<vkDD>`, `C-<vkDD>` and `S-<vkDD>` send a virtual key by its
/// hexadecimal code.
pub fn parse_keys(keys: &str) -> Result<Vec<Stroke>, String> {
    let mut strokes = Vec::new();
    for token in keys.split_whitespace() {
        if let Some(stroke) = vk_token(token)? {
            strokes.push(stroke);
            continue;
        }
        let (modifier, base) = split_modifier(token);
        let named = match base {
            "SPC" => Some(VK_SPACE),
            "RET" => Some(VK_RETURN),
            "TAB" | "<tab>" => Some(VK_TAB),
            "<left>" => Some(VK_LEFT),
            "<right>" => Some(VK_RIGHT),
            "<up>" => Some(VK_UP),
            "<down>" => Some(VK_DOWN),
            "<home>" => Some(VK_HOME),
            "<end>" => Some(VK_END),
            "<delete>" => Some(VK_DELETE),
            "<escape>" => Some(VK_ESCAPE),
            "<backspace>" | "DEL" | "BS" => Some(VK_BACK),
            "<henkan>" => Some(VK_CONVERT),
            "<muhenkan>" => Some(VK_NONCONVERT),
            _ => function_key(base),
        };
        if let Some(vk) = named {
            strokes.push(stroke(token.into(), modifier, vk.0));
            continue;
        }
        if modifier == Some(VK_CONTROL.0) {
            let vk = match base.as_bytes() {
                [c] if c.is_ascii_alphabetic() => u16::from(c.to_ascii_uppercase()),
                b";" => 0xBA,
                _ => return Err(format!("unsupported key {token}")),
            };
            strokes.push(stroke(token.into(), modifier, vk));
            continue;
        }
        if modifier.is_some() || token.starts_with('<') {
            return Err(format!("unsupported key {token}"));
        }
        for c in token.chars() {
            let (shift, vk) = match c {
                'a'..='z' => (false, c.to_ascii_uppercase() as u16),
                'A'..='Z' => (true, c as u16),
                '0'..='9' => (false, c as u16),
                '.' => (false, 0xBE),
                ',' => (false, 0xBC),
                '-' => (false, 0xBD),
                '$' => (true, b'4'.into()),
                '[' => (false, 0xDB),
                ']' => (false, 0xDD),
                '/' => (false, 0xBF),
                ';' => (false, 0xBA),
                '\\' => (false, 0xDC),
                '@' => (true, b'2'.into()),
                '^' => (true, b'6'.into()),
                '(' => (true, b'9'.into()),
                '>' => (true, 0xBE),
                '~' => (true, 0xC0),
                _ => return Err(format!("unsupported character {c:?} in {token}")),
            };
            strokes.push(stroke(c.to_string(), shift.then_some(VK_SHIFT.0), vk));
        }
    }
    Ok(strokes)
}

/// The modifier key of `C-...` or `S-...`, and the rest.
fn split_modifier(token: &str) -> (Option<u16>, &str) {
    match token.split_at_checked(2) {
        Some(("C-", rest)) if !rest.is_empty() => (Some(VK_CONTROL.0), rest),
        Some(("S-", rest)) if !rest.is_empty() => (Some(VK_SHIFT.0), rest),
        _ => (None, token),
    }
}

/// `<f1>` to `<f24>`.
fn function_key(token: &str) -> Option<VIRTUAL_KEY> {
    let n: u16 = token.strip_prefix("<f")?.strip_suffix('>')?.parse().ok()?;
    (1..=24).contains(&n).then(|| VIRTUAL_KEY(VK_F1.0 + n - 1))
}

/// `<vkDD>`, `C-<vkDD>` or `S-<vkDD>`, or `None` for another token.
fn vk_token(token: &str) -> Result<Option<Stroke>, String> {
    let (modifier, rest) = split_modifier(token);
    let Some(hex) = rest.strip_prefix("<vk").and_then(|r| r.strip_suffix('>')) else {
        return Ok(None);
    };
    let vk = u16::from_str_radix(hex, 16)
        .ok()
        .filter(|vk| (1..=0xFE).contains(vk))
        .ok_or(format!("unsupported key {token}"))?;
    Ok(Some(stroke(token.into(), modifier, vk)))
}

/// The text control the keys are typed into.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Control {
    /// EDIT: TSF through CUAS (the IMM32 emulation).
    Edit,
    /// RICHEDIT50W: TSF itself.
    RichEdit,
    /// A single-line EDIT with ES_PASSWORD.
    Password,
}

impl Control {
    pub fn parse(name: &str) -> Result<Control, String> {
        match name {
            "edit" => Ok(Control::Edit),
            "richedit" => Ok(Control::RichEdit),
            "password" => Ok(Control::Password),
            other => Err(format!("--control {other}: edit, richedit or password")),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Control::Edit => "EDIT",
            Control::RichEdit => "RichEdit (RICHEDIT50W)",
            Control::Password => "password EDIT (ES_PASSWORD)",
        }
    }
}

/// What the driver thread does, in order.
pub enum Step {
    /// Type the key, then wait.
    Key(Stroke, Duration),
    /// Record the control's text as snapshot `id`.
    Snapshot(usize),
    /// Empty the control.
    Clear,
    Pause(Duration),
    /// Kill the Emacs server named by the discovery file (tests of a
    /// server that stopped).
    KillEmacs,
    /// Have the launcher restart Emacs, as the menu and `/@restart` do,
    /// and wait for the new one.
    RestartEmacs,
    /// Start a new Emacs with the settings and dictionaries of a feature.
    Configure(Box<Feature>),
    /// Make DDSKK Bridge (`true`) or another Japanese input method the user
    /// has the input method of this process.
    Profile(bool),
    /// Have COM unload unused DLLs (as applications do now and then) and
    /// record which IME DLLs are still loaded, as `id`.
    FreeLibraries(usize),
    /// Record the process's resources as `id`.
    Measure(usize),
    /// Turn the input method on (`true`) or off, as the application does
    /// (IMM32 open status), then wait. For an input method whose keys for
    /// this cannot be typed (Microsoft IME ignores VK_IME_ON sent with
    /// SendInput).
    ImeOpen(bool, Duration),
    /// Ask the Emacs server for its connections and contexts, as `id`.
    Stats(usize),
    /// Close the window, as a user closes an application.
    Close,
    /// End the process at once (ExitProcess), as an application that
    /// exits without closing its windows.
    Exit,
}

pub fn qpc() -> i64 {
    let mut t = 0;
    // SAFETY: writes the counter into `t`.
    let _ = unsafe { QueryPerformanceCounter(&mut t) };
    t
}

/// Milliseconds per QueryPerformanceCounter tick.
pub fn ms_per_tick() -> f64 {
    let mut freq = 0;
    // SAFETY: writes the frequency into `freq`.
    let _ = unsafe { QueryPerformanceFrequency(&mut freq) };
    1e3 / freq as f64
}

/// Process memory in MB, how many DLLs of the run's input method are loaded, and
/// the process's kernel handles and GDI / USER objects.
#[derive(Debug, Default, Clone, Copy)]
pub struct Memory {
    pub working_set: f64,
    pub private: f64,
    pub ime_dlls: usize,
    pub handles: u32,
    pub gdi: u32,
    pub user: u32,
}

pub fn memory() -> Memory {
    let mut c = PROCESS_MEMORY_COUNTERS_EX {
        cb: size_of::<PROCESS_MEMORY_COUNTERS_EX>() as u32,
        ..Default::default()
    };
    // SAFETY: `c` is a PROCESS_MEMORY_COUNTERS_EX of the size given.
    let _ = unsafe {
        GetProcessMemoryInfo(
            GetCurrentProcess(),
            (&raw mut c).cast::<PROCESS_MEMORY_COUNTERS>(),
            c.cb,
        )
    };
    let mb = |b: usize| b as f64 / (1024.0 * 1024.0);
    let mut handles = 0;
    // SAFETY: plain queries about this process.
    let (gdi, user) = unsafe {
        let _ = GetProcessHandleCount(GetCurrentProcess(), &mut handles);
        (
            GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS),
            GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS),
        )
    };
    Memory {
        working_set: mb(c.WorkingSetSize),
        private: mb(c.PrivateUsage),
        ime_dlls: ime_modules().len(),
        handles,
        gdi,
        user,
    }
}

/// Paths of the DLLs of the run's input method loaded in this process.
pub fn ime_modules() -> Vec<String> {
    let dll = TIP.with(|t| t.borrow().dll);
    let mut modules = vec![HMODULE::default(); 1024];
    let mut needed = 0u32;
    // SAFETY: fills `modules` with this process's module handles.
    unsafe {
        let _ = EnumProcessModules(
            GetCurrentProcess(),
            modules.as_mut_ptr(),
            (modules.len() * size_of::<HMODULE>()) as u32,
            &mut needed,
        );
    }
    let count = (needed as usize / size_of::<HMODULE>()).min(modules.len());
    modules[..count]
        .iter()
        .filter_map(|&m| {
            let mut buf = [0u16; 512];
            // SAFETY: `m` is a module of this process.
            let n = unsafe { GetModuleFileNameW(Some(m), &mut buf) } as usize;
            let path = String::from_utf16_lossy(&buf[..n]);
            path.to_lowercase().contains(dll).then_some(path)
        })
        .collect()
}

/// What happened during a run. Times are QueryPerformanceCounter values.
pub struct Run {
    /// When each key was sent, in order.
    pub sent: Vec<i64>,
    /// (id, time, control text).
    pub snapshots: Vec<(usize, i64, String)>,
    /// Messages that changed what the control shows: (start, end).
    pub redraws: Vec<(i64, i64)>,
    pub trace: Trace,
    pub memory_start: Memory,
    pub memory_window: Memory,
    pub memory_active: Memory,
    pub memory_end: Memory,
    /// `Step::Measure` and `Step::FreeLibraries`: (id, resources).
    pub measures: Vec<(usize, Memory)>,
    /// `Step::Stats`: (id, the server's answer).
    pub stats: Vec<(usize, Option<ServerStats>)>,
}

/// The DLL's trace.
#[derive(Default)]
pub struct Trace {
    pub tests: usize,
    /// Text service objects created and freed, activations and
    /// deactivations.
    pub services_new: usize,
    pub services_dropped: usize,
    pub activations: usize,
    pub deactivations: usize,
    pub keys: Vec<KeyEvent>,
    /// Edit sessions: (start, end).
    pub edits: Vec<(i64, i64)>,
    /// Operations applied to the document, in order.
    pub ops: Vec<(i64, Effect)>,
}

pub struct KeyEvent {
    pub down: bool,
    pub vk: u16,
    pub taken: bool,
    /// OnKeyDown/Up was called.
    pub t0: i64,
    /// The engine answered.
    pub t1: i64,
    /// OnKeyDown/Up returns.
    pub t2: i64,
}

fn parse_trace(text: &str) -> Trace {
    let mut trace = Trace::default();
    for line in text.lines() {
        let f: Vec<&str> = line.splitn(7, ' ').collect();
        let n = |i: usize| f.get(i).and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
        match f.first() {
            Some(&"test") => trace.tests += 1,
            Some(&"service") if f.get(1) == Some(&"new") => trace.services_new += 1,
            Some(&"service") if f.get(1) == Some(&"drop") => trace.services_dropped += 1,
            Some(&"activate") => trace.activations += 1,
            Some(&"deactivate") => trace.deactivations += 1,
            Some(&"key") if f.len() >= 7 => trace.keys.push(KeyEvent {
                down: f[1] == "Down",
                vk: n(2) as u16,
                taken: f[3] == "1",
                t0: n(4),
                t1: n(5),
                t2: n(6),
            }),
            Some(&"edit") if f.len() >= 4 => trace.edits.push((n(2), n(3))),
            Some(&"op") => {
                if let Some((t, json)) = line["op ".len()..].split_once(' ')
                    && let (Ok(t), Ok(effect)) = (t.parse(), serde_json::from_str(json))
                {
                    trace.ops.push((t, effect));
                }
            }
            _ => {}
        }
    }
    trace
}

thread_local! {
    static REDRAWS: RefCell<Vec<(i64, i64)>> = const { RefCell::new(Vec::new()) };
    static SNAPSHOTS: RefCell<Vec<(usize, i64, String)>> = const { RefCell::new(Vec::new()) };
    static CONTROL: RefCell<HWND> = const { RefCell::new(HWND(std::ptr::null_mut())) };
    static MEMORY_END: RefCell<Memory> = RefCell::new(Memory::default());
    static MEASURES: RefCell<Vec<(usize, Memory)>> = const { RefCell::new(Vec::new()) };
    static PROFILES: RefCell<Option<ITfInputProcessorProfileMgr>> = const { RefCell::new(None) };
}

/// Another Japanese input method the user has enabled (Microsoft IME,
/// a keyboard layout...), to switch away from DDSKK Bridge. The plain
/// Japanese layout cannot be activated unless it is in the user's list.
fn other_profile(profiles: &ITfInputProcessorProfileMgr) -> Option<TF_INPUTPROCESSORPROFILE> {
    // SAFETY: TSF enumeration on the thread that created `profiles`.
    unsafe {
        let list = profiles.EnumProfiles(0x0411).ok()?;
        loop {
            let mut one = [TF_INPUTPROCESSORPROFILE::default()];
            let mut fetched = 0;
            list.Next(&mut one, &mut fetched).ok()?;
            if fetched == 0 {
                return None;
            }
            let p = one[0];
            let ours = TIP.with(|t| t.borrow().clsid);
            if p.dwFlags & TF_IPP_FLAG_ENABLED != 0 && p.clsid != ours {
                return Some(p);
            }
        }
    }
}

/// Make the run's input method (`ours`) or another Japanese input method
/// (`other_profile`) this process's input method.
fn activate(profiles: &ITfInputProcessorProfileMgr, ours: bool) -> Result<(), String> {
    let tip = TIP.with(|t| *t.borrow());
    // SAFETY: TSF profile calls on the thread that created `profiles` (STA).
    unsafe {
        if ours {
            profiles.ActivateProfile(
                TF_PROFILETYPE_INPUTPROCESSOR,
                0x0411,
                &tip.clsid,
                &tip.profile,
                Default::default(),
                TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
            )
        } else {
            let p = other_profile(profiles)
                .ok_or("no other Japanese input method is enabled (add Microsoft IME)")?;
            profiles.ActivateProfile(
                p.dwProfileType,
                p.langid,
                &p.clsid,
                &p.guidProfile,
                p.hkl,
                TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
            )
        }
    }
    .map_err(|e| format!("ActivateProfile: {e}"))
}

/// The server's connections and contexts, over TCP with the token of the
/// discovery file (the stats connection itself is one of them).
pub fn server_stats() -> Option<ServerStats> {
    let info = discovery::ServerInfo::read(&discovery::default_path()?)?;
    let mut client =
        ddskk_bridge_ipc_client::Client::connect(info.addr(), &info.token, Duration::from_secs(3))
            .ok()?;
    client
        .call(ddskk_bridge_protocol::RequestBody::Stats { token: info.token })
        .ok()?
        .stats
}

fn control_text(control: HWND) -> String {
    // SAFETY: reads the text of a window of this thread.
    unsafe {
        let len = GetWindowTextLengthW(control);
        let mut buf = vec![0u16; len as usize + 1];
        let n = GetWindowTextW(control, &mut buf);
        String::from_utf16_lossy(&buf[..n as usize])
    }
}

extern "system" fn control_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    _id: usize,
    _data: usize,
) -> LRESULT {
    // SAFETY: forwards the message to the control's own procedure.
    let call = || unsafe { DefSubclassProc(hwnd, msg, wparam, lparam) };
    // C-j given to the application: EDIT would start a new line. The
    // cases expect what `ddskk-cli` shows, where such a key does nothing.
    // Without Ctrl it is a newline the IME committed.
    // SAFETY: reads the state of a key.
    if msg == WM_CHAR && wparam.0 == 0x0A && unsafe { GetKeyState(VK_CONTROL.0.into()) } < 0 {
        return LRESULT(0);
    }
    // EDIT draws typed text while handling WM_CHAR, not in WM_PAINT.
    if matches!(
        msg,
        WM_PAINT
            | WM_CHAR
            | WM_IME_CHAR
            | WM_IME_COMPOSITION
            | WM_IME_STARTCOMPOSITION
            | WM_IME_ENDCOMPOSITION
    ) {
        let t0 = qpc();
        let r = call();
        let t1 = qpc();
        REDRAWS.with(|p| p.borrow_mut().push((t0, t1)));
        return r;
    }
    call()
}

extern "system" fn window_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    let control = CONTROL.with(|c| *c.borrow());
    // SAFETY: plain window calls on this thread's windows.
    unsafe {
        match msg {
            WM_SIZE => {
                let mut rect = Default::default();
                if !control.0.is_null() && GetClientRect(hwnd, &mut rect).is_ok() {
                    let _ = MoveWindow(control, 0, 0, rect.right, rect.bottom, true);
                }
                LRESULT(0)
            }
            WM_APP_SNAPSHOT => {
                let text = control_text(control);
                SNAPSHOTS.with(|s| s.borrow_mut().push((wparam.0, qpc(), text)));
                LRESULT(0)
            }
            WM_APP_CLEAR => {
                let _ = SetWindowTextW(control, w!(""));
                LRESULT(0)
            }
            WM_APP_PROFILE => {
                PROFILES.with(|p| {
                    if let Some(profiles) = p.borrow().as_ref()
                        && let Err(e) = activate(profiles, wparam.0 != 0)
                    {
                        eprintln!("ddskk-bridge-tsf-harness: {e}");
                    }
                });
                LRESULT(0)
            }
            WM_APP_FREE => {
                CoFreeUnusedLibrariesEx(0, None);
                MEASURES.with(|m| m.borrow_mut().push((wparam.0, memory())));
                LRESULT(0)
            }
            WM_APP_IME_OPEN => {
                let himc = ImmGetContext(control);
                if himc.is_invalid() {
                    eprintln!("ddskk-bridge-tsf-harness: the control has no input context");
                } else {
                    let _ = ImmSetOpenStatus(himc, wparam.0 != 0);
                    let _ = ImmReleaseContext(control, himc);
                }
                LRESULT(0)
            }
            WM_APP_MEASURE => {
                MEASURES.with(|m| m.borrow_mut().push((wparam.0, memory())));
                LRESULT(0)
            }
            WM_APP_DONE => {
                MEMORY_END.with(|m| *m.borrow_mut() = memory());
                let _ = DestroyWindow(hwnd);
                LRESULT(0)
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }
}

fn create_window(kind: Control) -> Result<(HWND, HWND), String> {
    // SAFETY: window creation and calls on this thread's windows.
    unsafe {
        let class = w!("ddskk-bridge-tsf-harness");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(window_proc),
            lpszClassName: class,
            ..Default::default()
        };
        RegisterClassW(&wc);
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST,
            class,
            w!("ddskk-bridge-tsf-harness (do not type while it runs)"),
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            100,
            100,
            900,
            500,
            None,
            None,
            None,
            None,
        )
        .map_err(|e| format!("CreateWindowEx: {e}"))?;
        let control_class: PCWSTR = if kind == Control::RichEdit {
            LoadLibraryW(w!("Msftedit.dll")).map_err(|e| format!("Msftedit.dll: {e}"))?;
            w!("RICHEDIT50W")
        } else {
            w!("EDIT")
        };
        let style = WS_CHILD
            | WS_VISIBLE
            | if kind == Control::Password {
                WINDOW_STYLE((ES_PASSWORD | ES_AUTOHSCROLL) as u32)
            } else {
                WS_VSCROLL | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL) as u32)
            };
        let control = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            control_class,
            PCWSTR::null(),
            style,
            0,
            0,
            900,
            500,
            Some(hwnd),
            Some(HMENU(1 as _)),
            None,
            None,
        )
        .map_err(|e| format!("CreateWindowEx (control): {e}"))?;
        CONTROL.with(|c| *c.borrow_mut() = control);
        if kind == Control::RichEdit {
            SendMessageW(
                control,
                EM_SETEDITSTYLE,
                Some(WPARAM(SES_USECTF)),
                Some(LPARAM(SES_USECTF as isize)),
            );
        }
        let font = GetStockObject(DEFAULT_GUI_FONT);
        SendMessageW(
            control,
            WM_SETFONT,
            Some(WPARAM(font.0 as usize)),
            Some(LPARAM(1)),
        );
        let _ = SetWindowSubclass(control, Some(control_proc), 1, 0);
        let mut rect = Default::default();
        let _ = GetClientRect(hwnd, &mut rect);
        let _ = MoveWindow(control, 0, 0, rect.right, rect.bottom, true);
        let _ = ShowWindow(hwnd, SW_SHOW);
        let _ = SetForegroundWindow(hwnd);
        let _ = SetFocus(Some(control));
        Ok((hwnd, control))
    }
}

/// How long `kill_emacs` waits for a server that is still starting, and
/// `wait_handled` for the DLL.
const KILL_WAIT_FOR_START: Duration = Duration::from_secs(15);

/// Wait until the DLL has handled `last`, the key sent last (virtual
/// key and send time), and so every key before it.
///
/// Keys wait in the input queue while the DLL blocks (for one, while the
/// first C-j starts Emacs), and the window procedure takes posted
/// messages (`WM_APP_SNAPSHOT`) before input: without this, a snapshot
/// could miss keys sent before it, and `<kill-emacs>` could come before
/// keys the case puts before it.
fn wait_handled(trace_path: &std::path::Path, last: Option<(u16, i64)>) {
    let Some((vk, sent)) = last else { return };
    // A key the DLL does not take leaves only its `test` line (TSF calls
    // OnKeyDown only for keys OnTestKeyDown takes); none at all while
    // DDSKK Bridge is not the input method (after `deactivate`).
    let handled = || {
        std::fs::read_to_string(trace_path).is_ok_and(|text| {
            let mut active = false;
            let mut seen = false;
            for line in text.lines() {
                let f: Vec<&str> = line.split(' ').collect();
                match f[..] {
                    ["activate", ..] => active = true,
                    ["deactivate", ..] => active = false,
                    ["test" | "key", "Down", v, _, t0, ..] => {
                        seen |= v.parse() == Ok(vk) && t0.parse::<i64>().is_ok_and(|t| t >= sent);
                    }
                    _ => {}
                }
            }
            seen || !active
        })
    };
    let start = std::time::Instant::now();
    while !handled() && start.elapsed() < KILL_WAIT_FOR_START {
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Kill the Emacs of the discovery file and wait for it to exit.
///
/// A key just before may have asked the launcher to start Emacs (after
/// an earlier `<kill-emacs>`), which can take longer than the test's
/// pauses: the file appears only once Emacs listens. Wait for it, then
/// give the keys the DLL held meanwhile time to reach Emacs, so that the
/// kill comes after them as the case says (`wait_handled` before this).
fn kill_emacs() {
    let read = || discovery::default_path().and_then(|path| discovery::ServerInfo::read(&path));
    let start = std::time::Instant::now();
    let mut info = read();
    while info.is_none() && start.elapsed() < KILL_WAIT_FOR_START {
        std::thread::sleep(Duration::from_millis(50));
        info = read();
    }
    let Some(info) = info else {
        eprintln!("ddskk-bridge-tsf-harness: <kill-emacs>: no discovery file");
        return;
    };
    if start.elapsed() > Duration::from_millis(50) {
        std::thread::sleep(Duration::from_millis(500));
    }
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        if let Ok(process) = OpenProcess(PROCESS_TERMINATE | PROCESS_SYNCHRONIZE, false, info.pid) {
            let _ = TerminateProcess(process, 1);
            let _ = WaitForSingleObject(process, 5000);
            let _ = CloseHandle(process);
        }
    }
}

/// Have the launcher restart Emacs (the menu's command) and wait until
/// the new Emacs listens. As for `kill_emacs`, wait first for an Emacs a
/// key just before may be starting.
fn restart_emacs() {
    let read = || discovery::default_path().and_then(|path| discovery::ServerInfo::read(&path));
    let start = std::time::Instant::now();
    let mut old = read();
    while old.is_none() && start.elapsed() < KILL_WAIT_FOR_START {
        std::thread::sleep(Duration::from_millis(50));
        old = read();
    }
    let Some(old) = old else {
        eprintln!("ddskk-bridge-tsf-harness: <restart-emacs>: no discovery file");
        return;
    };
    if start.elapsed() > Duration::from_millis(50) {
        std::thread::sleep(Duration::from_millis(500));
    }
    let sent = pipe::default_name()
        .and_then(|name| pipe::command(&name, pipe::RESTART, Duration::from_secs(5)));
    if let Err(e) = sent {
        eprintln!("ddskk-bridge-tsf-harness: <restart-emacs>: {e}");
        return;
    }
    let start = std::time::Instant::now();
    while start.elapsed() < KILL_WAIT_FOR_START {
        if read().is_some_and(|info| info.pid != old.pid) {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    eprintln!("ddskk-bridge-tsf-harness: <restart-emacs>: no new Emacs");
}

/// Write the files of `feature` into the test's HOME and have the
/// launcher start Emacs with them. The Emacs before is killed first, so
/// that it cannot save anything over them.
fn configure(feature: &Feature) {
    let read = || discovery::default_path().and_then(|path| discovery::ServerInfo::read(&path));
    let old = read();
    kill_emacs();
    if let Err(e) = write_settings(feature) {
        eprintln!("ddskk-bridge-tsf-harness: {}: {e}", feature.name);
        return;
    }
    let sent = pipe::default_name()
        .and_then(|name| pipe::command(&name, pipe::RESTART, Duration::from_secs(5)));
    if let Err(e) = sent {
        // It may only be slow: look for the new Emacs all the same.
        eprintln!("ddskk-bridge-tsf-harness: {}: {e}", feature.name);
    }
    let start = std::time::Instant::now();
    while start.elapsed() < KILL_WAIT_FOR_START {
        if read().is_some_and(|info| old.as_ref().is_none_or(|old| info.pid != old.pid)) {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    eprintln!("ddskk-bridge-tsf-harness: {}: no new Emacs", feature.name);
}

fn write_settings(feature: &Feature) -> std::io::Result<()> {
    // Only in a HOME made by tests\run-tsf-test.ps1: this replaces the
    // personal settings and dictionary.
    let home = std::path::PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    if !home
        .file_name()
        .is_some_and(|name| name.to_string_lossy().starts_with("ddskk-bridge-test-"))
    {
        return Err(std::io::Error::other("HOME is not one of a test"));
    }
    let base = home.join(".ddskk-bridge");
    for name in ["user", "jisyo"] {
        let dir = base.join(name);
        if dir.exists() {
            std::fs::remove_dir_all(&dir)?;
        }
        std::fs::create_dir(&dir)?;
    }
    for (file, text) in [
        ("user/init.el", &feature.init),
        ("user/jisyo", &feature.jisyo),
        ("jisyo/extra", &feature.extra),
    ] {
        if !text.is_empty() {
            std::fs::write(base.join(file), text)?;
        }
    }
    Ok(())
}

/// `class "title" (pid N)` of a window, for messages.
fn describe_window(hwnd: HWND) -> String {
    let mut class = [0u16; 256];
    let mut title = [0u16; 256];
    let mut pid = 0u32;
    // SAFETY: plain queries into local buffers.
    unsafe {
        let c = GetClassNameW(hwnd, &mut class) as usize;
        let t = GetWindowTextW(hwnd, &mut title) as usize;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        format!(
            "{} {:?} (pid {pid}{})",
            String::from_utf16_lossy(&class[..c]),
            String::from_utf16_lossy(&title[..t]),
            if pid == std::process::id() {
                ", this process"
            } else {
                ""
            }
        )
    }
}

/// Open the window, switch to DDSKK Bridge, run `steps` from another thread
/// and collect what happened.
pub fn run(control: Control, steps: Vec<Step>) -> Result<Run, String> {
    run_with(DDSKK_BRIDGE, control, steps)
}

/// `run` through `tip`.
pub fn run_with(tip: Tip, control: Control, steps: Vec<Step>) -> Result<Run, String> {
    TIP.with(|t| *t.borrow_mut() = tip);
    let trace_dir = std::env::var_os(crate::appcontainer::TRACE_DIR_ENV)
        .map(std::path::PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    let trace_path = trace_dir.join(format!("ddskk-bridge-trace-{}.txt", std::process::id()));
    // SAFETY: no other thread yet; the DLL reads it later on this thread.
    unsafe { std::env::set_var("DDSKK_BRIDGE_TRACE", &trace_path) };

    // SAFETY: initializes COM (STA) and OLE on this thread.
    unsafe { OleInitialize(None) }.map_err(|e| format!("OleInitialize: {e}"))?;
    let memory_start = memory();
    // Start with the plain Japanese keyboard layout, so that the memory
    // with the window is without an input method DLL.
    // SAFETY: TSF profile calls on this (STA) thread.
    let (profiles, previous) = unsafe {
        let profiles: ITfInputProcessorProfileMgr =
            CoCreateInstance(&CLSID_TF_InputProcessorProfiles, None, CLSCTX_INPROC_SERVER)
                .map_err(|e| format!("ITfInputProcessorProfileMgr: {e}"))?;
        let mut active = TF_INPUTPROCESSORPROFILE::default();
        let previous = profiles
            .GetActiveProfile(&GUID_TFCAT_TIP_KEYBOARD, &mut active)
            .ok()
            .map(|()| active);
        if KEEP_IME.with(Cell::get) {
            match &previous {
                Some(p) => eprintln!(
                    "ddskk-bridge-tsf-harness: keeping the input method {:?} (profile {:?})",
                    p.clsid, p.guidProfile
                ),
                None => eprintln!("ddskk-bridge-tsf-harness: no active input method to keep"),
            }
            (profiles, None)
        } else {
            // Fails when the layout is not among the user's input methods;
            // the memory with the window then includes the previous one.
            let _ = profiles.ActivateProfile(
                TF_PROFILETYPE_KEYBOARDLAYOUT,
                0x0411,
                &GUID::zeroed(),
                &GUID::zeroed(),
                HKL(0x0411_0411 as _),
                TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
            );
            (profiles, previous)
        }
    };

    let (hwnd, _control) = create_window(control)?;
    let memory_window = memory();
    if !KEEP_IME.with(Cell::get) {
        activate(&profiles, true).map_err(|e| format!("{e} (is {} installed?)", tip.name))?;
    }
    let memory_active = memory();
    PROFILES.with(|p| *p.borrow_mut() = Some(profiles.clone()));

    // The driver types into this window from another thread while this
    // one runs the message loop (and the IME).
    let hwnd_bits = hwnd.0 as usize;
    type Stats = Vec<(usize, Option<ServerStats>)>;
    let (tx, rx) = mpsc::channel::<(Vec<i64>, Option<String>, Stats)>();
    // Without a trace there is nothing to wait for: the keys' gaps do.
    let driver_trace = tip.traced.then(|| trace_path.clone());
    let driver = std::thread::spawn(move || {
        let hwnd = HWND(hwnd_bits as _);
        let post = |msg: u32, wparam: usize| {
            // SAFETY: posting to a window of this process.
            let _ = unsafe { PostMessageW(Some(hwnd), msg, WPARAM(wparam), LPARAM(0)) };
        };
        std::thread::sleep(Duration::from_millis(500));
        // Windows may refuse to bring the window to the front (another
        // window keeps the foreground); give the user time to click it.
        let mut waited = 0;
        // SAFETY: plain query.
        while unsafe { GetForegroundWindow() } != hwnd && waited < 200 {
            if waited == 0 {
                eprintln!("ddskk-bridge-tsf-harness: click the test window to start");
            }
            std::thread::sleep(Duration::from_millis(100));
            waited += 1;
        }
        let mut sent = Vec::new();
        let mut last_key: Option<(u16, i64)> = None;
        let mut aborted: Option<String> = None;
        let mut stats = Vec::new();
        for step in steps {
            match step {
                Step::Key(stroke, wait) => {
                    // SAFETY: plain queries and input injection.
                    unsafe {
                        let foreground = GetForegroundWindow();
                        if foreground != hwnd {
                            aborted = Some(describe_window(foreground));
                            break;
                        }
                        let send = |inputs: &[INPUT]| SendInput(inputs, size_of::<INPUT>() as i32);
                        // A modifier goes down and up on its own, a little
                        // apart, as when typing: sent together, a
                        // keyboard hook (AutoHotkey) may let the key
                        // through before the modifier.
                        if let [modifier, down, up, modifier_up] = &stroke.inputs[..] {
                            send(std::slice::from_ref(modifier));
                            std::thread::sleep(MODIFIER_GAP);
                            sent.push(qpc());
                            last_key = Some((stroke.vk, *sent.last().unwrap_or(&0)));
                            send(&[*down, *up]);
                            std::thread::sleep(MODIFIER_GAP);
                            send(std::slice::from_ref(modifier_up));
                        } else {
                            sent.push(qpc());
                            last_key = Some((stroke.vk, *sent.last().unwrap_or(&0)));
                            send(&stroke.inputs);
                        }
                    }
                    std::thread::sleep(wait);
                }
                Step::Snapshot(id) => {
                    if let Some(path) = &driver_trace {
                        wait_handled(path, last_key);
                    }
                    post(WM_APP_SNAPSHOT, id)
                }
                Step::Clear => post(WM_APP_CLEAR, 0),
                Step::Pause(wait) => std::thread::sleep(wait),
                Step::ImeOpen(open, wait) => {
                    post(WM_APP_IME_OPEN, usize::from(open));
                    std::thread::sleep(wait);
                }
                Step::KillEmacs => {
                    if let Some(path) = &driver_trace {
                        wait_handled(path, last_key);
                    }
                    kill_emacs()
                }
                Step::RestartEmacs => {
                    if let Some(path) = &driver_trace {
                        wait_handled(path, last_key);
                    }
                    restart_emacs()
                }
                Step::Configure(feature) => {
                    if let Some(path) = &driver_trace {
                        wait_handled(path, last_key);
                    }
                    configure(&feature)
                }
                Step::Profile(ddskk) => post(WM_APP_PROFILE, usize::from(ddskk)),
                Step::FreeLibraries(id) => post(WM_APP_FREE, id),
                Step::Measure(id) => post(WM_APP_MEASURE, id),
                Step::Stats(id) => stats.push((id, server_stats())),
                Step::Close => post(WM_CLOSE, 0),
                // Whatever state the IME is in: no deactivation, no cleanup.
                Step::Exit => std::process::exit(0),
            }
        }
        std::thread::sleep(Duration::from_millis(300));
        let gave_up = aborted.is_some();
        let _ = tx.send((sent, aborted, stats));
        post(WM_APP_DONE, usize::from(gave_up));
    });

    // SAFETY: the message loop of this thread, then TSF profile calls.
    unsafe {
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if let Some(p) = previous {
            let _ = profiles.ActivateProfile(
                p.dwProfileType,
                p.langid,
                &p.clsid,
                &p.guidProfile,
                p.hkl,
                TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
            );
        }
    }
    let _ = driver.join();
    PROFILES.with(|p| p.borrow_mut().take());
    let (sent, aborted, stats) = rx
        .recv()
        .map_err(|_| "the driver thread failed".to_string())?;
    if let Some(window) = aborted {
        return Err(format!(
            "another window had the focus after {} keys: {window}; stopped",
            sent.len()
        ));
    }
    let snapshots = SNAPSHOTS.with(|s| s.take());
    let trace_text = if !tip.traced {
        String::new()
    } else {
        std::fs::read_to_string(&trace_path).map_err(|_| {
            let writable = std::fs::write(&trace_path, b"").is_ok();
            let _ = std::fs::remove_file(&trace_path);
            let typed = snapshots.last().map(|s| s.2.clone()).unwrap_or_default();
            format!(
                "the DLL wrote no trace (loaded: {:?}; {} writable; last text {typed:?}): \
             install a build with tracing \
             (cargo build --release -p ddskk-bridge-tsf; installer\\install.ps1)",
                ime_modules(),
                trace_path.display()
            ) + if writable { "" } else { " (not writable)" }
        })?
    };
    let _ = std::fs::remove_file(&trace_path);
    Ok(Run {
        sent,
        snapshots,
        redraws: REDRAWS.with(|r| r.take()),
        trace: parse_trace(&trace_text),
        memory_start,
        memory_window,
        memory_active,
        memory_end: MEMORY_END.with(|m| *m.borrow()),
        measures: MEASURES.with(|m| m.take()),
        stats,
    })
}
