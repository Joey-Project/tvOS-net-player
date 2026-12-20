use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Component, Path, PathBuf},
    sync::{Mutex, RwLock},
};

use serde::{Deserialize, Serialize};

const MAX_DIRECTORIES: usize = 16;
const MAX_PATH_BYTES: usize = 4096;
const MAX_FILE_BYTES: u64 = 128 * 1024;

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct MediaDirectorySettingsSnapshot {
    pub(crate) revision: u64,
    pub(crate) directories: Vec<PathBuf>,
}

#[derive(Debug)]
pub(crate) enum MediaDirectorySettingsError {
    Invalid,
    StaleRevision,
    Persistence,
}

pub(crate) struct MediaDirectorySettingsStore {
    path: PathBuf,
    bases: Vec<PathBuf>,
    pinned: Vec<PathBuf>,
    writable: PathBuf,
    writer: Mutex<()>,
    current: RwLock<MediaDirectorySettingsSnapshot>,
}

impl MediaDirectorySettingsStore {
    pub(crate) fn load(
        path: PathBuf,
        bases: Vec<PathBuf>,
        pinned: Vec<PathBuf>,
        writable: PathBuf,
    ) -> io::Result<Self> {
        let snapshot = read_snapshot(&path)?.unwrap_or_default();
        let store = Self {
            path,
            bases,
            pinned,
            writable,
            writer: Mutex::new(()),
            current: RwLock::new(MediaDirectorySettingsSnapshot::default()),
        };
        store
            .validate(&snapshot.directories, &snapshot.directories)
            .map_err(|_| invalid_file())?;
        *store
            .current
            .write()
            .expect("media directory lock poisoned") = snapshot;
        Ok(store)
    }

    pub(crate) fn snapshot(&self) -> MediaDirectorySettingsSnapshot {
        self.current
            .read()
            .expect("media directory lock poisoned")
            .clone()
    }

    pub(crate) fn allowed_base_dirs(&self) -> &[PathBuf] {
        &self.bases
    }

    pub(crate) fn update(
        &self,
        expected_revision: u64,
        directories: Vec<PathBuf>,
    ) -> Result<MediaDirectorySettingsSnapshot, MediaDirectorySettingsError> {
        use MediaDirectorySettingsError::{Persistence, StaleRevision};
        let _writer = self.writer.lock().map_err(|_| Persistence)?;
        let previous = self.snapshot();
        if previous.revision != expected_revision {
            return Err(StaleRevision);
        }
        self.validate(&directories, &previous.directories)?;
        let next = MediaDirectorySettingsSnapshot {
            revision: previous.revision.checked_add(1).ok_or(Persistence)?,
            directories,
        };
        persist(&self.path, &next).map_err(|_| Persistence)?;
        *self.current.write().expect("media directory lock poisoned") = next.clone();
        Ok(next)
    }

    fn validate(
        &self,
        directories: &[PathBuf],
        previously_allowed: &[PathBuf],
    ) -> Result<(), MediaDirectorySettingsError> {
        use MediaDirectorySettingsError::Invalid;
        if directories.len() > MAX_DIRECTORIES {
            return Err(Invalid);
        }
        for (index, path) in directories.iter().enumerate() {
            if !path.is_absolute()
                || path.as_os_str().as_encoded_bytes().len() > MAX_PATH_BYTES
                || path
                    .components()
                    .any(|part| matches!(part, Component::ParentDir))
                || !self.bases.iter().any(|base| path.starts_with(base))
                || crate::config::paths_overlap(&self.writable, path)
                || self
                    .pinned
                    .iter()
                    .chain(&directories[..index])
                    .any(|other| crate::config::paths_overlap(other, path))
            {
                return Err(Invalid);
            }
            match fs::symlink_metadata(path) {
                Ok(metadata) if metadata.is_dir() => {
                    if fs::canonicalize(path).as_deref().ok() != Some(path.as_path()) {
                        return Err(Invalid);
                    }
                }
                Err(error)
                    if error.kind() == io::ErrorKind::NotFound
                        && previously_allowed.contains(path) => {}
                _ => return Err(Invalid),
            }
        }
        Ok(())
    }
}

fn read_snapshot(path: &Path) -> io::Result<Option<MediaDirectorySettingsSnapshot>> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC);
    }
    let file = match options.open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    if !file.metadata()?.is_file() {
        return Err(invalid_file());
    }
    let mut bytes = Vec::new();
    file.take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(invalid_file());
    }
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|_| invalid_file())
}

fn persist(path: &Path, snapshot: &MediaDirectorySettingsSnapshot) -> io::Result<()> {
    let parent = path.parent().ok_or_else(invalid_file)?;
    fs::create_dir_all(parent)?;
    if !fs::symlink_metadata(parent)?.is_dir() {
        return Err(invalid_file());
    }
    match fs::symlink_metadata(path) {
        Ok(metadata) if !metadata.is_file() => return Err(invalid_file()),
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let bytes = serde_json::to_vec(snapshot).map_err(|_| invalid_file())?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(invalid_file());
    }
    let temporary = parent.join(format!(
        ".media-directory-settings-{}.tmp",
        uuid::Uuid::new_v4()
    ));
    let result = (|| {
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, path)?;
        if let Ok(directory) = File::open(parent) {
            let _ = directory.sync_all();
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

fn invalid_file() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "invalid media directory settings",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_selections_survive_restart_with_a_missing_mount() {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path().canonicalize().unwrap();
        let base = root.join("share");
        let directory = base.join("media");
        let state = root.join("state/settings.json");
        fs::create_dir_all(&directory).unwrap();
        let load = || {
            MediaDirectorySettingsStore::load(
                state.clone(),
                vec![base.clone()],
                vec![],
                root.join("managed"),
            )
            .unwrap()
        };
        let saved = load().update(0, vec![directory.clone()]).unwrap();
        assert_eq!(1, saved.revision);
        fs::remove_dir(&directory).unwrap();
        fs::remove_dir(&base).unwrap();
        let restored = load().snapshot();
        assert_eq!(saved.revision, restored.revision);
        assert_eq!(vec![directory], restored.directories);
    }
}
