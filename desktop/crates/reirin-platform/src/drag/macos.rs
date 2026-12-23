use crate::{DragCallback, DragOutcome, FileDragPayload, PlatformError, RawWindowHandle};
use objc2::{
    AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send,
    rc::Retained, runtime::ProtocolObject, sel,
};
use objc2_app_kit::{
    NSApplication, NSDragOperation, NSDraggingContext, NSDraggingFormation, NSDraggingItem,
    NSDraggingSession, NSDraggingSource, NSEvent, NSEventType, NSPasteboardType, NSView, NSWindow,
    NSWorkspace,
};
use objc2_foundation::{
    NSArray, NSObject, NSObjectProtocol, NSPoint, NSRect, NSSize, NSString, NSURL,
};
use std::cell::RefCell;

struct ActiveSession {
    _view: Retained<NSView>,
    _session: Option<Retained<NSDraggingSession>>,
    _urls: Vec<Retained<NSURL>>,
    _items: Retained<NSArray<NSDraggingItem>>,
    _uri_list: String,
    muted: (Retained<NSWindow>, Retained<NSArray<NSPasteboardType>>),
}

impl Drop for ActiveSession {
    fn drop(&mut self) {
        // MainThreadOnly source owns this state. Restore exactly the window's native types,
        // not a guessed list, so dropping over our own window cannot report a false copy.
        self.muted.0.registerForDraggedTypes(&self.muted.1);
    }
}

struct SourceIvars {
    active: RefCell<Option<ActiveSession>>,
    callback: RefCell<Option<DragCallback>>,
}

fn report(callback: DragCallback, outcome: DragOutcome) {
    // A Rust panic must not unwind across AppKit's Objective-C callback boundary.
    if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback(outcome))).is_err() {
        std::process::abort();
    }
}

impl Drop for SourceIvars {
    fn drop(&mut self) {
        drop(self.active.get_mut().take());
        if let Some(callback) = self.callback.get_mut().take() {
            report(callback, DragOutcome::Cancelled);
        }
    }
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements; all native objects and state remain
    // main-thread-only, and the retained source owns the async session's complete lifetime.
    #[unsafe(super = NSObject)]
    #[thread_kind = MainThreadOnly]
    #[ivars = SourceIvars]
    struct ReirinFileDragSource;

    unsafe impl NSObjectProtocol for ReirinFileDragSource {}

    unsafe impl NSDraggingSource for ReirinFileDragSource {
        #[unsafe(method(draggingSession:sourceOperationMaskForDraggingContext:))]
        fn operations(&self, _: &NSDraggingSession, context: NSDraggingContext) -> NSDragOperation {
            if context == NSDraggingContext::OutsideApplication {
                NSDragOperation::Copy
            } else {
                NSDragOperation::None
            }
        }

        #[unsafe(method(ignoreModifierKeysForDraggingSession:))]
        fn ignore_modifiers(&self, _: &NSDraggingSession) -> bool {
            true
        }

        #[unsafe(method(draggingSession:endedAtPoint:operation:))]
        fn ended(&self, _: &NSDraggingSession, _: NSPoint, operation: NSDragOperation) {
            let active = self.ivars().active.borrow_mut().take();
            // Release session/view/payload and restore drag-in types before notifying callers.
            drop(active);
            let callback = self.ivars().callback.borrow_mut().take();
            if let Some(callback) = callback {
                report(
                    callback,
                    if operation.contains(NSDragOperation::Copy) {
                        DragOutcome::Copied
                    } else {
                        DragOutcome::Cancelled
                    },
                );
            }
        }
    }
);

thread_local! {
    // AppKit does not document retaining NSDraggingSource. Keep the current delegate alive;
    // ended() releases its large session/payload state, and the next drag replaces the shell.
    static LIVE: RefCell<Option<Retained<ReirinFileDragSource>>> = const { RefCell::new(None) };
}

pub(super) unsafe fn start(
    window: RawWindowHandle,
    payload: &FileDragPayload,
    callback: DragCallback,
) -> Result<(), PlatformError> {
    let mtm = MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
    let RawWindowHandle::AppKit(handle) = window else {
        return Err(PlatformError::unsupported(
            "AppKit file drag",
            "window is not an AppKit NSView",
        ));
    };
    if LIVE.with(|live| {
        live.borrow()
            .as_ref()
            .is_some_and(|source| source.ivars().active.borrow().is_some())
    }) {
        return Err(PlatformError::InvalidInput(
            "an AppKit file drag is already active".into(),
        ));
    }
    // SAFETY: caller supplies a live NSView on its event thread. Retain it before the raw
    // borrow ends; neither it nor its owning window escapes as an unretained pointer.
    let view =
        unsafe { Retained::<NSView>::retain(handle.ns_view.as_ptr().cast()) }.ok_or_else(|| {
            PlatformError::WindowClosed("cannot retain the AppKit source view".into())
        })?;
    let native_window = view
        .window()
        .ok_or_else(|| PlatformError::WindowClosed("drag source view has no window".into()))?;
    let event = NSApplication::sharedApplication(mtm)
        .currentEvent()
        .filter(|event| {
            matches!(
                event.r#type(),
                NSEventType::LeftMouseDown | NSEventType::LeftMouseDragged
            ) && event.windowNumber() == native_window.windowNumber()
                && NSEvent::pressedMouseButtons() & 1 != 0
        })
        .ok_or_else(|| {
            PlatformError::InvalidInput(
                "start AppKit drag from the initiating held primary-button event".into(),
            )
        })?;
    let uri_list = payload.uri_list()?;
    let urls = uri_list
        .lines()
        .map(|uri| {
            NSURL::URLWithString(&NSString::from_str(uri))
                .filter(|url| url.isFileURL())
                .ok_or_else(|| {
                    PlatformError::InvalidInput("AppKit rejected a local file URL".into())
                })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let first_path = urls[0].path().ok_or_else(|| {
        PlatformError::InvalidInput("AppKit file URL has no filesystem path".into())
    })?;
    let icon = NSWorkspace::sharedWorkspace().iconForFile(&first_path);
    icon.setSize(NSSize::new(64.0, 64.0));
    let at = view.convertPoint_fromView(event.locationInWindow(), None);
    let items = urls
        .iter()
        .enumerate()
        .map(|(index, url)| {
            let item = NSDraggingItem::initWithPasteboardWriter(
                NSDraggingItem::alloc(),
                ProtocolObject::from_ref(&**url),
            );
            let offset = index.min(4) as f64 * 3.0;
            let frame = NSRect::new(
                NSPoint::new(at.x - 32.0 + offset, at.y - 32.0 + offset),
                NSSize::new(64.0, 64.0),
            );
            // SAFETY: NSImage is a native supported contents object; item and icon are retained.
            unsafe {
                item.setDraggingFrame_contents(frame, Some(&icon));
            }
            item
        })
        .collect::<Vec<_>>();
    let items = NSArray::from_retained_slice(&items);
    if !native_window.respondsToSelector(sel!(registeredDraggedTypes)) {
        return Err(PlatformError::unsupported(
            "AppKit file drag",
            "source window does not expose its registered drag types",
        ));
    }
    // NSWindow implements this NSView-compatible selector although its generated declaration
    // exposes only register/unregister. Inspect the real types before temporarily muting.
    let types: Retained<NSArray<NSPasteboardType>> =
        unsafe { msg_send![&*native_window, registeredDraggedTypes] };
    native_window.unregisterDraggedTypes();
    let old = LIVE.with(|live| live.take());
    drop(old);
    let allocated = ReirinFileDragSource::alloc(mtm).set_ivars(SourceIvars {
        active: RefCell::new(Some(ActiveSession {
            _view: view.clone(),
            _session: None,
            _urls: urls,
            _items: items.clone(),
            _uri_list: uri_list,
            muted: (native_window, types),
        })),
        callback: RefCell::new(Some(callback)),
    });
    // SAFETY: NSObject init is valid for this declared NSObject subclass.
    let source: Retained<ReirinFileDragSource> = unsafe { msg_send![super(allocated), init] };
    LIVE.with(|live| *live.borrow_mut() = Some(source.clone()));
    let session = view.beginDraggingSessionWithItems_event_source(
        &items,
        &event,
        ProtocolObject::from_ref(&*source),
    );
    session.setAnimatesToStartingPositionsOnCancelOrFail(true);
    session.setDraggingFormation(NSDraggingFormation::None);
    if let Some(active) = source.ivars().active.borrow_mut().as_mut() {
        active._session = Some(session);
    }
    Ok(())
}
