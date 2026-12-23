use crate::{Notification, PlatformError};

#[cfg(target_os = "linux")]
#[path = "notifications/linux.rs"]
mod native;
#[cfg(target_os = "macos")]
#[path = "notifications/macos.rs"]
mod native;
#[cfg(target_os = "windows")]
#[path = "notifications/windows.rs"]
mod native;

/// Call from a service worker: creating this service may request macOS notification consent,
/// and show waits for the OS to accept the request. It must not block Rune's event loop.
pub struct Notifications {
    #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
    native: native::Native,
}

impl Notifications {
    /// app_id is the Linux desktop-entry id / Windows registered AUMID. On macOS it must
    /// match the enclosing app bundle identifier, which UserNotifications uses as identity.
    pub fn new(app_id: &str, app_name: &str) -> Result<Self, PlatformError> {
        if app_id.is_empty()
            || app_name.is_empty()
            || app_id.contains('\0')
            || app_name.contains('\0')
        {
            return Err(PlatformError::InvalidInput(
                "notification application identity is empty or contains NUL".into(),
            ));
        }
        #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
        {
            native::Native::new(app_id, app_name).map(|native| Self { native })
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            Err(PlatformError::unsupported(
                "notifications",
                "unsupported operating system",
            ))
        }
    }

    pub fn show(&mut self, notification: &Notification) -> Result<(), PlatformError> {
        if notification.id.is_empty() || notification.id.contains('\0') {
            return Err(PlatformError::InvalidInput(
                "notification id is empty or contains NUL".into(),
            ));
        }
        #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
        {
            self.native.show(notification)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            Err(PlatformError::unsupported(
                "notifications",
                "unsupported operating system",
            ))
        }
    }
}
