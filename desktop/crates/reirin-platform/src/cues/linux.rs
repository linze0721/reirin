use super::SoundCue;
use crate::PlatformError;
use libloading::Library;
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    ptr::{self, NonNull},
};

const FEATURE: &str = "freedesktop sound cues";
// The Linux TUI emits BEL for every Cue. Use its native window-system equivalent,
// not stdout or an X11-only bell: this works with the same audio server on Wayland.
const BELL_EVENT: &CStr = c"bell-window-system";

type Handle = *mut c_void;
type Create = unsafe extern "C" fn(*mut Handle) -> c_int;
type Destroy = unsafe extern "C" fn(Handle) -> c_int;
type SetDriver = unsafe extern "C" fn(Handle, *const c_char) -> c_int;
type ChangeProperties = unsafe extern "C" fn(Handle, Handle) -> c_int;
type SetProperty = unsafe extern "C" fn(Handle, *const c_char, *const c_char) -> c_int;
type FinishCallback = Option<unsafe extern "C" fn(Handle, u32, c_int, Handle)>;
type Play = unsafe extern "C" fn(Handle, u32, Handle, FinishCallback, Handle) -> c_int;
type ErrorText = unsafe extern "C" fn(c_int) -> *const c_char;

// Function signatures and ownership follow libcanberra 0.30's public canberra.h:
// https://0pointer.de/public/libcanberra-html/libcanberra-canberra.html
struct Api {
    context_create: Create,
    context_destroy: Destroy,
    context_open: Destroy,
    context_set_driver: SetDriver,
    context_change_props_full: ChangeProperties,
    context_play_full: Play,
    proplist_create: Create,
    proplist_destroy: Destroy,
    proplist_sets: SetProperty,
    strerror: ErrorText,
    // Keep every copied function pointer valid until contexts and property lists are gone.
    _library: Library,
}

impl Api {
    fn load() -> Result<Self, PlatformError> {
        // SAFETY: the system libcanberra ABI is loaded by its versioned soname. No
        // untrusted path or user-provided symbol name is accepted by this adapter.
        let library = unsafe { Library::new("libcanberra.so.0") }.map_err(|error| {
            PlatformError::unsupported(FEATURE, format!("cannot load libcanberra.so.0: {error}"))
        })?;
        // SAFETY: these signatures are the exported public C ABI. The library is kept
        // alive in this Api, which outlives every handle and function pointer use.
        unsafe {
            Ok(Self {
                context_create: *library.get(b"ca_context_create\0").map_err(load_error)?,
                context_destroy: *library.get(b"ca_context_destroy\0").map_err(load_error)?,
                context_open: *library.get(b"ca_context_open\0").map_err(load_error)?,
                context_set_driver: *library
                    .get(b"ca_context_set_driver\0")
                    .map_err(load_error)?,
                context_change_props_full: *library
                    .get(b"ca_context_change_props_full\0")
                    .map_err(load_error)?,
                context_play_full: *library.get(b"ca_context_play_full\0").map_err(load_error)?,
                proplist_create: *library.get(b"ca_proplist_create\0").map_err(load_error)?,
                proplist_destroy: *library.get(b"ca_proplist_destroy\0").map_err(load_error)?,
                proplist_sets: *library.get(b"ca_proplist_sets\0").map_err(load_error)?,
                strerror: *library.get(b"ca_strerror\0").map_err(load_error)?,
                _library: library,
            })
        }
    }

    fn check(&self, code: c_int, operation: &str) -> Result<(), PlatformError> {
        if code == 0 {
            return Ok(());
        }
        // SAFETY: ca_strerror returns a static, NUL-terminated error string or NULL.
        let text = unsafe { (self.strerror)(code) };
        if text.is_null() {
            return Err(PlatformError::backend(
                FEATURE,
                format!("{operation} failed with libcanberra error {code}"),
            ));
        }
        // SAFETY: the non-null string is owned by the still-loaded libcanberra library.
        let text = unsafe { CStr::from_ptr(text) }.to_string_lossy();
        Err(PlatformError::backend(
            FEATURE,
            format!("{operation} failed ({code}): {text}"),
        ))
    }

    fn properties(&self) -> Result<Properties, PlatformError> {
        let mut pointer = ptr::null_mut();
        // SAFETY: pointer is valid output storage; no existing list is overwritten.
        self.check(
            unsafe { (self.proplist_create)(&mut pointer) },
            "create properties",
        )?;
        Ok(Properties {
            pointer: require_handle(pointer, "property list")?,
            destroy: self.proplist_destroy,
        })
    }

    fn set(&self, properties: &Properties, key: &CStr, value: &CStr) -> Result<(), PlatformError> {
        // SAFETY: properties belongs to this library; the static UTF-8 C strings are
        // valid for the call. ca_proplist_sets copies the key and string value.
        self.check(
            unsafe {
                (self.proplist_sets)(properties.pointer.as_ptr(), key.as_ptr(), value.as_ptr())
            },
            "set sound property",
        )
    }
}

struct Properties {
    pointer: NonNull<c_void>,
    destroy: Destroy,
}

impl Drop for Properties {
    fn drop(&mut self) {
        // SAFETY: this is an exclusively owned list. Native retains Api after this field,
        // and temporary lists are dropped before their creating Api on every error path.
        unsafe { (self.destroy)(self.pointer.as_ptr()) };
    }
}

pub(super) struct Native {
    context: NonNull<c_void>,
    event: Properties,
    // Field order releases event before unloading the library; Drop destroys context first.
    api: Api,
}

impl Native {
    pub(super) fn new() -> Result<Self, PlatformError> {
        let api = Api::load()?;
        let event = api.properties()?;
        api.set(&event, c"application.name", c"Reirin")?;
        api.set(&event, c"application.id", c"dev.reirin.desktop")?;
        api.set(&event, c"application.icon_name", c"reirin-desktop")?;
        api.set(&event, c"media.role", c"event")?;

        let mut context = ptr::null_mut();
        // SAFETY: context is valid output storage. On success the returned handle is
        // immediately guarded by Native, so subsequent initialization failures release it.
        api.check(
            unsafe { (api.context_create)(&mut context) },
            "create context",
        )?;
        let native = Self {
            context: require_handle(context, "context")?,
            event,
            api,
        };
        // SAFETY: both handles are live and owned by native. The full-properties API
        // copies these application properties; later event properties stay per-playback.
        native.api.check(
            unsafe {
                (native.api.context_change_props_full)(
                    native.context.as_ptr(),
                    native.event.pointer.as_ptr(),
                )
            },
            "set application properties",
        )?;
        // Explicitly require a real desktop audio backend. In particular, do not allow
        // CANBERRA_DRIVER=null to make absent audio look like successful playback.
        // PipeWire desktops provide this ABI through their PulseAudio-compatible server.
        native.api.check(
            unsafe { (native.api.context_set_driver)(native.context.as_ptr(), c"pulse".as_ptr()) },
            "select PulseAudio backend",
        )?;
        // SAFETY: the exclusively owned context has not yet been opened. Opening here
        // exposes missing drivers/servers at initialization, rather than pretending ready.
        native.api.check(
            unsafe { (native.api.context_open)(native.context.as_ptr()) },
            "connect to sound server",
        )?;
        native.api.set(&native.event, c"event.id", BELL_EVENT)?;
        native
            .api
            .set(&native.event, c"event.description", c"Reirin sound cue")?;
        Ok(native)
    }

    pub(super) fn play(&mut self, _cue: SoundCue) -> Result<(), PlatformError> {
        // SAFETY: Native owns both handles for the entire asynchronous playback lifetime.
        // ID 0 is the documented non-cancelled event ID. No callback/userdata is supplied,
        // so no Rust pointer is retained or accessed by a native audio callback thread.
        // ca_context_play_full starts background playback and does not wait for completion.
        self.api.check(
            unsafe {
                (self.api.context_play_full)(
                    self.context.as_ptr(),
                    0,
                    self.event.pointer.as_ptr(),
                    None,
                    ptr::null_mut(),
                )
            },
            "play native bell",
        )
    }
}

impl Drop for Native {
    fn drop(&mut self) {
        // SAFETY: no other thread calls this context and there is no Rust callback.
        // The backend tears down owned playback before its library can be unloaded.
        unsafe { (self.api.context_destroy)(self.context.as_ptr()) };
    }
}

fn require_handle(pointer: Handle, kind: &str) -> Result<NonNull<c_void>, PlatformError> {
    NonNull::new(pointer).ok_or_else(|| {
        PlatformError::backend(
            FEATURE,
            format!("libcanberra returned a null {kind} handle"),
        )
    })
}

fn load_error(error: libloading::Error) -> PlatformError {
    PlatformError::backend(FEATURE, format!("incompatible libcanberra ABI: {error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_uses_the_standard_native_window_system_bell() {
        assert_eq!(BELL_EVENT.to_str().unwrap(), "bell-window-system");
    }

    #[test]
    fn null_native_handles_fail_before_contacting_the_sound_server() {
        for kind in ["context", "property list"] {
            assert!(matches!(
                require_handle(ptr::null_mut(), kind),
                Err(PlatformError::Backend {
                    feature: FEATURE,
                    ..
                })
            ));
        }
    }
}
