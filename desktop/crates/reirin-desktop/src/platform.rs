//! Rune bindings stay in the UI crate; the native platform crate has no renderer dependency.

use std::path::PathBuf;

use reirin_platform::{FileDropEvent, PlatformError, RawWindowHandle, WaylandFileDrop};

/// Registers through Rune's native shortcut service, preserving a Wayland activation token.
/// Portal registration belongs on a worker, never a blocking join from the event-loop thread.
pub fn register_summon_shortcut<S: 'static>(
    handle: &rune::AppHandle<S>,
    accelerator: &str,
) -> Result<rune::ShortcutId, rune::ShortcutError> {
    let target = handle.clone();
    handle.register_shortcut(accelerator.parse()?, move |_, tx| {
        if let Some(token) = tx.activation_token() {
            target.activate(token);
        } else {
            target.open();
        }
    })
}

/// Attaches the missing Wayland drop/drag bridge; Rune already handles drops on other backends.
///
/// # Safety
/// Create, dispatch and drop the returned guard on Rune's event thread. The guard borrows the
/// display, so it must be dropped before Rune tears down that display (including on close).
pub unsafe fn attach_file_drop(
    window: &rune::WindowHandle,
    on_event: impl Fn(FileDropEvent) + Send + Sync + 'static,
) -> Result<Option<WaylandFileDrop>, PlatformError> {
    window
        .with_raw_handle(move |handle| match handle.as_raw() {
            RawWindowHandle::Wayland(raw) => {
                // SAFETY: the caller owns the guard/display lifetime and event-thread contract.
                unsafe { WaylandFileDrop::attach(RawWindowHandle::Wayland(raw), on_event) }
                    .map(Some)
            }
            _ => Ok(None),
        })
        .map_err(|error| PlatformError::WindowClosed(error.to_string()))?
}

/// Starts a native file export from the current pointer gesture. The Wayland bridge owns its
/// compositor-issued grab serial; other backends borrow Rune's live native handle for setup.
/// Native backends perform the transfer and retain their own async-session resources; the
/// completion outcome does not change transcript or daemon state.
pub fn start_file_drag(
    window: &rune::WindowHandle,
    wayland: Option<&mut WaylandFileDrop>,
    paths: &[PathBuf],
) -> Result<(), PlatformError> {
    if let Some(bridge) = wayland {
        return bridge.start_file_drag(paths, |_| {});
    }
    window
        .with_raw_handle(|handle| {
            // SAFETY: Rune lends a live event-thread window for session creation. macOS
            // retains its view/window/delegate until completion; Windows and X11 finish here.
            unsafe { reirin_platform::start_file_drag(handle.as_raw(), paths, |_| {}) }
        })
        .map_err(|error| PlatformError::WindowClosed(error.to_string()))?
}
