//! The candidate list window: DDSKK's list shown below the composition,
//! one candidate per line (`A:寛治`) and the number left (`[残り 1+]`),
//! like DDSKK's tooltip. Selection stays on the keyboard, as in DDSKK.
//!
//! One window per thread, created on first use. It never takes the
//! focus, so the application keeps receiving keys.

use std::cell::RefCell;

use ddskk_ime_protocol::CandidateList;
use windows::Win32::Foundation::{
    ERROR_CLASS_ALREADY_EXISTS, GetLastError, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM,
};
use windows::Win32::Graphics::Gdi::{
    BeginPaint, COLOR_GRAYTEXT, COLOR_WINDOW, COLOR_WINDOWTEXT, ClientToScreen,
    CreateFontIndirectW, DeleteObject, EndPaint, FillRect, GetDC, GetMonitorInfoW, GetSysColor,
    GetSysColorBrush, GetTextExtentPoint32W, HDC, HFONT, InvalidateRect, MONITOR_DEFAULTTONEAREST,
    MONITORINFO, MonitorFromRect, PAINTSTRUCT, ReleaseDC, SelectObject, SetBkMode, SetTextColor,
    TRANSPARENT, TextOutW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CS_DROPSHADOW, CreateWindowExW, DefWindowProcW, DestroyWindow, GUITHREADINFO, GetCursorPos,
    GetGUIThreadInfo, HWND_TOPMOST, IDC_ARROW, LoadCursorW, MA_NOACTIVATE, NONCLIENTMETRICSW,
    RegisterClassExW, SPI_GETNONCLIENTMETRICS, SW_HIDE, SWP_NOACTIVATE, SWP_SHOWWINDOW,
    SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SetWindowPos, ShowWindow, SystemParametersInfoW,
    UnregisterClassW, WM_MOUSEACTIVATE, WM_PAINT, WNDCLASSEXW, WS_BORDER, WS_EX_NOACTIVATE,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};
use windows_core::{PCWSTR, Result, w};

use super::module;

const CLASS: PCWSTR = w!("DdskkImeCandidates");

/// Space around the text, in pixels.
const PADDING: i32 = 4;

struct Line {
    /// The selection key (`A`), drawn dimmed; empty for the last line.
    key: Vec<u16>,
    text: Vec<u16>,
}

struct Window {
    hwnd: HWND,
    font: HFONT,
    lines: Vec<Line>,
    line_height: i32,
    key_width: i32,
}

thread_local! {
    static WINDOW: RefCell<Option<Window>> = const { RefCell::new(None) };
}

fn utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

fn lines(list: &CandidateList) -> Vec<Line> {
    let mut lines: Vec<Line> = list
        .keys
        .iter()
        .zip(&list.items)
        .map(|(key, item)| Line {
            key: utf16(&format!("{key}:")),
            text: utf16(item),
        })
        .collect();
    lines.push(Line {
        key: Vec::new(),
        text: utf16(&format!(
            "[残り {}{}]",
            list.rest,
            if list.more { "+" } else { "" }
        )),
    });
    lines
}

/// Show `list` below `anchor` (the composition, in screen coordinates),
/// or below the caret when the application cannot tell where the
/// composition is.
pub fn show(list: &CandidateList, anchor: Option<RECT>) -> Result<()> {
    let anchor = anchor.or_else(caret_rect);
    let (hwnd, width, height) = WINDOW.with(|cell| -> Result<_> {
        let mut slot = cell.borrow_mut();
        if slot.is_none() {
            // SAFETY: plain window creation on this thread.
            *slot = Some(unsafe { create()? });
        }
        let window = slot.as_mut().expect("created above");
        window.lines = lines(list);
        // SAFETY: the window and font are alive; measuring sends no
        // message to the window.
        let (width, height) = unsafe { measure(window) };
        Ok((window.hwnd, width, height))
    })?;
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

pub fn hide() {
    if let Some(hwnd) = WINDOW.with(|cell| cell.borrow().as_ref().map(|w| w.hwnd)) {
        // SAFETY: `hwnd` is our window.
        unsafe {
            let _ = ShowWindow(hwnd, SW_HIDE);
        }
    }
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
        let mut metrics = NONCLIENTMETRICSW {
            cbSize: size_of::<NONCLIENTMETRICSW>() as u32,
            ..Default::default()
        };
        SystemParametersInfoW(
            SPI_GETNONCLIENTMETRICS,
            metrics.cbSize,
            Some(&mut metrics as *mut _ as *mut _),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )?;
        let font = CreateFontIndirectW(&metrics.lfMessageFont);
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
            .map(|l| width_of(&l.key).cx)
            .max()
            .unwrap_or(0);
        let line_height = width_of(&utf16("漢")).cy;
        let text_width = window
            .lines
            .iter()
            .map(|l| {
                if l.key.is_empty() {
                    width_of(&l.text).cx
                } else {
                    key_width + width_of(&l.text).cx
                }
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

unsafe fn draw(dc: HDC, window: &Window, area: &RECT) {
    let (line_height, key_width) = (window.line_height, window.key_width);
    // SAFETY: `dc` is the paint DC of our window.
    unsafe {
        FillRect(dc, area, GetSysColorBrush(COLOR_WINDOW));
        let old = SelectObject(dc, window.font.into());
        SetBkMode(dc, TRANSPARENT);
        let text_color = windows::Win32::Foundation::COLORREF(GetSysColor(COLOR_WINDOWTEXT));
        let key_color = windows::Win32::Foundation::COLORREF(GetSysColor(COLOR_GRAYTEXT));
        for (i, line) in window.lines.iter().enumerate() {
            let y = PADDING + i as i32 * line_height;
            if line.key.is_empty() {
                SetTextColor(dc, key_color);
                let _ = TextOutW(dc, PADDING, y, &line.text);
            } else {
                SetTextColor(dc, key_color);
                let _ = TextOutW(dc, PADDING, y, &line.key);
                SetTextColor(dc, text_color);
                let _ = TextOutW(dc, PADDING + key_width, y, &line.text);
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
        let lines = lines(&list);
        assert_eq!(lines.len(), 3);
        assert_eq!(String::from_utf16_lossy(&lines[0].key), "A:");
        assert_eq!(String::from_utf16_lossy(&lines[1].text), "莞爾");
        assert!(lines[2].key.is_empty());
        assert_eq!(String::from_utf16_lossy(&lines[2].text), "[残り 1+]");
    }

    #[test]
    fn window_is_shown_hidden_and_destroyed() {
        use windows::Win32::UI::WindowsAndMessaging::{GetWindowRect, IsWindowVisible};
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
        show(&list, Some(anchor)).unwrap();
        let hwnd = WINDOW.with(|c| c.borrow().as_ref().unwrap().hwnd);
        let mut rect = RECT::default();
        // SAFETY: our window, alive until destroy().
        unsafe {
            assert!(IsWindowVisible(hwnd).as_bool());
            GetWindowRect(hwnd, &mut rect).unwrap();
        }
        assert_eq!((rect.left, rect.top), (100, 122)); // just below
        assert!(rect.right > rect.left && rect.bottom > rect.top);
        hide();
        // SAFETY: as above.
        assert!(!unsafe { IsWindowVisible(hwnd) }.as_bool());
        destroy();
        assert!(WINDOW.with(|c| c.borrow().is_none()));
    }
}
