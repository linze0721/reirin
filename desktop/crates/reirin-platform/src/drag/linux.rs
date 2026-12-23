use crate::{DragOutcome, FileDragPayload, PlatformError, RawWindowHandle};
use std::time::{Duration, Instant};
use x11rb::{
    COPY_FROM_PARENT, CURRENT_TIME, NONE,
    connection::{Connection, RequestConnection},
    protocol::{Event, xproto::*},
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

struct Atoms {
    aware: Atom,
    proxy: Atom,
    enter: Atom,
    leave: Atom,
    position: Atom,
    status: Atom,
    drop: Atom,
    finished: Atom,
    selection: Atom,
    copy: Atom,
    actions: Atom,
    uri: Atom,
    targets: Atom,
    timestamp: Atom,
    clock: Atom,
}

impl Atoms {
    fn new(conn: &RustConnection) -> Result<Self, PlatformError> {
        let atom = |name: &[u8]| -> Result<Atom, PlatformError> {
            Ok(conn
                .intern_atom(false, name)
                .map_err(error)?
                .reply()
                .map_err(error)?
                .atom)
        };
        Ok(Self {
            aware: atom(b"XdndAware")?,
            proxy: atom(b"XdndProxy")?,
            enter: atom(b"XdndEnter")?,
            leave: atom(b"XdndLeave")?,
            position: atom(b"XdndPosition")?,
            status: atom(b"XdndStatus")?,
            drop: atom(b"XdndDrop")?,
            finished: atom(b"XdndFinished")?,
            selection: atom(b"XdndSelection")?,
            copy: atom(b"XdndActionCopy")?,
            actions: atom(b"XdndActionList")?,
            uri: atom(b"text/uri-list")?,
            targets: atom(b"TARGETS")?,
            timestamp: atom(b"TIMESTAMP")?,
            clock: atom(b"_REIRIN_DRAG_CLOCK")?,
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Target {
    window: Window,
    receiver: Window,
    version: u32,
}

pub(super) fn start(
    handle: RawWindowHandle,
    payload: &FileDragPayload,
) -> Result<DragOutcome, PlatformError> {
    let origin = match handle {
        RawWindowHandle::Xlib(handle) => u32::try_from(handle.window).map_err(error)?,
        RawWindowHandle::Xcb(handle) => handle.window.get(),
        RawWindowHandle::Wayland(_) => {
            return Err(PlatformError::unsupported(
                "Wayland drag-out",
                "use the attached WaylandFileDrop guard, which owns the real input-button serial",
            ));
        }
        _ => {
            return Err(PlatformError::unsupported(
                "Xdnd file drag",
                "window is not X11",
            ));
        }
    };
    let uri_list = payload.uri_list()?;
    let (conn, screen) = x11rb::connect(None).map_err(error)?;
    // Bound the one-shot selection to an actual X11 request. Oversize lists must not be
    // silently truncated, and an INCR implementation is not needed for ordinary file lists.
    if uri_list.len() + 64 > conn.maximum_request_bytes() {
        return Err(PlatformError::unsupported(
            "Xdnd file drag",
            "URI list exceeds the X server's single-property transfer size",
        ));
    }
    let geometry = conn
        .get_geometry(origin)
        .map_err(error)?
        .reply()
        .map_err(error)?;
    let root = geometry.root;
    if conn.setup().roots.get(screen).is_none() {
        return Err(PlatformError::backend(
            "Xdnd file drag",
            "X11 display has no screen",
        ));
    }
    let first = conn
        .query_pointer(root)
        .map_err(error)?
        .reply()
        .map_err(error)?;
    if !first.mask.contains(KeyButMask::BUTTON1) {
        return Err(PlatformError::InvalidInput(
            "start file drag while the primary pointer button is held".into(),
        ));
    }
    let source = conn.generate_id().map_err(error)?;
    conn.create_window(
        COPY_FROM_PARENT as u8,
        source,
        root,
        0,
        0,
        1,
        1,
        0,
        WindowClass::INPUT_ONLY,
        0,
        &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
    )
    .map_err(error)?
    .check()
    .map_err(error)?;
    // The dedicated connection owns this source window and the selection; every return path
    // closes it, including errors. Rune keeps its normal pointer grab and window connection.
    let atoms = Atoms::new(&conn)?;
    conn.change_property32(PropMode::REPLACE, source, atoms.aware, AtomEnum::ATOM, &[5])
        .map_err(error)?;
    conn.change_property32(
        PropMode::REPLACE,
        source,
        atoms.actions,
        AtomEnum::ATOM,
        &[atoms.copy],
    )
    .map_err(error)?;
    conn.change_property8(
        PropMode::REPLACE,
        source,
        atoms.clock,
        AtomEnum::INTEGER,
        &[0],
    )
    .map_err(error)?;
    conn.flush().map_err(error)?;
    let timestamp = loop {
        if let Event::PropertyNotify(event) = conn.wait_for_event().map_err(error)?
            && event.window == source
            && event.atom == atoms.clock
        {
            break event.time;
        }
    };
    conn.set_selection_owner(source, atoms.selection, timestamp)
        .map_err(error)?
        .check()
        .map_err(error)?;
    if conn
        .get_selection_owner(atoms.selection)
        .map_err(error)?
        .reply()
        .map_err(error)?
        .owner
        != source
    {
        return Err(PlatformError::backend(
            "Xdnd file drag",
            "cannot own the Xdnd selection",
        ));
    }
    let mapping = conn
        .get_keyboard_mapping(
            conn.setup().min_keycode,
            conn.setup().max_keycode - conn.setup().min_keycode + 1,
        )
        .map_err(error)?
        .reply()
        .map_err(error)?;
    let escape = mapping
        .keysyms
        .chunks(usize::from(mapping.keysyms_per_keycode))
        .position(|symbols| symbols.contains(&0xff1b))
        .map(|index| usize::from(conn.setup().min_keycode) + index);
    let mut target: Option<Target> = None;
    let mut accepted = false;
    let mut awaiting_status = None;
    let mut last_position = None;
    let mut released = false;
    let mut dropped_at = None;
    let mut served = false;
    loop {
        while let Some(event) = conn.poll_for_event().map_err(error)? {
            match event {
                Event::ClientMessage(event) if event.window == source => {
                    let data = event.data.as_data32();
                    if let Some(active) = target {
                        if data[0] != active.window {
                            continue;
                        }
                        if event.type_ == atoms.status {
                            accepted = data[1] & 1 != 0 && data[4] == atoms.copy;
                            awaiting_status = None;
                        } else if event.type_ == atoms.finished && dropped_at.is_some() {
                            let copied = if active.version >= 5 {
                                data[1] & 1 != 0 && data[2] == atoms.copy
                            } else {
                                served
                            };
                            return Ok(if copied {
                                DragOutcome::Copied
                            } else {
                                DragOutcome::Cancelled
                            });
                        }
                    }
                }
                Event::SelectionRequest(request) => {
                    let property = if request.property == NONE {
                        request.target
                    } else {
                        request.property
                    };
                    let mut response_property = NONE;
                    if request.selection == atoms.selection {
                        if request.target == atoms.uri {
                            conn.change_property8(
                                PropMode::REPLACE,
                                request.requestor,
                                property,
                                atoms.uri,
                                uri_list.as_bytes(),
                            )
                            .map_err(error)?
                            .check()
                            .map_err(error)?;
                            response_property = property;
                            served = true;
                        } else if request.target == atoms.targets {
                            conn.change_property32(
                                PropMode::REPLACE,
                                request.requestor,
                                property,
                                AtomEnum::ATOM,
                                &[atoms.uri, atoms.targets, atoms.timestamp],
                            )
                            .map_err(error)?
                            .check()
                            .map_err(error)?;
                            response_property = property;
                        } else if request.target == atoms.timestamp {
                            conn.change_property32(
                                PropMode::REPLACE,
                                request.requestor,
                                property,
                                AtomEnum::INTEGER,
                                &[timestamp],
                            )
                            .map_err(error)?
                            .check()
                            .map_err(error)?;
                            response_property = property;
                        }
                    }
                    let notify = SelectionNotifyEvent {
                        response_type: SELECTION_NOTIFY_EVENT,
                        sequence: 0,
                        time: request.time,
                        requestor: request.requestor,
                        selection: request.selection,
                        target: request.target,
                        property: response_property,
                    };
                    conn.send_event(false, request.requestor, EventMask::NO_EVENT, notify)
                        .map_err(error)?;
                }
                Event::SelectionClear(_) => {
                    return Err(PlatformError::backend(
                        "Xdnd file drag",
                        "Xdnd selection ownership was lost",
                    ));
                }
                _ => {}
            }
        }
        if let Some(start) = dropped_at {
            if Instant::now().duration_since(start) > Duration::from_secs(30) {
                return Err(PlatformError::backend(
                    "Xdnd file drag",
                    "drop target did not finish the transfer",
                ));
            }
        } else {
            let pointer = conn
                .query_pointer(root)
                .map_err(error)?
                .reply()
                .map_err(error)?;
            if let Some(code) = escape {
                let keys = conn.query_keymap().map_err(error)?.reply().map_err(error)?;
                if keys.keys[code / 8] & (1 << (code % 8)) != 0 {
                    leave(&conn, &atoms, source, target)?;
                    return Ok(DragOutcome::Cancelled);
                }
            }
            if !pointer.mask.contains(KeyButMask::BUTTON1) {
                released = true;
            }
            if !released {
                let next = find_target(&conn, root, &atoms)?;
                if target != next {
                    leave(&conn, &atoms, source, target)?;
                    target = next;
                    accepted = false;
                    awaiting_status = None;
                    last_position = None;
                    if let Some(target) = target {
                        send(
                            &conn,
                            target,
                            atoms.enter,
                            [source, target.version.min(5) << 24, atoms.uri, 0, 0],
                        )?;
                    }
                }
                if let Some(target) = target {
                    let at = (pointer.root_x, pointer.root_y);
                    if awaiting_status.is_none() && last_position != Some(at) {
                        let packed = (u32::from(at.0 as u16) << 16) | u32::from(at.1 as u16);
                        send(
                            &conn,
                            target,
                            atoms.position,
                            [source, 0, packed, CURRENT_TIME, atoms.copy],
                        )?;
                        awaiting_status = Some(Instant::now());
                        last_position = Some(at);
                    }
                }
            }
            if awaiting_status.is_some_and(|start| start.elapsed() > Duration::from_secs(2)) {
                leave(&conn, &atoms, source, target)?;
                return Err(PlatformError::backend(
                    "Xdnd file drag",
                    "drop target did not acknowledge pointer position",
                ));
            }
            if released && awaiting_status.is_none() {
                if let Some(target) = target.filter(|_| accepted) {
                    send(&conn, target, atoms.drop, [source, 0, CURRENT_TIME, 0, 0])?;
                    dropped_at = Some(Instant::now());
                } else {
                    leave(&conn, &atoms, source, target)?;
                    return Ok(DragOutcome::Cancelled);
                }
            }
        }
        conn.flush().map_err(error)?;
        std::thread::sleep(Duration::from_millis(8));
    }
}

fn find_target(
    conn: &RustConnection,
    root: Window,
    atoms: &Atoms,
) -> Result<Option<Target>, PlatformError> {
    let mut window = root;
    let mut result = None;
    for _ in 0..64 {
        let child = conn
            .query_pointer(window)
            .map_err(error)?
            .reply()
            .map_err(error)?
            .child;
        if child == NONE {
            break;
        }
        window = child;
        let aware = conn
            .get_property(false, window, atoms.aware, AtomEnum::ANY, 0, 1)
            .map_err(error)?
            .reply()
            .map_err(error)?;
        if let Some(version) = aware
            .value32()
            .and_then(|mut values| values.next())
            .filter(|version| *version >= 3)
        {
            let proxy = conn
                .get_property(false, window, atoms.proxy, AtomEnum::WINDOW, 0, 1)
                .map_err(error)?
                .reply()
                .map_err(error)?;
            let mut receiver = window;
            if let Some(candidate) = proxy
                .value32()
                .and_then(|mut values| values.next())
                .filter(|id| *id != NONE)
            {
                let check = conn
                    .get_property(false, candidate, atoms.proxy, AtomEnum::WINDOW, 0, 1)
                    .map_err(error)?
                    .reply()
                    .map_err(error)?;
                if check.value32().and_then(|mut values| values.next()) == Some(candidate) {
                    receiver = candidate;
                }
            }
            result = Some(Target {
                window,
                receiver,
                version,
            });
        }
    }
    Ok(result)
}

fn send(
    conn: &RustConnection,
    target: Target,
    type_: Atom,
    data: [u32; 5],
) -> Result<(), PlatformError> {
    let event = ClientMessageEvent::new(32, target.window, type_, data);
    conn.send_event(false, target.receiver, EventMask::NO_EVENT, event)
        .map_err(error)?
        .check()
        .map_err(error)
}

fn leave(
    conn: &RustConnection,
    atoms: &Atoms,
    source: Window,
    target: Option<Target>,
) -> Result<(), PlatformError> {
    if let Some(target) = target {
        send(conn, target, atoms.leave, [source, 0, 0, 0, 0])?;
    }
    conn.flush().map_err(error)
}

fn error(error: impl std::fmt::Display) -> PlatformError {
    PlatformError::backend("X11 Xdnd file drag", error)
}
