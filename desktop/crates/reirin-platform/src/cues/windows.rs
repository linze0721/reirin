use super::SoundCue;
use crate::PlatformError;
use windows::Win32::{
    System::Diagnostics::Debug::MessageBeep,
    UI::WindowsAndMessaging::{
        MB_ICONERROR, MB_ICONINFORMATION, MB_ICONQUESTION, MB_OK, MESSAGEBOX_STYLE,
    },
};

pub(super) struct Native;

impl Native {
    pub(super) fn new() -> Result<Self, PlatformError> {
        // MessageBeep owns its system playback resources; there is no per-window native
        // handle to initialize. Playback errors are reported when submitting the cue.
        Ok(Self)
    }

    pub(super) fn play(&mut self, cue: SoundCue) -> Result<(), PlatformError> {
        // SAFETY: only documented sound constants are passed, with no pointers/handles.
        // MessageBeep queues asynchronous system audio, unlike the TUI's terminal BEL.
        // User sound-control-panel policy may mute an otherwise accepted request.
        unsafe { MessageBeep(sound_type(cue)) }
            .map_err(|error| PlatformError::backend("Windows sound cues", error))
    }
}

// https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-messagebeep
// The Windows TUI only has BEL, so use native system bells, not the macOS AAC bundle.
fn sound_type(cue: SoundCue) -> MESSAGEBOX_STYLE {
    match cue {
        SoundCue::Success => MB_ICONINFORMATION,
        SoundCue::Error => MB_ICONERROR,
        SoundCue::Bloom => MB_ICONQUESTION,
        SoundCue::Press | SoundCue::Click | SoundCue::Release | SoundCue::Toggle => MB_OK,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completion_failure_and_attention_select_distinct_native_system_sounds() {
        assert_eq!(sound_type(SoundCue::Success).0, 0x40);
        assert_eq!(sound_type(SoundCue::Error).0, 0x10);
        assert_eq!(sound_type(SoundCue::Bloom).0, 0x20);
    }

    #[test]
    fn direct_cues_use_the_default_native_bell() {
        for cue in [
            SoundCue::Press,
            SoundCue::Click,
            SoundCue::Release,
            SoundCue::Toggle,
        ] {
            assert_eq!(sound_type(cue).0, MB_OK.0);
        }
    }
}
