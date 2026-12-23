use crate::{Notification, PlatformError};
use std::collections::{HashMap, VecDeque};
use zbus::{Connection, Proxy, Variant};

pub(super) struct Native {
    connection: Connection,
    runtime: tokio::runtime::Runtime,
    app_id: String,
    app_name: String,
    // The server owns notification lifetime. Retain a bounded replacement-id cache, not an
    // ever-growing entry for every completed turn during a long-lived desktop process.
    replacements: VecDeque<(String, u32)>,
}

impl Native {
    pub(super) fn new(app_id: &str, app_name: &str) -> Result<Self, PlatformError> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(error)?;
        let connection = runtime.block_on(async {
            let connection = Connection::session().await.map_err(error)?;
            {
                let proxy = Proxy::new(
                    &connection,
                    "org.freedesktop.Notifications",
                    "/org/freedesktop/Notifications",
                    "org.freedesktop.Notifications",
                )
                .await
                .map_err(error)?;
                let _: (String, String, String, String) = proxy
                    .call("GetServerInformation", &())
                    .await
                    .map_err(error)?;
            }
            Ok::<_, PlatformError>(connection)
        })?;
        Ok(Self {
            connection,
            runtime,
            app_id: app_id.into(),
            app_name: app_name.into(),
            replacements: VecDeque::new(),
        })
    }

    pub(super) fn show(&mut self, notification: &Notification) -> Result<(), PlatformError> {
        let native_id: u32 = self.runtime.block_on(async {
            let proxy = Proxy::new(
                &self.connection,
                "org.freedesktop.Notifications",
                "/org/freedesktop/Notifications",
                "org.freedesktop.Notifications",
            )
            .await
            .map_err(error)?;
            let replaces = self
                .replacements
                .iter()
                .find(|(id, _)| id == &notification.id)
                .map_or(0, |(_, id)| *id);
            let mut hints = HashMap::new();
            hints.insert("desktop-entry", Variant::from(self.app_id.as_str()));
            // The freedesktop body field supports markup. Escape it so model/tool output remains
            // text rather than becoming links or accidental formatting in the notification server.
            let body = notification
                .body
                .replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;");
            proxy
                .call(
                    "Notify",
                    &(
                        self.app_name.as_str(),
                        replaces,
                        "",
                        notification.title.as_str(),
                        body.as_str(),
                        Vec::<&str>::new(),
                        hints,
                        -1_i32,
                    ),
                )
                .await
                .map_err(error)
        })?;
        self.replacements.retain(|(id, _)| id != &notification.id);
        if self.replacements.len() == 256 {
            self.replacements.pop_front();
        }
        self.replacements
            .push_back((notification.id.clone(), native_id));
        Ok(())
    }
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend("freedesktop notifications", error)
}
