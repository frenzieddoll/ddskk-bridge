//! COM DLL entry points and shared helpers (Windows only).

mod connector;
mod edit;
mod factory;
mod icon;
mod keys;
mod langbar;
mod panel;
mod register;
mod service;
mod trace;

use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicIsize, AtomicPtr, Ordering};

use windows::Win32::Foundation::{
    CLASS_E_CLASSNOTAVAILABLE, E_POINTER, E_UNEXPECTED, HINSTANCE, HMODULE, S_FALSE, S_OK,
};
use windows::Win32::System::Com::IClassFactory;
use windows::Win32::System::LibraryLoader::DisableThreadLibraryCalls;
use windows::Win32::System::SystemServices::DLL_PROCESS_ATTACH;
use windows_core::{BOOL, GUID, HRESULT, Interface, Result};

/// CLSID of the text service. Fixed once; never change it, or installed
/// copies cannot be unregistered.
pub const CLSID_TEXT_SERVICE: GUID = GUID::from_u128(0xf496280c_36c8_4eeb_8559_173078e759e5);

/// GUID of the Japanese input profile. Fixed like the CLSID.
pub const GUID_PROFILE: GUID = GUID::from_u128(0x441e3222_0eb2_489b_b4b6_57e0eae381ea);

/// Name shown in the Windows input method list.
pub const DESCRIPTION: &str = "DDSKK Bridge";

/// MAKELANGID(LANG_JAPANESE, SUBLANG_DEFAULT).
pub const LANGID_JAPANESE: u16 = 0x0411;

/// The DLL's module handle, recorded by `DllMain`.
static MODULE: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

/// Live COM objects plus `LockServer` locks; the DLL may unload at zero.
static DLL_REFS: AtomicIsize = AtomicIsize::new(0);

fn module() -> HMODULE {
    HMODULE(MODULE.load(Ordering::Relaxed))
}

fn dll_add_ref() {
    DLL_REFS.fetch_add(1, Ordering::SeqCst);
}

fn dll_release() {
    DLL_REFS.fetch_sub(1, Ordering::SeqCst);
}

/// Keeps the DLL loaded while a COM object that owns one is alive.
struct DllRef;

impl DllRef {
    fn new() -> Self {
        dll_add_ref();
        DllRef
    }
}

impl Drop for DllRef {
    fn drop(&mut self) {
        dll_release();
    }
}

/// A value used only on the thread that created it.
///
/// windows-rs requires COM objects to be `Send + Sync`, but TSF objects
/// (`ITfContext`, ...) and `RefCell` state are not. The text service is
/// registered apartment-threaded: TSF creates it and calls it, and the
/// edit sessions it requests, on the application's UI thread (one STA),
/// so its state is never touched from two threads. Access from another
/// thread is a bug and is caught in debug builds.
struct ApartmentBound<T> {
    value: T,
    #[cfg(debug_assertions)]
    owner: std::thread::ThreadId,
}

// SAFETY: see the type's documentation; the value never leaves the
// apartment (STA thread) that created it.
unsafe impl<T> Send for ApartmentBound<T> {}
// SAFETY: as above; there is no concurrent access within one STA.
unsafe impl<T> Sync for ApartmentBound<T> {}

impl<T> ApartmentBound<T> {
    fn new(value: T) -> Self {
        ApartmentBound {
            value,
            #[cfg(debug_assertions)]
            owner: std::thread::current().id(),
        }
    }
}

impl<T> std::ops::Deref for ApartmentBound<T> {
    type Target = T;

    fn deref(&self) -> &T {
        #[cfg(debug_assertions)]
        assert_eq!(
            self.owner,
            std::thread::current().id(),
            "TSF object used outside its apartment"
        );
        &self.value
    }
}

/// Run a COM method body; turn a panic into `E_UNEXPECTED`.
///
/// Unwinding out of an `extern "system"` function aborts the process,
/// which here is the user's application.
fn guard<T>(f: impl FnOnce() -> Result<T>) -> Result<T> {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| Err(E_UNEXPECTED.into()))
}

/// Like `guard` for entry points that return a bare HRESULT.
fn guard_hresult(f: impl FnOnce() -> HRESULT) -> HRESULT {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(E_UNEXPECTED)
}

/// UTF-16 without a terminating NUL (TSF takes lengths).
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

// Safety of the exports below: they are called by COM / the loader with
// the documented arguments. Pointers are checked for null before use.

#[unsafe(no_mangle)]
extern "system" fn DllMain(instance: HINSTANCE, reason: u32, _reserved: *mut c_void) -> BOOL {
    // Only record the handle: no allocation, IPC or waiting under the
    // loader lock.
    if reason == DLL_PROCESS_ATTACH {
        MODULE.store(instance.0, Ordering::Relaxed);
        // SAFETY: `instance` is this DLL's handle, given by the loader.
        let _ = unsafe { DisableThreadLibraryCalls(HMODULE(instance.0)) };
    }
    true.into()
}

#[unsafe(no_mangle)]
unsafe extern "system" fn DllGetClassObject(
    rclsid: *const GUID,
    riid: *const GUID,
    ppv: *mut *mut c_void,
) -> HRESULT {
    guard_hresult(|| {
        if ppv.is_null() || rclsid.is_null() || riid.is_null() {
            return E_POINTER;
        }
        // SAFETY: checked non-null above; COM passes valid pointers.
        unsafe {
            *ppv = std::ptr::null_mut();
            if *rclsid != CLSID_TEXT_SERVICE {
                return CLASS_E_CLASSNOTAVAILABLE;
            }
            let factory: IClassFactory = factory::ClassFactory::new().into();
            factory.query(riid, ppv)
        }
    })
}

#[unsafe(no_mangle)]
extern "system" fn DllCanUnloadNow() -> HRESULT {
    if DLL_REFS.load(Ordering::SeqCst) == 0 {
        S_OK
    } else {
        S_FALSE
    }
}

#[unsafe(no_mangle)]
extern "system" fn DllRegisterServer() -> HRESULT {
    guard_hresult(|| match register::register() {
        Ok(()) => S_OK,
        Err(e) => {
            // Do not leave a half-registered IME behind.
            let _ = register::unregister();
            e.code()
        }
    })
}

#[unsafe(no_mangle)]
extern "system" fn DllUnregisterServer() -> HRESULT {
    guard_hresult(|| match register::unregister() {
        Ok(()) => S_OK,
        Err(e) => e.code(),
    })
}
