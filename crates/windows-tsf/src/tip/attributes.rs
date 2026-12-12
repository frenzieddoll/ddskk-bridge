//! Display attributes: how the application underlines the composition.
//!
//! Like Microsoft IME: text being typed (▽, or romaji not yet converted)
//! gets a dotted underline, a conversion candidate (▼) a thick solid one.
//! The text service is the display attribute provider (registered in the
//! GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER category); edit sessions mark the
//! composition range with the GUID_PROP_ATTRIBUTE property.

use std::cell::Cell;
use std::mem::ManuallyDrop;

use windows::Win32::Foundation::{E_INVALIDARG, E_NOTIMPL, E_POINTER, S_FALSE};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::System::Variant::{VARIANT, VT_I4};
use windows::Win32::UI::TextServices::{
    CLSID_TF_CategoryMgr, GUID_PROP_ATTRIBUTE, IEnumTfDisplayAttributeInfo,
    IEnumTfDisplayAttributeInfo_Impl, ITfCategoryMgr, ITfContext, ITfDisplayAttributeInfo,
    ITfDisplayAttributeInfo_Impl, ITfRange, TF_ATTR_INPUT, TF_ATTR_TARGET_CONVERTED, TF_CT_NONE,
    TF_DA_COLOR, TF_DISPLAYATTRIBUTE, TF_LS_DOT, TF_LS_SOLID,
};
use windows_core::{BSTR, GUID, Result, implement};

use super::guard;

/// Attribute of text being typed. Fixed GUID.
pub const GUID_ATTR_INPUT: GUID = GUID::from_u128(0x5511d047_6315_4026_912d_2df3ed0f7d2d);
/// Attribute of a conversion candidate. Fixed GUID.
pub const GUID_ATTR_CONVERTED: GUID = GUID::from_u128(0x4b0e05f0_28b5_490e_91a9_583754eb0332);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Input,
    Converted,
}

const KINDS: [Kind; 2] = [Kind::Input, Kind::Converted];

impl Kind {
    /// DDSKK shows ▼ in front of a candidate being chosen.
    pub fn of_preedit(text: &str) -> Kind {
        if text.starts_with('▼') {
            Kind::Converted
        } else {
            Kind::Input
        }
    }

    pub fn from_guid(guid: &GUID) -> Option<Kind> {
        KINDS.into_iter().find(|k| k.guid() == *guid)
    }

    fn guid(self) -> GUID {
        match self {
            Kind::Input => GUID_ATTR_INPUT,
            Kind::Converted => GUID_ATTR_CONVERTED,
        }
    }

    fn description(self) -> &'static str {
        match self {
            Kind::Input => "DDSKK input",
            Kind::Converted => "DDSKK conversion",
        }
    }

    fn attribute(self) -> TF_DISPLAYATTRIBUTE {
        let none = TF_DA_COLOR {
            r#type: TF_CT_NONE,
            ..Default::default()
        };
        let (style, bold, attr) = match self {
            Kind::Input => (TF_LS_DOT, false, TF_ATTR_INPUT),
            Kind::Converted => (TF_LS_SOLID, true, TF_ATTR_TARGET_CONVERTED),
        };
        TF_DISPLAYATTRIBUTE {
            crText: none,
            crBk: none,
            lsStyle: style,
            fBoldLine: bold.into(),
            crLine: none,
            bAttr: attr,
        }
    }
}

#[implement(ITfDisplayAttributeInfo)]
pub struct DisplayAttributeInfo {
    kind: Kind,
}

impl DisplayAttributeInfo {
    pub fn new(kind: Kind) -> Self {
        DisplayAttributeInfo { kind }
    }
}

impl ITfDisplayAttributeInfo_Impl for DisplayAttributeInfo_Impl {
    fn GetGUID(&self) -> Result<GUID> {
        Ok(self.kind.guid())
    }

    fn GetDescription(&self) -> Result<BSTR> {
        Ok(BSTR::from(self.kind.description()))
    }

    fn GetAttributeInfo(&self, attribute: *mut TF_DISPLAYATTRIBUTE) -> Result<()> {
        if attribute.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: checked non-null; TSF passes a writable struct.
        unsafe { *attribute = self.kind.attribute() };
        Ok(())
    }

    fn SetAttributeInfo(&self, _: *const TF_DISPLAYATTRIBUTE) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn Reset(&self) -> Result<()> {
        Ok(())
    }
}

/// Enumerates [`KINDS`].
#[implement(IEnumTfDisplayAttributeInfo)]
pub struct EnumDisplayAttributes {
    /// Index of the next kind (atomic only to be Sync; one thread uses it).
    next: std::sync::atomic::AtomicUsize,
}

impl EnumDisplayAttributes {
    pub fn new() -> Self {
        Self::at(0)
    }

    fn at(next: usize) -> Self {
        EnumDisplayAttributes {
            next: std::sync::atomic::AtomicUsize::new(next),
        }
    }
}

impl IEnumTfDisplayAttributeInfo_Impl for EnumDisplayAttributes_Impl {
    fn Clone(&self) -> Result<IEnumTfDisplayAttributeInfo> {
        use std::sync::atomic::Ordering;
        Ok(EnumDisplayAttributes::at(self.next.load(Ordering::Relaxed)).into())
    }

    fn Next(
        &self,
        count: u32,
        out: *mut Option<ITfDisplayAttributeInfo>,
        fetched: *mut u32,
    ) -> Result<()> {
        use std::sync::atomic::Ordering;
        guard(|| {
            if out.is_null() {
                return Err(E_POINTER.into());
            }
            let mut n = 0u32;
            while n < count {
                let i = self.next.load(Ordering::Relaxed);
                let Some(kind) = KINDS.get(i) else { break };
                let info: ITfDisplayAttributeInfo = DisplayAttributeInfo::new(*kind).into();
                // SAFETY: TSF passes room for `count` entries.
                unsafe { out.add(n as usize).write(Some(info)) };
                self.next.store(i + 1, Ordering::Relaxed);
                n += 1;
            }
            if !fetched.is_null() {
                // SAFETY: checked non-null.
                unsafe { *fetched = n };
            }
            if n == count {
                Ok(())
            } else {
                Err(S_FALSE.into())
            }
        })
    }

    fn Reset(&self) -> Result<()> {
        self.next.store(0, std::sync::atomic::Ordering::Relaxed);
        Ok(())
    }

    fn Skip(&self, count: u32) -> Result<()> {
        use std::sync::atomic::Ordering;
        let i = self.next.load(Ordering::Relaxed) + count as usize;
        self.next.store(i.min(KINDS.len()), Ordering::Relaxed);
        if i <= KINDS.len() {
            Ok(())
        } else {
            Err(S_FALSE.into())
        }
    }
}

/// `ITfDisplayAttributeProvider::GetDisplayAttributeInfo`.
pub fn info_for(guid: *const GUID) -> Result<ITfDisplayAttributeInfo> {
    if guid.is_null() {
        return Err(E_POINTER.into());
    }
    // SAFETY: checked non-null.
    match Kind::from_guid(unsafe { &*guid }) {
        Some(kind) => Ok(DisplayAttributeInfo::new(kind).into()),
        None => Err(E_INVALIDARG.into()),
    }
}

thread_local! {
    /// Guid atoms of the attributes, registered once per thread.
    static ATOMS: Cell<Option<[u32; 2]>> = const { Cell::new(None) };
}

fn atom(kind: Kind) -> Result<u32> {
    let atoms = match ATOMS.get() {
        Some(atoms) => atoms,
        None => {
            // SAFETY: COM is initialized on TSF's thread; valid GUIDs.
            let atoms = unsafe {
                let categories: ITfCategoryMgr =
                    CoCreateInstance(&CLSID_TF_CategoryMgr, None, CLSCTX_INPROC_SERVER)?;
                [
                    categories.RegisterGUID(&GUID_ATTR_INPUT)?,
                    categories.RegisterGUID(&GUID_ATTR_CONVERTED)?,
                ]
            };
            ATOMS.set(Some(atoms));
            atoms
        }
    };
    Ok(match kind {
        Kind::Input => atoms[0],
        Kind::Converted => atoms[1],
    })
}

/// Mark `range` with the attribute `kind`, or clear it (`None`).
///
/// # Safety
/// `ec` must be a valid read/write edit cookie for `context`.
pub unsafe fn set(
    context: &ITfContext,
    ec: u32,
    range: &ITfRange,
    kind: Option<Kind>,
) -> Result<()> {
    // SAFETY: as documented above.
    unsafe {
        let property = context.GetProperty(&GUID_PROP_ATTRIBUTE)?;
        match kind {
            None => property.Clear(ec, range),
            Some(kind) => {
                let mut value = VARIANT::default();
                let inner = &mut value.Anonymous.Anonymous;
                inner.vt = VT_I4;
                inner.Anonymous.lVal = atom(kind)? as i32;
                let result = property.SetValue(ec, range, &value);
                // An I4 variant owns nothing; do not run VARIANT's Drop on
                // a value we built field by field.
                let _ = ManuallyDrop::new(value);
                result
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidates_are_converted_text_the_rest_is_input() {
        assert_eq!(Kind::of_preedit("▼漢字"), Kind::Converted);
        assert_eq!(Kind::of_preedit("▽かんじ"), Kind::Input);
        assert_eq!(Kind::of_preedit("k"), Kind::Input);
    }

    #[test]
    fn guids_map_back_to_kinds() {
        for kind in KINDS {
            assert_eq!(Kind::from_guid(&kind.guid()), Some(kind));
        }
        assert_eq!(Kind::from_guid(&GUID::zeroed()), None);
        assert_ne!(GUID_ATTR_INPUT, GUID_ATTR_CONVERTED);
    }

    #[test]
    fn candidates_get_a_thick_solid_underline() {
        let a = Kind::Converted.attribute();
        assert_eq!((a.lsStyle, a.fBoldLine.as_bool()), (TF_LS_SOLID, true));
        let a = Kind::Input.attribute();
        assert_eq!((a.lsStyle, a.fBoldLine.as_bool()), (TF_LS_DOT, false));
    }
}
