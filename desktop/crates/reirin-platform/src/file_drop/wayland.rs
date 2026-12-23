use crate::{
    DragCallback, DragOutcome, FileDragPayload, FileDropEvent, PlatformError, RawWindowHandle,
    parse_uri_list,
};
use std::{
    collections::HashMap,
    io::{Read, Write},
    os::fd::AsFd,
    os::unix::net::UnixStream,
    sync::{
        Arc,
        atomic::{AtomicU8, Ordering},
    },
    time::Duration,
};
use wayland_backend::client::{Backend, ObjectId};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum, delegate_noop,
    event_created_child,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{
        wl_data_device::{self, WlDataDevice},
        wl_data_device_manager::{DndAction, WlDataDeviceManager},
        wl_data_offer::{self, WlDataOffer},
        wl_data_source::{self, WlDataSource},
        wl_pointer::{self, WlPointer},
        wl_registry::WlRegistry,
        wl_seat::{self, WlSeat},
        wl_surface::WlSurface,
    },
};

type Callback = Arc<dyn Fn(FileDropEvent) + Send + Sync>;
const MAX_URI_LIST: u64 = 1024 * 1024;

struct Offer {
    proxy: WlDataOffer,
    uri_list: bool,
    copy: bool,
}
struct Transfer {
    offer: WlDataOffer,
    result: Arc<AtomicU8>,
}
struct InputSeat {
    seat: WlSeat,
    device: WlDataDevice,
    pointer: Option<WlPointer>,
    focused: bool,
    button_serial: Option<u32>,
}

struct Outgoing {
    source: WlDataSource,
    seat: u32,
    bytes: Arc<[u8]>,
    action: DndAction,
    transfer: Arc<AtomicU8>,
    callback: DragCallback,
}

struct State {
    target: u32,
    offers: HashMap<u32, Offer>,
    current: Option<u32>,
    position: (f64, f64),
    transfers: Vec<Transfer>,
    inputs: HashMap<u32, InputSeat>,
    pressed_seat: Option<u32>,
    outgoing: Option<Outgoing>,
    callback: Callback,
}

pub(super) struct Native {
    // The caller retains the foreign surface/display until this guard is dropped. All proxies
    // and this private queue remain on the native event thread; this backend never disconnects.
    state: State,
    surface: WlSurface,
    manager: WlDataDeviceManager,
    queue: EventQueue<State>,
    thread: std::thread::ThreadId,
}

impl Native {
    pub(super) unsafe fn new(
        window: RawWindowHandle,
        callback: Callback,
    ) -> Result<Self, PlatformError> {
        let RawWindowHandle::Wayland(handle) = window else {
            return Err(PlatformError::unsupported(
                "Wayland file transfer",
                "window is not a native Wayland surface",
            ));
        };
        // Resolve the public Wayland 1.23 API; never inspect private wl_proxy memory or open
        // another display, which could not observe this client's pointer grab serial.
        let library =
            unsafe { libloading::Library::new("libwayland-client.so.0") }.map_err(error)?;
        let display_fn: libloading::Symbol<
            '_,
            unsafe extern "C" fn(*mut std::ffi::c_void) -> *mut std::ffi::c_void,
        > = unsafe { library.get(b"wl_proxy_get_display\0") }.map_err(|_| {
            PlatformError::unsupported(
                "Wayland file transfer",
                "libwayland-client 1.23+ with wl_proxy_get_display is required",
            )
        })?;
        let display = unsafe { display_fn(handle.surface.as_ptr()) };
        if display.is_null() {
            return Err(PlatformError::backend(
                "Wayland file transfer",
                "surface has no display",
            ));
        }
        // SAFETY: the caller guarantees the surface and display outlive this entire guard.
        let connection =
            Connection::from_backend(unsafe { Backend::from_foreign_display(display.cast()) });
        let id =
            unsafe { ObjectId::from_ptr(WlSurface::interface(), handle.surface.as_ptr().cast()) }
                .map_err(error)?;
        let surface = WlSurface::from_id(&connection, id).map_err(error)?;
        let (globals, mut queue) = registry_queue_init::<State>(&connection).map_err(error)?;
        let qh = queue.handle();
        let manager: WlDataDeviceManager = globals.bind(&qh, 1..=3, ()).map_err(error)?;
        let mut inputs = HashMap::new();
        globals.contents().with_list(|list| {
            for global in list.iter().filter(|global| global.interface == "wl_seat") {
                let seat: WlSeat =
                    globals
                        .registry()
                        .bind(global.name, global.version.min(5), &qh, global.name);
                let device = manager.get_data_device(&seat, &qh, global.name);
                inputs.insert(
                    global.name,
                    InputSeat {
                        seat,
                        device,
                        pointer: None,
                        focused: false,
                        button_serial: None,
                    },
                );
            }
        });
        if inputs.is_empty() {
            return Err(PlatformError::unsupported(
                "Wayland file transfer",
                "compositor advertises no input seat",
            ));
        }
        let mut state = State {
            target: surface.id().protocol_id(),
            offers: HashMap::new(),
            current: None,
            position: (0.0, 0.0),
            transfers: Vec::new(),
            inputs,
            pressed_seat: None,
            outgoing: None,
            callback,
        };
        queue.roundtrip(&mut state).map_err(error)?;
        Ok(Self {
            state,
            surface,
            manager,
            queue,
            thread: std::thread::current().id(),
        })
    }

    pub(super) fn dispatch_pending(&mut self) -> Result<usize, PlatformError> {
        if self.thread != std::thread::current().id() {
            return Err(PlatformError::WrongThread);
        }
        let count = self
            .queue
            .dispatch_pending(&mut self.state)
            .map_err(error)?;
        self.state
            .transfers
            .retain(|transfer| match transfer.result.load(Ordering::Acquire) {
                0 => true,
                result => {
                    if result == 1 && transfer.offer.version() >= 3 {
                        transfer.offer.finish();
                    }
                    transfer.offer.destroy();
                    false
                }
            });
        self.queue.flush().map_err(error)?;
        Ok(count)
    }

    pub(super) fn start_file_drag(
        &mut self,
        paths: &[std::path::PathBuf],
        callback: DragCallback,
    ) -> Result<(), PlatformError> {
        self.dispatch_pending()?;
        if self.state.outgoing.is_some() {
            return Err(PlatformError::InvalidInput(
                "a Wayland drag is already active".into(),
            ));
        }
        if self.manager.version() < 3 {
            return Err(PlatformError::unsupported(
                "Wayland file drag",
                "wl_data_device_manager version 3 is required for drag completion",
            ));
        }
        let payload = FileDragPayload::new(paths)?;
        let bytes: Arc<[u8]> = payload.uri_list()?.into_bytes().into();
        let seat_id = self.state.pressed_seat.ok_or_else(|| {
            PlatformError::InvalidInput(
                "no primary-button grab was observed for this surface".into(),
            )
        })?;
        let input = self
            .state
            .inputs
            .get_mut(&seat_id)
            .filter(|input| input.focused)
            .ok_or_else(|| {
                PlatformError::InvalidInput(
                    "the initiating pointer no longer focuses this surface".into(),
                )
            })?;
        let serial = input.button_serial.take().ok_or_else(|| {
            PlatformError::InvalidInput(
                "primary-button grab was released or already consumed".into(),
            )
        })?;
        let source = self.manager.create_data_source(&self.queue.handle(), ());
        source.offer("text/uri-list".into());
        source.set_actions(DndAction::Copy);
        input
            .device
            .start_drag(Some(&source), &self.surface, None, serial);
        self.state.pressed_seat = None;
        self.state.outgoing = Some(Outgoing {
            source,
            seat: seat_id,
            bytes,
            action: DndAction::None,
            transfer: Arc::new(AtomicU8::new(0)),
            callback,
        });
        if let Err(error) = self.queue.flush() {
            if let Some(outgoing) = self.state.outgoing.take() {
                outgoing.source.destroy();
            }
            return Err(PlatformError::backend("Wayland file drag", error));
        }
        Ok(())
    }
}

impl State {
    fn end_drag(&mut self, outcome: DragOutcome) {
        if let Some(outgoing) = self.outgoing.take() {
            outgoing.source.destroy();
            (outgoing.callback)(outcome);
        }
    }

    fn release_current(&mut self) {
        if let Some(id) = self.current.take()
            && let Some(offer) = self.offers.remove(&id)
        {
            offer.proxy.destroy();
        }
    }

    fn receive_drop(&mut self) -> Result<(), PlatformError> {
        let Some(id) = self.current.take() else {
            return Ok(());
        };
        let Some(offer) = self.offers.remove(&id) else {
            return Ok(());
        };
        if !offer.uri_list || !offer.copy {
            offer.proxy.destroy();
            return Err(PlatformError::unsupported(
                "Wayland file drop",
                "source did not offer local files with copy action",
            ));
        }
        let (reader, writer) = match UnixStream::pair() {
            Ok(pair) => pair,
            Err(e) => {
                offer.proxy.destroy();
                return Err(error(e));
            }
        };
        if let Err(e) = reader.set_read_timeout(Some(Duration::from_secs(30))) {
            offer.proxy.destroy();
            return Err(error(e));
        }
        let result = Arc::new(AtomicU8::new(0));
        let complete = result.clone();
        let callback = self.callback.clone();
        let position = self.position;
        offer.proxy.receive("text/uri-list".into(), writer.as_fd());
        drop(writer);
        let spawned = std::thread::Builder::new()
            .name("reirin-file-drop".into())
            .spawn(move || {
                let mut bytes = Vec::new();
                let received = reader
                    .take(MAX_URI_LIST + 1)
                    .read_to_end(&mut bytes)
                    .map_err(error)
                    .and_then(|_| {
                        if bytes.len() as u64 > MAX_URI_LIST {
                            Err(PlatformError::InvalidInput(
                                "dropped URI list exceeds 1 MiB".into(),
                            ))
                        } else {
                            parse_uri_list(&bytes)
                        }
                    });
                match received {
                    Ok(paths) => {
                        if complete
                            .compare_exchange(0, 1, Ordering::AcqRel, Ordering::Acquire)
                            .is_ok()
                        {
                            callback(FileDropEvent::Dropped { paths, position });
                        }
                    }
                    Err(error) => {
                        if complete
                            .compare_exchange(0, 2, Ordering::AcqRel, Ordering::Acquire)
                            .is_ok()
                        {
                            callback(FileDropEvent::Error(error));
                        }
                    }
                }
            });
        if let Err(e) = spawned {
            offer.proxy.destroy();
            return Err(error(e));
        }
        self.transfers.push(Transfer {
            offer: offer.proxy,
            result,
        });
        Ok(())
    }
}

impl Dispatch<WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &WlRegistry,
        _: <WlRegistry as Proxy>::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}
impl Dispatch<WlSeat, u32> for State {
    fn event(
        state: &mut Self,
        _: &WlSeat,
        event: wl_seat::Event,
        seat_id: &u32,
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Capabilities {
            capabilities: WEnum::Value(capabilities),
        } = event
        {
            let Some(input) = state.inputs.get_mut(seat_id) else {
                return;
            };
            if capabilities.contains(wl_seat::Capability::Pointer) {
                if input.pointer.is_none() {
                    input.pointer = Some(input.seat.get_pointer(qh, *seat_id));
                }
            } else {
                if let Some(pointer) = input.pointer.take()
                    && pointer.version() >= 3
                {
                    pointer.release();
                }
                input.focused = false;
                input.button_serial = None;
                if state.pressed_seat == Some(*seat_id) {
                    state.pressed_seat = None;
                }
                if state
                    .outgoing
                    .as_ref()
                    .is_some_and(|drag| drag.seat == *seat_id)
                {
                    state.end_drag(DragOutcome::Cancelled);
                }
            }
        }
    }
}

impl Dispatch<WlPointer, u32> for State {
    fn event(
        state: &mut Self,
        _: &WlPointer,
        event: wl_pointer::Event,
        seat_id: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(input) = state.inputs.get_mut(seat_id) else {
            return;
        };
        match event {
            wl_pointer::Event::Enter { surface, .. } => {
                input.focused = surface.id().protocol_id() == state.target;
                input.button_serial = None;
            }
            wl_pointer::Event::Leave { .. } => {
                input.focused = false;
                input.button_serial = None;
                if state.pressed_seat == Some(*seat_id) {
                    state.pressed_seat = None;
                }
            }
            wl_pointer::Event::Button {
                serial,
                button: 0x110,
                state: WEnum::Value(wl_pointer::ButtonState::Pressed),
                ..
            } if input.focused => {
                // Only a compositor-delivered primary-button press establishes a grab.
                // Serial zero is valid after protocol wraparound and is never invented.
                input.button_serial = Some(serial);
                state.pressed_seat = Some(*seat_id);
            }
            wl_pointer::Event::Button {
                button: 0x110,
                state: WEnum::Value(wl_pointer::ButtonState::Released),
                ..
            } => {
                input.button_serial = None;
                if state.pressed_seat == Some(*seat_id) {
                    state.pressed_seat = None;
                }
            }
            _ => {}
        }
    }
}

impl Dispatch<WlDataSource, ()> for State {
    fn event(
        state: &mut Self,
        source: &WlDataSource,
        event: wl_data_source::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(outgoing) = state
            .outgoing
            .as_ref()
            .filter(|drag| drag.source.id() == source.id())
        else {
            return;
        };
        match event {
            wl_data_source::Event::Send { mime_type, fd } => {
                let transfer = outgoing.transfer.clone();
                if mime_type != "text/uri-list" {
                    transfer.store(2, Ordering::Release);
                    drop(fd);
                    (state.callback)(FileDropEvent::Error(PlatformError::InvalidInput(
                        "Wayland target requested an unoffered MIME type".into(),
                    )));
                    return;
                }
                let bytes = outgoing.bytes.clone();
                let callback = state.callback.clone();
                let spawned = std::thread::Builder::new()
                    .name("reirin-drag-source".into())
                    .spawn(move || {
                        let mut file = std::fs::File::from(fd);
                        match file.write_all(&bytes) {
                            Ok(()) => {
                                let _ = transfer.compare_exchange(
                                    0,
                                    1,
                                    Ordering::AcqRel,
                                    Ordering::Acquire,
                                );
                            }
                            Err(error) => {
                                transfer.store(2, Ordering::Release);
                                callback(FileDropEvent::Error(PlatformError::backend(
                                    "Wayland drag source transfer",
                                    error,
                                )));
                            }
                        }
                    });
                if let Err(error) = spawned {
                    (state.callback)(FileDropEvent::Error(PlatformError::backend(
                        "Wayland drag source worker",
                        error,
                    )));
                    state.end_drag(DragOutcome::Cancelled);
                }
            }
            wl_data_source::Event::Action { dnd_action } => {
                if let Some(outgoing) = state.outgoing.as_mut() {
                    outgoing.action = match dnd_action {
                        WEnum::Value(action) => action,
                        WEnum::Unknown(_) => DndAction::None,
                    };
                }
            }
            wl_data_source::Event::DndFinished => {
                let copied = outgoing.action == DndAction::Copy
                    && outgoing.transfer.load(Ordering::Acquire) == 1;
                state.end_drag(if copied {
                    DragOutcome::Copied
                } else {
                    DragOutcome::Cancelled
                });
            }
            wl_data_source::Event::Cancelled => state.end_drag(DragOutcome::Cancelled),
            _ => {}
        }
    }
}
delegate_noop!(State: ignore WlDataDeviceManager);

impl Dispatch<WlDataOffer, ()> for State {
    fn event(
        state: &mut Self,
        proxy: &WlDataOffer,
        event: wl_data_offer::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let Some(offer) = state.offers.get_mut(&proxy.id().protocol_id()) {
            match event {
                wl_data_offer::Event::Offer { mime_type } if mime_type == "text/uri-list" => {
                    offer.uri_list = true
                }
                wl_data_offer::Event::Action { dnd_action } => {
                    offer.copy = dnd_action == wayland_client::WEnum::Value(DndAction::Copy)
                }
                _ => {}
            }
        }
    }
}

impl Dispatch<WlDataDevice, u32> for State {
    event_created_child!(State, WlDataDevice, [0 => (WlDataOffer, ())]);

    fn event(
        state: &mut Self,
        _: &WlDataDevice,
        event: wl_data_device::Event,
        _: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_data_device::Event::DataOffer { id } => {
                state.offers.insert(
                    id.id().protocol_id(),
                    Offer {
                        copy: id.version() < 3,
                        proxy: id,
                        uri_list: false,
                    },
                );
            }
            wl_data_device::Event::Enter {
                serial,
                surface,
                x,
                y,
                id,
            } => {
                state.release_current();
                if surface.id().protocol_id() != state.target {
                    if let Some(proxy) = id
                        && let Some(offer) = state.offers.remove(&proxy.id().protocol_id())
                    {
                        offer.proxy.destroy();
                    }
                    return;
                }
                state.position = (x, y);
                if let Some(proxy) = id {
                    let key = proxy.id().protocol_id();
                    let accepted = state.offers.get(&key).is_some_and(|offer| offer.uri_list);
                    proxy.accept(serial, accepted.then(|| "text/uri-list".into()));
                    if accepted {
                        if proxy.version() >= 3 {
                            proxy.set_actions(DndAction::Copy, DndAction::Copy);
                        }
                        state.current = Some(key);
                        (state.callback)(FileDropEvent::Entered {
                            position: state.position,
                        });
                    } else if let Some(offer) = state.offers.remove(&key) {
                        offer.proxy.destroy();
                    }
                }
            }
            wl_data_device::Event::Motion { x, y, .. } if state.current.is_some() => {
                state.position = (x, y);
                (state.callback)(FileDropEvent::Moved {
                    position: state.position,
                });
            }
            wl_data_device::Event::Leave => {
                if state.current.is_some() {
                    state.release_current();
                    (state.callback)(FileDropEvent::Left);
                }
            }
            wl_data_device::Event::Drop => {
                if let Err(error) = state.receive_drop() {
                    (state.callback)(FileDropEvent::Error(error));
                }
            }
            wl_data_device::Event::Selection { id: Some(id) } => {
                if let Some(offer) = state.offers.remove(&id.id().protocol_id()) {
                    offer.proxy.destroy();
                }
            }
            _ => {}
        }
    }
}

impl Drop for Native {
    fn drop(&mut self) {
        self.state.release_current();
        for (_, offer) in self.state.offers.drain() {
            offer.proxy.destroy();
        }
        for transfer in self.state.transfers.drain(..) {
            transfer.result.store(3, Ordering::Release);
            transfer.offer.destroy();
        }
        self.state.end_drag(DragOutcome::Cancelled);
        for (_, input) in self.state.inputs.drain() {
            if let Some(pointer) = input.pointer
                && pointer.version() >= 3
            {
                pointer.release();
            }
            if input.device.version() >= 2 {
                input.device.release();
            }
            if input.seat.version() >= 5 {
                input.seat.release();
            }
        }
        // wl_data_device_manager has no destroy request; dropping its proxy is sufficient.
        let _ = self.queue.flush();
    }
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend("Wayland file drop", error)
}
