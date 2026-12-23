use crate::{Error, Result};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Endpoint {
    /// `primary` is the daemon socket clients prefer (XDG runtime when valid);
    /// `anchor` is the profile socket every Unix daemon also serves, kept only
    /// when it differs from `primary`.
    Unix {
        primary: PathBuf,
        anchor: Option<PathBuf>,
    },
    NamedPipe(PathBuf),
}

impl Endpoint {
    pub fn discover() -> Result<Self> {
        let home = home_dir()?;
        #[cfg(unix)]
        {
            // SAFETY: geteuid has no preconditions and does not modify memory.
            let uid = unsafe { libc::geteuid() };
            let runtime = std::env::var_os("XDG_RUNTIME_DIR")
                .map(PathBuf::from)
                .filter(|path| valid_runtime_dir(path, uid));
            Ok(Self::unix(
                &home,
                uid,
                cfg!(target_os = "macos"),
                runtime.as_deref(),
            ))
        }
        #[cfg(windows)]
        {
            Ok(Self::NamedPipe(windows_pipe_path(&current_sid()?, &home)))
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = home;
            Err(Error::Protocol("unsupported local transport".into()))
        }
    }

    /// The Unix endpoint for `home`/`uid`, mirroring the daemon's listeners in
    /// core/daemon/endpoint_unix.zig.
    pub fn unix(home: &Path, uid: u32, macos: bool, runtime_dir: Option<&Path>) -> Self {
        let primary = unix_socket_path(home, uid, macos, runtime_dir);
        let anchor = Some(unix_socket_path(home, uid, macos, None)).filter(|a| *a != primary);
        Self::Unix { primary, anchor }
    }
}

pub fn unix_socket_path(home: &Path, uid: u32, macos: bool, runtime_dir: Option<&Path>) -> PathBuf {
    let limit = if macos { 104 } else { 108 };
    let mut digest = Sha256::new();
    digest.update(b"reirin.terminal.transport.v3\0");
    digest.update(home.as_os_str().as_encoded_bytes());
    let hash = digest.finalize();
    let hex = hex(&hash[..16]);
    if let Some(runtime) = runtime_dir {
        let path = runtime
            .join(format!("reirin-daemon-{hex}"))
            .join("daemon.sock");
        if path.as_os_str().as_encoded_bytes().len() < limit {
            return path;
        }
    }
    Path::new(if macos { "/private/tmp" } else { "/tmp" })
        .join(format!("reirin-daemon-{uid}-{hex}"))
        .join("daemon.sock")
}

#[cfg(unix)]
fn valid_runtime_dir(path: &Path, uid: u32) -> bool {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    if !path.is_absolute()
        || path
            .components()
            .any(|part| matches!(part, std::path::Component::ParentDir))
        || !path
            .ancestors()
            .all(|part| std::fs::symlink_metadata(part).is_ok_and(|metadata| metadata.is_dir()))
    {
        return false;
    }
    std::fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.uid() == uid && metadata.permissions().mode() & 0o777 == 0o700
    })
}

pub fn windows_pipe_path(sid: &str, home: &Path) -> PathBuf {
    let mut digest = Sha256::new();
    digest.update(sid.as_bytes());
    digest.update(home.to_string_lossy().as_bytes());
    PathBuf::from(format!(
        r"\\.\pipe\reirin-daemon-{}",
        hex(&digest.finalize()[..8])
    ))
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    let mut result = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        write!(&mut result, "{byte:02x}").expect("writing to String cannot fail");
    }
    result
}

pub fn home_dir() -> Result<PathBuf> {
    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
        .filter(|home| !home.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| Error::Protocol("profile home is not defined".into()))
}

pub fn find_reirin(setting: Option<&Path>) -> Result<PathBuf> {
    if let Some(path) = setting {
        return executable(path);
    }
    let name = if cfg!(windows) {
        "reirin.exe"
    } else {
        "reirin"
    };
    if let Ok(current) = std::env::current_exe()
        && let Some(parent) = current.parent()
    {
        let sibling = parent.join(name);
        if sibling.is_file() {
            return executable(&sibling);
        }
    }
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return executable(&candidate);
            }
        }
    }
    Err(Error::Protocol(
        "reirin binary was not found; set reirin_path".into(),
    ))
}

fn executable(path: &Path) -> Result<PathBuf> {
    let path = path
        .canonicalize()
        .map_err(|error| Error::Protocol(format!("reirin at {}: {error}", path.display())))?;
    if !path.is_file() {
        return Err(Error::Protocol(format!("{} is not a file", path.display())));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if path.metadata()?.permissions().mode() & 0o111 == 0 {
            return Err(Error::Protocol(format!(
                "{} is not executable",
                path.display()
            )));
        }
    }
    Ok(path)
}

fn spawn_detached(binary: &Path) -> Result<()> {
    let mut command = Command::new(binary);
    command
        .args(["daemon", "run"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: setsid is async-signal-safe and touches no parent memory.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x00000008 | 0x00000200 | 0x01000000);
    }
    let mut child = command.spawn()?;
    // Reap the detached launcher if it loses the daemon lock or later retires.
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

pub(crate) fn ensure(
    endpoint: &Endpoint,
    binary: Option<&Path>,
    autostart: bool,
) -> Result<Stream> {
    match Stream::connect(endpoint) {
        Ok(stream) => return Ok(stream),
        Err(error) if !autostart => return Err(error),
        Err(_) => {}
    }
    let deadline = Instant::now() + Duration::from_millis(3000);
    spawn_detached(&find_reirin(binary)?)?;
    loop {
        match Stream::connect(endpoint) {
            Ok(stream) => return Ok(stream),
            Err(error) if Instant::now() >= deadline => return Err(error),
            Err(_) => std::thread::sleep(Duration::from_millis(25)),
        }
    }
}

pub(crate) enum Stream {
    #[cfg(unix)]
    Unix(std::os::unix::net::UnixStream),
    #[cfg(windows)]
    Pipe(std::fs::File),
}

impl Stream {
    pub(crate) fn connect(endpoint: &Endpoint) -> Result<Self> {
        match endpoint {
            #[cfg(unix)]
            Endpoint::Unix { primary, anchor } => {
                let error = match connect_unix(primary) {
                    Ok(stream) => return Ok(stream),
                    Err(error) => error,
                };
                // The daemon always serves the anchor too; fall back only when the
                // primary socket is unavailable, and report the primary failure so
                // `ensure` still starts a daemon that serves it.
                let unavailable = matches!(
                    &error,
                    Error::Io(io) if matches!(
                        io.kind(),
                        std::io::ErrorKind::NotFound
                            | std::io::ErrorKind::ConnectionRefused
                            | std::io::ErrorKind::WouldBlock
                    )
                );
                match anchor {
                    Some(anchor) if unavailable => connect_unix(anchor).map_err(|_| error),
                    _ => Err(error),
                }
            }
            #[cfg(windows)]
            Endpoint::NamedPipe(path) => Ok(Self::Pipe(
                std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(path)?,
            )),
            #[allow(unreachable_patterns)]
            _ => Err(Error::Protocol(
                "endpoint transport is not supported on this platform".into(),
            )),
        }
    }
    pub(crate) fn try_clone(&self) -> std::io::Result<Self> {
        match self {
            #[cfg(unix)]
            Self::Unix(stream) => Ok(Self::Unix(stream.try_clone()?)),
            #[cfg(windows)]
            Self::Pipe(file) => Ok(Self::Pipe(file.try_clone()?)),
        }
    }
    pub(crate) fn interrupt(&self) {
        match self {
            #[cfg(unix)]
            Self::Unix(stream) => {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
            #[cfg(windows)]
            Self::Pipe(file) => {
                use std::os::windows::io::AsRawHandle;
                // SAFETY: file owns the handle, null cancels all pending operations.
                unsafe {
                    windows_sys::Win32::System::IO::CancelIoEx(
                        file.as_raw_handle(),
                        std::ptr::null(),
                    );
                }
            }
        }
    }
}
impl Read for Stream {
    fn read(&mut self, bytes: &mut [u8]) -> std::io::Result<usize> {
        match self {
            #[cfg(unix)]
            Self::Unix(stream) => stream.read(bytes),
            #[cfg(windows)]
            Self::Pipe(file) => file.read(bytes),
        }
    }
}
impl Write for Stream {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        match self {
            #[cfg(unix)]
            Self::Unix(stream) => stream.write(bytes),
            #[cfg(windows)]
            Self::Pipe(file) => file.write(bytes),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            #[cfg(unix)]
            Self::Unix(stream) => stream.flush(),
            #[cfg(windows)]
            Self::Pipe(file) => file.flush(),
        }
    }
}

#[cfg(unix)]
fn connect_unix(path: &Path) -> Result<Stream> {
    let stream = std::os::unix::net::UnixStream::connect(path)?;
    verify_peer(&stream)?;
    Ok(Stream::Unix(stream))
}

#[cfg(unix)]
fn verify_peer(stream: &std::os::unix::net::UnixStream) -> Result<()> {
    use std::os::fd::AsRawFd;
    #[cfg(target_os = "linux")]
    {
        let mut credentials: libc::ucred = unsafe { std::mem::zeroed() };
        let mut size = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        // SAFETY: pointers and size describe a live, correctly sized ucred.
        if unsafe {
            libc::getsockopt(
                stream.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&mut credentials as *mut libc::ucred).cast(),
                &mut size,
            )
        } != 0
        {
            return Err(std::io::Error::last_os_error().into());
        }
        if credentials.uid != unsafe { libc::geteuid() } {
            return Err(Error::Protocol(
                "daemon peer belongs to another user".into(),
            ));
        }
    }
    #[cfg(target_os = "macos")]
    {
        let mut uid = 0;
        let mut gid = 0;
        if unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        if uid != unsafe { libc::geteuid() } {
            return Err(Error::Protocol(
                "daemon peer belongs to another user".into(),
            ));
        }
    }
    Ok(())
}

#[cfg(windows)]
fn current_sid() -> Result<String> {
    use windows_sys::Win32::{
        Foundation::{CloseHandle, LocalFree},
        Security::Authorization::ConvertSidToStringSidW,
        Security::{GetTokenInformation, TOKEN_QUERY, TOKEN_USER, TokenUser},
        System::Threading::{GetCurrentProcess, OpenProcessToken},
    };
    // SAFETY: Win32 token/SID APIs are called with valid output buffers. Each allocated resource is released.
    unsafe {
        let mut token = std::ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        let mut size = 0;
        GetTokenInformation(token, TokenUser, std::ptr::null_mut(), 0, &mut size);
        let words = (size as usize).div_ceil(std::mem::size_of::<usize>());
        let mut buffer = vec![0usize; words];
        if GetTokenInformation(
            token,
            TokenUser,
            buffer.as_mut_ptr().cast(),
            size,
            &mut size,
        ) == 0
        {
            let error = std::io::Error::last_os_error();
            CloseHandle(token);
            return Err(error.into());
        }
        let user = &*buffer.as_ptr().cast::<TOKEN_USER>();
        let mut text = std::ptr::null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut text) == 0 {
            let error = std::io::Error::last_os_error();
            CloseHandle(token);
            return Err(error.into());
        }
        let mut len = 0;
        while *text.add(len) != 0 {
            len += 1;
        }
        let sid = String::from_utf16(std::slice::from_raw_parts(text, len))
            .map_err(|error| Error::Protocol(error.to_string()));
        LocalFree(text.cast());
        CloseHandle(token);
        sid
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn endpoint_rules_match_daemon_contract() {
        // Fixed fixture also lives in core/daemon/endpoint_unix.zig.
        let home = Path::new("/home/alice");
        for (macos, runtime, expected) in [
            (
                false,
                None,
                "/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock",
            ),
            (
                true,
                None,
                "/private/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock",
            ),
            (
                false,
                Some(Path::new("/run/user/1000")),
                "/run/user/1000/reirin-daemon-02fbce8797cb14656cf1d37194704ff5/daemon.sock",
            ),
        ] {
            assert_eq!(
                unix_socket_path(home, 1000, macos, runtime),
                PathBuf::from(expected)
            );
        }
        let too_long = PathBuf::from(format!("/{}", "r".repeat(120)));
        assert_eq!(
            unix_socket_path(home, 1000, false, Some(&too_long)),
            unix_socket_path(home, 1000, false, None)
        );
        assert_ne!(
            unix_socket_path(home, 1000, false, None),
            unix_socket_path(home, 1001, false, None)
        );
        assert_eq!(
            windows_pipe_path("S-1", Path::new("C:\\Users\\A")),
            PathBuf::from(r"\\.\pipe\reirin-daemon-3e06e0ef9609b394")
        );
        assert_ne!(
            windows_pipe_path("S-1", Path::new("C:\\Users\\A")),
            windows_pipe_path("S-2", Path::new("C:\\Users\\A"))
        );
    }

    #[test]
    fn unix_endpoint_keeps_the_profile_anchor_only_when_distinct() {
        // Same fixture as core/daemon/endpoint_unix.zig's DS-02 test.
        let home = Path::new("/home/alice");
        let anchor = "/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock";
        assert_eq!(
            Endpoint::unix(home, 1000, false, Some(Path::new("/run/user/1000"))),
            Endpoint::Unix {
                primary: PathBuf::from(
                    "/run/user/1000/reirin-daemon-02fbce8797cb14656cf1d37194704ff5/daemon.sock"
                ),
                anchor: Some(PathBuf::from(anchor)),
            }
        );
        assert_eq!(
            Endpoint::unix(home, 1000, true, Some(Path::new("/run/user/1000"))),
            Endpoint::Unix {
                primary: PathBuf::from(
                    "/run/user/1000/reirin-daemon-02fbce8797cb14656cf1d37194704ff5/daemon.sock"
                ),
                anchor: Some(PathBuf::from(
                    "/private/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock"
                )),
            }
        );
        let too_long = PathBuf::from(format!("/{}", "r".repeat(120)));
        for runtime in [None, Some(too_long.as_path())] {
            assert_eq!(
                Endpoint::unix(home, 1000, false, runtime),
                Endpoint::Unix {
                    primary: PathBuf::from(anchor),
                    anchor: None,
                }
            );
        }
    }

    #[cfg(unix)]
    fn socket_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("reirin-ep-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[cfg(unix)]
    #[test]
    fn connect_falls_back_to_the_anchor_when_the_primary_is_unavailable() {
        let dir = socket_dir("fallback");
        let anchor = dir.join("anchor.sock");
        let _listener = std::os::unix::net::UnixListener::bind(&anchor).unwrap();
        let endpoint = Endpoint::Unix {
            primary: dir.join("missing").join("daemon.sock"),
            anchor: Some(anchor),
        };
        assert!(Stream::connect(&endpoint).is_ok());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn connect_reports_the_primary_error_when_both_sockets_fail() {
        let dir = socket_dir("both");
        // A plain file at the primary path refuses connections; the anchor is missing.
        let primary = dir.join("primary.sock");
        std::fs::write(&primary, b"").unwrap();
        let endpoint = Endpoint::Unix {
            primary: primary.clone(),
            anchor: Some(dir.join("missing").join("daemon.sock")),
        };
        let primary_kind = std::os::unix::net::UnixStream::connect(&primary)
            .unwrap_err()
            .kind();
        assert_ne!(primary_kind, std::io::ErrorKind::NotFound);
        match Stream::connect(&endpoint) {
            Err(Error::Io(error)) => assert_eq!(error.kind(), primary_kind),
            Err(other) => panic!("unexpected error {other}"),
            Ok(_) => panic!("connected without a listener"),
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn connect_never_falls_back_on_other_primary_errors() {
        let dir = socket_dir("denied");
        let anchor = dir.join("anchor.sock");
        let _listener = std::os::unix::net::UnixListener::bind(&anchor).unwrap();
        // A path through a regular file fails with NotADirectory, not "unavailable".
        let file = dir.join("file");
        std::fs::write(&file, b"").unwrap();
        let endpoint = Endpoint::Unix {
            primary: file.join("daemon.sock"),
            anchor: Some(anchor),
        };
        assert!(Stream::connect(&endpoint).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
