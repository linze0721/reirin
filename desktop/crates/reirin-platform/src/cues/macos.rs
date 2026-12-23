use super::SoundCue;
use crate::PlatformError;
use objc2::{AnyThread, MainThreadMarker, rc::Retained};
use objc2_app_kit::NSSound;
use objc2_foundation::NSData;
use std::ptr::NonNull;

struct CachedSound {
    sound: Retained<NSSound>,
    // Retain the no-copy data alongside the sound; its embedded backing bytes are static.
    // Field order releases the sound before its data wrapper.
    _data: Retained<NSData>,
}

pub(super) struct Native {
    sounds: [CachedSound; 7],
}

impl Native {
    pub(super) fn new() -> Result<Self, PlatformError> {
        MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
        Ok(Self {
            sounds: [
                load_sound(SoundCue::Success)?,
                load_sound(SoundCue::Error)?,
                load_sound(SoundCue::Bloom)?,
                load_sound(SoundCue::Press)?,
                load_sound(SoundCue::Click)?,
                load_sound(SoundCue::Release)?,
                load_sound(SoundCue::Toggle)?,
            ],
        })
    }

    pub(super) fn play(&mut self, cue: SoundCue) -> Result<(), PlatformError> {
        MainThreadMarker::new().ok_or(PlatformError::WrongThread)?;
        let sound = &self.sounds[cue as usize].sound;
        // NSSound::play returns false if this instance is already playing. Restart the
        // cached instance for a repeated cue, rather than allocating another NSSound.
        if sound.isPlaying() && !sound.stop() {
            return Err(PlatformError::backend(
                "AppKit sound cues",
                format!("NSSound could not stop the preceding {cue:?} cue"),
            ));
        }
        sound.setCurrentTime(0.0);
        if !sound.play() {
            return Err(PlatformError::backend(
                "AppKit sound cues",
                format!("NSSound rejected playback of {cue:?}"),
            ));
        }
        Ok(())
    }
}

impl Drop for Native {
    fn drop(&mut self) {
        // SoundPlayer is !Send and was constructed on the main thread. Stop playback
        // before releasing retained objects; no delegate or borrowed callback survives it.
        for cached in &self.sounds {
            cached.sound.stop();
        }
    }
}

fn load_sound(cue: SoundCue) -> Result<CachedSound, PlatformError> {
    let bytes = embedded_sound(cue);
    // Every embedded file is nonempty. NSData is immutable, does not free these bytes,
    // and cannot outlive their static storage; no file materialization or copy is needed.
    let pointer = NonNull::new(bytes.as_ptr().cast_mut()).ok_or_else(|| {
        PlatformError::backend("AppKit sound cues", "embedded sound has no data pointer")
    })?;
    // SAFETY: the pointer addresses bytes.len() valid, immutable, static bytes. The
    // freeWhenDone=false contract prevents NSData from freeing the embedded allocation.
    let data = unsafe {
        NSData::initWithBytesNoCopy_length_freeWhenDone(
            NSData::alloc(),
            pointer.cast(),
            bytes.len(),
            false,
        )
    };
    let sound = NSSound::initWithData(NSSound::alloc(), &data).ok_or_else(|| {
        PlatformError::backend(
            "AppKit sound cues",
            format!("NSSound could not decode the embedded {cue:?} cue"),
        )
    })?;
    Ok(CachedSound { sound, _data: data })
}

// These are the actual TUI assets, not a second audio bundle. The existing cuelume
// attribution and MIT terms are retained in THIRD_PARTY_NOTICES.md. Keep this module
// macOS-only: Linux/Windows use native system event sounds, as their TUI uses BEL.
fn embedded_sound(cue: SoundCue) -> &'static [u8] {
    match cue {
        SoundCue::Success => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/success.m4a"
        )),
        SoundCue::Error => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/error.m4a"
        )),
        SoundCue::Bloom => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/bloom.m4a"
        )),
        SoundCue::Press => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/press.m4a"
        )),
        SoundCue::Click => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/click.caf"
        )),
        SoundCue::Release => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/release.m4a"
        )),
        SoundCue::Toggle => include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../src/core/notifications/toggle.m4a"
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_payloads_keep_the_tui_aac_and_caf_containers() {
        for cue in SoundCue::ALL {
            let bytes = embedded_sound(cue);
            assert!(bytes.len() > 12, "{cue:?} audio is truncated");
            if cue == SoundCue::Click {
                assert_eq!(&bytes[..4], b"caff");
                assert_eq!(&bytes[4..8], &[0, 1, 0, 0]);
            } else {
                assert_eq!(&bytes[4..8], b"ftyp");
                assert_eq!(&bytes[8..12], b"M4A ");
            }
        }
    }

    #[test]
    fn each_cue_maps_to_a_distinct_existing_recording() {
        for (index, cue) in SoundCue::ALL.into_iter().enumerate() {
            for other in &SoundCue::ALL[index + 1..] {
                assert_ne!(embedded_sound(cue), embedded_sound(*other));
            }
        }
    }
}
