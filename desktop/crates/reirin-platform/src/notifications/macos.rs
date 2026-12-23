use crate::{Notification, PlatformError};
use block2::RcBlock;
use objc2::{MainThreadMarker, runtime::Bool};
use objc2_foundation::{NSBundle, NSError, NSString};
use objc2_user_notifications::{
    UNAuthorizationOptions, UNMutableNotificationContent, UNNotificationRequest,
    UNUserNotificationCenter,
};
use std::{sync::mpsc, time::Duration};

pub(super) struct Native;

impl Native {
    pub(super) fn new(app_id: &str, _: &str) -> Result<Self, PlatformError> {
        worker_thread()?;
        let bundle_id = NSBundle::mainBundle()
            .bundleIdentifier()
            .map(|s| s.to_string());
        if bundle_id.as_deref() != Some(app_id) {
            return Err(PlatformError::unsupported(
                "UserNotifications",
                "run from an app bundle whose CFBundleIdentifier matches app_id",
            ));
        }
        let center = UNUserNotificationCenter::currentNotificationCenter();
        let (send, receive) = mpsc::sync_channel(1);
        let completion = RcBlock::new(move |granted: Bool, error: *mut NSError| {
            let result = if error.is_null() {
                if granted.as_bool() {
                    Ok(())
                } else {
                    Err(PlatformError::PermissionDenied {
                        feature: "notifications",
                    })
                }
            } else {
                // SAFETY: Apple's completion callback owns a valid NSError for the callback.
                Err(PlatformError::backend(
                    "UserNotifications authorization",
                    unsafe { &*error }.localizedDescription(),
                ))
            };
            let _ = send.send(result);
        });
        center.requestAuthorizationWithOptions_completionHandler(
            UNAuthorizationOptions::Alert | UNAuthorizationOptions::Sound,
            &completion,
        );
        receive
            .recv_timeout(Duration::from_secs(120))
            .map_err(|e| PlatformError::backend("UserNotifications authorization", e))??;
        Ok(Self)
    }

    pub(super) fn show(&mut self, notification: &Notification) -> Result<(), PlatformError> {
        worker_thread()?;
        let center = UNUserNotificationCenter::currentNotificationCenter();
        let content = UNMutableNotificationContent::new();
        content.setTitle(&NSString::from_str(&notification.title));
        content.setBody(&NSString::from_str(&notification.body));
        let request = UNNotificationRequest::requestWithIdentifier_content_trigger(
            &NSString::from_str(&notification.id),
            &content,
            None,
        );
        let (send, receive) = mpsc::sync_channel(1);
        let completion = RcBlock::new(move |error: *mut NSError| {
            let result = if error.is_null() {
                Ok(())
            } else {
                // SAFETY: the notification center supplies this object for the callback.
                Err(PlatformError::backend(
                    "UserNotifications delivery",
                    unsafe { &*error }.localizedDescription(),
                ))
            };
            let _ = send.send(result);
        });
        center.addNotificationRequest_withCompletionHandler(&request, Some(&completion));
        receive
            .recv_timeout(Duration::from_secs(30))
            .map_err(|e| PlatformError::backend("UserNotifications delivery", e))?
    }
}

fn worker_thread() -> Result<(), PlatformError> {
    if MainThreadMarker::new().is_some() {
        Err(PlatformError::WrongThread)
    } else {
        Ok(())
    }
}
