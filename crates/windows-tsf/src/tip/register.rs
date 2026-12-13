//! COM and TSF registration, called by `regsvr32` (as administrator).
//!
//! - COM: HKLM\SOFTWARE\Classes\CLSID\{CLSID}\InprocServer32 = this DLL,
//!   apartment-threaded. The 32-bit DLL runs in the 32-bit regsvr32, so
//!   WOW64 writes the same key in the registry's 32-bit view
//!   (WOW6432Node), where 32-bit applications look it up.
//! - TSF: a Japanese input profile and the categories of a keyboard TIP.
//!   Not registered as secure-mode capable, so TSF does not load it into
//!   the logon screen and other secure desktops.

use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS, MAX_PATH, WIN32_ERROR};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::System::LibraryLoader::GetModuleFileNameW;
use windows::Win32::System::Registry::{
    HKEY, HKEY_LOCAL_MACHINE, KEY_WRITE, REG_OPTION_NON_VOLATILE, REG_SZ, RegCloseKey,
    RegCreateKeyExW, RegDeleteTreeW, RegSetValueExW,
};
use windows::Win32::UI::Input::KeyboardAndMouse::HKL;
use windows::Win32::UI::TextServices::{
    CLSID_TF_CategoryMgr, CLSID_TF_InputProcessorProfiles, GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER,
    GUID_TFCAT_TIP_KEYBOARD, GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT, GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT,
    ITfCategoryMgr, ITfInputProcessorProfileMgr,
};
use windows_core::{GUID, HSTRING, PCWSTR, Result};

use super::{CLSID_TEXT_SERVICE, DESCRIPTION, GUID_PROFILE, LANGID_JAPANESE, module, wide};

/// Categories the TIP belongs to.
const CATEGORIES: [GUID; 3] = [
    GUID_TFCAT_TIP_KEYBOARD,
    // Usable in Store apps and shown in the system tray (Windows 8+).
    GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT,
    GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT,
];

/// Categories earlier versions registered. Removed on every
/// (un)registration so that an update does not leave them behind.
const RETIRED_CATEGORIES: [GUID; 1] = [
    // The composition underline, dropped to look like DDSKK in Emacs.
    GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER,
];

pub fn register() -> Result<()> {
    let path = module_path()?;
    register_com_server(&path)?;
    // SAFETY: COM is initialized by regsvr32; arguments are valid GUIDs
    // and slices that outlive the calls.
    unsafe {
        let profiles: ITfInputProcessorProfileMgr =
            CoCreateInstance(&CLSID_TF_InputProcessorProfiles, None, CLSCTX_INPROC_SERVER)?;
        profiles.RegisterProfile(
            &CLSID_TEXT_SERVICE,
            LANGID_JAPANESE,
            &GUID_PROFILE,
            &wide(DESCRIPTION),
            &wide(&path),
            0,
            HKL::default(),
            0,
            true,
            0,
        )?;
        let categories: ITfCategoryMgr =
            CoCreateInstance(&CLSID_TF_CategoryMgr, None, CLSCTX_INPROC_SERVER)?;
        for category in &CATEGORIES {
            categories.RegisterCategory(&CLSID_TEXT_SERVICE, category, &CLSID_TEXT_SERVICE)?;
        }
        for category in &RETIRED_CATEGORIES {
            // Usually not registered; nothing to report.
            let _ =
                categories.UnregisterCategory(&CLSID_TEXT_SERVICE, category, &CLSID_TEXT_SERVICE);
        }
    }
    Ok(())
}

/// Remove everything `register` adds. Tries every step; returns the
/// first error.
pub fn unregister() -> Result<()> {
    let mut first_error = None;
    let mut note = |r: Result<()>| {
        if let Err(e) = r {
            first_error.get_or_insert(e);
        }
    };
    // SAFETY: as in `register`.
    unsafe {
        match CoCreateInstance::<_, ITfCategoryMgr>(
            &CLSID_TF_CategoryMgr,
            None,
            CLSCTX_INPROC_SERVER,
        ) {
            Ok(categories) => {
                for category in CATEGORIES.iter().chain(&RETIRED_CATEGORIES) {
                    // Missing categories are fine (already removed).
                    let _ = categories.UnregisterCategory(
                        &CLSID_TEXT_SERVICE,
                        category,
                        &CLSID_TEXT_SERVICE,
                    );
                }
            }
            Err(e) => note(Err(e)),
        }
        match CoCreateInstance::<_, ITfInputProcessorProfileMgr>(
            &CLSID_TF_InputProcessorProfiles,
            None,
            CLSCTX_INPROC_SERVER,
        ) {
            Ok(profiles) => {
                let _ = profiles.UnregisterProfile(
                    &CLSID_TEXT_SERVICE,
                    LANGID_JAPANESE,
                    &GUID_PROFILE,
                    0,
                );
            }
            Err(e) => note(Err(e)),
        }
    }
    note(unregister_com_server());
    first_error.map_or(Ok(()), Err)
}

fn clsid_key() -> String {
    format!("SOFTWARE\\Classes\\CLSID\\{{{CLSID_TEXT_SERVICE:?}}}")
}

fn register_com_server(dll_path: &str) -> Result<()> {
    let clsid = clsid_key();
    let key = create_key(&clsid)?;
    let result = set_string(key, None, DESCRIPTION);
    close_key(key);
    result?;
    let key = create_key(&format!("{clsid}\\InprocServer32"))?;
    let result = set_string(key, None, dll_path)
        .and_then(|()| set_string(key, Some("ThreadingModel"), "Apartment"));
    close_key(key);
    result
}

fn unregister_com_server() -> Result<()> {
    // SAFETY: a valid predefined key and a NUL-terminated string.
    let status = unsafe { RegDeleteTreeW(HKEY_LOCAL_MACHINE, &HSTRING::from(clsid_key())) };
    if status == ERROR_FILE_NOT_FOUND {
        return Ok(());
    }
    win32(status)
}

fn create_key(subkey: &str) -> Result<HKEY> {
    let mut key = HKEY::default();
    // SAFETY: valid predefined key, NUL-terminated name, out pointer.
    let status = unsafe {
        RegCreateKeyExW(
            HKEY_LOCAL_MACHINE,
            &HSTRING::from(subkey),
            None,
            PCWSTR::null(),
            REG_OPTION_NON_VOLATILE,
            KEY_WRITE,
            None,
            &mut key,
            None,
        )
    };
    win32(status)?;
    Ok(key)
}

fn close_key(key: HKEY) {
    // SAFETY: `key` was opened by create_key and is closed once.
    let _ = unsafe { RegCloseKey(key) };
}

/// Set a REG_SZ value (`None` = the key's default value).
fn set_string(key: HKEY, name: Option<&str>, value: &str) -> Result<()> {
    let data: Vec<u8> = value
        .encode_utf16()
        .chain(std::iter::once(0))
        .flat_map(u16::to_le_bytes)
        .collect();
    let name = name.map(HSTRING::from);
    let name = name.as_ref().map_or(PCWSTR::null(), |n| PCWSTR(n.as_ptr()));
    // SAFETY: open key, NUL-terminated name (or null), data with its NUL.
    let status = unsafe { RegSetValueExW(key, name, None, REG_SZ, Some(&data)) };
    win32(status)
}

fn win32(status: WIN32_ERROR) -> Result<()> {
    if status == ERROR_SUCCESS {
        Ok(())
    } else {
        Err(status.to_hresult().into())
    }
}

/// Full path of this DLL.
fn module_path() -> Result<String> {
    let mut buf = vec![0u16; MAX_PATH as usize];
    loop {
        // SAFETY: `module()` is this DLL's handle; buf is writable.
        let len = unsafe { GetModuleFileNameW(Some(module()), &mut buf) } as usize;
        if len == 0 {
            return Err(windows_core::Error::from_thread());
        }
        if len < buf.len() {
            return Ok(String::from_utf16_lossy(&buf[..len]));
        }
        // Truncated: retry with a larger buffer.
        buf.resize(buf.len() * 2, 0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clsid_key_uses_the_registry_guid_format() {
        assert_eq!(
            clsid_key(),
            "SOFTWARE\\Classes\\CLSID\\{F496280C-36C8-4EEB-8559-173078E759E5}"
        );
    }
}
