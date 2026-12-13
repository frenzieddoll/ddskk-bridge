use std::cell::RefCell;
use std::process::ExitCode;
use std::sync::mpsc;
use std::time::Duration;

use windows::Win32::Foundation::{HMODULE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Gdi::{DEFAULT_GUI_FONT, GetStockObject};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::System::LibraryLoader::{GetModuleFileNameW, LoadLibraryW};
use windows::Win32::System::Ole::OleInitialize;
use windows::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};
use windows::Win32::System::ProcessStatus::{
    EnumProcessModules, GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS, PROCESS_MEMORY_COUNTERS_EX,
};
use windows::Win32::System::Threading::GetCurrentProcess;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    HKL, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP,
    MAPVK_VK_TO_VSC, MapVirtualKeyW, SendInput, SetFocus, VIRTUAL_KEY, VK_CONTROL, VK_RETURN,
    VK_SHIFT, VK_SPACE,
};
use windows::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};
use windows::Win32::UI::TextServices::{
    CLSID_TF_InputProcessorProfiles, GUID_TFCAT_TIP_KEYBOARD, ITfInputProcessorProfileMgr,
    TF_INPUTPROCESSORPROFILE, TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE, TF_IPPMF_FORPROCESS,
    TF_PROFILETYPE_INPUTPROCESSOR, TF_PROFILETYPE_KEYBOARDLAYOUT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, ES_AUTOVSCROLL, ES_MULTILINE,
    GetClientRect, GetForegroundWindow, GetMessageW, GetWindowTextLengthW, GetWindowTextW, HMENU,
    MSG, MoveWindow, PostMessageW, PostQuitMessage, RegisterClassW, SW_SHOW, SendMessageW,
    SetForegroundWindow, ShowWindow, TranslateMessage, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP,
    WM_DESTROY, WM_PAINT, WM_SETFONT, WM_SIZE, WM_USER, WNDCLASSW, WS_CHILD, WS_EX_TOPMOST,
    WS_OVERLAPPEDWINDOW, WS_VISIBLE, WS_VSCROLL,
};
use windows_core::{GUID, PCWSTR, w};

/// CLSID and profile of the text service (crates/windows-tsf/src/tip/mod.rs).
const CLSID_TEXT_SERVICE: GUID = GUID::from_u128(0xf496280c_36c8_4eeb_8559_173078e759e5);
const GUID_PROFILE: GUID = GUID::from_u128(0x441e3222_0eb2_489b_b4b6_57e0eae381ea);

/// Same as `ddskk-cli --bench`.
const BENCH_KEYS: &str = "C-j Kanji SPC RET watasiha Henkan SPC RET wo Siyou SPC RET \
     simasu. KiNi SPC RET naru. Kanji SPC SPC SPC SPC SPC x x RET Ookii SPC RET \
     C-l abc RET";

/// The driver thread is done (wparam 0) or gave up (wparam 1).
const WM_APP_DONE: u32 = WM_APP + 1;
const EM_SETEDITSTYLE: u32 = WM_USER + 204;
const WM_CHAR: u32 = 0x0102;
const WM_IME_STARTCOMPOSITION: u32 = 0x010D;
const WM_IME_ENDCOMPOSITION: u32 = 0x010E;
const WM_IME_COMPOSITION: u32 = 0x010F;
const WM_IME_CHAR: u32 = 0x0286;
const SES_USECTF: usize = 0x0001_0000;

struct Options {
    rounds: usize,
    gap: Duration,
    richedit: bool,
    keys: String,
}

fn parse_options() -> Result<Options, String> {
    let mut rounds = 20;
    let mut gap = Duration::from_millis(30);
    let mut richedit = false;
    let mut keys = Vec::new();
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--rounds" => {
                rounds = value("--rounds")?
                    .parse()
                    .map_err(|e| format!("--rounds: {e}"))?
            }
            "--gap" => {
                let ms: u64 = value("--gap")?.parse().map_err(|e| format!("--gap: {e}"))?;
                gap = Duration::from_millis(ms);
            }
            "--control" => match value("--control")?.as_str() {
                "edit" => richedit = false,
                "richedit" => richedit = true,
                other => return Err(format!("--control {other}: edit or richedit")),
            },
            _ if arg.starts_with("--") => return Err(format!("unknown option {arg}")),
            _ => keys.push(arg),
        }
    }
    Ok(Options {
        rounds: rounds.max(1),
        gap,
        richedit,
        keys: if keys.is_empty() {
            BENCH_KEYS.into()
        } else {
            keys.join(" ")
        },
    })
}

/// One key as typed: its label, the inputs and the key whose handling is
/// measured (modifiers around it are not).
struct Stroke {
    label: String,
    inputs: Vec<INPUT>,
    vk: u16,
}

fn key_input(vk: u16, up: bool) -> INPUT {
    // SAFETY: plain conversion of a virtual key to a scan code.
    let scan = unsafe { MapVirtualKeyW(u32::from(vk), MAPVK_VK_TO_VSC) } as u16;
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(vk),
                wScan: scan,
                dwFlags: if up {
                    KEYEVENTF_KEYUP
                } else {
                    KEYBD_EVENT_FLAGS(0)
                },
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

/// `C-j`, `SPC`, `RET`, or characters typed one by one (US layout).
fn parse_keys(keys: &str) -> Result<Vec<Stroke>, String> {
    let mut strokes = Vec::new();
    for token in keys.split_whitespace() {
        match token {
            "SPC" => strokes.push(stroke(token.into(), None, VK_SPACE.0)),
            "RET" => strokes.push(stroke(token.into(), None, VK_RETURN.0)),
            _ if token.len() == 3 && token.starts_with("C-") => {
                let c = token.as_bytes()[2].to_ascii_uppercase();
                if !c.is_ascii_uppercase() {
                    return Err(format!("unsupported key {token}"));
                }
                strokes.push(stroke(token.into(), Some(VK_CONTROL.0), u16::from(c)));
            }
            _ => {
                for c in token.chars() {
                    let (shift, vk) = match c {
                        'a'..='z' => (false, c.to_ascii_uppercase() as u16),
                        'A'..='Z' => (true, c as u16),
                        '0'..='9' => (false, c as u16),
                        '.' => (false, 0xBE),
                        ',' => (false, 0xBC),
                        '-' => (false, 0xBD),
                        _ => return Err(format!("unsupported character {c:?} in {token}")),
                    };
                    strokes.push(stroke(c.to_string(), shift.then_some(VK_SHIFT.0), vk));
                }
            }
        }
    }
    Ok(strokes)
}

fn qpc() -> i64 {
    let mut t = 0;
    // SAFETY: writes the counter into `t`.
    let _ = unsafe { QueryPerformanceCounter(&mut t) };
    t
}

/// (working set, private bytes) of this process in MB, and how many
/// ddskk_ime_tsf DLLs it has loaded.
fn memory() -> (f64, f64, usize) {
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
    (
        mb(c.WorkingSetSize),
        mb(c.PrivateUsage),
        ime_modules().len(),
    )
}

thread_local! {
    /// Messages that change what the text control shows: (start, end).
    /// EDIT draws typed text while handling WM_CHAR, not in WM_PAINT.
    static PAINTS: RefCell<Vec<(i64, i64)>> = const { RefCell::new(Vec::new()) };
    static CONTROL: RefCell<HWND> = const { RefCell::new(HWND(std::ptr::null_mut())) };
    static ABORTED: RefCell<bool> = const { RefCell::new(false) };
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
        PAINTS.with(|p| p.borrow_mut().push((t0, t1)));
        return r;
    }
    call()
}

extern "system" fn window_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // SAFETY: plain window calls on this thread's windows.
    unsafe {
        match msg {
            WM_SIZE => {
                let control = CONTROL.with(|c| *c.borrow());
                let mut rect = Default::default();
                if !control.0.is_null() && GetClientRect(hwnd, &mut rect).is_ok() {
                    let _ = MoveWindow(control, 0, 0, rect.right, rect.bottom, true);
                }
                LRESULT(0)
            }
            WM_APP_DONE => {
                ABORTED.with(|a| *a.borrow_mut() = wparam.0 != 0);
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

pub fn main() -> ExitCode {
    let options = match parse_options() {
        Ok(o) => o,
        Err(message) => {
            eprintln!("ddskk-ime-tsf-bench: {message}");
            eprintln!(
                "usage: ddskk-ime-tsf-bench [--rounds N] [--gap MS] \
                 [--control edit|richedit] [KEYS...]"
            );
            return ExitCode::from(2);
        }
    };
    match run(&options) {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("ddskk-ime-tsf-bench: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run(options: &Options) -> Result<(), String> {
    let strokes = parse_keys(&options.keys)?;
    let trace = std::env::temp_dir().join(format!("ddskk-ime-trace-{}.txt", std::process::id()));
    // SAFETY: single-threaded so far; the DLL reads it later on this thread.
    unsafe { std::env::set_var("DDSKK_IME_TRACE", &trace) };
    let mut freq = 0;
    // SAFETY: writes the frequency into `freq`.
    let _ = unsafe { QueryPerformanceFrequency(&mut freq) };
    let ms = |ticks: i64| ticks as f64 * 1e3 / freq as f64;

    // SAFETY: initializes COM (STA) and OLE on this thread.
    unsafe { OleInitialize(None) }.map_err(|e| format!("OleInitialize: {e}"))?;
    let mem_start = memory();
    // Start with the plain Japanese keyboard layout, so that the memory
    // with the window is without any input method DLL.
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
        // Fails when the layout is not among the user's input methods;
        // the memory with the window then includes the previous one.
        if let Err(e) = profiles.ActivateProfile(
            TF_PROFILETYPE_KEYBOARDLAYOUT,
            0x0411,
            &GUID::zeroed(),
            &GUID::zeroed(),
            HKL(0x0411_0411 as _),
            TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
        ) {
            println!("could not switch to the plain Japanese keyboard layout first: {e}");
        }
        (profiles, previous)
    };

    // SAFETY: window creation and calls on this thread's windows.
    let (hwnd, control) = unsafe {
        let class = w!("ddskk-ime-tsf-bench");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(window_proc),
            lpszClassName: class,
            ..Default::default()
        };
        RegisterClassW(&wc);
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST,
            class,
            w!("ddskk-ime-tsf-bench (do not type while it runs)"),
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
        let control_class: PCWSTR = if options.richedit {
            LoadLibraryW(w!("Msftedit.dll")).map_err(|e| format!("Msftedit.dll: {e}"))?;
            w!("RICHEDIT50W")
        } else {
            w!("EDIT")
        };
        let style = WS_CHILD
            | WS_VISIBLE
            | WS_VSCROLL
            | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL) as u32);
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
        if options.richedit {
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
        (hwnd, control)
    };
    let mem_window = memory();

    // SAFETY: TSF profile calls on this (STA) thread.
    // SAFETY: TSF profile call on this (STA) thread.
    unsafe {
        profiles
            .ActivateProfile(
                TF_PROFILETYPE_INPUTPROCESSOR,
                0x0411,
                &CLSID_TEXT_SERVICE,
                &GUID_PROFILE,
                Default::default(),
                TF_IPPMF_FORPROCESS | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE,
            )
            .map_err(|e| format!("ActivateProfile (is DDSKK IME installed?): {e}"))?;
    }
    let mem_active = memory();

    // The driver types into this window from another thread while this
    // one runs the message loop (and the IME).
    let per_round = strokes.len();
    let rounds = options.rounds;
    let gap = options.gap;
    let hwnd_bits = hwnd.0 as usize;
    let inputs: Vec<Vec<INPUT>> = strokes.iter().map(|s| s.inputs.clone()).collect();
    let (tx, rx) = mpsc::channel::<Vec<i64>>();
    let driver = std::thread::spawn(move || {
        let hwnd = HWND(hwnd_bits as _);
        std::thread::sleep(Duration::from_millis(500));
        let mut sent = Vec::new();
        let mut aborted = false;
        'rounds: for round in 0..rounds {
            // The first round loads the dictionaries.
            let wait = if round == 0 {
                Duration::from_millis(300).max(gap)
            } else {
                gap
            };
            for input in &inputs {
                // SAFETY: plain queries and input injection.
                unsafe {
                    if GetForegroundWindow() != hwnd {
                        aborted = true;
                        break 'rounds;
                    }
                    sent.push(qpc());
                    SendInput(input, size_of::<INPUT>() as i32);
                }
                std::thread::sleep(wait);
            }
        }
        std::thread::sleep(Duration::from_millis(300));
        let _ = tx.send(sent);
        // SAFETY: posting to a window of this process.
        let _ = unsafe {
            PostMessageW(
                Some(hwnd),
                WM_APP_DONE,
                WPARAM(usize::from(aborted)),
                LPARAM(0),
            )
        };
    });

    let mut mem_end = (0.0, 0.0, 0);
    let mut text = String::new();
    // SAFETY: the message loop of this thread.
    unsafe {
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            if msg.message == WM_APP_DONE {
                mem_end = memory();
                let len = GetWindowTextLengthW(control);
                let mut buf = vec![0u16; len as usize + 1];
                let n = GetWindowTextW(control, &mut buf);
                text = String::from_utf16_lossy(&buf[..n as usize]);
            }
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
    let sent = rx
        .recv()
        .map_err(|_| "the driver thread failed".to_string())?;
    if ABORTED.with(|a| *a.borrow()) {
        return Err(format!(
            "another window took the focus after {} keys; stopped",
            sent.len()
        ));
    }

    let loaded = ime_modules();
    println!("IME DLLs loaded: {loaded:?}");
    let tail: String = {
        let chars: Vec<char> = text.chars().collect();
        chars[chars.len().saturating_sub(60)..].iter().collect()
    };
    println!("text (end): {tail:?}");
    let trace_text = std::fs::read_to_string(&trace).map_err(|_| {
        "the DLL wrote no trace: install a build with tracing \
             (cargo build --release -p ddskk-ime-tsf; installer\\install.ps1)"
            .to_string()
    })?;
    let _ = std::fs::remove_file(&trace);
    let events = parse_trace(&trace_text);
    let paints = PAINTS.with(|p| p.borrow().clone());

    println!(
        "control: {}  rounds: {rounds}  keys per round: {per_round}  gap: {} ms",
        if options.richedit {
            "RichEdit (RICHEDIT50W)"
        } else {
            "EDIT"
        },
        gap.as_millis()
    );
    let async_edits = events
        .edits
        .iter()
        .filter(|e| !events.keys.iter().any(|k| k.t1 <= e.0 && e.1 <= k.t2))
        .count();
    println!(
        "DLL events: {} test, {} key, {} edit sessions ({} outside OnKeyDown)",
        events.tests,
        events.keys.len(),
        events.edits.len(),
        async_edits
    );

    let mut first = Stats::default();
    let mut rest = Stats::default();
    for (i, &start) in sent.iter().enumerate() {
        let end = sent.get(i + 1).copied().unwrap_or(i64::MAX);
        let s = &strokes[i % per_round];
        let stats = if i < per_round { &mut first } else { &mut rest };
        let key = events
            .keys
            .iter()
            .find(|k| k.down && k.vk == s.vk && start <= k.t0 && k.t0 < end);
        let paint = paints
            .iter()
            .filter(|p| start <= p.1 && p.1 < end)
            .map(|p| p.1)
            .max();
        match key {
            Some(k) if k.taken => {
                stats.deliver.push((s.label.clone(), ms(k.t0 - start)));
                stats.engine.push((s.label.clone(), ms(k.t1 - k.t0)));
                stats.tsf.push((s.label.clone(), ms(k.t2 - k.t1)));
                stats.handled.push((s.label.clone(), ms(k.t2 - start)));
                if let Some(p) = paint.filter(|&p| p >= k.t2) {
                    stats.shown.push((s.label.clone(), ms(p - start)));
                }
            }
            _ => {
                if let Some(p) = paint {
                    stats.passed.push((s.label.clone(), ms(p - start)));
                }
            }
        }
    }
    println!("first round:");
    first.print();
    if rounds > 1 {
        println!("other rounds:");
        rest.print();
    }
    let show = |name: &str, m: (f64, f64, usize)| {
        println!(
            "memory {name}: working set {:.1} MB, private {:.1} MB ({} IME DLL loaded)",
            m.0, m.1, m.2
        )
    };
    show("at start", mem_start);
    show("with the window (keyboard layout only)", mem_window);
    show("after activating DDSKK IME", mem_active);
    show("at the end", mem_end);
    Ok(())
}

/// Paths of the ddskk_ime_tsf DLLs loaded in this process.
fn ime_modules() -> Vec<String> {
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
            path.to_lowercase()
                .contains("ddskk_ime_tsf")
                .then_some(path)
        })
        .collect()
}

#[derive(Default)]
struct Stats {
    /// SendInput to OnKeyDown in the DLL.
    deliver: Vec<(String, f64)>,
    /// OnKeyDown to the engine's answer (routing + IPC + DDSKK).
    engine: Vec<(String, f64)>,
    /// The answer to the end of OnKeyDown (edit session, panel).
    tsf: Vec<(String, f64)>,
    /// SendInput to the end of OnKeyDown.
    handled: Vec<(String, f64)>,
    /// SendInput to the end of the control's repaint.
    shown: Vec<(String, f64)>,
    /// Keys the IME did not take: SendInput to the repaint.
    passed: Vec<(String, f64)>,
}

impl Stats {
    fn print(&self) {
        for (name, v) in [
            ("SendInput -> OnKeyDown", &self.deliver),
            ("OnKeyDown -> engine answered", &self.engine),
            ("answer -> OnKeyDown returns", &self.tsf),
            ("SendInput -> OnKeyDown returns", &self.handled),
            ("SendInput -> repainted (taken keys)", &self.shown),
            (
                "SendInput -> repainted (keys given to the app)",
                &self.passed,
            ),
        ] {
            println!("  {name}: {}", summary(v));
        }
    }
}

fn summary(timings: &[(String, f64)]) -> String {
    if timings.is_empty() {
        return "no keys".into();
    }
    let mut ms: Vec<f64> = timings.iter().map(|t| t.1).collect();
    ms.sort_by(f64::total_cmp);
    let pct = |q: f64| ms[((q * ms.len() as f64).ceil() as usize).clamp(1, ms.len()) - 1];
    let (slowest, max) = timings
        .iter()
        .max_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(k, v)| (k, *v))
        .expect("not empty");
    format!(
        "{} keys  p50 {:.2}  p95 {:.2}  p99 {:.2}  max {:.2} ms ({slowest})",
        ms.len(),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        max
    )
}

struct KeyEvent {
    down: bool,
    vk: u16,
    taken: bool,
    t0: i64,
    t1: i64,
    t2: i64,
}

#[derive(Default)]
struct Events {
    tests: usize,
    keys: Vec<KeyEvent>,
    edits: Vec<(i64, i64)>,
}

fn parse_trace(text: &str) -> Events {
    let mut events = Events::default();
    for line in text.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        let n = |i: usize| f.get(i).and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
        match f.first() {
            Some(&"test") => events.tests += 1,
            Some(&"key") if f.len() >= 7 => events.keys.push(KeyEvent {
                down: f[1] == "Down",
                vk: n(2) as u16,
                taken: f[3] == "1",
                t0: n(4),
                t1: n(5),
                t2: n(6),
            }),
            Some(&"edit") if f.len() >= 4 => events.edits.push((n(2), n(3))),
            _ => {}
        }
    }
    events
}
