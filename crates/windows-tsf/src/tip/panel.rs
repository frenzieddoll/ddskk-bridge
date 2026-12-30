//! The window below the composition that stands in for DDSKK's echo
//! area and minibuffer:
//!
//! * the dictionary registration being typed, `[辞書登録] かんじ: 感じ|`,
//!   on the first line, with a caret;
//! * the candidate list, one candidate per line (`A:寛治`) and the number
//!   left (`[残り 1+]`), like DDSKK's tooltip;
//! * DDSKK's message, on the last line, until the next key or for some
//!   seconds (`ddskk-bridge-message-timeout`); or the annotation of the
//!   candidate, which comes after a while and stays until the next key.
//!
//! Everything stays on the keyboard, as in DDSKK. One window per thread,
//! created on first use. It never takes the focus, so the application
//! keeps receiving keys.

use std::cell::{Cell, RefCell};

use ddskk_bridge_protocol::{
    Annotation, CandidateList, Effect, FrontendSettings, Minibuffer, PanelColors,
};
use windows::Win32::Foundation::{
    COLORREF, ERROR_CLASS_ALREADY_EXISTS, GetLastError, HINSTANCE, HWND, LPARAM, LRESULT, POINT,
    RECT, WPARAM,
};
use windows::Win32::Graphics::Gdi::{
    BeginPaint, COLOR_GRAYTEXT, COLOR_WINDOW, COLOR_WINDOWTEXT, ClientToScreen,
    CreateFontIndirectW, CreateSolidBrush, DeleteObject, EndPaint, FillRect, GetDC,
    GetMonitorInfoW, GetSysColor, GetSysColorBrush, GetTextExtentPoint32W, HDC, HFONT,
    InvalidateRect, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromRect, PAINTSTRUCT, ReleaseDC,
    SYS_COLOR_INDEX, SelectObject, SetBkMode, SetTextColor, TRANSPARENT, TextOutW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CS_DROPSHADOW, CreateWindowExW, DefWindowProcW, DestroyWindow, GUITHREADINFO, GetCursorPos,
    GetGUIThreadInfo, HWND_TOPMOST, IDC_ARROW, KillTimer, LoadCursorW, MA_NOACTIVATE,
    NONCLIENTMETRICSW, RegisterClassExW, SPI_GETNONCLIENTMETRICS, SW_HIDE, SWP_NOACTIVATE,
    SWP_SHOWWINDOW, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SetTimer, SetWindowPos, ShowWindow,
    SystemParametersInfoW, UnregisterClassW, WM_MOUSEACTIVATE, WM_PAINT, WM_TIMER, WNDCLASSEXW,
    WS_BORDER, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};
use windows_core::{Error, PCWSTR, Result, w};

use super::{module, trace};

const CLASS: PCWSTR = w!("DdskkBridgePanel");

/// Space around the text, in pixels.
const PADDING: i32 = 4;

/// Default size of the text relative to Windows's message font (9 pt at
/// 100%), in percent. That font is meant for dialog text and reads small
/// here. The user can change it (`ddskk-bridge-panel-font-percent`).
const DEFAULT_FONT_PERCENT: u32 = 150;
/// Limits for the user's size, in percent.
const FONT_PERCENT_RANGE: std::ops::RangeInclusive<u32> = 50..=400;

/// How long a message stays without a key, in milliseconds, unless the
/// user changes it (`ddskk-bridge-message-timeout`).
const DEFAULT_MESSAGE_TIMEOUT: u32 = 5000;
/// The timer that removes the message.
const MESSAGE_TIMER: usize = 1;
/// The timer that shows the annotation.
const ANNOTATION_TIMER: usize = 2;

/// The user's font settings, from the server.
struct FontConfig {
    /// Font name (fits LOGFONT's lfFaceName), or Windows's message font.
    face: Option<Vec<u16>>,
    percent: u32,
}

impl FontConfig {
    fn new(settings: &FrontendSettings) -> Self {
        FontConfig {
            face: settings
                .panel_font
                .as_deref()
                .map(utf16)
                .filter(|f| !f.is_empty() && f.len() < 32),
            percent: settings
                .panel_font_percent
                .unwrap_or(DEFAULT_FONT_PERCENT)
                .clamp(*FONT_PERCENT_RANGE.start(), *FONT_PERCENT_RANGE.end()),
        }
    }
}

/// The user's colors; `None` is the color of Windows.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Colors {
    foreground: Option<COLORREF>,
    background: Option<COLORREF>,
    key_foreground: Option<COLORREF>,
    key_background: Option<COLORREF>,
}

impl Colors {
    fn new(colors: &PanelColors) -> Self {
        let parse = |c: &Option<String>| c.as_deref().and_then(parse_color);
        Colors {
            foreground: parse(&colors.foreground),
            background: parse(&colors.background),
            key_foreground: parse(&colors.key_foreground),
            key_background: parse(&colors.key_background),
        }
    }
}

/// `#rrggbb` as a COLORREF (0x00bbggrr).
fn parse_color(text: &str) -> Option<COLORREF> {
    let hex = text.strip_prefix('#').filter(|h| h.len() == 6)?;
    let rgb = u32::from_str_radix(hex, 16).ok()?;
    Some(COLORREF((rgb & 0xFF) << 16 | rgb & 0xFF00 | rgb >> 16))
}

/// Width of the registration caret, in pixels.
const CARET_WIDTH: i32 = 2;

struct Line {
    /// Drawn dimmed: a selection key (`A:`) or the registration prompt.
    key: Vec<u16>,
    text: Vec<u16>,
    /// The text starts in the column shared by the candidates.
    aligned: bool,
    /// Caret position in `text` (UTF-16 units), for the registration.
    caret: Option<usize>,
}

struct Window {
    hwnd: HWND,
    font: HFONT,
    registration: Option<Minibuffer>,
    list: Option<CandidateList>,
    /// The message or the annotation.
    message: Option<String>,
    /// The annotation to show when its time comes, and where.
    pending: Option<(String, Option<RECT>)>,
    /// Where the window was last placed, for updates that do not know.
    anchor: Option<RECT>,
    lines: Vec<Line>,
    line_height: i32,
    key_width: i32,
}

thread_local! {
    static WINDOW: RefCell<Option<Window>> = const { RefCell::new(None) };
    static FONT: RefCell<Option<FontConfig>> = const { RefCell::new(None) };
    /// 0: until the next key.
    static MESSAGE_TIMEOUT: Cell<u32> = const { Cell::new(DEFAULT_MESSAGE_TIMEOUT) };
    static COLORS: Cell<Colors> = const { Cell::new(Colors {
        foreground: None,
        background: None,
        key_foreground: None,
        key_background: None,
    }) };
}

/// Use the user's font and colors; the window, if any, changes too.
pub fn configure(settings: &FrontendSettings) -> Result<()> {
    FONT.with(|cell| *cell.borrow_mut() = Some(FontConfig::new(settings)));
    MESSAGE_TIMEOUT.set(
        settings
            .message_timeout_ms
            .unwrap_or(DEFAULT_MESSAGE_TIMEOUT),
    );
    COLORS.set(Colors::new(
        &settings.panel_colors.clone().unwrap_or_default(),
    ));
    let changed = WINDOW.with(|cell| -> Result<bool> {
        let mut slot = cell.borrow_mut();
        let Some(window) = slot.as_mut() else {
            return Ok(false);
        };
        // SAFETY: the old font is only used by this window, under this
        // borrow; nothing draws while it is replaced.
        unsafe {
            let old = std::mem::replace(&mut window.font, make_font()?);
            let _ = DeleteObject(old.into());
        }
        Ok(true)
    })?;
    if changed {
        update(None, |_| {})?;
    }
    Ok(())
}

/// The font to draw with: Windows's message font, scaled, with the
/// user's font name if any.
unsafe fn make_font() -> Result<HFONT> {
    let mut metrics = NONCLIENTMETRICSW {
        cbSize: size_of::<NONCLIENTMETRICSW>() as u32,
        ..Default::default()
    };
    // SAFETY: `metrics` is a valid NONCLIENTMETRICSW of the given size.
    unsafe {
        SystemParametersInfoW(
            SPI_GETNONCLIENTMETRICS,
            metrics.cbSize,
            Some(&mut metrics as *mut _ as *mut _),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )?;
    }
    let mut logfont = metrics.lfMessageFont;
    FONT.with(|cell| {
        let config = cell.borrow();
        let (face, percent) = match config.as_ref() {
            Some(c) => (c.face.as_deref(), c.percent),
            None => (None, DEFAULT_FONT_PERCENT),
        };
        logfont.lfHeight = logfont.lfHeight * percent as i32 / 100;
        if let Some(face) = face {
            logfont.lfFaceName = [0; 32];
            logfont.lfFaceName[..face.len()].copy_from_slice(face);
        }
    });
    // SAFETY: a plain font creation from a valid LOGFONT.
    let font = unsafe { CreateFontIndirectW(&logfont) };
    if font.is_invalid() {
        return Err(Error::from_thread());
    }
    Ok(font)
}

fn utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// `#1 全角数字               e.g. １２`: a line of DDSKK's help on number
/// types. The columns, made with spaces, do not line up in this font.
fn help_line(line: &str) -> Line {
    let (key, text) = line.split_once(' ').unwrap_or(("", line));
    let columns: Vec<&str> = text
        .split("  ")
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .collect();
    Line {
        key: utf16(&format!("{key} ")),
        text: utf16(&columns.join("  ")),
        aligned: true,
        caret: None,
    }
}

fn lines(
    registration: Option<&Minibuffer>,
    list: Option<&CandidateList>,
    message: Option<&str>,
) -> Vec<Line> {
    let mut lines = Vec::new();
    if let Some(r) = registration {
        let text = utf16(&r.text);
        lines.push(Line {
            key: utf16(&r.prompt),
            caret: Some((r.cursor as usize).min(text.len())),
            text,
            aligned: false,
        });
        // The list needs the room more.
        if let Some(help) = r.help.as_ref().filter(|_| list.is_none()) {
            lines.extend(help.lines().map(help_line));
        }
    }
    if let Some(list) = list {
        lines.extend(list.keys.iter().zip(&list.items).map(|(key, item)| Line {
            key: utf16(&format!("{key}:")),
            text: utf16(item),
            aligned: true,
            caret: None,
        }));
        lines.push(Line {
            key: utf16(&format!(
                "[残り {}{}]",
                list.rest,
                if list.more { "+" } else { "" }
            )),
            text: Vec::new(),
            aligned: false,
            caret: None,
        });
    }
    if let Some(message) = message {
        lines.push(Line {
            key: Vec::new(),
            text: utf16(message),
            aligned: false,
            caret: None,
        });
    }
    lines
}

/// Show `list` below `anchor` (the composition, in screen coordinates),
/// or below the caret when the application cannot tell where the
/// composition is.
pub fn show_candidates(list: &CandidateList, anchor: Option<RECT>) -> Result<()> {
    update(Some(anchor), |w| w.list = Some(list.clone()))
}

pub fn hide_candidates() -> Result<()> {
    update(None, |w| w.list = None)
}

/// Show what DDSKK asks for in the minibuffer (a dictionary registration,
/// a yes or no...); see [`show_candidates`].
pub fn show_minibuffer(registration: &Minibuffer, anchor: Option<RECT>) -> Result<()> {
    update(Some(anchor), |w| {
        w.registration = Some(registration.clone())
    })
}

pub fn hide_minibuffer() -> Result<()> {
    update(None, |w| w.registration = None)
}

/// Show DDSKK's message; see [`show_candidates`].
pub fn show_message(text: &str, anchor: Option<RECT>) -> Result<()> {
    update(Some(anchor), |w| w.message = Some(text.to_owned()))?;
    let timeout = MESSAGE_TIMEOUT.get();
    if let Some(hwnd) = WINDOW.with(|c| c.borrow().as_ref().map(|w| w.hwnd)) {
        // SAFETY: `hwnd` is our window. Setting the timer again restarts
        // it. If it fails, the next key removes the message.
        unsafe {
            if timeout > 0 {
                SetTimer(Some(hwnd), MESSAGE_TIMER, timeout, None);
            } else {
                let _ = KillTimer(Some(hwnd), MESSAGE_TIMER);
            }
        }
    }
    Ok(())
}

/// Show the candidate's annotation after its delay; see
/// [`show_candidates`]. It has no time limit: it is for choosing.
pub fn show_annotation(annotation: &Annotation, anchor: Option<RECT>) -> Result<()> {
    if annotation.delay_ms == 0 {
        return update(Some(anchor), |w| w.message = Some(annotation.text.clone()));
    }
    let hwnd = WINDOW.with(|cell| -> Result<HWND> {
        let mut slot = cell.borrow_mut();
        if slot.is_none() {
            // SAFETY: plain window creation on this thread.
            *slot = Some(unsafe { create()? });
        }
        let window = slot.as_mut().expect("created above");
        window.pending = Some((annotation.text.clone(), anchor));
        Ok(window.hwnd)
    })?;
    // SAFETY: `hwnd` is our window.
    unsafe { SetTimer(Some(hwnd), ANNOTATION_TIMER, annotation.delay_ms, None) };
    Ok(())
}

/// The candidate has stayed long enough.
fn annotation_is_due() {
    let due = WINDOW.with(|c| {
        let mut slot = c.borrow_mut();
        let window = slot.as_mut()?;
        // SAFETY: our window; the timer would otherwise repeat.
        unsafe {
            let _ = KillTimer(Some(window.hwnd), ANNOTATION_TIMER);
        }
        window.pending.take()
    });
    if let Some((text, anchor)) = due {
        let _ = update(Some(anchor), |w| w.message = Some(text));
    }
}

/// Remove the message or the annotation, shown or still to come.
pub fn hide_message() {
    let hwnd = WINDOW.with(|c| {
        let slot = c.borrow();
        slot.as_ref()
            .filter(|w| w.message.is_some() || w.pending.is_some())
            .map(|w| w.hwnd)
    });
    let Some(hwnd) = hwnd else {
        return;
    };
    // SAFETY: `hwnd` is our window; without a timer this only fails.
    unsafe {
        let _ = KillTimer(Some(hwnd), MESSAGE_TIMER);
        let _ = KillTimer(Some(hwnd), ANNOTATION_TIMER);
    }
    let _ = update(None, |w| {
        w.message = None;
        w.pending = None;
    });
    if trace::enabled()
        && let Ok(json) = serde_json::to_string(&Effect::HideMessage)
    {
        trace::record(format_args!("op {} {json}", trace::now()));
    }
}

/// Change what the window shows and place it again: below `anchor` if
/// given (`Some(None)`: the application did not say where), otherwise
/// where it was.
fn update(anchor: Option<Option<RECT>>, change: impl FnOnce(&mut Window)) -> Result<()> {
    let anchor = anchor.map(|a| a.or_else(caret_rect));
    let shown = WINDOW.with(|cell| -> Result<_> {
        let mut slot = cell.borrow_mut();
        if slot.is_none() {
            if anchor.is_none() {
                return Ok(None); // nothing to hide
            }
            // SAFETY: plain window creation on this thread.
            *slot = Some(unsafe { create()? });
        }
        let window = slot.as_mut().expect("created above");
        change(window);
        if let Some(anchor) = anchor {
            window.anchor = anchor;
        }
        window.lines = lines(
            window.registration.as_ref(),
            window.list.as_ref(),
            window.message.as_deref(),
        );
        if window.lines.is_empty() {
            return Ok(Some((window.hwnd, None)));
        }
        // SAFETY: the window and font are alive; measuring sends no
        // message to the window.
        let size = unsafe { measure(window) };
        Ok(Some((window.hwnd, Some((window.anchor, size)))))
    })?;
    let Some((hwnd, placement)) = shown else {
        return Ok(());
    };
    let Some((anchor, (width, height))) = placement else {
        // SAFETY: `hwnd` is our window.
        unsafe {
            let _ = ShowWindow(hwnd, SW_HIDE);
        }
        return Ok(());
    };
    // SAFETY: `hwnd` is our window; no borrow of WINDOW is held while
    // the calls below send messages to it.
    unsafe {
        let (x, y) = position(anchor, width, height);
        SetWindowPos(
            hwnd,
            Some(HWND_TOPMOST),
            x,
            y,
            width,
            height,
            SWP_NOACTIVATE | SWP_SHOWWINDOW,
        )?;
        let _ = InvalidateRect(Some(hwnd), None, true);
    }
    Ok(())
}

/// Close the registration and the candidate list. A message stays.
pub fn hide() {
    let _ = update(None, |w| {
        w.registration = None;
        w.list = None;
    });
}

/// Destroy this thread's window (when the text service is deactivated).
pub fn destroy() {
    if let Some(window) = WINDOW.with(|cell| cell.borrow_mut().take()) {
        // SAFETY: the window and font are ours and no longer referenced.
        unsafe {
            let _ = DestroyWindow(window.hwnd);
            let _ = DeleteObject(window.font.into());
            // Fails while other threads still have a window; the last
            // one removes the class, so the DLL can unload cleanly.
            let _ = UnregisterClassW(CLASS, Some(instance()));
        }
    }
}

fn instance() -> HINSTANCE {
    HINSTANCE(module().0)
}

unsafe fn create() -> Result<Window> {
    // SAFETY: plain Win32 calls with valid arguments.
    unsafe {
        let class = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            style: CS_DROPSHADOW,
            lpfnWndProc: Some(wndproc),
            hInstance: instance(),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpszClassName: CLASS,
            ..Default::default()
        };
        if RegisterClassExW(&class) == 0 {
            let error = GetLastError();
            if error != ERROR_CLASS_ALREADY_EXISTS {
                return Err(error.into());
            }
        }
        let font = make_font()?;
        let hwnd = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
            CLASS,
            PCWSTR::null(),
            WS_POPUP | WS_BORDER,
            0,
            0,
            0,
            0,
            None,
            None,
            Some(instance()),
            None,
        );
        let hwnd = match hwnd {
            Ok(hwnd) => hwnd,
            Err(e) => {
                let _ = DeleteObject(font.into());
                return Err(e);
            }
        };
        Ok(Window {
            hwnd,
            font,
            registration: None,
            list: None,
            message: None,
            pending: None,
            anchor: None,
            lines: Vec::new(),
            line_height: 0,
            key_width: 0,
        })
    }
}

/// Measure the lines; return the window size and remember the layout.
unsafe fn measure(window: &mut Window) -> (i32, i32) {
    // SAFETY: the window and font are alive.
    unsafe {
        let dc = GetDC(Some(window.hwnd));
        let old = SelectObject(dc, window.font.into());
        let width_of = |text: &[u16]| {
            let mut size = Default::default();
            let _ = GetTextExtentPoint32W(dc, text, &mut size);
            size
        };
        let key_width = window
            .lines
            .iter()
            .filter(|l| l.aligned)
            .map(|l| width_of(&l.key).cx)
            .max()
            .unwrap_or(0);
        let line_height = width_of(&utf16("漢")).cy;
        let text_width = window
            .lines
            .iter()
            .map(|l| {
                let key = if l.aligned {
                    key_width
                } else {
                    width_of(&l.key).cx
                };
                // Room for the caret after the last character.
                key + width_of(&l.text).cx + CARET_WIDTH
            })
            .max()
            .unwrap_or(0);
        SelectObject(dc, old);
        ReleaseDC(Some(window.hwnd), dc);
        window.line_height = line_height;
        window.key_width = key_width;
        let border = 2;
        (
            text_width + 2 * PADDING + border,
            line_height * window.lines.len() as i32 + 2 * PADDING + border,
        )
    }
}

/// Below the anchor, kept on its monitor; above it if there is no room.
unsafe fn position(anchor: Option<RECT>, width: i32, height: i32) -> (i32, i32) {
    let anchor = anchor.unwrap_or_else(|| {
        let mut p = POINT::default();
        // SAFETY: plain call.
        let _ = unsafe { GetCursorPos(&mut p) };
        RECT {
            left: p.x,
            top: p.y,
            right: p.x,
            bottom: p.y,
        }
    });
    // SAFETY: plain calls.
    let work = unsafe {
        let monitor = MonitorFromRect(&anchor, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        let _ = GetMonitorInfoW(monitor, &mut info);
        info.rcWork
    };
    let x = anchor.left.min(work.right - width).max(work.left);
    let below = anchor.bottom + 2;
    let y = if below + height <= work.bottom {
        below
    } else {
        (anchor.top - height - 2).max(work.top)
    };
    (x, y)
}

/// The caret of the foreground thread, in screen coordinates.
fn caret_rect() -> Option<RECT> {
    let mut info = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: plain calls with valid arguments.
    unsafe {
        GetGUIThreadInfo(0, &mut info).ok()?;
        if info.hwndCaret.is_invalid() {
            return None;
        }
        let mut corners = [
            POINT {
                x: info.rcCaret.left,
                y: info.rcCaret.top,
            },
            POINT {
                x: info.rcCaret.right,
                y: info.rcCaret.bottom,
            },
        ];
        for p in &mut corners {
            let _ = ClientToScreen(info.hwndCaret, p);
        }
        Some(RECT {
            left: corners[0].x,
            top: corners[0].y,
            right: corners[1].x,
            bottom: corners[1].y,
        })
    }
}

unsafe fn paint(hwnd: HWND) {
    // SAFETY: called for our window during WM_PAINT.
    unsafe {
        let mut ps = PAINTSTRUCT::default();
        let dc = BeginPaint(hwnd, &mut ps);
        WINDOW.with(|cell| {
            if let Ok(window) = cell.try_borrow()
                && let Some(window) = window.as_ref()
            {
                draw(dc, window, &ps.rcPaint);
            }
        });
        let _ = EndPaint(hwnd, &ps);
    }
}

/// Fill `area` with `color`, or with the system color `default`.
unsafe fn fill(dc: HDC, area: &RECT, color: Option<COLORREF>, default: SYS_COLOR_INDEX) {
    // SAFETY: `dc` is valid (caller); our brush is deleted after use.
    unsafe {
        match color {
            Some(color) => {
                let brush = CreateSolidBrush(color);
                FillRect(dc, area, brush);
                let _ = DeleteObject(brush.into());
            }
            None => {
                FillRect(dc, area, GetSysColorBrush(default));
            }
        }
    }
}

unsafe fn draw(dc: HDC, window: &Window, area: &RECT) {
    let (line_height, key_width) = (window.line_height, window.key_width);
    // SAFETY: `dc` is the paint DC of our window.
    unsafe {
        let colors = COLORS.get();
        fill(dc, area, colors.background, COLOR_WINDOW);
        let old = SelectObject(dc, window.font.into());
        SetBkMode(dc, TRANSPARENT);
        let system = |index| COLORREF(GetSysColor(index));
        let text_color = colors.foreground.unwrap_or(system(COLOR_WINDOWTEXT));
        let key_color = colors.key_foreground.unwrap_or(system(COLOR_GRAYTEXT));
        let width_of = |text: &[u16]| {
            let mut size = Default::default();
            let _ = GetTextExtentPoint32W(dc, text, &mut size);
            size.cx
        };
        for (i, line) in window.lines.iter().enumerate() {
            let y = PADDING + i as i32 * line_height;
            if colors.key_background.is_some() && !line.key.is_empty() {
                let back = RECT {
                    left: PADDING,
                    top: y,
                    right: PADDING + width_of(&line.key),
                    bottom: y + line_height,
                };
                fill(dc, &back, colors.key_background, COLOR_WINDOW);
            }
            SetTextColor(dc, key_color);
            let _ = TextOutW(dc, PADDING, y, &line.key);
            let x = PADDING
                + if line.aligned {
                    key_width
                } else {
                    width_of(&line.key)
                };
            SetTextColor(dc, text_color);
            let _ = TextOutW(dc, x, y, &line.text);
            if let Some(caret) = line.caret {
                let left = x + width_of(&line.text[..caret]);
                let bar = RECT {
                    left,
                    top: y,
                    right: left + CARET_WIDTH,
                    bottom: y + line_height,
                };
                fill(dc, &bar, colors.foreground, COLOR_WINDOWTEXT);
            }
        }
        SelectObject(dc, old);
    }
}

extern "system" fn wndproc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_PAINT => {
            // A panic must not cross into the application.
            let _ = std::panic::catch_unwind(|| {
                // SAFETY: WM_PAINT for our window.
                unsafe { paint(hwnd) }
            });
            LRESULT(0)
        }
        WM_TIMER if wparam.0 == MESSAGE_TIMER => {
            // A panic must not cross into the application.
            let _ = std::panic::catch_unwind(hide_message);
            LRESULT(0)
        }
        WM_TIMER if wparam.0 == ANNOTATION_TIMER => {
            // As above.
            let _ = std::panic::catch_unwind(annotation_is_due);
            LRESULT(0)
        }
        // Clicks must not take the focus from the application.
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        // SAFETY: default handling with the arguments we were given.
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_follow_ddskk() {
        let list = CandidateList {
            keys: vec!["A".into(), "S".into()],
            items: vec!["寛治".into(), "莞爾".into()],
            rest: 1,
            more: true,
        };
        let lines = lines(None, Some(&list), None);
        assert_eq!(lines.len(), 3);
        assert_eq!(String::from_utf16_lossy(&lines[0].key), "A:");
        assert_eq!(String::from_utf16_lossy(&lines[1].text), "莞爾");
        assert!(lines[1].aligned);
        assert!(!lines[2].aligned);
        assert_eq!(String::from_utf16_lossy(&lines[2].key), "[残り 1+]");
    }

    #[test]
    fn registration_comes_first_with_a_caret() {
        let registration = Minibuffer {
            prompt: "[辞書登録] ほげ: ".into(),
            text: "▼漢字".into(),
            cursor: 9,                    // past the end: clamped
            help: Some("#1 全角".into()), // not with a list
        };
        let list = CandidateList {
            keys: vec!["A".into()],
            items: vec!["寛治".into()],
            rest: 0,
            more: false,
        };
        let lines = lines(Some(&registration), Some(&list), Some("Too big number!"));
        assert_eq!(lines.len(), 4);
        assert_eq!(String::from_utf16_lossy(&lines[3].text), "Too big number!");
        assert!(lines[3].key.is_empty() && !lines[3].aligned);
        assert_eq!(String::from_utf16_lossy(&lines[0].key), "[辞書登録] ほげ: ");
        assert_eq!(lines[0].caret, Some(3));
        assert!(!lines[0].aligned);
        assert_eq!(String::from_utf16_lossy(&lines[1].text), "寛治");
    }

    #[test]
    fn help_is_below_the_registration() {
        let registration = Minibuffer {
            prompt: "[辞書登録] #かい: ".into(),
            text: String::new(),
            cursor: 0,
            help: Some("#1 全角数字               e.g. １２\n#4 数値再変換".into()),
        };
        let lines = lines(Some(&registration), None, None);
        assert_eq!(lines.len(), 3);
        assert_eq!(String::from_utf16_lossy(&lines[1].key), "#1 ");
        assert_eq!(
            String::from_utf16_lossy(&lines[1].text),
            "全角数字  e.g. １２"
        );
        assert_eq!(String::from_utf16_lossy(&lines[2].text), "数値再変換");
    }

    #[test]
    fn colors_are_parsed() {
        assert_eq!(parse_color("#123456"), Some(COLORREF(0x0056_3412)));
        for bad in ["", "123456", "#12345", "#12345g", "#1234567", "#あ"] {
            assert_eq!(parse_color(bad), None, "{bad}");
        }
    }

    #[test]
    fn font_settings_are_checked() {
        let c = FontConfig::new(&FrontendSettings::default());
        assert_eq!((c.face, c.percent), (None, DEFAULT_FONT_PERCENT));
        let c = FontConfig::new(&FrontendSettings {
            panel_font: Some("BIZ UDGothic".into()),
            panel_font_percent: Some(1000),
            ..Default::default()
        });
        assert_eq!(c.face, Some(utf16("BIZ UDGothic")));
        assert_eq!(c.percent, 400);
        let c = FontConfig::new(&FrontendSettings {
            panel_font: Some("x".repeat(32)),
            panel_font_percent: Some(10),
            ..Default::default()
        });
        assert_eq!((c.face, c.percent), (None, 50));
    }

    #[test]
    fn window_is_shown_hidden_and_destroyed() {
        use windows::Win32::UI::WindowsAndMessaging::{
            DispatchMessageW, GetWindowRect, IsWindowVisible, MSG, PM_REMOVE, PeekMessageW,
        };
        let list = CandidateList {
            keys: vec!["A".into()],
            items: vec!["漢字".into()],
            rest: 0,
            more: false,
        };
        let anchor = RECT {
            left: 100,
            top: 100,
            right: 140,
            bottom: 120,
        };
        show_candidates(&list, Some(anchor)).unwrap();
        let hwnd = WINDOW.with(|c| c.borrow().as_ref().unwrap().hwnd);
        let mut rect = RECT::default();
        // SAFETY: our window, alive until destroy().
        unsafe {
            assert!(IsWindowVisible(hwnd).as_bool());
            GetWindowRect(hwnd, &mut rect).unwrap();
        }
        assert_eq!((rect.left, rect.top), (100, 122)); // just below
        assert!(rect.right > rect.left && rect.bottom > rect.top);
        let registration = Minibuffer {
            prompt: "[辞書登録] ほげ: ".into(),
            text: String::new(),
            cursor: 0,
            help: None,
        };
        show_minibuffer(&registration, None).unwrap();
        hide_candidates().unwrap();
        // SAFETY: as above.
        assert!(unsafe { IsWindowVisible(hwnd) }.as_bool());
        // A new font while shown: the window is measured again.
        let mut before = RECT::default();
        // SAFETY: as above.
        unsafe { GetWindowRect(hwnd, &mut before).unwrap() };
        configure(&FrontendSettings {
            panel_font: None,
            panel_font_percent: Some(300),
            ..Default::default()
        })
        .unwrap();
        let mut after = RECT::default();
        // SAFETY: as above.
        unsafe { GetWindowRect(hwnd, &mut after).unwrap() };
        assert!(after.bottom - after.top > before.bottom - before.top);
        hide();
        // SAFETY: as above.
        assert!(!unsafe { IsWindowVisible(hwnd) }.as_bool());
        // A message: until the next key...
        show_message("Too big number!", Some(anchor)).unwrap();
        // SAFETY: as above.
        assert!(unsafe { IsWindowVisible(hwnd) }.as_bool());
        hide_message();
        // SAFETY: as above.
        assert!(!unsafe { IsWindowVisible(hwnd) }.as_bool());
        // ...or until its time is over.
        configure(&FrontendSettings {
            message_timeout_ms: Some(50),
            ..Default::default()
        })
        .unwrap();
        show_message("Too big number!", Some(anchor)).unwrap();
        let start = std::time::Instant::now();
        let mut msg = MSG::default();
        // SAFETY: a message loop for our window on this thread.
        while unsafe { IsWindowVisible(hwnd) }.as_bool() {
            assert!(start.elapsed().as_secs() < 5, "the message stays");
            unsafe {
                if PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                    DispatchMessageW(&msg);
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(start.elapsed().as_millis() >= 40);
        // An annotation comes later and has no time limit.
        let mut annotation = Annotation {
            text: "山勘".into(),
            delay_ms: 50,
        };
        let wait = |until: &dyn Fn() -> bool| {
            let start = std::time::Instant::now();
            let mut msg = MSG::default();
            while !until() && start.elapsed().as_millis() < 300 {
                // SAFETY: a message loop for our window on this thread.
                unsafe {
                    if PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                        DispatchMessageW(&msg);
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            start.elapsed().as_millis()
        };
        // SAFETY: as above.
        let visible = || unsafe { IsWindowVisible(hwnd) }.as_bool();
        show_annotation(&annotation, Some(anchor)).unwrap();
        assert!(!visible());
        let waited = wait(&visible);
        assert!(visible() && waited >= 40, "{waited}");
        wait(&|| !visible());
        assert!(visible(), "the message's time limit does not apply");
        hide_message();
        assert!(!visible());
        // A key before its time: it does not come.
        show_annotation(&annotation, Some(anchor)).unwrap();
        hide_message();
        wait(&visible);
        assert!(!visible());
        annotation.delay_ms = 0;
        show_annotation(&annotation, Some(anchor)).unwrap();
        assert!(visible());
        hide_message();
        destroy();
        assert!(WINDOW.with(|c| c.borrow().is_none()));
    }
}
