use std::{
    env, fmt, fs, io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Component, Path, PathBuf},
    time::Duration,
};

use bbdown_core::{CredentialProfileSelection, CredentialStore};
use http::Uri;
use icu_properties::{CodePointMapData, props::GeneralCategory};
use url::Url;

use crate::{task_output::MAX_TASK_RESOURCE_BASE_URI_BYTES, task_registry::TaskRetentionPolicy};

const SECONDS_PER_DAY: u64 = 24 * 60 * 60;
const DEFAULT_HLS_CACHE_MAX_BYTES: u64 = 50 * 1024 * 1024 * 1024;
const MAX_LAN_MEDIA_BROWSE_ROOTS: usize = 16;
const RESERVED_CACHE_NAMESPACE: &str = ".tvos-net-player";
const MAX_BILIBILI_LOGIN_URI_BYTES: usize = 4 * 1024;
const BILIBILI_LOGIN_VERIFICATION_SUFFIX_BYTES: usize = "/login/bilibili/".len() + 36 + 1 + 64;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CacheServerOptions {
    pub server_id: String,
    pub server_name: String,
    pub root_path: PathBuf,
    pub read_only_media_dirs: Vec<PathBuf>,
    pub lan_media_browse_roots: Vec<PathBuf>,
    pub grpc_listen_url: String,
    pub media_listen_url: String,
    pub lan_listen_interface: Option<String>,
    pub public_media_base_uri: Option<String>,
    pub bonjour_enabled: bool,
    pub task_state_path: PathBuf,
    pub task_retention_max_terminal_tasks: usize,
    pub task_retention_terminal_age_days: u64,
    pub allowed_extensions: Vec<String>,
    /// Optional narrowing applied to read-only media roots when explicitly set by CLI.
    pub import_allowed_extensions: Option<Vec<String>>,
    pub allow_library_item_delete: bool,
    pub hls_cache_max_bytes: u64,
    pub hls_cache_high_watermark_percent: u8,
    pub hls_cache_low_watermark_percent: u8,
    pub hls_origin_recovery_probe_enabled: bool,
    pub lan_transcoding_enabled: bool,
    pub allow_bilibili_login_sessions: bool,
    pub lan_transcoding_ffmpeg_path: PathBuf,
    pub lan_transcoding_max_concurrent_jobs: usize,
    pub bilibili_worker_enabled: bool,
    pub bilibili_worker_max_concurrent_tasks: usize,
    pub bbdown_output_dir: Option<PathBuf>,
    pub bbdown_archive_path: Option<PathBuf>,
    pub bbdown_ffmpeg_path: PathBuf,
    pub bbdown_credential_path: Option<PathBuf>,
    pub bbdown_credential_profile: Option<String>,
    pub bbdown_cdn_probe: bool,
    pub bbdown_cdn_parallelism: usize,
    pub bbdown_restricted_area: Option<BbdownRestrictedArea>,
    pub bbdown_restricted_area_proxies: Vec<BbdownRestrictedProxy>,
    pub bbdown_restricted_api_proxies: Vec<BbdownRestrictedProxy>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BbdownRestrictedArea {
    Cn,
    Th,
    Hk,
    Tw,
}

#[derive(Clone, PartialEq, Eq)]
pub struct BbdownRestrictedProxy {
    pub area: Option<BbdownRestrictedArea>,
    pub base_url: String,
}

impl fmt::Debug for BbdownRestrictedProxy {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("BbdownRestrictedProxy")
            .field("area", &self.area)
            .field("base_url", &redact_config_url_for_error(&self.base_url))
            .finish()
    }
}

impl Default for CacheServerOptions {
    fn default() -> Self {
        let app_base_path = default_app_base_path();
        let state_path = app_base_path.join("cache-server-state");
        Self {
            server_id: "default".to_owned(),
            server_name: "TVOS Net Player Cache".to_owned(),
            root_path: app_base_path.join("cache"),
            read_only_media_dirs: Vec::new(),
            lan_media_browse_roots: Vec::new(),
            grpc_listen_url: "http://localhost:50051".to_owned(),
            media_listen_url: "http://localhost:38686".to_owned(),
            lan_listen_interface: None,
            public_media_base_uri: None,
            bonjour_enabled: true,
            task_state_path: state_path.join("tasks.json"),
            task_retention_max_terminal_tasks: 200,
            task_retention_terminal_age_days: 30,
            allowed_extensions: vec![
                ".mp4".to_owned(),
                ".m4v".to_owned(),
                ".mov".to_owned(),
                ".m4a".to_owned(),
            ],
            import_allowed_extensions: None,
            allow_library_item_delete: false,
            hls_cache_max_bytes: DEFAULT_HLS_CACHE_MAX_BYTES,
            hls_cache_high_watermark_percent: 90,
            hls_cache_low_watermark_percent: 80,
            hls_origin_recovery_probe_enabled: false,
            lan_transcoding_enabled: false,
            allow_bilibili_login_sessions: false,
            lan_transcoding_ffmpeg_path: PathBuf::from("ffmpeg"),
            lan_transcoding_max_concurrent_jobs: 1,
            bilibili_worker_enabled: true,
            bilibili_worker_max_concurrent_tasks: 1,
            bbdown_output_dir: None,
            bbdown_archive_path: None,
            bbdown_ffmpeg_path: PathBuf::from("ffmpeg"),
            bbdown_credential_path: None,
            bbdown_credential_profile: None,
            bbdown_cdn_probe: false,
            // BBDown probes candidate compatibility independently when parallelism exceeds one.
            bbdown_cdn_parallelism: 2,
            bbdown_restricted_area: None,
            bbdown_restricted_area_proxies: Vec::new(),
            bbdown_restricted_api_proxies: Vec::new(),
        }
    }
}

impl CacheServerOptions {
    pub fn from_args<I>(args: I) -> Result<Self, ConfigError>
    where
        I: IntoIterator<Item = String>,
    {
        let mut options = Self::default();
        let mut iter = args.into_iter();
        while let Some(arg) = iter.next() {
            let Some(key) = arg.strip_prefix("--") else {
                return Err(ConfigError::new(format!("unexpected argument: {arg}")));
            };
            let value = iter
                .next()
                .ok_or_else(|| ConfigError::new(format!("missing value for argument: {arg}")))?;
            options.apply(key, value)?;
        }

        options.validate()?;
        Ok(options)
    }

    pub fn validate(&self) -> Result<(), ConfigError> {
        let grpc_url = parse_http_url(&self.grpc_listen_url)?;
        let media_url = parse_http_url(&self.media_listen_url)?;
        if let Some(public_media_base_uri) = self.public_media_base_uri.as_deref() {
            validate_public_media_base_uri(public_media_base_uri)?;
        }
        if grpc_url.port_or_known_default() == media_url.port_or_known_default() {
            return Err(ConfigError::new(
                "gRPC and media listen URLs must use distinct ports in this slice.",
            ));
        }
        if let Some(interface) = self.lan_listen_interface.as_deref() {
            validate_lan_dhcp_config(
                interface,
                &grpc_url,
                &media_url,
                self.public_media_base_uri.as_deref(),
            )?;
        }
        if self.bilibili_worker_max_concurrent_tasks == 0 {
            return Err(ConfigError::new(
                "Bilibili worker max concurrent tasks must be greater than zero.",
            ));
        }
        if !(1..=8).contains(&self.bbdown_cdn_parallelism) {
            return Err(ConfigError::new(
                "BBDown CDN parallelism must be between 1 and 8.",
            ));
        }
        if self.hls_cache_high_watermark_percent == 0 || self.hls_cache_high_watermark_percent > 100
        {
            return Err(ConfigError::new(
                "HLS cache high watermark percent must be between 1 and 100.",
            ));
        }
        if self.hls_cache_low_watermark_percent >= self.hls_cache_high_watermark_percent {
            return Err(ConfigError::new(
                "HLS cache low watermark percent must be lower than the high watermark percent.",
            ));
        }
        if self.lan_transcoding_max_concurrent_jobs == 0 {
            return Err(ConfigError::new(
                "LAN transcoding max concurrent jobs must be greater than zero.",
            ));
        }
        if self.lan_transcoding_enabled && self.lan_transcoding_max_concurrent_jobs > 1 {
            return Err(ConfigError::new(
                "LAN transcoding max concurrent jobs currently supports exactly one job while the HLS cache fill worker is single-threaded.",
            ));
        }
        if self.lan_transcoding_enabled && self.lan_transcoding_ffmpeg_path.as_os_str().is_empty() {
            return Err(ConfigError::new(
                "LAN transcoding ffmpeg path must not be empty when LAN transcoding is enabled.",
            ));
        }
        self.validate_read_only_media_dirs()?;
        self.validate_lan_media_browse_roots()?;
        if self.bilibili_worker_enabled || self.bbdown_output_dir.is_some() {
            if self
                .bbdown_output_dir
                .as_deref()
                .is_some_and(path_contains_parent_component)
            {
                return Err(ConfigError::new(
                    "BBDown output directory must not contain parent directory components.",
                ));
            }
            let root_path = self.normalized_root_path();
            let bbdown_output_dir = self.bbdown_output_dir();
            if !bbdown_output_dir.starts_with(&root_path) {
                return Err(ConfigError::new(
                    "BBDown output directory must be inside Cache:RootPath.",
                ));
            }
            if bbdown_output_dir_uses_reserved_namespace(&root_path, &bbdown_output_dir) {
                return Err(ConfigError::new(format!(
                    "BBDown output directory must not be inside the reserved {RESERVED_CACHE_NAMESPACE} namespace.",
                )));
            }
            if bbdown_output_dir_contains_link(&root_path, &bbdown_output_dir)? {
                return Err(ConfigError::new(
                    "BBDown output directory must not include symlink components inside Cache:RootPath.",
                ));
            }
        }
        if self.bbdown_credential_profile.is_some() && self.bbdown_credential_path.is_none() {
            return Err(ConfigError::new(
                "BBDown credential profile requires --Cache:BBDownCredentialPath.",
            ));
        }
        if let Some(path) = self.bbdown_credential_path.as_deref() {
            validate_bbdown_credential_path(path, self.bbdown_credential_profile.as_deref())?;
        }

        Ok(())
    }

    fn validate_read_only_media_dirs(&self) -> Result<(), ConfigError> {
        if self.read_only_media_dirs.is_empty() {
            return Ok(());
        }

        let protected_paths = self.protected_media_paths();

        let mut normalized_dirs: Vec<PathBuf> = Vec::with_capacity(self.read_only_media_dirs.len());
        for path in &self.read_only_media_dirs {
            if !path.is_absolute() {
                return Err(ConfigError::new(
                    "read-only media directories must use absolute paths.",
                ));
            }
            if path_contains_parent_component(path) {
                return Err(ConfigError::new(
                    "read-only media directories must not contain parent directory components.",
                ));
            }

            let normalized_path = normalize_existing_path_prefix(path);
            if protected_paths
                .iter()
                .any(|protected_path| paths_overlap(&normalized_path, protected_path))
                || normalized_dirs
                    .iter()
                    .any(|existing_path| paths_overlap(&normalized_path, existing_path))
            {
                return Err(ConfigError::new(
                    "read-only media directories must not overlap each other, Cache:RootPath, or server state/credential paths.",
                ));
            }
            normalized_dirs.push(normalized_path);
        }

        Ok(())
    }

    fn validate_lan_media_browse_roots(&self) -> Result<(), ConfigError> {
        if self.lan_media_browse_roots.len() > MAX_LAN_MEDIA_BROWSE_ROOTS {
            return Err(ConfigError::new(format!(
                "LAN media browse roots must not exceed {MAX_LAN_MEDIA_BROWSE_ROOTS} entries.",
            )));
        }
        if self.lan_media_browse_roots.is_empty() {
            return Ok(());
        }

        let protected_paths = self.protected_media_paths();
        let mut normalized_roots: Vec<PathBuf> =
            Vec::with_capacity(self.lan_media_browse_roots.len());
        for path in &self.lan_media_browse_roots {
            if !path.is_absolute() {
                return Err(ConfigError::new(
                    "LAN media browse roots must use absolute paths.",
                ));
            }
            if path_contains_parent_component(path) {
                return Err(ConfigError::new(
                    "LAN media browse roots must not contain parent directory components.",
                ));
            }

            let normalized_path = normalize_existing_path_prefix(path);
            match fs::symlink_metadata(&normalized_path) {
                Ok(metadata)
                    if metadata.file_type().is_dir() && !metadata.file_type().is_symlink() => {}
                Ok(_) => {
                    return Err(ConfigError::new(
                        "existing LAN media browse roots must be directories.",
                    ));
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(ConfigError::new(format!(
                        "failed to inspect LAN media browse root: {error}"
                    )));
                }
            }
            if protected_paths
                .iter()
                .any(|protected_path| paths_overlap(&normalized_path, protected_path))
                || normalized_roots
                    .iter()
                    .any(|existing_path| paths_overlap(&normalized_path, existing_path))
            {
                return Err(ConfigError::new(
                    "LAN media browse roots must not overlap each other, Cache:RootPath, or server state/credential paths.",
                ));
            }
            normalized_roots.push(normalized_path);
        }

        Ok(())
    }

    fn protected_media_paths(&self) -> Vec<PathBuf> {
        let mut paths = vec![
            self.normalized_root_path(),
            normalize_existing_path_prefix(&self.task_state_path),
            normalize_existing_path_prefix(&self.bbdown_archive_path()),
        ];
        if let Some(path) = self.bbdown_credential_path.as_deref() {
            paths.push(normalize_existing_path_prefix(path));
        }
        paths
    }

    pub fn normalized_for_runtime(mut self) -> Self {
        self.root_path = self.normalized_root_path();
        self.read_only_media_dirs = normalize_media_paths_for_runtime(self.read_only_media_dirs);
        self.lan_media_browse_roots =
            normalize_media_paths_for_runtime(self.lan_media_browse_roots);
        if let Some(value) = self.public_media_base_uri.as_deref()
            && let Ok(url) = Url::parse(value)
        {
            self.public_media_base_uri = Some(url.to_string());
        }
        if self.bbdown_output_dir.is_some() {
            self.bbdown_output_dir = Some(self.bbdown_output_dir());
        }
        if let Some(path) = self.bbdown_credential_path.take() {
            self.bbdown_credential_path = Some(normalized_absolute_path(&path));
        }
        self
    }

    pub fn grpc_listen_addr(&self) -> Result<SocketAddr, ConfigError> {
        listen_addrs(&self.grpc_listen_url)?
            .into_iter()
            .next()
            .ok_or_else(|| ConfigError::new("listen URL produced no socket addresses"))
    }

    pub fn grpc_listen_addrs(&self) -> Result<Vec<SocketAddr>, ConfigError> {
        listen_addrs(&self.grpc_listen_url)
    }

    pub fn media_listen_addr(&self) -> Result<SocketAddr, ConfigError> {
        listen_addrs(&self.media_listen_url)?
            .into_iter()
            .next()
            .ok_or_else(|| ConfigError::new("listen URL produced no socket addresses"))
    }

    pub fn media_listen_addrs(&self) -> Result<Vec<SocketAddr>, ConfigError> {
        listen_addrs(&self.media_listen_url)
    }

    pub(crate) fn bilibili_login_base_uri(&self) -> Option<String> {
        let candidate = self
            .public_media_base_uri
            .as_deref()
            .unwrap_or(&self.media_listen_url);
        // Inspect the supplied path before Url parsing can normalize dot segments.
        validate_bilibili_login_base_path(candidate).ok()?;
        validate_public_media_base_uri(candidate).ok()?;
        let url = Url::parse(candidate).ok()?;
        if self.public_media_base_uri.is_none() && url.scheme() != "http" {
            return None;
        }
        match url.host()? {
            url::Host::Ipv4(address) if address.is_unspecified() => None,
            url::Host::Ipv6(address) if address.is_unspecified() => None,
            _ => {
                let base_uri = url.as_str().trim_end_matches('/');
                if base_uri
                    .len()
                    .saturating_add(BILIBILI_LOGIN_VERIFICATION_SUFFIX_BYTES)
                    > MAX_BILIBILI_LOGIN_URI_BYTES
                {
                    return None;
                }
                Some(base_uri.to_owned())
            }
        }
    }

    pub fn task_state_path(&self) -> PathBuf {
        self.task_state_path.clone()
    }

    pub fn task_retention_policy(&self) -> TaskRetentionPolicy {
        let max_terminal_tasks = (self.task_retention_max_terminal_tasks > 0)
            .then_some(self.task_retention_max_terminal_tasks);
        let max_terminal_task_age = (self.task_retention_terminal_age_days > 0).then(|| {
            Duration::from_secs(
                self.task_retention_terminal_age_days
                    .saturating_mul(SECONDS_PER_DAY),
            )
        });

        TaskRetentionPolicy::new(max_terminal_tasks, max_terminal_task_age)
    }

    pub fn normalized_root_path(&self) -> PathBuf {
        normalize_existing_path_prefix(&self.root_path)
    }

    pub fn bbdown_output_dir(&self) -> PathBuf {
        normalize_existing_path_prefix(&self.raw_bbdown_output_dir())
    }

    fn raw_bbdown_output_dir(&self) -> PathBuf {
        self.bbdown_output_dir
            .clone()
            .unwrap_or_else(|| self.root_path.join("Bilibili"))
    }

    pub fn bbdown_archive_path(&self) -> PathBuf {
        self.bbdown_archive_path.clone().unwrap_or_else(|| {
            self.task_state_path
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| default_app_base_path().join("cache-server-state"))
                .join("bbdown-archive.json")
        })
    }

    fn apply(&mut self, key: &str, value: String) -> Result<(), ConfigError> {
        match key {
            "Cache:ServerId" => self.server_id = value,
            "Cache:ServerName" => self.server_name = value,
            "Cache:RootPath" => self.root_path = PathBuf::from(value),
            "Cache:ReadOnlyMediaDir" => self.read_only_media_dirs.push(PathBuf::from(value)),
            "Cache:LanMediaBrowseRoot" => {
                self.lan_media_browse_roots.push(PathBuf::from(value));
            }
            "Cache:GrpcListenUrl" => self.grpc_listen_url = value,
            "Cache:MediaListenUrl" => self.media_listen_url = value,
            "Cache:LanListenInterface" => self.lan_listen_interface = Some(value),
            "Cache:PublicMediaBaseUri" => self.public_media_base_uri = Some(value),
            "Cache:BonjourEnabled" => self.bonjour_enabled = parse_bool(&value)?,
            "Cache:TaskStatePath" => self.task_state_path = PathBuf::from(value),
            "Cache:TaskRetentionMaxTerminalTasks" => {
                self.task_retention_max_terminal_tasks = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:TaskRetentionMaxTerminalTasks: {value}"
                    ))
                })?;
            }
            "Cache:TaskRetentionTerminalAgeDays" => {
                self.task_retention_terminal_age_days = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:TaskRetentionTerminalAgeDays: {value}"
                    ))
                })?;
            }
            "Cache:AllowedExtensions" => {
                let extensions: Vec<String> = value
                    .split(',')
                    .map(str::trim)
                    .filter(|extension| !extension.is_empty())
                    .map(ToOwned::to_owned)
                    .collect();
                self.allowed_extensions = extensions.clone();
                self.import_allowed_extensions = Some(extensions);
            }
            "Cache:AllowLibraryItemDelete" => self.allow_library_item_delete = parse_bool(&value)?,
            "Cache:AllowBilibiliLoginSessions" => {
                self.allow_bilibili_login_sessions = parse_bool(&value)?;
            }
            "Cache:HlsCacheMaxBytes" => {
                self.hls_cache_max_bytes = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:HlsCacheMaxBytes: {value}"
                    ))
                })?;
            }
            "Cache:HlsCacheHighWatermarkPercent" => {
                self.hls_cache_high_watermark_percent = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:HlsCacheHighWatermarkPercent: {value}"
                    ))
                })?;
            }
            "Cache:HlsCacheLowWatermarkPercent" => {
                self.hls_cache_low_watermark_percent = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:HlsCacheLowWatermarkPercent: {value}"
                    ))
                })?;
            }
            "Cache:HlsOriginRecoveryProbe" => {
                self.hls_origin_recovery_probe_enabled = parse_bool(&value)?;
            }
            "Cache:LanTranscodingEnabled" => self.lan_transcoding_enabled = parse_bool(&value)?,
            "Cache:LanTranscodingFfmpegPath" => {
                self.lan_transcoding_ffmpeg_path = PathBuf::from(value);
            }
            "Cache:LanTranscodingMaxConcurrentJobs" => {
                self.lan_transcoding_max_concurrent_jobs = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:LanTranscodingMaxConcurrentJobs: {value}"
                    ))
                })?;
            }
            "Cache:BilibiliWorkerEnabled" => self.bilibili_worker_enabled = parse_bool(&value)?,
            "Cache:BilibiliWorkerMaxConcurrentTasks" => {
                self.bilibili_worker_max_concurrent_tasks = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:BilibiliWorkerMaxConcurrentTasks: {value}"
                    ))
                })?;
            }
            "Cache:BBDownOutputDir" => self.bbdown_output_dir = Some(PathBuf::from(value)),
            "Cache:BBDownArchivePath" => self.bbdown_archive_path = Some(PathBuf::from(value)),
            "Cache:BBDownFfmpegPath" => self.bbdown_ffmpeg_path = PathBuf::from(value),
            "Cache:BBDownCredentialPath" => {
                self.bbdown_credential_path = Some(PathBuf::from(value));
            }
            "Cache:BBDownCredentialProfile" => {
                self.bbdown_credential_profile = Some(parse_bbdown_credential_profile(&value)?);
            }
            "Cache:BBDownCdnProbe" => self.bbdown_cdn_probe = parse_bool(&value)?,
            "Cache:BBDownCdnParallelism" => {
                self.bbdown_cdn_parallelism = value.parse().map_err(|_| {
                    ConfigError::new(format!(
                        "invalid integer for --Cache:BBDownCdnParallelism: {value}"
                    ))
                })?;
            }
            "Cache:BBDownRestrictedArea" => {
                self.bbdown_restricted_area = Some(parse_bbdown_restricted_area(&value)?);
            }
            "Cache:BBDownRestrictedAreaProxy" => {
                self.bbdown_restricted_area_proxies = parse_bbdown_restricted_proxy_list(&value)?;
            }
            "Cache:BBDownRestrictedApiProxy" => {
                self.bbdown_restricted_api_proxies = parse_bbdown_restricted_proxy_list(&value)?;
            }
            key if key.starts_with("Logging:") => {}
            _ => return Err(ConfigError::new(format!("unknown argument: --{key}"))),
        }

        Ok(())
    }
}

pub fn normalize_listen_host(url: &Url) -> String {
    let Some(host) = url.host_str() else {
        return "localhost".to_owned();
    };

    host.trim_start_matches('[')
        .trim_end_matches(']')
        .to_owned()
}

fn listen_addrs(listen_url: &str) -> Result<Vec<SocketAddr>, ConfigError> {
    let url = parse_http_url(listen_url)?;
    let port = url
        .port_or_known_default()
        .ok_or_else(|| ConfigError::new(format!("missing port in listen URL: {listen_url}")))?;
    let host = normalize_listen_host(&url);
    let ips = match host.as_str() {
        "localhost" => vec![
            IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V6(Ipv6Addr::LOCALHOST),
        ],
        "0.0.0.0" | "::" | "*" | "+" => vec![
            IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            IpAddr::V6(Ipv6Addr::UNSPECIFIED),
        ],
        _ => vec![host.parse().map_err(|_| {
            ConfigError::new(format!(
                "listen host must be localhost or an IP address: {host}"
            ))
        })?],
    };

    Ok(ips
        .into_iter()
        .map(|ip| SocketAddr::new(ip, port))
        .collect())
}

fn parse_http_url(value: &str) -> Result<Url, ConfigError> {
    let url = Url::parse(value)
        .map_err(|error| ConfigError::new(format!("invalid listen URL {value}: {error}")))?;
    if url.scheme() != "http" {
        return Err(ConfigError::new(
            "Only cleartext http listen URLs are supported in this slice.",
        ));
    }

    Ok(url)
}

fn validate_public_media_base_uri(value: &str) -> Result<(), ConfigError> {
    if value.len() > MAX_TASK_RESOURCE_BASE_URI_BYTES {
        return Err(ConfigError::new(format!(
            "Public media base URI cannot exceed {MAX_TASK_RESOURCE_BASE_URI_BYTES} bytes."
        )));
    }
    let url = Url::parse(value)
        .map_err(|_| ConfigError::new("Public media base URI must be a valid HTTP(S) URL."))?;
    if url.as_str().len() > MAX_TASK_RESOURCE_BASE_URI_BYTES {
        return Err(ConfigError::new(format!(
            "Canonical public media base URI cannot exceed {MAX_TASK_RESOURCE_BASE_URI_BYTES} bytes."
        )));
    }
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return Err(ConfigError::new(
            "Public media base URI must be an absolute HTTP(S) URL with a host.",
        ));
    }
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(ConfigError::new(
            "Public media base URI must not contain userinfo, a query, or a fragment.",
        ));
    }
    Ok(())
}

fn validate_lan_dhcp_config(
    interface: &str,
    grpc_url: &Url,
    media_url: &Url,
    public_media_base_uri: Option<&str>,
) -> Result<(), ConfigError> {
    if interface.is_empty()
        || interface.len() > 32
        || !interface
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-' | b'_'))
    {
        return Err(ConfigError::new(
            "LAN listen interface must be 1 to 32 ASCII letters, digits, dots, hyphens, or underscores.",
        ));
    }

    for (name, url) in [("gRPC", grpc_url), ("media", media_url)] {
        if url.host_str() != Some("localhost")
            || url.path() != "/"
            || url.username() != ""
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || url.port_or_known_default().is_none_or(|port| port == 0)
        {
            return Err(ConfigError::new(format!(
                "LAN DHCP {name} listen URL must be http://localhost with a nonzero effective port and no path, userinfo, query, or fragment.",
            )));
        }
    }

    let media_port = media_url
        .port_or_known_default()
        .expect("validated media port");
    let public_media_base_uri = public_media_base_uri.ok_or_else(|| {
        ConfigError::new("LAN DHCP mode requires an explicit PublicMediaBaseUri.")
    })?;
    let public_url = Url::parse(public_media_base_uri)
        .map_err(|_| ConfigError::new("LAN DHCP PublicMediaBaseUri must be a valid HTTP URL."))?;
    let host = public_url.host_str().unwrap_or_default();
    let valid_local_host = host.len() <= 253
        && host.strip_suffix(".local").is_some_and(|hostname| {
            hostname.split('.').all(|label| {
                (1..=63).contains(&label.len())
                    && !label.starts_with('-')
                    && !label.ends_with('-')
                    && label
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
            })
        });
    if public_url.scheme() != "http"
        || !valid_local_host
        || public_url.port_or_known_default() != Some(media_port)
        || public_url.path() != "/"
        || !public_url.username().is_empty()
        || public_url.password().is_some()
        || public_url.query().is_some()
        || public_url.fragment().is_some()
    {
        return Err(ConfigError::new(
            "LAN DHCP PublicMediaBaseUri must be http://<hostname>.local with the media port and no path, userinfo, query, or fragment.",
        ));
    }
    Ok(())
}

pub(crate) fn validate_bilibili_login_base_path(value: &str) -> Result<(), ConfigError> {
    let invalid_path =
        || ConfigError::new("Public media base URI path is not compatible with Bilibili login.");
    if value.len() > MAX_BILIBILI_LOGIN_URI_BYTES
        || value.chars().any(is_foundation_control_character)
    {
        return Err(invalid_path());
    }

    let parser_uri = escape_for_http_uri_parser(value);
    let uri = parser_uri.parse::<Uri>().map_err(|_| invalid_path())?;
    let mut path = uri.path();
    if !path.is_empty() && !path.starts_with('/') {
        return Err(invalid_path());
    }
    if path.starts_with('/') {
        path = &path[1..];
    }
    if path.starts_with('/') {
        return Err(invalid_path());
    }
    if path.ends_with('/') {
        path = &path[..path.len() - 1];
    }
    if path.ends_with('/') || path.contains("//") {
        return Err(invalid_path());
    }
    if path.is_empty() {
        return Ok(());
    }
    if !path.split('/').all(is_client_safe_login_path_component) {
        return Err(invalid_path());
    }
    Ok(())
}

fn escape_for_http_uri_parser(value: &str) -> String {
    let mut escaped = String::with_capacity(value.len());
    for character in value.chars() {
        if is_uri_ascii_character(character) {
            escaped.push(character);
        } else {
            let mut buffer = [0; 4];
            escaped.push_str(urlencoding::encode(character.encode_utf8(&mut buffer)).as_ref());
        }
    }
    escaped
}

fn is_uri_ascii_character(character: char) -> bool {
    character.is_ascii_alphanumeric()
        || matches!(
            character,
            '-' | '.'
                | '_'
                | '~'
                | ':'
                | '/'
                | '?'
                | '#'
                | '['
                | ']'
                | '@'
                | '!'
                | '$'
                | '&'
                | '\''
                | '('
                | ')'
                | '*'
                | '+'
                | ','
                | ';'
                | '='
                | '%'
        )
}

fn is_client_safe_login_path_component(component: &str) -> bool {
    let mut current = component.to_owned();
    for _ in 0..9 {
        if !has_well_formed_percent_encoding(&current) {
            return false;
        }
        let Ok(decoded) = urlencoding::decode(&current) else {
            return false;
        };
        let decoded = decoded.as_ref();
        if decoded == "."
            || decoded == ".."
            || decoded.contains('/')
            || decoded.contains('\\')
            || decoded.chars().any(is_foundation_control_character)
        {
            return false;
        }
        if decoded == current {
            return true;
        }
        current = decoded.to_owned();
    }
    false
}

fn has_well_formed_percent_encoding(value: &str) -> bool {
    let bytes = value.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] != b'%' {
            index += 1;
            continue;
        }
        if index + 2 >= bytes.len()
            || !bytes[index + 1].is_ascii_hexdigit()
            || !bytes[index + 2].is_ascii_hexdigit()
        {
            return false;
        }
        index += 3;
    }
    true
}

fn is_foundation_control_character(character: char) -> bool {
    matches!(
        CodePointMapData::<GeneralCategory>::new().get(character),
        GeneralCategory::Control | GeneralCategory::Format
    )
}

fn parse_bool(value: &str) -> Result<bool, ConfigError> {
    match value.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "y" | "on" => Ok(true),
        "false" | "0" | "no" | "n" | "off" => Ok(false),
        _ => Err(ConfigError::new(format!("invalid boolean value: {value}"))),
    }
}

fn parse_bbdown_credential_profile(value: &str) -> Result<String, ConfigError> {
    let selection = CredentialProfileSelection::named(value).map_err(|error| {
        ConfigError::new(format!(
            "invalid BBDown credential profile `{value}`: {error}"
        ))
    })?;
    selection
        .profile_name()
        .map(ToOwned::to_owned)
        .ok_or_else(|| ConfigError::new("BBDown credential profile must be a named profile."))
}

fn parse_bbdown_restricted_area(value: &str) -> Result<BbdownRestrictedArea, ConfigError> {
    match value.trim().to_ascii_lowercase().as_str() {
        "cn" => Ok(BbdownRestrictedArea::Cn),
        "th" => Ok(BbdownRestrictedArea::Th),
        "hk" => Ok(BbdownRestrictedArea::Hk),
        "tw" => Ok(BbdownRestrictedArea::Tw),
        other => Err(ConfigError::new(format!(
            "unsupported BBDown restricted area `{other}`; expected cn, th, hk, or tw"
        ))),
    }
}

fn parse_bbdown_restricted_proxy_list(
    value: &str,
) -> Result<Vec<BbdownRestrictedProxy>, ConfigError> {
    value
        .split(',')
        .map(str::trim)
        .filter(|spec| !spec.is_empty())
        .map(parse_bbdown_restricted_proxy)
        .collect()
}

fn parse_bbdown_restricted_proxy(spec: &str) -> Result<BbdownRestrictedProxy, ConfigError> {
    let (area, base_url) = if let Some((area, base_url)) = parse_area_prefixed_proxy(spec)? {
        (Some(parse_bbdown_restricted_area(area)?), base_url.trim())
    } else {
        (None, spec)
    };
    if base_url.is_empty() {
        return Err(ConfigError::new(
            "BBDown restricted-area proxy URL cannot be empty",
        ));
    }
    let parsed = Url::parse(base_url).map_err(|error| {
        ConfigError::new(format!(
            "failed to parse BBDown restricted-area proxy URL `{}`: {error}",
            redact_config_url_for_error(base_url)
        ))
    })?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(ConfigError::new(format!(
            "BBDown restricted-area proxy URL `{}` must use http or https",
            redact_config_url_for_error(base_url)
        )));
    }

    Ok(BbdownRestrictedProxy {
        area,
        base_url: base_url.to_owned(),
    })
}

fn parse_area_prefixed_proxy(spec: &str) -> Result<Option<(&str, &str)>, ConfigError> {
    if starts_with_url_scheme(spec) {
        return Ok(None);
    }
    let Some((area, base_url)) = spec.split_once('=') else {
        return Ok(None);
    };
    match area.trim().to_ascii_lowercase().as_str() {
        "cn" | "th" | "hk" | "tw" => Ok(Some((area, base_url))),
        other => Err(ConfigError::new(format!(
            "unsupported BBDown restricted area `{other}`; expected cn, th, hk, or tw"
        ))),
    }
}

fn starts_with_url_scheme(value: &str) -> bool {
    let Some(scheme_end) = value.find("://") else {
        return false;
    };
    let scheme = &value[..scheme_end];
    scheme
        .as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphabetic)
        && scheme
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'-' | b'.'))
}

fn redact_config_url_for_error(raw: &str) -> String {
    Url::parse(raw).map_or_else(
        |_| "<redacted restricted-area proxy URL>".to_owned(),
        |mut url| {
            let _ = url.set_username("");
            let _ = url.set_password(None);
            url.set_path("");
            url.set_query(None);
            url.set_fragment(None);
            url.to_string()
        },
    )
}

fn validate_bbdown_credential_path(
    path: &Path,
    selected_profile: Option<&str>,
) -> Result<(), ConfigError> {
    let profiles = CredentialStore::new(path.to_path_buf())
        .load_profiles()
        .map_err(|error| {
            ConfigError::new(format!(
                "failed to load BBDown credential file {}: {error}",
                path.display()
            ))
        })?;
    if let Some(profile) = selected_profile {
        let profile_exists = profiles.profile_names().any(|name| name == profile);
        if !profile_exists {
            return Err(ConfigError::new(format!(
                "configured BBDown credential profile `{profile}` does not exist in {}",
                path.display()
            )));
        }
    }

    Ok(())
}

fn normalized_absolute_path(path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(path)
    };
    let mut normalized = PathBuf::new();
    for component in absolute.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                normalized.pop();
            }
            _ => normalized.push(component.as_os_str()),
        }
    }
    normalized
}

fn normalize_existing_path_prefix(path: &Path) -> PathBuf {
    let absolute = normalized_absolute_path(path);
    let mut existing_prefix = absolute.clone();
    let mut missing_components = Vec::new();

    while !existing_prefix.exists() {
        let Some(file_name) = existing_prefix.file_name().map(ToOwned::to_owned) else {
            break;
        };
        missing_components.push(file_name);
        if !existing_prefix.pop() {
            break;
        }
    }

    let mut normalized = existing_prefix
        .canonicalize()
        .unwrap_or_else(|_| existing_prefix.clone());
    for component in missing_components.iter().rev() {
        normalized.push(component);
    }

    normalized
}

fn normalize_media_paths_for_runtime(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    paths
        .into_iter()
        .map(|path| {
            if path.is_absolute() && !path_contains_parent_component(&path) {
                normalize_existing_path_prefix(&path)
            } else {
                path
            }
        })
        .collect()
}

pub(crate) fn paths_overlap(left: &Path, right: &Path) -> bool {
    path_starts_with(left, right) || path_starts_with(right, left)
}

fn path_starts_with(path: &Path, prefix: &Path) -> bool {
    if path.starts_with(prefix) {
        return true;
    }

    #[cfg(target_os = "macos")]
    {
        let mut path_components = path.components();
        prefix.components().all(|prefix_component| {
            path_components.next().is_some_and(|path_component| {
                components_equal_case_insensitively(path_component, prefix_component)
            })
        })
    }

    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

#[cfg(target_os = "macos")]
fn components_equal_case_insensitively(left: Component<'_>, right: Component<'_>) -> bool {
    match (left, right) {
        (Component::Normal(left), Component::Normal(right)) => left
            .as_encoded_bytes()
            .eq_ignore_ascii_case(right.as_encoded_bytes()),
        _ => left == right,
    }
}

fn path_contains_parent_component(path: &Path) -> bool {
    path.components()
        .any(|component| matches!(component, Component::ParentDir))
}

fn bbdown_output_dir_uses_reserved_namespace(root_path: &Path, output_dir: &Path) -> bool {
    output_dir
        .strip_prefix(root_path)
        .ok()
        .and_then(|relative_path| relative_path.components().next())
        .is_some_and(|component| {
            matches!(
                component,
                Component::Normal(name)
                    if name
                        .to_str()
                        .is_some_and(|name| name.eq_ignore_ascii_case(RESERVED_CACHE_NAMESPACE))
            )
        })
}

fn bbdown_output_dir_contains_link(
    root_path: &Path,
    output_dir: &Path,
) -> Result<bool, ConfigError> {
    let root_path = normalized_absolute_path(root_path);
    let output_dir = normalized_absolute_path(output_dir);
    if !output_dir.starts_with(&root_path) {
        return Ok(true);
    }

    if is_existing_link(&root_path)? {
        return Ok(true);
    }

    let Some(relative_output_dir) = output_dir.strip_prefix(&root_path).ok() else {
        return Ok(true);
    };
    let mut current_path = root_path;
    for component in relative_output_dir.components() {
        current_path.push(component.as_os_str());
        if is_existing_link(&current_path)? {
            return Ok(true);
        }
    }

    Ok(false)
}

fn is_existing_link(path: &Path) -> Result<bool, ConfigError> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => Ok(metadata.file_type().is_symlink()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(ConfigError::new(format!(
            "failed to inspect BBDown output directory component {}: {error}",
            path.display()
        ))),
    }
}

fn default_app_base_path() -> PathBuf {
    env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."))
}

#[derive(Debug)]
pub struct ConfigError {
    message: String,
}

impl ConfigError {
    pub(crate) fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl std::fmt::Display for ConfigError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.message.fmt(formatter)
    }
}

impl std::error::Error for ConfigError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_listener_defaults_to_38686_and_accepts_explicit_8080() {
        let defaults = CacheServerOptions::default();
        assert_eq!("http://localhost:50051", defaults.grpc_listen_url);
        assert_eq!("http://localhost:38686", defaults.media_listen_url);
        assert_eq!(None, defaults.lan_listen_interface);

        let legacy_override = CacheServerOptions::from_args([
            "--Cache:MediaListenUrl".to_owned(),
            "http://localhost:8080".to_owned(),
        ])
        .expect("explicit legacy media port should parse");
        legacy_override
            .validate()
            .expect("explicit legacy media port remains supported");
        assert_eq!("http://localhost:8080", legacy_override.media_listen_url);
    }

    #[test]
    fn parses_lan_listen_interface_option() {
        let options = CacheServerOptions::from_args([
            "--Cache:LanListenInterface".to_owned(),
            "en0".to_owned(),
            "--Cache:PublicMediaBaseUri".to_owned(),
            "http://media-host.local:38686".to_owned(),
        ])
        .expect("LAN interface option should parse");

        assert_eq!(Some("en0".to_owned()), options.lan_listen_interface);
    }

    #[test]
    fn lan_dhcp_config_requires_valid_interface_and_matching_local_media_uri() {
        let valid = CacheServerOptions {
            lan_listen_interface: Some("en0.1_test-2".to_owned()),
            public_media_base_uri: Some("http://media-host.local:38686".to_owned()),
            ..CacheServerOptions::default()
        };
        valid.validate().expect("valid LAN DHCP config should pass");

        let invalid_interfaces = [
            "",
            "en 0",
            "en0/1",
            "éthernet",
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        ];
        for interface in invalid_interfaces {
            let options = CacheServerOptions {
                lan_listen_interface: Some(interface.to_owned()),
                public_media_base_uri: Some("http://media-host.local:38686".to_owned()),
                ..CacheServerOptions::default()
            };
            assert!(
                options.validate().is_err(),
                "accepted interface {interface:?}"
            );
        }
    }

    #[test]
    fn lan_dhcp_config_rejects_missing_or_invalid_public_media_uri() {
        let invalid_uris = [
            None,
            Some("http://media-host.example:38686"),
            Some("http://192.168.1.2:38686"),
            Some("http://*.local:38686"),
            Some("http://.local:38686"),
            Some("http://media..local:38686"),
            Some("http://-media.local:38686"),
            Some("http://media_.local:38686"),
            Some("http://media-host.local:38687"),
            Some("http://media-host.local:0"),
            Some("http://media-host.local"),
            Some("https://media-host.local:38686"),
            Some("http://user@media-host.local:38686"),
            Some("http://media-host.local:38686/prefix"),
            Some("http://media-host.local:38686/?query=1"),
            Some("http://media-host.local:38686/#fragment"),
        ];
        for uri in invalid_uris {
            let options = CacheServerOptions {
                lan_listen_interface: Some("en0".to_owned()),
                public_media_base_uri: uri.map(str::to_owned),
                ..CacheServerOptions::default()
            };
            assert!(options.validate().is_err(), "accepted public URI {uri:?}");
        }
    }

    #[test]
    fn lan_dhcp_config_requires_localhost_root_listeners_with_nonzero_ports() {
        let invalid_listeners = [
            ("http://127.0.0.1:50051", "http://localhost:38686"),
            ("http://localhost:0", "http://localhost:38686"),
            ("http://localhost:50051/path", "http://localhost:38686"),
            ("http://localhost:50051", "http://localhost:0"),
            ("http://localhost:50051", "http://localhost:38686/path"),
        ];
        for (grpc_listen_url, media_listen_url) in invalid_listeners {
            let options = CacheServerOptions {
                lan_listen_interface: Some("en0".to_owned()),
                grpc_listen_url: grpc_listen_url.to_owned(),
                media_listen_url: media_listen_url.to_owned(),
                public_media_base_uri: Some("http://media-host.local:38686".to_owned()),
                ..CacheServerOptions::default()
            };
            assert!(
                options.validate().is_err(),
                "accepted listeners {grpc_listen_url}, {media_listen_url}"
            );
        }
    }

    #[test]
    fn lan_dhcp_config_accepts_http_default_port_for_media_listener() {
        let options = CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            media_listen_url: "http://localhost".to_owned(),
            public_media_base_uri: Some("http://media-host.local:80".to_owned()),
            ..CacheServerOptions::default()
        };
        options
            .validate()
            .expect("implicit media port 80 should match explicit public port 80");
    }

    #[test]
    fn lan_dhcp_config_accepts_explicit_http_default_media_port() {
        let options = CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            media_listen_url: "http://localhost:80".to_owned(),
            public_media_base_uri: Some("http://media-host.local".to_owned()),
            ..CacheServerOptions::default()
        };
        options
            .validate()
            .expect("explicit media port 80 should match implicit public port 80");
    }

    #[test]
    fn lan_dhcp_config_accepts_http_default_port_for_grpc_listener() {
        let options = CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            grpc_listen_url: "http://localhost:80".to_owned(),
            media_listen_url: "http://localhost:38686".to_owned(),
            public_media_base_uri: Some("http://media-host.local:38686".to_owned()),
            ..CacheServerOptions::default()
        };
        options
            .validate()
            .expect("explicit gRPC port 80 should remain distinct from the media port");
    }

    #[test]
    fn lan_dhcp_config_rejects_implicit_public_port_for_non_80_media_and_duplicate_effective_ports()
    {
        let non_80_media = CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            public_media_base_uri: Some("http://media-host.local".to_owned()),
            ..CacheServerOptions::default()
        };
        assert!(
            non_80_media.validate().is_err(),
            "implicit public port 80 must not match media port 38686"
        );

        let duplicate_ports = CacheServerOptions {
            lan_listen_interface: Some("en0".to_owned()),
            grpc_listen_url: "http://localhost".to_owned(),
            media_listen_url: "http://localhost:80".to_owned(),
            public_media_base_uri: Some("http://media-host.local".to_owned()),
            ..CacheServerOptions::default()
        };
        assert!(
            duplicate_ports.validate().is_err(),
            "implicit and explicit port 80 must count as duplicate listener ports"
        );
    }

    #[test]
    fn static_mode_preserves_explicit_bind_hosts_and_legacy_media_urls() {
        let options = CacheServerOptions {
            grpc_listen_url: "http://127.0.0.1:50051".to_owned(),
            media_listen_url: "http://0.0.0.0:8080".to_owned(),
            ..CacheServerOptions::default()
        };
        options
            .validate()
            .expect("static mode should preserve legacy URL behavior");
    }

    #[test]
    fn parses_existing_cache_server_style_args() {
        let options = CacheServerOptions::from_args([
            "--Cache:GrpcListenUrl".to_owned(),
            "http://127.0.0.1:51000".to_owned(),
            "--Cache:MediaListenUrl".to_owned(),
            "http://127.0.0.1:51001".to_owned(),
            "--Cache:RootPath".to_owned(),
            "/tmp/cache".to_owned(),
            "--Cache:TaskStatePath".to_owned(),
            "/tmp/cache-state/tasks.json".to_owned(),
            "--Cache:ServerName".to_owned(),
            "Test Cache".to_owned(),
            "--Cache:AllowLibraryItemDelete".to_owned(),
            "true".to_owned(),
        ])
        .expect("options should parse");

        assert_eq!("Test Cache", options.server_name);
        assert!(options.allow_library_item_delete);
        assert!(options.bonjour_enabled);
        assert_eq!(PathBuf::from("/tmp/cache"), options.root_path);
        assert_eq!(
            PathBuf::from("/tmp/cache-state/tasks.json"),
            options.task_state_path
        );
        assert_eq!(
            "127.0.0.1:51000".parse::<SocketAddr>().unwrap(),
            options.grpc_listen_addr().unwrap()
        );
    }

    #[test]
    fn read_only_media_dirs_are_repeatable_and_preserve_commas() {
        let temp = tempfile::tempdir().unwrap();
        let root_path = temp.path().join("cache");
        let task_state_path = temp.path().join("state/tasks.json");
        let first = temp.path().join("media-one");
        let second = temp.path().join("media,two");
        let options = CacheServerOptions::from_args([
            "--Cache:RootPath".to_owned(),
            root_path.display().to_string(),
            "--Cache:TaskStatePath".to_owned(),
            task_state_path.display().to_string(),
            "--Cache:ReadOnlyMediaDir".to_owned(),
            first.display().to_string(),
            "--Cache:ReadOnlyMediaDir".to_owned(),
            second.display().to_string(),
        ])
        .expect("separate media directory arguments should parse");

        assert!(
            CacheServerOptions::default()
                .read_only_media_dirs
                .is_empty()
        );
        assert!(
            CacheServerOptions::default()
                .lan_media_browse_roots
                .is_empty()
        );
        assert_eq!(vec![first, second], options.read_only_media_dirs);
    }

    #[test]
    fn lan_media_browse_roots_are_repeatable_and_keep_the_configured_paths() {
        let temp = tempfile::tempdir().unwrap();
        let first = temp.path().join("browse-one");
        let second = temp.path().join("browse,two");
        fs::create_dir_all(&first).unwrap();
        fs::create_dir_all(&second).unwrap();
        let options = CacheServerOptions::from_args([
            "--Cache:RootPath".to_owned(),
            temp.path().join("cache").display().to_string(),
            "--Cache:TaskStatePath".to_owned(),
            temp.path().join("state/tasks.json").display().to_string(),
            "--Cache:LanMediaBrowseRoot".to_owned(),
            first.display().to_string(),
            "--Cache:LanMediaBrowseRoot".to_owned(),
            second.display().to_string(),
        ])
        .expect("separate LAN media browse arguments should parse");

        assert_eq!(vec![first, second], options.lan_media_browse_roots);
    }

    #[test]
    fn read_only_media_dirs_require_absolute_paths_without_parent_components() {
        let temp = tempfile::tempdir().unwrap();
        for path in [
            PathBuf::from("relative/media"),
            temp.path().join("media/../other"),
        ] {
            let options = CacheServerOptions {
                bilibili_worker_enabled: false,
                read_only_media_dirs: vec![path],
                ..CacheServerOptions::default()
            };

            assert!(options.validate().is_err());
        }
    }

    #[test]
    fn missing_read_only_media_dirs_keep_their_missing_suffix_after_normalization() {
        let temp = tempfile::tempdir().unwrap();
        let existing_parent = temp.path().join("existing");
        fs::create_dir_all(&existing_parent).unwrap();
        let missing_dir = existing_parent.join("not-created/library");
        let options = CacheServerOptions {
            bilibili_worker_enabled: false,
            read_only_media_dirs: vec![missing_dir.clone()],
            ..CacheServerOptions::default()
        }
        .normalized_for_runtime();

        assert!(!missing_dir.exists());
        assert_eq!(
            vec![normalize_existing_path_prefix(&missing_dir)],
            options.read_only_media_dirs
        );
    }

    #[test]
    fn rejects_overlapping_read_only_media_dirs() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("cache");
        let media = temp.path().join("media");
        let options = CacheServerOptions {
            bilibili_worker_enabled: false,
            root_path: root,
            read_only_media_dirs: vec![media.clone(), media.join("nested")],
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn lan_media_browse_roots_allow_missing_but_reject_non_directories() {
        let temp = tempfile::tempdir().unwrap();
        let file_path = temp.path().join("not-a-directory");
        fs::write(&file_path, b"").unwrap();
        let missing_path = temp.path().join("not-mounted/library");
        let missing_options = CacheServerOptions {
            bilibili_worker_enabled: false,
            root_path: temp.path().join("cache"),
            task_state_path: temp.path().join("state/tasks.json"),
            lan_media_browse_roots: vec![missing_path.clone()],
            ..CacheServerOptions::default()
        };
        missing_options
            .validate()
            .expect("a temporarily missing mount must not block startup");
        assert!(!missing_path.exists());

        let relative_options = CacheServerOptions {
            bilibili_worker_enabled: false,
            lan_media_browse_roots: vec![PathBuf::from("relative/browse")],
            ..CacheServerOptions::default()
        };
        assert!(relative_options.validate().is_err());

        let file_options = CacheServerOptions {
            bilibili_worker_enabled: false,
            lan_media_browse_roots: vec![file_path],
            ..CacheServerOptions::default()
        };
        let error = file_options
            .validate()
            .expect_err("an existing file cannot be used as a browse root");
        assert!(
            error
                .to_string()
                .contains("existing LAN media browse roots must be directories")
        );
    }

    #[test]
    fn rejects_overlapping_lan_media_browse_roots_and_enforces_the_limit() {
        let temp = tempfile::tempdir().unwrap();
        let parent = temp.path().join("browse");
        let child = parent.join("nested");
        fs::create_dir_all(&child).unwrap();
        for roots in [vec![parent.clone(), parent.clone()], vec![parent, child]] {
            let overlapping = CacheServerOptions {
                bilibili_worker_enabled: false,
                lan_media_browse_roots: roots,
                ..CacheServerOptions::default()
            };
            let error = overlapping
                .validate()
                .expect_err("duplicate or nested browse roots should be rejected");
            assert!(error.to_string().contains("LAN media browse roots"));
        }

        let too_many = CacheServerOptions {
            bilibili_worker_enabled: false,
            lan_media_browse_roots: (0..=MAX_LAN_MEDIA_BROWSE_ROOTS)
                .map(|index| temp.path().join(format!("root-{index}")))
                .collect(),
            ..CacheServerOptions::default()
        };
        let error = too_many
            .validate()
            .expect_err("browse root count should be bounded");
        assert!(error.to_string().contains("must not exceed"));
    }

    #[cfg(unix)]
    #[test]
    fn rejects_lan_media_browse_aliases_of_nested_roots() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let real_root = temp.path().join("media");
        fs::create_dir_all(real_root.join("nested")).unwrap();
        let alias = temp.path().join("media-alias");
        symlink(&real_root, &alias).unwrap();
        let options = CacheServerOptions {
            bilibili_worker_enabled: false,
            lan_media_browse_roots: vec![real_root, alias.join("nested")],
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn lan_media_browse_roots_may_cover_pinned_read_only_media_dirs() {
        let temp = tempfile::tempdir().unwrap();
        let browse_root = temp.path().join("media");
        let pinned_root = browse_root.join("pinned");
        fs::create_dir_all(&pinned_root).unwrap();
        let options = CacheServerOptions {
            bilibili_worker_enabled: false,
            root_path: temp.path().join("cache"),
            task_state_path: temp.path().join("state/tasks.json"),
            lan_media_browse_roots: vec![browse_root],
            read_only_media_dirs: vec![pinned_root],
            ..CacheServerOptions::default()
        };

        options
            .validate()
            .expect("pinned media beneath an authorized browse base is not a conflict");
    }

    #[test]
    fn rejects_lan_media_browse_roots_over_protected_paths() {
        let temp = tempfile::tempdir().unwrap();
        let cache = temp.path().join("cache");
        let cache_child = cache.join("browse");
        fs::create_dir_all(&cache_child).unwrap();
        let state_dir = temp.path().join("state");
        fs::create_dir_all(&state_dir).unwrap();
        let credentials_dir = temp.path().join("credentials");
        fs::create_dir_all(&credentials_dir).unwrap();
        let credential_path = credentials_dir.join("credentials.json");
        assert!(!credential_path.exists());
        let cases = [
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: cache.clone(),
                lan_media_browse_roots: vec![cache_child],
                ..CacheServerOptions::default()
            },
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: cache,
                task_state_path: state_dir.join("tasks.json"),
                lan_media_browse_roots: vec![state_dir],
                ..CacheServerOptions::default()
            },
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: temp.path().join("cache"),
                bbdown_credential_path: Some(credential_path),
                lan_media_browse_roots: vec![credentials_dir],
                ..CacheServerOptions::default()
            },
        ];

        for options in cases {
            let error = options
                .validate()
                .expect_err("browse roots must not expose writable or sensitive paths");
            assert!(error.to_string().contains("LAN media browse roots"));
        }
    }

    #[test]
    fn rejects_writable_cache_overlap_in_both_directions() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().join("library");
        for (root_path, read_only_media_dir) in [
            (base.join("cache"), base.clone()),
            (base.clone(), base.join("media")),
        ] {
            let options = CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path,
                read_only_media_dirs: vec![read_only_media_dir],
                ..CacheServerOptions::default()
            };

            assert!(options.validate().is_err());
        }
    }

    #[cfg(unix)]
    #[test]
    fn rejects_writable_cache_overlap_through_canonical_aliases() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let real_cache = temp.path().join("cache");
        fs::create_dir_all(&real_cache).unwrap();
        let cache_alias = temp.path().join("cache-alias");
        symlink(&real_cache, &cache_alias).unwrap();

        for (root_path, read_only_media_dir) in [
            (real_cache.join("nested-cache"), cache_alias.clone()),
            (real_cache.clone(), cache_alias.join("nested-media")),
        ] {
            let options = CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path,
                read_only_media_dirs: vec![read_only_media_dir],
                ..CacheServerOptions::default()
            };

            assert!(options.validate().is_err());
        }
    }

    #[test]
    fn rejects_read_only_media_dirs_over_server_state_and_credentials() {
        let temp = tempfile::tempdir().unwrap();
        let cache = temp.path().join("cache");
        let task_state_dir = temp.path().join("task-state");
        let archive_dir = temp.path().join("archive-state");
        let credentials_dir = temp.path().join("credentials");
        let credential_path = credentials_dir.join("credentials.json");
        assert!(!credential_path.exists());

        let cases = [
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: cache.clone(),
                task_state_path: task_state_dir.join("tasks.json"),
                read_only_media_dirs: vec![task_state_dir],
                ..CacheServerOptions::default()
            },
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: cache.clone(),
                bbdown_archive_path: Some(archive_dir.join("bbdown-archive.json")),
                read_only_media_dirs: vec![archive_dir],
                ..CacheServerOptions::default()
            },
            CacheServerOptions {
                bilibili_worker_enabled: false,
                root_path: cache,
                bbdown_credential_path: Some(credential_path),
                read_only_media_dirs: vec![credentials_dir],
                ..CacheServerOptions::default()
            },
        ];

        for options in cases {
            let error = options
                .validate()
                .expect_err("read-only media paths must not expose server state or credentials");
            assert!(error.to_string().contains("read-only media directories"));
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn read_only_media_overlap_check_ignores_ascii_case_on_macos() {
        assert!(paths_overlap(
            Path::new("/Volumes/Media/Movies"),
            Path::new("/volumes/media")
        ));
    }

    #[test]
    fn bbdown_cdn_options_default_to_probe_off_and_parallelism_two() {
        let options = CacheServerOptions::default();

        assert!(!options.bbdown_cdn_probe);
        assert_eq!(2, options.bbdown_cdn_parallelism);
    }

    #[test]
    fn hls_origin_recovery_probe_option_defaults_off_and_parses_boolean_values() {
        assert!(!CacheServerOptions::default().hls_origin_recovery_probe_enabled);

        for (value, expected) in [("false", false), ("true", true)] {
            let options = CacheServerOptions::from_args([
                "--Cache:HlsOriginRecoveryProbe".to_owned(),
                value.to_owned(),
            ])
            .expect("boolean option should parse");
            assert_eq!(expected, options.hls_origin_recovery_probe_enabled);
        }

        assert!(
            CacheServerOptions::from_args([
                "--Cache:HlsOriginRecoveryProbe".to_owned(),
                "maybe".to_owned(),
            ])
            .is_err()
        );
    }

    #[test]
    fn parses_and_validates_bbdown_cdn_options() {
        let options = CacheServerOptions::from_args([
            "--Cache:BBDownCdnProbe".to_owned(),
            "true".to_owned(),
            "--Cache:BBDownCdnParallelism".to_owned(),
            "8".to_owned(),
        ])
        .expect("valid CDN options should parse");

        assert!(options.bbdown_cdn_probe);
        assert_eq!(8, options.bbdown_cdn_parallelism);
        for parallelism in [0, 9] {
            let options = CacheServerOptions {
                bbdown_cdn_parallelism: parallelism,
                ..CacheServerOptions::default()
            };
            assert!(options.validate().is_err());
        }
    }

    #[test]
    fn accepts_public_media_base_uri_with_a_path_prefix() {
        let options = CacheServerOptions {
            public_media_base_uri: Some("https://atri.ink/cache".to_owned()),
            ..CacheServerOptions::default()
        };

        options.validate().expect("public base URI should be valid");
    }

    #[test]
    fn login_origin_uses_server_configuration_and_preserves_proxy_prefix() {
        let options = CacheServerOptions {
            media_listen_url: "http://0.0.0.0:8080".to_owned(),
            public_media_base_uri: Some("https://ATRI.ink/cache/".to_owned()),
            ..CacheServerOptions::default()
        };

        assert_eq!(
            Some("https://atri.ink/cache".to_owned()),
            options.bilibili_login_base_uri()
        );
    }

    #[test]
    fn login_origin_accepts_safe_encoded_space_unicode_and_embedded_dots() {
        for (uri, expected) in [
            (
                "https://cache.example.test/cache%20folder",
                "https://cache.example.test/cache%20folder",
            ),
            (
                "https://cache.example.test/缓存 folder",
                "https://cache.example.test/%E7%BC%93%E5%AD%98%20folder",
            ),
            (
                "https://cache.example.test/%E7%BC%93%E5%AD%98",
                "https://cache.example.test/%E7%BC%93%E5%AD%98",
            ),
            (
                "https://cache.example.test/cache..metadata",
                "https://cache.example.test/cache..metadata",
            ),
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(uri.to_owned()),
                ..CacheServerOptions::default()
            };
            assert_eq!(
                Some(expected.to_owned()),
                options.bilibili_login_base_uri(),
                "{uri}"
            );
        }

        let mut eight_decode_encoded_space = "%20".to_owned();
        for _ in 0..7 {
            eight_decode_encoded_space =
                urlencoding::encode(&eight_decode_encoded_space).into_owned();
        }
        let uri = format!("https://cache.example.test/cache{eight_decode_encoded_space}");
        let options = CacheServerOptions {
            public_media_base_uri: Some(uri.clone()),
            ..CacheServerOptions::default()
        };
        assert_eq!(Some(uri), options.bilibili_login_base_uri());
    }

    #[test]
    fn login_path_components_require_stabilization_within_nine_passes() {
        for (component, encoded) in [
            ("cache folder", "cache%20folder"),
            ("cache..metadata", "%63ache..metadata"),
            ("缓存", "%E7%BC%93%E5%AD%98"),
        ] {
            let mut encoded = encoded.to_owned();
            for _ in 0..7 {
                encoded = urlencoding::encode(&encoded).into_owned();
            }
            assert!(
                is_client_safe_login_path_component(&encoded),
                "8 transformations should leave one pass to stabilize: {component}"
            );

            encoded = urlencoding::encode(&encoded).into_owned();
            assert!(
                !is_client_safe_login_path_component(&encoded),
                "9 transformations leave no pass to stabilize: {component}"
            );

            encoded = urlencoding::encode(&encoded).into_owned();
            assert!(
                !is_client_safe_login_path_component(&encoded),
                "10 transformations leave no pass to stabilize: {component}"
            );
        }
    }

    #[test]
    fn login_origin_rejects_paths_the_client_cannot_consume() {
        let mut nine_decode_encoded_dot = "%2e".to_owned();
        for _ in 0..8 {
            nine_decode_encoded_dot = urlencoding::encode(&nine_decode_encoded_dot).into_owned();
        }
        let nine_decode_dot_uri =
            format!("https://cache.example.test/{nine_decode_encoded_dot}/private");
        let mut nine_decode_encoded_percent = "%".to_owned();
        for _ in 0..9 {
            nine_decode_encoded_percent =
                urlencoding::encode(&nine_decode_encoded_percent).into_owned();
        }
        let nine_decode_percent_uri =
            format!("https://cache.example.test/{nine_decode_encoded_percent}");
        for uri in [
            "https://cache.example.test/cache%2Fprivate",
            "https://cache.example.test/cache%5cprivate",
            "https://cache.example.test/%2e/private",
            "https://cache.example.test/cache/%2e%2e/private",
            "https://cache.example.test/%252Fprivate",
            "https://cache.example.test/cache/%252e%252e/private",
            "https://cache.example.test/cache//private",
            "https://cache.example.test/cache%2/private",
            "https://cache.example.test/cache%GG/private",
            "https://cache.example.test/cache%01/private",
            "https://cache.example.test/cache%E2%80%8E/private",
            nine_decode_dot_uri.as_str(),
            nine_decode_percent_uri.as_str(),
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(uri.to_owned()),
                ..CacheServerOptions::default()
            };
            assert_eq!(None, options.bilibili_login_base_uri(), "{uri}");
        }

        let raw_control = CacheServerOptions {
            public_media_base_uri: Some("https://cache.example.test/cache\u{200e}".to_owned()),
            ..CacheServerOptions::default()
        };
        assert_eq!(None, raw_control.bilibili_login_base_uri());
        let raw_cc = CacheServerOptions {
            public_media_base_uri: Some("https://cache.example.test/cache\u{0001}".to_owned()),
            ..CacheServerOptions::default()
        };
        assert_eq!(None, raw_cc.bilibili_login_base_uri());
    }

    #[test]
    fn login_path_restrictions_do_not_change_generic_media_uri_validation() {
        for uri in [
            "https://cache.example.test/cache%2Fprivate",
            "https://cache.example.test/cache/%252e%252e/private",
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(uri.to_owned()),
                ..CacheServerOptions::default()
            };
            options
                .validate()
                .expect("login-specific path checks must not tighten generic media validation");
            let normalized = options.normalized_for_runtime();
            assert_eq!(Some(uri), normalized.public_media_base_uri.as_deref());
            assert_eq!(None, normalized.bilibili_login_base_uri());
        }
    }

    #[test]
    fn login_origin_checks_the_runtime_advertised_path_after_normalization() {
        for input in [
            "https://cache.example.test/cache/../safe",
            "https://cache.example.test/cache/%2e%2e/safe",
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(input.to_owned()),
                ..CacheServerOptions::default()
            };
            options
                .validate()
                .expect("generic media URI validation must retain its existing behavior");
            assert_eq!(None, options.bilibili_login_base_uri(), "{input}");

            let normalized = options.normalized_for_runtime();
            assert_eq!(
                Some("https://cache.example.test/safe"),
                normalized.public_media_base_uri.as_deref()
            );
            assert_eq!(
                Some("https://cache.example.test/safe".to_owned()),
                normalized.bilibili_login_base_uri()
            );
        }

        let nested = CacheServerOptions {
            public_media_base_uri: Some(
                "https://cache.example.test/cache/%252e%252e/safe".to_owned(),
            ),
            ..CacheServerOptions::default()
        }
        .normalized_for_runtime();
        assert_eq!(
            Some("https://cache.example.test/cache/%252e%252e/safe"),
            nested.public_media_base_uri.as_deref()
        );
        assert_eq!(None, nested.bilibili_login_base_uri());
    }

    #[test]
    fn issued_login_verification_uri_fits_the_client_byte_limit() {
        let prefix = "https://cache.example.test/";
        let path_len = MAX_TASK_RESOURCE_BASE_URI_BYTES - prefix.len();
        let options = CacheServerOptions {
            public_media_base_uri: Some(format!("{prefix}{}", "a".repeat(path_len))),
            ..CacheServerOptions::default()
        };
        options
            .validate()
            .expect("base at the existing canonical media URI limit is valid");
        let base = options
            .bilibili_login_base_uri()
            .expect("valid public base should advertise login");
        let verification_uri_len = base.len() + BILIBILI_LOGIN_VERIFICATION_SUFFIX_BYTES;

        assert_eq!(MAX_TASK_RESOURCE_BASE_URI_BYTES, base.len());
        assert_eq!(2165, verification_uri_len);
        assert!(verification_uri_len <= MAX_BILIBILI_LOGIN_URI_BYTES);
    }

    #[test]
    fn login_origin_rejects_wildcard_and_invalid_configuration() {
        for uri in [
            "http://0.0.0.0:8080",
            "http://[::]:8080",
            "ftp://cache.example.test",
            "https://user@cache.example.test",
            "https://cache.example.test?query=1",
            "https://cache.example.test#fragment",
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(uri.to_owned()),
                ..CacheServerOptions::default()
            };
            assert_eq!(None, options.bilibili_login_base_uri(), "{uri}");
        }
        for uri in [
            "http://0.0.0.0:8080",
            "http://[::]:8080",
            "https://localhost:8080",
        ] {
            let options = CacheServerOptions {
                media_listen_url: uri.to_owned(),
                ..CacheServerOptions::default()
            };
            assert_eq!(None, options.bilibili_login_base_uri(), "{uri}");
        }
    }

    #[test]
    fn login_origin_accepts_explicit_plain_http_listener_hosts() {
        for uri in [
            "http://localhost:8080",
            "http://192.168.1.5:8080",
            "http://[::1]:8080",
        ] {
            let options = CacheServerOptions {
                media_listen_url: uri.to_owned(),
                ..CacheServerOptions::default()
            };
            assert_eq!(Some(uri.to_owned()), options.bilibili_login_base_uri());
        }
    }

    #[test]
    fn rejects_oversized_public_media_base_uri() {
        let options = CacheServerOptions {
            public_media_base_uri: Some(format!(
                "https://example.test/{}",
                "a".repeat(MAX_TASK_RESOURCE_BASE_URI_BYTES)
            )),
            ..CacheServerOptions::default()
        };

        let error = options
            .validate()
            .expect_err("public base URI must fit task result projection limits");
        assert!(error.to_string().contains("cannot exceed"));
    }

    #[test]
    fn rejects_public_media_base_uri_that_expands_past_the_canonical_limit() {
        let prefix = "https://example.test/";
        let remaining_bytes = MAX_TASK_RESOURCE_BASE_URI_BYTES - prefix.len();
        let mut path = "a ".repeat(remaining_bytes.saturating_sub(1) / 2);
        path.push_str(&"a".repeat(remaining_bytes - path.len()));
        let options = CacheServerOptions {
            public_media_base_uri: Some(format!("{prefix}{path}")),
            ..CacheServerOptions::default()
        };

        let error = options
            .validate()
            .expect_err("canonical URI must fit task result projection limits");
        assert!(error.to_string().contains("Canonical"));
    }

    #[test]
    fn runtime_options_canonicalize_public_media_base_uri() {
        let options = CacheServerOptions {
            public_media_base_uri: Some("https://ATRI.ink/cache folder".to_owned()),
            ..CacheServerOptions::default()
        };

        options
            .validate()
            .expect("URL parsing should accept the input");
        let normalized = options.normalized_for_runtime();

        assert_eq!(
            Some("https://atri.ink/cache%20folder"),
            normalized.public_media_base_uri.as_deref()
        );
        normalized
            .validate()
            .expect("canonical public base URI should remain valid");
    }

    #[test]
    fn rejects_public_media_base_uri_with_credentials_or_query_material() {
        for value in [
            "https://user:secret@atri.ink/cache",
            "https://atri.ink/cache?token=secret",
            "https://atri.ink/cache#fragment",
        ] {
            let options = CacheServerOptions {
                public_media_base_uri: Some(value.to_owned()),
                ..CacheServerOptions::default()
            };

            let error = options
                .validate()
                .expect_err("unsafe public base URI should be rejected");
            assert!(!error.to_string().contains("secret"));
        }
    }

    #[test]
    fn parses_bonjour_disabled_arg() {
        let options = CacheServerOptions::from_args([
            "--Cache:BonjourEnabled".to_owned(),
            "false".to_owned(),
        ])
        .expect("options should parse");

        assert!(!options.bonjour_enabled);
    }

    #[test]
    fn bilibili_login_sessions_require_explicit_opt_in() {
        let defaults = CacheServerOptions::default();
        assert!(!defaults.allow_bilibili_login_sessions);

        let enabled = CacheServerOptions::from_args([
            "--Cache:AllowBilibiliLoginSessions".to_owned(),
            "true".to_owned(),
        ])
        .expect("login-session opt-in should parse");
        assert!(enabled.allow_bilibili_login_sessions);

        let disabled = CacheServerOptions::from_args([
            "--Cache:AllowBilibiliLoginSessions".to_owned(),
            "false".to_owned(),
        ])
        .expect("login-session opt-out should parse");
        assert!(!disabled.allow_bilibili_login_sessions);
    }

    #[test]
    fn parses_bilibili_worker_and_bbdown_args() {
        let options = CacheServerOptions::from_args([
            "--Cache:RootPath".to_owned(),
            "/tmp/cache".to_owned(),
            "--Cache:HlsCacheMaxBytes".to_owned(),
            "123456".to_owned(),
            "--Cache:HlsCacheHighWatermarkPercent".to_owned(),
            "85".to_owned(),
            "--Cache:HlsCacheLowWatermarkPercent".to_owned(),
            "70".to_owned(),
            "--Cache:LanTranscodingEnabled".to_owned(),
            "true".to_owned(),
            "--Cache:LanTranscodingFfmpegPath".to_owned(),
            "/opt/homebrew/bin/ffmpeg-transcode".to_owned(),
            "--Cache:LanTranscodingMaxConcurrentJobs".to_owned(),
            "1".to_owned(),
            "--Cache:BilibiliWorkerEnabled".to_owned(),
            "off".to_owned(),
            "--Cache:BilibiliWorkerMaxConcurrentTasks".to_owned(),
            "2".to_owned(),
            "--Cache:TaskRetentionMaxTerminalTasks".to_owned(),
            "25".to_owned(),
            "--Cache:TaskRetentionTerminalAgeDays".to_owned(),
            "7".to_owned(),
            "--Cache:BBDownOutputDir".to_owned(),
            "/tmp/cache/bilibili".to_owned(),
            "--Cache:BBDownArchivePath".to_owned(),
            "/tmp/state/bbdown.json".to_owned(),
            "--Cache:BBDownFfmpegPath".to_owned(),
            "/opt/homebrew/bin/ffmpeg".to_owned(),
            "--Cache:BBDownRestrictedArea".to_owned(),
            "hk".to_owned(),
            "--Cache:BBDownRestrictedAreaProxy".to_owned(),
            "hk=https://play.example/proxy,https://generic.example/proxy".to_owned(),
            "--Cache:BBDownRestrictedApiProxy".to_owned(),
            "tw=https://api.example/proxy".to_owned(),
        ])
        .expect("options should parse");

        assert!(!options.bilibili_worker_enabled);
        assert_eq!(123456, options.hls_cache_max_bytes);
        assert_eq!(85, options.hls_cache_high_watermark_percent);
        assert_eq!(70, options.hls_cache_low_watermark_percent);
        assert!(options.lan_transcoding_enabled);
        assert_eq!(
            PathBuf::from("/opt/homebrew/bin/ffmpeg-transcode"),
            options.lan_transcoding_ffmpeg_path
        );
        assert_eq!(1, options.lan_transcoding_max_concurrent_jobs);
        assert_eq!(2, options.bilibili_worker_max_concurrent_tasks);
        assert_eq!(25, options.task_retention_max_terminal_tasks);
        assert_eq!(7, options.task_retention_terminal_age_days);
        assert_eq!(
            TaskRetentionPolicy::new(Some(25), Some(Duration::from_secs(7 * SECONDS_PER_DAY))),
            options.task_retention_policy()
        );
        assert_eq!(
            normalize_existing_path_prefix(Path::new("/tmp/cache/bilibili")),
            options.bbdown_output_dir()
        );
        assert_eq!(
            PathBuf::from("/tmp/state/bbdown.json"),
            options.bbdown_archive_path()
        );
        assert_eq!(
            PathBuf::from("/opt/homebrew/bin/ffmpeg"),
            options.bbdown_ffmpeg_path
        );
        assert_eq!(
            Some(BbdownRestrictedArea::Hk),
            options.bbdown_restricted_area
        );
        assert_eq!(
            vec![
                BbdownRestrictedProxy {
                    area: Some(BbdownRestrictedArea::Hk),
                    base_url: "https://play.example/proxy".to_owned(),
                },
                BbdownRestrictedProxy {
                    area: None,
                    base_url: "https://generic.example/proxy".to_owned(),
                },
            ],
            options.bbdown_restricted_area_proxies
        );
        assert_eq!(
            vec![BbdownRestrictedProxy {
                area: Some(BbdownRestrictedArea::Tw),
                base_url: "https://api.example/proxy".to_owned(),
            }],
            options.bbdown_restricted_api_proxies
        );
    }

    #[test]
    fn parses_bbdown_credential_path() {
        let temp = tempfile::tempdir().unwrap();
        let credentials_path = temp.path().join("credentials.json");
        fs::write(
            &credentials_path,
            r#"{"cookie":"SESSDATA=secret","access_key":"access-token","tv_access_key":"tv-token"}"#,
        )
        .unwrap();

        let options = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialPath".to_owned(),
            credentials_path.display().to_string(),
        ])
        .expect("options should parse");

        assert_eq!(Some(credentials_path), options.bbdown_credential_path);
    }

    #[test]
    fn parses_bbdown_profile_store_credential_path() {
        let temp = tempfile::tempdir().unwrap();
        let credentials_path = temp.path().join("credentials.json");
        fs::write(
            &credentials_path,
            r#"{
                "version": 1,
                "default_profile": "default",
                "profiles": {
                    "default": {
                        "cookie": "SESSDATA=secret",
                        "access_key": "access-token",
                        "tv_access_key": "tv-token"
                    }
                }
            }"#,
        )
        .unwrap();

        let options = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialPath".to_owned(),
            credentials_path.display().to_string(),
        ])
        .expect("profile store credentials should parse");

        assert_eq!(Some(credentials_path), options.bbdown_credential_path);
    }

    #[test]
    fn parses_bbdown_credential_profile() {
        let temp = tempfile::tempdir().unwrap();
        let credentials_path = temp.path().join("credentials.json");
        fs::write(
            &credentials_path,
            r#"{
                "version": 1,
                "default_profile": "default",
                "profiles": {
                    "default": {
                        "cookie": "SESSDATA=default"
                    },
                    "living-room": {
                        "cookie": "SESSDATA=living-room"
                    }
                }
            }"#,
        )
        .unwrap();

        let options = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialPath".to_owned(),
            credentials_path.display().to_string(),
            "--Cache:BBDownCredentialProfile".to_owned(),
            "living-room".to_owned(),
        ])
        .expect("profile store credentials should parse");

        assert_eq!(Some(credentials_path), options.bbdown_credential_path);
        assert_eq!(
            Some("living-room"),
            options.bbdown_credential_profile.as_deref()
        );
    }

    #[test]
    fn rejects_bbdown_credential_profile_without_credential_path() {
        let result = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialProfile".to_owned(),
            "living-room".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("requires --Cache:BBDownCredentialPath")
        ));
    }

    #[test]
    fn rejects_missing_bbdown_credential_profile() {
        let temp = tempfile::tempdir().unwrap();
        let credentials_path = temp.path().join("credentials.json");
        fs::write(
            &credentials_path,
            r#"{
                "version": 1,
                "default_profile": "default",
                "profiles": {
                    "default": {
                        "cookie": "SESSDATA=default"
                    }
                }
            }"#,
        )
        .unwrap();

        let result = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialPath".to_owned(),
            credentials_path.display().to_string(),
            "--Cache:BBDownCredentialProfile".to_owned(),
            "living-room".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("does not exist")
        ));
    }

    #[test]
    fn rejects_invalid_bbdown_credential_file() {
        let temp = tempfile::tempdir().unwrap();
        let credentials_path = temp.path().join("credentials.json");
        fs::write(&credentials_path, "not json").unwrap();

        let result = CacheServerOptions::from_args([
            "--Cache:BBDownCredentialPath".to_owned(),
            credentials_path.display().to_string(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("failed to load BBDown credential file")
        ));
    }

    #[test]
    fn rejects_invalid_bbdown_restricted_area() {
        let result = CacheServerOptions::from_args([
            "--Cache:BBDownRestrictedArea".to_owned(),
            "us".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("expected cn, th, hk, or tw")
        ));
    }

    #[test]
    fn rejects_invalid_bbdown_restricted_proxy_without_leaking_secret_url_parts() {
        let result = CacheServerOptions::from_args([
            "--Cache:BBDownRestrictedAreaProxy".to_owned(),
            "hk=ftp://user:password@example.invalid/private/path?token=secret".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message })
                if message.contains("ftp://example.invalid/")
                    && !message.contains("password")
                    && !message.contains("private")
                    && !message.contains("secret")
        ));
    }

    #[test]
    fn zero_task_retention_args_disable_individual_limits() {
        let options = CacheServerOptions::from_args([
            "--Cache:TaskRetentionMaxTerminalTasks".to_owned(),
            "0".to_owned(),
            "--Cache:TaskRetentionTerminalAgeDays".to_owned(),
            "0".to_owned(),
        ])
        .expect("options should parse");

        assert_eq!(
            TaskRetentionPolicy::new(None, None),
            options.task_retention_policy()
        );
    }

    #[test]
    fn default_hls_cache_quota_uses_watermarks() {
        let options = CacheServerOptions::default();

        assert_eq!(50 * 1024 * 1024 * 1024, options.hls_cache_max_bytes);
        assert_eq!(90, options.hls_cache_high_watermark_percent);
        assert_eq!(80, options.hls_cache_low_watermark_percent);
    }

    #[test]
    fn zero_hls_cache_quota_disables_eviction_but_keeps_watermark_validation() {
        let options = CacheServerOptions {
            hls_cache_max_bytes: 0,
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_ok());
    }

    #[test]
    fn derives_bbdown_paths_from_root_and_task_state_paths() {
        let options = CacheServerOptions {
            root_path: PathBuf::from("/tmp/cache-root"),
            task_state_path: PathBuf::from("/tmp/state/tasks.json"),
            ..CacheServerOptions::default()
        };

        assert_eq!(
            normalize_existing_path_prefix(Path::new("/tmp/cache-root/Bilibili")),
            options.bbdown_output_dir()
        );
        assert_eq!(
            PathBuf::from("/tmp/state/bbdown-archive.json"),
            options.bbdown_archive_path()
        );
    }

    #[test]
    fn rejects_https_urls() {
        let options = CacheServerOptions {
            grpc_listen_url: "https://localhost:50051".to_owned(),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn rejects_zero_bilibili_worker_concurrency() {
        let options = CacheServerOptions {
            bilibili_worker_max_concurrent_tasks: 0,
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn rejects_invalid_hls_cache_watermarks() {
        let zero_high = CacheServerOptions {
            hls_cache_high_watermark_percent: 0,
            ..CacheServerOptions::default()
        };
        let equal_watermarks = CacheServerOptions {
            hls_cache_high_watermark_percent: 80,
            hls_cache_low_watermark_percent: 80,
            ..CacheServerOptions::default()
        };
        let inverted_watermarks = CacheServerOptions {
            hls_cache_high_watermark_percent: 70,
            hls_cache_low_watermark_percent: 80,
            ..CacheServerOptions::default()
        };

        assert!(zero_high.validate().is_err());
        assert!(equal_watermarks.validate().is_err());
        assert!(inverted_watermarks.validate().is_err());
    }

    #[test]
    fn rejects_zero_lan_transcoding_concurrency() {
        let result = CacheServerOptions::from_args([
            "--Cache:LanTranscodingMaxConcurrentJobs".to_owned(),
            "0".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("LAN transcoding max concurrent jobs")
        ));
    }

    #[test]
    fn rejects_parallel_lan_transcoding_concurrency_until_fill_worker_supports_it() {
        let result = CacheServerOptions::from_args([
            "--Cache:LanTranscodingEnabled".to_owned(),
            "true".to_owned(),
            "--Cache:LanTranscodingMaxConcurrentJobs".to_owned(),
            "2".to_owned(),
        ]);

        assert!(matches!(
            result,
            Err(ConfigError { message }) if message.contains("currently supports exactly one")
        ));
    }

    #[test]
    fn allows_reserved_lan_transcoding_concurrency_when_disabled() {
        let options = CacheServerOptions::from_args([
            "--Cache:LanTranscodingEnabled".to_owned(),
            "false".to_owned(),
            "--Cache:LanTranscodingMaxConcurrentJobs".to_owned(),
            "2".to_owned(),
        ])
        .expect("disabled LAN transcoding should ignore reserved parallelism");

        assert!(!options.lan_transcoding_enabled);
        assert_eq!(2, options.lan_transcoding_max_concurrent_jobs);
    }

    #[test]
    fn rejects_bbdown_output_dir_outside_cache_root() {
        let options = CacheServerOptions {
            root_path: PathBuf::from("/tmp/cache-root"),
            bbdown_output_dir: Some(PathBuf::from("/tmp/outside-bbdown")),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn rejects_bbdown_output_dir_that_escapes_cache_root() {
        let options = CacheServerOptions {
            root_path: PathBuf::from("/tmp/cache-root"),
            bbdown_output_dir: Some(PathBuf::from("/tmp/cache-root/../outside-bbdown")),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn rejects_bbdown_output_dir_with_parent_component_inside_cache_root() {
        let options = CacheServerOptions {
            root_path: PathBuf::from("/tmp/cache-root"),
            bbdown_output_dir: Some(PathBuf::from("/tmp/cache-root/linked-parent/../Bilibili")),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn rejects_bbdown_output_dir_at_reserved_staging_root() {
        let root_path = PathBuf::from("/tmp/cache-root");
        let options = CacheServerOptions {
            bbdown_output_dir: Some(root_path.join(".tvos-net-player").join("bbdown-staging")),
            root_path,
            ..CacheServerOptions::default()
        };

        let error = options
            .validate()
            .expect_err("the fixed BBDown staging root must remain reserved");
        assert!(error.to_string().contains("reserved .tvos-net-player"));
    }

    #[test]
    fn rejects_bbdown_output_dir_below_reserved_staging_root() {
        let root_path = PathBuf::from("/tmp/cache-root");
        let options = CacheServerOptions {
            bbdown_output_dir: Some(
                root_path
                    .join(".tvos-net-player")
                    .join("bbdown-staging")
                    .join("custom-output"),
            ),
            root_path,
            ..CacheServerOptions::default()
        };

        let error = options
            .validate()
            .expect_err("BBDown staging descendants must remain reserved");
        assert!(error.to_string().contains("reserved .tvos-net-player"));
    }

    #[test]
    fn rejects_case_insensitive_reserved_bbdown_output_namespace() {
        let root_path = PathBuf::from("/tmp/cache-root");
        let options = CacheServerOptions {
            bbdown_output_dir: Some(root_path.join(".TVOS-NET-PLAYER").join("custom-output")),
            root_path,
            ..CacheServerOptions::default()
        };

        let error = options
            .validate()
            .expect_err("reserved namespace spelling must be case insensitive");
        assert!(error.to_string().contains("reserved .tvos-net-player"));
    }

    #[test]
    fn accepts_custom_bbdown_output_dir_outside_reserved_namespace() {
        let root_path = PathBuf::from("/tmp/cache-root");
        let options = CacheServerOptions {
            bbdown_output_dir: Some(root_path.join("downloads").join("bbdown")),
            root_path,
            ..CacheServerOptions::default()
        };

        options
            .validate()
            .expect("ordinary custom BBDown output directories should remain valid");
    }

    #[cfg(unix)]
    #[test]
    fn rejects_default_bbdown_output_dir_symlink() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let root_path = temp.path().join("cache-root");
        let outside_path = temp.path().join("outside");
        fs::create_dir_all(&root_path).unwrap();
        fs::create_dir_all(&outside_path).unwrap();
        let root_path = root_path.canonicalize().unwrap();
        symlink(&outside_path, root_path.join("Bilibili")).unwrap();
        let options = CacheServerOptions {
            root_path,
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[cfg(unix)]
    #[test]
    fn allows_disabled_worker_with_default_bbdown_output_dir_symlink() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let root_path = temp.path().join("cache-root");
        let outside_path = temp.path().join("outside");
        fs::create_dir_all(&root_path).unwrap();
        fs::create_dir_all(&outside_path).unwrap();
        let root_path = root_path.canonicalize().unwrap();
        symlink(&outside_path, root_path.join("Bilibili")).unwrap();
        let options = CacheServerOptions {
            root_path,
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_bbdown_output_dir_with_symlink_component() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let root_path = temp.path().join("cache-root");
        let outside_path = temp.path().join("outside");
        fs::create_dir_all(&root_path).unwrap();
        fs::create_dir_all(&outside_path).unwrap();
        let root_path = root_path.canonicalize().unwrap();
        symlink(&outside_path, root_path.join("linked-parent")).unwrap();
        let options = CacheServerOptions {
            root_path: root_path.clone(),
            bbdown_output_dir: Some(root_path.join("linked-parent/Bilibili")),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[cfg(unix)]
    #[test]
    fn runtime_normalization_resolves_root_symlink_ancestor() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let real_parent = temp.path().join("real-parent");
        let real_root = real_parent.join("cache-root");
        fs::create_dir_all(&real_root).unwrap();
        let link_parent = temp.path().join("link-parent");
        symlink(&real_parent, &link_parent).unwrap();

        let options = CacheServerOptions {
            root_path: link_parent.join("cache-root"),
            ..CacheServerOptions::default()
        }
        .normalized_for_runtime();

        assert_eq!(real_root.canonicalize().unwrap(), options.root_path);
        assert_eq!(
            options.root_path.join("Bilibili"),
            options.bbdown_output_dir()
        );
        options
            .validate()
            .expect("normalized options should validate");
    }

    #[test]
    fn rejects_same_listener_ports() {
        let options = CacheServerOptions {
            media_listen_url: "http://localhost:50051".to_owned(),
            ..CacheServerOptions::default()
        };

        assert!(options.validate().is_err());
    }

    #[test]
    fn localhost_listen_urls_bind_ipv4_and_ipv6_loopback() {
        let options = CacheServerOptions::default();

        assert_eq!(
            vec![
                SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 50051),
                SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), 50051),
            ],
            options.grpc_listen_addrs().unwrap()
        );
    }

    #[test]
    fn wildcard_listen_urls_bind_ipv4_and_ipv6_unspecified() {
        for host in ["0.0.0.0", "[::]", "*", "+"] {
            let options = CacheServerOptions {
                grpc_listen_url: format!("http://{host}:50051"),
                ..CacheServerOptions::default()
            };

            assert_eq!(
                vec![
                    SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 50051),
                    SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 50051),
                ],
                options.grpc_listen_addrs().unwrap()
            );
        }
    }
}
