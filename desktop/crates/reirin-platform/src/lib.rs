//! Native services absent from the pinned Rune revision. No adapter silently emulates a
//! missing native service. Keep the macOS/Wayland guards on Rune's event-loop thread.

use std::path::PathBuf;

mod notifications;
pub use notifications::Notifications;
mod status_item;
pub use status_item::{StatusEvent, StatusItem, StatusItemSpec, StatusMenuItem};
mod file_drop;
pub use file_drop::WaylandFileDrop;
mod drag;
pub use drag::{DragCallback, DragOutcome, FileDragPayload, NativeFileDrag, start_file_drag};
pub use raw_window_handle::RawWindowHandle;
mod cues;
pub use cues::{SoundCue, SoundPlayer, SoundService};
mod tray_host;
pub use tray_host::tray_host_available;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PlatformError {
    Unsupported {
        feature: &'static str,
        reason: String,
    },
    PermissionDenied {
        feature: &'static str,
    },
    InvalidInput(String),
    WindowClosed(String),
    WrongThread,
    Backend {
        feature: &'static str,
        message: String,
    },
}

impl PlatformError {
    pub(crate) fn unsupported(feature: &'static str, reason: impl Into<String>) -> Self {
        Self::Unsupported {
            feature,
            reason: reason.into(),
        }
    }

    pub(crate) fn backend(feature: &'static str, error: impl std::fmt::Display) -> Self {
        Self::Backend {
            feature,
            message: error.to_string(),
        }
    }
}

impl std::fmt::Display for PlatformError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unsupported { feature, reason } => write!(f, "{feature} unavailable: {reason}"),
            Self::PermissionDenied { feature } => write!(f, "permission denied for {feature}"),
            Self::InvalidInput(message) => write!(f, "invalid platform input: {message}"),
            Self::WindowClosed(message) => write!(f, "native window unavailable: {message}"),
            Self::WrongThread => f.write_str("native operation called on the wrong thread"),
            Self::Backend { feature, message } => write!(f, "{feature}: {message}"),
        }
    }
}

impl std::error::Error for PlatformError {}

/// The caller localizes these strings. The identifier replaces the same native notification
/// when supported and must not contain secrets. Showing a notification does not imply the
/// desktop actually displayed it (focus modes and notification-server policy still apply).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notification {
    pub id: String,
    pub title: String,
    pub body: String,
}

#[derive(Clone, Debug, PartialEq)]
pub enum FileDropEvent {
    Entered {
        position: (f64, f64),
    },
    Moved {
        position: (f64, f64),
    },
    Dropped {
        paths: Vec<PathBuf>,
        position: (f64, f64),
    },
    Left,
    Error(PlatformError),
}

/// OS delivery capability, implemented by the cfg-selected native notification adapter.
pub trait NotificationService {
    fn show(&mut self, notification: &Notification) -> Result<(), PlatformError>;
}

/// Main-thread status-item capability. Rune owns the Linux/Windows tray instead.
pub trait StatusItemService {
    fn set_menu(&mut self, menu: Vec<StatusMenuItem>) -> Result<(), PlatformError>;
    fn set_tooltip(&self, tooltip: &str) -> Result<(), PlatformError>;
}

/// Native, copy-only file drag capability. The caller owns the pointer gesture and window.
pub trait FileDragService {
    /// # Safety
    /// The raw native window must remain alive on its event thread until the completion
    /// callback runs. Invoke from that thread while the initiating primary button is held.
    unsafe fn start_file_drag(
        &mut self,
        window: RawWindowHandle,
        paths: &[PathBuf],
        callback: DragCallback,
    ) -> Result<(), PlatformError>;
}

/// An attached native drop source, drained by Rune's event thread.
pub trait FileDropSource {
    fn dispatch_pending(&mut self) -> Result<usize, PlatformError>;
}

impl NotificationService for Notifications {
    fn show(&mut self, notification: &Notification) -> Result<(), PlatformError> {
        Notifications::show(self, notification)
    }
}

impl StatusItemService for StatusItem {
    fn set_menu(&mut self, menu: Vec<StatusMenuItem>) -> Result<(), PlatformError> {
        StatusItem::set_menu(self, menu)
    }
    fn set_tooltip(&self, tooltip: &str) -> Result<(), PlatformError> {
        StatusItem::set_tooltip(self, tooltip)
    }
}

impl FileDropSource for WaylandFileDrop {
    fn dispatch_pending(&mut self) -> Result<usize, PlatformError> {
        WaylandFileDrop::dispatch_pending(self)
    }
}

impl FileDragService for NativeFileDrag {
    unsafe fn start_file_drag(
        &mut self,
        window: RawWindowHandle,
        paths: &[PathBuf],
        callback: DragCallback,
    ) -> Result<(), PlatformError> {
        // SAFETY: the trait method forwards its caller's native-window lifetime contract.
        unsafe { start_file_drag(window, paths, callback) }
    }
}

#[cfg(target_os = "linux")]
/// Validates local URI lists at the OS trust boundary; remote file URLs are not attachments.
/// URI lists are UTF-8, but URL percent encoding preserves non-UTF-8 Unix filenames.
fn parse_uri_list(bytes: &[u8]) -> Result<Vec<PathBuf>, PlatformError> {
    let text = std::str::from_utf8(bytes)
        .map_err(|e| PlatformError::InvalidInput(format!("file URI list is not UTF-8: {e}")))?;
    let mut paths = Vec::new();
    for line in text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
    {
        let url = url::Url::parse(line)
            .map_err(|e| PlatformError::InvalidInput(format!("invalid dropped file URL: {e}")))?;
        if url.scheme() != "file"
            || url.host_str().is_some_and(|host| host != "localhost")
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(PlatformError::InvalidInput(
                "drop contains a nonlocal file URL".into(),
            ));
        }
        let path = url.to_file_path().map_err(|_| {
            PlatformError::InvalidInput("file URL cannot be represented as a local path".into())
        })?;
        if path.as_os_str().as_encoded_bytes().contains(&0) {
            return Err(PlatformError::InvalidInput("file path contains NUL".into()));
        }
        paths.push(path);
    }
    if paths.is_empty() {
        return Err(PlatformError::InvalidInput(
            "drop contains no local files".into(),
        ));
    }
    Ok(paths)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notification_identity_is_checked_before_contacting_the_os() {
        for (id, name) in [
            ("", "Reirin"),
            ("dev.reirin.desktop", ""),
            ("bad\0id", "Reirin"),
        ] {
            assert!(matches!(
                Notifications::new(id, name),
                Err(PlatformError::InvalidInput(_))
            ));
        }
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn status_item_reports_that_rune_owns_this_platform_tray() {
        let result = StatusItem::new(
            StatusItemSpec {
                title: "Reirin".into(),
                tooltip: String::new(),
                menu: Vec::new(),
            },
            |_| {},
        );
        assert!(matches!(
            result,
            Err(PlatformError::Unsupported {
                feature: "status item",
                ..
            })
        ));
    }
}
