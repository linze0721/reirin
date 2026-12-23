use crate::{DragOutcome, FileDropEvent, PlatformError, RawWindowHandle};
use std::path::PathBuf;

#[cfg(target_os = "linux")]
#[path = "file_drop/wayland.rs"]
mod native;

/// A private data-device queue on Rune/winit's Wayland display, not a second display connection.
/// Construct in App::on_window (or AppHandle::update queued by it), dispatch from AppSpec::poll,
/// and drop before Rune's event loop exits. Replace it whenever on_window creates a new window.
/// This guard is intentionally !Send. Callback work must only enqueue work onto Rune.
pub struct WaylandFileDrop {
    #[cfg(target_os = "linux")]
    native: native::Native,
    _thread: std::marker::PhantomData<std::rc::Rc<()>>,
}

impl WaylandFileDrop {
    /// # Safety
    /// The supplied Wayland surface and its display must outlive the returned guard. Construct,
    /// dispatch and drop on the native event thread before the framework destroys the window
    /// or disconnects its display. The guard observes real pointer-button serials for drag-out.
    pub unsafe fn attach(
        window: RawWindowHandle,
        callback: impl Fn(FileDropEvent) + Send + Sync + 'static,
    ) -> Result<Self, PlatformError> {
        #[cfg(target_os = "linux")]
        {
            // SAFETY: the caller owns the borrowed native surface and display lifetime.
            unsafe { native::Native::new(window, std::sync::Arc::new(callback)) }.map(|native| {
                Self {
                    native,
                    _thread: std::marker::PhantomData,
                }
            })
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = (window, callback);
            Err(PlatformError::unsupported(
                "Wayland file drop",
                "use Rune's native file-drop handler on this operating system",
            ))
        }
    }

    /// Never blocks on reading file contents. Rune dispatches the shared display; this drains
    /// only this adapter's private queue. A transfer worker sends a callback when URI data is
    /// available, waking the parent through its AppHandle; the next dispatch finalizes it.
    pub fn dispatch_pending(&mut self) -> Result<usize, PlatformError> {
        #[cfg(target_os = "linux")]
        {
            self.native.dispatch_pending()
        }
        #[cfg(not(target_os = "linux"))]
        {
            Err(PlatformError::unsupported(
                "Wayland file drop",
                "not running on Linux",
            ))
        }
    }

    /// Starts a copy-only Wayland drag using the primary-button grab actually observed by this
    /// guard for its attached surface. Call after the gesture threshold, while the button is
    /// held; a missing, released or already-consumed serial is an error, never synthesized.
    /// Completion is delivered on the event thread when the compositor finishes or cancels.
    pub fn start_file_drag(
        &mut self,
        paths: &[PathBuf],
        callback: impl FnOnce(DragOutcome) + 'static,
    ) -> Result<(), PlatformError> {
        #[cfg(target_os = "linux")]
        {
            self.native.start_file_drag(paths, Box::new(callback))
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = (paths, callback);
            Err(PlatformError::unsupported(
                "Wayland file drag",
                "not running on Linux",
            ))
        }
    }
}
