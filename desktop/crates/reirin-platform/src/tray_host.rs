//! Whether a desktop shell currently shows tray icons. Rune's Linux tray registers a
//! StatusNotifierItem and succeeds without any host, so an app that hides to the tray must ask
//! before hiding its last window, or nothing would bring it back.

use crate::PlatformError;

#[cfg(target_os = "linux")]
#[path = "tray_host/linux.rs"]
mod native;

/// Linux: a `org.kde.StatusNotifierWatcher` owns its name and reports a registered host.
/// Windows always has the notification area; macOS uses `StatusItem`, which needs no host.
/// Blocks for at most about a second on the session bus.
pub fn tray_host_available() -> Result<bool, PlatformError> {
    #[cfg(target_os = "linux")]
    {
        native::available()
    }
    #[cfg(not(target_os = "linux"))]
    {
        Ok(true)
    }
}
