//! CRC-framed, bounded journal: exact VT/resize replay, private single-writer state.
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{self, IoSlice, Read, Seek, SeekFrom, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

const LIMIT: u64 = 256 * 1024 * 1024;
#[derive(Serialize, Deserialize)]
pub struct Metadata {
    pub command: Vec<String>,
    pub cwd: PathBuf,
    pub schema: u32,
}
pub struct Store {
    pub directory: PathBuf,
    file: File,
    _lock: File,
    pub metadata: Metadata,
    pub recovered_tail: bool,
    pub bytes: u64,
    pub records: u64,
}

fn private_file(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.nlink() != 1
        || metadata.permissions().mode() & 0o077 != 0
    {
        return Err(io::Error::other(
            "state file must be private, regular, owned, with one link",
        ));
    }
    Ok(file)
}

impl Store {
    pub fn open(path: &Path, command: &[String]) -> io::Result<Self> {
        match fs::DirBuilder::new().mode(0o700).create(path) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
        let meta = fs::symlink_metadata(path)?;
        if !meta.is_dir() || meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o077 != 0 {
            return Err(io::Error::other(
                "state directory must be owned and mode 0700",
            ));
        }
        let lock = private_file(&path.join("owner.lock"))?;
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(io::Error::other("another daemon owns this session"));
        }
        let metadata_path = path.join("session.json");
        let metadata = if metadata_path.exists() {
            let file = private_file(&metadata_path)?;
            if file.metadata()?.len() > 65536 {
                return Err(io::Error::other("metadata too large"));
            }
            let saved: Metadata = serde_json::from_reader(file)?;
            if saved.schema != 1 || saved.command != command || !saved.cwd.is_dir() {
                return Err(io::Error::other(
                    "session command/schema/cwd mismatch; choose a fresh state directory",
                ));
            }
            saved
        } else {
            Metadata {
                command: command.to_vec(),
                cwd: std::env::current_dir()?,
                schema: 1,
            }
        };
        let mut file = private_file(&path.join("terminal.journal"))?;
        if file.metadata()?.len() == 0 {
            file.write_all(b"CCJ1\n")?;
            file.sync_all()?;
        }
        let mut store = Self {
            directory: path.to_owned(),
            bytes: file.metadata()?.len(),
            file,
            _lock: lock,
            metadata,
            recovered_tail: false,
            records: 0,
        };
        if store.bytes > LIMIT {
            return Err(io::Error::other("journal exceeds 256 MiB"));
        }
        store.save_metadata()?;
        Ok(store)
    }
    pub fn replay(&mut self, mut event: impl FnMut(u8, &[u8]) -> io::Result<()>) -> io::Result<()> {
        self.records = 0;
        self.file.seek(SeekFrom::Start(0))?;
        let mut magic = [0; 5];
        self.file.read_exact(&mut magic)?;
        if &magic != b"CCJ1\n" {
            return Err(io::Error::other("unknown journal"));
        }
        let mut offset = 5;
        while offset < self.bytes {
            let mut header = [0; 9];
            if self.bytes - offset < 9 {
                self.recovered_tail = true;
                break;
            }
            self.file.read_exact(&mut header)?;
            let len = u32::from_le_bytes(header[1..5].try_into().unwrap()) as usize;
            if len > 65536 || !matches!(header[0], 1 | 2) {
                return Err(io::Error::other("invalid journal record"));
            }
            if self.bytes - offset - 9 < len as u64 {
                self.recovered_tail = true;
                break;
            }
            let mut data = vec![0; len];
            self.file.read_exact(&mut data)?;
            let mut hash = crc32fast::Hasher::new();
            hash.update(&header[..5]);
            hash.update(&data);
            if hash.finalize() != u32::from_le_bytes(header[5..9].try_into().unwrap()) {
                return Err(io::Error::other("journal checksum mismatch"));
            }
            event(header[0], &data)?;
            self.records += 1;
            offset += 9 + len as u64;
        }
        if self.recovered_tail {
            self.file.set_len(offset)?;
            self.file.sync_all()?;
            self.bytes = offset;
        }
        self.file.seek(SeekFrom::End(0))?;
        Ok(())
    }
    pub fn append(&mut self, kind: u8, data: &[u8]) -> io::Result<()> {
        if data.len() > 65536 || self.bytes + 9 + data.len() as u64 > LIMIT {
            return Err(io::Error::other(
                "journal size limit reached; session stopped rather than losing recovery state",
            ));
        }
        let mut header = [0; 9];
        header[0] = kind;
        header[1..5].copy_from_slice(&(data.len() as u32).to_le_bytes());
        let mut hash = crc32fast::Hasher::new();
        hash.update(&header[..5]);
        hash.update(data);
        header[5..].copy_from_slice(&hash.finalize().to_le_bytes());
        let mut parts = [IoSlice::new(&header), IoSlice::new(data)];
        let mut remaining = &mut parts[..];
        while !remaining.is_empty() {
            match self.file.write_vectored(remaining) {
                Ok(0) => {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "journal write stopped",
                    ))
                }
                Ok(n) => IoSlice::advance_slices(&mut remaining, n),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
        self.bytes += 9 + data.len() as u64;
        self.records += 1;
        Ok(())
    }
    pub fn sync(&self) -> io::Result<()> {
        self.file.sync_data()
    }
    pub fn sync_handle(&self) -> io::Result<File> {
        self.file.try_clone()
    }
    pub fn save_metadata(&mut self) -> io::Result<()> {
        self.atomic("session.json", &serde_json::to_vec(&self.metadata)?)
    }
    pub fn atomic(&self, name: &str, data: &[u8]) -> io::Result<()> {
        let temporary = self
            .directory
            .join(format!(".{name}.{}.tmp", std::process::id()));
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)?;
        file.write_all(data)?;
        file.sync_all()?;
        fs::rename(temporary, self.directory.join(name))?;
        File::open(&self.directory)?.sync_all()
    }
}
