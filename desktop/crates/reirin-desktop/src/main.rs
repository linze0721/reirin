mod app;
mod draft;
mod fixtures;
mod highlight;
mod i18n;
mod interactions;
mod platform;
mod recovery;
mod sound;
mod theme;
mod views;

use app::{Action, LocalSettings, State};
use fs2::FileExt;
use rune::AppSpec;
#[cfg(not(target_os = "macos"))]
use rune::{Tray, TrayEvent, TrayIcon, TrayItem, TraySpec};
use std::fs::{File, OpenOptions};
use std::path::Path;

const USAGE: &str = "usage: reirin-desktop [--session ID] [--machine ID]
  --session ID     open this session
  --machine ID     connect the window to another machine on your account
  -V, --version    print the version
  -h, --help       print this help

headless demo rendering from protocol fixtures:
  reirin-desktop --demo-list
  reirin-desktop --demo --demo-view VIEW --locale en|zh|ja [--appearance dark] --snap out.png";

/// The product's `--help` and `--version` text. `main` answers these before any Rune call,
/// since Rune's argument parsing would print its development harness usage instead.
fn early_output(args: &[String]) -> Option<String> {
    args.iter().skip(1).find_map(|arg| match arg.as_str() {
        "-h" | "--help" => Some(USAGE.to_owned()),
        "-V" | "--version" => Some(format!("reirin-desktop {}", env!("CARGO_PKG_VERSION"))),
        _ => None,
    })
}
/// Whether a windowed run has no display server to reach; Rune panics there instead of
/// reporting it. Headless renders need none.
#[cfg(target_os = "linux")]
fn display_missing(
    wayland: Option<&std::ffi::OsStr>,
    x11: Option<&std::ffi::OsStr>,
    headless: bool,
) -> bool {
    !headless
        && [wayland, x11]
            .iter()
            .all(|v| v.is_none_or(|v| v.is_empty()))
}
/// Creates `path` and its missing parents private to the user (0700 on unix). An existing
/// directory keeps its mode.
pub(crate) fn private_dir(path: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

fn option(args: &[String], name: &str) -> Option<String> {
    args.windows(2)
        .find(|pair| pair[0] == name)
        .map(|pair| pair[1].clone())
}
fn initial() -> State {
    let args = rune::extra_args();
    let mut state = State::default();
    state.active = option(args, "--session");
    if args.iter().any(|arg| arg == "--demo") {
        if !rune::tooling::is_headless() {
            eprintln!("--demo is restricted to headless rendering");
            std::process::exit(2);
        }
        let view = option(args, "--demo-view").unwrap_or_else(|| "transcript".into());
        let locale = option(args, "--locale").unwrap_or_else(|| "en".into());
        let dark = option(args, "--appearance").is_some_and(|mode| mode == "dark");
        if let Err(error) = fixtures::load(&mut state, &view, &locale, dark) {
            eprintln!("{error}");
            std::process::exit(2);
        }
    }
    state.prepare_fields();
    state
}
fn desktop_lock() -> std::io::Result<Option<File>> {
    let file = open_lock(&LocalSettings::path().with_file_name("tray.lock"))?;
    match file.try_lock_exclusive() {
        Ok(()) => Ok(Some(file)),
        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => Ok(None),
        Err(error) => Err(error),
    }
}
/// Opens (creating 0600 on unix, in a private directory) the single-instance lock file.
fn open_lock(path: &Path) -> std::io::Result<File> {
    if let Some(parent) = path.parent() {
        private_dir(parent)?;
    }
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}
/// Appends one panic report to `path`, private to the user like the tray lock.
fn append_panic(path: &Path, report: &str) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        private_dir(parent)?;
    }
    let mut options = OpenOptions::new();
    options.append(true).create(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)?.write_all(report.as_bytes())
}
/// A panic exits with code 101 and leaves no OS crash report, and a GUI launch discards
/// stderr: keep the message and a backtrace in `~/.reirin/desktop/panic.log`.
fn log_panics() {
    let path = LocalSettings::path().with_file_name("panic.log");
    let default = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let at = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs());
        let report = format!(
            "--- unix {at} reirin-desktop {}\n{info}\n{}\n",
            env!("CARGO_PKG_VERSION"),
            std::backtrace::Backtrace::force_capture()
        );
        let _ = append_panic(&path, &report);
        default(info);
    }));
}
/// Whether closing the last window may hide to a tray the user can see. An unreachable
/// session bus counts as no host.
fn hides_to_tray(host: Result<bool, reirin_platform::PlatformError>) -> bool {
    host.unwrap_or_else(|error| {
        eprintln!("desktop tray: {error}");
        false
    })
}
#[cfg(not(target_os = "macos"))]
fn icon() -> TrayIcon {
    let mut pixels = vec![0; 20 * 20 * 4];
    // Monochrome initial, authored as a bitmap for both native tray backends.
    let glyph = [
        0b11110u8, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001,
    ];
    for y in 0..20 {
        for x in 0..20 {
            let letter = (5..15).contains(&x)
                && (3..17).contains(&y)
                && (glyph[(y - 3) / 2] & (1 << (4 - (x - 5) / 2))) != 0;
            let rgba = if letter {
                [244, 239, 230, 255]
            } else {
                [193, 95, 60, 255]
            };
            pixels[(y * 20 + x) * 4..(y * 20 + x + 1) * 4].copy_from_slice(&rgba);
        }
    }
    TrayIcon::rgba(20, 20, pixels)
}
fn main() {
    if let Some(text) = early_output(&std::env::args().collect::<Vec<_>>()) {
        println!("{text}");
        return;
    }
    if rune::extra_args().iter().any(|arg| arg == "--demo-list") {
        match fixtures::views() {
            Ok(views) => {
                for view in views {
                    println!("{view}");
                }
            }
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(2);
            }
        }
        return;
    }
    #[cfg(target_os = "linux")]
    if display_missing(
        std::env::var_os("WAYLAND_DISPLAY").as_deref(),
        std::env::var_os("DISPLAY").as_deref(),
        rune::tooling::is_headless(),
    ) {
        eprintln!("reirin-desktop: no display (set DISPLAY or WAYLAND_DISPLAY)");
        std::process::exit(1);
    }
    log_panics();
    rune::set_app_id("dev.reirin.desktop");
    let settings = LocalSettings::load();
    let spec = AppSpec {
        fonts: theme::fonts(),
        families: theme::families(),
        setup: Some(app::setup),
        poll: Some(app::poll),
        on_key: Some(app::on_key),
        // Below 800 points both side panes become drawers (views/shell.rs).
        min_size: Some((640.0, 600.0)),
        ..AppSpec::new(
            "Reirin",
            (settings.width, settings.height),
            initial,
            views::view,
        )
    };
    let mut desktop = rune::App::new(spec).standard_menus().on_close(|state, tx| {
        state.full_access_pause();
        state.wayland_drop.take();
        state.settings.sidebar_width = state.sidebar.width();
        if let Err(error) = state.settings.save() {
            state.error = Some(error.to_string());
        }
        // With no attached session there is no draft to keep (a null session id is an error).
        state.flush_draft();
        // Rune's Linux tray registers even where no shell shows it; hiding there would leave
        // a running app with no way back but the summon shortcut.
        if state.tray.is_some() && !hides_to_tray(reirin_platform::tray_host_available()) {
            tx.quit();
        }
    });
    let handle = desktop.handle();
    let warning_frames = handle.clone();
    let warning_visibility = handle.clone();
    // Both native callbacks run on Rune's UI thread. Queue a state update only when
    // visibility changes, not once per rendered or occluded frame.
    let warning_presented = std::rc::Rc::new(std::cell::Cell::new(false));
    let warning_skipped = warning_presented.clone();
    desktop = desktop
        .on_frame_drawn(move |runtime| {
            let warning_drawn = runtime.state.full_access_warning_visible()
                && runtime.find("full-access-warning").is_some();
            if warning_presented.replace(warning_drawn) != warning_drawn
                || (warning_drawn && runtime.state.full_access_needs_visible_frame())
            {
                warning_frames
                    .update_if(move |state, tx| state.full_access_frame_drawn(warning_drawn, tx));
            }
        })
        .on_frame_encoded(move |frame| {
            if matches!(frame.outcome(), rune::FrameOutcome::Skipped)
                && warning_skipped.replace(false)
            {
                warning_visibility.update_if(|state, _| state.full_access_pause());
            }
        });
    let window_events = handle.clone();
    desktop = desktop.on_window(move |window| {
        let window = window.clone();
        let events = window_events.clone();
        window_events.update(move |state, tx| {
            state.window = Some(window.clone());
            if cfg!(target_os = "linux") {
                // SAFETY: installation and polling stay on Rune's UI thread. Every close/quit
                // path drops the guard before Rune destroys its window/display connection.
                let attached = unsafe {
                    platform::attach_file_drop(&window, move |event| {
                        events.update(move |state, tx| match event {
                            reirin_platform::FileDropEvent::Dropped { paths, .. } => {
                                state.dispatch(Action::Upload(paths), tx)
                            }
                            reirin_platform::FileDropEvent::Error(error) => {
                                state.error = Some(error.to_string())
                            }
                            _ => (),
                        });
                    })
                };
                match attached {
                    Ok(Some(guard)) => {
                        state.wayland_drop = Some(guard);
                        tx.wake_after(std::time::Duration::from_millis(16));
                    }
                    Ok(None) => (),
                    Err(error) => state.error = Some(error.to_string()),
                }
            }
        });
    });
    let headless = rune::tooling::is_headless();
    let tray_lock = if headless {
        None
    } else {
        match desktop_lock() {
            Ok(lock) => lock,
            Err(error) => {
                eprintln!("desktop tray: {error}");
                None
            }
        }
    };
    #[cfg(not(target_os = "macos"))]
    let mut tray: Option<std::sync::Arc<Tray>> = None;
    #[cfg(not(target_os = "macos"))]
    if tray_lock.is_some() {
        let events = handle.clone();
        match Tray::new(
            TraySpec::new("dev.reirin.desktop", "Reirin", icon())
                .tooltip("Reirin")
                .menu(vec![
                    TrayItem::action("show", "Reirin"),
                    TrayItem::action("new", "New window"),
                    TrayItem::Separator,
                    TrayItem::action("quit", "Quit"),
                ]),
            move |event| match event {
                TrayEvent::Activate { token } => {
                    events.activate(token.unwrap_or_default());
                }
                TrayEvent::Menu(id) if id == "show" => events.open(),
                TrayEvent::Menu(id) if id == "new" => {
                    events.update(|state, tx| state.dispatch(Action::NewWindow, tx))
                }
                TrayEvent::Menu(id) if id == "quit" => {
                    events.update(|state, tx| state.dispatch(Action::Command("/quit".into()), tx))
                }
                _ => (),
            },
        ) {
            Ok(value) => {
                let value = std::sync::Arc::new(value);
                tray = Some(value.clone());
                handle.update(move |state, _| {
                    state.tray = Some(value);
                    state.localize_native_menu();
                });
                desktop = desktop.keep_running();
            }
            Err(error) => eprintln!("desktop tray: {error}"),
        }
    }
    #[cfg(target_os = "macos")]
    if tray_lock.is_some() {
        let status_handle = handle.clone();
        desktop = desktop.keep_running().on_ready(move |_| {
            let events = status_handle.clone();
            status_handle.update(move |state, _| {
                if state.status_item.is_some() {
                    return;
                }
                match reirin_platform::StatusItem::new(
                    reirin_platform::StatusItemSpec {
                        title: "R".into(),
                        tooltip: "Reirin".into(),
                        menu: Vec::new(),
                    },
                    move |event| match event {
                        reirin_platform::StatusEvent::Activate => events.open(),
                        reirin_platform::StatusEvent::Menu(id) if id == "show" => events.open(),
                        reirin_platform::StatusEvent::Menu(id) if id == "new" => {
                            events.update(|state, tx| state.dispatch(Action::NewWindow, tx))
                        }
                        reirin_platform::StatusEvent::Menu(id) if id == "quit" => {
                            events.update(|state, tx| {
                                state.dispatch(Action::Command("/quit".into()), tx)
                            })
                        }
                        _ => (),
                    },
                ) {
                    Ok(status) => {
                        state.status_item = Some(status);
                        state.localize_native_menu();
                    }
                    Err(error) => state.error = Some(error.to_string()),
                }
            });
        });
    }
    if !headless && tray_lock.is_some() {
        let summon_handle = handle.clone();
        handle.update(move |state, tx| {
            state.app_handle = Some(summon_handle);
            state.dispatch(Action::RebindShortcut, tx);
        });
    }
    #[cfg(not(target_os = "macos"))]
    let _retained = (tray_lock, tray);
    #[cfg(target_os = "macos")]
    let _retained = tray_lock;
    desktop.run();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn closing_hides_to_the_tray_only_with_a_visible_host() {
        assert!(hides_to_tray(Ok(true)));
        assert!(!hides_to_tray(Ok(false)));
        assert!(!hides_to_tray(Err(
            reirin_platform::PlatformError::Backend {
                feature: "tray host",
                message: "no session bus".into(),
            }
        )));
    }

    #[test]
    fn help_and_version_print_product_text_before_rune_parses() {
        let args = |list: &[&str]| list.iter().map(|a| a.to_string()).collect::<Vec<_>>();
        for flag in ["--help", "-h"] {
            let text = early_output(&args(&["reirin-desktop", flag])).unwrap();
            assert!(text.starts_with("usage: reirin-desktop [--session ID] [--machine ID]"));
            assert!(text.contains("--demo-list") && text.contains("--version"));
            assert!(!text.contains("--playground"));
        }
        for flag in ["--version", "-V"] {
            assert_eq!(
                early_output(&args(&["reirin-desktop", "--session", "s", flag])).unwrap(),
                format!("reirin-desktop {}", env!("CARGO_PKG_VERSION"))
            );
        }
        assert_eq!(early_output(&args(&["--help"])), None);
        assert_eq!(
            early_output(&args(&["reirin-desktop", "--session", "s"])),
            None
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_windowed_run_without_a_display_is_reported() {
        let some = |v: &'static str| Some(std::ffi::OsStr::new(v));
        assert!(display_missing(None, None, false));
        assert!(display_missing(some(""), None, false));
        assert!(!display_missing(None, None, true));
        assert!(!display_missing(some("wayland-0"), None, false));
        assert!(!display_missing(None, some(":0"), false));
    }

    #[cfg(unix)]
    #[test]
    fn desktop_state_directory_and_tray_lock_are_private() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("reirin-desktop-lock-{}", std::process::id()));
        let lock = root.join(".reirin/desktop/tray.lock");
        open_lock(&lock).unwrap();
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&root.join(".reirin")), 0o700);
        assert_eq!(mode(lock.parent().unwrap()), 0o700);
        assert_eq!(mode(&lock), 0o600);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn panic_reports_append_to_a_private_log() {
        use std::os::unix::fs::PermissionsExt;
        let root =
            std::env::temp_dir().join(format!("reirin-desktop-panic-{}", std::process::id()));
        let log = root.join(".reirin/desktop/panic.log");
        append_panic(&log, "first\n").unwrap();
        append_panic(&log, "second\n").unwrap();
        assert_eq!(std::fs::read_to_string(&log).unwrap(), "first\nsecond\n");
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(log.parent().unwrap()), 0o700);
        assert_eq!(mode(&log), 0o600);
        std::fs::remove_dir_all(root).unwrap();
    }
}
