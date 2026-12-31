mod bbdown_adapter;
mod bilibili_credential_bindings;
mod bilibili_credentials;
mod bilibili_login;
mod bilibili_login_http;
mod bilibili_pgc_browse;
mod bilibili_playback;
mod bilibili_resolution;
pub mod bilibili_worker;
mod bonjour;
mod cdn_history;
mod codecs;
pub mod config;
pub mod generated;
pub mod grpc_services;
mod hls;
mod hls_cache;
mod hls_catalog;
mod hls_fill_scheduler;
pub(crate) mod hls_high_preparation;
mod hls_media_refresh;
mod hls_network_policy;
mod hls_playback_context;
mod hls_playback_progress;
mod hls_range_cache;
mod hls_readiness;
mod lan_listeners;
pub mod library;
pub mod media;
mod media_directory_browser;
mod media_directory_control;
mod media_directory_settings;
mod mp4_segments;
pub mod playback;
mod playback_policy;
mod playback_request_urgency;
mod resolver_catalog;
mod resolver_health;
mod resolver_routing;
mod resolver_settings;
mod suspend_clock;
mod task_output;
pub mod task_registry;
mod task_store;
mod transcoding;

#[cfg(all(test, target_os = "macos"))]
mod media_acceptance_tests;
#[cfg(all(test, target_os = "macos"))]
mod media_high_preparation_native_tests;

use std::{
    collections::{HashMap, HashSet},
    fmt::Display,
    io,
    net::SocketAddr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant as MonotonicInstant, SystemTime},
};

use axum::{Router, routing::get};
use bbdown_adapter::BbdownBilibiliAdapter;
use bilibili_pgc_browse::BilibiliPgcBrowse;
use bilibili_resolution::{BilibiliResolutionStore, MAX_BILIBILI_RESOLUTION_BLOCKING_OPERATIONS};
use bilibili_worker::{
    BilibiliDownloadAdapter, run_bilibili_task_worker, run_pending_file_cleanup_worker,
};
use generated::tvos_net_player::v1::{
    HlsCacheFillFailureKind, HlsCacheFillState, LibraryItem, PlaybackProtocol, PlaybackSource,
    Task, TaskKind, TaskState, cache_service_server::CacheServiceServer,
    library_service_server::LibraryServiceServer, server_service_server::ServerServiceServer,
    task_service_server::TaskServiceServer,
};
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;
use tokio::task::{JoinHandle, JoinSet};
use tokio_stream::wrappers::TcpListenerStream;
use tonic::{Status, transport::Server};

use crate::{
    bilibili_playback::BilibiliPlaybackPlanner,
    cdn_history::CdnHistory,
    config::CacheServerOptions,
    grpc_services::{
        CacheGrpcService, HlsCacheFinalizationFailureMode, LibraryGrpcService, ServerGrpcService,
        TaskGrpcService, TaskResultPageStore, playback_session_from_hls_cache_session,
    },
    hls::{HlsMediaResource, HlsPlaybackRegistry, HlsPlaybackSession, HlsPlaybackSessionHandle},
    hls_cache::{
        HlsCacheCompletedEntry, HlsCacheEvictionPolicy, HlsCacheEvictionSummary,
        HlsCacheSessionDirectoryScan, HlsCacheStatusSnapshot, HlsCacheStore,
        HlsTranscodingExecutionConfig, completed_runtime_session, hls_session_declared_size_bytes,
        sanitized_completed_session, source_completed_session_for_restore,
    },
    hls_fill_scheduler::HlsFillScheduler,
    hls_high_preparation::HighPreparationCoordinator,
    hls_network_policy::{HlsNetworkPolicy, HlsWeakNetworkSnapshot},
    hls_playback_context::{HlsPlaybackContextStore, PlaybackContextSnapshot},
    hls_playback_progress::{
        HlsPlaybackProgressSnapshot, HlsPlaybackProgressTracker, PlaybackProgressIntent,
        PlaybackProgressRecordOutcome, PlaybackProgressReport, session_id_from_report,
    },
    library::{LibraryPublicationGate, LocalMediaLibrary},
    media::{
        MediaState, hls_master_playlist_get_with_uri, hls_master_playlist_head_with_uri,
        hls_segment_get_with_uri, hls_segment_head_with_uri, media_get, media_head, resource_get,
        resource_head,
    },
    playback::PlaybackUriFactory,
    task_registry::{BilibiliTaskCancellation, BilibiliTaskRegistry},
    transcoding::HlsTranscodingPlanState,
};

const BBDOWN_WORKER_MAX_CONCURRENT_TASKS: usize = 1;
const HLS_CACHE_FINALIZATION_MAX_CONCURRENT_TASKS: usize = 1;
const HLS_CATALOG_CACHE_PROBE_MAX_CONCURRENT_OPERATIONS: usize = 2;
const TASK_RESOURCE_OPEN_MAX_CONCURRENT_JOBS: usize = 32;
const LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS: usize = 4;
const LOCAL_LIBRARY_DELETION_ADMISSION_TIMEOUT: Duration = Duration::from_secs(5);
const HLS_UPSTREAM_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const HLS_UPSTREAM_READ_TIMEOUT: Duration = Duration::from_secs(20);
const HLS_UPSTREAM_POOL_IDLE_TIMEOUT: Duration = Duration::from_secs(30);
const HLS_CACHE_EVICTION_CHECK_INTERVAL: Duration = Duration::from_secs(10 * 60);
const HLS_CACHE_PLAYBACK_LEASE_DURATION: Duration = Duration::from_secs(15 * 60);
const HLS_COMPLETION_STALE_CLIENT_GRACE_PERIOD: Duration = Duration::from_secs(60);
const BILIBILI_CREDENTIAL_CHECK_INTERVAL: Duration = Duration::from_secs(15 * 60);
const MAX_PENDING_HLS_CLEANUP_KEYS: usize = 1_024;
const MAX_PENDING_HLS_CLEANUP_SESSION_IDS: usize = 4_096;
const HLS_CLEANUP_OVERFLOW_SCAN_BATCH_ENTRIES: usize = 1_024;
const CREDENTIAL_SAFE_LOG_DETAIL: &str =
    "detail omitted because Bilibili credential material is configured";
pub(crate) const CREDENTIAL_SAFE_CLIENT_DETAIL: &str =
    "Bilibili error detail omitted because credential material is configured.";
pub(crate) const CREDENTIAL_SAFE_CLIENT_RUNNING_DETAIL: &str =
    "Bilibili download progress detail omitted because credential material is configured.";
pub(crate) const CREDENTIAL_SAFE_CLIENT_CANCELLATION_DETAIL: &str =
    "Bilibili cancellation detail omitted because credential material is configured.";
const BILIBILI_FAILURE_CLASS_TAG: &str = "bilibili_failure_class";

#[derive(Clone)]
pub struct AppState {
    pub options: Arc<CacheServerOptions>,
    pub library: Arc<LocalMediaLibrary>,
    pub playback_uri_factory: Arc<PlaybackUriFactory>,
    pub tasks: Arc<BilibiliTaskRegistry>,
    pub(crate) hls_sessions: HlsPlaybackRegistry,
    pub(crate) hls_cache: HlsCacheStore,
    pub(crate) hls_upstream_client: reqwest::Client,
    pub(crate) playback_planner: Arc<dyn BilibiliPlaybackPlanner>,
    pub(crate) playback_planning_permits: Arc<Semaphore>,
    playback_planning_active_jobs: Arc<AtomicUsize>,
    pub(crate) hls_cache_finalization_permits: Arc<Semaphore>,
    pub(crate) task_resource_open_permits: Arc<Semaphore>,
    pub(crate) hls_catalog_cache_probe_permits: Arc<Semaphore>,
    pub(crate) local_library_deletion_permits: Arc<Semaphore>,
    pub(crate) lan_transcoding_permits: Arc<Semaphore>,
    pub(crate) lan_transcoding_active_jobs: Arc<AtomicUsize>,
    pub(crate) hls_fill_scheduler: HlsFillScheduler,
    pub(crate) hls_media_refresh: hls_media_refresh::HlsMediaRefreshCoordinator,
    pub(crate) hls_network_policy: HlsNetworkPolicy,
    pub(crate) hls_playback_contexts: HlsPlaybackContextStore,
    pub(crate) hls_playback_progress: HlsPlaybackProgressTracker,
    pub(crate) hls_high_preparation: HighPreparationCoordinator,
    pub(crate) bilibili_login: bilibili_login::BilibiliLoginManager,
    pub(crate) bilibili_pgc_browse: BilibiliPgcBrowse,
    pub(crate) resolver_settings: Arc<resolver_settings::ResolverSettingsStore>,
    pub(crate) resolver_routing: Arc<resolver_routing::ResolverRoutingState>,
    pub(crate) cdn_history: Arc<CdnHistory>,
    pub(crate) resolver_settings_write_permits: Arc<Semaphore>,
    pub(crate) bilibili_resolutions: Arc<Mutex<BilibiliResolutionStore>>,
    pub(crate) bilibili_resolution_blocking_permits: Arc<Semaphore>,
    pub(crate) task_result_pages: Arc<Mutex<TaskResultPageStore>>,
    pub(crate) completed_hls_cache_playback_supported: bool,
    pub(crate) last_hls_cache_eviction: Arc<Mutex<Option<HlsCacheEvictionSummary>>>,
    hls_cache_quota_enforcement_lock: Arc<Mutex<()>>,
    hls_cache_eviction_protected_session_ids: Arc<Mutex<HashMap<String, usize>>>,
    hls_cache_playback_leases: Arc<Mutex<HashMap<String, SystemTime>>>,
    hls_task_lifecycle_lock: Arc<Mutex<()>>,
    completed_hls_deletion_lock: Arc<Mutex<()>>,
    pending_hls_session_cleanups: Arc<Mutex<PendingHlsSessionCleanups>>,
    hls_runtime_startup: Arc<Mutex<HlsRuntimeStartupState>>,
    pending_file_cleanup_runtime: Arc<PendingFileCleanupRuntime>,
    credential_maintenance_runtime: Arc<CredentialMaintenanceRuntime>,
}

#[derive(Default)]
struct CredentialMaintenanceRuntime {
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl CredentialMaintenanceRuntime {
    fn ensure_running(
        &self,
        options: Arc<CacheServerOptions>,
        manager: bilibili_login::BilibiliLoginManager,
    ) -> bool {
        if !options.allow_bilibili_login_sessions {
            return false;
        }
        let Some(path) = options.bbdown_credential_path.clone() else {
            return false;
        };
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return false;
        };
        let Ok(mut worker) = self.worker.lock() else {
            return false;
        };
        if worker.as_ref().is_some_and(|worker| !worker.is_finished()) {
            return true;
        }
        // Capture configuration and the manager, not AppState or this runtime owner.
        *worker = Some(handle.spawn(async move {
            let mut interval = tokio::time::interval(BILIBILI_CREDENTIAL_CHECK_INTERVAL);
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                interval.tick().await;
                let profile = match options.bbdown_credential_profile.as_ref() {
                    Some(profile) => Some(profile.clone()),
                    None => {
                        let path = path.clone();
                        tokio::task::spawn_blocking(move || {
                            bbdown_core::CredentialStore::new(path)
                                .load_profiles()
                                .map(|profiles| profiles.default_profile)
                        })
                        .await
                        .ok()
                        .and_then(Result::ok)
                    }
                };
                if let Some(profile) = profile {
                    manager.maintain_profile(profile, path.clone()).await;
                }
            }
        }));
        true
    }
}

impl Drop for CredentialMaintenanceRuntime {
    fn drop(&mut self) {
        let worker = self
            .worker
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(worker) = worker.take() {
            worker.abort();
        }
    }
}

#[derive(Default)]
struct PendingFileCleanupRuntime {
    state: Mutex<PendingFileCleanupRuntimeState>,
}

#[derive(Default)]
struct PendingFileCleanupRuntimeState {
    worker: Option<JoinHandle<()>>,
    #[cfg(test)]
    start_count: usize,
}

impl PendingFileCleanupRuntime {
    fn ensure_running(&self, tasks: Arc<BilibiliTaskRegistry>) -> bool {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return false;
        };
        let mut state = self
            .state
            .lock()
            .expect("pending file cleanup runtime lock poisoned");
        if state
            .worker
            .as_ref()
            .is_some_and(|worker| !worker.is_finished())
        {
            return true;
        }
        state.worker = Some(handle.spawn(run_pending_file_cleanup_worker(tasks)));
        #[cfg(test)]
        {
            state.start_count += 1;
        }
        true
    }

    #[cfg(test)]
    fn start_count(&self) -> usize {
        self.state
            .lock()
            .expect("pending file cleanup runtime lock poisoned")
            .start_count
    }
}

impl Drop for PendingFileCleanupRuntime {
    fn drop(&mut self) {
        let state = self
            .state
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(worker) = state.worker.take() {
            worker.abort();
        }
    }
}

#[derive(Default)]
struct PendingHlsSessionCleanups {
    by_cleanup_key: HashMap<String, Vec<String>>,
    retained_session_id_count: usize,
    overflow_scan_required: bool,
    overflow_scan_dirty: bool,
    overflow_scan: Option<PendingHlsCleanupOverflowScan>,
}

struct PendingHlsCleanupOverflowScan {
    directories: HlsCacheSessionDirectoryScan,
    retry_required: bool,
}

struct CompletedHlsDeletionPlan {
    session_ids: Vec<String>,
    task_cleanup: Option<(String, String)>,
    affected_task_ids: Vec<String>,
}

fn invalidate_task_result_pages_before_library_deletion(
    tasks: &Arc<BilibiliTaskRegistry>,
    task_result_pages: &Arc<Mutex<TaskResultPageStore>>,
    library_item_id: &str,
    updated_task_ids: &[String],
) {
    let released_resource_lease_ids = {
        let mut pages = task_result_pages
            .lock()
            .expect("task result page store lock poisoned");
        let mut released = pages.invalidate_library_item(library_item_id);
        if !updated_task_ids.is_empty() {
            let task_ids = updated_task_ids.iter().cloned().collect::<HashSet<_>>();
            released.extend(pages.invalidate_tasks(&task_ids));
        }
        released
    };
    tasks.release_task_output_snapshots(&released_resource_lease_ids);
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum HlsCleanupOverflowDecision {
    Remove,
    Authorized,
    RetryLater,
}

impl PendingHlsSessionCleanups {
    fn get(&self, cleanup_key: &str) -> Option<Vec<String>> {
        self.by_cleanup_key.get(cleanup_key).cloned()
    }

    fn entries(&self) -> Vec<(String, Vec<String>)> {
        self.by_cleanup_key
            .iter()
            .map(|(key, session_ids)| (key.clone(), session_ids.clone()))
            .collect()
    }

    fn retained_session_ids(&self) -> HashSet<String> {
        self.by_cleanup_key.values().flatten().cloned().collect()
    }

    fn record(&mut self, cleanup_key: String, failed_session_ids: Vec<String>) {
        if let Some(previous) = self.by_cleanup_key.remove(&cleanup_key) {
            self.retained_session_id_count = self
                .retained_session_id_count
                .saturating_sub(previous.len());
        }
        if failed_session_ids.is_empty() {
            return;
        }

        let available_session_slots =
            MAX_PENDING_HLS_CLEANUP_SESSION_IDS.saturating_sub(self.retained_session_id_count);
        let retained_count = if self.by_cleanup_key.len() < MAX_PENDING_HLS_CLEANUP_KEYS {
            failed_session_ids.len().min(available_session_slots)
        } else {
            0
        };
        let overflowed = retained_count < failed_session_ids.len();
        if retained_count > 0 {
            let retained_session_ids = failed_session_ids
                .into_iter()
                .take(retained_count)
                .collect::<Vec<_>>();
            self.retained_session_id_count = self
                .retained_session_id_count
                .saturating_add(retained_session_ids.len());
            self.by_cleanup_key
                .insert(cleanup_key, retained_session_ids);
        }
        if overflowed {
            self.overflow_scan_required = true;
            self.overflow_scan_dirty = true;
        }
    }

    fn take_or_start_overflow_scan(
        &mut self,
        hls_cache: &HlsCacheStore,
    ) -> io::Result<Option<PendingHlsCleanupOverflowScan>> {
        if let Some(scan) = self.overflow_scan.take() {
            return Ok(Some(scan));
        }
        if !self.overflow_scan_required {
            return Ok(None);
        }
        let directories = hls_cache.session_directory_scan()?;
        self.overflow_scan_dirty = false;
        Ok(Some(PendingHlsCleanupOverflowScan {
            directories,
            retry_required: false,
        }))
    }

    fn finish_overflow_scan(&mut self, retry_required: bool) {
        self.overflow_scan_required = retry_required || self.overflow_scan_dirty;
        self.overflow_scan_dirty = false;
        self.overflow_scan = None;
    }
}

#[derive(Clone)]
struct PendingHlsRuntimeStartup {
    finalizer_restore_sessions: Option<Vec<HlsPlaybackSession>>,
    completed_cache_session_ids: Arc<HashSet<String>>,
    reconciliation_sessions: Vec<HlsPlaybackSession>,
    reconciliation_session_ids: HashSet<String>,
    restorable_completed_session_ids: Arc<HashSet<String>>,
    finalizer_owned_session_ids: Arc<HashSet<String>>,
}

#[derive(Default)]
struct HlsRuntimeStartupState {
    pending: Option<PendingHlsRuntimeStartup>,
    worker_running: bool,
}

struct HlsRuntimeStartupWorkerGuard {
    startup: Arc<Mutex<HlsRuntimeStartupState>>,
}

impl Drop for HlsRuntimeStartupWorkerGuard {
    fn drop(&mut self) {
        if let Ok(mut startup) = self.startup.lock() {
            startup.worker_running = false;
        }
    }
}

pub(crate) struct HlsCacheEvictionProtectionGuard {
    session_id: String,
    protected_session_ids: Arc<Mutex<HashMap<String, usize>>>,
}

pub(crate) struct PlaybackPlanningActivityGuard {
    active_jobs: Arc<AtomicUsize>,
}

impl Drop for PlaybackPlanningActivityGuard {
    fn drop(&mut self) {
        self.active_jobs.fetch_sub(1, Ordering::SeqCst);
    }
}

impl Drop for HlsCacheEvictionProtectionGuard {
    fn drop(&mut self) {
        let mut protected_session_ids = self
            .protected_session_ids
            .lock()
            .expect("HLS cache eviction protection lock poisoned");
        let Some(count) = protected_session_ids.get_mut(&self.session_id) else {
            return;
        };
        *count = count.saturating_sub(1);
        if *count == 0 {
            protected_session_ids.remove(&self.session_id);
        }
    }
}

fn hls_fill_status_needs_verified_completion_repair(
    task: &Task,
    session_id: &str,
    representation_id: &str,
) -> bool {
    let item_status = task
        .result_items
        .iter()
        .find(|item| {
            item.playback_session
                .as_ref()
                .is_some_and(|session| session.id == session_id)
        })
        .and_then(|item| {
            item.hls_cache_fill_status.as_ref().and_then(|status| {
                TaskState::try_from(item.state)
                    .ok()
                    .map(|state| (status, state))
            })
        });
    let primary_status = task
        .playback_session
        .as_ref()
        .is_some_and(|session| session.id == session_id)
        .then_some(
            task.hls_cache_fill_status
                .as_ref()
                .map(|status| (status, task.state())),
        )
        .flatten();
    item_status
        .or(primary_status)
        .is_some_and(|(status, owner_state)| {
            if status.representation_id != representation_id {
                return false;
            }
            match (
                owner_state,
                HlsCacheFillState::try_from(status.state).unwrap_or_default(),
            ) {
                (TaskState::Completed, HlsCacheFillState::Completed) => !status.total_bytes_known,
                (
                    TaskState::Playable | TaskState::Completed,
                    HlsCacheFillState::Queued
                    | HlsCacheFillState::Filling
                    | HlsCacheFillState::Preempted
                    | HlsCacheFillState::Retrying,
                ) => true,
                _ => false,
            }
        })
}

impl AppState {
    pub fn new(options: CacheServerOptions) -> Self {
        Self::new_with_playback_planner_factory(
            options,
            |options,
             library,
             blocking_permits,
             resolver_settings,
             resolver_routing,
             cdn_history| {
                Arc::new(
                    BbdownBilibiliAdapter::new_with_resolver_routing(
                        options,
                        library,
                        blocking_permits,
                        resolver_settings,
                        resolver_routing,
                    )
                    .with_cdn_history(cdn_history),
                )
            },
        )
    }

    #[cfg(test)]
    pub(crate) fn new_with_playback_planner(
        options: CacheServerOptions,
        playback_planner: Arc<dyn BilibiliPlaybackPlanner>,
    ) -> Self {
        Self::new_with_playback_planner_factory(
            options,
            |_options, _library, _blocking_permits, _settings, _routing, _cdn_history| {
                playback_planner
            },
        )
    }

    #[cfg(test)]
    fn new_with_playback_planner_and_hls_cache(
        options: CacheServerOptions,
        playback_planner: Arc<dyn BilibiliPlaybackPlanner>,
        hls_cache: HlsCacheStore,
    ) -> Self {
        Self::new_with_playback_planner_factory_and_hls_cache(
            options,
            |_options, _library, _blocking_permits, _settings, _routing, _cdn_history| {
                playback_planner
            },
            Some(hls_cache),
        )
    }

    fn new_with_playback_planner_factory(
        options: CacheServerOptions,
        playback_planner_factory: impl FnOnce(
            Arc<CacheServerOptions>,
            Arc<LocalMediaLibrary>,
            Arc<Semaphore>,
            Arc<resolver_settings::ResolverSettingsStore>,
            Arc<resolver_routing::ResolverRoutingState>,
            Arc<CdnHistory>,
        ) -> Arc<dyn BilibiliPlaybackPlanner>,
    ) -> Self {
        Self::new_with_playback_planner_factory_and_hls_cache(
            options,
            playback_planner_factory,
            None,
        )
    }

    fn new_with_playback_planner_factory_and_hls_cache(
        options: CacheServerOptions,
        playback_planner_factory: impl FnOnce(
            Arc<CacheServerOptions>,
            Arc<LocalMediaLibrary>,
            Arc<Semaphore>,
            Arc<resolver_settings::ResolverSettingsStore>,
            Arc<resolver_routing::ResolverRoutingState>,
            Arc<CdnHistory>,
        ) -> Arc<dyn BilibiliPlaybackPlanner>,
        hls_cache_override: Option<HlsCacheStore>,
    ) -> Self {
        options.validate().expect("invalid cache server options");
        let options = options.normalized_for_runtime();
        options.validate().expect("invalid cache server options");
        let task_state_path = options.task_state_path();
        let resolver_settings_path = task_state_path
            .parent()
            .expect("task state path must have a parent")
            .join("resolver-settings.json");
        let resolver_settings = Arc::new(
            resolver_settings::ResolverSettingsStore::load(resolver_settings_path)
                .expect("resolver settings are malformed or unavailable"),
        );
        let resolver_memory_path = task_state_path
            .parent()
            .expect("task state path must have a parent")
            .join("resolver-routing-memory.json");
        let resolver_routing = Arc::new(resolver_routing::ResolverRoutingState::load(
            resolver_memory_path,
        ));
        let cdn_history = Arc::new(CdnHistory::load(
            task_state_path
                .parent()
                .expect("task state path must have a parent")
                .join("cdn-history.json"),
        ));
        let task_retention_policy = options.task_retention_policy();
        let options = Arc::new(options);
        let publication_output_directory =
            if options.bilibili_worker_enabled || options.bbdown_output_dir.is_some() {
                options.bbdown_output_dir()
            } else {
                options.root_path.join("Bilibili")
            };
        let publication_gate = Arc::new(
            LibraryPublicationGate::unknown_until_restore_for_output_directory(
                &options.root_path,
                &publication_output_directory,
            )
            .expect("validated Bilibili output directory must be inside the cache root"),
        );
        let media_directory_control = if options.lan_media_browse_roots.is_empty() {
            None
        } else {
            match media_directory_settings::MediaDirectorySettingsStore::load(
                task_state_path.with_file_name("media-directory-settings.json"),
                options.lan_media_browse_roots.clone(),
                options.read_only_media_dirs.clone(),
                options.root_path.clone(),
            ) {
                Ok(store) => Some(media_directory_control::MediaDirectoryControl::new(store)),
                Err(error) => {
                    eprintln!(
                        "LAN media directory settings are unavailable: {}",
                        error.kind()
                    );
                    None
                }
            }
        };
        let library = Arc::new(
            LocalMediaLibrary::new_with_publication_gate(
                Arc::clone(&options),
                Arc::clone(&publication_gate),
            )
            .with_media_directory_control(media_directory_control),
        );
        let playback_uri_factory = Arc::new(PlaybackUriFactory::new(Arc::clone(&options)));
        let tasks = Arc::new(
            BilibiliTaskRegistry::with_persistence_path_retention_resource_root_and_publication_gate(
                task_state_path,
                task_retention_policy,
                Some(options.root_path.clone()),
                Some(publication_gate),
            ),
        );
        let hls_sessions = HlsPlaybackRegistry::default();
        let hls_cache = hls_cache_override
            .unwrap_or_else(|| HlsCacheStore::new(library.root_path()))
            .with_cdn_history(Arc::clone(&cdn_history))
            .with_range_parallelism(options.bbdown_cdn_parallelism)
            .with_range_budget(options.hls_cache_max_bytes);
        let (mut restored_hls_sessions, hls_cache_scan_succeeded) = match hls_cache.load_sessions()
        {
            Ok(sessions) => (sessions, true),
            Err(error) => {
                eprintln!(
                    "Failed to scan HLS cache sessions during startup; preserving persisted playback tasks until the cache root is readable: {error}"
                );
                (Vec::new(), false)
            }
        };
        let restorable_playback_session_ids = restored_hls_sessions
            .iter()
            .map(|session| session.id.clone())
            .collect();
        let completed_hls_cache_playback_supported = library.supports_http_range_playback();
        let source_completed_restore_session_ids = if completed_hls_cache_playback_supported {
            restored_hls_sessions
                .iter()
                .filter(|session| {
                    let library_item_id = HlsCacheStore::completed_library_item_id(&session.id);
                    session.transcoding.state == HlsTranscodingPlanState::Ready
                        && hls_cache.source_resources_are_complete(session)
                        && tasks
                            .playback_task_for_any_hls_session(&session.id)
                            .is_some_and(|task| {
                                tasks.playback_task_has_completed_hls_cache_item(
                                    &task,
                                    &session.id,
                                    &library_item_id,
                                )
                            })
                })
                .map(|session| session.id.clone())
                .collect::<HashSet<_>>()
        } else {
            HashSet::new()
        };
        if !source_completed_restore_session_ids.is_empty() {
            for session in &mut restored_hls_sessions {
                if !source_completed_restore_session_ids.contains(&session.id) {
                    continue;
                }
                let completed_session = source_completed_session_for_restore(session);
                let completed_library_item_id =
                    HlsCacheStore::completed_library_item_id(&session.id);
                match hls_cache.save_restored_source_completed_session(
                    &completed_session,
                    &completed_library_item_id,
                ) {
                    Ok(()) => *session = completed_session,
                    Err(error) => eprintln!(
                        "Failed to migrate restored completed HLS source session {}: {error}",
                        session.id
                    ),
                }
            }
        }
        let completed_cache_session_ids = if completed_hls_cache_playback_supported {
            hls_cache.completed_session_ids(&restored_hls_sessions)
        } else {
            HashSet::new()
        };
        let restorable_completed_session_ids = completed_cache_session_ids
            .iter()
            .filter(|session_id| {
                let library_item_id = HlsCacheStore::completed_library_item_id(session_id);
                tasks
                    .playback_task_for_any_hls_session(session_id)
                    .is_some_and(|task| {
                        tasks.playback_task_has_completed_hls_cache_item(
                            &task,
                            session_id,
                            &library_item_id,
                        )
                    })
            })
            .cloned()
            .collect();
        if hls_cache_scan_succeeded {
            let _failed_hls_session_ids = tasks.fail_unrestorable_playback_tasks(
                &restorable_playback_session_ids,
                &restorable_completed_session_ids,
            );
        }
        let persistence_pending_hls_sessions = if !tasks.persistence_available()
            && tasks.persistence_recovery_supported()
            && hls_cache_scan_succeeded
        {
            restored_hls_sessions.clone()
        } else {
            Vec::new()
        };
        let mut failed_startup_hls_deletion_sessions = Vec::new();
        if tasks.persistence_available() && hls_cache_scan_succeeded {
            (restored_hls_sessions, failed_startup_hls_deletion_sessions) =
                filter_authorized_restored_hls_sessions(
                    &tasks,
                    &hls_cache,
                    restored_hls_sessions,
                    &restorable_completed_session_ids,
                    completed_hls_cache_playback_supported,
                );
        } else {
            restored_hls_sessions.clear();
        }
        for session in &restored_hls_sessions {
            refresh_restored_hls_playback_source(
                &tasks,
                &playback_uri_factory,
                session,
                &restorable_completed_session_ids,
            );
            if restorable_completed_session_ids.contains(&session.id) {
                hls_sessions.insert(sanitized_completed_session(session));
            } else {
                hls_sessions.insert(session.clone());
            }
        }
        let hls_upstream_client = build_hls_upstream_client();
        let bilibili_resolution_blocking_permits =
            Arc::new(Semaphore::new(MAX_BILIBILI_RESOLUTION_BLOCKING_OPERATIONS));
        let playback_planner = playback_planner_factory(
            Arc::clone(&options),
            Arc::clone(&library),
            Arc::clone(&bilibili_resolution_blocking_permits),
            Arc::clone(&resolver_settings),
            Arc::clone(&resolver_routing),
            Arc::clone(&cdn_history),
        );
        let playback_planning_permits = Arc::new(Semaphore::new(
            options.bilibili_worker_max_concurrent_tasks.max(1),
        ));
        let playback_planning_active_jobs = Arc::new(AtomicUsize::new(0));
        let hls_cache_finalization_permits =
            Arc::new(Semaphore::new(HLS_CACHE_FINALIZATION_MAX_CONCURRENT_TASKS));
        let task_resource_open_permits =
            Arc::new(Semaphore::new(TASK_RESOURCE_OPEN_MAX_CONCURRENT_JOBS));
        let hls_catalog_cache_probe_permits = Arc::new(Semaphore::new(
            HLS_CATALOG_CACHE_PROBE_MAX_CONCURRENT_OPERATIONS,
        ));
        let lan_transcoding_permits = Arc::new(Semaphore::new(
            options.lan_transcoding_max_concurrent_jobs.max(1),
        ));
        let lan_transcoding_active_jobs = Arc::new(AtomicUsize::new(0));
        let hls_fill_scheduler = HlsFillScheduler::default();
        let hls_network_policy = HlsNetworkPolicy::default();
        let hls_playback_contexts = HlsPlaybackContextStore::default();
        let hls_playback_progress = HlsPlaybackProgressTracker::default();
        let hls_high_preparation =
            HighPreparationCoordinator::new(options.hls_origin_recovery_probe_enabled);
        let hls_finalizer_restore_sessions = if persistence_pending_hls_sessions.is_empty() {
            restored_hls_sessions
        } else {
            persistence_pending_hls_sessions.clone()
        };
        let mut startup_reconciliation_sessions = persistence_pending_hls_sessions;
        startup_reconciliation_sessions.extend(failed_startup_hls_deletion_sessions);
        let startup_reconciliation_session_ids = startup_reconciliation_sessions
            .iter()
            .map(|session| session.id.clone())
            .collect();
        let pending_hls_runtime_startup = (!hls_finalizer_restore_sessions.is_empty()
            || !startup_reconciliation_sessions.is_empty())
        .then(|| PendingHlsRuntimeStartup {
            finalizer_restore_sessions: Some(hls_finalizer_restore_sessions),
            completed_cache_session_ids: Arc::new(completed_cache_session_ids),
            reconciliation_sessions: startup_reconciliation_sessions,
            reconciliation_session_ids: startup_reconciliation_session_ids,
            restorable_completed_session_ids: Arc::new(restorable_completed_session_ids),
            finalizer_owned_session_ids: Arc::new(HashSet::new()),
        });

        let state = Self {
            options,
            library,
            playback_uri_factory,
            tasks,
            hls_sessions,
            hls_cache,
            hls_upstream_client,
            playback_planner,
            playback_planning_permits,
            playback_planning_active_jobs,
            hls_cache_finalization_permits,
            task_resource_open_permits,
            hls_catalog_cache_probe_permits,
            local_library_deletion_permits: Arc::new(Semaphore::new(
                LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS,
            )),
            lan_transcoding_permits,
            lan_transcoding_active_jobs,
            hls_fill_scheduler,
            hls_media_refresh: hls_media_refresh::HlsMediaRefreshCoordinator::default(),
            hls_network_policy,
            hls_playback_contexts,
            hls_playback_progress,
            hls_high_preparation,
            bilibili_login: bilibili_login::BilibiliLoginManager::default(),
            bilibili_pgc_browse: BilibiliPgcBrowse::new(),
            resolver_settings,
            resolver_routing,
            cdn_history,
            resolver_settings_write_permits: Arc::new(Semaphore::new(1)),
            bilibili_resolutions: Arc::new(Mutex::new(BilibiliResolutionStore::default())),
            bilibili_resolution_blocking_permits,
            task_result_pages: Arc::new(Mutex::new(TaskResultPageStore::default())),
            completed_hls_cache_playback_supported,
            last_hls_cache_eviction: Arc::new(Mutex::new(None)),
            hls_cache_quota_enforcement_lock: Arc::new(Mutex::new(())),
            hls_cache_eviction_protected_session_ids: Arc::new(Mutex::new(HashMap::new())),
            hls_cache_playback_leases: Arc::new(Mutex::new(HashMap::new())),
            hls_task_lifecycle_lock: Arc::new(Mutex::new(())),
            completed_hls_deletion_lock: Arc::new(Mutex::new(())),
            pending_hls_session_cleanups: Arc::new(
                Mutex::new(PendingHlsSessionCleanups::default()),
            ),
            hls_runtime_startup: Arc::new(Mutex::new(HlsRuntimeStartupState {
                pending: pending_hls_runtime_startup,
                worker_running: false,
            })),
            pending_file_cleanup_runtime: Arc::new(PendingFileCleanupRuntime::default()),
            credential_maintenance_runtime: Arc::new(CredentialMaintenanceRuntime::default()),
        };
        state.ensure_hls_runtime_startup();
        state
    }

    fn ensure_hls_runtime_startup(&self) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let mut pending = {
            let mut startup = self
                .hls_runtime_startup
                .lock()
                .expect("HLS runtime startup lock poisoned");
            if startup.worker_running {
                return;
            }
            let Some(pending) = startup.pending.clone() else {
                return;
            };
            startup.worker_running = true;
            pending
        };
        let worker_guard = HlsRuntimeStartupWorkerGuard {
            startup: Arc::clone(&self.hls_runtime_startup),
        };

        if let Some(finalizer_restore_sessions) = pending.finalizer_restore_sessions.take() {
            let finalizer_owned_session_ids =
                Arc::new(self.resume_incomplete_hls_cache_finalizers(
                    &finalizer_restore_sessions,
                    &pending.completed_cache_session_ids,
                ));
            pending.finalizer_owned_session_ids = Arc::clone(&finalizer_owned_session_ids);
            let mut startup = self
                .hls_runtime_startup
                .lock()
                .expect("HLS runtime startup lock poisoned");
            if let Some(shared_pending) = startup.pending.as_mut() {
                shared_pending.finalizer_restore_sessions = None;
                shared_pending.finalizer_owned_session_ids = finalizer_owned_session_ids;
            }
        }

        if pending.reconciliation_sessions.is_empty() {
            self.hls_runtime_startup
                .lock()
                .expect("HLS runtime startup lock poisoned")
                .pending = None;
            drop(worker_guard);
            return;
        }

        let tasks = Arc::downgrade(&self.tasks);
        let hls_sessions = self.hls_sessions.clone();
        let hls_media_refresh = self.hls_media_refresh.clone();
        let hls_cache = self.hls_cache.clone();
        let hls_fill_scheduler = self.hls_fill_scheduler.clone();
        let hls_network_policy = self.hls_network_policy.clone();
        let hls_playback_contexts = self.hls_playback_contexts.clone();
        let hls_playback_progress = self.hls_playback_progress.clone();
        let hls_cache_quota_enforcement_lock = Arc::clone(&self.hls_cache_quota_enforcement_lock);
        let completed_hls_deletion_lock = Arc::clone(&self.completed_hls_deletion_lock);
        let completed_hls_cache_playback_supported = self.completed_hls_cache_playback_supported;
        let startup = Arc::clone(&self.hls_runtime_startup);
        handle.spawn(async move {
            let _worker_guard = worker_guard;
            let mut pending_sessions = pending.reconciliation_sessions;
            loop {
                let Some(tasks) = tasks.upgrade() else {
                    return;
                };
                let persistence_recovery = if tasks.persistence_available() {
                    crate::task_registry::TaskPersistenceRecoveryOutcome::Durable
                } else {
                    crate::grpc_services::retry_pending_task_persistence(
                        &tasks,
                        "HLS startup reconciliation",
                    )
                    .await
                };
                if persistence_recovery
                    == crate::task_registry::TaskPersistenceRecoveryOutcome::PermanentFailure
                {
                    return;
                }
                if persistence_recovery
                    == crate::task_registry::TaskPersistenceRecoveryOutcome::Durable
                {
                    let mut retry_sessions = Vec::new();
                    for session in pending_sessions {
                        if pending.finalizer_owned_session_ids.contains(&session.id)
                            && hls_fill_scheduler.owns_session(&session.id)
                        {
                            retry_sessions.push(session);
                            continue;
                        }

                        let _quota_guard = hls_cache_quota_enforcement_lock
                            .lock()
                            .expect("HLS cache quota enforcement lock poisoned");
                        let _deletion_guard = completed_hls_deletion_lock
                            .lock()
                            .expect("completed HLS deletion lock poisoned");
                        if pending.finalizer_owned_session_ids.contains(&session.id)
                            && hls_fill_scheduler.owns_session(&session.id)
                        {
                            retry_sessions.push(session);
                            continue;
                        }
                        let completed_session_is_available = pending
                            .restorable_completed_session_ids
                            .contains(&session.id)
                            || hls_cache.completed_session(&session.id).is_some();
                        if restored_hls_session_is_authorized(
                            &tasks,
                            &session.id,
                            completed_session_is_available,
                            completed_hls_cache_playback_supported,
                        ) {
                            continue;
                        }

                        let removal_guard = match hls_cache.try_begin_session_removal(&session.id) {
                            Ok(Some(guard)) => guard,
                            Ok(None) => {
                                retry_sessions.push(session);
                                continue;
                            }
                            Err(error) => {
                                eprintln!(
                                    "Failed to guard unauthorized HLS session {} during startup reconciliation; retrying: {error}",
                                    session.id
                                );
                                retry_sessions.push(session);
                                continue;
                            }
                        };
                        match hls_cache.remove_session(&session.id) {
                            Ok(()) => {
                                removal_guard.commit();
                                hls_sessions.remove_with_generation_update(
                                    &session.id,
                                    |generation| {
                                        hls_network_policy
                                            .remove_session_generation(&session.id, generation);
                                        hls_playback_contexts.remove_session(&session.id);
                                    },
                                );
                                hls_media_refresh.remove_session(&session.id);
                                hls_playback_progress.remove_session(&session.id);
                            }
                            Err(error) => {
                                drop(removal_guard);
                                eprintln!(
                                    "Failed to remove unauthorized HLS session {} during startup reconciliation; retrying: {error}",
                                    session.id
                                );
                                retry_sessions.push(session);
                            }
                        }
                    }
                    let mut startup = startup.lock().expect("HLS runtime startup lock poisoned");
                    if retry_sessions.is_empty() {
                        startup.pending = None;
                        return;
                    }
                    if let Some(shared_pending) = startup.pending.as_mut() {
                        shared_pending.reconciliation_sessions = retry_sessions.clone();
                        shared_pending.reconciliation_session_ids = retry_sessions
                            .iter()
                            .map(|session| session.id.clone())
                            .collect();
                    }
                    drop(startup);
                    pending_sessions = retry_sessions;
                }
                drop(tasks);
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        });
    }

    #[cfg(test)]
    fn resume_pending_hls_startup_reconciliation(
        &self,
        restored_sessions: Vec<HlsPlaybackSession>,
        completed_session_ids: HashSet<String>,
        finalizer_owned_session_ids: HashSet<String>,
    ) {
        let mut startup = self
            .hls_runtime_startup
            .lock()
            .expect("HLS runtime startup lock poisoned");
        assert!(!startup.worker_running);
        assert!(startup.pending.is_none());
        startup.pending = Some(PendingHlsRuntimeStartup {
            finalizer_restore_sessions: None,
            completed_cache_session_ids: Arc::new(HashSet::new()),
            reconciliation_session_ids: restored_sessions
                .iter()
                .map(|session| session.id.clone())
                .collect(),
            reconciliation_sessions: restored_sessions,
            restorable_completed_session_ids: Arc::new(completed_session_ids),
            finalizer_owned_session_ids: Arc::new(finalizer_owned_session_ids),
        });
        drop(startup);
        self.ensure_hls_runtime_startup();
    }

    fn resume_incomplete_hls_cache_finalizers(
        &self,
        restored_sessions: &[crate::hls::HlsPlaybackSession],
        completed_session_ids: &HashSet<String>,
    ) -> HashSet<String> {
        let mut owned_session_ids = HashSet::new();
        if !self.supports_completed_hls_cache_playback() {
            return owned_session_ids;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            return owned_session_ids;
        }

        for session in restored_sessions {
            let Some(task_id) = self.startup_hls_finalizer_task_id(session, completed_session_ids)
            else {
                continue;
            };
            if session.transcoding.state == HlsTranscodingPlanState::Ready
                && self.hls_transcoding_execution_config().is_none()
            {
                continue;
            }
            if self
                .tasks
                .hls_session_has_online_playback_after_cache_fill_failure(&task_id, &session.id)
            {
                continue;
            }
            owned_session_ids.insert(session.id.clone());
            if completed_session_ids.contains(&session.id) && self.tasks.persistence_available() {
                let completion = {
                    let _lifecycle_guard = self.hls_task_lifecycle_guard();
                    if !self.startup_hls_finalizer_task_is_current(
                        &task_id,
                        session,
                        completed_session_ids,
                    ) {
                        owned_session_ids.remove(&session.id);
                        continue;
                    }
                    self.hls_sessions
                        .insert(sanitized_completed_session(session));
                    if let Err(status) =
                        self.repair_restored_completed_hls_fill_total(&task_id, session)
                    {
                        Some((
                            Err(status),
                            HlsCacheStore::completed_library_item_id(&session.id),
                        ))
                    } else {
                        match self.hls_cache.save_completed_session(session) {
                            Ok(()) => {
                                let completed_playback_session =
                                    playback_session_from_hls_cache_session(session);
                                let library_item_id =
                                    HlsCacheStore::completed_library_item_id(&session.id);
                                let _deletion_guard = self.completed_hls_mutation_guard();
                                Some((
                                    self.tasks
                                        .complete_playback_hls_session_cached_with_metadata(
                                            &task_id,
                                            &session.id,
                                            library_item_id.clone(),
                                            completed_playback_session,
                                        ),
                                    library_item_id,
                                ))
                            }
                            Err(error) => {
                                eprintln!(
                                    "Failed to sanitize completed HLS cache session {} during startup restore: {error}",
                                    session.id
                                );
                                None
                            }
                        }
                    }
                };
                if let Some((completion, library_item_id)) = completion {
                    match completion {
                        Ok(task)
                            if self.tasks.playback_task_has_completed_hls_cache_item(
                                &task,
                                &session.id,
                                &library_item_id,
                            ) =>
                        {
                            if let Err(error) = self.enforce_hls_cache_quota(
                                "after_hls_finalization",
                                [session.id.clone()],
                                0,
                            ) {
                                eprintln!(
                                    "Failed to run HLS cache eviction after startup finalization for task {}: {error}",
                                    session.id
                                );
                            }
                            continue;
                        }
                        Ok(_) => continue,
                        Err(status) => {
                            eprintln!(
                                "Failed to mark restored HLS playback task {} cached during startup restore: {status}",
                                session.id
                            );
                            if status.code() != tonic::Code::Unavailable {
                                continue;
                            }
                        }
                    }
                }
            }

            {
                let _lifecycle_guard = self.hls_task_lifecycle_guard();
                if !self.startup_hls_finalizer_task_is_current(
                    &task_id,
                    session,
                    completed_session_ids,
                ) {
                    owned_session_ids.remove(&session.id);
                    continue;
                }
                self.enqueue_hls_cache_fill_demoted(
                    task_id,
                    session.clone(),
                    HlsCacheFinalizationFailureMode::FailRestoredTask,
                );
            }
        }
        owned_session_ids
    }

    fn startup_hls_finalizer_task_id(
        &self,
        session: &HlsPlaybackSession,
        completed_session_ids: &HashSet<String>,
    ) -> Option<String> {
        if completed_session_ids.contains(&session.id)
            && let Some(task) = self.tasks.playback_task_for_any_hls_session(&session.id)
        {
            let library_item_id = HlsCacheStore::completed_library_item_id(&session.id);
            if self.tasks.playback_task_has_completed_hls_cache_item(
                &task,
                &session.id,
                &library_item_id,
            ) && hls_fill_status_needs_verified_completion_repair(
                &task,
                &session.id,
                &session.variant.id,
            ) {
                return Some(task.id);
            }
        }
        self.tasks.playable_task_id_for_hls_session(&session.id)
    }

    fn startup_hls_finalizer_task_is_current(
        &self,
        task_id: &str,
        session: &HlsPlaybackSession,
        completed_session_ids: &HashSet<String>,
    ) -> bool {
        if completed_session_ids.contains(&session.id) {
            if self
                .tasks
                .playable_task_id_for_hls_session(&session.id)
                .as_deref()
                == Some(task_id)
            {
                return true;
            }
            let Some(task) = self.tasks.playback_task_for_any_hls_session(&session.id) else {
                return false;
            };
            return task.id == task_id
                && self.tasks.playback_task_has_completed_hls_cache_item(
                    &task,
                    &session.id,
                    &HlsCacheStore::completed_library_item_id(&session.id),
                );
        }
        self.tasks
            .playable_task_id_for_hls_session(&session.id)
            .as_deref()
            == Some(task_id)
    }

    fn repair_restored_completed_hls_fill_total(
        &self,
        task_id: &str,
        session: &HlsPlaybackSession,
    ) -> Result<(), Status> {
        let task = self.tasks.get_task(task_id)?;
        if !hls_fill_status_needs_verified_completion_repair(
            &task,
            &session.id,
            &session.variant.id,
        ) {
            return Ok(());
        }
        let total_bytes = self
            .hls_cache
            .completed_primary_resource_bytes(session)
            .ok()
            .filter(|total_bytes| *total_bytes > 0)
            .ok_or_else(|| {
                Status::unavailable(
                    "Verified completed HLS media byte total is not currently available.",
                )
            })?;
        let status = crate::grpc_services::hls_cache_fill_status(
            session,
            HlsCacheFillState::Completed,
            HlsCacheFillFailureKind::Unspecified,
            total_bytes,
            Some(total_bytes),
            "Selected video and audio are complete for offline playback.",
        );
        match self
            .tasks
            .update_hls_cache_fill_status_from_verified_completion(task_id, &session.id, status)?
        {
            Some(_) => Ok(()),
            None => Err(Status::unavailable(
                "Completed HLS fill status repair is waiting for task-state recovery.",
            )),
        }
    }

    pub(crate) fn enqueue_hls_cache_fill_foreground(
        &self,
        task_id: String,
        session: HlsPlaybackSession,
        failure_mode: HlsCacheFinalizationFailureMode,
    ) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            eprintln!("HLS cache fill worker could not start outside a Tokio runtime.");
            return;
        };
        let session_task_id = task_id.clone();
        let should_start_worker =
            self.hls_fill_scheduler
                .enqueue_foreground(task_id, session.clone(), failure_mode);
        if self.hls_fill_scheduler.owns_session(&session.id) {
            let _ = self.tasks.update_hls_cache_fill_status(
                &session_task_id,
                &session.id,
                crate::grpc_services::hls_cache_fill_status(
                    &session,
                    crate::generated::tvos_net_player::v1::HlsCacheFillState::Queued,
                    crate::generated::tvos_net_player::v1::HlsCacheFillFailureKind::Unspecified,
                    0,
                    hls_session_declared_size_bytes(&session),
                    "Queued for offline filling.",
                ),
            );
        }
        if should_start_worker {
            handle.spawn(crate::grpc_services::run_hls_cache_fill_worker(
                self.clone(),
            ));
        }
    }

    pub(crate) fn enqueue_hls_cache_fill_demoted(
        &self,
        task_id: String,
        session: HlsPlaybackSession,
        failure_mode: HlsCacheFinalizationFailureMode,
    ) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            eprintln!("HLS cache fill worker could not start outside a Tokio runtime.");
            return;
        };
        let session_task_id = task_id.clone();
        let should_start_worker =
            self.hls_fill_scheduler
                .enqueue_demoted(task_id, session.clone(), failure_mode);
        if self.hls_fill_scheduler.owns_session(&session.id) {
            let _ = self.tasks.update_hls_cache_fill_status(
                &session_task_id,
                &session.id,
                crate::grpc_services::hls_cache_fill_status(
                    &session,
                    crate::generated::tvos_net_player::v1::HlsCacheFillState::Queued,
                    crate::generated::tvos_net_player::v1::HlsCacheFillFailureKind::Unspecified,
                    0,
                    hls_session_declared_size_bytes(&session),
                    "Queued for offline filling.",
                ),
            );
        }
        if should_start_worker {
            handle.spawn(crate::grpc_services::run_hls_cache_fill_worker(
                self.clone(),
            ));
        }
    }

    pub fn spawn_bilibili_task_worker(
        &self,
        adapter: Arc<dyn BilibiliDownloadAdapter>,
        max_concurrent_tasks: usize,
    ) -> JoinHandle<()> {
        let _ = self.ensure_pending_file_cleanup_worker();
        let cleanup_runtime = Arc::clone(&self.pending_file_cleanup_runtime);
        let tasks = Arc::clone(&self.tasks);
        let credentials_configured = self.options.bbdown_credential_path.is_some();
        tokio::spawn(async move {
            let _cleanup_runtime = cleanup_runtime;
            run_bilibili_task_worker(tasks, adapter, max_concurrent_tasks, credentials_configured)
                .await;
        })
    }

    pub fn spawn_configured_bilibili_task_worker(&self) -> Option<JoinHandle<()>> {
        if !self.options.bilibili_worker_enabled {
            return None;
        }

        Some(
            self.spawn_bilibili_task_worker(
                Arc::new(
                    BbdownBilibiliAdapter::new_with_resolver_routing(
                        Arc::clone(&self.options),
                        Arc::clone(&self.library),
                        Arc::clone(&self.bilibili_resolution_blocking_permits),
                        Arc::clone(&self.resolver_settings),
                        Arc::clone(&self.resolver_routing),
                    )
                    .with_cdn_history(Arc::clone(&self.cdn_history)),
                ),
                BBDOWN_WORKER_MAX_CONCURRENT_TASKS,
            ),
        )
    }

    /// Ensures one cleanup worker is active for this shared application state.
    /// The worker stays alive while the shared state or a worker spawned from it is retained.
    pub fn ensure_pending_file_cleanup_worker(&self) -> bool {
        self.pending_file_cleanup_runtime
            .ensure_running(Arc::clone(&self.tasks))
    }

    #[cfg(test)]
    fn pending_file_cleanup_worker_start_count(&self) -> usize {
        self.pending_file_cleanup_runtime.start_count()
    }

    pub(crate) fn list_completed_hls_library_items(&self) -> Vec<LibraryItem> {
        if !self.supports_completed_hls_cache_playback() {
            return Vec::new();
        }
        self.hls_cache
            .list_completed_library_items()
            .into_iter()
            .filter(|item| self.completed_hls_task_is_authorized(&item.source_id))
            .collect()
    }

    pub(crate) fn get_completed_hls_library_item(&self, item_id: &str) -> Option<LibraryItem> {
        if !self.supports_completed_hls_cache_playback() {
            return None;
        }
        let session_id = HlsCacheStore::session_id_from_library_item_id(item_id)?;
        if !self.completed_hls_task_is_authorized(&session_id) {
            return None;
        }
        self.hls_cache.get_completed_library_item(item_id)
    }

    pub(crate) fn create_completed_hls_playback_source(
        &self,
        item_id: &str,
        variant_id: &str,
        uri: String,
    ) -> Option<PlaybackSource> {
        let _quota_lock = self
            .hls_cache_quota_enforcement_lock
            .lock()
            .expect("HLS cache quota enforcement lock poisoned");
        if !self.supports_completed_hls_cache_playback() {
            return None;
        }
        let session_id = HlsCacheStore::session_id_from_library_item_id(item_id)?;
        if !self.completed_hls_task_is_authorized(&session_id) {
            return None;
        }
        let source = self
            .hls_cache
            .create_playback_source(item_id, variant_id, uri)?;
        self.note_hls_cache_playback_use(&session_id);
        Some(source)
    }

    pub(crate) fn hls_playback_session_for_serving(
        &self,
        session_id: &str,
    ) -> Option<HlsPlaybackSessionHandle> {
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id) {
            return None;
        }
        let _quota_lock = self
            .hls_cache_quota_enforcement_lock
            .lock()
            .expect("HLS cache quota enforcement lock poisoned");
        let was_registered = self.hls_sessions.get(session_id).is_some();
        if was_registered && !self.registered_hls_session_is_authorized_for_serving(session_id) {
            self.remove_hls_playback_session(session_id);
            return None;
        }
        if self.hls_playback_session(session_id).is_none() {
            self.fail_unrestorable_hls_playback_session_if_cache_is_accessible(session_id);
            return None;
        }
        let handle = self.hls_sessions.get_with_generation(session_id)?;
        if !was_registered || self.restored_hls_playback_source_needs_refresh(&handle.session) {
            refresh_restored_hls_playback_source_for_session(
                &self.tasks,
                &self.playback_uri_factory,
                &handle.session,
                self.completed_hls_task_is_authorized(session_id),
            );
        }
        self.note_hls_cache_playback_use(session_id);
        Some(handle)
    }

    pub(crate) fn registered_hls_session_is_authorized_for_serving(
        &self,
        session_id: &str,
    ) -> bool {
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id) {
            return false;
        }
        if self.completed_hls_task_is_authorized(session_id) {
            return true;
        }

        let Ok(task) = self.tasks.get_task(session_id) else {
            return self.tasks.is_playback_result_session_playable(
                session_id,
                self.supports_completed_hls_cache_playback(),
            );
        };
        if task.kind() != TaskKind::BilibiliProgressivePlayback {
            return false;
        }

        match task.state() {
            TaskState::Playable => self
                .tasks
                .is_hls_session_playable_for_task(&task.id, session_id),
            TaskState::Completed => false,
            _ => false,
        }
    }

    #[cfg(test)]
    pub(crate) fn quarantine_hls_session_for_tests(&self, session_id: String) {
        let mut startup = self
            .hls_runtime_startup
            .lock()
            .expect("HLS runtime startup lock poisoned");
        startup.pending = Some(PendingHlsRuntimeStartup {
            finalizer_restore_sessions: None,
            completed_cache_session_ids: Arc::new(HashSet::new()),
            reconciliation_sessions: Vec::new(),
            reconciliation_session_ids: HashSet::from([session_id]),
            restorable_completed_session_ids: Arc::new(HashSet::new()),
            finalizer_owned_session_ids: Arc::new(HashSet::new()),
        });
    }

    pub(crate) async fn delete_local_library_item(&self, item_id: &str) -> Result<bool, Status> {
        if self.library.publication_restoration_is_pending() {
            return Err(Status::unavailable(
                "Library publication state is unavailable; repair task state and restart.",
            ));
        }
        let Some(deletion) =
            self.library
                .prepare_item_deletion(item_id)
                .await
                .map_err(|error| {
                    Status::internal(format!("Failed to prepare library item deletion: {error}"))
                })?
        else {
            return Ok(false);
        };
        let permit = tokio::time::timeout(
            LOCAL_LIBRARY_DELETION_ADMISSION_TIMEOUT,
            Arc::clone(&self.local_library_deletion_permits).acquire_owned(),
        )
        .await
        .map_err(|_| {
            Status::resource_exhausted("Library deletion is busy; retry the request shortly.")
        })?
        .map_err(|_| Status::unavailable("Library deletion is shutting down."))?;
        let tasks = Arc::clone(&self.tasks);
        let task_result_pages = Arc::clone(&self.task_result_pages);

        tokio::task::spawn_blocking(move || {
            // Keep the admission slot until detached work finishes after RPC cancellation.
            let _permit = permit;
            let library_item_id = deletion.item_id().to_owned();
            let prepared = tasks.tombstone_library_item_before_delete(
                deletion.item_id(),
                deletion.relative_path(),
            )?;
            invalidate_task_result_pages_before_library_deletion(
                &tasks,
                &task_result_pages,
                &library_item_id,
                prepared.updated_task_ids(),
            );
            prepared.delete()
        })
        .await
        .map_err(|error| {
            eprintln!("Failed to join local library deletion operation: {error}");
            Status::internal("Library deletion failed unexpectedly.")
        })?
    }

    pub(crate) async fn delete_completed_hls_library_item(
        &self,
        item_id: &str,
    ) -> Result<Option<bool>, Status> {
        let Some(session_id) = HlsCacheStore::session_id_from_library_item_id(item_id) else {
            return Ok(None);
        };
        if !self.supports_completed_hls_cache_playback() {
            return Ok(Some(false));
        }

        loop {
            let sessions_to_wait_for = {
                let _lifecycle_guard = self.hls_task_lifecycle_guard();
                let _quota_guard = self
                    .hls_cache_quota_enforcement_lock
                    .lock()
                    .expect("HLS cache quota enforcement lock poisoned");
                let _deletion_guard = self
                    .completed_hls_deletion_lock
                    .lock()
                    .expect("completed HLS deletion lock poisoned");
                self.ensure_task_state_durable_for_hls_deletion()?;

                let pending_session_ids = self
                    .pending_hls_session_cleanups
                    .lock()
                    .expect("pending HLS cleanup lock poisoned")
                    .get(item_id);
                let plan = if let Some(pending_session_ids) = pending_session_ids {
                    CompletedHlsDeletionPlan {
                        session_ids: pending_session_ids,
                        task_cleanup: None,
                        affected_task_ids: Vec::new(),
                    }
                } else {
                    let authorized = self.get_completed_hls_library_item(item_id).is_some();
                    if !authorized && self.hls_cache.get_completed_library_item(item_id).is_none() {
                        return Ok(Some(false));
                    }
                    if !authorized
                        && self
                            .tasks
                            .playback_task_for_any_hls_session(&session_id)
                            .is_some()
                    {
                        return Ok(Some(false));
                    }
                    if authorized {
                        let affected_task_ids = self
                            .tasks
                            .playback_task_for_any_hls_session(&session_id)
                            .map(|task| vec![task.id])
                            .unwrap_or_default();
                        let session_ids =
                            self.completed_hls_delete_session_ids(&session_id, item_id);
                        let task_cleanup = self
                            .completed_hls_task_cleanup_item(&session_id, item_id)
                            .unwrap_or_else(|| (session_id.clone(), item_id.to_owned()));
                        CompletedHlsDeletionPlan {
                            session_ids,
                            task_cleanup: Some(task_cleanup),
                            affected_task_ids,
                        }
                    } else {
                        CompletedHlsDeletionPlan {
                            session_ids: vec![session_id.clone()],
                            task_cleanup: None,
                            affected_task_ids: Vec::new(),
                        }
                    }
                };

                let session_ids = plan.session_ids.iter().cloned().collect::<HashSet<_>>();
                if !self.hls_fill_scheduler.cancel_sessions(&session_ids) {
                    session_ids
                } else {
                    if let Some((task_cleanup_session_id, task_cleanup_library_item_id)) =
                        plan.task_cleanup
                        && !self.tasks.remove_completed_playback_task(
                            &task_cleanup_session_id,
                            &task_cleanup_library_item_id,
                        )?
                    {
                        return Ok(Some(false));
                    }
                    invalidate_task_result_pages_before_library_deletion(
                        &self.tasks,
                        &self.task_result_pages,
                        item_id,
                        &plan.affected_task_ids,
                    );
                    self.remove_hls_sessions_for_library_item(item_id, &plan.session_ids)?;
                    return Ok(Some(true));
                }
            };

            self.hls_fill_scheduler
                .cancel_sessions_and_wait(&sessions_to_wait_for)
                .await;
        }
    }

    fn ensure_task_state_durable_for_hls_deletion(&self) -> Result<(), Status> {
        if !self.tasks.persistence_configured()
            || self.tasks.persistence_available()
            || self.tasks.retry_pending_persistence()
        {
            return Ok(());
        }
        Err(Status::unavailable(
            "Task state is not durable enough to delete HLS cache data.",
        ))
    }

    pub(crate) fn completed_hls_mutation_guard(&self) -> std::sync::MutexGuard<'_, ()> {
        self.completed_hls_deletion_lock
            .lock()
            .expect("completed HLS deletion lock poisoned")
    }

    pub(crate) fn hls_task_lifecycle_guard(&self) -> std::sync::MutexGuard<'_, ()> {
        self.hls_task_lifecycle_lock
            .lock()
            .expect("HLS task lifecycle lock poisoned")
    }

    fn completed_hls_delete_session_ids(
        &self,
        session_id: &str,
        library_item_id: &str,
    ) -> Vec<String> {
        self.tasks
            .completed_playback_task_for_any_hls_session(session_id)
            .filter(|task| {
                task.kind() == TaskKind::BilibiliProgressivePlayback
                    && task.state() == TaskState::Completed
                    && self.completed_hls_cache_entry_belongs_to_task(task, session_id)
                    && !self.completed_hls_cache_entry_is_completed_secondary_result_item(
                        task,
                        session_id,
                        library_item_id,
                    )
            })
            .map(|task| self.tasks.playback_hls_session_ids(&task.id))
            .filter(|session_ids| !session_ids.is_empty())
            .unwrap_or_else(|| vec![session_id.to_owned()])
    }

    fn completed_hls_task_cleanup_item(
        &self,
        session_id: &str,
        library_item_id: &str,
    ) -> Option<(String, String)> {
        let task = self.tasks.playback_task_for_any_hls_session(session_id)?;
        if task.kind() != TaskKind::BilibiliProgressivePlayback
            || !matches!(task.state(), TaskState::Playable | TaskState::Completed)
            || !self.completed_hls_cache_entry_belongs_to_task(&task, session_id)
        {
            return None;
        }
        if self.completed_hls_cache_entry_is_completed_secondary_result_item(
            &task,
            session_id,
            library_item_id,
        ) {
            return Some((session_id.to_owned(), library_item_id.to_owned()));
        }
        if task.state() != TaskState::Completed {
            return None;
        }
        if task.library_item_id.is_empty() {
            return None;
        }
        let removal_session_id =
            HlsCacheStore::session_id_from_library_item_id(&task.library_item_id)
                .or_else(|| {
                    task.playback_session
                        .as_ref()
                        .map(|session| session.id.clone())
                })
                .unwrap_or_else(|| task.id.clone());
        Some((removal_session_id, task.library_item_id))
    }

    #[cfg(test)]
    pub(crate) fn completed_hls_task_cleanup_item_for_tests(
        &self,
        session_id: &str,
        library_item_id: &str,
    ) -> Option<(String, String)> {
        self.completed_hls_task_cleanup_item(session_id, library_item_id)
    }

    fn remove_hls_sessions_for_library_item(
        &self,
        library_item_id: &str,
        session_ids: &[String],
    ) -> Result<(), Status> {
        self.remove_hls_sessions_tracking_failures(library_item_id, session_ids)
            .map_err(|error| {
                Status::internal(format!(
                    "Failed to delete completed HLS cache item: {error}"
                ))
            })
    }

    pub(crate) fn remove_task_hls_sessions_tracking_failures(
        &self,
        task_id: &str,
        session_ids: &[String],
    ) -> io::Result<()> {
        let mut visited = HashSet::new();
        let mut first_error = None;
        for session_id in session_ids {
            if !visited.insert(session_id.as_str()) {
                continue;
            }
            self.remove_hls_playback_session(session_id);
            let cleanup_key = format!("task-terminal:{task_id}:{session_id}");
            if let Err(error) = self.remove_hls_sessions_tracking_failures(
                &cleanup_key,
                std::slice::from_ref(session_id),
            ) {
                first_error.get_or_insert(error);
            }
        }
        if let Some(error) = first_error {
            return Err(error);
        }
        Ok(())
    }

    pub(crate) async fn remove_task_hls_sessions_after_cancel(
        &self,
        task_id: &str,
        session_ids: &[String],
    ) -> io::Result<()> {
        let mut visited = HashSet::new();
        let mut failed_session_ids = Vec::new();
        let mut first_error = None;
        for session_id in session_ids {
            if !visited.insert(session_id.as_str()) {
                continue;
            }
            let guard = match self.hls_cache.begin_session_removal(session_id).await {
                Ok(guard) => guard,
                Err(error) => {
                    failed_session_ids.push(session_id.clone());
                    first_error.get_or_insert_with(|| io::Error::other(error.to_string()));
                    continue;
                }
            };
            match self.hls_cache.remove_session(session_id) {
                Ok(()) => {
                    guard.commit();
                    self.remove_hls_playback_session(session_id);
                }
                Err(error) => {
                    drop(guard);
                    failed_session_ids.push(session_id.clone());
                    first_error.get_or_insert(error);
                }
            }
        }
        let cleanup_key = format!("task-terminal:{task_id}");
        self.pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock poisoned")
            .record(cleanup_key, failed_session_ids);
        if let Some(error) = first_error {
            return Err(error);
        }
        Ok(())
    }

    fn remove_hls_sessions_tracking_failures(
        &self,
        cleanup_key: &str,
        session_ids: &[String],
    ) -> io::Result<()> {
        let (failed_session_ids, first_error) =
            self.remove_hls_sessions_collecting_failures(session_ids);
        self.pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock poisoned")
            .record(cleanup_key.to_owned(), failed_session_ids);
        if let Some(error) = first_error {
            return Err(error);
        }
        Ok(())
    }

    fn retry_pending_hls_session_cleanups(&self) -> HashSet<String> {
        let pending = self
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock poisoned")
            .entries();
        for (cleanup_key, session_ids) in pending {
            if let Err(error) =
                self.remove_hls_sessions_tracking_failures(&cleanup_key, &session_ids)
            {
                eprintln!("Failed to retry pending HLS cache cleanup for {cleanup_key}: {error}");
            }
        }
        self.retry_hls_cleanup_overflow_scan_batch();
        self.pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock poisoned")
            .retained_session_ids()
    }

    fn retry_hls_cleanup_overflow_scan_batch(&self) {
        if self.tasks.persistence_configured() && !self.tasks.persistence_available() {
            return;
        }
        let mut scan = {
            let mut pending = self
                .pending_hls_session_cleanups
                .lock()
                .expect("pending HLS cleanup lock poisoned");
            match pending.take_or_start_overflow_scan(&self.hls_cache) {
                Ok(Some(scan)) => scan,
                Ok(None) => return,
                Err(error) => {
                    eprintln!("Failed to start bounded HLS cleanup overflow scan: {error}");
                    return;
                }
            }
        };

        let mut exhausted = false;
        for _ in 0..HLS_CLEANUP_OVERFLOW_SCAN_BATCH_ENTRIES {
            let session_id = match scan.directories.next_session_id() {
                Some(Ok(Some(session_id))) => session_id,
                Some(Ok(None)) => continue,
                Some(Err(error)) => {
                    scan.retry_required = true;
                    eprintln!("Failed to read an HLS cleanup overflow directory entry: {error}");
                    continue;
                }
                None => {
                    exhausted = true;
                    break;
                }
            };
            match self.hls_cleanup_overflow_decision(&session_id) {
                HlsCleanupOverflowDecision::Authorized => continue,
                HlsCleanupOverflowDecision::RetryLater => {
                    scan.retry_required = true;
                    continue;
                }
                HlsCleanupOverflowDecision::Remove => {}
            }
            if self.tasks.persistence_configured() && !self.tasks.persistence_available() {
                scan.retry_required = true;
                break;
            }
            let guard = match self.hls_cache.try_begin_session_removal(&session_id) {
                Ok(Some(guard)) => guard,
                Ok(None) => {
                    scan.retry_required = true;
                    continue;
                }
                Err(error) => {
                    scan.retry_required = true;
                    eprintln!(
                        "Failed to guard overflow HLS cache cleanup for {session_id}: {error}"
                    );
                    continue;
                }
            };
            match self.hls_cache.remove_session(&session_id) {
                Ok(()) => {
                    guard.commit();
                    self.remove_hls_playback_session(&session_id);
                }
                Err(error) => {
                    drop(guard);
                    scan.retry_required = true;
                    eprintln!(
                        "Failed to retry overflow HLS cache cleanup for {session_id}: {error}"
                    );
                }
            }
        }

        let mut pending = self
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock poisoned");
        if exhausted {
            pending.finish_overflow_scan(scan.retry_required);
        } else {
            pending.overflow_scan = Some(scan);
        }
    }

    fn hls_cleanup_overflow_decision(&self, session_id: &str) -> HlsCleanupOverflowDecision {
        if self
            .tasks
            .task_authorizes_hls_session_for_cleanup(session_id)
        {
            return HlsCleanupOverflowDecision::Authorized;
        }
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id)
            || self.hls_cache_session_has_finalization_protection(session_id)
            || self.hls_fill_scheduler.owns_session(session_id)
        {
            return HlsCleanupOverflowDecision::RetryLater;
        }
        HlsCleanupOverflowDecision::Remove
    }

    fn remove_hls_sessions_collecting_failures(
        &self,
        session_ids: &[String],
    ) -> (Vec<String>, Option<io::Error>) {
        let mut removed = HashSet::new();
        let mut failed_session_ids = Vec::new();
        let mut first_error = None;
        for session_id in session_ids {
            if !removed.insert(session_id) {
                continue;
            }
            let guard = match self.hls_cache.try_begin_session_removal(session_id) {
                Ok(Some(guard)) => guard,
                Ok(None) => {
                    failed_session_ids.push(session_id.clone());
                    first_error.get_or_insert_with(|| {
                        io::Error::new(
                            io::ErrorKind::WouldBlock,
                            "HLS session has active range work",
                        )
                    });
                    continue;
                }
                Err(error) => {
                    failed_session_ids.push(session_id.clone());
                    first_error.get_or_insert_with(|| io::Error::other(error.to_string()));
                    continue;
                }
            };
            match self.hls_cache.remove_session(session_id) {
                Ok(()) => {
                    guard.commit();
                    self.remove_hls_playback_session(session_id);
                }
                Err(error) => {
                    drop(guard);
                    failed_session_ids.push(session_id.clone());
                    first_error.get_or_insert(error);
                }
            }
        }
        (failed_session_ids, first_error)
    }

    pub(crate) fn register_hls_playback_session(&self, session: HlsPlaybackSession) -> u64 {
        let session_id = session.id.clone();
        self.hls_sessions
            .insert_with_generation_update(session, |generation| {
                self.hls_network_policy
                    .advance_session_generation(&session_id, generation);
                self.hls_playback_contexts.remove_session(&session_id);
            })
    }

    pub(crate) fn remove_hls_playback_session(&self, session_id: &str) {
        self.hls_sessions
            .remove_with_generation_update(session_id, |generation| {
                self.hls_network_policy
                    .remove_session_generation(session_id, generation);
                self.hls_playback_contexts.remove_session(session_id);
            });
        self.hls_media_refresh.remove_session(session_id);
        self.hls_playback_progress.remove_session(session_id);
    }

    /// Returns timing only when one live context has a fresh sample and its session generation is current.
    /// This does not prove that any HTTP request belongs to the returned owner.
    #[allow(dead_code)]
    pub(crate) fn sole_current_hls_playback_context(&self) -> Option<PlaybackContextSnapshot> {
        let snapshot = self.hls_playback_contexts.sole_live_snapshot()?;
        let generation_is_current = self
            .hls_sessions
            .get_with_generation(&snapshot.session_id)
            .is_some_and(|current| current.generation == snapshot.session_generation);
        if !generation_is_current {
            self.hls_playback_contexts.remove_context_if_binding(
                &snapshot.context_id,
                &snapshot.session_id,
                snapshot.session_generation,
            );
            return None;
        }
        Some(snapshot)
    }

    #[allow(dead_code)]
    pub(crate) fn current_hls_playback_context_for_reader(
        &self,
        http_reader_id: &str,
    ) -> Option<PlaybackContextSnapshot> {
        let snapshot = self
            .hls_playback_contexts
            .sole_live_snapshot_for_reader(http_reader_id)?;
        let generation_is_current = self
            .hls_sessions
            .get_with_generation(&snapshot.session_id)
            .is_some_and(|current| current.generation == snapshot.session_generation);
        if !generation_is_current {
            self.hls_playback_contexts.remove_context_if_binding(
                &snapshot.context_id,
                &snapshot.session_id,
                snapshot.session_generation,
            );
            return None;
        }
        Some(snapshot)
    }

    pub(crate) async fn refresh_hls_media_requests<F>(
        &self,
        failed: &HlsPlaybackSession,
        control: &F,
    ) -> Result<HlsPlaybackSession, hls_media_refresh::HlsMediaRefreshError>
    where
        F: Fn() -> hls_cache::HlsCacheFillControl + Send + Sync,
    {
        self.refresh_hls_media_requests_inner(failed, None, control)
            .await
    }

    pub(crate) async fn refresh_hls_media_requests_for_resource<F>(
        &self,
        failed: &HlsPlaybackSession,
        failed_resource: &HlsMediaResource,
        control: &F,
    ) -> Result<HlsPlaybackSession, hls_media_refresh::HlsMediaRefreshError>
    where
        F: Fn() -> hls_cache::HlsCacheFillControl + Send + Sync,
    {
        self.refresh_hls_media_requests_inner(failed, Some(failed_resource), control)
            .await
    }

    async fn refresh_hls_media_requests_inner<F>(
        &self,
        failed: &HlsPlaybackSession,
        failed_resource: Option<&HlsMediaResource>,
        control: &F,
    ) -> Result<HlsPlaybackSession, hls_media_refresh::HlsMediaRefreshError>
    where
        F: Fn() -> hls_cache::HlsCacheFillControl + Send + Sync,
    {
        use hls_media_refresh::{
            HlsMediaRefreshError as RefreshError, await_plan_with_control, check_control,
            failed_media_request_was_refreshed, preserve_concurrent_media_request_updates,
            same_hls_media_refresh_binding,
        };

        check_control(control)?;
        let identity = failed
            .accepted_identity
            .as_ref()
            .filter(|identity| identity.is_refresh_complete())
            .ok_or(RefreshError::Unavailable)?;
        let mut current = self.current_refresh_session(failed, identity)?;
        if failed_media_request_was_refreshed(failed, &current.session, failed_resource) {
            return Ok(current.session);
        }

        let (entry, _refresh_guard) = self
            .hls_media_refresh
            .lock_session(&failed.id, control)
            .await?;
        check_control(control)?;
        current = self.current_refresh_session(failed, identity)?;
        if failed_media_request_was_refreshed(failed, &current.session, failed_resource) {
            return Ok(current.session);
        }
        let attempt_started = std::time::Instant::now();
        let resource_id = failed_resource.map(|resource| resource.id.as_str());
        if !entry.begin_attempt(resource_id, attempt_started) {
            return Err(RefreshError::Unavailable);
        }

        let result = async {
            let cancellation = BilibiliTaskCancellation::default();
            let request = self
                .tasks
                .hls_media_refresh_request(&failed.id, identity.clone(), cancellation.clone())
                .ok_or(RefreshError::Unavailable)?;
            let _planning_activity = self.begin_playback_planning();
            let planning_permits = Arc::clone(&self.playback_planning_permits);
            let playback_planner = Arc::clone(&self.playback_planner);
            let plan = await_plan_with_control(
                async move {
                    let _permit = planning_permits.acquire_owned().await.map_err(|_| {
                        crate::bilibili_worker::BilibiliDownloadError::Failed(
                            "Playback planning concurrency limiter is unavailable.".to_owned(),
                        )
                    })?;
                    playback_planner.refresh_media(request).await
                },
                &cancellation,
                control,
                hls_media_refresh::HLS_MEDIA_REFRESH_TIMEOUT,
            )
            .await?;
            check_control(control)?;
            let _lifecycle_guard = self.hls_task_lifecycle_guard();
            let _completed_mutation_guard = self.completed_hls_mutation_guard();
            check_control(control)?;
            let current = self.current_refresh_session(failed, identity)?;
            if failed_media_request_was_refreshed(failed, &current.session, failed_resource) {
                return Ok(current.session);
            }
            let mut replacement = current
                .session
                .with_refreshed_media_requests(&plan)
                .map_err(|_| RefreshError::IdentityMismatch)?;
            if !same_hls_media_refresh_binding(&current.session, &replacement) {
                return Err(RefreshError::IdentityMismatch);
            }
            preserve_concurrent_media_request_updates(
                failed,
                &current.session,
                &mut replacement,
                resource_id,
            );
            let cache = self.hls_cache.clone();
            let saved = self
                .hls_sessions
                .replace_media_requests_if_current(&current, replacement.clone(), || {
                    cache.save_refreshed_session(&current.session, &replacement)
                })
                .map_err(RefreshError::Persistence)?;
            if !saved {
                return Err(RefreshError::Unavailable);
            }
            Ok(replacement)
        }
        .await;
        if matches!(
            &result,
            Err(RefreshError::Cancelled | RefreshError::Preempted)
        ) {
            entry.clear_attempt_if_current(resource_id, attempt_started);
        }
        result
    }

    fn current_refresh_session(
        &self,
        failed: &HlsPlaybackSession,
        identity: &crate::bilibili_playback::BilibiliContentIdentity,
    ) -> Result<HlsPlaybackSessionHandle, hls_media_refresh::HlsMediaRefreshError> {
        use hls_media_refresh::{
            HlsMediaRefreshError as RefreshError, same_hls_media_refresh_binding,
        };

        let handle = self
            .hls_sessions
            .get_with_generation(&failed.id)
            .ok_or(RefreshError::Unavailable)?;
        let task_id = self
            .tasks
            .playable_task_id_for_hls_session(&failed.id)
            .ok_or(RefreshError::Unavailable)?;
        let task = self
            .tasks
            .get_task(&task_id)
            .map_err(|_| RefreshError::Unavailable)?;
        if task.kind() != TaskKind::BilibiliProgressivePlayback
            || !self
                .tasks
                .is_hls_session_refreshable_for_task(&task_id, &failed.id)
        {
            return Err(RefreshError::Unavailable);
        }
        let Some(current_identity) = handle.session.accepted_identity.as_ref() else {
            return Err(RefreshError::Unavailable);
        };
        if !current_identity.is_refresh_complete() {
            return Err(RefreshError::Unavailable);
        }
        if current_identity != identity || !same_hls_media_refresh_binding(failed, &handle.session)
        {
            return Err(RefreshError::IdentityMismatch);
        }
        Ok(handle)
    }

    pub(crate) fn register_completed_hls_runtime_session(&self, session: &HlsPlaybackSession) {
        self.register_completed_hls_runtime_session_with_grace(
            session,
            HLS_COMPLETION_STALE_CLIENT_GRACE_PERIOD,
        );
    }

    fn register_completed_hls_runtime_session_with_grace(
        &self,
        session: &HlsPlaybackSession,
        grace_period: Duration,
    ) {
        let runtime_session = completed_runtime_session(session);
        let sanitized_session = sanitized_completed_session(session);
        let session_id = runtime_session.id.clone();
        let deadline = MonotonicInstant::now()
            .checked_add(grace_period)
            .expect("HLS completion grace deadline should fit in Instant");
        let generation = self
            .hls_sessions
            .insert_with_scrub_deadline_and_generation_update(
                runtime_session,
                sanitized_session,
                deadline,
                |generation| {
                    self.hls_network_policy
                        .advance_session_generation(&session.id, generation);
                    self.hls_playback_contexts.remove_session(&session.id);
                },
            );

        let registry = self.hls_sessions.clone();
        tokio::spawn(async move {
            tokio::time::sleep(grace_period).await;
            registry.scrub_generation(&session_id, generation);
        });
    }

    pub(crate) fn begin_playback_planning(&self) -> PlaybackPlanningActivityGuard {
        self.playback_planning_active_jobs
            .fetch_add(1, Ordering::SeqCst);
        PlaybackPlanningActivityGuard {
            active_jobs: Arc::clone(&self.playback_planning_active_jobs),
        }
    }

    pub(crate) fn error_detail_for_log(&self, detail: &dyn Display) -> String {
        error_detail_for_log(self.options.bbdown_credential_path.is_some(), detail)
    }

    pub(crate) fn error_detail_for_client(&self, detail: &dyn Display) -> String {
        credential_safe_client_error(self.options.bbdown_credential_path.is_some(), detail)
    }

    pub(crate) fn cancellation_detail_for_client(&self, detail: &str) -> String {
        credential_safe_client_cancellation(self.options.bbdown_credential_path.is_some(), detail)
    }

    pub(crate) fn error_with_context_for_client(
        &self,
        context: &'static str,
        detail: &dyn Display,
    ) -> String {
        credential_safe_client_error_with_context(
            self.options.bbdown_credential_path.is_some(),
            context,
            detail,
        )
    }

    pub(crate) fn bilibili_error_details_are_sensitive(&self) -> bool {
        self.options.bbdown_credential_path.is_some()
    }

    #[doc(hidden)]
    pub fn background_work_is_idle(&self) -> bool {
        let (range_active, range_reservations) = self.hls_cache.range_activity_counts();
        self.playback_planning_active_jobs.load(Ordering::SeqCst) == 0
            && self.playback_planning_permits.available_permits()
                == self.options.bilibili_worker_max_concurrent_tasks.max(1)
            && self.hls_cache_finalization_permits.available_permits()
                == HLS_CACHE_FINALIZATION_MAX_CONCURRENT_TASKS
            && self.local_library_deletion_permits.available_permits()
                == LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS
            && self.lan_transcoding_permits.available_permits()
                == self.options.lan_transcoding_max_concurrent_jobs.max(1)
            && self.lan_transcoding_active_job_count() == 0
            && self.hls_fill_scheduler.is_idle()
            && range_active == 0
            && range_reservations == 0
    }

    #[doc(hidden)]
    pub fn cancel_hls_fill_work_for_task(&self, task_id: &str) {
        self.hls_fill_scheduler.cancel_task(task_id);
    }

    #[doc(hidden)]
    pub async fn cancel_hls_fill_work_for_task_and_wait(&self, task_id: &str) {
        self.hls_fill_scheduler.cancel_task_and_wait(task_id).await;
    }

    #[doc(hidden)]
    pub async fn shutdown_hls_fill_worker(&self) {
        self.hls_fill_scheduler.shutdown_and_wait_for_worker().await;
        self.hls_cache.drain_range_writers().await;
    }

    #[doc(hidden)]
    pub async fn shutdown_cdn_history_writer(&self) {
        self.cdn_history.shutdown_and_wait().await;
    }

    #[doc(hidden)]
    pub fn background_work_diagnostics(&self) -> String {
        let (hls_fill_current, hls_fill_foreground, hls_fill_demoted) =
            self.hls_fill_scheduler.diagnostic_counts();
        let (range_active, range_reservations) = self.hls_cache.range_activity_counts();
        format!(
            "planning_active={}, planning_permits={}/{}, finalization_permits={}/{}, library_deletion_permits={}/{}, transcoding_active={}, transcoding_permits={}/{}, hls_fill_current={}, hls_fill_foreground={}, hls_fill_demoted={}, range_active={}, range_reservations={}",
            self.playback_planning_active_jobs.load(Ordering::SeqCst),
            self.playback_planning_permits.available_permits(),
            self.options.bilibili_worker_max_concurrent_tasks.max(1),
            self.hls_cache_finalization_permits.available_permits(),
            HLS_CACHE_FINALIZATION_MAX_CONCURRENT_TASKS,
            self.local_library_deletion_permits.available_permits(),
            LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS,
            self.lan_transcoding_active_job_count(),
            self.lan_transcoding_permits.available_permits(),
            self.options.lan_transcoding_max_concurrent_jobs.max(1),
            hls_fill_current,
            hls_fill_foreground,
            hls_fill_demoted,
            range_active,
            range_reservations,
        )
    }

    fn completed_hls_task_is_authorized(&self, session_id: &str) -> bool {
        if !self.supports_completed_hls_cache_playback() {
            return false;
        }
        let Some(task) = self.tasks.playback_task_for_any_hls_session(session_id) else {
            return false;
        };

        if task.kind() != TaskKind::BilibiliProgressivePlayback {
            return false;
        }
        let library_item_id = HlsCacheStore::completed_library_item_id(session_id);
        if !self.tasks.playback_task_has_completed_hls_cache_item(
            &task,
            session_id,
            &library_item_id,
        ) {
            return false;
        }
        self.ensure_completed_hls_session_registered(session_id)
    }

    pub(crate) fn supports_completed_hls_cache_playback(&self) -> bool {
        self.completed_hls_cache_playback_supported
    }

    pub(crate) fn hls_cache_policy(&self) -> HlsCacheEvictionPolicy {
        HlsCacheEvictionPolicy {
            max_bytes: self.options.hls_cache_max_bytes,
            high_watermark_percent: self.options.hls_cache_high_watermark_percent,
            low_watermark_percent: self.options.hls_cache_low_watermark_percent,
        }
    }

    pub(crate) fn hls_cache_status(&self) -> io::Result<HlsCacheStatusSnapshot> {
        Ok(HlsCacheStatusSnapshot {
            policy: self.hls_cache_policy(),
            usage: self.hls_cache.usage_snapshot()?,
            last_eviction: self
                .last_hls_cache_eviction
                .lock()
                .expect("HLS cache eviction summary lock poisoned")
                .clone(),
        })
    }

    pub(crate) fn lan_transcoding_active_job_count(&self) -> usize {
        self.lan_transcoding_active_jobs.load(Ordering::SeqCst)
    }

    pub(crate) fn hls_transcoding_execution_config(&self) -> Option<HlsTranscodingExecutionConfig> {
        if !self.options.lan_transcoding_enabled {
            return None;
        }

        Some(HlsTranscodingExecutionConfig {
            ffmpeg_path: self.options.lan_transcoding_ffmpeg_path.clone(),
            permits: Arc::clone(&self.lan_transcoding_permits),
            active_job_count: Arc::clone(&self.lan_transcoding_active_jobs),
        })
    }

    pub(crate) fn hls_weak_network_status(&self) -> HlsWeakNetworkSnapshot {
        self.hls_network_policy.snapshot()
    }

    pub(crate) fn record_hls_playback_progress(
        &self,
        report: PlaybackProgressReport,
    ) -> PlaybackProgressRecordOutcome {
        let Some(session_id) = session_id_from_report(&report) else {
            return PlaybackProgressRecordOutcome {
                accepted: false,
                session_id: String::new(),
                message: "Playback URI does not identify an HLS cache session.".to_owned(),
            };
        };

        let intent = report.intent;
        let should_promote = intent.promotes_hls_cache_fill();
        let restart_current = matches!(intent, PlaybackProgressIntent::Seek);
        if !self.registered_hls_session_is_authorized_for_serving(&session_id) {
            return PlaybackProgressRecordOutcome {
                accepted: false,
                session_id,
                message: "Playback URI does not identify a known HLS cache session.".to_owned(),
            };
        }

        let outcome = self.hls_playback_progress.record(report);
        let promoted_before_quota_lock = outcome.accepted
            && should_promote
            && self.promote_hls_cache_fill_for_playback(&session_id, restart_current);

        {
            let _quota_lock = self
                .hls_cache_quota_enforcement_lock
                .lock()
                .expect("HLS cache quota enforcement lock poisoned");
            if !self.registered_hls_session_is_authorized_for_serving(&session_id) {
                self.hls_playback_progress.remove_session(&session_id);
                return PlaybackProgressRecordOutcome {
                    accepted: false,
                    session_id,
                    message: "Playback URI does not identify a known HLS cache session.".to_owned(),
                };
            }

            if outcome.accepted {
                self.note_hls_cache_playback_use(&outcome.session_id);
            }
        }
        if outcome.accepted && should_promote && !promoted_before_quota_lock {
            self.promote_hls_cache_fill_for_playback(&outcome.session_id, restart_current);
        }
        outcome
    }

    pub(crate) fn hls_playback_progress_status(&self) -> HlsPlaybackProgressSnapshot {
        self.hls_playback_progress.snapshot()
    }

    pub(crate) fn hls_playback_progress_for_session(
        &self,
        session_id: &str,
    ) -> Option<HlsPlaybackProgressSnapshot> {
        self.hls_playback_progress.snapshot_for_session(session_id)
    }

    fn promote_hls_cache_fill_for_playback(&self, session_id: &str, restart_current: bool) -> bool {
        let promoted = self
            .hls_fill_scheduler
            .promote_session_to_foreground(session_id, restart_current);
        if promoted {
            eprintln!("Promoted HLS cache fill for active playback session {session_id}.");
        }
        promoted
    }

    pub(crate) fn protect_hls_cache_session_from_eviction(
        &self,
        session_id: &str,
    ) -> HlsCacheEvictionProtectionGuard {
        let session_id = session_id.to_owned();
        // Protection registration and physical deletion share this linearization point.
        let _deletion_guard = self.completed_hls_mutation_guard();
        {
            let mut protected_session_ids = self
                .hls_cache_eviction_protected_session_ids
                .lock()
                .expect("HLS cache eviction protection lock poisoned");
            *protected_session_ids.entry(session_id.clone()).or_insert(0) += 1;
        }
        HlsCacheEvictionProtectionGuard {
            session_id,
            protected_session_ids: Arc::clone(&self.hls_cache_eviction_protected_session_ids),
        }
    }

    pub(crate) fn note_hls_cache_playback_use(&self, session_id: &str) {
        let expires_at = SystemTime::now()
            .checked_add(HLS_CACHE_PLAYBACK_LEASE_DURATION)
            .unwrap_or_else(SystemTime::now);
        self.hls_cache_playback_leases
            .lock()
            .expect("HLS cache playback lease lock poisoned")
            .insert(session_id.to_owned(), expires_at);
    }

    fn recently_used_hls_cache_session_ids(&self) -> HashSet<String> {
        let now = SystemTime::now();
        let mut playback_leases = self
            .hls_cache_playback_leases
            .lock()
            .expect("HLS cache playback lease lock poisoned");
        playback_leases.retain(|_, expires_at| *expires_at > now);
        playback_leases.keys().cloned().collect()
    }

    fn hls_cache_session_has_finalization_protection(&self, session_id: &str) -> bool {
        self.hls_cache_eviction_protected_session_ids
            .lock()
            .expect("HLS cache eviction protection lock poisoned")
            .contains_key(session_id)
    }

    fn hls_cache_session_is_currently_protected_from_eviction(
        &self,
        session_id: &str,
        stable_protected_session_ids: &HashSet<String>,
    ) -> bool {
        stable_protected_session_ids.contains(session_id)
            || self.hls_cache_session_has_finalization_protection(session_id)
    }

    pub(crate) fn enforce_hls_cache_quota(
        &self,
        reason: &str,
        protected_session_ids: impl IntoIterator<Item = String>,
        projected_added_bytes: u64,
    ) -> io::Result<Option<HlsCacheEvictionSummary>> {
        self.enforce_hls_cache_quota_until_cancelled(
            reason,
            protected_session_ids,
            projected_added_bytes,
            || false,
        )
    }

    pub(crate) fn enforce_hls_cache_quota_until_cancelled(
        &self,
        reason: &str,
        protected_session_ids: impl IntoIterator<Item = String>,
        projected_added_bytes: u64,
        should_cancel: impl Fn() -> bool,
    ) -> io::Result<Option<HlsCacheEvictionSummary>> {
        let policy = self.hls_cache_policy();
        if should_cancel() {
            return Ok(None);
        }

        let _quota_lock = self
            .hls_cache_quota_enforcement_lock
            .lock()
            .expect("HLS cache quota enforcement lock poisoned");
        if should_cancel() {
            return Ok(None);
        }
        let pending_cleanup_session_ids = {
            let _deletion_guard = self.completed_hls_mutation_guard();
            if should_cancel() {
                return Ok(None);
            }
            self.retry_pending_hls_session_cleanups()
        };
        if should_cancel() {
            return Ok(None);
        }
        if !policy.eviction_enabled() {
            return Ok(None);
        }
        let entries = self.hls_cache.completed_cache_entries()?;
        let partial_entries = self.hls_cache.partial_cache_entries()?;
        let completed_entry_sizes_by_session_id = entries
            .iter()
            .map(|entry| (entry.session_id.clone(), entry.size_bytes))
            .collect::<HashMap<_, _>>();
        let partial_entry_sizes_by_session_id = partial_entries
            .iter()
            .map(|entry| (entry.session_id.clone(), entry.size_bytes))
            .collect::<HashMap<_, _>>();
        let usage = self.hls_cache.usage_snapshot()?;
        let started_used_bytes = usage.used_bytes;
        let projected_used_bytes = started_used_bytes.saturating_add(projected_added_bytes);
        if projected_used_bytes <= policy.high_watermark_bytes() {
            return Ok(None);
        }

        let explicitly_protected_session_ids =
            protected_session_ids.into_iter().collect::<HashSet<_>>();
        let recent_playback_session_ids = self.recently_used_hls_cache_session_ids();
        let mut completed_group_protected_session_ids = explicitly_protected_session_ids;
        completed_group_protected_session_ids.extend(recent_playback_session_ids.iter().cloned());
        completed_group_protected_session_ids.extend(pending_cleanup_session_ids);
        let mut stable_protected_session_ids = completed_group_protected_session_ids.clone();
        stable_protected_session_ids.extend(self.tasks.protected_hls_cache_session_ids());
        let partial_protected_session_ids = completed_group_protected_session_ids.clone();
        let target_used_bytes = policy
            .low_watermark_bytes()
            .saturating_sub(projected_added_bytes);
        let mut finished_used_bytes = started_used_bytes;
        let mut evicted_bytes = 0_u64;
        let mut evicted_session_ids = Vec::new();
        let mut evicted_session_id_set = HashSet::new();

        let mut cancelled = false;
        for entry in entries {
            if finished_used_bytes <= target_used_bytes {
                break;
            }
            if evicted_session_id_set.contains(&entry.session_id) {
                continue;
            }
            if should_cancel() {
                cancelled = true;
                break;
            }
            let session_ids =
                self.completed_hls_delete_session_ids(&entry.session_id, &entry.library_item_id);
            if session_ids
                .iter()
                .any(|session_id| evicted_session_id_set.contains(session_id))
            {
                continue;
            }
            let protected_session_ids_for_completed_entry =
                if self.completed_hls_cache_entry_belongs_to_completed_task(&entry) {
                    &completed_group_protected_session_ids
                } else {
                    &stable_protected_session_ids
                };
            if session_ids.iter().any(|session_id| {
                self.hls_cache_session_is_currently_protected_from_eviction(
                    session_id,
                    protected_session_ids_for_completed_entry,
                )
            }) {
                continue;
            }
            if !self.completed_hls_cache_entry_is_evictable(&entry) {
                continue;
            }
            if should_cancel() {
                cancelled = true;
                break;
            }
            if session_ids.iter().any(|session_id| {
                self.hls_cache_session_is_currently_protected_from_eviction(
                    session_id,
                    protected_session_ids_for_completed_entry,
                )
            }) {
                continue;
            }
            let _deletion_guard = self.completed_hls_mutation_guard();
            if should_cancel() {
                cancelled = true;
                break;
            }
            if session_ids.iter().any(|session_id| {
                self.hls_cache_session_is_currently_protected_from_eviction(
                    session_id,
                    protected_session_ids_for_completed_entry,
                )
            }) || !self.completed_hls_cache_entry_is_evictable(&entry)
            {
                continue;
            }
            let mut removal_guards = HashMap::new();
            let mut removal_busy = false;
            for session_id in &session_ids {
                match self.hls_cache.try_begin_session_removal(session_id) {
                    Ok(Some(guard)) => {
                        removal_guards.insert(session_id.clone(), guard);
                    }
                    Ok(None) => {
                        removal_busy = true;
                        break;
                    }
                    Err(error) => return Err(io::Error::other(error.to_string())),
                }
            }
            if removal_busy {
                drop(removal_guards);
                continue;
            }
            let affected_task_ids = self
                .tasks
                .playback_task_for_any_hls_session(&entry.session_id)
                .map(|task| vec![task.id])
                .unwrap_or_default();
            if !self.remove_evicted_completed_hls_task(&entry)? {
                continue;
            }
            invalidate_task_result_pages_before_library_deletion(
                &self.tasks,
                &self.task_result_pages,
                &entry.library_item_id,
                &affected_task_ids,
            );
            let mut failed_session_ids = Vec::new();
            let mut first_remove_error = None;
            for session_id in &session_ids {
                let guard = removal_guards
                    .remove(session_id)
                    .expect("completed HLS session removal guard missing");
                match self.hls_cache.remove_session(session_id) {
                    Ok(()) => {
                        guard.commit();
                        self.remove_hls_playback_session(session_id);
                    }
                    Err(error) => {
                        drop(guard);
                        failed_session_ids.push(session_id.clone());
                        first_remove_error.get_or_insert(error);
                    }
                }
            }
            self.pending_hls_session_cleanups
                .lock()
                .expect("pending HLS cleanup lock poisoned")
                .record(entry.library_item_id.clone(), failed_session_ids);
            if let Some(error) = first_remove_error {
                return Err(error);
            }
            let removed_bytes = session_ids.iter().fold(0_u64, |total, session_id| {
                total.saturating_add(
                    completed_entry_sizes_by_session_id
                        .get(session_id)
                        .or_else(|| partial_entry_sizes_by_session_id.get(session_id))
                        .copied()
                        .unwrap_or_default(),
                )
            });
            finished_used_bytes = finished_used_bytes.saturating_sub(removed_bytes);
            evicted_bytes = evicted_bytes.saturating_add(removed_bytes);
            for session_id in session_ids {
                if evicted_session_id_set.insert(session_id.clone()) {
                    evicted_session_ids.push(session_id);
                }
            }
        }
        for entry in partial_entries {
            if finished_used_bytes <= target_used_bytes {
                break;
            }
            if evicted_session_id_set.contains(&entry.session_id) {
                continue;
            }
            if should_cancel() {
                cancelled = true;
                break;
            }
            if self.hls_cache_session_is_currently_protected_from_eviction(
                &entry.session_id,
                &partial_protected_session_ids,
            ) {
                continue;
            }
            let _deletion_guard = self.completed_hls_mutation_guard();
            if should_cancel() {
                cancelled = true;
                break;
            }
            if self.hls_cache_session_is_currently_protected_from_eviction(
                &entry.session_id,
                &partial_protected_session_ids,
            ) {
                continue;
            }
            let removal_guard = match self.hls_cache.try_begin_session_removal(&entry.session_id) {
                Ok(Some(guard)) => guard,
                Ok(None) => continue,
                Err(error) => return Err(io::Error::other(error.to_string())),
            };
            if let Err(error) = self
                .hls_cache
                .remove_session_managed_resources_for_eviction(&entry.session_id)
            {
                drop(removal_guard);
                return Err(error);
            }
            drop(removal_guard);
            finished_used_bytes = finished_used_bytes.saturating_sub(entry.size_bytes);
            evicted_bytes = evicted_bytes.saturating_add(entry.size_bytes);
            if evicted_session_id_set.insert(entry.session_id.clone()) {
                evicted_session_ids.push(entry.session_id);
            }
        }

        if cancelled && evicted_session_ids.is_empty() {
            return Ok(None);
        }

        Ok(Some(self.record_hls_cache_eviction_summary(
            HlsCacheEvictionSummary {
                reason: reason.to_owned(),
                started_used_bytes,
                finished_used_bytes,
                target_used_bytes,
                projected_added_bytes,
                evicted_bytes,
                evicted_session_ids,
                target_reached: finished_used_bytes.saturating_add(projected_added_bytes)
                    <= policy.low_watermark_bytes(),
                completed_at: SystemTime::now(),
            },
        )))
    }

    fn record_hls_cache_eviction_summary(
        &self,
        summary: HlsCacheEvictionSummary,
    ) -> HlsCacheEvictionSummary {
        *self
            .last_hls_cache_eviction
            .lock()
            .expect("HLS cache eviction summary lock poisoned") = Some(summary.clone());
        summary
    }

    fn completed_hls_cache_entry_is_evictable(&self, entry: &HlsCacheCompletedEntry) -> bool {
        if self.completed_hls_cache_entry_matches_completed_task(entry) {
            return true;
        }
        if self.completed_hls_cache_entry_belongs_to_completed_task(entry)
            && self
                .tasks
                .completed_playback_task_for_hls_session(&entry.session_id)
                .is_none()
        {
            return true;
        }

        let Some(task) = self
            .tasks
            .completed_playback_task_for_hls_session(&entry.session_id)
        else {
            return self.tasks.persistence_available();
        };
        if task.kind() != TaskKind::BilibiliProgressivePlayback {
            return false;
        }
        match task.state() {
            TaskState::Completed => {
                if task.library_item_id == entry.library_item_id {
                    return true;
                }

                self.fail_completed_hls_task_after_cache_restore(&entry.session_id);
                true
            }
            TaskState::Succeeded | TaskState::Failed | TaskState::Cancelled => true,
            _ => false,
        }
    }

    fn completed_hls_cache_entry_matches_completed_task(
        &self,
        entry: &HlsCacheCompletedEntry,
    ) -> bool {
        let Some(task) = self
            .tasks
            .completed_playback_task_for_any_hls_session(&entry.session_id)
        else {
            return false;
        };

        task.kind() == TaskKind::BilibiliProgressivePlayback
            && task.state() == TaskState::Completed
            && self.tasks.completed_playback_task_matches_hls_cache_item(
                &task,
                &entry.session_id,
                &entry.library_item_id,
            )
    }

    fn completed_hls_cache_entry_belongs_to_completed_task(
        &self,
        entry: &HlsCacheCompletedEntry,
    ) -> bool {
        let Some(task) = self
            .tasks
            .completed_playback_task_for_any_hls_session(&entry.session_id)
        else {
            return false;
        };

        task.kind() == TaskKind::BilibiliProgressivePlayback
            && task.state() == TaskState::Completed
            && self.completed_hls_cache_entry_belongs_to_task(&task, &entry.session_id)
    }

    fn completed_hls_cache_entry_belongs_to_task(&self, task: &Task, session_id: &str) -> bool {
        self.tasks
            .playback_hls_session_ids(&task.id)
            .iter()
            .any(|task_session_id| task_session_id == session_id)
    }

    fn completed_hls_cache_entry_is_primary_task_item(
        &self,
        task: &Task,
        session_id: &str,
        library_item_id: &str,
    ) -> bool {
        if task.library_item_id != library_item_id {
            return false;
        }
        HlsCacheStore::session_id_from_library_item_id(&task.library_item_id)
            .is_some_and(|task_session_id| task_session_id == session_id)
            || task
                .playback_session
                .as_ref()
                .is_some_and(|session| session.id == session_id)
            || task.id == session_id
    }

    fn completed_hls_cache_entry_is_completed_secondary_result_item(
        &self,
        task: &Task,
        session_id: &str,
        library_item_id: &str,
    ) -> bool {
        !self.completed_hls_cache_entry_is_primary_task_item(task, session_id, library_item_id)
            && task.result_items.iter().any(|item| {
                item.library_item_id == library_item_id
                    && item.state == i32::from(TaskState::Completed)
                    && (item.id == session_id
                        || item
                            .playback_source
                            .as_ref()
                            .is_some_and(|source| source.item_id == session_id)
                        || item
                            .playback_session
                            .as_ref()
                            .is_some_and(|session| session.id == session_id))
            })
    }

    fn remove_evicted_completed_hls_task(
        &self,
        entry: &HlsCacheCompletedEntry,
    ) -> io::Result<bool> {
        let Some((removal_session_id, removal_library_item_id)) =
            self.completed_hls_task_cleanup_item(&entry.session_id, &entry.library_item_id)
        else {
            return Ok(true);
        };
        self.tasks
            .remove_completed_playback_task(&removal_session_id, &removal_library_item_id)
            .map_err(|status| {
                io::Error::other(format!(
                    "failed to persist HLS playback task removal before evicting {}: {status}",
                    entry.session_id
                ))
            })
    }

    pub fn spawn_hls_cache_quota_monitor(&self) -> Option<JoinHandle<()>> {
        Some(self.spawn_hls_cache_quota_monitor_at_interval(HLS_CACHE_EVICTION_CHECK_INTERVAL))
    }

    fn spawn_hls_cache_quota_monitor_at_interval(
        &self,
        check_interval: Duration,
    ) -> JoinHandle<()> {
        let state = self.clone();
        tokio::spawn(async move {
            let start = tokio::time::Instant::now() + check_interval;
            let mut interval = tokio::time::interval_at(start, check_interval);
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                interval.tick().await;
                if let Err(error) = state.enforce_hls_cache_quota("periodic", Vec::new(), 0) {
                    eprintln!("Failed to run periodic HLS cache eviction: {error}");
                }
            }
        })
    }

    #[cfg(test)]
    pub(crate) fn spawn_hls_cache_quota_monitor_for_tests(
        &self,
        check_interval: Duration,
    ) -> JoinHandle<()> {
        self.spawn_hls_cache_quota_monitor_at_interval(check_interval)
    }

    pub(crate) fn hls_playback_session(&self, session_id: &str) -> Option<HlsPlaybackSession> {
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id) {
            return None;
        }
        if let Some(session) = self.hls_sessions.get(session_id) {
            return Some(session);
        }
        self.ensure_hls_session_registered(session_id)
            .then(|| self.hls_sessions.get(session_id))
            .flatten()
    }

    fn ensure_hls_session_registered(&self, session_id: &str) -> bool {
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id) {
            return false;
        }
        if self.hls_sessions.get(session_id).is_some() {
            return true;
        }
        let Ok(task) = self.tasks.get_task(session_id) else {
            if self.completed_hls_task_is_authorized(session_id) {
                return self.ensure_completed_hls_session_registered(session_id);
            }
            if !self.tasks.is_playback_result_session_playable(
                session_id,
                self.supports_completed_hls_cache_playback(),
            ) {
                return false;
            }
            let Some(session) = self.hls_cache.playback_session(session_id) else {
                return false;
            };
            self.register_hls_playback_session(session);
            return true;
        };
        if task.kind() != TaskKind::BilibiliProgressivePlayback {
            return false;
        }

        match task.state() {
            TaskState::Playable => {
                if !self
                    .tasks
                    .is_hls_session_playable_for_task(&task.id, session_id)
                {
                    return false;
                }
                let Some(session) = self.hls_cache.playback_session(session_id) else {
                    return false;
                };
                self.register_hls_playback_session(session);
                true
            }
            TaskState::Completed => {
                if !self.supports_completed_hls_cache_playback() {
                    return false;
                }
                let library_item_id = HlsCacheStore::completed_library_item_id(session_id);
                if !self.tasks.playback_task_has_completed_hls_cache_item(
                    &task,
                    session_id,
                    &library_item_id,
                ) {
                    self.fail_completed_hls_task_after_cache_restore(session_id);
                    return false;
                }
                self.ensure_completed_hls_session_registered(session_id)
            }
            _ => false,
        }
    }

    fn ensure_completed_hls_session_registered(&self, session_id: &str) -> bool {
        if self.hls_session_is_quarantined_during_startup_reconciliation(session_id) {
            return false;
        }
        if self.hls_sessions.get(session_id).is_some() {
            return true;
        }
        let Some(session) = self.hls_cache.completed_session(session_id) else {
            return false;
        };
        self.register_hls_playback_session(sanitized_completed_session(&session));
        true
    }

    fn hls_session_is_quarantined_during_startup_reconciliation(&self, session_id: &str) -> bool {
        self.hls_runtime_startup
            .lock()
            .expect("HLS runtime startup lock poisoned")
            .pending
            .as_ref()
            .is_some_and(|pending| pending.reconciliation_session_ids.contains(session_id))
    }

    fn restored_hls_playback_source_needs_refresh(&self, session: &HlsPlaybackSession) -> bool {
        let existing_uri = self.tasks.hls_playback_source_uri(&session.id);
        let restored_uri = self
            .playback_uri_factory
            .create_hls_master_playlist_for_restored_task(&session.id, existing_uri.as_deref());
        existing_uri.as_deref() != Some(restored_uri.as_str())
    }

    fn fail_completed_hls_task_after_cache_restore(&self, session_id: &str) {
        self.remove_hls_playback_session(session_id);
        if let Err(status) = self
            .tasks
            .fail_unrestorable_playback_session_after_cache_restore(
                session_id,
                "Restored completed HLS cache item did not match the persisted playback task."
                    .to_owned(),
            )
        {
            eprintln!(
                "Failed to mark completed HLS playback task {session_id} failed after cache restore validation: {status}"
            );
        }
    }

    fn fail_unrestorable_hls_playback_session_if_cache_is_accessible(&self, session_id: &str) {
        if self.hls_cache.load_sessions().is_err() {
            return;
        }
        self.remove_hls_playback_session(session_id);
        if let Err(status) = self
            .tasks
            .fail_unrestorable_playback_session_after_cache_restore(
                session_id,
                "Restored HLS media session was missing from the cache.".to_owned(),
            )
        {
            eprintln!(
                "Failed to mark unrestorable HLS playback session {session_id} after cache restore validation: {status}"
            );
        }
    }
}

fn error_detail_for_log(credentials_configured: bool, detail: &dyn Display) -> String {
    if credentials_configured {
        CREDENTIAL_SAFE_LOG_DETAIL.to_owned()
    } else {
        detail.to_string()
    }
}

pub(crate) fn credential_safe_client_error(
    credentials_configured: bool,
    detail: &dyn Display,
) -> String {
    let detail = detail.to_string();
    if !credentials_configured {
        return detail;
    }

    let class = tagged_bilibili_failure_class(&detail)
        .unwrap_or_else(|| classify_bilibili_failure(&detail));
    format!(
        "{CREDENTIAL_SAFE_CLIENT_DETAIL} [{BILIBILI_FAILURE_CLASS_TAG}={}]",
        class.as_str()
    )
}

pub(crate) fn credential_safe_client_cancellation(
    credentials_configured: bool,
    detail: &str,
) -> String {
    if !credentials_configured
        || detail == CREDENTIAL_SAFE_CLIENT_CANCELLATION_DETAIL
        || task_registry::is_known_safe_cancellation_message(detail)
    {
        return detail.to_owned();
    }

    CREDENTIAL_SAFE_CLIENT_CANCELLATION_DETAIL.to_owned()
}

fn credential_safe_client_error_with_context(
    credentials_configured: bool,
    context: &'static str,
    detail: &dyn Display,
) -> String {
    let detail = credential_safe_client_error(credentials_configured, detail);
    if credentials_configured {
        format!("{detail} {context}.")
    } else {
        format!("{context}: {detail}")
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum BilibiliFailureClass {
    Credential,
    EmptyAccountState,
    UpstreamSchemaOrAvailability,
    RestrictedProxy,
    ServerBug,
}

impl BilibiliFailureClass {
    fn as_str(self) -> &'static str {
        match self {
            Self::Credential => "credential",
            Self::EmptyAccountState => "empty_account_state",
            Self::UpstreamSchemaOrAvailability => "upstream_schema_or_availability",
            Self::RestrictedProxy => "restricted_proxy",
            Self::ServerBug => "server_bug",
        }
    }
}

fn tagged_bilibili_failure_class(detail: &str) -> Option<BilibiliFailureClass> {
    if !detail.starts_with(CREDENTIAL_SAFE_CLIENT_DETAIL) {
        return None;
    }
    [
        BilibiliFailureClass::Credential,
        BilibiliFailureClass::EmptyAccountState,
        BilibiliFailureClass::RestrictedProxy,
        BilibiliFailureClass::UpstreamSchemaOrAvailability,
        BilibiliFailureClass::ServerBug,
    ]
    .into_iter()
    .find(|class| {
        detail.contains(&format!(
            "[{BILIBILI_FAILURE_CLASS_TAG}={}]",
            class.as_str()
        ))
    })
}

fn classify_bilibili_failure(detail: &str) -> BilibiliFailureClass {
    let detail = untagged_bilibili_failure_detail(detail);
    if contains_bilibili_failure_marker(
        &detail,
        &[
            "area",
            "region",
            "restricted",
            "proxy",
            "\u{5730}\u{533a}",
            "\u{7248}\u{6743}",
            "\u{4e0d}\u{53ef}\u{89c2}\u{770b}",
        ],
    ) {
        return BilibiliFailureClass::RestrictedProxy;
    }
    if contains_bilibili_failure_marker(
        &detail,
        &[
            "empty account",
            "watch later is empty",
            "history is empty",
            "\u{6ca1}\u{6709}\u{66f4}\u{591a}",
        ],
    ) {
        return BilibiliFailureClass::EmptyAccountState;
    }
    if contains_bilibili_failure_marker(
        &detail,
        &[
            "credential file",
            "credential store",
            "credential profile",
            "cookie",
            "login",
            "not logged",
            "sessdata",
            "csrf",
            "unauthorized",
            "-101",
            "\u{8d26}\u{53f7}\u{672a}\u{767b}\u{5f55}",
            "\u{672a}\u{767b}\u{5f55}",
        ],
    ) {
        return BilibiliFailureClass::Credential;
    }
    if contains_bilibili_failure_marker(
        &detail,
        &[
            "upstream",
            "schema",
            "availability",
            "playurl",
            "resolve",
            "selected bilibili item",
            "selected collection item",
            "was not found",
            "no longer matches",
            "failed to fetch",
            "request failed",
            "network",
            "connection",
            "timed out",
            "timeout",
            "temporarily unavailable",
            "http status",
            "missing field",
            "stream reset",
        ],
    ) {
        return BilibiliFailureClass::UpstreamSchemaOrAvailability;
    }
    BilibiliFailureClass::ServerBug
}

fn untagged_bilibili_failure_detail(detail: &str) -> String {
    let mut detail = detail.to_ascii_lowercase();
    for class in [
        BilibiliFailureClass::Credential,
        BilibiliFailureClass::EmptyAccountState,
        BilibiliFailureClass::RestrictedProxy,
        BilibiliFailureClass::UpstreamSchemaOrAvailability,
        BilibiliFailureClass::ServerBug,
    ] {
        detail = detail.replace(
            &format!("[{BILIBILI_FAILURE_CLASS_TAG}={}]", class.as_str()),
            "",
        );
    }
    detail
}

fn contains_bilibili_failure_marker(haystack: &str, needles: &[&str]) -> bool {
    needles.iter().any(|needle| haystack.contains(needle))
}

fn refresh_restored_hls_playback_source(
    tasks: &BilibiliTaskRegistry,
    playback_uri_factory: &PlaybackUriFactory,
    session: &crate::hls::HlsPlaybackSession,
    completed_session_ids: &HashSet<String>,
) {
    refresh_restored_hls_playback_source_for_session(
        tasks,
        playback_uri_factory,
        session,
        completed_session_ids.contains(&session.id),
    );
}

fn refresh_restored_hls_playback_source_for_session(
    tasks: &BilibiliTaskRegistry,
    playback_uri_factory: &PlaybackUriFactory,
    session: &crate::hls::HlsPlaybackSession,
    is_completed_session: bool,
) {
    let item_id = if is_completed_session {
        HlsCacheStore::completed_library_item_id(&session.id)
    } else {
        session.id.clone()
    };
    let existing_uri = tasks.hls_playback_source_uri(&session.id);
    let playback_source = PlaybackSource {
        item_id,
        variant_id: session.variant.id.clone(),
        protocol: PlaybackProtocol::Hls.into(),
        uri: playback_uri_factory
            .create_hls_master_playlist_for_restored_task(&session.id, existing_uri.as_deref()),
        expires_at: None,
    };
    let playback_session =
        is_completed_session.then(|| playback_session_from_hls_cache_session(session));

    if let Err(status) = tasks.refresh_hls_playback_source_with_metadata(
        &session.id,
        playback_source,
        playback_session,
    ) {
        eprintln!(
            "Failed to refresh restored HLS playback source for task {}: {status}",
            session.id
        );
    }
}

fn restored_hls_session_is_authorized(
    tasks: &BilibiliTaskRegistry,
    session_id: &str,
    completed_session_is_available: bool,
    completed_hls_cache_playback_supported: bool,
) -> bool {
    let Ok(task) = tasks.get_task(session_id) else {
        return tasks.is_playback_result_session_playable(
            session_id,
            completed_hls_cache_playback_supported,
        );
    };
    if task.kind() != TaskKind::BilibiliProgressivePlayback {
        return false;
    }

    match task.state() {
        TaskState::Playable => tasks.is_hls_session_playable_for_task(&task.id, session_id),
        TaskState::Completed => {
            completed_session_is_available
                && task.library_item_id == HlsCacheStore::completed_library_item_id(session_id)
        }
        _ => false,
    }
}

fn filter_authorized_restored_hls_sessions(
    tasks: &BilibiliTaskRegistry,
    hls_cache: &HlsCacheStore,
    restored_sessions: Vec<HlsPlaybackSession>,
    completed_session_ids: &HashSet<String>,
    completed_hls_cache_playback_supported: bool,
) -> (Vec<HlsPlaybackSession>, Vec<HlsPlaybackSession>) {
    let mut authorized_sessions = Vec::new();
    let mut retry_deletion_sessions = Vec::new();
    for session in restored_sessions {
        if restored_hls_session_is_authorized(
            tasks,
            &session.id,
            completed_session_ids.contains(&session.id),
            completed_hls_cache_playback_supported,
        ) {
            authorized_sessions.push(session);
            continue;
        }

        let removal_guard = match hls_cache.try_begin_session_removal(&session.id) {
            Ok(Some(guard)) => guard,
            Ok(None) => {
                retry_deletion_sessions.push(session);
                continue;
            }
            Err(error) => {
                eprintln!(
                    "Failed to guard unauthorized restored HLS session {}; retrying: {error}",
                    session.id
                );
                retry_deletion_sessions.push(session);
                continue;
            }
        };
        if let Err(error) = hls_cache.remove_session(&session.id) {
            drop(removal_guard);
            eprintln!(
                "Failed to remove unauthorized restored HLS session {}; retrying: {error}",
                session.id
            );
            retry_deletion_sessions.push(session);
        } else {
            removal_guard.commit();
        }
    }
    (authorized_sessions, retry_deletion_sessions)
}

fn build_hls_upstream_client() -> reqwest::Client {
    // Use a read timeout instead of a whole-request timeout so long segment streams
    // can continue as long as the upstream keeps making progress.
    reqwest::Client::builder()
        .connect_timeout(HLS_UPSTREAM_CONNECT_TIMEOUT)
        .read_timeout(HLS_UPSTREAM_READ_TIMEOUT)
        .pool_idle_timeout(Some(HLS_UPSTREAM_POOL_IDLE_TIMEOUT))
        .build()
        .expect("HLS upstream client should build")
}

pub async fn run(
    options: CacheServerOptions,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    if options.lan_listen_interface.is_some() {
        options.validate()?;
    }
    let state = AppState::new(options);
    run_with_state(state).await
}

pub async fn run_with_state(
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    if state.options.lan_listen_interface.is_some() {
        state.options.validate()?;
    }
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let grpc_addrs = state.options.grpc_listen_addrs()?;
    let media_addrs = state.options.media_listen_addrs()?;
    let grpc_listeners = bind_listener_group(grpc_addrs).await?;
    let media_listeners = bind_listener_group(media_addrs).await?;
    let grpc_state = state.clone();
    let media_state = state.clone();
    let mut grpc_servers = spawn_servers(grpc_listeners, grpc_state, run_grpc_listener);
    let mut media_servers = spawn_servers(media_listeners, media_state, run_media_listener);

    let _bonjour_advertisement = if state.options.lan_listen_interface.is_some() {
        None
    } else {
        match bonjour::BonjourAdvertisement::start(&state.options) {
            Ok(advertisement) => advertisement,
            Err(error) => {
                eprintln!("warning: Bonjour advertisement is unavailable: {error}");
                None
            }
        }
    };
    let _bilibili_worker_task = state.spawn_configured_bilibili_task_worker();
    let _hls_cache_quota_monitor = state.spawn_hls_cache_quota_monitor();

    let lan_runtime = async {
        if let Some(interface) = state.options.lan_listen_interface.clone() {
            let grpc_port = state.options.grpc_listen_addr()?.port();
            let media_port = state.options.media_listen_addr()?.port();
            lan_listeners::run(interface, grpc_port, media_port, state.clone()).await
        } else {
            std::future::pending().await
        }
    };
    tokio::pin!(lan_runtime);

    let result = tokio::select! {
        result = wait_for_server_result(&mut grpc_servers) => result,
        result = wait_for_server_result(&mut media_servers) => result,
        result = &mut lan_runtime => result,
        _ = shutdown_signal() => Ok(()),
    };
    state.shutdown_hls_fill_worker().await;
    state.shutdown_cdn_history_writer().await;
    result
}

pub async fn run_grpc_servers(
    addrs: Vec<SocketAddr>,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let listeners = bind_listener_group(addrs).await?;
    run_servers(listeners, state, run_grpc_listener).await
}

pub async fn run_grpc_server(
    addr: SocketAddr,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let listener = bind_tcp_listener(addr).await?;
    run_grpc_listener(listener, state).await
}

#[doc(hidden)]
pub async fn run_grpc_listener(
    listener: TcpListener,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let _ = state
        .credential_maintenance_runtime
        .ensure_running(Arc::clone(&state.options), state.bilibili_login.clone());
    Server::builder()
        .add_service(ServerServiceServer::new(ServerGrpcService::new(
            state.clone(),
        )))
        .add_service(LibraryServiceServer::new(LibraryGrpcService::new(
            state.clone(),
        )))
        .add_service(TaskServiceServer::new(TaskGrpcService::new(state.clone())))
        .add_service(CacheServiceServer::new(CacheGrpcService::new(state)))
        .serve_with_incoming(TcpListenerStream::new(listener))
        .await?;
    Ok(())
}

pub async fn run_media_servers(
    addrs: Vec<SocketAddr>,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let listeners = bind_listener_group(addrs).await?;
    run_servers(listeners, state, run_media_listener).await
}

pub async fn run_media_server(
    addr: SocketAddr,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let listener = bind_tcp_listener(addr).await?;
    run_media_listener(listener, state).await
}

#[doc(hidden)]
pub async fn run_media_listener(
    listener: TcpListener,
    state: AppState,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    axum::serve(listener, media_router(state)).await?;
    Ok(())
}

pub(crate) fn media_router(state: AppState) -> Router {
    state.ensure_hls_runtime_startup();
    let _ = state.ensure_pending_file_cleanup_worker();
    let _ = state
        .credential_maintenance_runtime
        .ensure_running(Arc::clone(&state.options), state.bilibili_login.clone());
    Router::new()
        .route("/", get(root))
        .merge(bilibili_login_http::router())
        .route(
            "/media/{item_id}/{variant_id}",
            get(media_get).head(media_head),
        )
        .route(
            "/resources/{resource_id}",
            get(resource_get).head(resource_head),
        )
        .route(
            "/hls/{session_id}/master.m3u8",
            get(hls_master_playlist_get_with_uri).head(hls_master_playlist_head_with_uri),
        )
        .route(
            "/hls/{session_id}/segments/{segment_id}",
            get(hls_segment_get_with_uri).head(hls_segment_head_with_uri),
        )
        .with_state(MediaState::new(state))
}

async fn run_servers<F, Fut>(
    listeners: Vec<TcpListener>,
    state: AppState,
    run_one: F,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>>
where
    F: Fn(TcpListener, AppState) -> Fut + Copy + Send + Sync + 'static,
    Fut: std::future::Future<Output = Result<(), Box<dyn std::error::Error + Send + Sync>>>
        + Send
        + 'static,
{
    let mut servers = spawn_servers(listeners, state, run_one);
    wait_for_server_result(&mut servers).await
}

type ServerTaskResult = Result<(), Box<dyn std::error::Error + Send + Sync>>;

fn spawn_servers<F, Fut>(
    listeners: Vec<TcpListener>,
    state: AppState,
    run_one: F,
) -> JoinSet<ServerTaskResult>
where
    F: Fn(TcpListener, AppState) -> Fut + Copy + Send + Sync + 'static,
    Fut: std::future::Future<Output = ServerTaskResult> + Send + 'static,
{
    let mut servers = JoinSet::new();
    for listener in listeners {
        let state = state.clone();
        servers.spawn(async move { run_one(listener, state).await });
    }

    servers
}

async fn wait_for_server_result(
    servers: &mut JoinSet<ServerTaskResult>,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    match servers
        .join_next()
        .await
        .expect("at least one listen address is required")
    {
        Ok(result) => result,
        Err(error) => Err(Box::new(error)),
    }
}

async fn root() -> axum::Json<serde_json::Value> {
    axum::Json(serde_json::json!({
        "service": "TVOSNetPlayer.CacheServer",
        "controlPlane": "gRPC",
        "mediaPlane": "HTTP"
    }))
}

async fn shutdown_signal() {
    let _ = tokio::signal::ctrl_c().await;
}

async fn bind_tcp_listener(addr: SocketAddr) -> io::Result<TcpListener> {
    const TCP_BACKLOG: i32 = 1024;

    let socket = match addr {
        SocketAddr::V4(_) => Socket::new(Domain::IPV4, Type::STREAM, Some(Protocol::TCP))?,
        SocketAddr::V6(_) => {
            let socket = Socket::new(Domain::IPV6, Type::STREAM, Some(Protocol::TCP))?;
            socket.set_only_v6(true)?;
            socket
        }
    };

    socket.set_reuse_address(true)?;
    socket.set_nonblocking(true)?;
    socket.bind(&addr.into())?;
    socket
        .listen(TCP_BACKLOG)
        .and_then(|()| TcpListener::from_std(socket.into()))
}

async fn bind_listener_group(addrs: Vec<SocketAddr>) -> io::Result<Vec<TcpListener>> {
    if addrs.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "at least one listen address is required",
        ));
    }

    let allow_optional_family_skip = addrs.len() > 1;
    let mut listeners = Vec::with_capacity(addrs.len());
    let mut first_optional_error = None;

    for addr in addrs {
        match bind_tcp_listener(addr).await {
            Ok(listener) => listeners.push(listener),
            Err(error)
                if allow_optional_family_skip && is_optional_address_family_unavailable(&error) =>
            {
                if first_optional_error.is_none() {
                    first_optional_error = Some(error);
                }
            }
            Err(error) => return Err(error),
        }
    }

    if listeners.is_empty() {
        return Err(first_optional_error.unwrap_or_else(|| {
            io::Error::new(
                io::ErrorKind::AddrNotAvailable,
                "no listen address is usable",
            )
        }));
    }

    Ok(listeners)
}

fn is_optional_address_family_unavailable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::AddrNotAvailable | io::ErrorKind::Unsupported
    )
}

#[cfg(test)]
mod tests {
    use std::{
        future::Future,
        io,
        net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener},
        path::PathBuf,
        pin::Pin,
        sync::atomic::AtomicBool,
        thread,
        time::Instant,
    };

    use super::*;
    use crate::{
        bbdown_adapter::{
            BilibiliHttpHeader, BilibiliMediaCacheKey, BilibiliMediaRequest,
            BilibiliMediaRequestKind,
        },
        bilibili_playback::{
            BilibiliContentIdentity, BilibiliContentKind, BilibiliPlaybackPlanner,
            BilibiliPlaybackPlanningRequest,
        },
        bilibili_resolution::BilibiliTaskCandidateRecord,
        bilibili_worker::BilibiliDownloadError,
        generated::tvos_net_player::v1::{
            BilibiliPlaybackSession, BilibiliPlaybackVariant, BilibiliTaskResultItem, TaskResult,
        },
        hls::{HlsAbrMetadata, HlsMediaResource, HlsVariant},
        hls_cache::HlsCacheFillControl,
        task_store::TaskStateStore,
        transcoding::HlsTranscodingPlan,
    };

    #[tokio::test]
    async fn opted_in_runtime_validates_programmatic_options_before_listening() {
        let error = run(CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            ..CacheServerOptions::default()
        })
        .await
        .expect_err("invalid programmatic LAN options should be rejected");

        assert!(
            error
                .to_string()
                .contains("requires an explicit PublicMediaBaseUri")
        );
    }

    #[test]
    fn credential_maintenance_requires_opt_in_storage_and_a_runtime() {
        let maintenance = CredentialMaintenanceRuntime::default();
        let manager = bilibili_login::BilibiliLoginManager::default();
        for options in [
            CacheServerOptions::default(),
            CacheServerOptions {
                allow_bilibili_login_sessions: true,
                ..CacheServerOptions::default()
            },
            CacheServerOptions {
                allow_bilibili_login_sessions: true,
                bbdown_credential_path: Some(PathBuf::from("missing-credentials.json")),
                ..CacheServerOptions::default()
            },
        ] {
            assert!(!maintenance.ensure_running(Arc::new(options), manager.clone()));
        }
        assert!(maintenance.worker.lock().expect("runtime worker").is_none());
    }

    #[tokio::test]
    async fn credential_maintenance_is_single_flight_and_stops_with_its_last_owner() {
        let temporary = tempfile::tempdir().expect("temporary directory");
        let options = Arc::new(CacheServerOptions {
            allow_bilibili_login_sessions: true,
            bbdown_credential_path: Some(temporary.path().join("missing-credentials.json")),
            bbdown_credential_profile: Some("default".to_owned()),
            ..CacheServerOptions::default()
        });
        let maintenance = Arc::new(CredentialMaintenanceRuntime::default());
        let other_owner = Arc::clone(&maintenance);
        let manager = bilibili_login::BilibiliLoginManager::default();
        assert!(maintenance.ensure_running(Arc::clone(&options), manager.clone()));
        let (first_id, abort) = {
            let worker = maintenance.worker.lock().expect("runtime worker");
            let worker = worker.as_ref().expect("maintenance task");
            (worker.id(), worker.abort_handle())
        };
        assert!(other_owner.ensure_running(options, manager));
        assert_eq!(
            first_id,
            other_owner
                .worker
                .lock()
                .expect("runtime worker")
                .as_ref()
                .expect("one task")
                .id()
        );
        drop(maintenance);
        assert!(!abort.is_finished());
        drop(other_owner);
        tokio::time::timeout(Duration::from_secs(1), async {
            while !abort.is_finished() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("last runtime owner must abort the task");
    }

    #[test]
    fn credential_safe_log_detail_omits_raw_upstream_error() {
        let detail = "https://example.test/video.m4s?access_key=credential-sensitive-marker";

        assert_eq!(detail, error_detail_for_log(false, &detail));
        let safe = error_detail_for_log(true, &detail);
        assert_eq!(CREDENTIAL_SAFE_LOG_DETAIL, safe);
        assert!(!safe.contains("credential-sensitive-marker"));
    }

    #[test]
    fn credential_safe_client_error_omits_raw_upstream_error() {
        let detail = "https://example.test/video.m4s?access_key=credential-sensitive-marker";

        assert_eq!(detail, credential_safe_client_error(false, &detail));
        let safe = credential_safe_client_error(true, &detail);
        assert!(safe.starts_with(CREDENTIAL_SAFE_CLIENT_DETAIL));
        assert!(safe.contains("[bilibili_failure_class=server_bug]"));
        assert!(!safe.contains("credential-sensitive-marker"));
    }

    #[test]
    fn credential_safe_client_error_preserves_only_existing_failure_class() {
        let detail = format!(
            "{CREDENTIAL_SAFE_CLIENT_DETAIL} [bilibili_failure_class=restricted_proxy] appended-sensitive-marker"
        );

        let safe = credential_safe_client_error(true, &detail);

        assert_eq!(
            format!("{CREDENTIAL_SAFE_CLIENT_DETAIL} [bilibili_failure_class=restricted_proxy]"),
            safe
        );
        assert!(!safe.contains("appended-sensitive-marker"));
    }

    #[test]
    fn credential_safe_client_error_does_not_trust_raw_failure_class_tag() {
        let detail =
            "upstream request failed [bilibili_failure_class=credential] raw-sensitive-marker";

        let safe = credential_safe_client_error(true, &detail);

        assert!(safe.contains("[bilibili_failure_class=upstream_schema_or_availability]"));
        assert!(!safe.contains("raw-sensitive-marker"));
    }

    #[test]
    fn credential_safe_client_cancellation_preserves_only_server_owned_detail() {
        // Synthetic token fixture: joey-private-v3/access-a.
        let synthetic_access_token = "codex_synth_v1_access_a";
        assert_eq!(
            "Cancelled before playback planning started.",
            credential_safe_client_cancellation(
                true,
                "Cancelled before playback planning started."
            )
        );
        assert_eq!(
            CREDENTIAL_SAFE_CLIENT_CANCELLATION_DETAIL,
            credential_safe_client_cancellation(
                true,
                &format!(
                    "Cancelled after upstream request https://example.test/media?access_key={synthetic_access_token}"
                )
            )
        );
        assert_eq!(
            "adapter cancellation detail",
            credential_safe_client_cancellation(false, "adapter cancellation detail")
        );
    }

    #[test]
    fn credential_safe_client_error_context_survives_boundary_redaction() {
        assert_eq!(
            "Playable online; offline cache fill failed: upstream request failed",
            credential_safe_client_error_with_context(
                false,
                "Playable online; offline cache fill failed",
                &"upstream request failed",
            )
        );
        for context in [
            "Playable online; offline cache fill failed",
            "Failed to restore offline HLS cache after restart",
        ] {
            let wrapped = credential_safe_client_error_with_context(
                true,
                context,
                &"restricted proxy response-sensitive-marker",
            );

            assert!(wrapped.starts_with(CREDENTIAL_SAFE_CLIENT_DETAIL));
            assert!(wrapped.contains("[bilibili_failure_class=restricted_proxy]"));
            assert!(wrapped.contains(context));
            assert!(!wrapped.contains("response-sensitive-marker"));
            assert_eq!(
                format!(
                    "{CREDENTIAL_SAFE_CLIENT_DETAIL} [bilibili_failure_class=restricted_proxy]"
                ),
                credential_safe_client_error(true, &wrapped)
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn disabled_worker_starts_with_symlinked_default_bbdown_output_directory() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp.path().join("cache-root");
        let outside_path = temp.path().join("outside");
        std::fs::create_dir_all(&root_path).expect("cache root should be created");
        std::fs::create_dir_all(&outside_path).expect("outside directory should be created");
        let root_path = root_path
            .canonicalize()
            .expect("cache root should canonicalize");
        symlink(&outside_path, root_path.join("Bilibili"))
            .expect("default BBDown output symlink should be created");

        let state = AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path: root_path.clone(),
                task_state_path: root_path.join(".state/tasks.json"),
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        );

        assert!(state.tasks.persistence_available());
    }

    #[tokio::test]
    async fn binds_ipv4_and_ipv6_wildcard_on_same_port() {
        let ipv4_listener =
            match bind_tcp_listener(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0)).await {
                Ok(listener) => listener,
                Err(error) if is_listener_unavailable(&error) => return,
                Err(error) => panic!("IPv4 wildcard listener should bind: {error}"),
            };
        let port = ipv4_listener
            .local_addr()
            .expect("IPv4 listener should have an address")
            .port();

        match bind_tcp_listener(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port)).await {
            Ok(ipv6_listener) => {
                assert_eq!(port, ipv6_listener.local_addr().unwrap().port());
                drop(ipv6_listener);
            }
            Err(error) if is_listener_unavailable(&error) => {}
            Err(error) => panic!("IPv6 wildcard listener should bind with v6-only mode: {error}"),
        }

        drop(ipv4_listener);
    }

    #[tokio::test]
    async fn initial_task_rewrite_failure_preserves_incomplete_hls_finalizer_ownership() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let task_state_path = root_path.join(".state").join("tasks.json");
        let response_body = axum::body::Bytes::from(test_fake_mp4());
        let response_size = response_body.len() as u64;
        let (request_started_tx, mut request_started_rx) = tokio::sync::oneshot::channel();
        let request_started_tx = Arc::new(Mutex::new(Some(request_started_tx)));
        let release_upstream = Arc::new(tokio::sync::Notify::new());
        let upstream_released = Arc::new(AtomicBool::new(false));
        let upstream = Router::new().route(
            "/video.m4s",
            get({
                let request_started_tx = Arc::clone(&request_started_tx);
                let release_upstream = Arc::clone(&release_upstream);
                let upstream_released = Arc::clone(&upstream_released);
                move || {
                    let response_body = response_body.clone();
                    let request_started_tx = Arc::clone(&request_started_tx);
                    let release_upstream = Arc::clone(&release_upstream);
                    let upstream_released = Arc::clone(&upstream_released);
                    async move {
                        if let Some(sender) = request_started_tx
                            .lock()
                            .expect("request-start lock poisoned")
                            .take()
                        {
                            let _ = sender.send(());
                        }
                        while !upstream_released.load(Ordering::Acquire) {
                            release_upstream.notified().await;
                        }
                        response_body
                    }
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test upstream should bind");
        let upstream_addr = listener.local_addr().unwrap();
        let upstream_task = tokio::spawn(async move {
            axum::serve(listener, upstream)
                .await
                .expect("test upstream should run");
        });
        let options = CacheServerOptions {
            root_path: root_path.clone(),
            task_state_path: task_state_path.clone(),
            public_media_base_uri: Some("http://media.example.test:8080".to_owned()),
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };
        let initial =
            AppState::new_with_playback_planner(options.clone(), Arc::new(NoopPlaybackPlanner));
        let (task_id, _session) = create_playable_hls_task_with_video_source(
            &initial,
            "BV1startup-finalizer-pending",
            &format!("http://{upstream_addr}/video.m4s"),
            response_size,
        );
        drop(initial);

        let task_state_temp_path = task_state_path.with_file_name("tasks.json.tmp");
        std::fs::create_dir(&task_state_temp_path)
            .expect("temporary-path directory should block the initial rewrite");
        let restored = AppState::new_with_playback_planner(options, Arc::new(NoopPlaybackPlanner));

        assert!(!restored.tasks.persistence_available());
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(matches!(
            request_started_rx.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
        assert_eq!(
            TaskState::Playable,
            restored.tasks.get_task(&task_id).unwrap().state()
        );
        assert!(
            restored.hls_sessions.get(&task_id).is_none(),
            "recovery ownership must not publish the restored session while persistence is unavailable"
        );

        std::fs::remove_dir(&task_state_temp_path)
            .expect("task persistence blocker should be removable");
        tokio::time::timeout(Duration::from_secs(2), &mut request_started_rx)
            .await
            .expect("restored finalizer should start after task-state durability recovers")
            .expect("request-start sender should remain available");
        upstream_released.store(true, Ordering::Release);
        release_upstream.notify_waiters();
        let completed = wait_for_test_task_state(&restored, &task_id, TaskState::Completed).await;

        assert_eq!(
            HlsCacheStore::completed_library_item_id(&task_id),
            completed.library_item_id
        );
        assert!(restored.tasks.persistence_available());
        restored.shutdown_hls_fill_worker().await;
        upstream_task.abort();
    }

    #[tokio::test]
    async fn initial_task_rewrite_failure_requeues_completed_hls_finalization() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let task_state_path = root_path.join(".state").join("tasks.json");
        let response_body = axum::body::Bytes::from(test_fake_mp4());
        let response_size = response_body.len() as u64;
        let upstream = Router::new().route(
            "/video.m4s",
            get(move || {
                let response_body = response_body.clone();
                async move { response_body }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test upstream should bind");
        let upstream_addr = listener.local_addr().unwrap();
        let upstream_task = tokio::spawn(async move {
            axum::serve(listener, upstream)
                .await
                .expect("test upstream should run");
        });
        let options = CacheServerOptions {
            root_path: root_path.clone(),
            task_state_path: task_state_path.clone(),
            public_media_base_uri: Some("http://media.example.test:8080".to_owned()),
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };
        let initial =
            AppState::new_with_playback_planner(options.clone(), Arc::new(NoopPlaybackPlanner));
        let (task_id, session) = create_playable_hls_task_with_video_source(
            &initial,
            "BV1startup-finalizer-completed",
            &format!("http://{upstream_addr}/video.m4s"),
            response_size,
        );
        let expected_item_id = initial
            .hls_cache
            .cache_session_resources(&initial.hls_upstream_client, &session)
            .await
            .expect("HLS resources should finish before restart");
        drop(initial);

        let task_state_temp_path = task_state_path.with_file_name("tasks.json.tmp");
        std::fs::create_dir(&task_state_temp_path)
            .expect("temporary-path directory should block the initial rewrite");
        let restored = AppState::new_with_playback_planner(options, Arc::new(NoopPlaybackPlanner));

        assert!(!restored.tasks.persistence_available());
        assert_eq!(
            TaskState::Playable,
            restored.tasks.get_task(&task_id).unwrap().state()
        );
        assert!(
            !restored.hls_fill_scheduler.is_idle(),
            "failed startup finalization must retain a queued retry"
        );
        assert!(
            restored.hls_sessions.get(&task_id).is_none(),
            "completed recovery ownership must not publish a session while persistence is unavailable"
        );
        assert!(
            restored
                .hls_playback_session_for_serving(&task_id)
                .is_none(),
            "lazy serving must not reload a quarantined recovery session from disk"
        );
        assert!(
            restored.hls_sessions.get(&task_id).is_none(),
            "a rejected lazy lookup must leave the runtime registry empty"
        );

        std::fs::remove_dir(&task_state_temp_path)
            .expect("task persistence blocker should be removable");
        let completed = wait_for_test_task_state(&restored, &task_id, TaskState::Completed).await;

        assert_eq!(expected_item_id, completed.library_item_id);
        assert!(restored.tasks.persistence_available());
        assert!(
            restored
                .hls_cache
                .get_completed_library_item(&expected_item_id)
                .is_some()
        );
        restored.shutdown_hls_fill_worker().await;
        upstream_task.abort();
    }

    #[tokio::test]
    async fn startup_repairs_persisted_fill_status_from_verified_completed_media() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let response_body = axum::body::Bytes::from(test_fake_mp4());
        let upstream = Router::new().route(
            "/video.m4s",
            get(move || {
                let response_body = response_body.clone();
                async move { response_body }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test upstream should bind");
        let upstream_addr = listener.local_addr().unwrap();
        let upstream_task = tokio::spawn(async move {
            axum::serve(listener, upstream)
                .await
                .expect("test upstream should run");
        });
        let options = CacheServerOptions {
            root_path: root_path.clone(),
            task_state_path: root_path.join(".state").join("tasks.json"),
            public_media_base_uri: Some("http://media.example.test:8080".to_owned()),
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };
        let state =
            AppState::new_with_playback_planner(options.clone(), Arc::new(NoopPlaybackPlanner));
        let upstream_url = format!("http://{upstream_addr}/video.m4s");

        async fn create_completed_task(
            state: &AppState,
            source: &str,
            upstream_url: &str,
            known_total: bool,
        ) -> (
            String,
            crate::generated::tvos_net_player::v1::HlsCacheFillStatus,
        ) {
            let creation = state
                .tasks
                .create_bilibili_playback_task(source, None, None)
                .expect("playback task should be created");
            let task_id = creation.task.id;
            let mut session = sample_hls_session(&task_id);
            session.variant.video.request.url = upstream_url.to_owned();
            session.variant.video.request.size = None;
            state
                .hls_cache
                .save_session(&session)
                .expect("unknown-size session should persist");
            state.hls_sessions.insert(session.clone());
            state
                .tasks
                .complete_playback_playable(
                    &task_id,
                    session.title.clone(),
                    PlaybackSource {
                        item_id: task_id.clone(),
                        variant_id: session.variant.id.clone(),
                        protocol: PlaybackProtocol::Hls.into(),
                        uri: format!("http://media.example.test:8080/hls/{task_id}/master.m3u8"),
                        expires_at: None,
                    },
                    sample_playback_session(&task_id),
                )
                .expect("task should become playable");
            let library_item_id = state
                .hls_cache
                .cache_session_resources(&state.hls_upstream_client, &session)
                .await
                .expect("selected resource should be cached");
            let total_bytes = state
                .hls_cache
                .completed_primary_resource_bytes(&session)
                .expect("completed selected resource size should be verified");
            let fill_status = crate::grpc_services::hls_cache_fill_status(
                &session,
                HlsCacheFillState::Completed,
                HlsCacheFillFailureKind::Unspecified,
                if known_total { total_bytes } else { 0 },
                known_total.then_some(total_bytes),
                "Selected video and audio are complete for offline playback.",
            );
            state
                .tasks
                .update_hls_cache_fill_status(&task_id, &session.id, fill_status.clone())
                .expect("legacy fill status should persist")
                .expect("playable task should receive fill status");
            state
                .tasks
                .complete_playback_hls_session_cached_with_metadata(
                    &task_id,
                    &session.id,
                    library_item_id,
                    playback_session_from_hls_cache_session(&session),
                )
                .expect("task should persist as completed");
            (task_id, fill_status)
        }

        let (legacy_task_id, legacy_status) =
            create_completed_task(&state, "BV1startup-missing-total", &upstream_url, false).await;
        let (known_task_id, known_status) =
            create_completed_task(&state, "BV1startup-known-total", &upstream_url, true).await;
        let progress_creation = state
            .tasks
            .create_bilibili_playback_task("BV1startup-in-progress-fill", None, None)
            .expect("in-progress playback task should be created");
        let progress_task_id = progress_creation.task.id;
        let mut progress_session = sample_hls_session(&progress_task_id);
        progress_session.variant.video.request.url = upstream_url.clone();
        progress_session.variant.video.request.size = None;
        state
            .hls_cache
            .save_session(&progress_session)
            .expect("in-progress HLS plan should persist");
        state.hls_sessions.insert(progress_session.clone());
        state
            .tasks
            .complete_playback_playable(
                &progress_task_id,
                progress_session.title.clone(),
                PlaybackSource {
                    item_id: progress_task_id.clone(),
                    variant_id: progress_session.variant.id.clone(),
                    protocol: PlaybackProtocol::Hls.into(),
                    uri: format!(
                        "http://media.example.test:8080/hls/{progress_task_id}/master.m3u8"
                    ),
                    expires_at: None,
                },
                sample_playback_session(&progress_task_id),
            )
            .expect("in-progress playback task should become playable");
        state
            .hls_cache
            .cache_session_resources(&state.hls_upstream_client, &progress_session)
            .await
            .expect("in-progress playback media should finish caching before restart");
        let progress_total_bytes = state
            .hls_cache
            .completed_primary_resource_bytes(&progress_session)
            .expect("completed media total should be verified");
        let progress_status = crate::grpc_services::hls_cache_fill_status(
            &progress_session,
            HlsCacheFillState::Filling,
            HlsCacheFillFailureKind::Unspecified,
            0,
            None,
            "Filling selected video and audio for offline playback.",
        );
        state
            .tasks
            .update_hls_cache_fill_status(
                &progress_task_id,
                &progress_session.id,
                progress_status.clone(),
            )
            .expect("in-progress fill status should persist")
            .expect("playable task should accept its fill status");
        let legacy_task = state.tasks.get_task(&legacy_task_id).unwrap();
        assert_eq!(TaskState::Completed, legacy_task.state());
        assert!(!legacy_status.total_bytes_known);
        assert!(known_status.total_bytes_known);
        assert!(hls_fill_status_needs_verified_completion_repair(
            &legacy_task,
            &legacy_task_id,
            "h264"
        ));
        let persisted_sessions = state.hls_cache.load_sessions().unwrap();
        assert!(
            state
                .hls_cache
                .completed_session_ids(&persisted_sessions)
                .contains(&legacy_task_id)
        );
        let completed_owner = state
            .tasks
            .playback_task_for_any_hls_session(&legacy_task_id)
            .expect("completed task should still own its HLS session");
        assert_eq!(legacy_task_id, completed_owner.id);
        assert!(state.tasks.playback_task_has_completed_hls_cache_item(
            &completed_owner,
            &legacy_task_id,
            &HlsCacheStore::completed_library_item_id(&legacy_task_id)
        ));
        assert!(state.tasks.persistence_available());
        state.shutdown_hls_fill_worker().await;
        drop(state);

        let restored = AppState::new_with_playback_planner(options, Arc::new(NoopPlaybackPlanner));
        let repaired_task = restored
            .tasks
            .get_task(&legacy_task_id)
            .expect("legacy completed task should restore");
        assert_eq!(TaskState::Completed, repaired_task.state());
        assert!(restored.hls_sessions.get(&legacy_task_id).is_some());
        let repaired_status = repaired_task
            .hls_cache_fill_status
            .as_ref()
            .expect("legacy fill status should remain present");
        assert_eq!(HlsCacheFillState::Completed as i32, repaired_status.state);
        assert!(repaired_status.total_bytes_known);
        assert!(repaired_status.total_bytes > 0);
        assert_eq!(repaired_status.total_bytes, repaired_status.completed_bytes);
        assert_eq!("h264", repaired_status.representation_id);
        let repaired_output = restored
            .tasks
            .task_output_snapshot(&legacy_task_id)
            .unwrap();
        let Some(
            crate::generated::tvos_net_player::v1::task_result_provider_details::Details::Bilibili(
                details,
            ),
        ) = repaired_output.output.record.results[0]
            .provider_details
            .as_ref()
            .and_then(|provider| provider.details.as_ref())
        else {
            panic!("repaired v2 result should retain Bilibili fill details");
        };
        assert_eq!(
            Some(repaired_status),
            details.hls_cache_fill_status.as_ref()
        );

        let known_task = restored
            .tasks
            .get_task(&known_task_id)
            .expect("known completed task should restore");
        assert_eq!(TaskState::Completed, known_task.state());
        assert_eq!(
            Some(&known_status),
            known_task.hls_cache_fill_status.as_ref()
        );
        let repaired_progress_task = restored
            .tasks
            .get_task(&progress_task_id)
            .expect("in-progress playback task should restore");
        assert_eq!(TaskState::Completed, repaired_progress_task.state());
        let repaired_progress_status = repaired_progress_task
            .hls_cache_fill_status
            .as_ref()
            .expect("completed media should repair its persisted in-progress fill status");
        assert_eq!(
            HlsCacheFillState::Completed as i32,
            repaired_progress_status.state
        );
        assert!(repaired_progress_status.total_bytes_known);
        assert_eq!(progress_total_bytes, repaired_progress_status.total_bytes);
        assert_eq!(
            progress_total_bytes,
            repaired_progress_status.completed_bytes
        );
        assert_eq!(
            progress_status.representation_id,
            repaired_progress_status.representation_id
        );
        upstream_task.abort();
    }

    #[test]
    fn persistence_pending_hls_session_is_quarantined_from_lazy_serving() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let task_state_path = root_path.join(".state").join("tasks.json");
        let options = CacheServerOptions {
            root_path,
            task_state_path: task_state_path.clone(),
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };
        let initial =
            AppState::new_with_playback_planner(options.clone(), Arc::new(NoopPlaybackPlanner));
        let (task_id, _) = create_playable_hls_task(&initial, "BV1startup-quarantine");
        drop(initial);

        let task_state_temp_path = task_state_path.with_file_name("tasks.json.tmp");
        std::fs::create_dir(&task_state_temp_path)
            .expect("temporary-path directory should block the initial rewrite");
        let restored = AppState::new_with_playback_planner(options, Arc::new(NoopPlaybackPlanner));

        assert!(!restored.tasks.persistence_available());
        assert_eq!(
            TaskState::Playable,
            restored.tasks.get_task(&task_id).unwrap().state()
        );
        assert!(restored.hls_cache.playback_session(&task_id).is_some());
        assert!(restored.hls_sessions.get(&task_id).is_none());
        assert!(
            !restored.registered_hls_session_is_authorized_for_serving(&task_id),
            "playback progress authorization must honor startup quarantine"
        );
        assert!(
            restored
                .hls_playback_session_for_serving(&task_id)
                .is_none(),
            "startup quarantine must reject lazy disk registration"
        );
        assert!(restored.hls_sessions.get(&task_id).is_none());
        assert!(restored.hls_cache.playback_session(&task_id).is_some());
        assert_eq!(
            TaskState::Playable,
            restored.tasks.get_task(&task_id).unwrap().state(),
            "a quarantined lookup must not fail the persisted playable task"
        );

        std::fs::remove_dir(&task_state_temp_path)
            .expect("task persistence blocker should be removable");
    }

    #[tokio::test]
    async fn initial_task_rewrite_failure_removes_orphan_hls_after_recovery() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let task_state_path = root_path.join(".state").join("tasks.json");
        let options = CacheServerOptions {
            root_path,
            task_state_path: task_state_path.clone(),
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };
        let orphan_session = sample_hls_session("orphan-startup-session");
        let initial =
            AppState::new_with_playback_planner(options.clone(), Arc::new(NoopPlaybackPlanner));
        initial
            .hls_cache
            .save_session(&orphan_session)
            .expect("orphan HLS session should persist");
        drop(initial);

        let task_state_temp_path = task_state_path.with_file_name("tasks.json.tmp");
        std::fs::create_dir(&task_state_temp_path)
            .expect("temporary-path directory should block the initial rewrite");
        let restored = AppState::new_with_playback_planner(options, Arc::new(NoopPlaybackPlanner));

        assert!(!restored.tasks.persistence_available());
        assert!(restored.hls_sessions.get(&orphan_session.id).is_none());
        assert!(
            restored
                .hls_cache
                .playback_session(&orphan_session.id)
                .is_some(),
            "orphan media must remain while task persistence is unavailable"
        );

        std::fs::remove_dir(&task_state_temp_path)
            .expect("task persistence blocker should be removable");
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if restored.tasks.persistence_available()
                    && restored
                        .hls_cache
                        .playback_session(&orphan_session.id)
                        .is_none()
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("orphan HLS session should be removed after persistence recovers");
    }

    #[tokio::test]
    async fn startup_reconciliation_rechecks_finalizer_owned_session_after_release() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let session = sample_hls_session("released-startup-finalizer-session");
        state
            .hls_cache
            .save_session(&session)
            .expect("orphan HLS session should persist");
        assert!(state.hls_fill_scheduler.enqueue_demoted(
            "missing-task".to_owned(),
            session.clone(),
            HlsCacheFinalizationFailureMode::FailRestoredTask,
        ));
        let worker_guard = state.hls_fill_scheduler.worker_guard();

        state.resume_pending_hls_startup_reconciliation(
            vec![session.clone()],
            HashSet::new(),
            HashSet::from([session.id.clone()]),
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(
            state.hls_cache.playback_session(&session.id).is_some(),
            "startup cleanup must wait while the finalizer owns the session"
        );

        let job = state.hls_fill_scheduler.next_job().await;
        state.hls_fill_scheduler.finish_current(&job, false);
        drop(worker_guard);
        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if state.hls_cache.playback_session(&session.id).is_none() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("released unauthorized HLS session should be reconciled");
    }

    #[tokio::test]
    async fn startup_routes_failed_hls_deletion_to_reconciliation_without_quota() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let session = sample_hls_session("retry-startup-hls-deletion");
        let hls_cache = HlsCacheStore::new(root_path.clone());
        hls_cache
            .save_session(&session)
            .expect("orphan HLS session should persist");
        hls_cache.fail_next_remove_session(session.id.clone());

        let state = AppState::new_with_playback_planner_and_hls_cache(
            CacheServerOptions {
                root_path,
                task_state_path: temp.path().join(".state").join("tasks.json"),
                bilibili_worker_enabled: false,
                hls_cache_max_bytes: 0,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
            hls_cache,
        );
        assert!(state.tasks.persistence_available());
        assert!(!state.hls_cache_policy().eviction_enabled());
        assert!(state.hls_sessions.get(&session.id).is_none());
        assert!(
            state.hls_cache.playback_session(&session.id).is_some(),
            "failed startup deletion must remain visible to the retry owner"
        );

        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if state.hls_cache.playback_session(&session.id).is_none() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("failed startup HLS deletion should retry without quota activity");
    }

    #[test]
    fn pending_hls_cleanup_tracker_bounds_keys_and_session_ids() {
        let mut pending = PendingHlsSessionCleanups::default();
        pending.record(
            "oversized-group".to_owned(),
            (0..=MAX_PENDING_HLS_CLEANUP_SESSION_IDS)
                .map(|index| format!("session-{index}"))
                .collect(),
        );

        assert_eq!(
            MAX_PENDING_HLS_CLEANUP_SESSION_IDS,
            pending.retained_session_id_count
        );
        assert_eq!(1, pending.by_cleanup_key.len());
        assert!(pending.overflow_scan_required);

        let mut pending = PendingHlsSessionCleanups::default();
        for index in 0..=MAX_PENDING_HLS_CLEANUP_KEYS {
            pending.record(format!("cleanup-{index}"), vec![format!("session-{index}")]);
        }

        assert_eq!(MAX_PENDING_HLS_CLEANUP_KEYS, pending.by_cleanup_key.len());
        assert_eq!(
            MAX_PENDING_HLS_CLEANUP_KEYS,
            pending.retained_session_id_count
        );
        assert!(pending.overflow_scan_required);
    }

    #[test]
    fn hls_cleanup_overflow_scan_retries_unretained_orphan_without_quota_pressure() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let orphan = sample_hls_session("overflow-cleanup-orphan");
        state
            .hls_cache
            .save_session(&orphan)
            .expect("orphan HLS session should persist");
        state.hls_cache.fail_next_remove_session(orphan.id.clone());
        let mut failed_session_ids =
            vec!["retained-missing-session".to_owned(); MAX_PENDING_HLS_CLEANUP_SESSION_IDS];
        failed_session_ids.push(orphan.id.clone());
        state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available")
            .record("oversized-cleanup".to_owned(), failed_session_ids);

        state
            .enforce_hls_cache_quota("overflow_cleanup_first_retry", Vec::new(), 0)
            .expect("overflow cleanup failure should remain process-local retry state");

        assert!(state.hls_cache.playback_session(&orphan.id).is_some());
        {
            let pending = state
                .pending_hls_session_cleanups
                .lock()
                .expect("pending HLS cleanup lock should be available");
            assert!(pending.by_cleanup_key.is_empty());
            assert_eq!(0, pending.retained_session_id_count);
            assert!(pending.overflow_scan_required);
            assert!(pending.overflow_scan.is_none());
        }

        state
            .enforce_hls_cache_quota("overflow_cleanup_second_retry", Vec::new(), 0)
            .expect("a later bounded scan should retry the orphan cleanup");

        assert!(state.hls_cache.playback_session(&orphan.id).is_none());
        let pending = state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available");
        assert!(!pending.overflow_scan_required);
        assert!(pending.overflow_scan.is_none());
    }

    #[test]
    fn hls_cleanup_overflow_scan_preserves_task_authorized_session() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let (task_id, session) = create_playable_hls_task(&state, "BV1overflow-authorized");
        state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available")
            .record(
                "oversized-cleanup".to_owned(),
                vec![
                    "retained-missing-session".to_owned();
                    MAX_PENDING_HLS_CLEANUP_SESSION_IDS + 1
                ],
            );

        state
            .enforce_hls_cache_quota("overflow_cleanup_authorized", Vec::new(), 0)
            .expect("bounded overflow cleanup should preserve authorized sessions");

        assert_eq!(
            TaskState::Playable,
            state.tasks.get_task(&task_id).unwrap().state()
        );
        assert!(state.hls_cache.playback_session(&session.id).is_some());
        let pending = state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available");
        assert!(!pending.overflow_scan_required);
        assert!(pending.overflow_scan.is_none());
    }

    #[test]
    fn hls_cleanup_overflow_scan_preserves_preparing_child_result_session() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let creation = state
            .tasks
            .create_bilibili_playback_task("BV1overflow-preparing-child", None, None)
            .expect("playback task should be created");
        let task_id = creation.task.id;
        let child_session_id = format!("{task_id}-result-2");
        let child_session = sample_hls_session(&child_session_id);
        state
            .hls_cache
            .save_session(&child_session)
            .expect("child HLS session should persist");
        state.hls_sessions.insert(child_session.clone());
        let playback_source = PlaybackSource {
            item_id: child_session_id.clone(),
            variant_id: child_session.variant.id.clone(),
            protocol: PlaybackProtocol::Hls.into(),
            uri: format!("http://media.example.test:8080/hls/{child_session_id}/master.m3u8"),
            expires_at: None,
        };
        state
            .tasks
            .update_playback_results(
                &task_id,
                None,
                "Preparing remaining results.".to_owned(),
                0.5,
                vec![BilibiliTaskResultItem {
                    id: child_session_id.clone(),
                    selection_id: "page:2".to_owned(),
                    title: "Part 2".to_owned(),
                    subtitle: String::new(),
                    source_kind: "video_page".to_owned(),
                    content_id: "cid-2".to_owned(),
                    index: 2,
                    state: TaskState::Playable.into(),
                    message: "Playable".to_owned(),
                    library_item_id: String::new(),
                    playback_source: Some(playback_source),
                    playback_session: Some(sample_playback_session(&child_session_id)),
                    identity: None,
                    hls_cache_fill_status: None,
                }],
            )
            .expect("preparing task should publish its planned child result");
        state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available")
            .record(
                "oversized-cleanup".to_owned(),
                vec![
                    "retained-missing-session".to_owned();
                    MAX_PENDING_HLS_CLEANUP_SESSION_IDS + 1
                ],
            );

        state
            .enforce_hls_cache_quota("overflow_cleanup_preparing_child", Vec::new(), 0)
            .expect("bounded overflow cleanup should preserve a persisted child session");

        assert_eq!(
            TaskState::Preparing,
            state.tasks.get_task(&task_id).unwrap().state()
        );
        assert!(
            state
                .hls_cache
                .playback_session(&child_session_id)
                .is_some()
        );
        let pending = state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available");
        assert!(!pending.overflow_scan_required);
        assert!(pending.overflow_scan.is_none());
    }

    #[test]
    fn hls_cleanup_overflow_scan_retries_after_transient_protection_releases() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let orphan = sample_hls_session("overflow-transiently-protected");
        state
            .hls_cache
            .save_session(&orphan)
            .expect("orphan HLS session should persist");
        let protection = state.protect_hls_cache_session_from_eviction(&orphan.id);
        state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available")
            .record(
                "oversized-cleanup".to_owned(),
                vec![
                    "retained-missing-session".to_owned();
                    MAX_PENDING_HLS_CLEANUP_SESSION_IDS + 1
                ],
            );

        state
            .enforce_hls_cache_quota("overflow_cleanup_protected", Vec::new(), 0)
            .expect("transient protection should defer overflow cleanup");

        assert!(state.hls_cache.playback_session(&orphan.id).is_some());
        {
            let pending = state
                .pending_hls_session_cleanups
                .lock()
                .expect("pending HLS cleanup lock should be available");
            assert!(pending.overflow_scan_required);
            assert!(pending.overflow_scan.is_none());
        }

        drop(protection);
        state
            .enforce_hls_cache_quota("overflow_cleanup_released", Vec::new(), 0)
            .expect("released transient protection should allow overflow cleanup");

        assert!(state.hls_cache.playback_session(&orphan.id).is_none());
        let pending = state
            .pending_hls_session_cleanups
            .lock()
            .expect("pending HLS cleanup lock should be available");
        assert!(!pending.overflow_scan_required);
        assert!(pending.overflow_scan.is_none());
    }

    #[test]
    fn media_listener_starts_deferred_hls_startup_reconciliation() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let session = sample_hls_session("runtime-deferred-startup-reconciliation");
        let hls_cache = HlsCacheStore::new(root_path.clone());
        hls_cache
            .save_session(&session)
            .expect("orphan HLS session should persist");
        hls_cache.fail_next_remove_session(session.id.clone());

        let state = AppState::new_with_playback_planner_and_hls_cache(
            CacheServerOptions {
                root_path,
                task_state_path: temp.path().join(".state").join("tasks.json"),
                bilibili_worker_enabled: false,
                hls_cache_max_bytes: 0,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
            hls_cache,
        );
        assert!(state.tasks.persistence_available());
        assert!(
            state.hls_cache.playback_session(&session.id).is_some(),
            "runtime-free construction must retain failed startup cleanup work"
        );

        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("Tokio runtime should build")
            .block_on(async {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("media listener should bind");
                let server = tokio::spawn(run_media_listener(listener, state.clone()));

                tokio::time::timeout(Duration::from_secs(3), async {
                    loop {
                        if state.hls_cache.playback_session(&session.id).is_none() {
                            break;
                        }
                        tokio::task::yield_now().await;
                    }
                })
                .await
                .expect("media listener should start deferred HLS reconciliation");

                server.abort();
                assert!(
                    server
                        .await
                        .expect_err("aborted media listener should not complete normally")
                        .is_cancelled()
                );
            });
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn media_listener_starts_idempotent_terminal_file_cleanup_recovery() {
        use std::os::unix::fs::PermissionsExt;

        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let task = state
            .tasks
            .create_bilibili_download_task_v2(
                "BV1QtjA6BEB8",
                None,
                None,
                "Split server cleanup".to_owned(),
                vec![BilibiliTaskCandidateRecord {
                    selection_id: "page:1:cid:2001:bvid:BV1stable:aid:1001".to_owned(),
                    title: "Split server cleanup".to_owned(),
                    subtitle: String::new(),
                    source_kind: "video_page".to_owned(),
                    content_id: "2001".to_owned(),
                    identity: BilibiliContentIdentity {
                        kind: BilibiliContentKind::VideoPage,
                        aid: Some(1_001),
                        bvid: Some("BV1stable".to_owned()),
                        cid: Some(2_001),
                        epid: None,
                    },
                    index: 1,
                    duration_seconds: Some(60),
                }],
            )
            .expect("v2 task should be created");
        state
            .tasks
            .try_claim_next_bilibili_task()
            .expect("v2 task should become running");
        let transient_path = state
            .options
            .root_path
            .join("Bilibili")
            .join(&task.id)
            .join("blocked-transient.mp4");
        let transient_directory = transient_path
            .parent()
            .expect("transient media should have a parent");
        std::fs::create_dir_all(transient_directory)
            .expect("transient output directory should be created");
        std::fs::write(&transient_path, b"transient media")
            .expect("transient media should be written");
        state
            .tasks
            .stage_task_output_replacement(&task.id, Vec::new())
            .expect("terminal output should stage")
            .commit_download_terminal(
                vec![TaskResult {
                    id: task.result_items[0].id.clone(),
                    state: TaskState::Succeeded.into(),
                    ..Default::default()
                }],
                TaskState::Succeeded,
                String::new(),
                "Completed with transient output.".to_owned(),
                vec![transient_path.clone()],
                Vec::new(),
            )
            .expect("terminal output should commit");
        std::fs::set_permissions(transient_directory, std::fs::Permissions::from_mode(0o555))
            .expect("transient output directory should become read-only");
        assert!(state.tasks.try_claim_next_bilibili_task().is_none());
        assert!(state.tasks.has_pending_file_cleanups());
        let attempts_before = state.tasks.file_cleanup_attempt_count();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("media listener should bind");
        let server = tokio::spawn(run_media_listener(listener, state.clone()));
        tokio::time::timeout(Duration::from_secs(3), async {
            while state.tasks.file_cleanup_attempt_count() == attempts_before {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("media listener should start terminal cleanup recovery");
        assert!(state.tasks.has_pending_file_cleanups());
        assert_eq!(1, state.pending_file_cleanup_worker_start_count());
        assert!(state.ensure_pending_file_cleanup_worker());
        assert_eq!(1, state.pending_file_cleanup_worker_start_count());

        std::fs::set_permissions(transient_directory, std::fs::Permissions::from_mode(0o755))
            .expect("transient output directory should become writable again");
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let durable_cleanup_is_empty =
                    TaskStateStore::new(state.options.task_state_path.clone())
                        .load_state()
                        .is_ok_and(|snapshot| snapshot.file_cleanup_intents.is_empty());
                if !state.tasks.has_pending_file_cleanups()
                    && durable_cleanup_is_empty
                    && !transient_path.exists()
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("split-server cleanup worker should retry without queued work");

        server.abort();
        assert!(
            server
                .await
                .expect_err("aborted media listener should not complete normally")
                .is_cancelled()
        );
    }

    #[tokio::test]
    async fn media_listener_preserves_running_v2_output_until_terminal() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let task = state
            .tasks
            .create_bilibili_download_task_v2(
                "BV1active-cleanup-worker",
                None,
                None,
                "Active cleanup worker".to_owned(),
                vec![BilibiliTaskCandidateRecord {
                    selection_id: "page:1:cid:2001:bvid:BV1stable:aid:1001".to_owned(),
                    title: "Active cleanup worker".to_owned(),
                    subtitle: String::new(),
                    source_kind: "video_page".to_owned(),
                    content_id: "2001".to_owned(),
                    identity: BilibiliContentIdentity {
                        kind: BilibiliContentKind::VideoPage,
                        aid: Some(1_001),
                        bvid: Some("BV1stable".to_owned()),
                        cid: Some(2_001),
                        epid: None,
                    },
                    index: 1,
                    duration_seconds: Some(60),
                }],
            )
            .expect("v2 task should be created");
        state
            .tasks
            .try_claim_next_bilibili_task()
            .expect("v2 task should become running");
        let staging_path = state
            .options
            .root_path
            .join(".tvos-net-player/bbdown-staging")
            .join(&task.id);
        let published_path = state.options.root_path.join("Bilibili").join(&task.id);
        state
            .tasks
            .register_bilibili_owned_output_directories(
                &task.id,
                &[staging_path.clone(), published_path.clone()],
            )
            .expect("active output ownership should persist");
        std::fs::create_dir_all(staging_path.join("nested"))
            .expect("staging output should be created");
        std::fs::write(staging_path.join("nested/raw.m4s"), b"raw")
            .expect("staging output should be written");
        std::fs::create_dir_all(&published_path).expect("published output should be created");
        std::fs::write(published_path.join("active.mp4"), b"media")
            .expect("published output should be written");
        let attempts_before = state.tasks.file_cleanup_attempt_count();
        let idle_waits_before = state.tasks.file_cleanup_idle_wait_count();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("media listener should bind");
        let server = tokio::spawn(run_media_listener(listener, state.clone()));
        tokio::time::timeout(Duration::from_secs(3), async {
            while state.tasks.file_cleanup_idle_wait_count() == idle_waits_before {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("cleanup worker should park while output ownership is active");
        assert_eq!(1, state.pending_file_cleanup_worker_start_count());
        assert_eq!(attempts_before, state.tasks.file_cleanup_attempt_count());
        assert!(staging_path.is_dir());
        assert!(published_path.is_dir());
        assert!(state.tasks.has_pending_file_cleanups());

        state
            .tasks
            .complete_task_cancelled(&task.id, "Cancelled by test.".to_owned())
            .expect("active task should become terminal");
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let durable_cleanup_is_empty =
                    TaskStateStore::new(state.options.task_state_path.clone())
                        .load_state()
                        .is_ok_and(|snapshot| snapshot.file_cleanup_intents.is_empty());
                if state.tasks.file_cleanup_attempt_count() > attempts_before
                    && !state.tasks.has_pending_file_cleanups()
                    && durable_cleanup_is_empty
                    && !staging_path.exists()
                    && !published_path.exists()
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("terminal transition should release output ownership for cleanup");

        server.abort();
        assert!(
            server
                .await
                .expect_err("aborted media listener should not complete normally")
                .is_cancelled()
        );
    }

    #[tokio::test]
    async fn local_library_cleanup_worker_waits_for_deletion_barrier() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let media_path = state
            .options
            .root_path
            .join("Bilibili")
            .join("cleanup-barrier-task")
            .join("candidate-1")
            .join("video.mp4");
        std::fs::create_dir_all(
            media_path
                .parent()
                .expect("test media should have a parent directory"),
        )
        .expect("test media directory should be created");
        std::fs::write(&media_path, b"media").expect("test media should be written");
        let item_id = state
            .library
            .item_id_for_media_path(&media_path)
            .await
            .expect("test media should be a library item");
        let deletion = state
            .library
            .prepare_item_deletion(&item_id)
            .await
            .expect("library deletion should prepare")
            .expect("test media should still exist");
        let prepared = state
            .tasks
            .tombstone_library_item_before_delete(deletion.item_id(), deletion.relative_path())
            .expect("cleanup intent should persist behind a deletion barrier");
        assert!(prepared.updated_task_ids().is_empty());
        let attempts_before = state.tasks.file_cleanup_attempt_count();
        let idle_waits_before = state.tasks.file_cleanup_idle_wait_count();

        assert!(state.ensure_pending_file_cleanup_worker());
        tokio::time::timeout(Duration::from_secs(3), async {
            while state.tasks.file_cleanup_idle_wait_count() == idle_waits_before {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("cleanup worker should observe the deferred intent and park");
        assert_eq!(attempts_before, state.tasks.file_cleanup_attempt_count());
        assert!(media_path.is_file());
        assert!(state.tasks.has_pending_file_cleanups());

        assert!(
            prepared
                .delete()
                .expect("coordinated deletion should succeed")
        );
        tokio::time::timeout(Duration::from_secs(3), async {
            while state.tasks.has_pending_file_cleanups() || media_path.exists() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("explicit deletion should clear the intent before the worker retries");
    }

    #[tokio::test]
    async fn local_library_deletion_waits_for_bounded_blocking_admission() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let media_path = state.options.root_path.join("bounded-delete.mp4");
        std::fs::write(&media_path, b"media").expect("test media should be written");
        let item_id = state
            .library
            .item_id_for_media_path(&media_path)
            .await
            .expect("test media should be a library item");
        let held_permits = Arc::clone(&state.local_library_deletion_permits)
            .acquire_many_owned(LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS as u32)
            .await
            .expect("test should hold every deletion permit");
        let delete_state = state.clone();
        let delete_item_id = item_id.clone();
        let deletion = tokio::spawn(async move {
            delete_state
                .delete_local_library_item(&delete_item_id)
                .await
        });

        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!deletion.is_finished());
        assert!(media_path.is_file());
        assert!(!state.tasks.has_pending_file_cleanups());

        drop(held_permits);
        assert!(
            deletion
                .await
                .expect("deletion task should join")
                .expect("deletion should succeed after admission")
        );
        assert!(!media_path.exists());
        assert_eq!(
            LOCAL_LIBRARY_DELETION_MAX_CONCURRENT_JOBS,
            state.local_library_deletion_permits.available_permits()
        );
    }

    #[tokio::test]
    async fn local_library_deletion_prunes_only_empty_managed_output_ancestors() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let managed_root = state.options.root_path.join("Bilibili");
        let first_media = managed_root
            .join("prune-task")
            .join("candidate-00001")
            .join("entry")
            .join("first.mp4");
        let second_media = managed_root
            .join("prune-task")
            .join("candidate-00002")
            .join("second.mp4");
        let unmanaged_directory = state
            .options
            .root_path
            .join("Personal")
            .join("keep-empty-directory");
        let unmanaged_media = unmanaged_directory.join("personal.mp4");
        for media_path in [&first_media, &second_media, &unmanaged_media] {
            std::fs::create_dir_all(
                media_path
                    .parent()
                    .expect("test media should have a parent directory"),
            )
            .expect("test media directory should be created");
            std::fs::write(media_path, b"media").expect("test media should be written");
        }
        let first_item_id = state
            .library
            .item_id_for_media_path(&first_media)
            .await
            .expect("first managed item should resolve");
        let second_item_id = state
            .library
            .item_id_for_media_path(&second_media)
            .await
            .expect("second managed item should resolve");
        let unmanaged_item_id = state
            .library
            .item_id_for_media_path(&unmanaged_media)
            .await
            .expect("unmanaged item should resolve");

        assert!(
            state
                .delete_local_library_item(&first_item_id)
                .await
                .expect("first managed deletion should succeed")
        );
        assert!(!first_media.parent().unwrap().exists());
        assert!(second_media.is_file());
        assert!(managed_root.join("prune-task").is_dir());

        assert!(
            state
                .delete_local_library_item(&second_item_id)
                .await
                .expect("second managed deletion should succeed")
        );
        assert!(!managed_root.join("prune-task").exists());
        assert!(managed_root.is_dir());

        assert!(
            state
                .delete_local_library_item(&unmanaged_item_id)
                .await
                .expect("unmanaged deletion should succeed")
        );
        assert!(unmanaged_directory.is_dir());
    }

    #[tokio::test]
    async fn local_library_cleanup_replays_managed_ancestor_pruning_after_restart() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let task_directory = state
            .options
            .root_path
            .join("Bilibili")
            .join("restart-prune-task");
        let media_path = task_directory
            .join("candidate-00001")
            .join("entry")
            .join("video.mp4");
        std::fs::create_dir_all(media_path.parent().unwrap())
            .expect("test media directory should be created");
        std::fs::write(&media_path, b"media").expect("test media should be written");
        let item_id = state
            .library
            .item_id_for_media_path(&media_path)
            .await
            .expect("test media should resolve");
        let deletion = state
            .library
            .prepare_item_deletion(&item_id)
            .await
            .expect("library deletion should prepare")
            .expect("test media should still exist");
        let prepared = state
            .tasks
            .tombstone_library_item_before_delete(deletion.item_id(), deletion.relative_path())
            .expect("cleanup intent should persist before restart");
        assert_eq!(
            1,
            TaskStateStore::new(state.options.task_state_path.clone())
                .load_state()
                .expect("cleanup intent should be durable")
                .file_cleanup_intents
                .len()
        );
        drop(prepared);
        drop(deletion);
        drop(state);

        let restored = test_app_state(&temp);
        assert!(!media_path.exists());
        assert!(!task_directory.exists());
        assert!(restored.options.root_path.join("Bilibili").is_dir());
        assert!(
            TaskStateStore::new(restored.options.task_state_path.clone())
                .load_state()
                .expect("completed cleanup should persist")
                .file_cleanup_intents
                .is_empty()
        );
    }

    #[test]
    fn eviction_protection_registration_waits_for_hls_deletion_mutation() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let deletion_guard = state.completed_hls_mutation_guard();
        let worker_state = state.clone();
        let (started_sender, started_receiver) = std::sync::mpsc::channel();
        let (acquired_sender, acquired_receiver) = std::sync::mpsc::channel();
        let worker = thread::spawn(move || {
            started_sender
                .send(())
                .expect("registration start should be observable");
            let protection =
                worker_state.protect_hls_cache_session_from_eviction("serialized-session");
            acquired_sender
                .send(())
                .expect("registration completion should be observable");
            protection
        });

        started_receiver
            .recv_timeout(Duration::from_secs(1))
            .expect("registration worker should start");
        assert!(
            acquired_receiver
                .recv_timeout(Duration::from_millis(100))
                .is_err(),
            "protection registration must not cross an active HLS deletion mutation"
        );

        drop(deletion_guard);
        acquired_receiver
            .recv_timeout(Duration::from_secs(1))
            .expect("registration should finish after HLS deletion mutation releases");
        let protection = worker.join().expect("registration worker should finish");
        assert!(state.hls_cache_session_has_finalization_protection("serialized-session"));
        drop(protection);
        assert!(!state.hls_cache_session_has_finalization_protection("serialized-session"));
    }

    #[tokio::test]
    async fn malformed_task_snapshot_blocks_raw_completed_hls_deletion() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let response_body = axum::body::Bytes::from(test_fake_mp4());
        let response_size = response_body.len() as u64;
        let upstream = Router::new().route(
            "/video.m4s",
            get(move || {
                let response_body = response_body.clone();
                async move { response_body }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test upstream should bind");
        let upstream_addr = listener.local_addr().unwrap();
        let upstream_task = tokio::spawn(async move {
            axum::serve(listener, upstream)
                .await
                .expect("test upstream should run");
        });
        let session_id = "malformed-state-raw-hls";
        let mut session = sample_hls_session(session_id);
        session.variant.video.request.url = format!("http://{upstream_addr}/video.m4s");
        session.variant.video.request.size = Some(response_size);
        let hls_cache = HlsCacheStore::new(root_path.clone());
        let item_id = hls_cache
            .cache_session_resources(&reqwest::Client::new(), &session)
            .await
            .expect("raw completed HLS item should be cached");
        let task_state_path = root_path.join(".state").join("tasks.json");
        std::fs::create_dir_all(task_state_path.parent().unwrap())
            .expect("task state directory should be created");
        std::fs::write(&task_state_path, b"{ malformed task snapshot")
            .expect("malformed task snapshot should be written");

        let state = AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path,
                task_state_path: task_state_path.clone(),
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        );
        assert!(state.tasks.persistence_configured());
        assert!(!state.tasks.persistence_available());
        assert!(
            state
                .hls_cache
                .get_completed_library_item(&item_id)
                .is_some()
        );

        let error = state
            .delete_completed_hls_library_item(&item_id)
            .await
            .expect_err("raw HLS deletion must fail while configured persistence is unavailable");

        assert_eq!(tonic::Code::Unavailable, error.code());
        assert!(
            state
                .hls_cache
                .get_completed_library_item(&item_id)
                .is_some()
        );
        assert_eq!(
            b"{ malformed task snapshot",
            std::fs::read(&task_state_path)
                .expect("malformed task snapshot should be preserved")
                .as_slice()
        );
        upstream_task.abort();
    }

    #[tokio::test]
    async fn malformed_task_snapshot_blocks_local_library_deletion() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let media_path = root_path.join("local-video.mp4");
        std::fs::write(&media_path, b"media").expect("local media should be written");
        let task_state_path = root_path.join(".state").join("tasks.json");
        std::fs::create_dir_all(task_state_path.parent().unwrap())
            .expect("task state directory should be created");
        std::fs::write(&task_state_path, b"{ malformed task snapshot")
            .expect("malformed task snapshot should be written");

        let state = AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path,
                task_state_path: task_state_path.clone(),
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        );
        let item_id = state
            .library
            .item_id_for_media_path(&media_path)
            .await
            .expect("local media should resolve to a library item");

        let error = state
            .delete_local_library_item(&item_id)
            .await
            .expect_err("local deletion must fail while configured persistence is unavailable");

        assert_eq!(tonic::Code::Unavailable, error.code());
        assert!(media_path.is_file());
        assert!(!state.tasks.has_pending_file_cleanups());
        assert_eq!(
            b"{ malformed task snapshot",
            std::fs::read(&task_state_path)
                .expect("malformed task snapshot should be preserved")
                .as_slice()
        );
    }

    #[tokio::test]
    async fn malformed_task_snapshot_keeps_the_complete_library_fail_closed() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let historical_media_path = root_path.join("OldOutput/task-one/video.mp4");
        let local_media_path = root_path.join("Personal/video.mp4");
        std::fs::create_dir_all(historical_media_path.parent().unwrap())
            .expect("historical output directory should be created");
        std::fs::create_dir_all(local_media_path.parent().unwrap())
            .expect("local media directory should be created");
        std::fs::write(&historical_media_path, b"unpublished")
            .expect("historical media should be written");
        std::fs::write(&local_media_path, b"local").expect("local media should be written");
        let task_state_path = root_path.join(".state/tasks.json");
        std::fs::create_dir_all(task_state_path.parent().unwrap())
            .expect("task state directory should be created");
        std::fs::write(&task_state_path, b"{ malformed task snapshot")
            .expect("malformed task snapshot should be written");

        let state = AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path,
                task_state_path,
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        );
        let historical_item_id = state
            .library
            .item_id_for_media_path(&historical_media_path)
            .await
            .expect("historical media should have an opaque item id");
        let local_item_id = state
            .library
            .item_id_for_media_path(&local_media_path)
            .await
            .expect("local media should have an opaque item id");

        assert!(state.library.get_item(&historical_item_id).await.is_none());
        assert!(state.library.get_item(&local_item_id).await.is_none());
        assert!(
            state
                .library
                .list_items_page(None, 0, 50)
                .await
                .items
                .is_empty()
        );
    }

    #[tokio::test]
    async fn manual_hls_deletion_waits_for_the_quota_snapshot_lock() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        let response_body = axum::body::Bytes::from(test_fake_mp4());
        let response_size = response_body.len() as u64;
        let upstream = Router::new().route(
            "/video.m4s",
            get(move || {
                let response_body = response_body.clone();
                async move { response_body }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test upstream should bind");
        let upstream_addr = listener.local_addr().unwrap();
        let upstream_task = tokio::spawn(async move {
            axum::serve(listener, upstream)
                .await
                .expect("test upstream should run");
        });
        let session_id = "manual-delete-quota-lock";
        let mut session = sample_hls_session(session_id);
        session.variant.video.request.url = format!("http://{upstream_addr}/video.m4s");
        session.variant.video.request.size = Some(response_size);
        let state = AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path,
                task_state_path: temp.path().join(".state").join("tasks.json"),
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        );
        let item_id = state
            .hls_cache
            .cache_session_resources(&reqwest::Client::new(), &session)
            .await
            .expect("raw completed HLS item should be cached");
        let quota_guard = state
            .hls_cache_quota_enforcement_lock
            .lock()
            .expect("quota lock should be acquired for test");
        let delete_state = state.clone();
        let delete_item_id = item_id.clone();
        let runtime = tokio::runtime::Handle::current();
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (finished_tx, finished_rx) = std::sync::mpsc::channel();
        let deletion = thread::spawn(move || {
            started_tx
                .send(())
                .expect("test should observe deletion start");
            let result =
                runtime.block_on(delete_state.delete_completed_hls_library_item(&delete_item_id));
            finished_tx
                .send(result)
                .expect("test should observe deletion result");
        });
        started_rx
            .recv_timeout(Duration::from_secs(1))
            .expect("deletion thread should start");

        assert!(
            finished_rx
                .recv_timeout(Duration::from_millis(100))
                .is_err(),
            "manual deletion must wait until the quota snapshot is released"
        );
        assert!(
            state
                .hls_cache
                .get_completed_library_item(&item_id)
                .is_some()
        );

        drop(quota_guard);
        assert_eq!(
            Some(true),
            finished_rx
                .recv_timeout(Duration::from_secs(2))
                .expect("deletion should finish after quota unlock")
                .expect("manual deletion should succeed")
        );
        deletion.join().expect("deletion thread should not panic");
        assert!(
            state
                .hls_cache
                .get_completed_library_item(&item_id)
                .is_none()
        );
        upstream_task.abort();
    }

    #[tokio::test]
    async fn completed_runtime_session_scrubs_alternate_upstream_after_grace_period() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let mut session = sample_hls_session("completion-grace");
        let mut alternate = session.variant.clone();
        alternate.id = "h264-alternate".to_owned();
        alternate.video.id = "alternate-video.m4s".to_owned();
        alternate.video.request.url = "https://example.test/alternate-video.m4s".to_owned();
        session.alternate_variants = vec![alternate];

        state
            .register_completed_hls_runtime_session_with_grace(&session, Duration::from_millis(10));

        let runtime = state
            .hls_sessions
            .get(&session.id)
            .expect("completed runtime session should be registered");
        assert!(runtime.variant.video.request.url.is_empty());
        assert_eq!(
            "https://example.test/alternate-video.m4s",
            runtime.alternate_variants[0].video.request.url
        );

        tokio::time::sleep(Duration::from_millis(100)).await;
        let scrubbed = state
            .hls_sessions
            .get(&session.id)
            .expect("completed runtime session should remain registered");
        assert!(scrubbed.variant.video.request.url.is_empty());
        assert!(scrubbed.alternate_variants[0].video.request.url.is_empty());
        assert!(
            scrubbed.alternate_variants[0]
                .video
                .request
                .headers
                .is_empty()
        );
    }

    #[tokio::test]
    async fn completed_runtime_registration_invalidates_old_playback_contexts() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let session = sample_hls_session("completion-context-generation");
        let old_generation = state.register_hls_playback_session(session.clone());
        let sample = crate::hls_playback_context::PlaybackTimingSample {
            playhead_seconds: 1.0,
            continuous_buffered_end_seconds: 4.0,
            playback_rate: 1.0,
        };
        let old_tickets: Vec<_> = (0..8)
            .map(|_| {
                let opened = state
                    .hls_playback_contexts
                    .open(session.id.clone(), old_generation)
                    .expect("old-generation context should open");
                state
                    .hls_playback_contexts
                    .update(
                        &opened.context_id,
                        &opened.challenge,
                        opened.next_sequence,
                        sample,
                    )
                    .expect("old-generation timing sample should be recorded")
            })
            .collect();

        assert!(matches!(
            state
                .hls_playback_contexts
                .open(session.id.clone(), old_generation),
            Err(crate::hls_playback_context::PlaybackContextStoreError::AtCapacity)
        ));
        assert!(state.sole_current_hls_playback_context().is_none());

        state.register_completed_hls_runtime_session_with_grace(&session, Duration::from_secs(60));
        let current_generation = state
            .hls_sessions
            .get_with_generation(&session.id)
            .expect("completed session should remain registered")
            .generation;
        assert!(current_generation > old_generation);

        for ticket in old_tickets {
            assert_eq!(
                Err(crate::hls_playback_context::PlaybackContextStoreError::UnknownContext),
                state.hls_playback_contexts.update(
                    &ticket.context_id,
                    &ticket.challenge,
                    ticket.next_sequence,
                    sample,
                )
            );
        }

        let current_ticket = state
            .hls_playback_contexts
            .open(session.id.clone(), current_generation)
            .expect("new-generation context should open after old contexts are invalidated");
        state
            .hls_playback_contexts
            .update(
                &current_ticket.context_id,
                &current_ticket.challenge,
                current_ticket.next_sequence,
                sample,
            )
            .expect("new-generation timing sample should be recorded");
        let current_snapshot = state
            .sole_current_hls_playback_context()
            .expect("obsolete contexts should not suppress the new sole context");
        assert_eq!(current_generation, current_snapshot.session_generation);
        assert_eq!(sample, current_snapshot.sample);
    }

    #[test]
    fn completed_runtime_session_enforces_expired_grace_during_lookup() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let mut session = sample_hls_session("completion-expired-lookup");
        let mut alternate = session.variant.clone();
        alternate.id = "h264-alternate".to_owned();
        alternate.video.id = "alternate-video.m4s".to_owned();
        alternate.video.request.url = "https://example.test/alternate-video.m4s".to_owned();
        alternate
            .video
            .request
            .headers
            .push(crate::bbdown_adapter::BilibiliHttpHeader {
                name: "Authorization".to_owned(),
                value: "credential-sensitive-marker".to_owned(),
            });
        session.alternate_variants = vec![alternate];

        state.hls_sessions.insert_with_scrub_deadline(
            completed_runtime_session(&session),
            sanitized_completed_session(&session),
            MonotonicInstant::now()
                .checked_sub(Duration::from_secs(1))
                .expect("expired monotonic deadline should fit"),
        );

        let served = state
            .hls_playback_session(&session.id)
            .expect("completed runtime session should remain registered");
        assert!(served.alternate_variants[0].video.request.url.is_empty());
        assert!(
            served.alternate_variants[0]
                .video
                .request
                .headers
                .is_empty()
        );
    }

    #[test]
    fn completed_runtime_timer_scrub_does_not_recheck_deadline() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let mut session = sample_hls_session("completion-timer-scrub");
        let mut alternate = session.variant.clone();
        alternate.id = "h264-alternate".to_owned();
        alternate.video.id = "alternate-video.m4s".to_owned();
        alternate.video.request.url = "https://example.test/alternate-video.m4s".to_owned();
        session.alternate_variants = vec![alternate];

        let generation = state.hls_sessions.insert_with_scrub_deadline(
            completed_runtime_session(&session),
            sanitized_completed_session(&session),
            MonotonicInstant::now()
                .checked_add(Duration::from_secs(60))
                .expect("future monotonic deadline should fit"),
        );

        assert!(state.hls_sessions.scrub_generation(&session.id, generation));
        let scrubbed = state
            .hls_sessions
            .get(&session.id)
            .expect("completed runtime session should remain registered");
        assert!(scrubbed.alternate_variants[0].video.request.url.is_empty());
    }

    #[tokio::test]
    async fn completed_runtime_scrub_does_not_replace_newer_session() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let mut completed = sample_hls_session("completion-replaced");
        let mut alternate = completed.variant.clone();
        alternate.id = "h264-alternate".to_owned();
        alternate.video.id = "alternate-video.m4s".to_owned();
        completed.alternate_variants = vec![alternate];
        state.register_completed_hls_runtime_session_with_grace(
            &completed,
            Duration::from_millis(10),
        );

        let newer = completed_runtime_session(&completed);
        state.hls_sessions.insert(newer.clone());

        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(Some(newer), state.hls_sessions.get(&completed.id));
    }

    #[tokio::test]
    async fn background_work_idle_tracks_pending_and_active_work() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        assert!(state.background_work_is_idle());
        let diagnostics = state.background_work_diagnostics();
        assert!(diagnostics.contains("range_active=0"));
        assert!(diagnostics.contains("range_reservations=0"));

        let planning_activity = state.begin_playback_planning();
        assert!(!state.background_work_is_idle());
        drop(planning_activity);
        assert!(state.background_work_is_idle());

        let planning_permit = Arc::clone(&state.playback_planning_permits)
            .acquire_owned()
            .await
            .expect("planning permit should be available");
        assert!(!state.background_work_is_idle());
        drop(planning_permit);

        let finalization_permit = Arc::clone(&state.hls_cache_finalization_permits)
            .acquire_owned()
            .await
            .expect("finalization permit should be available");
        assert!(!state.background_work_is_idle());
        drop(finalization_permit);

        let transcoding_permit = Arc::clone(&state.lan_transcoding_permits)
            .acquire_owned()
            .await
            .expect("transcoding permit should be available");
        assert!(!state.background_work_is_idle());
        drop(transcoding_permit);

        state
            .lan_transcoding_active_jobs
            .fetch_add(1, Ordering::SeqCst);
        assert!(!state.background_work_is_idle());
        state
            .lan_transcoding_active_jobs
            .fetch_sub(1, Ordering::SeqCst);

        let (task_id, session) = create_playable_hls_task(&state, "BV1background-idle");
        assert!(state.hls_fill_scheduler.enqueue_foreground(
            task_id.clone(),
            session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));
        assert!(!state.background_work_is_idle());
        let current_job = state.hls_fill_scheduler.next_job().await;
        assert!(!state.background_work_is_idle());
        state.cancel_hls_fill_work_for_task(&task_id);
        assert!(current_job.token.is_cancelled());
        state.hls_fill_scheduler.finish_current(&current_job, false);
        assert!(state.background_work_is_idle());
    }

    #[tokio::test]
    async fn queued_playback_planning_timeout_drops_activity_without_consuming_permit() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let held_permit = Arc::clone(&state.playback_planning_permits)
            .acquire_owned()
            .await
            .expect("playback planning permit should be available");
        let planning_activity = state.begin_playback_planning();
        let calls = Arc::new(AtomicUsize::new(0));
        let planner_calls = Arc::clone(&calls);
        let planning_permits = Arc::clone(&state.playback_planning_permits);
        let cancellation = BilibiliTaskCancellation::default();

        let result = crate::hls_media_refresh::await_plan_with_control(
            async move {
                let _permit = planning_permits.acquire_owned().await.map_err(|_| {
                    BilibiliDownloadError::Failed(
                        "Playback planning concurrency limiter is unavailable.".to_owned(),
                    )
                })?;
                planner_calls.fetch_add(1, Ordering::Relaxed);
                Ok::<(), BilibiliDownloadError>(())
            },
            &cancellation,
            &|| HlsCacheFillControl::Continue,
            Duration::from_millis(5),
        )
        .await;

        assert!(matches!(
            result,
            Err(crate::hls_media_refresh::HlsMediaRefreshError::Unavailable)
        ));
        assert!(cancellation.is_cancel_requested());
        assert_eq!(0, calls.load(Ordering::Relaxed));
        assert!(!state.background_work_is_idle());
        drop(planning_activity);
        drop(held_permit);
        assert!(state.background_work_is_idle());
    }

    #[tokio::test]
    async fn app_state_shutdown_stops_idle_hls_fill_worker() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        state.enqueue_hls_cache_fill_foreground(
            "missing-task".to_owned(),
            sample_hls_session("shutdown-worker"),
            HlsCacheFinalizationFailureMode::KeepPlayable,
        );

        tokio::time::timeout(Duration::from_secs(1), async {
            while !state.hls_fill_scheduler.is_idle() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("HLS fill worker should finish the rejected job");
        assert!(!state.hls_fill_scheduler.owns_session("shutdown-worker"));
        assert!(state.hls_fill_scheduler.worker_started_for_tests());

        tokio::time::timeout(Duration::from_secs(1), state.shutdown_hls_fill_worker())
            .await
            .expect("idle HLS fill worker should stop after shutdown");
        assert!(!state.hls_fill_scheduler.worker_started_for_tests());
    }

    #[tokio::test]
    async fn playback_progress_promotes_before_waiting_for_quota_lock() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let (current_task_id, current_session) =
            create_playable_hls_task(&state, "BV1quota-current");
        let (active_task_id, active_session) = create_playable_hls_task(&state, "BV1quota-active");
        assert!(state.hls_fill_scheduler.enqueue_foreground(
            current_task_id,
            current_session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));
        let current_job = state.hls_fill_scheduler.next_job().await;
        assert!(!state.hls_fill_scheduler.enqueue_demoted(
            active_task_id.clone(),
            active_session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));

        let quota_lock = state
            .hls_cache_quota_enforcement_lock
            .lock()
            .expect("quota lock should be acquired for test");
        let report_state = state.clone();
        let report_task_id = active_task_id.clone();
        let report_handle = thread::spawn(move || {
            report_state.record_hls_playback_progress(PlaybackProgressReport {
                playback_uri: format!(
                    "http://media.example.test:8080/hls/{report_task_id}/master.m3u8"
                ),
                library_item_id: String::new(),
                variant_id: "h264".to_owned(),
                position_seconds: 42.0,
                duration_seconds: Some(120.0),
                intent: crate::hls_playback_progress::PlaybackProgressIntent::Seek,
                reported_at: SystemTime::now(),
            })
        });

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut preempted_before_quota_unlock = current_job.token.is_preempted();
        while !preempted_before_quota_unlock && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
            preempted_before_quota_unlock = current_job.token.is_preempted();
        }
        assert!(
            preempted_before_quota_unlock,
            "playback progress should preempt before waiting for quota lock"
        );
        let snapshot = state
            .hls_playback_progress_for_session(&active_task_id)
            .expect("reported playback progress should be visible before quota unlock");
        assert_eq!(42.0, snapshot.position_seconds);
        drop(quota_lock);
        let outcome = report_handle
            .join()
            .expect("playback progress thread should not panic");

        assert!(outcome.accepted);
        assert_eq!(active_task_id, outcome.session_id);
    }

    #[tokio::test]
    async fn playback_progress_heartbeat_keeps_current_hls_fill_running() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let (task_id, session) = create_playable_hls_task(&state, "BV1heartbeat");
        assert!(state.hls_fill_scheduler.enqueue_foreground(
            task_id.clone(),
            session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));
        let current_job = state.hls_fill_scheduler.next_job().await;

        let outcome = state.record_hls_playback_progress(PlaybackProgressReport {
            playback_uri: format!("http://media.example.test:8080/hls/{task_id}/master.m3u8"),
            library_item_id: String::new(),
            variant_id: "h264".to_owned(),
            position_seconds: 42.0,
            duration_seconds: Some(120.0),
            intent: PlaybackProgressIntent::Playing,
            reported_at: SystemTime::now(),
        });

        assert!(outcome.accepted);
        assert_eq!(task_id, outcome.session_id);
        assert!(!current_job.token.is_preempted());
        assert_eq!(
            0,
            state
                .hls_fill_scheduler
                .queued_session_count_for_tests(&outcome.session_id)
        );
    }

    #[tokio::test]
    async fn paused_playback_progress_keeps_cache_recent_without_promoting_fill() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let (current_task_id, current_session) =
            create_playable_hls_task(&state, "BV1paused-current");
        let (paused_task_id, paused_session) =
            create_playable_hls_task(&state, "BV1paused-session");
        assert!(state.hls_fill_scheduler.enqueue_foreground(
            current_task_id,
            current_session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));
        let current_job = state.hls_fill_scheduler.next_job().await;
        assert!(!state.hls_fill_scheduler.enqueue_demoted(
            paused_task_id.clone(),
            paused_session,
            HlsCacheFinalizationFailureMode::KeepPlayable,
        ));

        let outcome = state.record_hls_playback_progress(PlaybackProgressReport {
            playback_uri: format!(
                "http://media.example.test:8080/hls/{paused_task_id}/master.m3u8"
            ),
            library_item_id: String::new(),
            variant_id: "h264".to_owned(),
            position_seconds: 42.0,
            duration_seconds: Some(120.0),
            intent: PlaybackProgressIntent::Paused,
            reported_at: SystemTime::now(),
        });

        assert!(outcome.accepted);
        assert_eq!(paused_task_id, outcome.session_id);
        assert!(!current_job.token.is_preempted());
        assert_eq!(
            1,
            state
                .hls_fill_scheduler
                .queued_session_count_for_tests(&outcome.session_id)
        );
        assert!(
            state
                .recently_used_hls_cache_session_ids()
                .contains(&outcome.session_id)
        );
    }

    #[tokio::test]
    async fn listener_group_keeps_available_family_when_other_family_is_unavailable() {
        let port = match free_port() {
            Ok(port) => port,
            Err(error) if is_listener_unavailable(&error) => return,
            Err(error) => panic!("free port probe should bind: {error}"),
        };
        let listeners = bind_listener_group(vec![
            SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port),
            SocketAddr::new("2001:db8::1".parse().unwrap(), port),
        ])
        .await
        .expect("listener group should keep the available address family");

        assert_eq!(1, listeners.len());
        assert_eq!(
            SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port),
            listeners[0].local_addr().unwrap()
        );
    }

    type TestPlanningFuture<'a> = Pin<
        Box<
            dyn Future<
                    Output = Result<
                        crate::bbdown_adapter::BilibiliPlaybackPlan,
                        BilibiliDownloadError,
                    >,
                > + Send
                + 'a,
        >,
    >;

    struct NoopPlaybackPlanner;

    impl BilibiliPlaybackPlanner for NoopPlaybackPlanner {
        fn plan<'a>(&'a self, _request: BilibiliPlaybackPlanningRequest) -> TestPlanningFuture<'a> {
            Box::pin(async {
                Err(BilibiliDownloadError::Failed(
                    "test planner is not configured".to_owned(),
                ))
            })
        }
    }

    fn test_app_state(temp: &tempfile::TempDir) -> AppState {
        let root_path = temp
            .path()
            .canonicalize()
            .unwrap_or_else(|_| temp.path().to_path_buf());
        AppState::new_with_playback_planner(
            CacheServerOptions {
                root_path,
                task_state_path: temp.path().join(".state").join("tasks.json"),
                bilibili_worker_enabled: false,
                ..CacheServerOptions::default()
            },
            Arc::new(NoopPlaybackPlanner),
        )
    }

    async fn wait_for_test_task_state(
        state: &AppState,
        task_id: &str,
        expected_state: TaskState,
    ) -> Task {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let task = state
                    .tasks
                    .get_task(task_id)
                    .expect("test task should remain readable");
                if task.state() == expected_state {
                    return task;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("test task should reach the expected state")
    }

    fn create_playable_hls_task(state: &AppState, source: &str) -> (String, HlsPlaybackSession) {
        create_playable_hls_task_with_video_source_inner(state, source, None)
    }

    fn create_playable_hls_task_with_video_source(
        state: &AppState,
        source: &str,
        video_url: &str,
        video_size: u64,
    ) -> (String, HlsPlaybackSession) {
        create_playable_hls_task_with_video_source_inner(
            state,
            source,
            Some((video_url, video_size)),
        )
    }

    fn create_playable_hls_task_with_video_source_inner(
        state: &AppState,
        source: &str,
        video_source: Option<(&str, u64)>,
    ) -> (String, HlsPlaybackSession) {
        let creation = state
            .tasks
            .create_bilibili_playback_task(source, None, None)
            .expect("playback task should be created");
        let task_id = creation.task.id;
        let mut session = sample_hls_session(&task_id);
        if let Some((video_url, video_size)) = video_source {
            session.variant.video.request.url = video_url.to_owned();
            session.variant.video.request.size = Some(video_size);
        }
        state
            .hls_cache
            .save_session(&session)
            .expect("HLS session should persist");
        state.hls_sessions.insert(session.clone());
        state
            .tasks
            .complete_playback_playable(
                &task_id,
                session.title.clone(),
                PlaybackSource {
                    item_id: task_id.clone(),
                    variant_id: session.variant.id.clone(),
                    protocol: PlaybackProtocol::Hls.into(),
                    uri: format!("http://media.example.test:8080/hls/{task_id}/master.m3u8"),
                    expires_at: None,
                },
                sample_playback_session(&task_id),
            )
            .expect("task should become playable");
        (task_id, session)
    }

    #[tokio::test]
    async fn completed_scrubbed_hls_session_is_unavailable_for_media_refresh() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let (task_id, mut session) = create_playable_hls_task(&state, "BV1refresh-completed");
        let identity = BilibiliContentIdentity {
            kind: BilibiliContentKind::VideoPage,
            aid: Some(1),
            bvid: Some("BV1refresh-completed".to_owned()),
            cid: Some(1),
            epid: None,
        };
        session.accepted_identity = Some(identity.clone());
        state.hls_sessions.insert(session.clone());
        state
            .tasks
            .complete_playback_cached(&task_id, "bilibili.hls.completed-refresh".to_owned())
            .expect("playback task should become completed");
        let scrubbed = sanitized_completed_session(&session);
        assert!(scrubbed.accepted_identity.is_none());
        state.hls_sessions.insert(scrubbed);

        let error = state
            .refresh_hls_media_requests(&session, &|| {
                crate::hls_cache::HlsCacheFillControl::Continue
            })
            .await
            .expect_err("completed task must not refresh media URLs");

        assert!(matches!(
            error,
            hls_media_refresh::HlsMediaRefreshError::Unavailable
        ));
        assert_eq!(
            TaskState::Completed,
            state
                .tasks
                .get_task(&task_id)
                .expect("task remains")
                .state()
        );
        assert!(
            state
                .hls_sessions
                .get(&session.id)
                .expect("scrubbed session remains registered")
                .accepted_identity
                .is_none()
        );
    }

    #[tokio::test]
    async fn legacy_hls_refresh_input_preserves_cancellation_control() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let legacy_session = sample_hls_session("legacy-refresh-session");

        let error = state
            .refresh_hls_media_requests(&legacy_session, &|| {
                crate::hls_cache::HlsCacheFillControl::Cancel
            })
            .await
            .expect_err("cancellation must precede legacy identity eligibility");

        assert!(matches!(
            error,
            hls_media_refresh::HlsMediaRefreshError::Cancelled
        ));
    }

    #[test]
    fn completed_hls_item_transition_invalidates_result_pages_by_parent_task() {
        let temp = tempfile::tempdir().expect("temp dir should be created");
        let state = test_app_state(&temp);
        let creation = state
            .tasks
            .create_bilibili_playback_task("BV1result-page-transition", None, None)
            .expect("playback task should be created");
        let task_id = creation.task.id;
        let child_session_id = format!("{task_id}-result-2");
        let result_item = |session_id: &str, index: u32| BilibiliTaskResultItem {
            id: session_id.to_owned(),
            selection_id: format!("page:{index}"),
            title: format!("Part {index}"),
            source_kind: "video_page".to_owned(),
            content_id: format!("cid-{index}"),
            index,
            state: TaskState::Playable.into(),
            message: "Playable".to_owned(),
            playback_source: Some(PlaybackSource {
                item_id: session_id.to_owned(),
                variant_id: "h264".to_owned(),
                protocol: PlaybackProtocol::Hls.into(),
                uri: format!("http://media.example.test:8080/hls/{session_id}/master.m3u8"),
                expires_at: None,
            }),
            playback_session: Some(sample_playback_session(session_id)),
            ..Default::default()
        };
        state
            .tasks
            .complete_playback_results_playable(
                &task_id,
                "Playable".to_owned(),
                "All results are playable.".to_owned(),
                result_item(&task_id, 1)
                    .playback_source
                    .clone()
                    .expect("primary source should be present"),
                sample_playback_session(&task_id),
                vec![result_item(&task_id, 1), result_item(&child_session_id, 2)],
            )
            .expect("multi-result task should become playable");

        let snapshot = state
            .tasks
            .retain_task_output_snapshot(
                &task_id,
                std::time::Instant::now() + Duration::from_secs(60),
            )
            .expect("playable task output should be retained");
        let continuation_token = {
            let mut pages = state
                .task_result_pages
                .lock()
                .expect("task result page store lock poisoned");
            let token = pages.publish_test_first_page(snapshot, 1);
            assert!(!token.is_empty());
            token
        };

        let completed_item_id = format!("bilibili.hls.{child_session_id}");
        state
            .tasks
            .complete_playback_hls_session_cached(
                &task_id,
                &child_session_id,
                completed_item_id.clone(),
            )
            .expect("child session should become a completed cache item");

        invalidate_task_result_pages_before_library_deletion(
            &state.tasks,
            &state.task_result_pages,
            &completed_item_id,
            &[],
        );
        assert!(
            state
                .task_result_pages
                .lock()
                .expect("task result page store lock poisoned")
                .test_continuation_is_available(&continuation_token, &task_id, 1),
            "the completed item id does not occur in the earlier playable snapshot"
        );

        invalidate_task_result_pages_before_library_deletion(
            &state.tasks,
            &state.task_result_pages,
            &completed_item_id,
            std::slice::from_ref(&task_id),
        );
        assert!(
            !state
                .task_result_pages
                .lock()
                .expect("task result page store lock poisoned")
                .test_continuation_is_available(&continuation_token, &task_id, 1)
        );
    }

    fn sample_playback_session(session_id: &str) -> BilibiliPlaybackSession {
        BilibiliPlaybackSession {
            id: session_id.to_owned(),
            title: "Episode".to_owned(),
            content_id: "cid-1".to_owned(),
            selected_variant_id: "h264".to_owned(),
            selected_variant: Some(BilibiliPlaybackVariant {
                id: "h264".to_owned(),
                label: "1920x1080".to_owned(),
                source_kind: "dash".to_owned(),
                container: "mp4".to_owned(),
                video_codec: "avc1.640028".to_owned(),
                audio_codec: String::new(),
                width: 1920,
                height: 1080,
                bitrate: 1_000_000,
                size_bytes: 1024,
            }),
            variants: Vec::new(),
            transcoding_plan: None,
            effective_policy: Some(crate::playback_policy::PlaybackPolicy::default().to_proto()),
        }
    }

    pub(crate) fn sample_hls_session(session_id: &str) -> HlsPlaybackSession {
        HlsPlaybackSession {
            id: session_id.to_owned(),
            title: "Episode".to_owned(),
            accepted_identity: None,
            variant: HlsVariant {
                id: "h264".to_owned(),
                bandwidth: 1_000_000,
                codecs: vec!["avc1.640028".to_owned()],
                width: Some(1920),
                height: Some(1080),
                duration_seconds: 120,
                video: HlsMediaResource {
                    id: "video.m4s".to_owned(),
                    request: BilibiliMediaRequest {
                        kind: BilibiliMediaRequestKind::Video,
                        stream_id: None,
                        url: "https://example.test/video.m4s".to_owned(),
                        backup_urls: Vec::new(),
                        headers: vec![BilibiliHttpHeader {
                            name: "referer".to_owned(),
                            value: "https://www.bilibili.com".to_owned(),
                        }],
                        mime_type: Some("video/mp4".to_owned()),
                        codecs: Some("avc1.640028".to_owned()),
                        bandwidth: Some(1_000_000),
                        width: Some(1920),
                        height: Some(1080),
                        frame_rate: Some("60".to_owned()),
                        size: Some(1024),
                        duration_seconds: Some(120),
                        cache_key: BilibiliMediaCacheKey {
                            content_id: "cid-1".to_owned(),
                            media_kind: BilibiliMediaRequestKind::Video,
                            stream_id: None,
                            codecs: Some("avc1.640028".to_owned()),
                            source_hash: session_id.to_owned(),
                        },
                    },
                },
                audio: None,
            },
            alternate_variants: Vec::new(),
            advertise_alternate_variants: true,
            abr: HlsAbrMetadata::default(),
            variants: Vec::new(),
            transcoding: HlsTranscodingPlan::default(),
            effective_policy: crate::playback_policy::PlaybackPolicy::default(),
        }
    }

    fn test_fake_mp4() -> Vec<u8> {
        let mut bytes = Vec::new();
        bytes.extend(test_mp4_box(*b"ftyp", b"isom"));
        bytes.extend(test_mp4_box(*b"moov", b"metadata"));
        bytes.extend(test_mp4_box(*b"moof", b"frag"));
        bytes.extend(test_mp4_box(*b"mdat", b"media-data"));
        bytes
    }

    fn test_mp4_box(kind: [u8; 4], payload: &[u8]) -> Vec<u8> {
        let size = u32::try_from(8 + payload.len()).expect("test MP4 box should fit");
        let mut bytes = Vec::with_capacity(size as usize);
        bytes.extend(size.to_be_bytes());
        bytes.extend(kind);
        bytes.extend(payload);
        bytes
    }

    fn free_port() -> io::Result<u16> {
        Ok(TcpListener::bind("127.0.0.1:0")?.local_addr()?.port())
    }

    fn is_listener_unavailable(error: &io::Error) -> bool {
        matches!(
            error.kind(),
            io::ErrorKind::AddrNotAvailable
                | io::ErrorKind::PermissionDenied
                | io::ErrorKind::Unsupported
        )
    }
}
