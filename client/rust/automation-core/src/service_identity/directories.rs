//! Descriptor-only lookups for the Linux service. A DynamicUser unit can use
//! openat and statx even when its syscall filter does not provide openat2.
use crate::{AutomationError, Result};
use cap_std::fs::{Dir, File};
use rustix::fd::{AsFd, AsRawFd};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags, StatxFlags};
use std::{ffi::OsStr, io::Read, os::unix::ffi::OsStrExt, path::Path};

pub(crate) fn requires_component_lookup() -> bool {
    static FILTERED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *FILTERED.get_or_init(|| {
        matches!(
            fs::openat2(
                fs::CWD,
                ".",
                OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
                Mode::empty(),
                fs::ResolveFlags::NO_SYMLINKS
            ),
            Err(rustix::io::Errno::NOSYS)
        )
    })
}

fn invalid() -> AutomationError {
    AutomationError::Invalid("invalid private service path")
}

fn component(raw: &[u8]) -> Result<&OsStr> {
    if raw.is_empty() || raw == b"." || raw == b".." || raw.contains(&b'/') {
        return Err(invalid());
    }
    Ok(OsStr::from_bytes(raw))
}

fn mount(fd: impl AsFd) -> Result<u64> {
    match fs::statx(&fd, "", AtFlags::EMPTY_PATH, StatxFlags::MNT_ID) {
        Ok(stat) if StatxFlags::from_bits_retain(stat.stx_mask).contains(StatxFlags::MNT_ID) => {
            return Ok(stat.stx_mnt_id);
        }
        Ok(_) | Err(rustix::io::Errno::NOSYS | rustix::io::Errno::INVAL) => {}
        Err(error) => return Err(std::io::Error::from(error).into()),
    }
    // Older kernels expose the same mount ID for the held descriptor through
    // fdinfo. The procfs helper verifies its mount and directory ownership.
    let fdinfo = rustix_linux_procfs::proc_self_fdinfo_fd(&fd).map_err(std::io::Error::from)?;
    let mut fields = String::new();
    std::fs::File::from(fdinfo).take(4097).read_to_string(&mut fields)?;
    if fields.len() > 4096 {
        return Err(invalid());
    }
    fields.lines().find_map(|line| line.strip_prefix("mnt_id:")?.trim().parse::<u64>().ok())
        .filter(|id| *id != 0).ok_or_else(invalid)
}

/// Ancestor mounts are allowed when selecting the original state or socket
/// directory. Each component is held open and must actually be a directory.
pub(crate) fn absolute(path: &Path) -> Result<Dir> {
    let raw = path.as_os_str().as_bytes();
    if raw.len() > 4096 || raw.len() < 2 || raw[0] != b'/' {
        return Err(invalid());
    }
    if !requires_component_lookup() {
        let fd = fs::openat2(
            fs::CWD,
            path,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::empty(),
            fs::ResolveFlags::NO_SYMLINKS | fs::ResolveFlags::NO_MAGICLINKS,
        )
        .map_err(std::io::Error::from)?;
        for part in raw[1..].split(|b| *b == b'/') {
            component(part)?;
        }
        return Ok(Dir::from_std_file(fd.into()));
    }
    let flags = OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW;
    let mut fd = fs::open("/", flags, Mode::empty()).map_err(std::io::Error::from)?;
    for part in raw[1..].split(|b| *b == b'/') {
        let ancestor = fs::fstat(&fd).map_err(std::io::Error::from)?;
        if (ancestor.st_uid != 0 && ancestor.st_uid != rustix::process::geteuid().as_raw())
            || ancestor.st_mode & 0o022 != 0
        {
            return Err(invalid());
        }
        fd = fs::openat(&fd, component(part)?, flags, Mode::empty())
            .map_err(std::io::Error::from)?;
    }
    let readable = fs::openat(
        &fd,
        ".",
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(std::io::Error::from)?;
    Ok(Dir::from_std_file(readable.into()))
}

pub(crate) fn child(parent: &Dir, name: &str) -> Result<Dir> {
    let fd = fs::openat(
        parent,
        component(name.as_bytes())?,
        OFlags::DIRECTORY | OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(std::io::Error::from)?;
    if mount(parent)? != mount(&fd)? {
        return Err(invalid());
    }
    Ok(Dir::from_std_file(fd.into()))
}

/// Pin and classify the leaf before opening it for I/O. The procfs helper
/// verifies the proc mount and process-owned fd directory. An attacker cannot
/// substitute a same-device bind mount, symlink, FIFO or device for the leaf.
pub(crate) fn read(parent: &Dir, name: &Path) -> Result<File> {
    let held = fs::openat(
        parent,
        component(name.as_os_str().as_bytes())?,
        OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(std::io::Error::from)?;
    let info = fs::fstat(&held).map_err(std::io::Error::from)?;
    if FileType::from_raw_mode(info.st_mode) != FileType::RegularFile
        || mount(parent)? != mount(&held)?
    {
        return Err(invalid());
    }
    let fds = rustix_linux_procfs::proc_self_fd().map_err(std::io::Error::from)?;
    let fd = fs::openat(
        fds,
        held.as_raw_fd().to_string(),
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
    )
    .map_err(std::io::Error::from)?;
    let actual = fs::fstat(&fd).map_err(std::io::Error::from)?;
    if info.st_ino == 0
        || info.st_dev != actual.st_dev
        || info.st_ino != actual.st_ino
        || mount(&held)? != mount(&fd)?
    {
        return Err(invalid());
    }
    Ok(File::from_std(fd.into()))
}

pub(crate) fn create(parent: &Dir, name: &Path) -> Result<File> {
    let fd = fs::openat(
        parent,
        component(name.as_os_str().as_bytes())?,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::RUSR | Mode::WUSR,
    )
    .map_err(std::io::Error::from)?;
    if mount(parent)? != mount(&fd)? {
        return Err(invalid());
    }
    Ok(File::from_std(fd.into()))
}
