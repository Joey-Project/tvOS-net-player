use std::{
    collections::{HashMap, HashSet},
    io,
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    sync::{Arc, Mutex as StdMutex, Weak},
    time::Duration,
};

use prost::Message;
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore},
    time::timeout,
};
use tonic::Status;

use crate::{
    generated::tvos_net_player::v1::{
        ListLocalMediaEntriesRequest, ListMediaDirectoryChildrenRequest,
        ListMediaDirectoryChildrenResponse, MediaDirectoryChild, MediaDirectorySettingsSnapshot,
        UpdateMediaDirectorySettingsRequest,
    },
    media_directory_browser::{self, LocalMediaEntryCandidate},
    media_directory_settings::{MediaDirectorySettingsError, MediaDirectorySettingsStore},
};

const MAX_REQUEST_BYTES: usize = 64 * 1024;
const ADMISSION_TIMEOUT: Duration = Duration::from_secs(1);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const BROWSE_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_CONCURRENT_BROWSES_PER_ROOT: usize = 2;
const MAX_CONCURRENT_LOCAL_MEDIA_BROWSES: usize = 8;

pub(crate) struct LocalMediaBrowsePage {
    pub(crate) entries: Vec<LocalMediaEntryCandidate>,
    pub(crate) next_after_name: Option<String>,
    pub(crate) _root_permit: OwnedSemaphorePermit,
    pub(crate) _global_permit: OwnedSemaphorePermit,
}

#[cfg(target_os = "macos")]
const BROWSE_TIMEOUT_MESSAGE: &str = "Folder listing timed out. Check macOS folder permissions (Full Disk Access) or try a smaller folder.";

#[cfg(not(target_os = "macos"))]
const BROWSE_TIMEOUT_MESSAGE: &str =
    "Folder listing timed out. Check folder permissions or try a smaller folder.";

const BROWSE_BUSY_MESSAGE: &str = "This media location is busy or waiting on folder access permissions. Try again or check server permissions.";

#[derive(Clone)]
pub(crate) struct LocalMediaBrowseControl {
    global: Arc<Semaphore>,
    browsers: Arc<StdMutex<HashMap<String, Weak<Semaphore>>>>,
}

impl Default for LocalMediaBrowseControl {
    fn default() -> Self {
        Self {
            global: Arc::new(Semaphore::new(MAX_CONCURRENT_LOCAL_MEDIA_BROWSES)),
            browsers: Arc::new(StdMutex::new(HashMap::new())),
        }
    }
}

impl LocalMediaBrowseControl {
    pub(crate) async fn list_local_media_entries(
        &self,
        remote: Option<SocketAddr>,
        root_id: String,
        root_path: PathBuf,
        request: ListLocalMediaEntriesRequest,
        allowed_file_extensions: HashSet<String>,
    ) -> Result<LocalMediaBrowsePage, Status> {
        require_lan_peer(remote)?;
        if request.encoded_len() > MAX_REQUEST_BYTES {
            return Err(Status::invalid_argument(
                "Local media browse request exceeds the size limit.",
            ));
        }
        if request.root_id != root_id {
            return Err(Status::invalid_argument("Unknown local media root ID."));
        }
        media_directory_browser::validate_local_media_request(
            &request.relative_directory,
            &request.after_name,
        )
        .map_err(map_browse_error)?;
        let global_permit = timeout(ADMISSION_TIMEOUT, Arc::clone(&self.global).acquire_owned())
            .await
            .map_err(|_| Status::resource_exhausted(BROWSE_BUSY_MESSAGE))?
            .map_err(|_| Status::unavailable("Local media browsing is unavailable."))?;
        let browser = self.browser_for_root(&root_id)?;
        let root_permit = timeout(ADMISSION_TIMEOUT, browser.acquire_owned())
            .await
            .map_err(|_| Status::resource_exhausted(BROWSE_BUSY_MESSAGE))?
            .map_err(|_| Status::unavailable("Local media browsing is unavailable."))?;
        let relative_directory = request.relative_directory;
        let after_name = request.after_name;
        let page_size = request.page_size;
        let (result, root_permit, global_permit) = timeout(
            BROWSE_TIMEOUT,
            tokio::task::spawn_blocking(move || {
                let result = media_directory_browser::list_immediate_local_media_entries(
                    &root_path,
                    &relative_directory,
                    &after_name,
                    page_size,
                    &allowed_file_extensions,
                );
                (result, root_permit, global_permit)
            }),
        )
        .await
        .map_err(|_| Status::deadline_exceeded(BROWSE_TIMEOUT_MESSAGE))?
        .map_err(|_| Status::unavailable("Local media browsing is unavailable."))?;
        let (entries, next_after_name) = result.map_err(map_browse_error)?;
        Ok(LocalMediaBrowsePage {
            entries,
            next_after_name,
            _root_permit: root_permit,
            _global_permit: global_permit,
        })
    }

    fn browser_for_root(&self, root_id: &str) -> Result<Arc<Semaphore>, Status> {
        let mut browsers = self
            .browsers
            .lock()
            .map_err(|_| Status::unavailable("Local media browsing is unavailable."))?;
        browsers.retain(|_, browser| browser.strong_count() > 0);
        if let Some(browser) = browsers.get(root_id).and_then(Weak::upgrade) {
            return Ok(browser);
        }
        let browser = Arc::new(Semaphore::new(MAX_CONCURRENT_BROWSES_PER_ROOT));
        browsers.insert(root_id.to_owned(), Arc::downgrade(&browser));
        Ok(browser)
    }
}

#[derive(Clone)]
pub(crate) struct MediaDirectoryControl {
    store: Arc<MediaDirectorySettingsStore>,
    writer: Arc<Semaphore>,
    browsers: Arc<Vec<Arc<Semaphore>>>,
}

impl MediaDirectoryControl {
    pub(crate) fn new(store: MediaDirectorySettingsStore) -> Self {
        let browsers = (0..store.allowed_base_dirs().len())
            .map(|_| Arc::new(Semaphore::new(MAX_CONCURRENT_BROWSES_PER_ROOT)))
            .collect();
        Self {
            store: Arc::new(store),
            writer: Arc::new(Semaphore::new(1)),
            browsers: Arc::new(browsers),
        }
    }

    pub(crate) fn get(
        &self,
        remote: Option<SocketAddr>,
    ) -> Result<MediaDirectorySettingsSnapshot, Status> {
        require_lan_peer(remote)?;
        Ok(self.project(self.store.snapshot()))
    }

    pub(crate) fn directories(&self) -> Vec<PathBuf> {
        self.store.snapshot().directories
    }

    pub(crate) async fn list_children(
        &self,
        remote: Option<SocketAddr>,
        request: ListMediaDirectoryChildrenRequest,
    ) -> Result<ListMediaDirectoryChildrenResponse, Status> {
        require_lan_peer(remote)?;
        if request.encoded_len() > MAX_REQUEST_BYTES {
            return Err(Status::invalid_argument(
                "Media directory browse request exceeds the size limit.",
            ));
        }
        let allowed_bases = self.store.allowed_base_dirs().to_vec();
        let base_index =
            media_directory_browser::resolve_allowed_base_index(&allowed_bases, &request.path)
                .map_err(map_browse_error)?;
        let browser = self
            .browsers
            .get(base_index)
            .cloned()
            .ok_or_else(|| Status::unavailable("Media directory browsing is unavailable."))?;
        let permit = timeout(ADMISSION_TIMEOUT, browser.acquire_owned())
            .await
            .map_err(|_| Status::resource_exhausted(BROWSE_BUSY_MESSAGE))?
            .map_err(|_| Status::unavailable("Media directory browsing is unavailable."))?;
        let result = timeout(
            BROWSE_TIMEOUT,
            tokio::task::spawn_blocking(move || {
                let _permit = permit;
                media_directory_browser::list_immediate_directories(
                    &allowed_bases,
                    &request.path,
                    &request.after_name,
                    request.page_size,
                )
            }),
        )
        .await
        .map_err(|_| Status::deadline_exceeded(BROWSE_TIMEOUT_MESSAGE))?
        .map_err(|_| Status::unavailable("Media directory browsing is unavailable."))?
        .map_err(map_browse_error)?;
        let (children, next_after_name) = result;
        Ok(ListMediaDirectoryChildrenResponse {
            directories: children
                .into_iter()
                .map(|child| MediaDirectoryChild {
                    name: child.name,
                    path: child.path.to_string_lossy().into_owned(),
                })
                .collect(),
            next_after_name: next_after_name.unwrap_or_default(),
        })
    }

    pub(crate) async fn update(
        &self,
        remote: Option<SocketAddr>,
        request: UpdateMediaDirectorySettingsRequest,
    ) -> Result<MediaDirectorySettingsSnapshot, Status> {
        require_lan_peer(remote)?;
        if request.encoded_len() > MAX_REQUEST_BYTES {
            return Err(Status::invalid_argument(
                "Media directory settings exceed the size limit.",
            ));
        }
        let permit = timeout(ADMISSION_TIMEOUT, Arc::clone(&self.writer).acquire_owned())
            .await
            .map_err(|_| Status::resource_exhausted("Media directory settings are busy."))?
            .map_err(|_| Status::unavailable("Media directory settings are unavailable."))?;
        let store = Arc::clone(&self.store);
        let snapshot = timeout(
            WRITE_TIMEOUT,
            tokio::task::spawn_blocking(move || {
                let _permit = permit;
                store.update(
                    request.expected_revision,
                    request.directories.into_iter().map(PathBuf::from).collect(),
                )
            }),
        )
        .await
        .map_err(|_| {
            Status::deadline_exceeded("Settings write timed out. Reload before retrying.")
        })?
        .map_err(|_| Status::unavailable("Media directory settings are unavailable."))?
        .map_err(|error| match error {
            MediaDirectorySettingsError::Invalid => Status::invalid_argument(
                "Choose non-overlapping directories within the allowed locations.",
            ),
            MediaDirectorySettingsError::StaleRevision => {
                Status::aborted("Media directory settings changed. Reload before retrying.")
            }
            MediaDirectorySettingsError::Persistence => {
                Status::unavailable("Media directory settings could not be saved.")
            }
        })?;
        Ok(self.project(snapshot))
    }

    fn project(
        &self,
        snapshot: crate::media_directory_settings::MediaDirectorySettingsSnapshot,
    ) -> MediaDirectorySettingsSnapshot {
        MediaDirectorySettingsSnapshot {
            revision: snapshot.revision,
            allowed_base_directories: self
                .store
                .allowed_base_dirs()
                .iter()
                .map(|path| path.to_string_lossy().into_owned())
                .collect(),
            directories: snapshot
                .directories
                .iter()
                .map(|path| path.to_string_lossy().into_owned())
                .collect(),
        }
    }
}

fn map_browse_error(error: io::Error) -> Status {
    match error.kind() {
        io::ErrorKind::InvalidInput => Status::invalid_argument(
            "Choose a real folder at or beneath an allowed media location.",
        ),
        io::ErrorKind::NotFound => {
            Status::failed_precondition("The selected folder is unavailable.")
        }
        io::ErrorKind::PermissionDenied => {
            Status::permission_denied("The selected folder cannot be read.")
        }
        io::ErrorKind::InvalidData => {
            Status::resource_exhausted("The folder is too large to browse in one request.")
        }
        _ => Status::unavailable("The selected folder could not be browsed."),
    }
}

pub(crate) fn is_lan_peer(remote: Option<SocketAddr>) -> bool {
    remote.is_some_and(|address| match address.ip().to_canonical() {
        IpAddr::V4(ip) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local(),
    })
}

fn require_lan_peer(remote: Option<SocketAddr>) -> Result<(), Status> {
    if is_lan_peer(remote) {
        Ok(())
    } else {
        Err(Status::permission_denied(
            "Media directory settings are available only on the LAN.",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_directory_settings_require_a_local_peer() {
        for local in [
            "127.0.0.1:39",
            "192.168.1.2:39",
            "[fd00::2]:39",
            "[::ffff:10.0.0.3]:39",
        ] {
            assert!(is_lan_peer(Some(local.parse().unwrap())));
        }
        for global in ["8.8.8.8:39", "[2001:4860::8888]:39", "0.0.0.0:39"] {
            assert!(!is_lan_peer(Some(global.parse().unwrap())));
        }
        assert!(!is_lan_peer(None));
    }

    #[tokio::test]
    async fn per_root_browse_semaphores_isolate_stalled_root_from_healthy_roots() {
        let temp = tempfile::tempdir().unwrap();
        let stalled_root = temp.path().join("stalled");
        let healthy_root = temp.path().join("healthy");
        let writable_root = temp.path().join("cache");
        std::fs::create_dir_all(stalled_root.join("Blocked")).unwrap();
        std::fs::create_dir_all(healthy_root.join("Movies")).unwrap();
        std::fs::create_dir_all(&writable_root).unwrap();
        let stalled_root = stalled_root.canonicalize().unwrap();
        let healthy_root = healthy_root.canonicalize().unwrap();
        let writable_root = writable_root.canonicalize().unwrap();

        let store = MediaDirectorySettingsStore::load(
            temp.path().join("media-dirs.json"),
            vec![stalled_root.clone(), healthy_root.clone()],
            Vec::new(),
            writable_root,
        )
        .unwrap();
        let control = MediaDirectoryControl::new(store);
        let local_peer = Some("127.0.0.1:4242".parse().unwrap());

        // Simulate two wedged blocking openat() calls saturating only root 0's semaphore.
        let _held_permits = control.browsers[0]
            .clone()
            .acquire_many_owned(MAX_CONCURRENT_BROWSES_PER_ROOT as u32)
            .await
            .unwrap();

        let healthy_response = control
            .list_children(
                local_peer,
                ListMediaDirectoryChildrenRequest {
                    path: healthy_root.to_string_lossy().into_owned(),
                    after_name: String::new(),
                    page_size: 50,
                },
            )
            .await
            .expect("healthy root must remain browsable while another root is saturated");
        assert_eq!(
            healthy_response
                .directories
                .iter()
                .map(|dir| dir.name.as_str())
                .collect::<Vec<_>>(),
            ["Movies"]
        );

        let stalled_error = control
            .list_children(
                local_peer,
                ListMediaDirectoryChildrenRequest {
                    path: stalled_root.to_string_lossy().into_owned(),
                    after_name: String::new(),
                    page_size: 50,
                },
            )
            .await
            .expect_err("saturated root should reject once its per-root permits are held");
        assert_eq!(tonic::Code::ResourceExhausted, stalled_error.code());
        assert!(
            stalled_error.message().contains("permissions"),
            "unexpected busy error message: {}",
            stalled_error.message()
        );
    }
}
