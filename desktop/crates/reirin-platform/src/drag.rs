use crate::{PlatformError, RawWindowHandle};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DragOutcome {
    Copied,
    Moved,
    Linked,
    Cancelled,
}

pub type DragCallback = Box<dyn FnOnce(DragOutcome)>;

/// Existing local files prepared once at the native drag boundary. Paths are absolute and
/// canonical; URI serialization preserves spaces, line breaks, Unicode, and Unix path bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileDragPayload {
    paths: Vec<PathBuf>,
}

impl FileDragPayload {
    pub fn new(paths: &[PathBuf]) -> Result<Self, PlatformError> {
        if paths.is_empty() {
            return Err(PlatformError::InvalidInput(
                "file drag contains no files".into(),
            ));
        }
        let paths = paths
            .iter()
            .map(|path| {
                std::fs::canonicalize(path).map_err(|error| {
                    PlatformError::backend("file drag", format!("{}: {error}", path.display()))
                })
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Self { paths })
    }

    pub fn paths(&self) -> &[PathBuf] {
        &self.paths
    }

    pub fn uri_list(&self) -> Result<String, PlatformError> {
        let mut list = String::new();
        for path in &self.paths {
            let url = url::Url::from_file_path(path).map_err(|_| {
                PlatformError::InvalidInput(format!(
                    "cannot encode {} as a file URL",
                    path.display()
                ))
            })?;
            list.push_str(url.as_str());
            list.push_str("\r\n");
        }
        Ok(list)
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct NativeFileDrag;

#[cfg(target_os = "linux")]
#[path = "drag/linux.rs"]
mod native;
#[cfg(target_os = "windows")]
#[path = "drag/windows.rs"]
mod native;
#[cfg(target_os = "macos")]
#[path = "drag/macos.rs"]
mod native;

/// Start one copy-only drag after crossing the gesture threshold. Windows/X11 run their
/// native drag loop before returning; macOS completes asynchronously through NSDraggingSource.
/// Wayland callers use their attached WaylandFileDrop::start_file_drag to preserve the real
/// seat/button serial. The completion callback runs exactly once after a successfully started
/// operation; a synchronous error does not invoke it.
///
/// # Safety
/// Invoke on the window's native event thread, with the initiating primary button held. The
/// raw window must remain alive until completion. A framework's borrowed native-handle callback
/// supplies the live handle; retaining the enclosing native window remains the caller's duty.
pub unsafe fn start_file_drag(
    window: RawWindowHandle,
    paths: &[PathBuf],
    callback: impl FnOnce(DragOutcome) + 'static,
) -> Result<(), PlatformError> {
    let payload = FileDragPayload::new(paths)?;
    #[cfg(any(target_os = "linux", target_os = "windows"))]
    {
        let outcome = native::start(window, &payload)?;
        callback(outcome);
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        // SAFETY: the caller establishes AppKit's event-thread/window lifetime requirements.
        unsafe { native::start(window, &payload, Box::new(callback)) }
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
    {
        let _ = (window, payload, callback);
        Err(PlatformError::unsupported(
            "file drag",
            "unsupported operating system",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);

    struct Files {
        root: PathBuf,
        paths: Vec<PathBuf>,
    }
    impl Files {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!(
                "reirin-drag-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir(&root).unwrap();
            let paths = ["a b.txt", "日本語.txt"]
                .into_iter()
                .map(|name| {
                    let path = root.join(name);
                    std::fs::write(&path, b"file payload").unwrap();
                    path
                })
                .collect();
            Self { root, paths }
        }
    }
    impl Drop for Files {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn payload_rejects_empty_and_missing_files() {
        assert!(FileDragPayload::new(&[]).is_err());
        let files = Files::new();
        assert!(FileDragPayload::new(&[files.root.join("missing")]).is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_file_payload_roundtrips_the_wayland_uri_list() {
        let files = Files::new();
        let payload = FileDragPayload::new(&files.paths).unwrap();
        assert_eq!(
            crate::parse_uri_list(payload.uri_list().unwrap().as_bytes()).unwrap(),
            payload.paths()
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_uri_payload_preserves_non_utf8_and_line_break_path_bytes() {
        use std::{ffi::OsString, os::unix::ffi::OsStringExt};
        let files = Files::new();
        let path = files
            .root
            .join(OsString::from_vec(b"line\nnon-utf8-\xff.txt".to_vec()));
        std::fs::write(&path, b"payload").unwrap();
        let payload = FileDragPayload::new(&[path]).unwrap();
        let list = payload.uri_list().unwrap();
        assert!(list.contains("%0A"));
        assert!(list.contains("%FF"));
        assert_eq!(
            crate::parse_uri_list(list.as_bytes()).unwrap(),
            payload.paths()
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_file_payload_contains_absolute_percent_encoded_file_urls() {
        let files = Files::new();
        let payload = FileDragPayload::new(&files.paths).unwrap();
        let list = payload.uri_list().unwrap();
        assert!(list.contains("a%20b.txt"));
        for uri in list.lines() {
            let native =
                objc2_foundation::NSURL::URLWithString(&objc2_foundation::NSString::from_str(uri))
                    .unwrap();
            assert!(native.isFileURL());
            assert!(native.path().is_some());
        }
        let urls: Vec<_> = list
            .lines()
            .map(|line| url::Url::parse(line).unwrap())
            .collect();
        assert!(urls.iter().all(|url| url.scheme() == "file"));
        assert_eq!(
            urls.into_iter()
                .map(|url| url.to_file_path().unwrap())
                .collect::<Vec<_>>(),
            payload.paths()
        );
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_shell_payload_preserves_absolute_unicode_paths() {
        use std::os::windows::ffi::OsStrExt;
        let files = Files::new();
        let payload = FileDragPayload::new(&files.paths).unwrap();
        assert!(payload.paths().iter().all(|path| path.is_absolute()));
        let wide: Vec<_> = payload.paths()[1].as_os_str().encode_wide().collect();
        assert!(String::from_utf16(&wide).unwrap().ends_with("日本語.txt"));
    }
}
