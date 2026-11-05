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
mod flags {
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
}

fn violation(msg: String) -> OpenFail { OpenFail::Violation(msg) }

/// Open `path` for a load (`load` true, read) or an unload/log (append,
/// create) under the allowed directory `root`. Call only when `local_data_dir`
/// is set.
pub fn open_checked(path: &str, load: bool, root: &str) -> Result<File, OpenFail> {
    let p = Path::new(path);

    // 1. a link at the final component
    if let Ok(m) = std::fs::symlink_metadata(p) {
        if m.file_type().is_symlink() {
            return Err(violation(format!(
                "external-table path refused: {path:?} is a symbolic link (GH #51); \
                 local_data_dir does not allow links to be followed")));
        }
    }

    // 2. open without following
    let mut oo = OpenOptions::new();
    if load { oo.read(true); } else { oo.create(true).append(true); }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        oo.custom_flags(flags::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        oo.custom_flags(0x0020_0000);   // FILE_FLAG_OPEN_REPARSE_POINT
    }
    let file = match oo.open(p) {
        Ok(f) => f,
        Err(e) => {
            // ELOOP (or EMLINK on FreeBSD) from O_NOFOLLOW: a link appeared.
            if std::fs::symlink_metadata(p).map(|m| m.file_type().is_symlink()).unwrap_or(false) {
                return Err(violation(format!(
                    "external-table path refused: {path:?} is a symbolic link (GH #51); \
                     local_data_dir does not allow links to be followed")));
            }
            return Err(OpenFail::Io(e));
        }
    };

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
    if load || cfg!(windows) {
        let real_root = std::fs::canonicalize(root).map_err(OpenFail::Io)?;
        let real = std::fs::canonicalize(p).map_err(OpenFail::Io)?;
        if !real.starts_with(&real_root) {
            return Err(violation(format!(
                "external-table path refused: {path:?} resolves to {real:?}, outside the \
                 configured local_data_dir {real_root:?} (GH #51)")));
        }
    }
    Ok(file)
}
