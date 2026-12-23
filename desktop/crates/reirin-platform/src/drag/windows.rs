use crate::{DragOutcome, FileDragPayload, PlatformError, RawWindowHandle};
use std::os::windows::ffi::OsStrExt;
use windows::{
    Win32::{
        Foundation::{DRAGDROP_S_CANCEL, DRAGDROP_S_DROP, DRAGDROP_S_USEDEFAULTCURSORS, S_OK},
        System::{
            Com::IDataObject,
            Ole::{
                DROPEFFECT, DROPEFFECT_COPY, DROPEFFECT_NONE, DoDragDrop, IDropSource,
                IDropSource_Impl, OleInitialize, OleUninitialize,
            },
            SystemServices::{MK_LBUTTON, MODIFIERKEYS_FLAGS},
        },
        UI::Shell::{
            BHID_DataObject, Common::ITEMIDLIST, ILCreateFromPathW, ILFree,
            SHCreateShellItemArrayFromIDLists,
        },
    },
    core::{BOOL, HRESULT, PCWSTR, implement},
};

#[implement(IDropSource)]
struct Source;

#[allow(non_snake_case)]
impl IDropSource_Impl for Source_Impl {
    fn QueryContinueDrag(&self, escape: BOOL, keys: MODIFIERKEYS_FLAGS) -> HRESULT {
        if escape.as_bool() {
            DRAGDROP_S_CANCEL
        } else if (keys & MK_LBUTTON).0 == 0 {
            DRAGDROP_S_DROP
        } else {
            S_OK
        }
    }

    fn GiveFeedback(&self, _: DROPEFFECT) -> HRESULT {
        DRAGDROP_S_USEDEFAULTCURSORS
    }
}

struct Ole;
impl Drop for Ole {
    fn drop(&mut self) {
        unsafe {
            OleUninitialize();
        }
    }
}
struct Pidls(Vec<*const ITEMIDLIST>);
impl Drop for Pidls {
    fn drop(&mut self) {
        for &pidl in &self.0 {
            unsafe {
                ILFree(Some(pidl));
            }
        }
    }
}

pub(super) fn start(
    handle: RawWindowHandle,
    payload: &FileDragPayload,
) -> Result<DragOutcome, PlatformError> {
    if !matches!(handle, RawWindowHandle::Win32(_)) {
        return Err(PlatformError::unsupported(
            "OLE file drag",
            "window is not Win32",
        ));
    }
    // Rune's event thread is an STA. OleInitialize is refcounted, including S_FALSE; this
    // guard balances only a successful initialization, and reports an incompatible MTA.
    unsafe { OleInitialize(None) }.map_err(error)?;
    let _ole = Ole;
    let paths = payload.paths();
    let mut pidls = Pidls(Vec::with_capacity(paths.len()));
    for path in paths {
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
        let pidl = unsafe { ILCreateFromPathW(PCWSTR(wide.as_ptr())) };
        if pidl.is_null() {
            return Err(PlatformError::backend(
                "OLE file drag",
                format!("cannot create shell item for {}", path.display()),
            ));
        }
        pidls.0.push(pidl);
    }
    // Let Shell construct the real IDataObject, including CF_HDROP and shell formats, rather
    // than implementing a partial COM data object that file managers would reject.
    let items = unsafe { SHCreateShellItemArrayFromIDLists(&pidls.0) }.map_err(error)?;
    let data: IDataObject =
        unsafe { items.BindToHandler(None, &BHID_DataObject) }.map_err(error)?;
    let source: IDropSource = Source.into();
    let mut effect = DROPEFFECT_NONE;
    let result = unsafe { DoDragDrop(&data, &source, DROPEFFECT_COPY, &mut effect) };
    if result == DRAGDROP_S_CANCEL {
        return Ok(DragOutcome::Cancelled);
    }
    result.ok().map_err(error)?;
    Ok(if effect == DROPEFFECT_COPY {
        DragOutcome::Copied
    } else {
        DragOutcome::Cancelled
    })
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend("Windows OLE file drag", error)
}
