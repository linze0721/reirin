use crate::PlatformError;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StatusMenuItem {
    Action {
        id: String,
        label: String,
        enabled: bool,
    },
    Separator,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StatusItemSpec {
    pub title: String,
    pub tooltip: String,
    pub menu: Vec<StatusMenuItem>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StatusEvent {
    /// With a menu, AppKit opens it on primary click. Activate is emitted when no menu is set.
    Activate,
    Menu(String),
}

#[cfg(target_os = "macos")]
#[path = "status_item/macos.rs"]
mod native;

/// macOS NSStatusItem, owned by Rune's event-loop thread. Linux/Windows use rune::Tray;
/// returning Unsupported here prevents accidentally starting two independent trays.
pub struct StatusItem {
    #[cfg(target_os = "macos")]
    native: native::Native,
}

impl StatusItem {
    pub fn new(
        spec: StatusItemSpec,
        on_event: impl Fn(StatusEvent) + 'static,
    ) -> Result<Self, PlatformError> {
        #[cfg(target_os = "macos")]
        {
            native::Native::new(spec, on_event).map(|native| Self { native })
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (spec, on_event);
            Err(PlatformError::unsupported(
                "status item",
                "use Rune Tray on Linux and Windows",
            ))
        }
    }

    pub fn set_menu(&mut self, menu: Vec<StatusMenuItem>) -> Result<(), PlatformError> {
        #[cfg(target_os = "macos")]
        {
            self.native.set_menu(menu)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = menu;
            Err(PlatformError::unsupported("status item", "use Rune Tray"))
        }
    }

    pub fn set_tooltip(&self, tooltip: &str) -> Result<(), PlatformError> {
        #[cfg(target_os = "macos")]
        {
            self.native.set_tooltip(tooltip)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = tooltip;
            Err(PlatformError::unsupported("status item", "use Rune Tray"))
        }
    }
}
