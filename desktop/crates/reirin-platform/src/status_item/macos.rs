use crate::{PlatformError, StatusEvent, StatusItemSpec, StatusMenuItem};
use objc2::{
    DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send, rc::Retained, sel,
};
use objc2_app_kit::{NSMenu, NSMenuItem, NSStatusBar, NSStatusItem};
use objc2_foundation::{NSObject, NSObjectProtocol, NSString};
use std::{cell::RefCell, rc::Rc};

struct TargetIvars {
    ids: RefCell<Vec<String>>,
    callback: Rc<dyn Fn(StatusEvent)>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements. This target is main-thread-only and
    // the status-item guard retains it for as long as AppKit's weak action targets use it.
    #[unsafe(super = NSObject)]
    #[thread_kind = MainThreadOnly]
    #[ivars = TargetIvars]
    struct ReirinStatusTarget;

    unsafe impl NSObjectProtocol for ReirinStatusTarget {}

    impl ReirinStatusTarget {
        #[unsafe(method(activate:))]
        fn activate(&self, _: &NSObject) {
            (self.ivars().callback)(StatusEvent::Activate);
        }

        #[unsafe(method(selectItem:))]
        fn select_item(&self, item: &NSMenuItem) {
            let id = usize::try_from(item.tag()).ok()
                .and_then(|index| self.ivars().ids.borrow().get(index).cloned());
            if let Some(id) = id { (self.ivars().callback)(StatusEvent::Menu(id)); }
        }
    }
);

pub(super) struct Native {
    item: Retained<NSStatusItem>,
    target: Retained<ReirinStatusTarget>,
}

impl Native {
    pub(super) fn new(
        spec: StatusItemSpec,
        callback: impl Fn(StatusEvent) + 'static,
    ) -> Result<Self, PlatformError> {
        let mtm = MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
        let allocated = ReirinStatusTarget::alloc(mtm).set_ivars(TargetIvars {
            ids: RefCell::new(Vec::new()),
            callback: Rc::new(callback),
        });
        // SAFETY: NSObject init initializes the declared NSObject subclass.
        let target: Retained<ReirinStatusTarget> = unsafe { msg_send![super(allocated), init] };
        let item = NSStatusBar::systemStatusBar().statusItemWithLength(-1.0);
        let mut native = Self { item, target };
        let button = native.item.button(mtm).ok_or_else(|| {
            PlatformError::backend("macOS status item", "AppKit did not create a status button")
        })?;
        button.setTitle(&NSString::from_str(&spec.title));
        // SAFETY: the retained target implements this selector with AppKit's action signature.
        unsafe {
            button.setTarget(Some(&native.target));
            button.setAction(Some(sel!(activate:)));
        }
        native.set_tooltip(&spec.tooltip)?;
        native.set_menu(spec.menu)?;
        Ok(native)
    }

    pub(super) fn set_menu(&mut self, items: Vec<StatusMenuItem>) -> Result<(), PlatformError> {
        let mtm = MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
        if items.is_empty() {
            self.item.setMenu(None);
            self.target.ivars().ids.borrow_mut().clear();
            return Ok(());
        }
        let menu = NSMenu::new(mtm);
        menu.setAutoenablesItems(false);
        let mut ids = Vec::new();
        for entry in items {
            let item = match entry {
                StatusMenuItem::Separator => NSMenuItem::separatorItem(mtm),
                StatusMenuItem::Action { id, label, enabled } => {
                    let tag = isize::try_from(ids.len())
                        .map_err(|e| PlatformError::backend("macOS status menu", e))?;
                    // SAFETY: selectItem: is implemented above, and the target outlives menu items.
                    let item = unsafe {
                        NSMenuItem::initWithTitle_action_keyEquivalent(
                            NSMenuItem::alloc(mtm),
                            &NSString::from_str(&label),
                            Some(sel!(selectItem:)),
                            &NSString::new(),
                        )
                    };
                    item.setTag(tag);
                    item.setEnabled(enabled);
                    unsafe {
                        item.setTarget(Some(&self.target));
                    }
                    ids.push(id);
                    item
                }
            };
            menu.addItem(&item);
        }
        *self.target.ivars().ids.borrow_mut() = ids;
        self.item.setMenu(Some(&menu));
        Ok(())
    }

    pub(super) fn set_tooltip(&self, tooltip: &str) -> Result<(), PlatformError> {
        let mtm = MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
        let button = self.item.button(mtm).ok_or_else(|| {
            PlatformError::backend("macOS status item", "status button disappeared")
        })?;
        button.setToolTip(Some(&NSString::from_str(tooltip)));
        Ok(())
    }
}

impl Drop for Native {
    fn drop(&mut self) {
        // Native is !Send (MainThreadOnly objects), so this is the creation/event-loop thread.
        self.item.setMenu(None);
        NSStatusBar::systemStatusBar().removeStatusItem(&self.item);
    }
}
