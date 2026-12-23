use crate::PlatformError;
use std::time::Duration;
use zbus::{Connection, Proxy, proxy::CacheProperties};

const FEATURE: &str = "tray host";
const WATCHER: &str = "org.kde.StatusNotifierWatcher";
const WATCHER_PATH: &str = "/StatusNotifierWatcher";
/// A watcher that owns its name but never answers must not stall startup.
const TIMEOUT: Duration = Duration::from_secs(1);

pub(super) fn available() -> Result<bool, PlatformError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(error)?;
    runtime.block_on(async {
        let probe = async {
            let connection = Connection::session().await.map_err(error)?;
            query(&connection).await
        };
        tokio::time::timeout(TIMEOUT, probe)
            .await
            .map_err(|_| error("session bus timed out"))?
    })
}

/// No watcher means no host; a watcher counts only once a host has registered with it.
async fn query(connection: &Connection) -> Result<bool, PlatformError> {
    let bus = Proxy::new(
        connection,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
    )
    .await
    .map_err(error)?;
    let owned: bool = bus.call("NameHasOwner", &(WATCHER,)).await.map_err(error)?;
    if !owned {
        return Ok(false);
    }
    let watcher: Proxy<'_> = zbus::proxy::Builder::new(connection)
        .destination(WATCHER)
        .path(WATCHER_PATH)
        .interface(WATCHER)
        .cache_properties(CacheProperties::No)
        .build()
        .await
        .map_err(error)?;
    watcher
        .get_property("IsStatusNotifierHostRegistered")
        .await
        .map_err(error)
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend(FEATURE, error)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::process::{Child, Command, Stdio};

    struct Watcher {
        host: bool,
    }

    #[zbus::interface(name = "org.kde.StatusNotifierWatcher")]
    impl Watcher {
        #[zbus(property)]
        fn is_status_notifier_host_registered(&self) -> bool {
            self.host
        }
    }

    /// A private session bus, so the test never touches the developer's desktop.
    struct Bus(Child, String);
    impl Drop for Bus {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    fn private_bus() -> Option<Bus> {
        let mut child = Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let mut address = String::new();
        BufReader::new(child.stdout.take()?)
            .read_line(&mut address)
            .ok()?;
        Some(Bus(child, address.trim().to_owned()))
    }

    #[test]
    fn a_host_counts_only_when_the_watcher_reports_one() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        for watcher in [None, Some(false), Some(true)] {
            let Some(bus) = private_bus() else {
                eprintln!("skipped: dbus-daemon is not installed");
                return;
            };
            runtime.block_on(async {
                let _watcher = match watcher {
                    Some(host) => Some(
                        zbus::connection::Builder::address(bus.1.as_str())
                            .name(WATCHER)
                            .serve_at(WATCHER_PATH, Watcher { host })
                            .build()
                            .await
                            .unwrap(),
                    ),
                    None => None,
                };
                let client = zbus::connection::Builder::address(bus.1.as_str())
                    .build()
                    .await
                    .unwrap();
                assert_eq!(
                    query(&client).await,
                    Ok(watcher == Some(true)),
                    "watcher {watcher:?}"
                );
            });
        }
    }
}
