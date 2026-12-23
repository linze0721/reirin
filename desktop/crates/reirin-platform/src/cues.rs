//! Client-local audio cues, separate from OS notification delivery and sound policy.
//!
//! macOS reuses the TUI's embedded cuelume recordings through AppKit. Linux and Windows
//! use native event sounds instead of the TUI's terminal BEL. Playback is asynchronous:
//! success means the native API accepted the request, not that the user heard it.

use crate::PlatformError;
use std::{marker::PhantomData, rc::Rc};

#[cfg(target_os = "linux")]
#[path = "cues/linux.rs"]
mod native;
#[cfg(target_os = "macos")]
#[path = "cues/macos.rs"]
mod native;
#[cfg(target_os = "windows")]
#[path = "cues/windows.rs"]
mod native;

/// The seven cues in `src/core/notifications/notification_contract.zig`, in source order.
/// Choosing when a cue is enabled belongs to the client, not this platform service.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SoundCue {
    Success,
    Error,
    Bloom,
    Press,
    Click,
    Release,
    Toggle,
}

#[cfg(test)]
impl SoundCue {
    const ALL: [Self; 7] = [
        Self::Success,
        Self::Error,
        Self::Bloom,
        Self::Press,
        Self::Click,
        Self::Release,
        Self::Toggle,
    ];
}

/// Reusable native audio capability. Does not publish OS notifications, write terminal BEL,
/// or infer notification preferences. Implementations return native submission failures.
pub trait SoundService {
    fn play(&mut self, cue: SoundCue) -> Result<(), PlatformError>;
}

/// One window's event-thread-owned sound player. Reuses native sounds/context and event
/// properties; playing a cue does not allocate Rust buffers or spawn a process/thread.
///
/// Create, use, and drop on the UI thread (required by AppKit). Native playback does not
/// wait for the cue to finish, and dropping the player ends its owned playback resources.
/// Linux requires libcanberra's PulseAudio backend and a live PulseAudio/PipeWire-Pulse
/// server, plus a sound theme providing the selected XDG events. There is no silent or BEL
/// fallback when a library, backend, server, or event sound is unavailable.
pub struct SoundPlayer {
    #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
    native: native::Native,
    // Keep a reusable per-window service on the creating event thread on every platform.
    _event_thread: PhantomData<Rc<()>>,
}

impl SoundPlayer {
    pub fn new() -> Result<Self, PlatformError> {
        #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
        {
            native::Native::new().map(|native| Self {
                native,
                _event_thread: PhantomData,
            })
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            Err(PlatformError::unsupported(
                "sound cues",
                "unsupported operating system",
            ))
        }
    }

    /// Submits one native cue without waiting for its playback to finish. Native sound
    /// settings (including mute) remain authoritative; accepted requests need not be audible.
    pub fn play(&mut self, cue: SoundCue) -> Result<(), PlatformError> {
        #[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
        {
            self.native.play(cue)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            let _ = cue;
            Err(PlatformError::unsupported(
                "sound cues",
                "unsupported operating system",
            ))
        }
    }
}

impl SoundService for SoundPlayer {
    fn play(&mut self, cue: SoundCue) -> Result<(), PlatformError> {
        SoundPlayer::play(self, cue)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cues_match_the_core_contract_order() {
        let expected = [
            SoundCue::Success,
            SoundCue::Error,
            SoundCue::Bloom,
            SoundCue::Press,
            SoundCue::Click,
            SoundCue::Release,
            SoundCue::Toggle,
        ];
        assert_eq!(SoundCue::ALL, expected);
        for (index, cue) in expected.into_iter().enumerate() {
            assert_eq!(cue as usize, index);
        }
    }

    #[test]
    fn player_exposes_a_framework_neutral_object_safe_service() {
        let _: fn() -> Result<SoundPlayer, PlatformError> = SoundPlayer::new;
        let _: fn(&mut SoundPlayer, SoundCue) -> Result<(), PlatformError> = SoundPlayer::play;
        let _: fn(&mut dyn SoundService, SoundCue) -> Result<(), PlatformError> =
            |service, cue| service.play(cue);
    }

    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
    #[test]
    fn unsupported_platform_returns_a_typed_error() {
        assert!(matches!(
            SoundPlayer::new(),
            Err(PlatformError::Unsupported {
                feature: "sound cues",
                ..
            })
        ));
    }
}
