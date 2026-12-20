use std::{
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};

use prost::Message;
use tokio::{sync::Semaphore, time::timeout};
use tonic::Status;

use crate::{
    generated::tvos_net_player::v1::{
        MediaDirectorySettingsSnapshot, UpdateMediaDirectorySettingsRequest,
    },
    media_directory_settings::{MediaDirectorySettingsError, MediaDirectorySettingsStore},
};

const MAX_REQUEST_BYTES: usize = 64 * 1024;
const ADMISSION_TIMEOUT: Duration = Duration::from_secs(1);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Clone)]
pub(crate) struct MediaDirectoryControl {
    store: Arc<MediaDirectorySettingsStore>,
    writer: Arc<Semaphore>,
}

impl MediaDirectoryControl {
    pub(crate) fn new(store: MediaDirectorySettingsStore) -> Self {
        Self {
            store: Arc::new(store),
            writer: Arc::new(Semaphore::new(1)),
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
}
