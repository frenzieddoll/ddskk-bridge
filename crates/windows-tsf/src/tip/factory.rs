//! Class factory: creates the text service for TSF.

use std::ffi::c_void;

use windows::Win32::Foundation::{CLASS_E_NOAGGREGATION, E_POINTER};
use windows::Win32::System::Com::{IClassFactory, IClassFactory_Impl};
use windows::Win32::UI::TextServices::ITfTextInputProcessorEx;
use windows_core::{BOOL, GUID, IUnknown, Interface, Ref, Result, implement};

use super::service::TextService;
use super::{DllRef, dll_add_ref, dll_release, guard};

#[implement(IClassFactory)]
pub struct ClassFactory {
    _dll: DllRef,
}

impl ClassFactory {
    pub fn new() -> Self {
        ClassFactory {
            _dll: DllRef::new(),
        }
    }
}

impl IClassFactory_Impl for ClassFactory_Impl {
    fn CreateInstance(
        &self,
        outer: Ref<IUnknown>,
        riid: *const GUID,
        ppv: *mut *mut c_void,
    ) -> Result<()> {
        guard(|| {
            if ppv.is_null() || riid.is_null() {
                return Err(E_POINTER.into());
            }
            // SAFETY: checked non-null above.
            unsafe { *ppv = std::ptr::null_mut() };
            if !outer.is_null() {
                return Err(CLASS_E_NOAGGREGATION.into());
            }
            let tip: ITfTextInputProcessorEx = TextService::new().into();
            // SAFETY: riid and ppv are valid (checked above).
            unsafe { tip.query(riid, ppv).ok() }
        })
    }

    fn LockServer(&self, lock: BOOL) -> Result<()> {
        if lock.as_bool() {
            dll_add_ref();
        } else {
            dll_release();
        }
        Ok(())
    }
}
