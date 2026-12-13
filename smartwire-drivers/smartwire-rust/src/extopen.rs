//! (#51) Open an external-table file under `local_data_dir` without following
//! a final-component link, and validate the OPENED file, not its name.
//!
//! `checked_ext_path` canonicalises the PARENT directory and re-attaches the
//! file name. Opening that name still follows a symlink at the final
//! component, opens a hard link to a file outside the root, and loses a
//! rename race between the check and the open. This module closes those gaps
//! for the case where `local_data_dir` is set. The crate has zero
//! dependencies, so the `O_NOFOLLOW` constant is defined here per target.
//!
//! Checks, in order:
//! 1. `symlink_metadata(path)` is not a symlink (stops `O_CREAT` creating the
//!    target of a dangling link on a target whose flag value is unknown).
//! 2. The open itself uses `O_NOFOLLOW` (unix) or `FILE_FLAG_OPEN_REPARSE_POINT`
//!    (Windows), so the kernel refuses a link at the final component.
//! 3. The OPENED handle is a FIFO, or a regular file whose link count is 1.
//! 4. The name still refers to the opened file (same device and inode), so a
//!    rename between the checks and the open is detected.
//! 5. For a load, the canonical path stays inside the canonical root.
//! 6. (#98) For a write and a load, the real path of the OPENED descriptor
//!    (/proc/self/fd/N on Linux, F_GETPATH on macOS, GetFinalPathNameByHandleW
//!    on Windows) stays inside the canonical root, so an intermediate
//!    directory swapped for a symlink after the check is refused.
//!
//! Windows is best effort. Stable Rust does not expose the link count of a
//! handle there, so a hard link to an outside file is NOT detected on Windows
//! (the canonical-path check in step 5 still runs, for load and unload). A
//! reparse point, including a symlink or junction, is refused on every
//! platform.

use std::fs::{File, OpenOptions};
use std::io;
use std::path::Path;

/// Why `open_checked` returned no file.
#[derive(Debug)]
pub enum OpenFail {
    /// Policy refusal (link, hard link, wrong file type, outside the root).
    Violation(String),
    /// An ordinary open error (missing file, permission, ...).
    Io(io::Error),
}

#[cfg(unix)]
pub(crate) mod flags {
    // No libc crate: the value of O_NOFOLLOW depends on the OS and, on Linux,
    // on the CPU architecture. Source: each kernel/libc's fcntl.h.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd",
              target_os = "netbsd", target_os = "openbsd", target_os = "dragonfly"))]
    pub const O_NOFOLLOW: i32 = 0x0100;
    // Linux: asm-generic/fcntl.h has O_NOFOLLOW = 0o400000 (x86, x86_64,
    // riscv, s390x, loongarch64; mips and sparc use the same value, 0x20000).
    // arm, aarch64 and powerpc override it to 0o100000. Any other Linux
    // architecture gets 0: the open then follows links, so the lstat and
    // dev/inode checks below are the only guard (fail closed on a link).
    #[cfg(all(target_os = "linux", any(target_arch = "x86", target_arch = "x86_64",
                                       target_arch = "riscv64", target_arch = "s390x",
                                       target_arch = "loongarch64",
                                       target_arch = "mips", target_arch = "mips64",
                                       target_arch = "sparc", target_arch = "sparc64")))]
    pub const O_NOFOLLOW: i32 = 0o400000;
    #[cfg(all(target_os = "linux", any(target_arch = "arm", target_arch = "aarch64",
                                       target_arch = "powerpc", target_arch = "powerpc64")))]
    pub const O_NOFOLLOW: i32 = 0o100000;
    #[cfg(all(target_os = "linux", not(any(target_arch = "x86", target_arch = "x86_64",
                                           target_arch = "riscv64", target_arch = "s390x",
                                           target_arch = "loongarch64",
                                           target_arch = "mips", target_arch = "mips64",
                                           target_arch = "sparc", target_arch = "sparc64",
                                           target_arch = "arm", target_arch = "aarch64",
                                           target_arch = "powerpc", target_arch = "powerpc64"))))]
    pub const O_NOFOLLOW: i32 = 0;
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd",
                  target_os = "netbsd", target_os = "openbsd", target_os = "dragonfly",
                  target_os = "linux")))]
    pub const O_NOFOLLOW: i32 = 0;

    // (#656 review) O_NONBLOCK: an open of a FIFO with no reader then fails
    // with ENXIO instead of a wait without end. Source: each fcntl.h.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd",
              target_os = "netbsd", target_os = "openbsd", target_os = "dragonfly"))]
    pub const O_NONBLOCK: i32 = 0x0004;
    #[cfg(all(target_os = "linux", any(target_arch = "mips", target_arch = "mips64")))]
    pub const O_NONBLOCK: i32 = 0o200;
    #[cfg(all(target_os = "linux", any(target_arch = "sparc", target_arch = "sparc64")))]
    pub const O_NONBLOCK: i32 = 0x4000;
    #[cfg(all(target_os = "linux", not(any(target_arch = "mips", target_arch = "mips64",
                                           target_arch = "sparc", target_arch = "sparc64"))))]
    pub const O_NONBLOCK: i32 = 0o4000;
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd",
                  target_os = "netbsd", target_os = "openbsd", target_os = "dragonfly",
                  target_os = "linux")))]
    pub const O_NONBLOCK: i32 = 0;
    pub const ENXIO: i32 = 6;   // the same on Linux, macOS and the BSDs
    pub const F_GETFL: i32 = 3;
    pub const F_SETFL: i32 = 4;
}

/// (#656 review) After a non-blocking open, put the descriptor back in
/// blocking mode, so the writes to a FIFO wait for the reader as before.
#[cfg(unix)]
fn clear_nonblock(f: &File) -> io::Result<()> {
    use std::os::unix::io::AsRawFd;
    extern "C" { fn fcntl(fd: i32, cmd: i32, ...) -> i32; }
    // SAFETY: f is a live descriptor; F_GETFL takes no argument, F_SETFL an int.
    let fl = unsafe { fcntl(f.as_raw_fd(), flags::F_GETFL) };
    if fl < 0 { return Err(io::Error::last_os_error()); }
    if unsafe { fcntl(f.as_raw_fd(), flags::F_SETFL, fl & !flags::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
#[cfg(not(unix))]
fn clear_nonblock(_: &File) -> io::Result<()> { Ok(()) }

/// (#656 review) The refusal for a FIFO that has no reader (ENXIO).
fn no_reader(path: &str, e: &io::Error) -> Option<OpenFail> {
    #[cfg(unix)]
    if e.raw_os_error() == Some(flags::ENXIO) {
        return Some(violation(format!(
            "external-table path refused: the unload file {path:?} is a FIFO with no reader; \
             start the reader first (GH #656)")));
    }
    let _ = (path, e);
    None
}

fn violation(msg: String) -> OpenFail { OpenFail::Violation(msg) }

/// Open `path` for a load (`load` true, read) or an unload/log (append,
/// create) under the allowed directory `root`. Call only when `local_data_dir`
/// is set.
#[cfg(test)]
pub fn open_checked(path: &str, load: bool, root: &str) -> Result<File, OpenFail> {
    open_checked_full(path, load, root, false, true, false)
}

/// (#656) The refusal for an unload whose file exists already.
pub fn exists_refusal(path: &str) -> OpenFail {
    violation(format!(
        "external-table path refused: the unload file {path:?} exists already; the driver does \
         not overwrite an existing file. Remove the file, choose a new name, or set the \
         connection option unload_overwrite = true or unload_timestamp = true (GH #656)"))
}

/// (#656, coordinator decision) Open `path` for a write that replaces the
/// file, with `local_data_dir` unset, without following a final symlink. The
/// overwrite option replaces the file itself, never the target of a link.
pub fn open_write_nofollow(path: &str) -> Result<File, OpenFail> {
    let link = || violation(format!(
        "external-table path refused: the unload file {path:?} is a symbolic link; the driver \
         does not follow a link for a write, also with unload_overwrite (GH #656)"));
    if std::fs::symlink_metadata(path).map(|m| m.file_type().is_symlink()).unwrap_or(false) {
        return Err(link());
    }
    let mut oo = OpenOptions::new();
    oo.create(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        oo.custom_flags(flags::O_NOFOLLOW | flags::O_NONBLOCK);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        oo.custom_flags(0x0020_0000);   // FILE_FLAG_OPEN_REPARSE_POINT
    }
    match oo.open(path) {
        Ok(f) => {
            clear_nonblock(&f).map_err(OpenFail::Io)?;
            // (#656 review) The OPENED handle must be a regular file or a
            // FIFO before any truncate or write (never a device).
            if !regular_or_fifo(&f) {
                return Err(violation(format!(
                    "external-table path refused: the unload file {path:?} is not a regular file or a FIFO (GH #656)")));
            }
            truncate_regular(&f).map_err(OpenFail::Io)?;
            Ok(f)
        }
        Err(_) if std::fs::symlink_metadata(path).map(|m| m.file_type().is_symlink()).unwrap_or(false) => Err(link()),
        Err(e) => Err(no_reader(path, &e).unwrap_or(OpenFail::Io(e))),
    }
}

fn regular_or_fifo(f: &File) -> bool {
    match f.metadata() {
        Ok(m) => {
            #[cfg(unix)]
            { use std::os::unix::fs::FileTypeExt; m.is_file() || m.file_type().is_fifo() }
            #[cfg(not(unix))]
            { m.is_file() }
        }
        Err(_) => false,
    }
}

/// (#656 review) Reopen an existing FIFO for an unload: no create, no
/// truncate, no symlink follow, and the OPENED handle must be a FIFO.
pub fn open_fifo_nofollow(path: &str) -> Result<File, OpenFail> {
    let mut oo = OpenOptions::new();
    oo.write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        oo.custom_flags(flags::O_NOFOLLOW | flags::O_NONBLOCK);
    }
    let f = oo.open(path).map_err(|e| no_reader(path, &e).unwrap_or_else(|| exists_refusal(path)))?;
    clear_nonblock(&f).map_err(OpenFail::Io)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        if f.metadata().map(|m| m.file_type().is_fifo()).unwrap_or(false) { return Ok(f); }
    }
    Err(exists_refusal(path))
}

#[cfg(test)]
thread_local! {
    /// Tests: a fixed stamp instead of the clock.
    pub static STAMP: std::cell::RefCell<Option<String>> = std::cell::RefCell::new(None);
}

/// (#656) The local time as YYYYMMDD-HHMMSS (no crate: localtime_r from
/// libc on Unix; UTC elsewhere).
pub fn local_stamp() -> String {
    #[cfg(test)]
    if let Some(s) = STAMP.with(|s| s.borrow().clone()) { return s; }
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64).unwrap_or(0);
    #[cfg(unix)]
    {
        // struct tm starts with nine ints (sec, min, hour, mday, mon, year, ...);
        // the padding covers tm_gmtoff and tm_zone on every libc.
        #[repr(C)]
        struct Tm { f: [i32; 9], _pad: [u64; 8] }
        extern "C" { fn localtime_r(t: *const i64, tm: *mut Tm) -> *mut Tm; }
        let mut tm = Tm { f: [0; 9], _pad: [0; 8] };
        // SAFETY: both pointers are valid for the call; tm is large enough.
        if !unsafe { localtime_r(&secs, &mut tm) }.is_null() {
            let f = tm.f;
            return format!("{:04}{:02}{:02}-{:02}{:02}{:02}", f[5] + 1900, f[4] + 1, f[3], f[2], f[1], f[0]);
        }
    }
    // UTC: days since the epoch to a civil date (Howard Hinnant's algorithm).
    let (d, r) = (secs.div_euclid(86400), secs.rem_euclid(86400));
    let z = d + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + if month <= 2 { 1 } else { 0 };
    format!("{year:04}{month:02}{day:02}-{:02}{:02}{:02}", r / 3600, r % 3600 / 60, r % 60)
}

/// (#656) True when `f` is the refusal from `exists_refusal`.
pub fn is_exists_refusal(f: &OpenFail) -> bool {
    matches!(f, OpenFail::Violation(m) if m.contains(EXISTS_MARK))
}
const EXISTS_MARK: &str = "exists already; the driver does";

/// (#656) True when `path` names a FIFO (not followed through a link).
pub fn is_fifo(path: &str) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        std::fs::symlink_metadata(path).map(|m| m.file_type().is_fifo()).unwrap_or(false)
    }
    #[cfg(not(unix))]
    { let _ = path; false }
}

/// (LOCAL_DATA_DIR LOGS OFF LINUX, review of jdbc #1117) True when a write
/// below a subdirectory of local_data_dir can be made safely here: Linux
/// with /proc/self/fd (walk_beneath) and macOS (openat). Elsewhere such a
/// write is refused (GH #122). Windows has its own way for the load
/// (WorkDir).
#[cfg_attr(windows, allow(dead_code))]
pub(crate) fn has_secure_walk() -> bool {
    #[cfg(target_os = "linux")]
    {
        #[cfg(test)]
        if test_hook::NO_PROC.with(|n| n.get()) { return false; }
        Path::new("/proc/self/fd").is_dir()
    }
    #[cfg(target_os = "macos")]
    { true }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    { false }
}

/// `open_checked`. With `exclusive` set, a write creates the file with
/// O_EXCL (#656): the server names the unload file, so it must never replace
/// a client file that exists. An existing FIFO still opens, because a reader
/// waits on it and it holds no data. `allow_fifo` false (a log file) counts
/// an existing FIFO as a taken name. `fifo_only` is the #656 FIFO reopen: no create, and
/// the OPENED handle must be a FIFO before any write or truncate.
pub fn open_checked_full(path: &str, load: bool, root: &str, exclusive: bool,
                         allow_fifo: bool, fifo_only: bool) -> Result<File, OpenFail> {
    let p = Path::new(path);

    // 1. a link at the final component
    if let Ok(m) = std::fs::symlink_metadata(p) {
        if m.file_type().is_symlink() {
            // (#656) For an exclusive open a link is a name that exists: the
            // log path then moves on to a fresh name.
            if exclusive && !load { return Err(exists_refusal(path)); }
            return Err(violation(format!(
                "external-table path refused: {path:?} is a symbolic link (GH #51); \
                 local_data_dir does not allow links to be followed")));
        }
    }

    // 2. open without following
    let mut oo = OpenOptions::new();
    // (#466) A write opens without append; step 7 truncates after the checks,
    // so a refused file (a hard link) keeps its content.
    if load { oo.read(true); }
    else if fifo_only { oo.write(true); }
    else if exclusive { oo.create_new(true).write(true); }
    else { oo.create(true).write(true); }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        oo.custom_flags(flags::O_NOFOLLOW | if load { 0 } else { flags::O_NONBLOCK });
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        oo.custom_flags(0x0020_0000);   // FILE_FLAG_OPEN_REPARSE_POINT
    }
    // (#98) On Linux, walk down from a descriptor of the canonical root with
    // O_NOFOLLOW on every directory component (through /proc/self/fd, so no
    // libc binding is needed). A directory swapped for a symlink after the
    // containment check then fails here, before the leaf is created.
    #[cfg(target_os = "linux")]
    let _walk = walk_beneath(path, root)?;
    #[cfg(target_os = "linux")]
    let open_at: &Path = match &_walk { Some((_, leaf)) => leaf.as_path(), None => p };
    #[cfg(not(target_os = "linux"))]
    let open_at: &Path = p;
    // (#122) Without a descriptor walk, a write below a subdirectory of the
    // root would be an open by name that follows a swapped directory and
    // creates the file outside the root. Refuse it; a file directly in the
    // root stays allowed. macOS walks with openat instead.
    #[cfg(target_os = "linux")]
    let no_walk = _walk.is_none();
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    let no_walk = true;
    #[cfg(not(target_os = "macos"))]
    if !load && no_walk && below_subdir(path, root)? {
        return Err(violation(format!(
            "external-table path refused: {path:?} is below a subdirectory of local_data_dir, \
             and this platform has no safe descriptor walk for a write there (GH #122); \
             write the file directly in local_data_dir")));
    }
    #[cfg(target_os = "macos")]
    let opened = darwin::open_beneath(path, root, load, exclusive)?;
    #[cfg(not(target_os = "macos"))]
    let opened = oo.open(open_at);
    #[cfg(target_os = "macos")]
    let _ = (&oo, open_at);
    let file = match opened {
        Ok(f) => f,
        Err(e) => {
            // ELOOP (or EMLINK on FreeBSD) from O_NOFOLLOW: a link appeared.
            if std::fs::symlink_metadata(p).map(|m| m.file_type().is_symlink()).unwrap_or(false) {
                return Err(violation(format!(
                    "external-table path refused: {path:?} is a symbolic link (GH #51); \
                     local_data_dir does not allow links to be followed")));
            }
            if !load { if let Some(r) = no_reader(path, &e) { return Err(r); } }
            if exclusive && e.kind() == io::ErrorKind::AlreadyExists {
                if allow_fifo && is_fifo(path) { return open_checked_full(path, load, root, false, false, true); }
                return Err(exists_refusal(path));
            }
            return Err(OpenFail::Io(e));
        }
    };

    if !load { clear_nonblock(&file).map_err(OpenFail::Io)?; }
    // 3. validate the OPENED handle
    let meta = file.metadata().map_err(OpenFail::Io)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{FileTypeExt, MetadataExt};
        let ft = meta.file_type();
        if ft.is_fifo() {
            // allowed
        } else if !ft.is_file() {
            return Err(violation(format!(
                "external-table path refused: the opened file {path:?} is not a regular file \
                 or a FIFO (GH #51)")));
        } else if meta.nlink() != 1 {
            return Err(violation(format!(
                "external-table path refused: the opened file {path:?} is a regular file with \
                 {} hard links (GH #51)", meta.nlink())));
        }
        // 4. the name still refers to the opened file
        match std::fs::symlink_metadata(p) {
            Ok(m) if !m.file_type().is_symlink() && m.dev() == meta.dev() && m.ino() == meta.ino() => {}
            _ => return Err(violation(format!(
                "external-table path refused: {path:?} changed between the check and the \
                 open (GH #51)"))),
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {   // FILE_ATTRIBUTE_REPARSE_POINT
            return Err(violation(format!(
                "external-table path refused: {path:?} is a reparse point (GH #51)")));
        }
        if !meta.is_file() {
            return Err(violation(format!(
                "external-table path refused: the opened file {path:?} is not a regular file (GH #51)")));
        }
        // The link count is not available on stable Rust: a hard link to an
        // outside file is not detected here. Documented limit.
    }
    #[cfg(not(any(unix, windows)))]
    { let _ = &meta; }

    // 5. canonical containment. Always for a load; best effort elsewhere on
    // Windows, where steps 3 and 4 cannot see a hard link.
    let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
    if load || cfg!(windows) {
        let real = std::fs::canonicalize(p).map_err(OpenFail::Io)?;
        if !real.starts_with(&real_root) {
            return Err(violation(format!(
                "external-table path refused: {path:?} resolves to {real:?}, outside the \
                 configured local_data_dir {real_root:?} (GH #51)")));
        }
    }

    // 6. (#98) The real path of the OPENED descriptor, for a write AND a
    // load. Steps 1-5 check names; a directory on the path swapped for a
    // symlink between the containment check and the open would redirect
    // the open outside the root. Nothing is deleted on a refusal: a file
    // the open created outside the root is not ours to unlink.
    if let Some(real) = fd_path(&file) {
        if !real.starts_with(&real_root) {
            return Err(violation(format!(
                "external-table path refused: the opened file {path:?} is {real:?}, outside \
                 the configured local_data_dir {real_root:?} (a directory on the path was \
                 swapped; GH #98)")));
        }
    }
    // 7. (#466) An unload replaces the file. Only after every check above.
    if fifo_only {
        #[cfg(unix)]
        {
            use std::os::unix::fs::FileTypeExt;
            if !file.metadata().map_err(OpenFail::Io)?.file_type().is_fifo() { return Err(exists_refusal(path)); }
        }
        #[cfg(not(unix))]
        return Err(exists_refusal(path));
    }
    if !load && !fifo_only { truncate_regular(&file).map_err(OpenFail::Io)?; }
    Ok(file)
}

/// (#466) Empty an opened regular file. A FIFO is left as it is.
pub fn truncate_regular(f: &File) -> io::Result<()> {
    if f.metadata()?.is_file() { f.set_len(0)?; }
    Ok(())
}

/// (#98) The real path of an open file, or None when the platform cannot
/// tell. Linux: /proc/self/fd/N. macOS: fcntl(F_GETPATH).
#[cfg(target_os = "linux")]
fn fd_path(f: &File) -> Option<std::path::PathBuf> {
    use std::os::unix::io::AsRawFd;
    std::fs::read_link(format!("/proc/self/fd/{}", f.as_raw_fd())).ok()
}

#[cfg(target_os = "macos")]
fn fd_path(f: &File) -> Option<std::path::PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::AsRawFd;
    extern "C" { fn fcntl(fd: i32, cmd: i32, ...) -> i32; }
    const F_GETPATH: i32 = 50;
    const MAXPATHLEN: usize = 1024;
    let mut buf = [0u8; MAXPATHLEN];
    // SAFETY: F_GETPATH writes at most MAXPATHLEN bytes, NUL included.
    let r = unsafe { fcntl(f.as_raw_fd(), F_GETPATH, buf.as_mut_ptr()) };
    if r == -1 { return None; }
    let n = buf.iter().position(|&b| b == 0)?;
    Some(std::path::PathBuf::from(std::ffi::OsStr::from_bytes(&buf[..n])))
}

#[cfg(windows)]
fn fd_path(f: &File) -> Option<std::path::PathBuf> {
    use std::os::windows::io::AsRawHandle;
    extern "system" {
        fn GetFinalPathNameByHandleW(h: *mut core::ffi::c_void, buf: *mut u16, n: u32, flags: u32) -> u32;
    }
    let mut buf = vec![0u16; 32768];
    // SAFETY: the buffer length is passed; the handle is live for the call.
    let n = unsafe { GetFinalPathNameByHandleW(f.as_raw_handle() as _, buf.as_mut_ptr(), buf.len() as u32, 0) };
    if n == 0 || n as usize >= buf.len() { return None; }
    let s = String::from_utf16_lossy(&buf[..n as usize]);
    // canonicalize() on Windows also returns the \\?\ form, so the prefix test matches.
    Some(std::path::PathBuf::from(s))
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn fd_path(_f: &File) -> Option<std::path::PathBuf> { None }

#[cfg(test)]
pub(crate) fn fd_path_for_test(f: &File) -> Option<std::path::PathBuf> { fd_path(f) }

/// (#98) Linux: open each directory of `path` below the canonical `root` with
/// O_NOFOLLOW, from a descriptor of the root. Returns the open parent
/// directory (keep it alive) and the leaf path relative to its descriptor,
/// or None when /proc is not available (the fd check in step 6 still runs).
#[cfg(target_os = "linux")]
fn walk_beneath(path: &str, root: &str) -> Result<Option<(File, std::path::PathBuf)>, OpenFail> {
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::AsRawFd;
    if !Path::new("/proc/self/fd").is_dir() { return Ok(None); }
    #[cfg(test)]
    if test_hook::NO_PROC.with(|n| n.get()) { return Ok(None); }
    let p = Path::new(path);
    let base = match p.file_name() { Some(b) => b, None => return Ok(None) };
    let parent = match p.parent() {
        Some(d) if !d.as_os_str().is_empty() => d.to_path_buf(),
        _ => std::path::PathBuf::from("."),
    };
    let swapped = || violation(format!(
        "external-table path refused: a directory on the path {path:?} is a symbolic link \
         or no longer lies inside local_data_dir (GH #98)"));
    let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
    let real_dir = std::fs::canonicalize(&parent).map_err(OpenFail::Io)?;
    let rel = real_dir.strip_prefix(&real_root).map_err(|_| swapped())?.to_path_buf();
    let mut dir = File::open(&real_root).map_err(OpenFail::Io)?;
    #[cfg(test)]
    test_hook::fire();
    let mut named = real_root.clone();
    for comp in rel.components() {
        named.push(comp.as_os_str());
        let next = Path::new(&format!("/proc/self/fd/{}", dir.as_raw_fd())).join(comp.as_os_str());
        // ELOOP's number differs by architecture, so look at the name instead.
        let d = OpenOptions::new().read(true).custom_flags(flags::O_NOFOLLOW).open(&next)
            .map_err(|e| match std::fs::symlink_metadata(&named) {
                Ok(m) if m.file_type().is_symlink() => swapped(),
                _ => OpenFail::Io(e),
            })?;
        if !d.metadata().map_err(OpenFail::Io)?.is_dir() { return Err(swapped()); }
        dir = d;
    }
    let leaf = Path::new(&format!("/proc/self/fd/{}", dir.as_raw_fd())).join(base);
    Ok(Some((dir, leaf)))
}

/// (#122) True when `path` lies below a subdirectory of the canonical root
/// (its canonical parent is not the root itself).
#[cfg_attr(target_os = "macos", allow(dead_code))]
fn below_subdir(path: &str, root: &str) -> Result<bool, OpenFail> {
    let parent = match Path::new(path).parent() {
        Some(d) if !d.as_os_str().is_empty() => d.to_path_buf(),
        _ => std::path::PathBuf::from("."),
    };
    let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
    let real_dir = std::fs::canonicalize(&parent).map_err(OpenFail::Io)?;
    Ok(real_dir != real_root)
}

/// (#122) macOS has no /proc/self/fd, so walk with openat(2) from a
/// descriptor of the canonical root, O_NOFOLLOW on every component. The
/// constants are the Darwin values from <sys/fcntl.h>; they are the same on
/// x86_64 and arm64.
#[cfg(target_os = "macos")]
mod darwin {
    use super::{violation, OpenFail};
    use std::ffi::CString;
    use std::fs::File;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::{AsRawFd, FromRawFd};
    use std::path::Path;

    const O_RDONLY: i32 = 0x0000;
    const O_WRONLY: i32 = 0x0001;
    const O_APPEND: i32 = 0x0008;
    const O_NOFOLLOW: i32 = 0x0100;
    const O_CREAT: i32 = 0x0200;
    const O_EXCL: i32 = 0x0800;
    const O_DIRECTORY: i32 = 0x0010_0000;
    const O_CLOEXEC: i32 = 0x0100_0000;

    extern "C" {
        fn openat(fd: i32, path: *const std::os::raw::c_char, oflag: i32, ...) -> i32;
    }

    fn at(dir: &File, name: &std::ffi::OsStr, flags: i32) -> std::io::Result<File> {
        let c = CString::new(name.as_bytes()).map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidInput))?;
        // SAFETY: dir is a live descriptor, c is NUL-terminated, the mode is
        // passed as the variadic third argument (used only with O_CREAT).
        let fd = unsafe { openat(dir.as_raw_fd(), c.as_ptr(), flags, 0o666 as std::os::raw::c_uint) };
        if fd < 0 { return Err(std::io::Error::last_os_error()); }
        // SAFETY: fd is a new descriptor that nothing else owns.
        Ok(unsafe { File::from_raw_fd(fd) })
    }

    pub fn open_beneath(path: &str, root: &str, load: bool, exclusive: bool) -> Result<std::io::Result<File>, OpenFail> {
        let p = Path::new(path);
        let base = match p.file_name() { Some(b) => b, None => return Ok(File::open(p)) };
        let parent = match p.parent() {
            Some(d) if !d.as_os_str().is_empty() => d.to_path_buf(),
            _ => std::path::PathBuf::from("."),
        };
        let swapped = || violation(format!(
            "external-table path refused: a directory on the path {path:?} is a symbolic link \
             or no longer lies inside local_data_dir (GH #122)"));
        let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
        let real_dir = std::fs::canonicalize(&parent).map_err(OpenFail::Io)?;
        let rel = real_dir.strip_prefix(&real_root).map_err(|_| swapped())?.to_path_buf();
        let mut dir = File::open(&real_root).map_err(OpenFail::Io)?;
        #[cfg(test)]
        super::test_hook::fire();
        for comp in rel.components() {
            dir = at(&dir, comp.as_os_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                .map_err(|_| swapped())?;
        }
        let leaf = if load { O_RDONLY | O_NOFOLLOW | O_CLOEXEC }
                   else { O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | super::flags::O_NONBLOCK
                          | if exclusive { O_EXCL } else { 0 } };   // #656
        Ok(at(&dir, base, leaf))
    }
}

/// Test-only hook: runs inside `walk_beneath` after the parent has been
/// resolved, so a test can swap a directory in the race window.
#[cfg(all(test, any(target_os = "linux", target_os = "macos")))]
pub(crate) mod test_hook {
    use std::cell::RefCell;
    thread_local! { pub static HOOK: RefCell<Option<Box<dyn FnOnce()>>> = RefCell::new(None); }
    // (#122) Linux tests: act as if /proc/self/fd were absent.
    thread_local! { pub static NO_PROC: std::cell::Cell<bool> = std::cell::Cell::new(false); }
    pub fn fire() { HOOK.with(|h| if let Some(f) = h.borrow_mut().take() { f() }); }
}

/// (review of PR #1127, GH #122 for the bulk load) Windows: the open work
/// directory of one load under `local_data_dir`.
///
/// Windows has no safe descriptor walk for a write below a subdirectory of
/// the root by NAME, so `open_checked_full` refuses such a write. The work
/// directory of a load is such a subdirectory, and the server writes its
/// log (with the bad rows) there. The driver created that directory, so it
/// keeps a handle of it here and creates each log file RELATIVE to the
/// handle: `NtCreateFile` with `RootDirectory` and one name component, as
/// openat(2) does on Unix. No directory name is resolved again, so a
/// directory swapped for a junction cannot redirect the create. The handle
/// denies `FILE_SHARE_DELETE`: nobody can rename or remove the directory
/// while the load runs.
#[cfg(windows)]
#[derive(Debug)]
pub(crate) struct WorkDir { dir: File }

#[cfg(windows)]
mod nt {
    use core::ffi::c_void;
    #[repr(C)]
    pub struct UnicodeString { pub length: u16, pub maximum_length: u16, pub buffer: *mut u16 }
    #[repr(C)]
    pub struct ObjectAttributes {
        pub length: u32,
        pub root_directory: *mut c_void,
        pub object_name: *const UnicodeString,
        pub attributes: u32,
        pub security_descriptor: *mut c_void,
        pub security_quality_of_service: *mut c_void,
    }
    /// The first member is a union of NTSTATUS and a pointer.
    #[repr(C)]
    pub struct IoStatusBlock { pub status: usize, pub information: usize }
    #[link(name = "ntdll")]
    extern "system" {
        #[allow(clippy::too_many_arguments)]
        pub fn NtCreateFile(handle: *mut *mut c_void, access: u32, oa: *const ObjectAttributes,
                            iosb: *mut IoStatusBlock, allocation: *const i64, attributes: u32, share: u32,
                            disposition: u32, options: u32, ea: *mut c_void, ea_len: u32) -> i32;
        pub fn RtlNtStatusToDosError(status: i32) -> u32;
    }
    pub const OBJ_CASE_INSENSITIVE: u32 = 0x40;
    /// FILE_GENERIC_WRITE (with SYNCHRONIZE) and FILE_READ_ATTRIBUTES.
    pub const ACCESS: u32 = 0x0012_0116 | 0x80;
    pub const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    pub const FILE_SHARE_READ: u32 = 1;
    /// Create a new file; fail when the name exists.
    pub const FILE_CREATE: u32 = 2;
    pub const FILE_SYNCHRONOUS_IO_NONALERT: u32 = 0x20;
    pub const FILE_NON_DIRECTORY_FILE: u32 = 0x40;
    pub const FILE_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
    pub const STATUS_OBJECT_NAME_COLLISION: i32 = 0xC000_0035_u32 as i32;
}

#[cfg(windows)]
impl WorkDir {
    /// Open the work directory `dir` that the driver created inside `root`,
    /// and check the OPENED handle: a directory, not a reparse point, and
    /// its real path is `dir` inside the canonical root.
    pub(crate) fn open(dir: &Path, root: &str) -> Result<WorkDir, OpenFail> {
        use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
        // FILE_LIST_DIRECTORY, FILE_ADD_FILE, FILE_TRAVERSE,
        // FILE_READ_ATTRIBUTES, SYNCHRONIZE.
        const ACCESS: u32 = 0x1 | 0x2 | 0x20 | 0x80 | 0x0010_0000;
        // FILE_SHARE_READ | FILE_SHARE_WRITE: no FILE_SHARE_DELETE, so the
        // directory cannot be renamed or removed while the handle is open.
        const SHARE: u32 = 0x1 | 0x2;
        // FILE_FLAG_BACKUP_SEMANTICS (a directory) | FILE_FLAG_OPEN_REPARSE_POINT.
        const FLAGS: u32 = 0x0200_0000 | 0x0020_0000;
        let f = OpenOptions::new().access_mode(ACCESS).share_mode(SHARE).custom_flags(FLAGS)
            .open(dir).map_err(OpenFail::Io)?;
        let meta = f.metadata().map_err(OpenFail::Io)?;
        if meta.file_attributes() & 0x400 != 0 || !meta.is_dir() {
            return Err(violation(format!(
                "external-table path refused: the work directory {dir:?} is not a plain directory (GH #122)")));
        }
        let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
        let want = std::fs::canonicalize(dir).map_err(OpenFail::Io)?;
        match fd_path(&f) {
            Some(real) if real == want && real.starts_with(&real_root) && real != real_root => {}
            real => return Err(violation(format!(
                "external-table path refused: the opened work directory {dir:?} is {real:?}, not a \
                 directory inside local_data_dir {real_root:?} (GH #122)"))),
        }
        Ok(WorkDir { dir: f })
    }

    /// Create the new file `leaf` in the work directory, relative to the
    /// handle. `leaf` is one plain name: no separator, no stream (':'), not
    /// "." or "..". A name that exists gives `exists_refusal`, so the log
    /// moves on to a fresh name (#656).
    pub(crate) fn create(&self, leaf: &str) -> Result<File, OpenFail> {
        use std::os::windows::fs::MetadataExt;
        use std::os::windows::io::{AsRawHandle, FromRawHandle};
        if leaf.is_empty() || leaf == "." || leaf == ".."
            || leaf.chars().any(|c| matches!(c, '\\' | '/' | ':' | '\0')) {
            return Err(violation(format!(
                "external-table path refused: the log name {leaf:?} is not one plain file name (GH #122)")));
        }
        let mut name: Vec<u16> = leaf.encode_utf16().collect();
        let bytes = u16::try_from(name.len() * 2).map_err(|_| violation(format!(
            "external-table path refused: the log name {leaf:?} is too long (GH #122)")))?;
        let us = nt::UnicodeString { length: bytes, maximum_length: bytes, buffer: name.as_mut_ptr() };
        let oa = nt::ObjectAttributes {
            length: std::mem::size_of::<nt::ObjectAttributes>() as u32,
            root_directory: self.dir.as_raw_handle() as _,
            object_name: &us,
            attributes: nt::OBJ_CASE_INSENSITIVE,
            security_descriptor: std::ptr::null_mut(),
            security_quality_of_service: std::ptr::null_mut(),
        };
        let mut iosb = nt::IoStatusBlock { status: 0, information: 0 };
        let mut h: *mut core::ffi::c_void = std::ptr::null_mut();
        // SAFETY: every pointer points to a live local value for the call;
        // the name buffer outlives it; the directory handle is open.
        let status = unsafe {
            nt::NtCreateFile(&mut h, nt::ACCESS, &oa, &mut iosb, std::ptr::null(), nt::FILE_ATTRIBUTE_NORMAL,
                             nt::FILE_SHARE_READ, nt::FILE_CREATE,
                             nt::FILE_NON_DIRECTORY_FILE | nt::FILE_SYNCHRONOUS_IO_NONALERT
                             | nt::FILE_OPEN_REPARSE_POINT,
                             std::ptr::null_mut(), 0)
        };
        if status == nt::STATUS_OBJECT_NAME_COLLISION { return Err(exists_refusal(leaf)); }
        if status < 0 {
            // SAFETY: a pure conversion of a status code.
            let code = unsafe { nt::RtlNtStatusToDosError(status) };
            return Err(OpenFail::Io(io::Error::from_raw_os_error(code as i32)));
        }
        // SAFETY: NtCreateFile succeeded, so `h` is a new handle that we own.
        let file = unsafe { File::from_raw_handle(h as _) };
        let meta = file.metadata().map_err(OpenFail::Io)?;
        if meta.file_attributes() & 0x400 != 0 || !meta.is_file() {
            return Err(violation(format!(
                "external-table path refused: the created log {leaf:?} is not a regular file (GH #122)")));
        }
        Ok(file)
    }
}

/// (GH #122, review of PR #1127) The open work directory of a Windows load.
#[cfg(all(test, windows))]
mod workdir_tests {
    use super::*;
    use std::io::Write;

    fn root(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("sw-wd-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("work")).unwrap();
        d
    }

    /// A log is created in the directory through the handle; a name that
    /// exists is the #656 refusal; a name that is not one plain component is
    /// refused; the directory cannot be renamed or removed while it is open.
    #[test]
    fn creates_relative_to_the_open_directory() {
        let r = root("rel");
        let work = r.join("work");
        let wd = WorkDir::open(&work, r.to_str().unwrap()).unwrap();
        let mut f = wd.create("T.nzlog").unwrap();
        f.write_all(b"bad row").unwrap();
        drop(f);
        assert_eq!(std::fs::read(work.join("T.nzlog")).unwrap(), b"bad row");
        assert!(is_exists_refusal(&wd.create("T.nzlog").unwrap_err()), "an existing name must be the #656 refusal");
        for bad in ["", ".", "..", r"..\x", "a/b", r"a\b", "a:stream", "a\0b"] {
            assert!(matches!(wd.create(bad), Err(OpenFail::Violation(_))), "{bad:?} must be refused");
        }
        assert!(!r.join("x").exists() && !r.join("b").exists(), "a refused name created a file");
        assert!(std::fs::rename(&work, r.join("moved")).is_err(), "the open work directory was renamed");
        assert!(std::fs::remove_dir_all(&work).is_err() || work.exists(), "the open work directory was removed");
        drop(wd);
        std::fs::rename(&work, r.join("moved")).expect("after the close, the rename works");
        let _ = std::fs::remove_dir_all(&r);
    }

    /// The root itself, a directory outside the root and a junction are not
    /// a work directory.
    #[test]
    fn refuses_a_directory_that_is_not_the_work_directory() {
        let r = root("ref");
        let other = root("refo");
        let rs = r.to_str().unwrap();
        assert!(matches!(WorkDir::open(&r, rs), Err(OpenFail::Violation(_))), "the root itself");
        assert!(matches!(WorkDir::open(&other.join("work"), rs), Err(OpenFail::Violation(_))), "outside the root");
        let link = r.join("junction");
        let made = std::process::Command::new("cmd").args(["/C", "mklink", "/J"]).arg(&link).arg(other.join("work"))
            .output().map(|o| o.status.success()).unwrap_or(false);
        if made {
            assert!(matches!(WorkDir::open(&link, rs), Err(OpenFail::Violation(_))), "a junction");
            std::fs::remove_dir(&link).unwrap();
        } else {
            eprintln!("SKIP: mklink /J failed; the junction case did not run");
        }
        let _ = std::fs::remove_dir_all(&r);
        let _ = std::fs::remove_dir_all(&other);
    }
}
