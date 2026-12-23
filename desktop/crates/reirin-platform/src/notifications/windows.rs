use crate::{Notification, PlatformError};
use std::{marker::PhantomData, mem::ManuallyDrop, rc::Rc};
use windows::{
    Data::Xml::Dom::XmlDocument,
    UI::Notifications::{
        NotificationSetting, ToastNotification, ToastNotificationManager, ToastNotifier,
    },
    Win32::{
        System::{
            Registry::{HKEY_CURRENT_USER, REG_SZ, RegSetKeyValueW},
            WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize},
        },
        UI::Shell::SetCurrentProcessExplicitAppUserModelID,
    },
    core::{HSTRING, PCWSTR, w},
};

pub(super) struct Native {
    notifier: ManuallyDrop<ToastNotifier>,
    _thread: PhantomData<Rc<()>>,
}

impl Native {
    pub(super) fn new(app_id: &str, app_name: &str) -> Result<Self, PlatformError> {
        if app_id.encode_utf16().count() > 128 || app_id.contains(['\\', '/']) {
            return Err(PlatformError::InvalidInput(
                "Windows AUMID must be at most 128 UTF-16 code units without path separators"
                    .into(),
            ));
        }
        // This service belongs on a worker, not the Rune UI thread's OLE STA.
        unsafe { RoInitialize(RO_INIT_MULTITHREADED) }.map_err(error)?;
        let result = (|| {
            let wide: Vec<u16> = app_id.encode_utf16().chain(Some(0)).collect();
            unsafe { SetCurrentProcessExplicitAppUserModelID(PCWSTR(wide.as_ptr())) }
                .map_err(error)?;
            // Portable archives have no installer to register their identity. A per-user
            // DisplayName registration lets unpackaged desktop apps send real native toasts.
            let key: Vec<u16> = format!("Software\\Classes\\AppUserModelId\\{app_id}")
                .encode_utf16()
                .chain(Some(0))
                .collect();
            let name: Vec<u16> = app_name.encode_utf16().chain(Some(0)).collect();
            let bytes = u32::try_from(name.len() * 2).map_err(error)?;
            unsafe {
                RegSetKeyValueW(
                    HKEY_CURRENT_USER,
                    PCWSTR(key.as_ptr()),
                    w!("DisplayName"),
                    REG_SZ.0,
                    Some(name.as_ptr().cast()),
                    bytes,
                )
            }
            .ok()
            .map_err(error)?;
            let notifier =
                ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(app_id))
                    .map_err(error)?;
            if notifier.Setting().map_err(error)? != NotificationSetting::Enabled {
                return Err(PlatformError::PermissionDenied {
                    feature: "Windows toast notifications",
                });
            }
            Ok(Self {
                notifier: ManuallyDrop::new(notifier),
                _thread: PhantomData,
            })
        })();
        if result.is_err() {
            unsafe {
                RoUninitialize();
            }
        }
        result
    }

    pub(super) fn show(&mut self, notification: &Notification) -> Result<(), PlatformError> {
        if self.notifier.Setting().map_err(error)? != NotificationSetting::Enabled {
            return Err(PlatformError::PermissionDenied {
                feature: "Windows toast notifications",
            });
        }
        let xml = XmlDocument::new().map_err(error)?;
        xml.LoadXml(&HSTRING::from(format!(
            "<toast><visual><binding template=\"ToastGeneric\"><text>{}</text><text>{}</text></binding></visual></toast>",
            xml_text(&notification.title)?, xml_text(&notification.body)?,
        ))).map_err(error)?;
        let toast = ToastNotification::CreateToastNotification(&xml).map_err(error)?;
        // Toast tags are limited to 16 UTF-16 code units. Use all identifier bytes instead of
        // truncating session UUIDs to a common prefix. This is an identity hash, not security.
        let hash = notification
            .id
            .bytes()
            .fold(0xcbf29ce484222325_u64, |hash, byte| {
                (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3)
            });
        toast
            .SetTag(&HSTRING::from(format!("{hash:016x}")))
            .map_err(error)?;
        toast.SetGroup(&HSTRING::from("reirin")).map_err(error)?;
        self.notifier.Show(&toast).map_err(error)
    }
}

impl Drop for Native {
    fn drop(&mut self) {
        // Release the WinRT object before uninitializing its apartment, on the same thread.
        unsafe {
            ManuallyDrop::drop(&mut self.notifier);
            RoUninitialize();
        }
    }
}

fn xml_text(text: &str) -> Result<String, PlatformError> {
    if text.chars().any(|c| {
        !(matches!(c, '\t' | '\n' | '\r')
            || ('\u{20}'..='\u{d7ff}').contains(&c)
            || ('\u{e000}'..='\u{fffd}').contains(&c)
            || c >= '\u{10000}')
    }) {
        return Err(PlatformError::InvalidInput(
            "notification text contains an XML control character".into(),
        ));
    }
    Ok(text
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;"))
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend("Windows toast notifications", error)
}
