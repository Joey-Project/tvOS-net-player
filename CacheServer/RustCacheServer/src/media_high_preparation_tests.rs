use super::*;
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, Metadata, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    pin::Pin,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll},
};

use axum::{
    body::{Body, Bytes},
    extract::{Request as HttpRequest, State},
    http::{Method, StatusCode},
    middleware::{Next, from_fn_with_state},
    response::Response,
};
use futures_util::Stream;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::process::Command;
use tonic::Request as GrpcRequest;
use uuid::Uuid;

use crate::{
    generated::tvos_net_player::v1::{
        CloseHlsPlaybackContextRequest, HlsPlaybackContextTicket, HlsPlaybackTimingSample,
        OpenHlsPlaybackContextRequest, UpdateHlsPlaybackContextRequest,
        cache_service_server::CacheService,
    },
    grpc_services::CacheGrpcService,
    hls::HlsMediaResource,
    hls_high_preparation::{
        HighPreparationDeferReason, HighPreparationObservation, HighPreparationPlanObservation,
        HighPreparationPlanOutcome, HighPreparationResourceKind,
        OriginRecoveryProbeSampleObservation,
    },
    hls_playback_context::PlaybackTimingSample,
    hls_readiness::{CacheWindowInspection, CacheWindowReason, CacheWindowState},
    playback_request_urgency::PlaybackSidxMap,
};

const ARM_REPORT_LIMIT: usize = 64 * 1024;
const FULL_ARM_REPORT_LIMIT: usize = 8 * 1024 * 1024;
const CONTROL_MESSAGE_LIMIT: usize = 4 * 1024;
const CONTROL_FAILURE_DIAGNOSTIC_LIMIT: usize = 4 * 1024;
const CONTROL_SAMPLE_LIMIT: usize = 1_024;
const CAUSAL_EVENT_LIMIT: usize = 96;
const TRACKED_PLAN_LIMIT: usize = 16;
const FULL_CAPTURE_RECORD_LIMIT: usize = 1_024;
const FULL_RANGE_EVENT_LIMIT: usize = 8_192;
const HIGH_PREPARATION_CONTROL_VALIDITY_MILLIS: u64 = 5_000;
const HIGH_PREPARATION_CONTROL_INTERVAL: Duration = Duration::from_secs(2);
const HIGH_PREPARATION_PROTECTED_WALL_SECONDS: f64 = 20.0;
const HIGH_PREPARATION_WINDOW_SECONDS: f64 = 20.0;
const RECOVERY_HIGH_SAMPLE_LIMIT: usize = 3;
const RECOVERY_TIMELINE_SAMPLE_LIMIT: usize = 96;
const RECOVERY_ACCESS_LOG_EVENT_LIMIT: usize = 32;
const HIGH_VIDEO_MEDIA_RANGE_LIMIT: usize = 4_096;
const AVMETRICS_ARM_EVENT_LIMIT: usize = 16;
const AVMETRICS_MEDIA_TIME_LIMIT_SECONDS: f64 = 604_800.0;
const AVMETRICS_MONOTONIC_TIME_LIMIT_SECONDS: f64 = 1_000_000_000_000.0;
const AVMETRICS_BITRATE_LIMIT_BPS: u64 = 1_000_000_000_000;
const AVMETRICS_DIMENSION_LIMIT: u64 = 16_384;
const ARM_TRANSPORT_BOUNDARY: &str = "in_process_generated_cache_service_trait";
const OPT_IN_FIXTURE_GENERATION_TIMEOUT: Duration = Duration::from_secs(240);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ArmMode {
    Off,
    On,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ProbeExperimentMode {
    Legacy,
    OriginRecoveryProbe,
}

impl ProbeExperimentMode {
    fn from_environment() -> Result<Self, String> {
        match std::env::var_os("LAN_MEDIA_HIGH_PREPARATION_MODE") {
            None => Ok(Self::Legacy),
            Some(value) if value.to_str() == Some("origin_recovery_probe") => {
                Ok(Self::OriginRecoveryProbe)
            }
            Some(_) => Err("LAN_MEDIA_HIGH_PREPARATION_MODE is invalid".to_owned()),
        }
    }

    fn is_probe_toggle(self) -> bool {
        self == Self::OriginRecoveryProbe
    }
}

impl ArmMode {
    fn label(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::On => "on",
        }
    }

    fn enabled(self) -> bool {
        self == Self::On
    }
}

#[derive(Serialize)]
struct ArmReport {
    schema_version: u32,
    arm: &'static str,
    status: &'static str,
    eligible: bool,
    transport_boundary: &'static str,
    fixture_generation_timeout_seconds: u64,
    fixture_is_fresh: bool,
    cache_is_fresh: bool,
    reader: ReaderReport,
    native: NativeReport,
    plans: Vec<PlanReport>,
    origin_range_transfers: Vec<RangeTransferReport>,
    player_range_transfers: Vec<RangeTransferReport>,
    plan_history_retention: PlanHistoryRetentionReport,
    transfer_event_retention: TransferEventRetentionReport,
    logical_range_counts: LogicalRangeCounts,
    coordinator_diagnostics: CoordinatorDiagnosticsReport,
    attribution: AttributionReport,
    high_video_media_ingress_capture_status: &'static str,
    high_video_media_ingress_unavailable_reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    first_recovery_high_video_media_ingress: Option<FirstRecoveryHighVideoMediaIngressReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    avmetrics_rendition_switches: Option<AvmetricsRenditionSwitchesReport>,
    first_recovery_high_origin_request: Option<RecoveryRangeRequest>,
    first_recovery_high_completed_source_body: Option<FirstCompletedSourceBody>,
    first_recovery_high_decoded_monotonic_seconds: Option<f64>,
    recovery_measurement: RecoveryMeasurementReport,
    recovery_preparation: Option<RecoveryPreparationReport>,
    inconclusive_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    retained_assessment_diagnostics: Option<PlanAssessmentCountsReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    probe_toggle: Option<ProbeToggleReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    full_range_observations: Option<FullRangeObservationsReport>,
}

#[derive(Serialize)]
struct ProbeToggleReport {
    preparation_enabled: bool,
    probe_enabled: bool,
    attempts: u64,
    successful_samples: u64,
    first_attempt_monotonic_seconds: Option<f64>,
    first_successful_sample_monotonic_seconds: Option<f64>,
}

#[derive(Serialize)]
struct ReaderReport {
    id: String,
    context_id: String,
    session_id: String,
    session_generation: u64,
}

#[derive(Serialize)]
struct NativeReport {
    mode: &'static str,
    requested_duration_seconds: u64,
    deadline_seconds: u64,
    phase_completed: bool,
    muted_verified: bool,
    system_audio_mute_verified: bool,
    automatic_waiting_enabled: bool,
    high_low_high_decoded: bool,
    decode_censored: bool,
    seek_count: u64,
    rate_change_count: u64,
    item_replacement_count: u64,
    buffer_cap_set: bool,
    challenge_sample_count: u64,
    challenge_samples_truncated: bool,
}

#[derive(Serialize)]
struct LogicalRangeCounts {
    requested_resource_ranges: u64,
    readable_resource_ranges: u64,
    deferred_resource_ranges: u64,
}

#[derive(Serialize)]
struct CoordinatorDiagnosticsReport {
    admitted_plans: u64,
    completed_plans: u64,
    deferred_plans: u64,
    requested_resource_ranges: u64,
    readable_resource_ranges: u64,
    deferred_resource_ranges: u64,
    recent_plans: Vec<CoordinatorPlanSummaryReport>,
    projected_history_truncated: bool,
    source_history_completeness: &'static str,
}

#[derive(Serialize)]
struct PlanAssessmentCountsReport {
    completed: usize,
    completed_exact_missing_to_readable: usize,
    completed_with_origin_witness: usize,
    completed_with_player_witness: usize,
    eligible: usize,
}

#[derive(Serialize)]
struct CoordinatorPlanSummaryReport {
    plan_id: u64,
    outcome: &'static str,
    defer_reason: Option<&'static str>,
    window_start_seconds: Option<f64>,
    window_end_seconds: Option<f64>,
    requested_resource_ranges: u32,
    readable_resource_ranges: u32,
    deferred_resource_ranges: u32,
    selected_span_count: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    initial_inspection: Option<CacheWindowInspectionReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    final_inspection: Option<CacheWindowInspectionReport>,
}

#[derive(Clone, Serialize)]
struct CacheWindowInspectionReport {
    state: &'static str,
    reason: &'static str,
    checked_bytes: u64,
}

impl From<CacheWindowInspection> for CacheWindowInspectionReport {
    fn from(inspection: CacheWindowInspection) -> Self {
        Self {
            state: cache_window_state_name(inspection.state),
            reason: cache_window_reason_name(inspection.reason),
            checked_bytes: inspection.checked_bytes,
        }
    }
}

fn cache_window_state_name(state: CacheWindowState) -> &'static str {
    match state {
        CacheWindowState::Readable => "Readable",
        CacheWindowState::Missing => "Missing",
        CacheWindowState::Unknown => "Unknown",
    }
}

fn cache_window_reason_name(reason: CacheWindowReason) -> &'static str {
    match reason {
        CacheWindowReason::None => "None",
        CacheWindowReason::NotCached => "NotCached",
        CacheWindowReason::IndexUnavailable => "IndexUnavailable",
        CacheWindowReason::OutOfRange => "OutOfRange",
        CacheWindowReason::Busy => "Busy",
        CacheWindowReason::BudgetExceeded => "BudgetExceeded",
        CacheWindowReason::IdentityChanged => "IdentityChanged",
        CacheWindowReason::IoFailure => "IoFailure",
    }
}

#[derive(Serialize)]
struct AttributionReport {
    exclusive_attribution: &'static str,
    causal_faster_selection_claim: bool,
}

#[derive(Serialize)]
struct RecoveryMeasurementReport {
    recovery_monotonic_seconds: Option<f64>,
    high_samples: Vec<RecoveryHighSampleReport>,
    timeline: Option<RecoveryTimelineReport>,
    access_log: Option<RecoveryAccessLogReport>,
}

#[derive(Serialize)]
struct RecoveryHighSampleReport {
    display_time_seconds: f64,
    observed_monotonic_seconds: f64,
}

#[derive(Serialize)]
struct RecoveryTimelineReport {
    truncated: bool,
    samples: Vec<RecoveryTimelineSampleReport>,
}

#[derive(Serialize)]
struct RecoveryTimelineSampleReport {
    observed_monotonic_seconds: f64,
    playhead_seconds: Option<f64>,
    time_control_status: &'static str,
}

#[derive(Serialize)]
struct RecoveryAccessLogReport {
    truncated: bool,
    events: Vec<RecoveryAccessLogEventReport>,
}

#[derive(Serialize)]
struct RecoveryAccessLogEventReport {
    event_index: u64,
    stalls: Option<u64>,
}

#[derive(Serialize)]
struct PlanHistoryRetentionReport {
    observed_matching_candidates: u64,
    internally_retained_records: usize,
    internal_record_limit: usize,
    serialized_plan_records: usize,
    serialization_record_limit: usize,
    producer_history_limit: usize,
    truncated: bool,
}

#[derive(Serialize)]
struct TransferEventRetentionReport {
    origin_recovery_range_events_observed: u64,
    origin_witnesses_retained: usize,
    origin_ring_limit: usize,
    origin_ring_truncated: bool,
    player_recovery_range_events_observed: u64,
    player_witnesses_retained: usize,
    player_ring_limit: usize,
    player_ring_truncated: bool,
}

#[derive(Serialize)]
struct FullRangeObservationsReport {
    origin: Vec<FullRangeObservationReport>,
    player: Vec<FullRangeObservationReport>,
}

#[derive(Clone, Serialize)]
struct FullRangeObservationReport {
    resource_id: String,
    kind: &'static str,
    range_start: u64,
    range_end_exclusive: u64,
    status_code: u16,
    body_complete: Option<bool>,
    bytes_observed: Option<u64>,
    request_started_monotonic_seconds: f64,
    completed_monotonic_seconds: Option<f64>,
}

#[derive(Clone, Serialize)]
struct SelectedSpanReport {
    kind: &'static str,
    resource_id: String,
    variant_id: String,
    context_id: String,
    session_id: String,
    session_generation: u64,
    logical_window_start_seconds: f64,
    logical_window_end_seconds: f64,
    byte_range_start: u64,
    byte_range_end_exclusive: u64,
    before_read_state: &'static str,
    after_read_state: &'static str,
    newly_readable_bytes_lower_bound: u64,
    readable: bool,
}

#[derive(Clone, Serialize)]
struct PlanReport {
    plan_id: u64,
    context_id: String,
    reader_id: String,
    session_id: String,
    session_generation: u64,
    target_variant_id: Option<String>,
    window_start_seconds: f64,
    window_end_seconds: f64,
    initial_window_readable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    initial_inspection: Option<CacheWindowInspectionReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    final_inspection: Option<CacheWindowInspectionReport>,
    outcome: &'static str,
    window_readable: bool,
    admitted_sample_monotonic_seconds: f64,
    terminal_observed_monotonic_seconds: Option<f64>,
    selected_spans: Vec<SelectedSpanReport>,
}

#[derive(Clone, Serialize)]
struct RangeTransferReport {
    #[serde(skip_serializing_if = "Option::is_none")]
    kind: Option<&'static str>,
    context_id: String,
    reader_id: String,
    session_id: String,
    session_generation: u64,
    variant_id: String,
    resource_id: String,
    logical_window_start_seconds: f64,
    logical_window_end_seconds: f64,
    range_start: u64,
    range_end_exclusive: u64,
    status_code: u16,
    body_complete: Option<bool>,
    bytes_observed: Option<u64>,
    request_started_monotonic_seconds: f64,
    completed_monotonic_seconds: Option<f64>,
}

#[derive(Serialize)]
struct RecoveryRangeRequest {
    elapsed_ms: u64,
    monotonic_seconds: Option<f64>,
    range_start: u64,
    range_length: u64,
    status_code: u16,
}

#[derive(Clone, Serialize)]
struct FirstRecoveryHighVideoMediaIngressReport {
    resource_id: String,
    range_start: u64,
    range_end_exclusive: u64,
    fragment_ordinal_zero_based: u64,
    media_start_seconds: f64,
    media_end_seconds: f64,
    request_observed_monotonic_seconds: Option<f64>,
    handler_response_observed: bool,
    handler_status_code: Option<u16>,
    handler_headers_returned_monotonic_seconds: Option<f64>,
    handler_headers_returned_semantics: &'static str,
}

#[derive(Serialize)]
struct AvmetricsRenditionSwitchesReport {
    schema_version: u64,
    clock: &'static str,
    status: String,
    starts_count: u64,
    completions_count: u64,
    stream_error_count: u64,
    source_truncated: bool,
    source_dropped_count: u64,
    arm_projection_truncated: bool,
    arm_projection_dropped_count: u64,
    events: Vec<AvmetricsRenditionSwitchEventReport>,
}

#[derive(Serialize)]
struct AvmetricsRenditionSwitchEventReport {
    sequence: u64,
    kind: &'static str,
    media_time_seconds: Option<f64>,
    callback_monotonic_seconds: Option<f64>,
    from_bitrate_bps: Option<u64>,
    to_bitrate_bps: Option<u64>,
    from_width: Option<u32>,
    from_height: Option<u32>,
    to_width: Option<u32>,
    to_height: Option<u32>,
    did_succeed: Option<bool>,
}

#[derive(Serialize)]
struct FirstCompletedSourceBody {
    resource_id: String,
    range_start: u64,
    range_end_exclusive: u64,
    status_code: u16,
    body_complete: bool,
    bytes_observed: u64,
    request_started_monotonic_seconds: f64,
    completed_monotonic_seconds: Option<f64>,
}

#[derive(Clone, Serialize)]
struct RecoveryPreparationReport {
    plan_id: u64,
    window_start_seconds: f64,
    window_end_seconds: f64,
    completed: bool,
    initial_window_readable: Option<bool>,
    window_readable: bool,
    initial_missing_to_final_readable: bool,
    newly_readable_bytes_lower_bound: u64,
    newly_readable_semantics: &'static str,
    completed_origin_range_overlaps: bool,
    player_range_overlap_status: &'static str,
    admitted_sample_monotonic_seconds: f64,
    terminal_observed_monotonic_seconds: Option<f64>,
    selected_spans: Vec<SelectedSpanReport>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ReadState {
    Missing,
    Readable,
    Unknown,
}

impl ReadState {
    fn label(self) -> &'static str {
        match self {
            Self::Missing => "missing",
            Self::Readable => "readable",
            Self::Unknown => "unknown",
        }
    }
}

fn readable_transition_lower_bound(before: ReadState, after: ReadState) -> u64 {
    u64::from(before == ReadState::Missing && after == ReadState::Readable)
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct WindowKey {
    context_id: String,
    session_id: String,
    session_generation: u64,
    variant_id: String,
    start_bits: u64,
    end_bits: u64,
}

#[derive(Clone)]
struct CandidateRange {
    kind: HighPreparationResourceKind,
    resource: HlsMediaResource,
    map: Arc<PlaybackSidxMap>,
    bytes: std::ops::Range<u64>,
    start_seconds: f64,
    end_seconds: f64,
    before: ReadState,
}

#[derive(Clone)]
struct BeforeWindow {
    key: WindowKey,
    accepted_identity: crate::bilibili_playback::BilibiliContentIdentity,
    start_seconds: f64,
    end_seconds: f64,
    sample_monotonic_seconds: f64,
    ranges: Vec<CandidateRange>,
}

struct CapturedPlan {
    before: BeforeWindow,
    observation: HighPreparationPlanObservation,
    admitted_sample_monotonic_seconds: f64,
    terminal_observed_monotonic_seconds: Option<f64>,
    final_states: Option<Vec<ReadState>>,
    stable_maps: bool,
    origin_overlap_witness: Option<RawRangeEvent>,
    player_overlap_witness: Option<RawRangeEvent>,
}

#[derive(Default)]
struct PlanLedger {
    entries: HashMap<u64, CapturedPlan>,
    order: VecDeque<u64>,
    observed_candidates: u64,
    truncated: bool,
    full_capture: bool,
}

#[derive(Clone)]
struct ResourceIdentity {
    resource_id: String,
    kind: HighPreparationResourceKind,
}

#[derive(Clone)]
struct ReaderBinding {
    reader_id: String,
    context_id: String,
    session_id: String,
    session_generation: u64,
}

#[derive(Clone)]
struct RawRangeEvent {
    resource_id: String,
    kind: HighPreparationResourceKind,
    range_start: u64,
    range_end_exclusive: u64,
    status_code: u16,
    body_complete: Option<bool>,
    bytes_observed: Option<u64>,
    request_started_monotonic_seconds: f64,
    completed_monotonic_seconds: Option<f64>,
}

#[derive(Clone)]
struct AdvertisedHighVideoSegment {
    range_start: u64,
    range_end_exclusive: u64,
    fragment_ordinal_zero_based: u64,
    media_start_seconds: f64,
    media_end_seconds: f64,
}

struct HighVideoMediaRangeIndex {
    initialization_range: Option<(u64, u64)>,
    segments: HashMap<(u64, u64), Option<AdvertisedHighVideoSegment>>,
    unavailable_reason: Option<&'static str>,
}

struct RawHighVideoMediaIngress {
    resource_id: String,
    range_start: u64,
    range_end_exclusive: u64,
    fragment_ordinal_zero_based: u64,
    media_start_seconds: f64,
    media_end_seconds: f64,
    request_observed_monotonic_seconds: Option<f64>,
    handler_response_observed: bool,
    handler_status_code: Option<u16>,
    handler_headers_returned_monotonic_seconds: Option<f64>,
}

type HighVideoMediaIngressHandle = Arc<Mutex<RawHighVideoMediaIngress>>;

struct TransferLedger {
    phase: Arc<AtomicU8>,
    binding: ReaderBinding,
    origin_resources: HashMap<String, ResourceIdentity>,
    player_resources: HashMap<String, ResourceIdentity>,
    advertised_high_video_ranges: OnceLock<HighVideoMediaRangeIndex>,
    origin_events: Mutex<VecDeque<RawRangeEvent>>,
    player_events: Mutex<VecDeque<RawRangeEvent>>,
    origin_events_observed: std::sync::atomic::AtomicU64,
    player_events_observed: std::sync::atomic::AtomicU64,
    first_recovery_high_body: Mutex<Option<RawRangeEvent>>,
    first_recovery_high_video_media_ingress: Mutex<Option<HighVideoMediaIngressHandle>>,
    origin_events_truncated: AtomicBool,
    player_events_truncated: AtomicBool,
    full_capture: bool,
}

#[derive(Clone)]
struct OriginBodySeed {
    event: RawRangeEvent,
    framed_length: Option<u64>,
}

struct OriginBodyStream {
    inner: Pin<Box<dyn Stream<Item = Result<Bytes, axum::Error>> + Send>>,
    ledger: Arc<TransferLedger>,
    seed: OriginBodySeed,
    bytes_observed: u64,
    finished: bool,
}

#[derive(Deserialize)]
struct NativeSample {
    sample_request_id: String,
    context_id: String,
    challenge: String,
    reader_id: String,
    session_generation: u64,
    sequence: u64,
    sample_monotonic_seconds: f64,
    playhead_seconds: Option<f64>,
    continuous_buffered_end_seconds: Option<f64>,
    playback_rate: Option<f64>,
    time_control_status: String,
}

#[derive(Serialize)]
struct ControlFailureDiagnostic {
    schema_version: u8,
    phase: &'static str,
    error_category: &'static str,
    update_status_code: Option<&'static str>,
    request_sequence: u64,
    elapsed_ms: u64,
    ticket_validity_ms: u64,
    client_ticket_age_ms: u64,
    probe_finished: bool,
    snapshot_acquired_after_error: bool,
    sample: SampleFailureSnapshot,
}

#[derive(Serialize)]
struct SampleFailureSnapshot {
    exists: Option<bool>,
    file_type: &'static str,
    size_bytes: Option<u64>,
    within_size_limit: Option<bool>,
    mode_is_private: Option<bool>,
    owner_matches_process: Option<bool>,
    json_valid: Option<bool>,
    fields: Option<SampleFieldPresence>,
    playback_state: Option<&'static str>,
}

#[derive(Serialize)]
struct SampleFieldPresence {
    sample_request_id: bool,
    context_id: bool,
    challenge: bool,
    reader_id: bool,
    session_generation: bool,
    sequence: bool,
    sample_monotonic_seconds: bool,
    playhead_seconds: bool,
    continuous_buffered_end_seconds: bool,
    playback_rate: bool,
    time_control_status: bool,
}

struct ControlUpdateFailure {
    message: String,
    update_status_code: Option<&'static str>,
}

impl From<String> for ControlUpdateFailure {
    fn from(message: String) -> Self {
        Self {
            message,
            update_status_code: None,
        }
    }
}

fn update_status_code_name(code: tonic::Code) -> &'static str {
    match code {
        tonic::Code::Ok => "ok",
        tonic::Code::Cancelled => "cancelled",
        tonic::Code::Unknown => "unknown",
        tonic::Code::InvalidArgument => "invalid_argument",
        tonic::Code::DeadlineExceeded => "deadline_exceeded",
        tonic::Code::NotFound => "not_found",
        tonic::Code::AlreadyExists => "already_exists",
        tonic::Code::PermissionDenied => "permission_denied",
        tonic::Code::ResourceExhausted => "resource_exhausted",
        tonic::Code::FailedPrecondition => "failed_precondition",
        tonic::Code::Aborted => "aborted",
        tonic::Code::OutOfRange => "out_of_range",
        tonic::Code::Unimplemented => "unimplemented",
        tonic::Code::Internal => "internal",
        tonic::Code::Unavailable => "unavailable",
        tonic::Code::DataLoss => "data_loss",
        tonic::Code::Unauthenticated => "unauthenticated",
    }
}

fn control_failure_details(error: &str) -> (&'static str, &'static str) {
    match error {
        "server ticket no longer matches its reader/context binding" => {
            ("ticket_validation", "ticket_binding_mismatch")
        }
        "native challenge could not be encoded" => ("challenge_publish", "challenge_encode_failed"),
        "native challenge exceeded its 4 KiB limit" => {
            ("challenge_publish", "challenge_size_limit")
        }
        "private native challenge file could not be created" => {
            ("challenge_publish", "challenge_create_failed")
        }
        "private native challenge file could not be persisted" => {
            ("challenge_publish", "challenge_persist_failed")
        }
        "native challenge could not be atomically published" => {
            ("challenge_publish", "challenge_publish_failed")
        }
        "server playback challenge had no validity window" => {
            ("sample_wait", "challenge_validity_unavailable")
        }
        "native sample metadata could not be inspected" => {
            ("sample_inspection", "sample_metadata_unavailable")
        }
        "native sample was not a bounded private regular file" => {
            ("sample_inspection", "sample_file_rejected")
        }
        "native sample could not be opened without following links" => {
            ("sample_inspection", "sample_open_failed")
        }
        "opened native sample metadata could not be verified" => {
            ("sample_inspection", "sample_open_metadata_unavailable")
        }
        "native sample identity changed while it was opened" => {
            ("sample_inspection", "sample_identity_changed")
        }
        "native sample could not be read within its bound" => {
            ("sample_decode", "sample_read_failed")
        }
        "native sample exceeded its 4 KiB limit" => ("sample_decode", "sample_size_limit"),
        "native sample did not match the continuous-control schema" => {
            ("sample_decode", "sample_schema_invalid")
        }
        "native challenge response failed identity or freshness checks" => {
            ("sample_validation", "sample_identity_or_freshness_rejected")
        }
        "native challenge response exceeded its bounded validity" => {
            ("sample_validation", "sample_validity_expired")
        }
        "native playhead was unavailable" => ("sample_validation", "playhead_unavailable"),
        "native continuous loaded end was unavailable" => {
            ("sample_validation", "continuous_buffer_unavailable")
        }
        "native playback rate was unavailable" => {
            ("sample_validation", "playback_rate_unavailable")
        }
        "native sample expired before its generated Update was submitted" => {
            ("sample_validation", "sample_expired_before_update")
        }
        "in-process generated Update rejected the fresh native sample" => {
            ("generated_update", "update_rejected")
        }
        "generated Update returned a stale or mismatched next ticket" => {
            ("generated_update", "next_ticket_mismatch")
        }
        _ => ("unknown", "unclassified_control_error"),
    }
}

fn sample_failure_snapshot(path: &Path) -> SampleFailureSnapshot {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return SampleFailureSnapshot {
                exists: Some(false),
                file_type: "missing",
                size_bytes: None,
                within_size_limit: None,
                mode_is_private: None,
                owner_matches_process: None,
                json_valid: None,
                fields: None,
                playback_state: None,
            };
        }
        Err(_) => {
            return SampleFailureSnapshot {
                exists: None,
                file_type: "unavailable",
                size_bytes: None,
                within_size_limit: None,
                mode_is_private: None,
                owner_matches_process: None,
                json_valid: None,
                fields: None,
                playback_state: None,
            };
        }
    };
    let file_type = if metadata.file_type().is_file() {
        "regular"
    } else if metadata.file_type().is_symlink() {
        "symlink"
    } else if metadata.is_dir() {
        "directory"
    } else {
        "other"
    };
    let size_bytes = metadata.len();
    let device = metadata.dev();
    let inode = metadata.ino();
    let within_size_limit = size_bytes > 0 && size_bytes <= CONTROL_MESSAGE_LIMIT as u64;
    let mode_is_private = metadata.permissions().mode() & 0o777 == 0o600;
    let owner_matches_process = metadata.uid() == unsafe { libc::geteuid() };
    let mut snapshot = SampleFailureSnapshot {
        exists: Some(true),
        file_type,
        size_bytes: Some(size_bytes),
        within_size_limit: Some(within_size_limit),
        mode_is_private: Some(mode_is_private),
        owner_matches_process: Some(owner_matches_process),
        json_valid: None,
        fields: None,
        playback_state: None,
    };
    if file_type != "regular" || !within_size_limit || !mode_is_private || !owner_matches_process {
        return snapshot;
    }
    let mut file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => file,
        Err(_) => return snapshot,
    };
    let opened = match file.metadata() {
        Ok(metadata)
            if metadata.is_file()
                && metadata.dev() == device
                && metadata.ino() == inode
                && metadata.len() == size_bytes =>
        {
            metadata
        }
        _ => return snapshot,
    };
    let _ = opened;
    let mut bytes = Vec::with_capacity(size_bytes as usize);
    if Read::by_ref(&mut file)
        .take(CONTROL_MESSAGE_LIMIT as u64 + 1)
        .read_to_end(&mut bytes)
        .is_err()
        || bytes.is_empty()
        || bytes.len() > CONTROL_MESSAGE_LIMIT
    {
        return snapshot;
    }
    let value: Value = match serde_json::from_slice::<Value>(&bytes) {
        Ok(value) if value.is_object() => value,
        _ => {
            snapshot.json_valid = Some(false);
            return snapshot;
        }
    };
    let has = |field: &str| value.get(field).is_some();
    snapshot.json_valid = Some(true);
    snapshot.fields = Some(SampleFieldPresence {
        sample_request_id: has("sample_request_id"),
        context_id: has("context_id"),
        challenge: has("challenge"),
        reader_id: has("reader_id"),
        session_generation: has("session_generation"),
        sequence: has("sequence"),
        sample_monotonic_seconds: has("sample_monotonic_seconds"),
        playhead_seconds: has("playhead_seconds"),
        continuous_buffered_end_seconds: has("continuous_buffered_end_seconds"),
        playback_rate: has("playback_rate"),
        time_control_status: has("time_control_status"),
    });
    snapshot.playback_state =
        value
            .get("time_control_status")
            .map(|status| match status.as_str() {
                Some("playing") => "playing",
                Some("waiting") => "waiting",
                Some("paused") => "paused",
                Some(_) => "other",
                None => "non_string",
            });
    snapshot
}

fn control_failure_diagnostic_json(diagnostic: &ControlFailureDiagnostic) -> String {
    match serde_json::to_vec(diagnostic) {
        Ok(bytes) if bytes.len() <= CONTROL_FAILURE_DIAGNOSTIC_LIMIT => String::from_utf8(bytes)
            .unwrap_or_else(|_| "{\"error_category\":\"diagnostic_encoding_failed\"}".to_owned()),
        _ => "{\"error_category\":\"diagnostic_encoding_failed\"}".to_owned(),
    }
}

#[derive(Serialize)]
struct NativeChallenge<'a> {
    schema_version: u32,
    sample_request_id: &'a str,
    context_id: &'a str,
    challenge: &'a str,
    reader_id: &'a str,
    session_generation: u64,
    sequence: u64,
    validity_millis: u64,
}

impl TransferLedger {
    fn new(
        phase: Arc<std::sync::atomic::AtomicU8>,
        session: &HlsPlaybackSession,
        binding: ReaderBinding,
        full_capture: bool,
    ) -> Result<Arc<Self>, String> {
        let audio = session
            .variant
            .audio
            .as_ref()
            .ok_or_else(|| "selected high variant has no required audio resource".to_owned())?;
        let video_identity = ResourceIdentity {
            resource_id: session.variant.video.id.clone(),
            kind: HighPreparationResourceKind::Video,
        };
        let audio_identity = ResourceIdentity {
            resource_id: audio.id.clone(),
            kind: HighPreparationResourceKind::Audio,
        };
        let mut origin_resources = HashMap::new();
        origin_resources.insert("high.mp4".to_owned(), video_identity.clone());
        origin_resources.insert("audio.mp4".to_owned(), audio_identity.clone());
        let mut player_resources = HashMap::new();
        player_resources.insert(video_identity.resource_id.clone(), video_identity);
        player_resources.insert(audio_identity.resource_id.clone(), audio_identity);
        Ok(Arc::new(Self {
            phase,
            binding,
            origin_resources,
            player_resources,
            advertised_high_video_ranges: OnceLock::new(),
            origin_events: Mutex::new(VecDeque::new()),
            player_events: Mutex::new(VecDeque::new()),
            origin_events_observed: std::sync::atomic::AtomicU64::new(0),
            player_events_observed: std::sync::atomic::AtomicU64::new(0),
            first_recovery_high_body: Mutex::new(None),
            first_recovery_high_video_media_ingress: Mutex::new(None),
            origin_events_truncated: AtomicBool::new(false),
            player_events_truncated: AtomicBool::new(false),
            full_capture,
        }))
    }

    fn record_origin_event(&self, event: RawRangeEvent) {
        if event.request_started_monotonic_seconds.is_finite()
            && event.request_started_monotonic_seconds > 0.0
            && event.status_code == StatusCode::PARTIAL_CONTENT.as_u16()
            && event.body_complete == Some(true)
            && event.bytes_observed.is_some_and(|bytes| bytes > 0)
            && event.kind == HighPreparationResourceKind::Video
            && let Ok(mut first) = self.first_recovery_high_body.lock()
            && first.is_none()
        {
            *first = Some(event.clone());
        }
        push_recent(
            &self.origin_events,
            &self.origin_events_observed,
            &self.origin_events_truncated,
            self.full_capture,
            event,
        );
    }

    fn record_player_event(&self, event: RawRangeEvent) {
        push_recent(
            &self.player_events,
            &self.player_events_observed,
            &self.player_events_truncated,
            self.full_capture,
            event,
        );
    }

    fn begin_first_high_video_media_ingress(
        &self,
        request: &HttpRequest,
        request_observed_monotonic_seconds: Option<f64>,
    ) -> Option<HighVideoMediaIngressHandle> {
        if self.phase.load(Ordering::Acquire) != PHASE_RECOVERY
            || request.method() != Method::GET
            || !diagnostic_reader_matches(request.uri(), &self.binding.reader_id)
        {
            return None;
        }
        let identity = player_request_identity(request, self)?;
        if identity.kind != HighPreparationResourceKind::Video {
            return None;
        }
        let (range_start, range_end_exclusive) = parse_single_half_open_range(request.headers())?;
        let segment = self
            .advertised_high_video_ranges
            .get()?
            .segment_for_request(range_start, range_end_exclusive)?;
        let mut first = self.first_recovery_high_video_media_ingress.lock().ok()?;
        let request_observed_monotonic_seconds = request_observed_monotonic_seconds
            .filter(|seconds| seconds.is_finite() && *seconds > 0.0);
        let event = Arc::new(Mutex::new(RawHighVideoMediaIngress {
            resource_id: identity.resource_id,
            range_start,
            range_end_exclusive,
            fragment_ordinal_zero_based: segment.fragment_ordinal_zero_based,
            media_start_seconds: segment.media_start_seconds,
            media_end_seconds: segment.media_end_seconds,
            request_observed_monotonic_seconds,
            handler_response_observed: false,
            handler_status_code: None,
            handler_headers_returned_monotonic_seconds: None,
        }));
        let should_retain = match first.as_ref() {
            None => true,
            Some(previous) => {
                let previous = previous.lock().ok()?;
                matches!(
                    (
                        request_observed_monotonic_seconds,
                        previous.request_observed_monotonic_seconds
                    ),
                    (Some(candidate), Some(current)) if candidate < current
                )
            }
        };
        if !should_retain {
            return None;
        }
        *first = Some(Arc::clone(&event));
        Some(event)
    }

    fn finish_high_video_media_ingress(
        &self,
        event: &HighVideoMediaIngressHandle,
        status_code: u16,
        headers_returned_monotonic_seconds: Option<f64>,
    ) {
        if let Ok(mut event) = event.lock() {
            event.handler_response_observed = true;
            event.handler_status_code = Some(status_code);
            event.handler_headers_returned_monotonic_seconds = headers_returned_monotonic_seconds;
        }
    }
}

impl HighVideoMediaRangeIndex {
    fn unavailable(reason: &'static str) -> Self {
        Self {
            initialization_range: None,
            segments: HashMap::new(),
            unavailable_reason: Some(reason),
        }
    }

    fn segment_for_request(
        &self,
        range_start: u64,
        range_end_exclusive: u64,
    ) -> Option<AdvertisedHighVideoSegment> {
        if self.unavailable_reason.is_some()
            || self.initialization_range == Some((range_start, range_end_exclusive))
        {
            return None;
        }
        self.segments
            .get(&(range_start, range_end_exclusive))
            .cloned()
            .flatten()
    }
}

async fn observe_origin_body(
    State(ledger): State<Arc<TransferLedger>>,
    request: HttpRequest,
    next: Next,
) -> Response<Body> {
    let phase = ledger.phase.load(Ordering::Acquire).min(PHASE_RECOVERY);
    let capture = if phase == PHASE_RECOVERY && request.method() == Method::GET {
        (|| {
            let name = request
                .uri()
                .path()
                .strip_prefix('/')
                .filter(|path| !path.contains('/'))?;
            let identity = ledger.origin_resources.get(name)?.clone();
            let (range_start, range_end_exclusive) = parse_half_open_range(request.headers())?;
            let request_started_monotonic_seconds = monotonic_clock_seconds().ok()?;
            Some((
                identity,
                range_start,
                range_end_exclusive,
                request_started_monotonic_seconds,
            ))
        })()
    } else {
        None
    };

    let response = next.run(request).await;
    let Some((identity, range_start, range_end_exclusive, request_started_monotonic_seconds)) =
        capture
    else {
        return response;
    };
    let framed_length = validated_origin_body_length(
        response.status(),
        response.headers(),
        range_start,
        range_end_exclusive,
    );
    let event = RawRangeEvent {
        resource_id: identity.resource_id,
        kind: identity.kind,
        range_start,
        range_end_exclusive,
        status_code: response.status().as_u16(),
        body_complete: None,
        bytes_observed: None,
        request_started_monotonic_seconds,
        completed_monotonic_seconds: None,
    };
    response.map(|body| {
        Body::from_stream(OriginBodyStream {
            inner: Box::pin(body.into_data_stream()),
            ledger,
            seed: OriginBodySeed {
                event,
                framed_length,
            },
            bytes_observed: 0,
            finished: false,
        })
    })
}

async fn observe_player_ingress(
    State(ledger): State<Arc<TransferLedger>>,
    request: HttpRequest,
    next: Next,
) -> Response<Body> {
    let request_observed_monotonic_seconds = if ledger.phase.load(Ordering::Acquire)
        == PHASE_RECOVERY
        && request.method() == Method::GET
    {
        monotonic_clock_seconds().ok()
    } else {
        None
    };
    let high_video_ingress =
        ledger.begin_first_high_video_media_ingress(&request, request_observed_monotonic_seconds);
    let capture = if ledger.phase.load(Ordering::Acquire) == PHASE_RECOVERY
        && player_reader_matches(request.uri(), &ledger.binding.reader_id)
    {
        player_request_identity(&request, &ledger)
            .and_then(|identity| {
                parse_half_open_range(request.headers()).map(|range| (identity, range))
            })
            .and_then(|(identity, (range_start, range_end_exclusive))| {
                monotonic_clock_seconds().ok().map(|request_started| {
                    (identity, range_start, range_end_exclusive, request_started)
                })
            })
    } else {
        None
    };
    let response = next.run(request).await;
    if let Some(event) = high_video_ingress {
        let headers_returned_monotonic_seconds = monotonic_clock_seconds().ok();
        ledger.finish_high_video_media_ingress(
            &event,
            response.status().as_u16(),
            headers_returned_monotonic_seconds,
        );
    }
    let Some((identity, range_start, range_end_exclusive, request_started_monotonic_seconds)) =
        capture
    else {
        return response;
    };
    ledger.record_player_event(RawRangeEvent {
        resource_id: identity.resource_id,
        kind: identity.kind,
        range_start,
        range_end_exclusive,
        status_code: response.status().as_u16(),
        body_complete: None,
        bytes_observed: None,
        request_started_monotonic_seconds,
        completed_monotonic_seconds: None,
    });
    response
}

fn player_reader_matches(uri: &axum::http::Uri, expected_reader: &str) -> bool {
    let Some(query) = uri.query() else {
        return false;
    };
    let mut matching =
        url::form_urlencoded::parse(query.as_bytes()).filter(|(name, _)| name == "playback_reader");
    matching
        .next()
        .is_some_and(|(_, value)| value == expected_reader)
        && matching.next().is_none()
}

fn diagnostic_reader_matches(uri: &axum::http::Uri, expected_reader: &str) -> bool {
    let Some(query) = uri.query() else {
        return false;
    };
    let mut parameters = url::form_urlencoded::parse(query.as_bytes());
    parameters
        .next()
        .is_some_and(|(name, value)| name == "playback_reader" && value == expected_reader)
        && parameters.next().is_none()
}

fn player_request_identity(
    request: &HttpRequest,
    ledger: &TransferLedger,
) -> Option<ResourceIdentity> {
    let path = request.uri().path().strip_prefix("/hls/")?;
    let (session_id, resource_path) = path.split_once("/segments/")?;
    if session_id != ledger.binding.session_id || resource_path.contains('/') {
        return None;
    }
    ledger.player_resources.get(resource_path).cloned()
}

impl OriginBodyStream {
    fn finish(&mut self, may_complete: bool) {
        if self.finished {
            return;
        }
        self.finished = true;
        let mut event = self.seed.event.clone();
        let expected_bytes = event.range_end_exclusive.saturating_sub(event.range_start);
        event.body_complete = Some(
            may_complete
                && expected_bytes > 0
                && self.seed.framed_length == Some(expected_bytes)
                && self.bytes_observed == expected_bytes,
        );
        event.bytes_observed = Some(self.bytes_observed);
        event.completed_monotonic_seconds = monotonic_clock_seconds().ok();
        self.ledger.record_origin_event(event);
    }
}

impl Stream for OriginBodyStream {
    type Item = Result<Bytes, axum::Error>;

    fn poll_next(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let this = self.get_mut();
        match this.inner.as_mut().poll_next(context) {
            Poll::Ready(Some(Ok(bytes))) => {
                this.bytes_observed = this.bytes_observed.saturating_add(bytes.len() as u64);
                Poll::Ready(Some(Ok(bytes)))
            }
            Poll::Ready(Some(Err(error))) => {
                this.finish(false);
                Poll::Ready(Some(Err(error)))
            }
            Poll::Ready(None) => {
                this.finish(true);
                Poll::Ready(None)
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl Drop for OriginBodyStream {
    fn drop(&mut self) {
        self.finish(true);
    }
}

fn validated_origin_body_length(
    status: StatusCode,
    headers: &axum::http::HeaderMap,
    requested_start: u64,
    requested_end_exclusive: u64,
) -> Option<u64> {
    if status != StatusCode::PARTIAL_CONTENT || requested_end_exclusive <= requested_start {
        return None;
    }
    let expected_length = requested_end_exclusive.checked_sub(requested_start)?;
    let single_header = |name: axum::http::header::HeaderName| {
        let mut values = headers.get_all(name).iter();
        let value = values.next()?;
        values.next().is_none().then_some(value)
    };
    if headers.contains_key(axum::http::header::TRANSFER_ENCODING)
        || headers.contains_key(axum::http::header::CONTENT_ENCODING)
    {
        return None;
    }
    let content_length = parse_http_decimal(
        single_header(axum::http::header::CONTENT_LENGTH)?
            .to_str()
            .ok()?,
    )?;
    if content_length != expected_length {
        return None;
    }
    let content_range = single_header(axum::http::header::CONTENT_RANGE)?
        .to_str()
        .ok()?;
    let range = content_range.strip_prefix("bytes ")?;
    let (bounds, total) = range.split_once('/')?;
    let (start, inclusive_end) = bounds.split_once('-')?;
    let start = parse_http_decimal(start)?;
    let inclusive_end = parse_http_decimal(inclusive_end)?;
    let total = parse_http_decimal(total)?;
    let end_exclusive = inclusive_end.checked_add(1)?;
    (start == requested_start && end_exclusive == requested_end_exclusive && total > inclusive_end)
        .then_some(expected_length)
}

fn parse_http_decimal(value: &str) -> Option<u64> {
    (!value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit()))
        .then(|| value.parse::<u64>().ok())
        .flatten()
}

fn push_recent(
    events: &Mutex<VecDeque<RawRangeEvent>>,
    observed: &std::sync::atomic::AtomicU64,
    truncated: &AtomicBool,
    full_capture: bool,
    event: RawRangeEvent,
) {
    let _ = observed.fetch_update(Ordering::AcqRel, Ordering::Acquire, |value| {
        Some(value.saturating_add(1))
    });
    let Ok(mut events) = events.lock() else {
        return;
    };
    let limit = if full_capture {
        FULL_RANGE_EVENT_LIMIT
    } else {
        CAUSAL_EVENT_LIMIT
    };
    if events.len() >= limit {
        truncated.store(true, Ordering::Release);
        if full_capture {
            return;
        }
        events.pop_front();
    }
    events.push_back(event);
}

impl PlanLedger {
    fn insert(&mut self, plan_id: u64, captured: CapturedPlan) {
        if self.entries.contains_key(&plan_id) {
            return;
        }
        self.observed_candidates = self.observed_candidates.saturating_add(1);
        let limit = if self.full_capture {
            FULL_CAPTURE_RECORD_LIMIT
        } else {
            TRACKED_PLAN_LIMIT
        };
        if self.entries.len() >= limit {
            self.truncated = true;
            return;
        }
        self.order.push_back(plan_id);
        self.entries.insert(plan_id, captured);
    }
}

fn plan_matches_key(plan: &HighPreparationPlanObservation, key: &WindowKey) -> bool {
    plan.context_id.as_deref() == Some(key.context_id.as_str())
        && plan.session_id.as_deref() == Some(key.session_id.as_str())
        && plan.session_generation == Some(key.session_generation)
        && plan.target_variant_id.as_deref() == Some(key.variant_id.as_str())
        && plan
            .window_start_seconds
            .is_some_and(|value| value.to_bits() == key.start_bits)
        && plan
            .window_end_seconds
            .is_some_and(|value| value.to_bits() == key.end_bits)
}

fn plan_outcome_name(outcome: HighPreparationPlanOutcome) -> &'static str {
    match outcome {
        HighPreparationPlanOutcome::Admitted => "Admitted",
        HighPreparationPlanOutcome::Completed => "Completed",
        HighPreparationPlanOutcome::Deferred => "Deferred",
        HighPreparationPlanOutcome::Cancelled => "Cancelled",
        HighPreparationPlanOutcome::Failed => "Failed",
    }
}

fn defer_reason_name(reason: HighPreparationDeferReason) -> &'static str {
    match reason {
        HighPreparationDeferReason::Disabled => "Disabled",
        HighPreparationDeferReason::InvalidReader => "InvalidReader",
        HighPreparationDeferReason::NoCurrentContext => "NoCurrentContext",
        HighPreparationDeferReason::SessionUnavailable => "SessionUnavailable",
        HighPreparationDeferReason::MissingContentIdentity => "MissingContentIdentity",
        HighPreparationDeferReason::IneligiblePrimary => "IneligiblePrimary",
        HighPreparationDeferReason::InsufficientBuffer => "InsufficientBuffer",
        HighPreparationDeferReason::MissingOriginSupply => "MissingOriginSupply",
        HighPreparationDeferReason::MissingSidxMap => "MissingSidxMap",
        HighPreparationDeferReason::UnsafeWindow => "UnsafeWindow",
        HighPreparationDeferReason::RangeBatchLimit => "RangeBatchLimit",
        HighPreparationDeferReason::NoRuntime => "NoRuntime",
        HighPreparationDeferReason::ReaderStateLimit => "ReaderStateLimit",
        HighPreparationDeferReason::Cooldown => "Cooldown",
        HighPreparationDeferReason::AlreadyActive => "AlreadyActive",
        HighPreparationDeferReason::GlobalJobLimit => "GlobalJobLimit",
        HighPreparationDeferReason::WindowAlreadyReadable => "WindowAlreadyReadable",
        HighPreparationDeferReason::WindowNoLongerRelevant => "WindowNoLongerRelevant",
        HighPreparationDeferReason::CacheInspectionUnavailable => "CacheInspectionUnavailable",
        HighPreparationDeferReason::JobDeadlineExceeded => "JobDeadlineExceeded",
        HighPreparationDeferReason::OwnershipChanged => "OwnershipChanged",
        HighPreparationDeferReason::Seek => "Seek",
        HighPreparationDeferReason::PausedOrStopped => "PausedOrStopped",
        HighPreparationDeferReason::Preempted => "Preempted",
        HighPreparationDeferReason::RangeFailure => "RangeFailure",
        HighPreparationDeferReason::WindowNotReadable => "WindowNotReadable",
    }
}

fn coordinator_diagnostics(
    observation: &HighPreparationObservation,
    full_capture: bool,
) -> CoordinatorDiagnosticsReport {
    let history_limit = if full_capture {
        FULL_CAPTURE_RECORD_LIMIT
    } else {
        TRACKED_PLAN_LIMIT
    };
    let retained_from = observation.plan_history.len().saturating_sub(history_limit);
    let source_overflowed = full_capture && observation.plan_history_overflowed;
    CoordinatorDiagnosticsReport {
        admitted_plans: observation.admitted_plans,
        completed_plans: observation.completed_plans,
        deferred_plans: observation.deferred_plans,
        requested_resource_ranges: observation.requested_resource_ranges,
        readable_resource_ranges: observation.readable_resource_ranges,
        deferred_resource_ranges: observation.deferred_resource_ranges,
        recent_plans: observation.plan_history[retained_from..]
            .iter()
            .map(|plan| CoordinatorPlanSummaryReport {
                plan_id: plan.plan_id,
                outcome: plan_outcome_name(plan.outcome),
                defer_reason: plan.defer_reason.map(defer_reason_name),
                window_start_seconds: plan.window_start_seconds.filter(|value| value.is_finite()),
                window_end_seconds: plan.window_end_seconds.filter(|value| value.is_finite()),
                requested_resource_ranges: plan.requested_resource_ranges,
                readable_resource_ranges: plan.readable_resource_ranges,
                deferred_resource_ranges: plan.deferred_resource_ranges,
                selected_span_count: plan.selected_spans.len(),
                initial_inspection: plan.initial_inspection.map(Into::into),
                final_inspection: plan.final_inspection.map(Into::into),
            })
            .collect(),
        projected_history_truncated: source_overflowed
            || observation.plan_history.len() > history_limit,
        source_history_completeness: if full_capture && !source_overflowed {
            "complete"
        } else if source_overflowed {
            "incomplete"
        } else {
            "unknown"
        },
    }
}

fn span_kind_name(kind: HighPreparationResourceKind) -> &'static str {
    match kind {
        HighPreparationResourceKind::Video => "Video",
        HighPreparationResourceKind::Audio => "Audio",
    }
}

fn parse_half_open_range(headers: &axum::http::HeaderMap) -> Option<(u64, u64)> {
    let (start, inclusive_end) = numeric_range_header(headers)?;
    Some((start, inclusive_end.checked_add(1)?))
}

fn parse_single_half_open_range(headers: &axum::http::HeaderMap) -> Option<(u64, u64)> {
    let mut values = headers.get_all(axum::http::header::RANGE).iter();
    values.next()?;
    if values.next().is_some() {
        return None;
    }
    parse_half_open_range(headers)
}

fn exact_read_state(
    result: Result<Option<Vec<u8>>, crate::hls_range_cache::HlsRangeError>,
    expected: u64,
) -> ReadState {
    match result {
        Ok(Some(bytes)) if u64::try_from(bytes.len()).ok() == Some(expected) => ReadState::Readable,
        Ok(None) => ReadState::Missing,
        Ok(Some(_)) | Err(_) => ReadState::Unknown,
    }
}

fn selected_preparation_bytes(
    map: &PlaybackSidxMap,
    selected: &crate::playback_request_urgency::PlaybackSidxPreparationRange,
) -> Option<std::ops::Range<u64>> {
    let end = if selected.end_seconds == map.media_end_seconds()? {
        map.total_length()
    } else {
        selected.bytes.end
    };
    end.checked_sub(selected.bytes.start)?;
    Some(selected.bytes.start..end)
}

fn challenge_response_is_fresh(
    sample: &NativeSample,
    request_id: &str,
    ticket: &HlsPlaybackContextTicket,
    requested_at: f64,
    now: f64,
) -> bool {
    sample.sample_request_id == request_id
        && sample.context_id == ticket.context_id
        && sample.challenge == ticket.challenge
        && sample.reader_id == ticket.http_reader_id
        && sample.session_generation == ticket.session_generation
        && sample.sequence == ticket.next_sequence
        && sample.sample_monotonic_seconds.is_finite()
        && sample.sample_monotonic_seconds > requested_at
        && now.is_finite()
        && now >= sample.sample_monotonic_seconds
        && now - sample.sample_monotonic_seconds
            <= (ticket
                .validity_millis
                .min(HIGH_PREPARATION_CONTROL_VALIDITY_MILLIS) as f64
                / 1000.0)
        && sample
            .playhead_seconds
            .is_some_and(|value| value.is_finite() && value >= 0.0)
        && sample
            .continuous_buffered_end_seconds
            .is_some_and(|value| value.is_finite())
        && sample
            .continuous_buffered_end_seconds
            .zip(sample.playhead_seconds)
            .is_some_and(|(end, playhead)| end >= playhead)
        && sample
            .playback_rate
            .is_some_and(|value| value.is_finite() && value > 0.0 && value <= 16.0)
        && sample.time_control_status == "playing"
}

fn publish_challenge(directory: &Path, value: &NativeChallenge<'_>) -> Result<(), String> {
    let bytes = serde_json::to_vec(value)
        .map_err(|_| "native challenge could not be encoded".to_owned())?;
    if bytes.is_empty() || bytes.len() > CONTROL_MESSAGE_LIMIT {
        return Err("native challenge exceeded its 4 KiB limit".to_owned());
    }
    let temporary = directory.join(format!("challenge-{}.tmp", value.sample_request_id));
    let destination = directory.join("challenge.json");
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)
        .map_err(|_| "private native challenge file could not be created".to_owned())?;
    file.write_all(&bytes)
        .and_then(|()| file.sync_all())
        .map_err(|_| "private native challenge file could not be persisted".to_owned())?;
    fs::rename(&temporary, &destination)
        .map_err(|_| "native challenge could not be atomically published".to_owned())
}

fn native_sample_metadata_is_valid(metadata: &Metadata) -> bool {
    metadata.is_file()
        && metadata.len() > 0
        && metadata.len() <= CONTROL_MESSAGE_LIMIT as u64
        && metadata.permissions().mode() & 0o777 == 0o600
        && metadata.uid() == unsafe { libc::geteuid() }
}

// Length and mtime detect in-place content changes without treating rename or unlink metadata as mutation.
fn same_native_sample_content_state(before: &Metadata, after: &Metadata) -> bool {
    before.len() == after.len()
        && before.mtime() == after.mtime()
        && before.mtime_nsec() == after.mtime_nsec()
}

fn read_native_sample(path: &Path) -> Result<Option<NativeSample>, String> {
    read_native_sample_with_before_open(path, || {})
}

fn read_native_sample_with_before_open(
    path: &Path,
    before_open: impl FnOnce(),
) -> Result<Option<NativeSample>, String> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err("native sample metadata could not be inspected".to_owned()),
    };
    if !native_sample_metadata_is_valid(&metadata) {
        return Err("native sample was not a bounded private regular file".to_owned());
    }
    before_open();
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)
        .map_err(|_| "native sample could not be opened without following links".to_owned())?;
    let opened = file
        .metadata()
        .map_err(|_| "opened native sample metadata could not be verified".to_owned())?;
    if !native_sample_metadata_is_valid(&opened) {
        return Err("native sample was not a bounded private regular file".to_owned());
    }
    let same_object = opened.dev() == metadata.dev() && opened.ino() == metadata.ino();
    if same_object && !same_native_sample_content_state(&metadata, &opened) {
        return Err("native sample identity changed while it was opened".to_owned());
    }
    let mut bytes = Vec::with_capacity(opened.len() as usize);
    Read::by_ref(&mut file)
        .take(CONTROL_MESSAGE_LIMIT as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "native sample could not be read within its bound".to_owned())?;
    let after_read = file
        .metadata()
        .map_err(|_| "opened native sample metadata could not be verified".to_owned())?;
    if !native_sample_metadata_is_valid(&after_read) {
        return Err("native sample was not a bounded private regular file".to_owned());
    }
    if after_read.dev() != opened.dev()
        || after_read.ino() != opened.ino()
        || !same_native_sample_content_state(&opened, &after_read)
        || u64::try_from(bytes.len()).ok() != Some(after_read.len())
    {
        return Err("native sample identity changed while it was opened".to_owned());
    }
    if bytes.is_empty() || bytes.len() > CONTROL_MESSAGE_LIMIT {
        return Err("native sample exceeded its 4 KiB limit".to_owned());
    }
    let sample = serde_json::from_slice(&bytes)
        .map_err(|_| "native sample did not match the continuous-control schema".to_owned())?;
    Ok(same_object.then_some(sample))
}

async fn wait_for_native_sample(
    directory: &Path,
    request_id: &str,
    ticket: &HlsPlaybackContextTicket,
    requested_at: f64,
    probe: &AbortTask<Result<ProcessCapture, String>>,
) -> Result<Option<NativeSample>, String> {
    let validity = ticket
        .validity_millis
        .min(HIGH_PREPARATION_CONTROL_VALIDITY_MILLIS);
    if validity == 0 {
        return Err("server playback challenge had no validity window".to_owned());
    }
    let deadline = Instant::now() + Duration::from_millis(validity);
    let sample_path = directory.join("sample.json");
    loop {
        if probe.is_finished() {
            return Ok(None);
        }
        if let Some(sample) = read_native_sample(&sample_path)?
            && sample.sample_request_id == request_id
        {
            let now = monotonic_clock_seconds()?;
            if !challenge_response_is_fresh(&sample, request_id, ticket, requested_at, now) {
                return Err(
                    "native challenge response failed identity or freshness checks".to_owned(),
                );
            }
            return Ok(Some(sample));
        }
        if Instant::now() >= deadline {
            return Err("native challenge response exceeded its bounded validity".to_owned());
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

async fn capture_before_window(
    state: &AppState,
    session: &HlsPlaybackSession,
    binding: &ReaderBinding,
    sample: PlaybackTimingSample,
    sample_monotonic_seconds: f64,
) -> Option<BeforeWindow> {
    let accepted_identity = session
        .accepted_identity
        .clone()
        .filter(crate::bilibili_playback::BilibiliContentIdentity::is_complete)?;
    let protected_end =
        sample.playhead_seconds + HIGH_PREPARATION_PROTECTED_WALL_SECONDS * sample.playback_rate;
    if !protected_end.is_finite() || sample.continuous_buffered_end_seconds < protected_end {
        return None;
    }
    let window_start = protected_end.max(sample.continuous_buffered_end_seconds);
    let requested_end = window_start + HIGH_PREPARATION_WINDOW_SECONDS;
    if !window_start.is_finite() || !requested_end.is_finite() || requested_end <= window_start {
        return None;
    }

    let mut resources = vec![(
        HighPreparationResourceKind::Video,
        session.variant.video.clone(),
    )];
    resources.push((
        HighPreparationResourceKind::Audio,
        session.variant.audio.as_ref()?.clone(),
    ));
    let mut mapped = Vec::with_capacity(resources.len());
    let mut mapped_end = f64::INFINITY;
    for (kind, resource) in resources {
        let map = state.hls_cache.playback_sidx_map(
            &binding.session_id,
            binding.session_generation,
            &resource,
        )?;
        mapped_end = mapped_end.min(map.media_end_seconds()?);
        mapped.push((kind, resource, map));
    }
    let window_end = requested_end.min(mapped_end);
    if !window_end.is_finite() || window_end <= window_start {
        return None;
    }

    let mut ranges = Vec::with_capacity(mapped.len());
    for (kind, resource, map) in mapped {
        let selected = map.preparation_range_for_window(window_start, window_end)?;
        let bytes = selected_preparation_bytes(&map, &selected)?;
        let expected = bytes.end.checked_sub(bytes.start)?;
        if expected == 0 {
            return None;
        }
        let before = exact_read_state(
            state
                .hls_cache
                .read_resource_range(&binding.session_id, &resource, bytes.clone())
                .await,
            expected,
        );
        ranges.push(CandidateRange {
            kind,
            resource,
            map,
            bytes,
            start_seconds: selected.start_seconds,
            end_seconds: selected.end_seconds,
            before,
        });
    }

    Some(BeforeWindow {
        key: WindowKey {
            context_id: binding.context_id.clone(),
            session_id: binding.session_id.clone(),
            session_generation: binding.session_generation,
            variant_id: session.variant.id.clone(),
            start_bits: window_start.to_bits(),
            end_bits: window_end.to_bits(),
        },
        accepted_identity,
        start_seconds: window_start,
        end_seconds: window_end,
        sample_monotonic_seconds,
        ranges,
    })
}

fn plan_selected_ranges_match(
    plan: &HighPreparationPlanObservation,
    before: &BeforeWindow,
    binding: &ReaderBinding,
) -> bool {
    if plan.context_id.as_deref() != Some(binding.context_id.as_str())
        || plan.http_reader_id.as_deref() != Some(binding.reader_id.as_str())
        || plan.session_id.as_deref() != Some(binding.session_id.as_str())
        || plan.session_generation != Some(binding.session_generation)
        || plan.target_variant_id.as_deref() != Some(before.key.variant_id.as_str())
        || plan.window_start_seconds.map(f64::to_bits) != Some(before.key.start_bits)
        || plan.window_end_seconds.map(f64::to_bits) != Some(before.key.end_bits)
        || plan.selected_spans.len() != before.ranges.len()
    {
        return false;
    }
    plan.selected_spans
        .iter()
        .zip(&before.ranges)
        .all(|(span, range)| {
            span.kind == range.kind
                && span.start_seconds.to_bits() == range.start_seconds.to_bits()
                && span.end_seconds.to_bits() == range.end_seconds.to_bits()
                && span.byte_length == range.bytes.end.saturating_sub(range.bytes.start)
        })
}

async fn capture_final_states(state: &AppState, before: &BeforeWindow) -> (Vec<ReadState>, bool) {
    let Some(current) = state
        .hls_sessions
        .get_with_generation(&before.key.session_id)
        .filter(|handle| handle.generation == before.key.session_generation)
    else {
        return (vec![ReadState::Unknown; before.ranges.len()], false);
    };
    let stable_identity = current.session.accepted_identity.as_ref()
        == Some(&before.accepted_identity)
        && current.session.variant.id == before.key.variant_id;
    let mut states = Vec::with_capacity(before.ranges.len());
    let mut stable_maps = stable_identity;
    for range in &before.ranges {
        let current_map = state.hls_cache.playback_sidx_map(
            &before.key.session_id,
            before.key.session_generation,
            &range.resource,
        );
        let map_is_stable = current_map
            .as_ref()
            .is_some_and(|map| Arc::ptr_eq(map, &range.map));
        stable_maps &= map_is_stable;
        if !map_is_stable {
            states.push(ReadState::Unknown);
            continue;
        }
        let expected = range.bytes.end.saturating_sub(range.bytes.start);
        let state = exact_read_state(
            state
                .hls_cache
                .read_resource_range(&before.key.session_id, &range.resource, range.bytes.clone())
                .await,
            expected,
        );
        states.push(state);
    }
    (states, stable_maps)
}

async fn open_generated_context(
    state: &AppState,
    session_id: &str,
    generation: u64,
    reader_id: &str,
) -> Result<HlsPlaybackContextTicket, String> {
    CacheGrpcService::new(state.clone())
        .open_hls_playback_context(GrpcRequest::new(OpenHlsPlaybackContextRequest {
            session_id: session_id.to_owned(),
            expected_session_generation: generation,
            http_reader_id: reader_id.to_owned(),
        }))
        .await
        .map(|response| response.into_inner())
        .map_err(|_| "in-process generated Open rejected the test playback binding".to_owned())
}

async fn close_generated_context(state: &AppState, context_id: &str) -> Result<(), String> {
    CacheGrpcService::new(state.clone())
        .close_hls_playback_context(GrpcRequest::new(CloseHlsPlaybackContextRequest {
            context_id: context_id.to_owned(),
        }))
        .await
        .map(|_| ())
        .map_err(|_| "in-process generated Close did not retire the test context".to_owned())
}

fn retain_plan_candidates(
    ledger: &mut PlanLedger,
    plans: &[HighPreparationPlanObservation],
    candidate: Option<&BeforeWindow>,
    binding: &ReaderBinding,
) {
    let Some(before) = candidate else {
        return;
    };
    for plan in plans {
        if plan.plan_id == 0
            || (plan.requested_resource_ranges == 0
                && plan.outcome != HighPreparationPlanOutcome::Admitted)
            || !plan_matches_key(plan, &before.key)
            || !plan_selected_ranges_match(plan, before, binding)
        {
            continue;
        }
        ledger.insert(
            plan.plan_id,
            CapturedPlan {
                before: before.clone(),
                observation: plan.clone(),
                admitted_sample_monotonic_seconds: before.sample_monotonic_seconds,
                terminal_observed_monotonic_seconds: None,
                final_states: None,
                stable_maps: false,
                origin_overlap_witness: None,
                player_overlap_witness: None,
            },
        );
    }
}

fn origin_event_matches_plan(
    event: &RawRangeEvent,
    captured: &CapturedPlan,
    range: &CandidateRange,
) -> bool {
    event.status_code == StatusCode::PARTIAL_CONTENT.as_u16()
        && event.body_complete == Some(true)
        && event.request_started_monotonic_seconds >= captured.admitted_sample_monotonic_seconds
        && event.bytes_observed == Some(event.range_end_exclusive.saturating_sub(event.range_start))
        && event_overlaps_range(event, range)
}

fn player_event_matches_plan(
    event: &RawRangeEvent,
    captured: &CapturedPlan,
    range: &CandidateRange,
) -> bool {
    event.status_code == StatusCode::PARTIAL_CONTENT.as_u16()
        && event.request_started_monotonic_seconds >= captured.admitted_sample_monotonic_seconds
        && event_overlaps_range(event, range)
}

fn retain_transfer_witnesses(ledger: &mut PlanLedger, transfers: &TransferLedger) {
    let Ok(origin_events) = transfers.origin_events.lock() else {
        return;
    };
    let Ok(player_events) = transfers.player_events.lock() else {
        return;
    };
    for captured in ledger.entries.values_mut() {
        if captured.origin_overlap_witness.is_none() {
            captured.origin_overlap_witness = captured.before.ranges.iter().find_map(|range| {
                origin_events
                    .iter()
                    .find(|event| origin_event_matches_plan(event, captured, range))
                    .cloned()
            });
        }
        if captured.player_overlap_witness.is_none() {
            captured.player_overlap_witness = captured.before.ranges.iter().find_map(|range| {
                player_events
                    .iter()
                    .find(|event| player_event_matches_plan(event, captured, range))
                    .cloned()
            });
        }
    }
}

async fn refresh_plan_ledger(
    state: &AppState,
    observation: &HighPreparationObservation,
    ledger: &mut PlanLedger,
    transfers: &TransferLedger,
    candidate: Option<BeforeWindow>,
    binding: &ReaderBinding,
) -> Result<(), String> {
    retain_plan_candidates(
        ledger,
        &observation.plan_history,
        candidate.as_ref(),
        binding,
    );

    let updates = observation
        .plan_history
        .iter()
        .filter(|plan| ledger.entries.contains_key(&plan.plan_id))
        .map(|plan| (plan.plan_id, plan.clone()))
        .collect::<Vec<_>>();
    for (plan_id, plan) in updates {
        let needs_final_read = ledger.entries.get(&plan_id).is_some_and(|entry| {
            plan.outcome != HighPreparationPlanOutcome::Admitted && entry.final_states.is_none()
        });
        let final_read = if needs_final_read {
            let before = ledger
                .entries
                .get(&plan_id)
                .map(|entry| entry.before.clone())
                .ok_or_else(|| "captured plan disappeared before final inspection".to_owned())?;
            Some(capture_final_states(state, &before).await)
        } else {
            None
        };
        if let Some(entry) = ledger.entries.get_mut(&plan_id) {
            entry.observation = plan.clone();
            if let Some((states, stable_maps)) = final_read {
                entry.final_states = Some(states);
                entry.stable_maps = stable_maps;
                entry.terminal_observed_monotonic_seconds = monotonic_clock_seconds().ok();
            }
        }
    }
    retain_transfer_witnesses(ledger, transfers);
    Ok(())
}

// Keep the generated-control and fixture inputs explicit at this test boundary.
#[allow(clippy::too_many_arguments)]
async fn submit_challenged_update(
    state: &AppState,
    session: &HlsPlaybackSession,
    binding: &ReaderBinding,
    control_directory: &Path,
    probe: &AbortTask<Result<ProcessCapture, String>>,
    ticket: &HlsPlaybackContextTicket,
    ledger: &mut PlanLedger,
    transfers: &TransferLedger,
    capture_before_state: bool,
) -> Result<Option<(HlsPlaybackContextTicket, HighPreparationObservation)>, ControlUpdateFailure> {
    if ticket.context_id != binding.context_id
        || ticket.http_reader_id != binding.reader_id
        || ticket.session_id != binding.session_id
        || ticket.session_generation != binding.session_generation
    {
        return Err("server ticket no longer matches its reader/context binding"
            .to_owned()
            .into());
    }
    let request_id = Uuid::new_v4().to_string();
    let requested_at = monotonic_clock_seconds()?;
    let challenge = NativeChallenge {
        schema_version: 1,
        sample_request_id: &request_id,
        context_id: &ticket.context_id,
        challenge: &ticket.challenge,
        reader_id: &ticket.http_reader_id,
        session_generation: ticket.session_generation,
        sequence: ticket.next_sequence,
        validity_millis: ticket
            .validity_millis
            .min(HIGH_PREPARATION_CONTROL_VALIDITY_MILLIS),
    };
    publish_challenge(control_directory, &challenge)?;
    let Some(native) =
        wait_for_native_sample(control_directory, &request_id, ticket, requested_at, probe).await?
    else {
        return Ok(None);
    };
    let sample = PlaybackTimingSample {
        playhead_seconds: native
            .playhead_seconds
            .ok_or_else(|| "native playhead was unavailable".to_owned())?,
        continuous_buffered_end_seconds: native
            .continuous_buffered_end_seconds
            .ok_or_else(|| "native continuous loaded end was unavailable".to_owned())?,
        playback_rate: native
            .playback_rate
            .ok_or_else(|| "native playback rate was unavailable".to_owned())?,
    };
    let candidate = if capture_before_state {
        capture_before_window(
            state,
            session,
            binding,
            sample,
            native.sample_monotonic_seconds,
        )
        .await
    } else {
        None
    };
    let now = monotonic_clock_seconds()?;
    if !challenge_response_is_fresh(&native, &request_id, ticket, requested_at, now) {
        return Err(
            "native sample expired before its generated Update was submitted"
                .to_owned()
                .into(),
        );
    }
    let next = CacheGrpcService::new(state.clone())
        .update_hls_playback_context(GrpcRequest::new(UpdateHlsPlaybackContextRequest {
            context_id: ticket.context_id.clone(),
            challenge: ticket.challenge.clone(),
            sequence: ticket.next_sequence,
            sample: Some(HlsPlaybackTimingSample {
                playhead_seconds: sample.playhead_seconds,
                continuous_buffered_end_seconds: sample.continuous_buffered_end_seconds,
                playback_rate: sample.playback_rate,
            }),
        }))
        .await
        .map_err(|status| ControlUpdateFailure {
            message: "in-process generated Update rejected the fresh native sample".to_owned(),
            update_status_code: Some(update_status_code_name(status.code())),
        })?
        .into_inner();
    if next.context_id != ticket.context_id
        || next.http_reader_id != binding.reader_id
        || next.session_id != binding.session_id
        || next.session_generation != binding.session_generation
        || next.next_sequence != ticket.next_sequence.saturating_add(1)
        || next.challenge == ticket.challenge
    {
        return Err(
            "generated Update returned a stale or mismatched next ticket"
                .to_owned()
                .into(),
        );
    }
    let observation = state.hls_high_preparation.observation_for_tests();
    refresh_plan_ledger(state, &observation, ledger, transfers, candidate, binding).await?;
    Ok(Some((next, observation)))
}

fn selected_span_reports(
    captured: &CapturedPlan,
    binding: &ReaderBinding,
) -> Vec<SelectedSpanReport> {
    let final_states = captured.final_states.as_deref().unwrap_or(&[]);
    captured
        .before
        .ranges
        .iter()
        .enumerate()
        .map(|(index, range)| {
            let after = if captured.stable_maps {
                final_states
                    .get(index)
                    .copied()
                    .unwrap_or(ReadState::Unknown)
            } else {
                ReadState::Unknown
            };
            let lower_bound = readable_transition_lower_bound(range.before, after);
            SelectedSpanReport {
                kind: span_kind_name(range.kind),
                resource_id: range.resource.id.clone(),
                variant_id: captured.before.key.variant_id.clone(),
                context_id: binding.context_id.clone(),
                session_id: binding.session_id.clone(),
                session_generation: binding.session_generation,
                logical_window_start_seconds: captured.before.start_seconds,
                logical_window_end_seconds: captured.before.end_seconds,
                byte_range_start: range.bytes.start,
                byte_range_end_exclusive: range.bytes.end,
                before_read_state: range.before.label(),
                after_read_state: after.label(),
                newly_readable_bytes_lower_bound: lower_bound,
                readable: after == ReadState::Readable,
            }
        })
        .collect()
}

fn event_overlaps_range(event: &RawRangeEvent, range: &CandidateRange) -> bool {
    event.resource_id == range.resource.id
        && event.kind == range.kind
        && event.range_start < range.bytes.end
        && range.bytes.start < event.range_end_exclusive
}

fn reported_transfer(
    event: &RawRangeEvent,
    captured: &CapturedPlan,
    binding: &ReaderBinding,
    range: &CandidateRange,
    full_capture: bool,
) -> RangeTransferReport {
    RangeTransferReport {
        kind: full_capture.then(|| span_kind_name(range.kind)),
        context_id: binding.context_id.clone(),
        reader_id: binding.reader_id.clone(),
        session_id: binding.session_id.clone(),
        session_generation: binding.session_generation,
        variant_id: captured.before.key.variant_id.clone(),
        resource_id: range.resource.id.clone(),
        logical_window_start_seconds: captured.before.start_seconds,
        logical_window_end_seconds: captured.before.end_seconds,
        range_start: event.range_start,
        range_end_exclusive: event.range_end_exclusive,
        status_code: event.status_code,
        body_complete: event.body_complete,
        bytes_observed: event.bytes_observed,
        request_started_monotonic_seconds: event.request_started_monotonic_seconds,
        completed_monotonic_seconds: event.completed_monotonic_seconds,
    }
}

struct PlanAssessment {
    report: PlanReport,
    recovery: RecoveryPreparationReport,
    origin_events: Vec<RangeTransferReport>,
    player_events: Vec<RangeTransferReport>,
    eligible: bool,
}

fn assess_plan(
    captured: &CapturedPlan,
    binding: &ReaderBinding,
    transfers: &TransferLedger,
) -> PlanAssessment {
    let spans = selected_span_reports(captured, binding);
    let lower_bound = spans
        .iter()
        .map(|span| span.newly_readable_bytes_lower_bound)
        .sum::<u64>();
    let all_final_readable = !spans.is_empty() && spans.iter().all(|span| span.readable);
    let initial_incomplete = captured.observation.initial_window_readable == Some(false);
    let final_complete = captured.observation.window_readable && all_final_readable;
    let mut origin_events = Vec::new();
    let mut player_events = Vec::new();

    if let Ok(events) = transfers.origin_events.lock() {
        for range in &captured.before.ranges {
            if let Some(event) = events
                .iter()
                .find(|event| origin_event_matches_plan(event, captured, range))
            {
                origin_events.push(reported_transfer(
                    event,
                    captured,
                    binding,
                    range,
                    transfers.full_capture,
                ));
            }
        }
    }
    if origin_events.is_empty()
        && let Some(event) = captured.origin_overlap_witness.as_ref()
        && let Some(range) = captured
            .before
            .ranges
            .iter()
            .find(|range| origin_event_matches_plan(event, captured, range))
    {
        origin_events.push(reported_transfer(
            event,
            captured,
            binding,
            range,
            transfers.full_capture,
        ));
    }
    if let Ok(events) = transfers.player_events.lock() {
        for range in &captured.before.ranges {
            if let Some(event) = events
                .iter()
                .find(|event| player_event_matches_plan(event, captured, range))
            {
                player_events.push(reported_transfer(
                    event,
                    captured,
                    binding,
                    range,
                    transfers.full_capture,
                ));
            }
        }
    }
    if player_events.is_empty()
        && let Some(event) = captured.player_overlap_witness.as_ref()
        && let Some(range) = captured
            .before
            .ranges
            .iter()
            .find(|range| player_event_matches_plan(event, captured, range))
    {
        player_events.push(reported_transfer(
            event,
            captured,
            binding,
            range,
            transfers.full_capture,
        ));
    }
    let completed_origin_overlap = !origin_events.is_empty();
    let player_overlap = !player_events.is_empty();
    let player_status = if player_overlap {
        "yes"
    } else if transfers.player_events_truncated.load(Ordering::Acquire) {
        "unknown"
    } else {
        "no"
    };
    let stable_ranges = captured.stable_maps
        && captured.final_states.as_ref().is_some_and(|states| {
            states.len() == captured.before.ranges.len()
                && states.iter().all(|state| *state == ReadState::Readable)
        });
    let initial_missing_to_final_readable =
        initial_incomplete && final_complete && stable_ranges && lower_bound > 0;
    let eligible = captured.observation.outcome == HighPreparationPlanOutcome::Completed
        && initial_missing_to_final_readable
        && completed_origin_overlap
        && player_overlap;

    let plan_report = PlanReport {
        plan_id: captured.observation.plan_id,
        context_id: captured.before.key.context_id.clone(),
        reader_id: binding.reader_id.clone(),
        session_id: captured.before.key.session_id.clone(),
        session_generation: captured.before.key.session_generation,
        target_variant_id: captured.observation.target_variant_id.clone(),
        window_start_seconds: captured.before.start_seconds,
        window_end_seconds: captured.before.end_seconds,
        initial_window_readable: captured.observation.initial_window_readable,
        initial_inspection: captured.observation.initial_inspection.map(Into::into),
        final_inspection: captured.observation.final_inspection.map(Into::into),
        outcome: plan_outcome_name(captured.observation.outcome),
        window_readable: captured.observation.window_readable,
        admitted_sample_monotonic_seconds: captured.admitted_sample_monotonic_seconds,
        terminal_observed_monotonic_seconds: captured.terminal_observed_monotonic_seconds,
        selected_spans: spans.clone(),
    };
    let recovery = RecoveryPreparationReport {
        plan_id: captured.observation.plan_id,
        window_start_seconds: captured.before.start_seconds,
        window_end_seconds: captured.before.end_seconds,
        completed: captured.observation.outcome == HighPreparationPlanOutcome::Completed,
        initial_window_readable: captured.observation.initial_window_readable,
        window_readable: captured.observation.window_readable && stable_ranges,
        initial_missing_to_final_readable,
        newly_readable_bytes_lower_bound: lower_bound,
        newly_readable_semantics: "one_byte_lower_bound_per_exact_range_none_to_full_some_transition",
        completed_origin_range_overlaps: completed_origin_overlap,
        player_range_overlap_status: player_status,
        admitted_sample_monotonic_seconds: captured.admitted_sample_monotonic_seconds,
        terminal_observed_monotonic_seconds: captured.terminal_observed_monotonic_seconds,
        selected_spans: spans,
    };
    PlanAssessment {
        report: plan_report,
        recovery,
        origin_events,
        player_events,
        eligible,
    }
}

fn full_range_observation(event: &RawRangeEvent) -> FullRangeObservationReport {
    FullRangeObservationReport {
        resource_id: event.resource_id.clone(),
        kind: span_kind_name(event.kind),
        range_start: event.range_start,
        range_end_exclusive: event.range_end_exclusive,
        status_code: event.status_code,
        body_complete: event.body_complete,
        bytes_observed: event.bytes_observed,
        request_started_monotonic_seconds: event.request_started_monotonic_seconds,
        completed_monotonic_seconds: event.completed_monotonic_seconds,
    }
}

fn full_range_observations(
    transfers: &TransferLedger,
) -> Result<FullRangeObservationsReport, String> {
    let origin = transfers
        .origin_events
        .lock()
        .map_err(|_| "full origin range observation lock was poisoned".to_owned())?;
    let player = transfers
        .player_events
        .lock()
        .map_err(|_| "full player range observation lock was poisoned".to_owned())?;
    Ok(FullRangeObservationsReport {
        origin: origin.iter().map(full_range_observation).collect(),
        player: player.iter().map(full_range_observation).collect(),
    })
}

fn decode_first_recovery_high(probe: &Value) -> Option<f64> {
    let entries = probe
        .get("video_size_expectations")?
        .get("entries")?
        .as_array()?;
    let high = entries.get(2)?;
    if !high.get("matched")?.as_bool()? {
        return None;
    }
    high.get("samples")?
        .as_array()?
        .first()?
        .get("observed_monotonic_seconds")?
        .as_f64()
        .filter(|value| value.is_finite() && *value > 0.0)
}

fn project_recovery_measurement(
    probe: &Value,
    recovery_monotonic_seconds: Option<f64>,
) -> RecoveryMeasurementReport {
    let recovery_monotonic_seconds =
        recovery_monotonic_seconds.filter(|value| value.is_finite() && *value > 0.0);
    let high_samples = probe
        .get("video_size_expectations")
        .and_then(|value| value.get("entries"))
        .and_then(Value::as_array)
        .and_then(|entries| entries.get(2))
        .filter(|entry| entry.get("matched").and_then(Value::as_bool) == Some(true))
        .and_then(|entry| entry.get("samples"))
        .and_then(Value::as_array)
        .and_then(|samples| {
            if samples.len() > RECOVERY_HIGH_SAMPLE_LIMIT {
                return None;
            }
            let projected = samples
                .iter()
                .map(|sample| {
                    let display_time_seconds = sample
                        .get("display_time_seconds")
                        .and_then(Value::as_f64)
                        .filter(|value| value.is_finite() && *value >= 0.0)?;
                    let observed_monotonic_seconds = sample
                        .get("observed_monotonic_seconds")
                        .and_then(Value::as_f64)
                        .filter(|value| value.is_finite() && *value > 0.0)?;
                    Some(RecoveryHighSampleReport {
                        display_time_seconds,
                        observed_monotonic_seconds,
                    })
                })
                .collect::<Option<Vec<_>>>()?;
            if projected.windows(2).any(|pair| {
                pair[0].display_time_seconds >= pair[1].display_time_seconds
                    || pair[0].observed_monotonic_seconds >= pair[1].observed_monotonic_seconds
            }) {
                return None;
            }
            Some(projected)
        })
        .unwrap_or_default();
    let timeline = probe.get("playback_timeline").and_then(|timeline| {
        let truncated = timeline.get("truncated")?.as_bool()?;
        let samples = timeline.get("samples")?.as_array()?;
        if samples.len() > RECOVERY_TIMELINE_SAMPLE_LIMIT {
            return None;
        }
        let projected = samples
            .iter()
            .map(|sample| {
                let observed_monotonic_seconds = sample
                    .get("observed_monotonic_seconds")
                    .and_then(Value::as_f64)
                    .filter(|value| value.is_finite() && *value > 0.0)?;
                let playhead_seconds = match sample.get("playhead_seconds") {
                    Some(Value::Null) | None => None,
                    Some(value) => Some(
                        value
                            .as_f64()
                            .filter(|value| value.is_finite() && *value >= 0.0)?,
                    ),
                };
                let time_control_status =
                    match sample.get("time_control_status").and_then(Value::as_str)? {
                        "playing" => "playing",
                        "waiting" => "waiting",
                        "paused" => "paused",
                        _ => "other",
                    };
                Some(RecoveryTimelineSampleReport {
                    observed_monotonic_seconds,
                    playhead_seconds,
                    time_control_status,
                })
            })
            .collect::<Option<Vec<_>>>()?;
        if projected
            .windows(2)
            .any(|pair| pair[0].observed_monotonic_seconds >= pair[1].observed_monotonic_seconds)
        {
            return None;
        }
        Some(RecoveryTimelineReport {
            truncated,
            samples: projected,
        })
    });
    let access_log = probe.get("access_log_observations").and_then(|access_log| {
        let truncated = access_log.get("truncated")?.as_bool()?;
        let events = access_log.get("events")?.as_array()?;
        if events.len() > RECOVERY_ACCESS_LOG_EVENT_LIMIT {
            return None;
        }
        let projected = events
            .iter()
            .map(|event| {
                let event_index = event.get("event_index")?.as_u64()?;
                let stalls = match event.get("stalls") {
                    Some(Value::Null) | None => None,
                    Some(value) => Some(value.as_u64()?),
                };
                Some(RecoveryAccessLogEventReport {
                    event_index,
                    stalls,
                })
            })
            .collect::<Option<Vec<_>>>()?;
        Some(RecoveryAccessLogReport {
            truncated,
            events: projected,
        })
    });

    RecoveryMeasurementReport {
        recovery_monotonic_seconds,
        high_samples,
        timeline,
        access_log,
    }
}

fn first_high_request(report: &ReportStore) -> Option<RecoveryRangeRequest> {
    let report = report.lock().ok()?;
    let request = report.requests.first_recovery_high_range_request.as_ref()?;
    Some(RecoveryRangeRequest {
        elapsed_ms: request.elapsed_ms,
        monotonic_seconds: request.monotonic_seconds,
        range_start: request.range_start,
        range_length: request.range_length,
        status_code: request.status_code,
    })
}

fn first_completed_high_body(transfers: &TransferLedger) -> Option<FirstCompletedSourceBody> {
    let event = transfers.first_recovery_high_body.lock().ok()?.clone()?;
    Some(FirstCompletedSourceBody {
        resource_id: event.resource_id,
        range_start: event.range_start,
        range_end_exclusive: event.range_end_exclusive,
        status_code: event.status_code,
        body_complete: event.body_complete == Some(true),
        bytes_observed: event.bytes_observed.unwrap_or_default(),
        request_started_monotonic_seconds: event.request_started_monotonic_seconds,
        completed_monotonic_seconds: event.completed_monotonic_seconds,
    })
}

fn first_recovery_high_video_media_ingress(
    transfers: &TransferLedger,
) -> Option<FirstRecoveryHighVideoMediaIngressReport> {
    let handle = transfers
        .first_recovery_high_video_media_ingress
        .lock()
        .ok()?
        .as_ref()
        .cloned()?;
    let event = handle.lock().ok()?;
    Some(FirstRecoveryHighVideoMediaIngressReport {
        resource_id: event.resource_id.clone(),
        range_start: event.range_start,
        range_end_exclusive: event.range_end_exclusive,
        fragment_ordinal_zero_based: event.fragment_ordinal_zero_based,
        media_start_seconds: event.media_start_seconds,
        media_end_seconds: event.media_end_seconds,
        request_observed_monotonic_seconds: event.request_observed_monotonic_seconds,
        handler_response_observed: event.handler_response_observed,
        handler_status_code: event.handler_status_code,
        handler_headers_returned_monotonic_seconds: event
            .handler_headers_returned_monotonic_seconds,
        handler_headers_returned_semantics: "next_handler_response_returned; not_client_byte_receipt",
    })
}

fn high_video_media_ingress_capture_status(
    transfers: &TransferLedger,
    ingress: &Option<FirstRecoveryHighVideoMediaIngressReport>,
) -> (&'static str, Option<&'static str>) {
    if ingress.is_some() {
        return ("captured", None);
    }
    match transfers.advertised_high_video_ranges.get() {
        None => (
            "unavailable",
            Some("advertised_range_mapping_not_initialized"),
        ),
        Some(index) if index.unavailable_reason.is_some() => {
            ("unavailable", index.unavailable_reason)
        }
        Some(_) => ("no_matching_request", None),
    }
}

fn project_avmetrics_rendition_switches(
    native_probe: &Value,
) -> Option<AvmetricsRenditionSwitchesReport> {
    let root = native_probe
        .get("avmetrics_rendition_switches")?
        .as_object()?;
    if root.get("schema_version")?.as_u64()? != 1
        || root.get("clock")?.as_str()? != "CLOCK_MONOTONIC"
    {
        return None;
    }
    let status = root.get("status")?.as_str()?;
    if status.is_empty() || status.len() > 64 {
        return None;
    }
    let starts_count = bounded_counter(root.get("starts_count")?)?;
    let completions_count = bounded_counter(root.get("completions_count")?)?;
    let stream_error_count = bounded_counter(root.get("stream_error_count")?)?;
    let source_truncated = root.get("truncated")?.as_bool()?;
    let source_dropped_count = bounded_counter(root.get("dropped_count")?)?;
    let source_events = root.get("events")?.as_array()?;
    if source_events.len() > 64 {
        return None;
    }
    let events = source_events
        .iter()
        .take(AVMETRICS_ARM_EVENT_LIMIT)
        .map(project_avmetrics_rendition_switch_event)
        .collect::<Option<Vec<_>>>()?;
    let arm_projection_dropped_count =
        u64::try_from(source_events.len().saturating_sub(events.len())).ok()?;
    Some(AvmetricsRenditionSwitchesReport {
        schema_version: 1,
        clock: "CLOCK_MONOTONIC",
        status: status.to_owned(),
        starts_count,
        completions_count,
        stream_error_count,
        source_truncated,
        source_dropped_count,
        arm_projection_truncated: arm_projection_dropped_count > 0,
        arm_projection_dropped_count,
        events,
    })
}

fn bounded_counter(value: &Value) -> Option<u64> {
    value.as_u64().filter(|value| *value <= 1_000_000_000)
}

fn nullable_finite_number(
    object: &serde_json::Map<String, Value>,
    name: &str,
    maximum: f64,
) -> Option<Option<f64>> {
    match object.get(name)? {
        Value::Null => Some(None),
        Value::Number(number) => {
            let value = number.as_f64()?;
            (value.is_finite() && value >= 0.0 && value <= maximum).then_some(Some(value))
        }
        _ => None,
    }
}

fn nullable_bounded_u64(
    object: &serde_json::Map<String, Value>,
    name: &str,
    maximum: u64,
) -> Option<Option<u64>> {
    match object.get(name)? {
        Value::Null => Some(None),
        Value::Number(number) => {
            let value = number.as_u64()?;
            (value <= maximum).then_some(Some(value))
        }
        _ => None,
    }
}

fn nullable_dimension(object: &serde_json::Map<String, Value>, name: &str) -> Option<Option<u32>> {
    match nullable_bounded_u64(object, name, AVMETRICS_DIMENSION_LIMIT)? {
        Some(value) => Some(Some(u32::try_from(value).ok()?)),
        None => Some(None),
    }
}

fn nullable_bool(object: &serde_json::Map<String, Value>, name: &str) -> Option<Option<bool>> {
    match object.get(name)? {
        Value::Null => Some(None),
        Value::Bool(value) => Some(Some(*value)),
        _ => None,
    }
}

fn project_avmetrics_rendition_switch_event(
    value: &Value,
) -> Option<AvmetricsRenditionSwitchEventReport> {
    let event = value.as_object()?;
    let sequence = event.get("sequence")?.as_u64().filter(|value| *value > 0)?;
    let kind = match event.get("kind")?.as_str()? {
        "switch_start" => "switch_start",
        "switch_complete" => "switch_complete",
        _ => return None,
    };
    Some(AvmetricsRenditionSwitchEventReport {
        sequence,
        kind,
        media_time_seconds: nullable_finite_number(
            event,
            "media_time_seconds",
            AVMETRICS_MEDIA_TIME_LIMIT_SECONDS,
        )?,
        callback_monotonic_seconds: nullable_finite_number(
            event,
            "callback_monotonic_seconds",
            AVMETRICS_MONOTONIC_TIME_LIMIT_SECONDS,
        )?,
        from_bitrate_bps: nullable_bounded_u64(
            event,
            "from_bitrate_bps",
            AVMETRICS_BITRATE_LIMIT_BPS,
        )?,
        to_bitrate_bps: nullable_bounded_u64(event, "to_bitrate_bps", AVMETRICS_BITRATE_LIMIT_BPS)?,
        from_width: nullable_dimension(event, "from_width")?,
        from_height: nullable_dimension(event, "from_height")?,
        to_width: nullable_dimension(event, "to_width")?,
        to_height: nullable_dimension(event, "to_height")?,
        did_succeed: nullable_bool(event, "did_succeed")?,
    })
}

fn inconclusive_reason(assessments: &[PlanAssessment]) -> String {
    let Some(assessment) = assessments.last() else {
        return "no_recovery_plan_with_exact_before_state".to_owned();
    };
    let recovery = &assessment.recovery;
    if recovery.completed && recovery.initial_window_readable != Some(false) {
        "recovery_window_was_not_proven_initially_incomplete".to_owned()
    } else if !recovery.completed || !recovery.window_readable {
        "selected_required_audio_video_ranges_did_not_finish_readable".to_owned()
    } else if recovery.newly_readable_bytes_lower_bound == 0 {
        "no_exact_missing_to_readable_range_transition_was_proven".to_owned()
    } else if !recovery.completed_origin_range_overlaps {
        "no_completed_origin_range_overlap_after_plan_admission".to_owned()
    } else if recovery.player_range_overlap_status != "yes" {
        "no_matching_reader_bound_player_range_overlap_was_proven".to_owned()
    } else {
        "recovery_plan_did_not_meet_every_eligibility_guard".to_owned()
    }
}

fn probe_toggle_report(
    preparation_enabled: bool,
    probe_enabled: bool,
    observation: OriginRecoveryProbeSampleObservation,
) -> Result<ProbeToggleReport, String> {
    let first_attempt = observation.first_attempt_monotonic_seconds;
    let first_success = observation.first_successful_sample_monotonic_seconds;
    let valid_timestamp = |value: Option<f64>| {
        value.is_some_and(|timestamp| timestamp.is_finite() && timestamp > 0.0)
    };
    if !preparation_enabled
        || observation.successful_samples > observation.attempts
        || (observation.attempts == 0 && first_attempt.is_some())
        || (observation.attempts > 0 && !valid_timestamp(first_attempt))
        || (observation.successful_samples == 0 && first_success.is_some())
        || (observation.successful_samples > 0 && !valid_timestamp(first_success))
        || first_success
            .zip(first_attempt)
            .is_some_and(|(success, attempt)| success < attempt)
        || (!probe_enabled && (observation.attempts != 0 || observation.successful_samples != 0))
    {
        return Err("origin recovery probe telemetry was internally inconsistent".to_owned());
    }
    Ok(ProbeToggleReport {
        preparation_enabled,
        probe_enabled,
        attempts: observation.attempts,
        successful_samples: observation.successful_samples,
        first_attempt_monotonic_seconds: first_attempt,
        first_successful_sample_monotonic_seconds: first_success,
    })
}

// Keep report inputs explicit so the OFF/ON comparison provenance stays visible.
#[allow(clippy::too_many_arguments)]
fn build_arm_report(
    mode: ArmMode,
    probe_toggle: Option<ProbeToggleReport>,
    binding: &ReaderBinding,
    native_probe: &Value,
    challenge_count: u64,
    control_error: Option<&str>,
    report: &ReportStore,
    transfer_ledger: &TransferLedger,
    observation: &HighPreparationObservation,
    plans: &PlanLedger,
) -> Result<ArmReport, String> {
    let continuous = native_probe
        .get("high_preparation_continuous")
        .ok_or_else(|| "probe omitted its continuous-control report".to_owned())?;
    if continuous.get("mode").and_then(Value::as_str) != Some("continuous_native_control_v1") {
        return Err("probe did not report the continuous-only mode".to_owned());
    }
    let muted_verified = continuous
        .get("muted_verified")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let automatic_waiting_enabled = continuous
        .get("automatic_waiting_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let system_audio_mute_verified =
        std::env::var("LAN_MEDIA_HIGH_PREPARATION_SYSTEM_MUTED").as_deref() == Ok("verified");
    if !muted_verified || !automatic_waiting_enabled || !system_audio_mute_verified {
        return Err("native player or system mute/automatic buffering was not verified".to_owned());
    }
    let probe_status = native_probe
        .get("status")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let phase_completed = matches!(probe_status, "completed" | "inconclusive")
        && continuous
            .get("ready_marker_published")
            .and_then(Value::as_bool)
            .unwrap_or(false);
    if !phase_completed {
        return Err("continuous native automatic phase did not complete".to_owned());
    }
    if mode == ArmMode::Off && control_error.is_some() {
        return Err(format!(
            "OFF arm did not complete every challenged generated Update: {}",
            control_error.unwrap_or("unclassified_control_error")
        ));
    }
    let high_low_high_decoded = continuous
        .get("high_low_high_decoded")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let assessments = plans
        .order
        .iter()
        .filter_map(|plan_id| plans.entries.get(plan_id))
        .map(|plan| assess_plan(plan, binding, transfer_ledger))
        .collect::<Vec<_>>();
    let completed_assessments = assessments
        .iter()
        .filter(|assessment| assessment.recovery.completed)
        .collect::<Vec<_>>();
    let assessment_counts = PlanAssessmentCountsReport {
        completed: completed_assessments.len(),
        completed_exact_missing_to_readable: completed_assessments
            .iter()
            .filter(|assessment| assessment.recovery.initial_missing_to_final_readable)
            .count(),
        completed_with_origin_witness: completed_assessments
            .iter()
            .filter(|assessment| !assessment.origin_events.is_empty())
            .count(),
        completed_with_player_witness: completed_assessments
            .iter()
            .filter(|assessment| !assessment.player_events.is_empty())
            .count(),
        eligible: assessments
            .iter()
            .filter(|assessment| assessment.eligible)
            .count(),
    };
    let chosen = assessments
        .iter()
        .position(|assessment| assessment.eligible)
        .or_else(|| assessments.len().checked_sub(1));
    let chosen_assessment = chosen.and_then(|index| assessments.get(index));
    let eligible = (mode.enabled() || probe_toggle.is_some())
        && control_error.is_none()
        && !plans.truncated
        && !observation.plan_history_overflowed
        && (!transfer_ledger.full_capture
            || (!transfer_ledger
                .origin_events_truncated
                .load(Ordering::Acquire)
                && !transfer_ledger
                    .player_events_truncated
                    .load(Ordering::Acquire)))
        && chosen_assessment.is_some_and(|assessment| assessment.eligible);
    let sample_qualified = probe_toggle
        .as_ref()
        .is_none_or(|toggle| mode == ArmMode::Off || toggle.successful_samples > 0);
    let full_range_observations = if probe_toggle.is_some() {
        Some(full_range_observations(transfer_ledger)?)
    } else {
        None
    };
    let capture_failed = probe_toggle.is_some()
        && (plans.truncated
            || observation.plan_history_overflowed
            || transfer_ledger
                .origin_events_truncated
                .load(Ordering::Acquire)
            || transfer_ledger
                .player_events_truncated
                .load(Ordering::Acquire));
    let ingress_failed = probe_toggle.is_some()
        && high_video_media_ingress_capture_status(
            transfer_ledger,
            &first_recovery_high_video_media_ingress(transfer_ledger),
        )
        .0 != "captured";
    let status = if capture_failed || ingress_failed {
        "failed"
    } else if mode == ArmMode::Off || (eligible && sample_qualified) {
        "complete"
    } else {
        "inconclusive"
    };
    let origin_events = chosen_assessment
        .map(|assessment| assessment.origin_events.clone())
        .unwrap_or_default();
    let player_events = chosen_assessment
        .map(|assessment| assessment.player_events.clone())
        .unwrap_or_default();
    let recovery_preparation = chosen_assessment.map(|assessment| assessment.recovery.clone());
    let reason = if capture_failed {
        Some("full_probe_toggle_capture_exceeded_a_hard_limit".to_owned())
    } else if ingress_failed {
        Some("full_probe_toggle_high_video_ingress_capture_missing".to_owned())
    } else if mode == ArmMode::On && !sample_qualified {
        Some("origin_recovery_probe_sample_not_successfully_qualified".to_owned())
    } else if eligible || mode == ArmMode::Off {
        None
    } else if plans.truncated {
        Some("matching_plan_history_exceeded_the_bounded_retention_limit".to_owned())
    } else if let Some(error) = control_error {
        Some(error.chars().take(160).collect())
    } else if let Some(assessment) = chosen_assessment {
        Some(inconclusive_reason(std::slice::from_ref(assessment)))
    } else {
        Some("no_recovery_plan_with_exact_before_state".to_owned())
    };
    let plan_reports = if probe_toggle.is_some() {
        assessments
            .iter()
            .map(|assessment| assessment.report.clone())
            .collect()
    } else {
        chosen_assessment
            .map(|assessment| vec![assessment.report.clone()])
            .unwrap_or_default()
    };
    let challenge_samples_reported = continuous
        .get("challenge_sample_count")
        .and_then(Value::as_u64)
        .unwrap_or(challenge_count);
    if challenge_samples_reported > CONTROL_SAMPLE_LIMIT as u64 {
        return Err("continuous native probe exceeded its challenge response bound".to_owned());
    }
    let logical_range_counts = LogicalRangeCounts {
        requested_resource_ranges: observation.requested_resource_ranges,
        readable_resource_ranges: observation.readable_resource_ranges,
        deferred_resource_ranges: observation.deferred_resource_ranges,
    };
    let plan_limit = if probe_toggle.is_some() {
        FULL_CAPTURE_RECORD_LIMIT
    } else {
        TRACKED_PLAN_LIMIT
    };
    let history_overflowed = plans.truncated || observation.plan_history_overflowed;
    let plan_history_retention = PlanHistoryRetentionReport {
        observed_matching_candidates: plans.observed_candidates,
        internally_retained_records: plans.entries.len(),
        internal_record_limit: plan_limit,
        serialized_plan_records: plan_reports.len(),
        serialization_record_limit: if probe_toggle.is_some() {
            plan_limit
        } else {
            1
        },
        producer_history_limit: plan_limit,
        truncated: history_overflowed,
    };
    let recovery_monotonic_seconds = report
        .lock()
        .ok()
        .and_then(|report| report.fault_timeline.recovery_after_monotonic_seconds);
    let transfer_event_retention = TransferEventRetentionReport {
        origin_recovery_range_events_observed: transfer_ledger
            .origin_events_observed
            .load(Ordering::Acquire),
        origin_witnesses_retained: origin_events.len(),
        origin_ring_limit: if probe_toggle.is_some() {
            FULL_RANGE_EVENT_LIMIT
        } else {
            CAUSAL_EVENT_LIMIT
        },
        origin_ring_truncated: transfer_ledger
            .origin_events_truncated
            .load(Ordering::Acquire),
        player_recovery_range_events_observed: transfer_ledger
            .player_events_observed
            .load(Ordering::Acquire),
        player_witnesses_retained: player_events.len(),
        player_ring_limit: if probe_toggle.is_some() {
            FULL_RANGE_EVENT_LIMIT
        } else {
            CAUSAL_EVENT_LIMIT
        },
        player_ring_truncated: transfer_ledger
            .player_events_truncated
            .load(Ordering::Acquire),
    };
    let first_recovery_high_video_media_ingress =
        first_recovery_high_video_media_ingress(transfer_ledger);
    let (high_video_media_ingress_capture_status, high_video_media_ingress_unavailable_reason) =
        high_video_media_ingress_capture_status(
            transfer_ledger,
            &first_recovery_high_video_media_ingress,
        );
    Ok(ArmReport {
        schema_version: 1,
        arm: mode.label(),
        status,
        eligible,
        transport_boundary: ARM_TRANSPORT_BOUNDARY,
        fixture_generation_timeout_seconds: OPT_IN_FIXTURE_GENERATION_TIMEOUT.as_secs(),
        fixture_is_fresh: true,
        cache_is_fresh: true,
        reader: ReaderReport {
            id: binding.reader_id.clone(),
            context_id: binding.context_id.clone(),
            session_id: binding.session_id.clone(),
            session_generation: binding.session_generation,
        },
        native: NativeReport {
            mode: "continuous_native_control_v1",
            requested_duration_seconds: 600,
            deadline_seconds: 720,
            phase_completed,
            muted_verified,
            system_audio_mute_verified,
            automatic_waiting_enabled,
            high_low_high_decoded,
            decode_censored: eligible && !high_low_high_decoded,
            seek_count: 0,
            rate_change_count: 0,
            item_replacement_count: 0,
            buffer_cap_set: false,
            challenge_sample_count: challenge_samples_reported,
            challenge_samples_truncated: continuous
                .get("challenge_samples_truncated")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        },
        plans: plan_reports,
        origin_range_transfers: origin_events,
        player_range_transfers: player_events,
        plan_history_retention,
        transfer_event_retention,
        logical_range_counts,
        coordinator_diagnostics: coordinator_diagnostics(observation, probe_toggle.is_some()),
        attribution: AttributionReport {
            exclusive_attribution: "not_proven",
            causal_faster_selection_claim: false,
        },
        high_video_media_ingress_capture_status,
        high_video_media_ingress_unavailable_reason,
        first_recovery_high_video_media_ingress,
        avmetrics_rendition_switches: project_avmetrics_rendition_switches(native_probe),
        first_recovery_high_origin_request: first_high_request(report),
        first_recovery_high_completed_source_body: first_completed_high_body(transfer_ledger),
        first_recovery_high_decoded_monotonic_seconds: decode_first_recovery_high(native_probe),
        recovery_measurement: project_recovery_measurement(
            native_probe,
            recovery_monotonic_seconds,
        ),
        recovery_preparation,
        inconclusive_reason: reason,
        retained_assessment_diagnostics: Some(assessment_counts),
        probe_toggle,
        full_range_observations,
    })
}

async fn run_native_high_preparation_probe(
    probe_path: PathBuf,
    master_url: String,
    reader_id: &str,
    ready_marker: &Path,
    bad_high_marker: &Path,
    recovery_marker: &Path,
    control_directory: &Path,
) -> Result<ProcessCapture, String> {
    ensure_loopback_url(&master_url)?;
    let mut command = Command::new(probe_path);
    command.args(high_preparation_probe_arguments(
        master_url,
        reader_id,
        ready_marker,
        bad_high_marker,
        recovery_marker,
        control_directory,
    ));
    run_process(
        command,
        "native-high-preparation-continuous-probe",
        Duration::from_secs(720) + PROBE_EXIT_GRACE,
        MAX_PROBE_JSON_BYTES,
    )
    .await
}

fn high_preparation_probe_arguments(
    master_url: String,
    reader_id: &str,
    ready_marker: &Path,
    bad_high_marker: &Path,
    recovery_marker: &Path,
    control_directory: &Path,
) -> Vec<String> {
    vec![
        "--url".to_owned(),
        master_url,
        "--duration".to_owned(),
        "600".to_owned(),
        "--deadline".to_owned(),
        "720".to_owned(),
        "--expect-video-sizes".to_owned(),
        "640x360,320x180,640x360".to_owned(),
        "--ready-marker".to_owned(),
        ready_marker.to_string_lossy().into_owned(),
        "--bad-high-trigger".to_owned(),
        bad_high_marker.to_string_lossy().into_owned(),
        "--recovery-observation-trigger".to_owned(),
        recovery_marker.to_string_lossy().into_owned(),
        "--reader-id".to_owned(),
        reader_id.to_owned(),
        "--control-directory".to_owned(),
        control_directory.to_string_lossy().into_owned(),
        "--high-preparation-continuous".to_owned(),
    ]
}

async fn validate_reader_bound_master_playlist(
    client: &reqwest::Client,
    bound_master_url: &str,
    reader_id: &str,
    case: NativeCase,
    expected: PlaylistExpectations,
    long_profile: bool,
) -> Result<(HlsPlaylistPreflight, HighVideoMediaRangeIndex), String> {
    ensure_loopback_url(bound_master_url)?;
    let bound_master_url = url::Url::parse(bound_master_url)
        .map_err(|_| "reader-bound HLS master URL was invalid".to_owned())?;
    let mut master_query = bound_master_url.query_pairs();
    if !master_query
        .next()
        .is_some_and(|(name, value)| name == "playback_reader" && value == reader_id)
        || master_query.next().is_some()
    {
        return Err("reader-bound HLS master query did not identify exactly one reader".to_owned());
    }
    let mut canonical_master_url = bound_master_url.clone();
    canonical_master_url.set_query(None);
    let expected_video_fragments = expected.video_fragments;
    let expected_audio_fragments = expected.audio_fragments;

    let preflight = validate_master_playlist(
        client,
        canonical_master_url.as_str(),
        case,
        expected,
        long_profile,
    )
    .await?;
    let maximum_bytes = playlist_response_limit(long_profile);
    let canonical_master = fetch_playlist(client, &canonical_master_url, maximum_bytes).await?;
    let bound_master = fetch_playlist(client, &bound_master_url, maximum_bytes).await?;
    compare_reader_bound_playlist(
        &canonical_master_url,
        &bound_master_url,
        &canonical_master,
        &bound_master,
        reader_id,
        false,
    )?;

    let canonical_selected = selected_high_playlist_uris(&canonical_master)?;
    let bound_selected = selected_high_playlist_uris(&bound_master)?;
    let canonical_video_url =
        resolve_same_origin_playlist(&canonical_master_url, &canonical_selected.video_uri)?;
    let bound_video_url =
        resolve_same_origin_playlist(&bound_master_url, &bound_selected.video_uri)?;
    let high_video_ranges = compare_bound_and_canonical_media(
        client,
        &canonical_video_url,
        &bound_video_url,
        reader_id,
        expected_video_fragments,
        maximum_bytes,
    )
    .await?;

    match (canonical_selected.audio_uri, bound_selected.audio_uri) {
        (Some(canonical_uri), Some(bound_uri)) => {
            let canonical_url =
                resolve_same_origin_playlist(&canonical_master_url, &canonical_uri)?;
            let bound_url = resolve_same_origin_playlist(&bound_master_url, &bound_uri)?;
            compare_bound_and_canonical_media(
                client,
                &canonical_url,
                &bound_url,
                reader_id,
                expected_audio_fragments,
                maximum_bytes,
            )
            .await?;
        }
        (None, None) => {}
        _ => return Err("reader-bound master changed its selected audio playlist".to_owned()),
    }
    Ok((preflight, high_video_ranges))
}

async fn compare_bound_and_canonical_media(
    client: &reqwest::Client,
    canonical_url: &url::Url,
    bound_url: &url::Url,
    reader_id: &str,
    expected_fragments: u64,
    maximum_bytes: usize,
) -> Result<HighVideoMediaRangeIndex, String> {
    let canonical_body = fetch_playlist(client, canonical_url, maximum_bytes).await?;
    let bound_body = fetch_playlist(client, bound_url, maximum_bytes).await?;
    validate_media_playlist_body(canonical_url, &canonical_body, expected_fragments)?;
    compare_reader_bound_playlist(
        canonical_url,
        bound_url,
        &canonical_body,
        &bound_body,
        reader_id,
        true,
    )?;
    Ok(advertised_high_video_media_ranges(
        canonical_url,
        &canonical_body,
    ))
}

fn advertised_high_video_media_ranges(
    playlist_url: &url::Url,
    body: &str,
) -> HighVideoMediaRangeIndex {
    let lines = body.lines().map(str::trim).collect::<Vec<_>>();
    let map_lines = lines
        .iter()
        .filter_map(|line| line.strip_prefix("#EXT-X-MAP:"))
        .collect::<Vec<_>>();
    if map_lines.len() != 1 {
        return HighVideoMediaRangeIndex::unavailable("ambiguous_initialization_map");
    }
    let Some(map_attributes) = parse_hls_attributes(map_lines[0]) else {
        return HighVideoMediaRangeIndex::unavailable("invalid_initialization_map_uri");
    };
    if !map_attributes.contains_key("URI") {
        return HighVideoMediaRangeIndex::unavailable("missing_initialization_map_uri");
    }
    let Some(map_uri) = map_attributes.get("URI") else {
        return HighVideoMediaRangeIndex::unavailable("missing_initialization_map_uri");
    };
    let Some(map_range_text) = map_attributes.get("BYTERANGE") else {
        return HighVideoMediaRangeIndex::unavailable("missing_initialization_map_range");
    };
    if !map_range_text.contains('@') {
        return HighVideoMediaRangeIndex::unavailable("implicit_initialization_map_range");
    }
    let Some((map_start, map_length)) = parse_hls_byte_range(map_range_text) else {
        return HighVideoMediaRangeIndex::unavailable("invalid_initialization_map_range");
    };
    let Some(map_end) = map_start.checked_add(map_length) else {
        return HighVideoMediaRangeIndex::unavailable("overflowing_initialization_map_range");
    };
    let Ok(map_resource) = resolve_playlist_resource(playlist_url, map_uri, None, None) else {
        return HighVideoMediaRangeIndex::unavailable("invalid_initialization_map_resource");
    };

    let mut segments = HashMap::new();
    let mut media_time_seconds = 0.0;
    let mut ordinal = 0_u64;
    let mut index = 0;
    while index < lines.len() {
        let Some(duration) = lines[index].strip_prefix("#EXTINF:") else {
            index += 1;
            continue;
        };
        if ordinal as usize >= HIGH_VIDEO_MEDIA_RANGE_LIMIT {
            return HighVideoMediaRangeIndex::unavailable("too_many_advertised_media_ranges");
        }
        let Some(duration) = duration
            .split_once(',')
            .map(|(duration, _)| duration)
            .and_then(|duration| duration.parse::<f64>().ok())
            .filter(|duration| duration.is_finite() && *duration > 0.0)
        else {
            return HighVideoMediaRangeIndex::unavailable("invalid_media_segment_duration");
        };
        let Some(range_text) = lines
            .get(index + 1)
            .and_then(|line| line.strip_prefix("#EXT-X-BYTERANGE:"))
        else {
            return HighVideoMediaRangeIndex::unavailable("missing_media_segment_range");
        };
        if !range_text.contains('@') {
            return HighVideoMediaRangeIndex::unavailable("implicit_media_segment_range");
        }
        let Some((range_start, range_length)) = parse_hls_byte_range(range_text) else {
            return HighVideoMediaRangeIndex::unavailable("invalid_media_segment_range");
        };
        let Some(range_end_exclusive) = range_start.checked_add(range_length) else {
            return HighVideoMediaRangeIndex::unavailable("overflowing_media_segment_range");
        };
        let Some(segment_uri) = lines.get(index + 2).copied() else {
            return HighVideoMediaRangeIndex::unavailable("missing_media_segment_uri");
        };
        if resolve_playlist_resource(
            playlist_url,
            segment_uri,
            Some(map_resource.path()),
            Some((range_start, range_length)),
        )
        .is_err()
        {
            return HighVideoMediaRangeIndex::unavailable("invalid_media_segment_resource");
        }
        let media_end_seconds = media_time_seconds + duration;
        if !media_end_seconds.is_finite() || media_end_seconds <= media_time_seconds {
            return HighVideoMediaRangeIndex::unavailable("invalid_accumulated_media_time");
        }
        let segment = AdvertisedHighVideoSegment {
            range_start,
            range_end_exclusive,
            fragment_ordinal_zero_based: ordinal,
            media_start_seconds: media_time_seconds,
            media_end_seconds,
        };
        match segments.entry((range_start, range_end_exclusive)) {
            std::collections::hash_map::Entry::Vacant(entry) => {
                entry.insert(Some(segment));
            }
            std::collections::hash_map::Entry::Occupied(mut entry) => {
                entry.insert(None);
            }
        }
        ordinal = ordinal.saturating_add(1);
        media_time_seconds = media_end_seconds;
        index += 3;
    }
    if ordinal == 0 {
        return HighVideoMediaRangeIndex::unavailable("no_advertised_media_segments");
    }
    HighVideoMediaRangeIndex {
        initialization_range: Some((map_start, map_end)),
        segments,
        unavailable_reason: None,
    }
}

fn compare_reader_bound_playlist(
    canonical_url: &url::Url,
    bound_url: &url::Url,
    canonical_body: &str,
    bound_body: &str,
    reader_id: &str,
    media_playlist: bool,
) -> Result<(), String> {
    let canonical_lines = canonical_body.lines().map(str::trim).collect::<Vec<_>>();
    let bound_lines = bound_body.lines().map(str::trim).collect::<Vec<_>>();
    if canonical_lines.len() != bound_lines.len() {
        return Err("reader-bound HLS playlist changed its line structure".to_owned());
    }
    let mut index = 0;
    while index < canonical_lines.len() {
        let canonical_line = canonical_lines[index];
        let bound_line = bound_lines[index];
        if media_playlist && canonical_line.starts_with("#EXTINF:") {
            if canonical_line != bound_line
                || bound_lines.get(index + 1) != canonical_lines.get(index + 1)
            {
                return Err("reader-bound HLS segment duration or range changed".to_owned());
            }
            let range = canonical_lines
                .get(index + 1)
                .and_then(|line| line.strip_prefix("#EXT-X-BYTERANGE:"))
                .and_then(parse_hls_byte_range)
                .ok_or_else(|| "canonical HLS segment range was invalid".to_owned())?;
            let canonical_uri = canonical_lines
                .get(index + 2)
                .ok_or_else(|| "canonical HLS segment URI was missing".to_owned())?;
            let bound_uri = bound_lines
                .get(index + 2)
                .ok_or_else(|| "reader-bound HLS segment URI was missing".to_owned())?;
            compare_bound_reference(
                canonical_url,
                bound_url,
                canonical_uri,
                bound_uri,
                reader_id,
                Some(range),
            )?;
            index += 3;
            continue;
        }
        if canonical_line.starts_with('#') {
            if let (Some((canonical_tag, canonical_attrs)), Some((bound_tag, bound_attrs))) = (
                hls_uri_attributes(canonical_line),
                hls_uri_attributes(bound_line),
            ) {
                if canonical_tag != bound_tag {
                    return Err("reader-bound HLS URI tag changed".to_owned());
                }
                let mut canonical_other = canonical_attrs.clone();
                let mut bound_other = bound_attrs.clone();
                let canonical_uri = canonical_other.remove("URI");
                let bound_uri = bound_other.remove("URI");
                if canonical_other != bound_other {
                    return Err("reader-bound HLS URI attributes changed".to_owned());
                }
                match (canonical_uri, bound_uri) {
                    (Some(canonical_uri), Some(bound_uri)) => compare_bound_reference(
                        canonical_url,
                        bound_url,
                        &canonical_uri,
                        &bound_uri,
                        reader_id,
                        None,
                    )?,
                    (None, None) => {}
                    _ => {
                        return Err(
                            "reader-bound HLS URI attribute was added or removed".to_owned()
                        );
                    }
                }
            } else if canonical_line != bound_line {
                return Err("reader-bound HLS playlist metadata changed".to_owned());
            }
        } else if !canonical_line.is_empty() {
            compare_bound_reference(
                canonical_url,
                bound_url,
                canonical_line,
                bound_line,
                reader_id,
                None,
            )?;
        } else if canonical_line != bound_line {
            return Err("reader-bound HLS playlist structure changed".to_owned());
        }
        index += 1;
    }
    Ok(())
}

fn hls_uri_attributes(line: &str) -> Option<(&str, HashMap<String, String>)> {
    let (tag, value) = line.strip_prefix('#')?.split_once(':')?;
    let attributes = parse_hls_attributes(value)?;
    attributes.contains_key("URI").then_some((tag, attributes))
}

fn compare_bound_reference(
    canonical_base: &url::Url,
    bound_base: &url::Url,
    canonical_uri: &str,
    bound_uri: &str,
    reader_id: &str,
    expected_range: Option<(u64, u64)>,
) -> Result<(), String> {
    let canonical = canonical_base
        .join(canonical_uri)
        .map_err(|_| "canonical HLS URI could not be resolved".to_owned())?;
    let bound = bound_base
        .join(bound_uri)
        .map_err(|_| "reader-bound HLS URI could not be resolved".to_owned())?;
    if canonical.origin() != canonical_base.origin()
        || canonical.username() != ""
        || canonical.password().is_some()
        || canonical.fragment().is_some()
        || !canonical.path().starts_with('/')
    {
        return Err("canonical HLS URI was not same-origin".to_owned());
    }
    let normalized = validate_and_remove_reader(&bound, bound_base, reader_id, expected_range)?;
    let mut canonical_normalized = canonical.clone();
    validate_optional_segment_query(&mut canonical_normalized, expected_range)?;
    if normalized != canonical_normalized {
        return Err("reader-bound HLS URI did not match canonical content".to_owned());
    }
    ensure_loopback_url(bound.as_str())
}

fn validate_and_remove_reader(
    bound: &url::Url,
    base: &url::Url,
    reader_id: &str,
    expected_range: Option<(u64, u64)>,
) -> Result<url::Url, String> {
    if bound.origin() != base.origin()
        || bound.username() != ""
        || bound.password().is_some()
        || bound.fragment().is_some()
        || !bound.path().starts_with('/')
    {
        return Err("reader-bound HLS URI was not same-origin".to_owned());
    }
    let mut saw_reader = false;
    let mut normalized = bound.clone();
    for (name, value) in bound.query_pairs() {
        match name.as_ref() {
            "playback_reader" if !saw_reader && value == reader_id => saw_reader = true,
            "segment" => {}
            _ => return Err("reader-bound HLS URI had an unknown or duplicate query".to_owned()),
        }
    }
    if !saw_reader {
        return Err("reader-bound HLS URI omitted its reader".to_owned());
    }
    let mut pairs = bound
        .query_pairs()
        .filter(|(name, _)| name != "playback_reader");
    let remaining = pairs
        .next()
        .map(|(name, value)| (name.into_owned(), value.into_owned()));
    if pairs.next().is_some() {
        return Err("reader-bound HLS URI had multiple non-reader queries".to_owned());
    }
    normalized.set_query(None);
    if let Some((name, value)) = remaining {
        if name != "segment"
            || expected_range
                .map(|(offset, length)| format!("{offset}-{length}") != value)
                .unwrap_or(true)
        {
            return Err("reader-bound HLS segment query did not match its byte range".to_owned());
        }
        normalized.query_pairs_mut().append_pair(&name, &value);
    }
    Ok(normalized)
}

fn validate_optional_segment_query(
    canonical: &mut url::Url,
    expected_range: Option<(u64, u64)>,
) -> Result<(), String> {
    let mut pairs = canonical.query_pairs();
    let first = pairs.next();
    if pairs.next().is_some() {
        return Err("canonical HLS URI had multiple queries".to_owned());
    }
    match first {
        None => {}
        Some((name, value))
            if name == "segment"
                && expected_range
                    .is_some_and(|(offset, length)| value == format!("{offset}-{length}")) => {}
        _ => return Err("canonical HLS segment query did not match its byte range".to_owned()),
    }
    Ok(())
}

fn native_high_preparation_fixture_identity() -> crate::bilibili_playback::BilibiliContentIdentity {
    crate::bilibili_playback::BilibiliContentIdentity {
        kind: crate::bilibili_playback::BilibiliContentKind::VideoPage,
        aid: Some(1),
        bvid: Some("BV1xx411c7mD".to_owned()),
        cid: Some(2),
        epid: None,
    }
}

fn validate_native_high_preparation_fixture_identity(
    session: &HlsPlaybackSession,
) -> Result<(), String> {
    let expected = native_high_preparation_fixture_identity();
    let Some(identity) = session.accepted_identity.as_ref() else {
        return Err(
            "native high-preparation fixture session is missing its complete synthetic VideoPage identity (aid=1, cid=2)"
                .to_owned(),
        );
    };
    if identity != &expected || !identity.is_complete() || !identity.is_refresh_complete() {
        return Err(
            "native high-preparation fixture session requires its complete synthetic VideoPage identity (aid=1, cid=2)"
                .to_owned(),
        );
    }
    Ok(())
}

fn build_native_high_preparation_fixture_session(
    session_id: &str,
    title: &str,
    selected_variant: &crate::bbdown_adapter::BilibiliPlaybackVariant,
    abr: &crate::bbdown_adapter::BilibiliPlaybackAbrMetadata,
    variants: &[crate::bbdown_adapter::BilibiliPlaybackVariant],
    policy: PlaybackPolicy,
) -> Result<HlsPlaybackSession, String> {
    let mut session = HlsPlaybackSession::from_playback_entry_with_policy(
        session_id,
        title,
        selected_variant,
        abr,
        variants,
        policy,
    )
    .map_err(|_| "production HLS arm session could not be constructed".to_owned())?;
    session.accepted_identity = Some(native_high_preparation_fixture_identity());
    validate_native_high_preparation_fixture_identity(&session)?;
    Ok(session)
}

async fn run_arm(mode: ArmMode, experiment_mode: ProbeExperimentMode) -> Result<ArmReport, String> {
    if std::env::var("LAN_MEDIA_HIGH_PREPARATION_SYSTEM_MUTED").as_deref() != Ok("verified") {
        return Err("system audio mute was not verified before native playback".to_owned());
    }
    let probe_path = required_executable("LAN_MEDIA_ACCEPTANCE_PROBE_BINARY")?;
    let ffmpeg = find_executable("ffmpeg")?;
    let ffprobe = find_executable("ffprobe")?;
    let temporary = tempfile::Builder::new()
        .prefix("lan-high-preparation-")
        .tempdir()
        .map_err(|_| "fresh arm fixture directory could not be created".to_owned())?;
    let temporary_root = temporary
        .path()
        .canonicalize()
        .map_err(|_| "fresh arm fixture directory could not be canonicalized".to_owned())?;
    let directories = create_case_directories(&temporary_root).await?;
    let fixture_report = Arc::new(Mutex::new(AcceptanceReport::new(
        NativeCase::ProgressiveAbr,
    )));
    let fixture = generate_and_inspect_fixture(
        NativeCase::ProgressiveAbr,
        &ffmpeg,
        &ffprobe,
        &directories.fixtures,
        LONG_RECOVERY_MEDIA_DURATION_SECONDS,
        &fixture_report,
        OPT_IN_FIXTURE_GENERATION_TIMEOUT,
    )
    .await
    .map_err(|error| format!("phase=fixture-preparation; {error}"))?;
    enforce_fixture_budget(NativeCase::ProgressiveAbr, &fixture)?;

    let origin_listener = bind_loopback_listener().await?;
    let origin_address = origin_listener
        .local_addr()
        .map_err(|_| "fixture origin loopback address is unavailable".to_owned())?;
    let origin = make_origin_state(
        NativeCase::ProgressiveAbr,
        &fixture,
        origin_address,
        Arc::clone(&fixture_report),
    )?;
    let media_listener = bind_loopback_listener().await?;
    let media_address = media_listener
        .local_addr()
        .map_err(|_| "fixture media loopback address is unavailable".to_owned())?;
    let preparation_enabled = experiment_mode.is_probe_toggle() || mode.enabled();
    let probe_enabled = experiment_mode.is_probe_toggle() && mode.enabled();
    let mut state = if experiment_mode.is_probe_toggle() {
        create_app_state_with_origin_recovery_probe(
            &temporary_root,
            directories,
            media_address,
            &ffmpeg,
            false,
            NativeCase::ProgressiveAbr.cache_limit_bytes(),
            probe_enabled,
        )?
    } else {
        create_app_state(
            &temporary_root,
            directories,
            media_address,
            &ffmpeg,
            false,
            NativeCase::ProgressiveAbr.cache_limit_bytes(),
        )?
    };
    state.hls_upstream_client = local_only_http_client()?;
    if experiment_mode.is_probe_toggle() {
        state.hls_high_preparation.enable_full_history_for_tests();
    }
    state
        .hls_high_preparation
        .set_enabled_for_tests(preparation_enabled);
    let (actual_preparation_enabled, actual_probe_enabled) =
        state.hls_high_preparation.runtime_options_for_tests();
    if actual_preparation_enabled != preparation_enabled || actual_probe_enabled != probe_enabled {
        return Err(
            "HLS preparation/probe runtime options did not match the requested arm".to_owned(),
        );
    }

    let task = state
        .tasks
        .create_bilibili_playback_task("native-high-preparation", None, None)
        .map_err(|_| "credential-free arm playback task could not be created".to_owned())?;
    let task_id = task.task.id;
    let policy = PlaybackPolicy {
        transcoding_preference: TranscodingPreference::Auto,
        weak_network_preference: WeakNetworkPreference::AvPlayerManaged,
        ..PlaybackPolicy::default()
    };
    let variants = create_source_variants(NativeCase::ProgressiveAbr, &fixture, origin_address)?;
    let selected = variants
        .first()
        .ok_or_else(|| "arm fixture did not contain the high primary variant".to_owned())?;
    let abr = make_abr_metadata(NativeCase::ProgressiveAbr, &fixture)?;
    let session = build_native_high_preparation_fixture_session(
        &task_id,
        "Native high-preparation comparison",
        selected,
        &abr,
        &variants,
        policy,
    )?;
    let master_url = format!("http://{media_address}/hls/{task_id}/master.m3u8");
    publish_playable_session(&state, &session, &task_id, &master_url)?;
    let generation = state
        .hls_sessions
        .get_with_generation(&task_id)
        .map(|handle| handle.generation)
        .ok_or_else(|| "published arm session generation could not be read".to_owned())?;
    let reader_id = Uuid::new_v4().to_string();
    let middleware_binding = ReaderBinding {
        reader_id: reader_id.clone(),
        context_id: String::new(),
        session_id: task_id.clone(),
        session_generation: generation,
    };
    let transfer_ledger = TransferLedger::new(
        Arc::clone(&origin.phase),
        &session,
        middleware_binding,
        experiment_mode.is_probe_toggle(),
    )?;

    let origin_router = Router::new()
        .route("/{file_name}", get(origin_get).head(origin_head))
        .with_state(Arc::clone(&origin))
        .layer(from_fn_with_state(
            Arc::clone(&transfer_ledger),
            observe_origin_body,
        ));
    let origin_task = ServerTask(Some(tokio::spawn(async move {
        let _ = axum::serve(origin_listener, origin_router).await;
    })));
    let ingress = Arc::new(LanIngressTelemetry::new(
        &session,
        Arc::clone(&fixture_report),
        Arc::clone(&origin.phase),
        Arc::clone(&origin.epoch),
    ));
    let media_router = crate::media_router(state.clone())
        .layer(from_fn_with_state(
            Arc::clone(&transfer_ledger),
            observe_player_ingress,
        ))
        .layer(from_fn_with_state(ingress, record_lan_ingress));
    let media_task = ServerTask(Some(tokio::spawn(async move {
        let _ = axum::serve(media_listener, media_router).await;
    })));

    let master_url = format!("{master_url}?playback_reader={reader_id}");
    ensure_loopback_url(&master_url)?;
    let client = local_only_http_client()?;
    let (playlist_preflight, high_video_media_ranges) = validate_reader_bound_master_playlist(
        &client,
        &master_url,
        &reader_id,
        NativeCase::ProgressiveAbr,
        PlaylistExpectations {
            video_fragments: fixture.high_video.record.fragment_count,
            audio_fragments: fixture.audio.record.fragment_count,
            video_peak_bandwidth: fixture.high_video.record.peak_bandwidth_bits_per_second,
            audio_peak_bandwidth: fixture.audio.record.peak_bandwidth_bits_per_second,
            video_target_duration: fixture.high_video.record.target_duration_seconds,
            audio_target_duration: fixture.audio.record.target_duration_seconds,
        },
        true,
    )
    .await?;
    transfer_ledger
        .advertised_high_video_ranges
        .set(high_video_media_ranges)
        .map_err(|_| "high-video ingress range mapping was already initialized".to_owned())?;
    super::require_high_playback_sidx_maps(&state, &session, generation)?;
    if let Ok(mut report) = fixture_report.lock() {
        report.hls_playlist_preflight = Some(playlist_preflight);
        report.fault_timeline = FaultTimeline {
            enabled: true,
            bad_high_status_code: Some(StatusCode::SERVICE_UNAVAILABLE.as_u16()),
            ..FaultTimeline::default()
        };
    }
    origin.reset_probe_epoch();

    let control_directory = temporary_root.join("native-control");
    fs::create_dir(&control_directory)
        .map_err(|_| "private native control directory could not be created".to_owned())?;
    fs::set_permissions(&control_directory, fs::Permissions::from_mode(0o700))
        .map_err(|_| "native control directory permissions could not be restricted".to_owned())?;
    let ready_marker = temporary_root.join("decoder-ready.json");
    let bad_high_marker = temporary_root.join("bad-high.trigger");
    let recovery_marker = temporary_root.join("recovery-observation.trigger");
    let phase_result = run_arm_phase(
        &state,
        &session,
        &reader_id,
        &task_id,
        generation,
        &master_url,
        &probe_path,
        &control_directory,
        &ready_marker,
        &bad_high_marker,
        &recovery_marker,
        &origin,
        &transfer_ledger,
        &fixture_report,
        experiment_mode.is_probe_toggle(),
    )
    .await;
    media_task.stop().await;
    origin_task.stop().await;
    let (probe, challenge_count, control_error, plans, observation, binding) = phase_result?;
    let probe_toggle = if experiment_mode.is_probe_toggle() {
        let sample_observation = state
            .hls_high_preparation
            .origin_recovery_probe_sample_observation_for_tests();
        Some(probe_toggle_report(
            preparation_enabled,
            probe_enabled,
            sample_observation,
        )?)
    } else {
        None
    };
    build_arm_report(
        mode,
        probe_toggle,
        &binding,
        &probe,
        challenge_count,
        control_error,
        &fixture_report,
        &transfer_ledger,
        &observation,
        &plans,
    )
}

// This adapter binds one arm's independent fixture, probe, and control timeline.
#[allow(clippy::too_many_arguments)]
async fn run_arm_phase(
    state: &AppState,
    session: &HlsPlaybackSession,
    reader_id: &str,
    session_id: &str,
    generation: u64,
    master_url: &str,
    probe_path: &Path,
    control_directory: &Path,
    ready_marker: &Path,
    bad_high_marker: &Path,
    recovery_marker: &Path,
    origin: &Arc<OriginState>,
    transfers: &TransferLedger,
    report: &ReportStore,
    full_capture: bool,
) -> Result<
    (
        Value,
        u64,
        Option<&'static str>,
        PlanLedger,
        HighPreparationObservation,
        ReaderBinding,
    ),
    String,
> {
    let probe_path = probe_path.to_path_buf();
    let master_url = master_url.to_owned();
    let reader_for_probe = reader_id.to_owned();
    let ready_for_probe = ready_marker.to_path_buf();
    let bad_high_for_probe = bad_high_marker.to_path_buf();
    let recovery_for_probe = recovery_marker.to_path_buf();
    let control_for_probe = control_directory.to_path_buf();
    let mut probe = AbortTask(Some(tokio::spawn(async move {
        run_native_high_preparation_probe(
            probe_path,
            master_url,
            &reader_for_probe,
            &ready_for_probe,
            &bad_high_for_probe,
            &recovery_for_probe,
            &control_for_probe,
        )
        .await
    })));

    if let Err(error) = run_abr_fault_timeline(
        origin,
        &mut probe,
        ready_marker,
        bad_high_marker,
        report,
        recovery_marker,
    )
    .await
    {
        probe.abort();
        return Err(format!("ProgressiveAbr fault timeline failed: {error}"));
    }

    let ticket = match open_generated_context(state, session_id, generation, reader_id).await {
        Ok(ticket) => ticket,
        Err(error) => {
            probe.abort();
            return Err(error);
        }
    };
    let binding = ReaderBinding {
        reader_id: reader_id.to_owned(),
        context_id: ticket.context_id.clone(),
        session_id: session_id.to_owned(),
        session_generation: generation,
    };
    let mut ticket = ticket;
    let mut ticket_received_at = Instant::now();
    let mut plans = PlanLedger {
        full_capture,
        ..PlanLedger::default()
    };
    let mut observation = state.hls_high_preparation.observation_for_tests();
    let mut challenge_count = 0_u64;
    let mut control_error = None;

    while !probe.is_finished() {
        let call_started = Instant::now();
        match submit_challenged_update(
            state,
            session,
            &binding,
            control_directory,
            &probe,
            &ticket,
            &mut plans,
            transfers,
            true,
        )
        .await
        {
            Ok(Some((next, current_observation))) => {
                ticket = next;
                ticket_received_at = Instant::now();
                observation = current_observation;
                challenge_count = challenge_count.saturating_add(1);
            }
            Ok(None) => break,
            Err(error) => {
                let (phase, category) = control_failure_details(&error.message);
                let elapsed_ms = call_started.elapsed().as_millis().min(u64::MAX as u128) as u64;
                let diagnostic = ControlFailureDiagnostic {
                    schema_version: 1,
                    phase,
                    error_category: category,
                    update_status_code: error.update_status_code,
                    request_sequence: ticket.next_sequence,
                    elapsed_ms,
                    ticket_validity_ms: ticket
                        .validity_millis
                        .min(HIGH_PREPARATION_CONTROL_VALIDITY_MILLIS),
                    client_ticket_age_ms: ticket_received_at
                        .elapsed()
                        .as_millis()
                        .min(u64::MAX as u128) as u64,
                    probe_finished: probe.is_finished(),
                    snapshot_acquired_after_error: true,
                    sample: sample_failure_snapshot(&control_directory.join("sample.json")),
                };
                eprintln!(
                    "HIGH_PREPARATION_CONTROL_FAILURE {}",
                    control_failure_diagnostic_json(&diagnostic)
                );
                control_error = Some(category);
                break;
            }
        }
        tokio::time::sleep(HIGH_PREPARATION_CONTROL_INTERVAL).await;
    }
    while !probe.is_finished() {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let process_result = timeout(Duration::from_secs(10), probe.join()).await;
    let close_result = close_generated_context(state, &binding.context_id).await;
    let process = match process_result {
        Ok(Ok(Ok(process))) => Ok(process),
        Ok(Ok(Err(error))) => Err(error),
        Ok(Err(error)) => Err(error),
        Err(_) => Err("native probe result exceeded its bounded join grace".to_owned()),
    };
    close_result?;
    if full_capture {
        let final_observation = state.hls_high_preparation.observation_for_tests();
        refresh_plan_ledger(
            state,
            &final_observation,
            &mut plans,
            transfers,
            None,
            &binding,
        )
        .await?;
        observation = final_observation;
    }
    let probe = parse_probe_result(process?, report)?;
    Ok((
        probe,
        challenge_count,
        control_error,
        plans,
        observation,
        binding,
    ))
}

pub(super) async fn run_native_high_preparation_off_on_comparison() {
    let experiment_mode = ProbeExperimentMode::from_environment()
        .expect("LAN_MEDIA_HIGH_PREPARATION_MODE must be absent or an exact supported value");
    let artifact_directory = std::env::var_os("LAN_MEDIA_HIGH_PREPARATION_ARTIFACTS")
        .map(PathBuf::from)
        .expect("the opt-in wrapper must provide a private reports directory");
    let metadata = fs::symlink_metadata(&artifact_directory)
        .expect("the opt-in reports directory must already exist");
    assert!(metadata.is_dir() && !metadata.file_type().is_symlink());

    let off = run_arm(ArmMode::Off, experiment_mode)
        .await
        .expect("OFF arm must complete its muted automatic native phase");
    assert_eq!(off.arm, "off");
    if !experiment_mode.is_probe_toggle() {
        assert!(!off.eligible);
    }
    write_arm_report(&artifact_directory.join("off.json"), &off)
        .expect("bounded OFF report should be written");

    let on = run_arm(ArmMode::On, experiment_mode)
        .await
        .expect("ON arm must complete or explicitly report semantic ineligibility");
    assert_eq!(on.arm, "on");
    write_arm_report(&artifact_directory.join("on.json"), &on)
        .expect("bounded ON report should be written");
}

fn write_arm_report(path: &Path, report: &ArmReport) -> Result<(), String> {
    let bytes = serde_json::to_vec(report)
        .map_err(|_| "high-preparation arm report could not be encoded".to_owned())?;
    let limit = if report.probe_toggle.is_some() {
        FULL_ARM_REPORT_LIMIT
    } else {
        ARM_REPORT_LIMIT
    };
    if bytes.len() > limit {
        return Err("high-preparation arm report exceeded its mode-specific limit".to_owned());
    }
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|_| "new high-preparation arm report could not be created".to_owned())?;
    file.write_all(&bytes)
        .and_then(|()| file.sync_all())
        .map_err(|_| "high-preparation arm report could not be persisted".to_owned())
}

#[cfg(test)]
mod pure_helper_tests {
    use super::*;
    use futures_util::StreamExt;

    #[test]
    fn continuous_probe_arguments_include_both_phase_markers_with_fixed_limits() {
        let arguments = high_preparation_probe_arguments(
            "http://127.0.0.1/master.m3u8?playback_reader=reader".to_owned(),
            "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            Path::new("/tmp/ready.json"),
            Path::new("/tmp/bad-high.trigger"),
            Path::new("/tmp/recovery.trigger"),
            Path::new("/tmp/control"),
        );
        assert_eq!(
            arguments,
            [
                "--url",
                "http://127.0.0.1/master.m3u8?playback_reader=reader",
                "--duration",
                "600",
                "--deadline",
                "720",
                "--expect-video-sizes",
                "640x360,320x180,640x360",
                "--ready-marker",
                "/tmp/ready.json",
                "--bad-high-trigger",
                "/tmp/bad-high.trigger",
                "--recovery-observation-trigger",
                "/tmp/recovery.trigger",
                "--reader-id",
                "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                "--control-directory",
                "/tmp/control",
                "--high-preparation-continuous",
            ]
        );
    }

    const TEST_READER: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

    fn test_binding() -> ReaderBinding {
        ReaderBinding {
            reader_id: TEST_READER.to_owned(),
            context_id: "context".to_owned(),
            session_id: "session".to_owned(),
            session_generation: 7,
        }
    }

    fn fixture_adapter_variant() -> crate::bbdown_adapter::BilibiliPlaybackVariant {
        use crate::bbdown_adapter::{
            BilibiliMediaCacheKey, BilibiliMediaRequest, BilibiliMediaRequestKind,
            BilibiliPlaybackVariant, BilibiliPlaybackVariantKind,
        };

        let request_kind = BilibiliMediaRequestKind::Video;
        BilibiliPlaybackVariant {
            id: "high".to_owned(),
            kind: BilibiliPlaybackVariantKind::Dash,
            content_id: "native-media-acceptance".to_owned(),
            bandwidth: Some(1_000_000),
            codecs: vec!["avc1.640028".to_owned()],
            mime_types: vec!["video/mp4".to_owned()],
            width: Some(640),
            height: Some(360),
            frame_rate: Some("30".to_owned()),
            duration_seconds: Some(60),
            abr: None,
            video: Some(BilibiliMediaRequest {
                kind: request_kind,
                stream_id: None,
                url: "http://127.0.0.1:12345/high.mp4".to_owned(),
                backup_urls: Vec::new(),
                headers: Vec::new(),
                mime_type: Some("video/mp4".to_owned()),
                codecs: Some("avc1.640028".to_owned()),
                bandwidth: Some(1_000_000),
                width: Some(640),
                height: Some(360),
                frame_rate: Some("30".to_owned()),
                size: Some(20),
                duration_seconds: Some(60),
                cache_key: BilibiliMediaCacheKey {
                    content_id: "native-media-acceptance".to_owned(),
                    media_kind: request_kind,
                    stream_id: None,
                    codecs: Some("avc1.640028".to_owned()),
                    source_hash: "fixture-high".to_owned(),
                },
            }),
            audio: None,
            flv_segments: Vec::new(),
        }
    }

    fn fixture_session(session_id: &str) -> HlsPlaybackSession {
        let variant = fixture_adapter_variant();
        let abr = crate::bbdown_adapter::BilibiliPlaybackAbrMetadata { groups: Vec::new() };
        build_native_high_preparation_fixture_session(
            session_id,
            "Native high-preparation fixture",
            &variant,
            &abr,
            std::slice::from_ref(&variant),
            PlaybackPolicy::default(),
        )
        .expect("synthetic fixture session should pass identity preflight")
    }

    #[test]
    fn arm_fixture_sessions_share_complete_synthetic_identity_but_not_session_ids() {
        let off = fixture_session("off-fixture-session");
        let on = fixture_session("on-fixture-session");
        let expected = native_high_preparation_fixture_identity();

        assert!(expected.is_complete());
        assert!(expected.is_refresh_complete());
        assert_eq!(Some(&expected), off.accepted_identity.as_ref());
        assert_eq!(Some(&expected), on.accepted_identity.as_ref());
        assert_ne!(off.id, on.id);
        assert_eq!(off.variant.id, on.variant.id);
    }

    #[test]
    fn fixture_identity_preflight_rejects_missing_and_incomplete_identity() {
        let mut missing = fixture_session("missing-identity-session");
        missing.accepted_identity = None;
        assert!(
            validate_native_high_preparation_fixture_identity(&missing)
                .expect_err("missing identity must fail preflight")
                .contains("missing its complete synthetic VideoPage identity")
        );

        let mut incomplete = fixture_session("incomplete-identity-session");
        incomplete.accepted_identity = Some(crate::bilibili_playback::BilibiliContentIdentity {
            kind: crate::bilibili_playback::BilibiliContentKind::VideoPage,
            aid: Some(1),
            bvid: Some("BV1xx411c7mD".to_owned()),
            cid: None,
            epid: None,
        });
        assert!(
            validate_native_high_preparation_fixture_identity(&incomplete)
                .expect_err("incomplete identity must fail preflight")
                .contains("requires its complete synthetic VideoPage identity")
        );
    }

    fn test_before(sample_monotonic_seconds: f64) -> BeforeWindow {
        let kind = HighPreparationResourceKind::Video;
        let request_kind = crate::bbdown_adapter::BilibiliMediaRequestKind::Video;
        let resource = HlsMediaResource {
            id: "video".to_owned(),
            request: crate::bbdown_adapter::BilibiliMediaRequest {
                kind: request_kind,
                stream_id: None,
                url: "https://media.example.test/video".to_owned(),
                backup_urls: Vec::new(),
                headers: Vec::new(),
                mime_type: Some("video/mp4".to_owned()),
                codecs: None,
                bandwidth: Some(1_000),
                width: None,
                height: None,
                frame_rate: None,
                size: Some(20),
                duration_seconds: Some(20),
                cache_key: crate::bbdown_adapter::BilibiliMediaCacheKey {
                    content_id: "content".to_owned(),
                    media_kind: request_kind,
                    stream_id: None,
                    codecs: None,
                    source_hash: "source".to_owned(),
                },
            },
        };
        let map = Arc::new(
            PlaybackSidxMap::new(
                20,
                vec![
                    crate::playback_request_urgency::PlaybackSidxRange {
                        bytes: 0..10,
                        start_ticks: 0,
                        end_ticks: 10,
                        timescale: 1,
                    },
                    crate::playback_request_urgency::PlaybackSidxRange {
                        bytes: 10..20,
                        start_ticks: 10,
                        end_ticks: 20,
                        timescale: 1,
                    },
                ],
            )
            .unwrap(),
        );
        BeforeWindow {
            key: WindowKey {
                context_id: "context".to_owned(),
                session_id: "session".to_owned(),
                session_generation: 7,
                variant_id: "variant".to_owned(),
                start_bits: 30.0_f64.to_bits(),
                end_bits: 40.0_f64.to_bits(),
            },
            accepted_identity: crate::bilibili_playback::BilibiliContentIdentity {
                kind: crate::bilibili_playback::BilibiliContentKind::VideoPage,
                aid: Some(1),
                bvid: None,
                cid: Some(2),
                epid: None,
            },
            start_seconds: 30.0,
            end_seconds: 40.0,
            sample_monotonic_seconds,
            ranges: vec![CandidateRange {
                kind,
                resource,
                map,
                bytes: 0..10,
                start_seconds: 30.0,
                end_seconds: 40.0,
                before: ReadState::Missing,
            }],
        }
    }

    fn test_plan(
        before: &BeforeWindow,
        plan_id: u64,
        outcome: HighPreparationPlanOutcome,
        requested_resource_ranges: u32,
    ) -> HighPreparationPlanObservation {
        HighPreparationPlanObservation {
            plan_id,
            context_id: Some(before.key.context_id.clone()),
            http_reader_id: Some(TEST_READER.to_owned()),
            session_id: Some(before.key.session_id.clone()),
            session_generation: Some(before.key.session_generation),
            target_variant_id: Some(before.key.variant_id.clone()),
            window_start_seconds: Some(before.start_seconds),
            window_end_seconds: Some(before.end_seconds),
            initial_window_readable: Some(false),
            initial_inspection: None,
            final_inspection: None,
            selected_spans: vec![
                crate::hls_high_preparation::HighPreparationResourceSpanObservation {
                    kind: HighPreparationResourceKind::Video,
                    start_seconds: 30.0,
                    end_seconds: 40.0,
                    byte_length: 10,
                    readable: false,
                },
            ],
            outcome,
            defer_reason: None,
            requested_resource_ranges,
            readable_resource_ranges: 0,
            deferred_resource_ranges: 0,
            window_readable: outcome == HighPreparationPlanOutcome::Completed,
        }
    }

    fn test_transfer_ledger() -> TransferLedger {
        TransferLedger {
            phase: Arc::new(std::sync::atomic::AtomicU8::new(PHASE_RECOVERY)),
            binding: test_binding(),
            origin_resources: HashMap::new(),
            player_resources: HashMap::new(),
            advertised_high_video_ranges: OnceLock::new(),
            origin_events: Mutex::new(VecDeque::new()),
            player_events: Mutex::new(VecDeque::new()),
            origin_events_observed: std::sync::atomic::AtomicU64::new(0),
            player_events_observed: std::sync::atomic::AtomicU64::new(0),
            first_recovery_high_body: Mutex::new(None),
            first_recovery_high_video_media_ingress: Mutex::new(None),
            origin_events_truncated: AtomicBool::new(false),
            player_events_truncated: AtomicBool::new(false),
            full_capture: false,
        }
    }

    fn test_high_video_media_range_index() -> HighVideoMediaRangeIndex {
        HighVideoMediaRangeIndex {
            initialization_range: Some((0, 10)),
            segments: HashMap::from([
                (
                    (10, 110),
                    Some(AdvertisedHighVideoSegment {
                        range_start: 10,
                        range_end_exclusive: 110,
                        fragment_ordinal_zero_based: 0,
                        media_start_seconds: 0.0,
                        media_end_seconds: 2.5,
                    }),
                ),
                (
                    (110, 310),
                    Some(AdvertisedHighVideoSegment {
                        range_start: 110,
                        range_end_exclusive: 310,
                        fragment_ordinal_zero_based: 1,
                        media_start_seconds: 2.5,
                        media_end_seconds: 4.0,
                    }),
                ),
            ]),
            unavailable_reason: None,
        }
    }

    fn test_video_ingress_ledger() -> TransferLedger {
        let mut ledger = test_transfer_ledger();
        ledger.player_resources.insert(
            "video".to_owned(),
            ResourceIdentity {
                resource_id: "video".to_owned(),
                kind: HighPreparationResourceKind::Video,
            },
        );
        ledger.player_resources.insert(
            "audio".to_owned(),
            ResourceIdentity {
                resource_id: "audio".to_owned(),
                kind: HighPreparationResourceKind::Audio,
            },
        );
        assert!(
            ledger
                .advertised_high_video_ranges
                .set(test_high_video_media_range_index())
                .is_ok()
        );
        ledger
    }

    fn test_video_ingress_request(path: &str, query: &str, range: &str) -> HttpRequest {
        HttpRequest::builder()
            .method(Method::GET)
            .uri(format!("/hls/session/{path}?{query}"))
            .header(axum::http::header::RANGE, range)
            .body(Body::empty())
            .expect("test ingress request should build")
    }

    fn strict_origin_headers(start: u64, end_exclusive: u64, total: u64) -> axum::http::HeaderMap {
        let mut headers = axum::http::HeaderMap::new();
        headers.insert(
            axum::http::header::CONTENT_LENGTH,
            (end_exclusive - start).to_string().parse().unwrap(),
        );
        headers.insert(
            axum::http::header::CONTENT_RANGE,
            format!("bytes {start}-{}/{total}", end_exclusive - 1)
                .parse()
                .unwrap(),
        );
        headers
    }

    #[test]
    fn origin_completion_requires_unambiguous_exact_partial_framing() {
        let valid = strict_origin_headers(2, 6, 20);
        assert_eq!(
            validated_origin_body_length(StatusCode::PARTIAL_CONTENT, &valid, 2, 6),
            Some(4)
        );

        let mut cases = Vec::new();
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.insert(axum::http::header::CONTENT_LENGTH, "3".parse().unwrap());
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.insert(axum::http::header::CONTENT_LENGTH, "+4".parse().unwrap());
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.insert(
            axum::http::header::CONTENT_RANGE,
            "bytes 2-4/20".parse().unwrap(),
        );
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.append(axum::http::header::CONTENT_LENGTH, "4".parse().unwrap());
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.append(
            axum::http::header::CONTENT_RANGE,
            "bytes 2-5/20".parse().unwrap(),
        );
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.remove(axum::http::header::CONTENT_RANGE);
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.insert(
            axum::http::header::TRANSFER_ENCODING,
            "chunked".parse().unwrap(),
        );
        cases.push(headers);
        let mut headers = strict_origin_headers(2, 6, 20);
        headers.insert(
            axum::http::header::CONTENT_ENCODING,
            "gzip".parse().unwrap(),
        );
        cases.push(headers);
        for headers in cases {
            assert_eq!(
                validated_origin_body_length(StatusCode::PARTIAL_CONTENT, &headers, 2, 6),
                None
            );
        }
        assert_eq!(
            validated_origin_body_length(StatusCode::OK, &valid, 2, 6),
            None
        );
    }

    async fn observe_test_chunks(
        headers: &axum::http::HeaderMap,
        chunks: Vec<Result<Bytes, axum::Error>>,
        consume_all: bool,
    ) -> RawRangeEvent {
        let ledger = Arc::new(test_transfer_ledger());
        let event = RawRangeEvent {
            resource_id: "video".to_owned(),
            kind: HighPreparationResourceKind::Video,
            range_start: 2,
            range_end_exclusive: 6,
            status_code: StatusCode::PARTIAL_CONTENT.as_u16(),
            body_complete: None,
            bytes_observed: None,
            request_started_monotonic_seconds: 1.0,
            completed_monotonic_seconds: None,
        };
        let mut stream = OriginBodyStream {
            inner: Box::pin(futures_util::stream::iter(chunks)),
            ledger: Arc::clone(&ledger),
            seed: OriginBodySeed {
                event,
                framed_length: validated_origin_body_length(
                    StatusCode::PARTIAL_CONTENT,
                    headers,
                    2,
                    6,
                ),
            },
            bytes_observed: 0,
            finished: false,
        };
        if consume_all {
            while stream.next().await.is_some() {}
        } else {
            let _ = stream.next().await;
        }
        drop(stream);
        assert_eq!(ledger.origin_events_observed.load(Ordering::Acquire), 1);
        ledger
            .origin_events
            .lock()
            .unwrap()
            .front()
            .unwrap()
            .clone()
    }

    #[tokio::test]
    async fn origin_body_failures_and_incomplete_drops_never_complete() {
        let headers = strict_origin_headers(2, 6, 20);
        let short = observe_test_chunks(&headers, vec![Ok(Bytes::from_static(b"abc"))], true).await;
        assert_eq!(short.body_complete, Some(false));
        assert_eq!(short.bytes_observed, Some(3));

        let early_drop = observe_test_chunks(
            &headers,
            vec![Ok(Bytes::from_static(b"ab")), Ok(Bytes::from_static(b"cd"))],
            false,
        )
        .await;
        assert_eq!(early_drop.body_complete, Some(false));

        let oversized =
            observe_test_chunks(&headers, vec![Ok(Bytes::from_static(b"abcde"))], true).await;
        assert_eq!(oversized.body_complete, Some(false));
        assert_eq!(oversized.bytes_observed, Some(5));

        let errored = observe_test_chunks(
            &headers,
            vec![
                Ok(Bytes::from_static(b"ab")),
                Err(axum::Error::new(std::io::Error::other("test stream error"))),
            ],
            true,
        )
        .await;
        assert_eq!(errored.body_complete, Some(false));
        assert_eq!(errored.bytes_observed, Some(2));
    }

    #[tokio::test]
    async fn loopback_observer_records_exact_reader_stream_body_on_drop() {
        use tokio::io::AsyncWriteExt;

        let mut ledger = test_transfer_ledger();
        ledger.origin_resources.insert(
            "high.mp4".to_owned(),
            ResourceIdentity {
                resource_id: "video".to_owned(),
                kind: HighPreparationResourceKind::Video,
            },
        );
        let ledger = Arc::new(ledger);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let app = axum::Router::new()
            .route(
                "/high.mp4",
                axum::routing::get(|| async {
                    let (mut writer, reader) = tokio::io::duplex(16);
                    tokio::spawn(async move { writer.write_all(b"cdef").await.unwrap() });
                    let mut response =
                        Response::new(Body::from_stream(tokio_util::io::ReaderStream::new(reader)));
                    *response.status_mut() = StatusCode::PARTIAL_CONTENT;
                    response
                        .headers_mut()
                        .insert(axum::http::header::CONTENT_LENGTH, "4".parse().unwrap());
                    response.headers_mut().insert(
                        axum::http::header::CONTENT_RANGE,
                        "bytes 2-5/20".parse().unwrap(),
                    );
                    response
                }),
            )
            .layer(from_fn_with_state(Arc::clone(&ledger), observe_origin_body));
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let received = reqwest::Client::new()
            .get(format!("http://{address}/high.mp4"))
            .header(reqwest::header::RANGE, "bytes=2-5")
            .send()
            .await
            .unwrap();
        assert_eq!(received.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(received.bytes().await.unwrap().as_ref(), b"cdef");

        let events = ledger.origin_events.lock().unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].body_complete, Some(true));
        assert_eq!(events[0].bytes_observed, Some(4));
        assert!(events[0].completed_monotonic_seconds.is_some());
        drop(events);
        server.abort();
    }

    #[test]
    fn advertised_high_video_range_index_maps_only_explicit_media_segments() {
        let playlist_url = url::Url::parse("http://127.0.0.1/hls/session/video.m3u8").unwrap();
        let playlist = "#EXTM3U\n\
#EXT-X-MAP:URI=\"video.mp4\",BYTERANGE=\"10@0\"\n\
#EXTINF:2.500,\n\
#EXT-X-BYTERANGE:100@10\n\
video.mp4\n\
#EXTINF:1.500,\n\
#EXT-X-BYTERANGE:200@110\n\
video.mp4\n\
#EXT-X-ENDLIST\n";
        let ranges = advertised_high_video_media_ranges(&playlist_url, playlist);
        assert_eq!(ranges.unavailable_reason, None);
        assert!(ranges.segment_for_request(0, 10).is_none());
        let first = ranges
            .segment_for_request(10, 110)
            .expect("first media segment should have exact range metadata");
        assert_eq!(first.range_start, 10);
        assert_eq!(first.range_end_exclusive, 110);
        assert_eq!(first.fragment_ordinal_zero_based, 0);
        assert_eq!(first.media_start_seconds, 0.0);
        assert_eq!(first.media_end_seconds, 2.5);
        let second = ranges
            .segment_for_request(110, 310)
            .expect("second media segment should have exact range metadata");
        assert_eq!(second.fragment_ordinal_zero_based, 1);
        assert_eq!(second.media_start_seconds, 2.5);
        assert_eq!(second.media_end_seconds, 4.0);

        let implicit_range = playlist.replace("100@10", "100");
        assert_eq!(
            advertised_high_video_media_ranges(&playlist_url, &implicit_range).unavailable_reason,
            Some("implicit_media_segment_range")
        );

        let duplicate_range = playlist.replace("200@110", "100@10");
        let ambiguous = advertised_high_video_media_ranges(&playlist_url, &duplicate_range);
        assert!(ambiguous.segment_for_request(10, 110).is_none());
    }

    #[test]
    fn first_high_video_media_ingress_requires_recovery_reader_resource_and_exact_range() {
        let ledger = test_video_ingress_ledger();
        let invalid_requests = [
            test_video_ingress_request(
                "segments/video",
                "playback_reader=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
                "bytes=10-109",
            ),
            test_video_ingress_request(
                "segments/video",
                &format!("playback_reader={TEST_READER}&probe=1"),
                "bytes=10-109",
            ),
            test_video_ingress_request(
                "segments/video",
                &format!("playback_reader={TEST_READER}"),
                "bytes=10-108",
            ),
            test_video_ingress_request(
                "segments/video",
                &format!("playback_reader={TEST_READER}"),
                "bytes=0-9",
            ),
            test_video_ingress_request(
                "segments/audio",
                &format!("playback_reader={TEST_READER}"),
                "bytes=10-109",
            ),
            test_video_ingress_request(
                "video.m3u8",
                &format!("playback_reader={TEST_READER}"),
                "bytes=10-109",
            ),
        ];
        for request in &invalid_requests {
            assert!(
                ledger
                    .begin_first_high_video_media_ingress(request, Some(1.0))
                    .is_none()
            );
        }

        let mut multiple_ranges = test_video_ingress_request(
            "segments/video",
            &format!("playback_reader={TEST_READER}"),
            "bytes=10-109",
        );
        multiple_ranges
            .headers_mut()
            .append(axum::http::header::RANGE, "bytes=110-309".parse().unwrap());
        assert!(
            ledger
                .begin_first_high_video_media_ingress(&multiple_ranges, Some(1.0))
                .is_none()
        );

        ledger.phase.store(PHASE_BAD_HIGH, Ordering::Release);
        let before_recovery = test_video_ingress_request(
            "segments/video",
            &format!("playback_reader={TEST_READER}"),
            "bytes=10-109",
        );
        assert!(
            ledger
                .begin_first_high_video_media_ingress(&before_recovery, Some(1.0))
                .is_none()
        );
        ledger.phase.store(PHASE_RECOVERY, Ordering::Release);

        let first_request = test_video_ingress_request(
            "segments/video",
            &format!("playback_reader={TEST_READER}"),
            "bytes=10-109",
        );
        let first = ledger
            .begin_first_high_video_media_ingress(&first_request, Some(7.0))
            .expect("the exact first recovery segment should be retained");
        let first = first.lock().unwrap();
        assert_eq!(first.range_start, 10);
        assert_eq!(first.range_end_exclusive, 110);
        assert_eq!(first.fragment_ordinal_zero_based, 0);
        assert_eq!(first.media_start_seconds, 0.0);
        assert_eq!(first.media_end_seconds, 2.5);
        assert_eq!(first.request_observed_monotonic_seconds, Some(7.0));
        assert!(!first.handler_response_observed);
    }

    #[tokio::test]
    async fn first_ingress_survives_later_response_and_is_captured_before_headers() {
        let ledger = Arc::new(test_video_ingress_ledger());
        let (entered_sender, entered_receiver) = tokio::sync::oneshot::channel();
        let (release_sender, release_receiver) = tokio::sync::oneshot::channel();
        let entered_sender = Arc::new(Mutex::new(Some(entered_sender)));
        let release_receiver = Arc::new(tokio::sync::Mutex::new(Some(release_receiver)));
        let route_entered = Arc::clone(&entered_sender);
        let route_release = Arc::clone(&release_receiver);
        let route = move |request: HttpRequest| {
            let route_entered = Arc::clone(&route_entered);
            let route_release = Arc::clone(&route_release);
            async move {
                if parse_single_half_open_range(request.headers()) == Some((10, 110)) {
                    let entered = route_entered
                        .lock()
                        .ok()
                        .and_then(|mut sender| sender.take());
                    if let Some(entered) = entered {
                        let _ = entered.send(());
                    }
                    let release = route_release.lock().await.take();
                    if let Some(release) = release {
                        let _ = release.await;
                    }
                }
                let mut response = Response::new(Body::empty());
                *response.status_mut() = StatusCode::PARTIAL_CONTENT;
                response
            }
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let app = axum::Router::new()
            .route("/hls/session/segments/video", axum::routing::get(route))
            .layer(from_fn_with_state(
                Arc::clone(&ledger),
                observe_player_ingress,
            ));
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        let client = reqwest::Client::new();
        let url =
            format!("http://{address}/hls/session/segments/video?playback_reader={TEST_READER}");
        let first_client = client.clone();
        let first_url = url.clone();
        let first_request = tokio::spawn(async move {
            first_client
                .get(first_url)
                .header(reqwest::header::RANGE, "bytes=10-109")
                .send()
                .await
        });
        entered_receiver
            .await
            .expect("first response handler should have started");

        let pending = first_recovery_high_video_media_ingress(&ledger)
            .expect("arrival should be recorded before handler response");
        assert_eq!(pending.range_start, 10);
        assert!(!pending.handler_response_observed);
        assert_eq!(pending.handler_status_code, None);
        assert_eq!(pending.handler_headers_returned_monotonic_seconds, None);

        let later_response = client
            .get(&url)
            .header(reqwest::header::RANGE, "bytes=110-309")
            .send()
            .await
            .unwrap();
        assert_eq!(later_response.status(), StatusCode::PARTIAL_CONTENT);
        let still_first = first_recovery_high_video_media_ingress(&ledger)
            .expect("later response must not replace the first request");
        assert_eq!(still_first.range_start, 10);
        assert!(!still_first.handler_response_observed);

        let _ = release_sender.send(());
        let first_response = first_request.await.unwrap().unwrap();
        assert_eq!(first_response.status(), StatusCode::PARTIAL_CONTENT);
        let completed = first_recovery_high_video_media_ingress(&ledger)
            .expect("first request should be updated after headers return");
        assert_eq!(completed.range_start, 10);
        assert!(completed.handler_response_observed);
        assert_eq!(completed.handler_status_code, Some(206));
        assert!(
            completed
                .handler_headers_returned_monotonic_seconds
                .is_some_and(|time| time >= completed.request_observed_monotonic_seconds.unwrap())
        );
        server.abort();
    }

    #[test]
    fn avmetrics_projection_is_typed_bounded_and_keeps_scalar_null_fields() {
        let event = |sequence| {
            serde_json::json!({
                "sequence": sequence,
                "kind": "switch_complete",
                "media_time_seconds": 12.5,
                "callback_monotonic_seconds": 1234.5,
                "from_bitrate_bps": null,
                "to_bitrate_bps": 4_000_000,
                "from_width": null,
                "from_height": null,
                "to_width": 1920,
                "to_height": 1080,
                "did_succeed": true
            })
        };
        let native_probe = serde_json::json!({
            "avmetrics_rendition_switches": {
                "schema_version": 1,
                "clock": "CLOCK_MONOTONIC",
                "status": "captured",
                "starts_count": 12,
                "completions_count": 8,
                "stream_error_count": 1,
                "truncated": false,
                "dropped_count": 2,
                "events": (1..=20).map(event).collect::<Vec<_>>()
            }
        });
        let projected = project_avmetrics_rendition_switches(&native_probe)
            .expect("valid AVMetrics should be retained");
        assert_eq!(projected.clock, "CLOCK_MONOTONIC");
        assert_eq!(projected.starts_count, 12);
        assert_eq!(projected.completions_count, 8);
        assert_eq!(projected.source_dropped_count, 2);
        assert!(projected.arm_projection_truncated);
        assert_eq!(projected.arm_projection_dropped_count, 4);
        assert_eq!(projected.events.len(), AVMETRICS_ARM_EVENT_LIMIT);
        assert_eq!(projected.events[0].sequence, 1);
        assert_eq!(projected.events[0].from_bitrate_bps, None);
        assert_eq!(projected.events[0].to_width, Some(1920));

        let mut invalid_sequence = native_probe.clone();
        invalid_sequence["avmetrics_rendition_switches"]["events"][0]["sequence"] =
            serde_json::json!(0);
        assert!(project_avmetrics_rendition_switches(&invalid_sequence).is_none());

        let mut invalid_dimension = native_probe.clone();
        invalid_dimension["avmetrics_rendition_switches"]["events"][0]["to_width"] =
            serde_json::json!(AVMETRICS_DIMENSION_LIMIT + 1);
        assert!(project_avmetrics_rendition_switches(&invalid_dimension).is_none());

        let mut excessive_events = native_probe;
        excessive_events["avmetrics_rendition_switches"]["events"] =
            serde_json::json!((1..=65).map(event).collect::<Vec<_>>());
        assert!(project_avmetrics_rendition_switches(&excessive_events).is_none());
    }

    fn test_transfer_event(status_code: u16, request_started: f64) -> RawRangeEvent {
        RawRangeEvent {
            resource_id: "video".to_owned(),
            kind: HighPreparationResourceKind::Video,
            range_start: 0,
            range_end_exclusive: 10,
            status_code,
            body_complete: Some(true),
            bytes_observed: Some(10),
            request_started_monotonic_seconds: request_started,
            completed_monotonic_seconds: Some(request_started + 0.1),
        }
    }

    #[test]
    fn full_transfer_history_keeps_earliest_and_latest_then_fails_closed() {
        let mut transfers = test_transfer_ledger();
        transfers.full_capture = true;
        for index in 0..FULL_RANGE_EVENT_LIMIT + 1 {
            let mut event = test_transfer_event(206, 101.0 + index as f64);
            event.range_start = index as u64;
            event.range_end_exclusive = index as u64 + 10;
            transfers.record_origin_event(event.clone());
            transfers.record_player_event(event);
        }

        let origin = transfers.origin_events.lock().unwrap();
        let player = transfers.player_events.lock().unwrap();
        assert_eq!(origin.len(), FULL_RANGE_EVENT_LIMIT);
        assert_eq!(player.len(), FULL_RANGE_EVENT_LIMIT);
        assert_eq!(origin.front().unwrap().range_start, 0);
        assert_eq!(
            origin.back().unwrap().range_start,
            (FULL_RANGE_EVENT_LIMIT - 1) as u64
        );
        assert_eq!(player.front().unwrap().range_start, 0);
        assert_eq!(
            player.back().unwrap().range_start,
            (FULL_RANGE_EVENT_LIMIT - 1) as u64
        );
        assert_eq!(
            transfers.origin_events_observed.load(Ordering::Acquire),
            (FULL_RANGE_EVENT_LIMIT + 1) as u64
        );
        assert_eq!(
            transfers.player_events_observed.load(Ordering::Acquire),
            (FULL_RANGE_EVENT_LIMIT + 1) as u64
        );
        assert!(transfers.origin_events_truncated.load(Ordering::Acquire));
        assert!(transfers.player_events_truncated.load(Ordering::Acquire));
    }

    #[test]
    fn full_transfer_history_over_96_events_does_not_evict_or_mark_truncated() {
        let mut transfers = test_transfer_ledger();
        transfers.full_capture = true;
        for index in 0..=CAUSAL_EVENT_LIMIT {
            let mut event = test_transfer_event(206, 101.0 + index as f64);
            event.range_start = index as u64;
            transfers.record_origin_event(event);
        }
        let origin = transfers.origin_events.lock().unwrap();
        assert_eq!(origin.len(), CAUSAL_EVENT_LIMIT + 1);
        assert_eq!(origin.front().unwrap().range_start, 0);
        assert_eq!(
            origin.back().unwrap().range_start,
            CAUSAL_EVENT_LIMIT as u64
        );
        assert!(!transfers.origin_events_truncated.load(Ordering::Acquire));
    }

    #[test]
    fn retained_transfer_witness_survives_ring_churn_and_truncation() {
        let before = test_before(100.0);
        let binding = test_binding();
        let mut plans = PlanLedger::default();
        retain_plan_candidates(
            &mut plans,
            &[test_plan(
                &before,
                1,
                HighPreparationPlanOutcome::Admitted,
                1,
            )],
            Some(&before),
            &binding,
        );
        let transfers = test_transfer_ledger();
        transfers.record_origin_event(test_transfer_event(206, 101.0));
        transfers.record_player_event(test_transfer_event(206, 101.0));
        retain_transfer_witnesses(&mut plans, &transfers);

        for _ in 0..=CAUSAL_EVENT_LIMIT {
            let mut churn = test_transfer_event(500, 102.0);
            churn.resource_id = "unrelated".to_owned();
            transfers.record_origin_event(churn.clone());
            transfers.record_player_event(churn);
        }
        assert!(transfers.origin_events_truncated.load(Ordering::Acquire));
        assert!(transfers.player_events_truncated.load(Ordering::Acquire));
        let assessment = assess_plan(&plans.entries[&1], &binding, &transfers);
        assert_eq!(assessment.origin_events.len(), 1);
        assert_eq!(assessment.player_events.len(), 1);
        assert_eq!(assessment.origin_events[0].status_code, 206);
        assert_eq!(assessment.player_events[0].status_code, 206);
    }

    #[test]
    fn invalid_transfer_events_do_not_become_retained_witnesses() {
        let before = test_before(100.0);
        let binding = test_binding();
        let mut plans = PlanLedger::default();
        retain_plan_candidates(
            &mut plans,
            &[test_plan(
                &before,
                1,
                HighPreparationPlanOutcome::Admitted,
                1,
            )],
            Some(&before),
            &binding,
        );
        let transfers = test_transfer_ledger();
        let pre_admission = test_transfer_event(206, 99.0);
        let mut incomplete = test_transfer_event(206, 101.0);
        incomplete.body_complete = Some(false);
        let mut ambiguous_length = test_transfer_event(206, 101.0);
        ambiguous_length.bytes_observed = Some(9);
        let wrong_status = test_transfer_event(200, 101.0);
        let mut wrong_range = test_transfer_event(206, 101.0);
        wrong_range.range_start = 10;
        wrong_range.range_end_exclusive = 20;
        for event in [
            pre_admission.clone(),
            incomplete,
            ambiguous_length,
            wrong_status.clone(),
            wrong_range,
        ] {
            transfers.record_origin_event(event);
        }
        transfers.record_player_event(pre_admission);
        transfers.record_player_event(wrong_status);
        retain_transfer_witnesses(&mut plans, &transfers);

        let captured = &plans.entries[&1];
        assert!(captured.origin_overlap_witness.is_none());
        assert!(captured.player_overlap_witness.is_none());
    }

    #[test]
    fn admission_snapshot_retention_keeps_first_state_across_async_progress() {
        let binding = test_binding();
        let before = test_before(100.0);
        let admitted = test_plan(&before, 12, HighPreparationPlanOutcome::Admitted, 0);
        let mut ledger = PlanLedger::default();

        retain_plan_candidates(&mut ledger, &[admitted], Some(&before), &binding);
        assert_eq!(ledger.entries.len(), 1);
        assert_eq!(ledger.entries[&12].observation.requested_resource_ranges, 0);

        let mut newer_same_key = test_before(101.0);
        newer_same_key.ranges[0].before = ReadState::Readable;
        let later_count = test_plan(&before, 12, HighPreparationPlanOutcome::Completed, 1);
        retain_plan_candidates(
            &mut ledger,
            std::slice::from_ref(&later_count),
            Some(&newer_same_key),
            &binding,
        );

        let mut moved_candidate = test_before(101.0);
        moved_candidate.key.start_bits = 50.0_f64.to_bits();
        moved_candidate.key.end_bits = 60.0_f64.to_bits();
        moved_candidate.start_seconds = 50.0;
        moved_candidate.end_seconds = 60.0;
        retain_plan_candidates(
            &mut ledger,
            std::slice::from_ref(&later_count),
            Some(&moved_candidate),
            &binding,
        );

        let captured = &ledger.entries[&12];
        assert_eq!(
            captured.observation.outcome,
            HighPreparationPlanOutcome::Admitted
        );
        assert_eq!(captured.observation.requested_resource_ranges, 0);
        assert_eq!(captured.before.sample_monotonic_seconds, 100.0);
        assert_eq!(captured.before.ranges[0].before, ReadState::Missing);
        assert!(Arc::ptr_eq(
            &captured.before.ranges[0].map,
            &before.ranges[0].map
        ));
        assert_eq!(captured.before.accepted_identity, before.accepted_identity);
    }

    #[test]
    fn admission_snapshot_requires_exact_binding_window_and_selected_spans() {
        let before = test_before(100.0);
        let binding = test_binding();
        let invalid = [
            {
                let mut plan = test_plan(&before, 1, HighPreparationPlanOutcome::Admitted, 0);
                plan.context_id = Some("other-context".to_owned());
                plan
            },
            {
                let mut plan = test_plan(&before, 2, HighPreparationPlanOutcome::Admitted, 0);
                plan.http_reader_id = Some("bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned());
                plan
            },
            {
                let mut plan = test_plan(&before, 3, HighPreparationPlanOutcome::Admitted, 0);
                plan.session_generation = Some(8);
                plan
            },
            {
                let mut plan = test_plan(&before, 4, HighPreparationPlanOutcome::Admitted, 0);
                plan.window_end_seconds = Some(41.0);
                plan
            },
            {
                let mut plan = test_plan(&before, 5, HighPreparationPlanOutcome::Admitted, 0);
                plan.selected_spans[0].byte_length = 9;
                plan
            },
        ];
        let mut ledger = PlanLedger::default();
        retain_plan_candidates(&mut ledger, &invalid, Some(&before), &binding);
        assert!(ledger.entries.is_empty());
    }

    #[test]
    fn final_sidx_reference_matches_advertised_end_with_trailer() {
        let map = Arc::new(
            PlaybackSidxMap::new(
                24,
                vec![
                    crate::playback_request_urgency::PlaybackSidxRange {
                        bytes: 0..10,
                        start_ticks: 0,
                        end_ticks: 10,
                        timescale: 1,
                    },
                    crate::playback_request_urgency::PlaybackSidxRange {
                        bytes: 10..20,
                        start_ticks: 10,
                        end_ticks: 20,
                        timescale: 1,
                    },
                ],
            )
            .expect("fixture map with an advertised trailer should be valid"),
        );
        let selected = map
            .preparation_range_for_window(10.0, 20.0)
            .expect("window should select the final SIDX reference");
        assert_eq!(selected.bytes, 10..20);
        let interior = map
            .preparation_range_for_window(0.0, 10.0)
            .expect("window should select the interior SIDX reference");
        assert_eq!(selected_preparation_bytes(&map, &interior), Some(0..10));
        assert_eq!(selected_preparation_bytes(&map, &selected), Some(10..24));

        let mut before = test_before(100.0);
        before.start_seconds = 10.0;
        before.end_seconds = 20.0;
        before.key.start_bits = 10.0_f64.to_bits();
        before.key.end_bits = 20.0_f64.to_bits();
        before.ranges[0].map = map.clone();
        before.ranges[0].bytes = selected_preparation_bytes(&map, &selected)
            .expect("final selected range should include the advertised trailer");
        before.ranges[0].start_seconds = selected.start_seconds;
        before.ranges[0].end_seconds = selected.end_seconds;

        let mut plan = test_plan(&before, 12, HighPreparationPlanOutcome::Completed, 1);
        plan.selected_spans[0].start_seconds = selected.start_seconds;
        plan.selected_spans[0].end_seconds = selected.end_seconds;
        plan.selected_spans[0].byte_length =
            before.ranges[0].bytes.end - before.ranges[0].bytes.start;

        assert!(plan_selected_ranges_match(&plan, &before, &test_binding()));
        plan.selected_spans[0].byte_length = selected.bytes.end - selected.bytes.start;
        assert!(!plan_selected_ranges_match(&plan, &before, &test_binding()));
    }

    #[test]
    fn zero_range_deferred_cancelled_and_failed_plans_are_not_retained() {
        let before = test_before(100.0);
        let binding = test_binding();
        let plans = [
            test_plan(&before, 0, HighPreparationPlanOutcome::Admitted, 0),
            test_plan(&before, 1, HighPreparationPlanOutcome::Deferred, 0),
            test_plan(&before, 2, HighPreparationPlanOutcome::Cancelled, 0),
            test_plan(&before, 3, HighPreparationPlanOutcome::Failed, 0),
        ];
        let mut ledger = PlanLedger::default();
        retain_plan_candidates(&mut ledger, &plans, Some(&before), &binding);
        assert!(ledger.entries.is_empty());
        assert_eq!(ledger.observed_candidates, 0);
    }

    #[test]
    fn admission_snapshot_retention_stays_bounded_at_sixteen_plans() {
        let before = test_before(100.0);
        let binding = test_binding();
        let plans = (1..=TRACKED_PLAN_LIMIT + 1)
            .map(|plan_id| {
                test_plan(
                    &before,
                    plan_id as u64,
                    HighPreparationPlanOutcome::Admitted,
                    0,
                )
            })
            .collect::<Vec<_>>();
        let mut ledger = PlanLedger::default();
        retain_plan_candidates(&mut ledger, &plans, Some(&before), &binding);
        assert_eq!(ledger.entries.len(), TRACKED_PLAN_LIMIT);
        assert_eq!(ledger.observed_candidates, (TRACKED_PLAN_LIMIT + 1) as u64);
        assert!(ledger.truncated);
    }

    #[test]
    fn full_plan_retention_keeps_all_candidates_then_fails_closed_at_limit() {
        let before = test_before(100.0);
        let binding = test_binding();
        let plans = (1..=FULL_CAPTURE_RECORD_LIMIT + 1)
            .map(|plan_id| {
                test_plan(
                    &before,
                    plan_id as u64,
                    HighPreparationPlanOutcome::Admitted,
                    0,
                )
            })
            .collect::<Vec<_>>();
        let mut ledger = PlanLedger {
            full_capture: true,
            ..PlanLedger::default()
        };
        retain_plan_candidates(&mut ledger, &plans, Some(&before), &binding);
        assert_eq!(ledger.entries.len(), FULL_CAPTURE_RECORD_LIMIT);
        assert_eq!(ledger.order.front(), Some(&1));
        assert_eq!(
            ledger.order.back(),
            Some(&(FULL_CAPTURE_RECORD_LIMIT as u64))
        );
        assert_eq!(
            ledger.observed_candidates,
            (FULL_CAPTURE_RECORD_LIMIT + 1) as u64
        );
        assert!(ledger.truncated);
    }

    fn canonical_media_playlist() -> &'static str {
        concat!(
            "#EXTM3U\n",
            "#EXT-X-TARGETDURATION:2\n",
            "#EXT-X-MAP:URI=\"video.m4s\",BYTERANGE=\"100@0\"\n",
            "#EXTINF:2.000,\n#EXT-X-BYTERANGE:200@100\nvideo.m4s?segment=100-200\n",
            "#EXTINF:2.000,\n#EXT-X-BYTERANGE:200@300\nvideo.m4s?segment=300-200\n",
            "#EXT-X-ENDLIST\n",
        )
    }

    fn bound_media_playlist() -> String {
        canonical_media_playlist()
            .replace(
                "URI=\"video.m4s\"",
                &format!("URI=\"video.m4s?playback_reader={TEST_READER}\""),
            )
            .replace(
                "video.m4s?segment=100-200",
                &format!("video.m4s?segment=100-200&playback_reader={TEST_READER}"),
            )
            .replace(
                "video.m4s?segment=300-200",
                &format!("video.m4s?segment=300-200&playback_reader={TEST_READER}"),
            )
    }

    #[test]
    fn lower_bound_counts_only_known_missing_to_readable_ranges() {
        assert_eq!(
            readable_transition_lower_bound(ReadState::Missing, ReadState::Readable),
            1
        );
        assert_eq!(
            readable_transition_lower_bound(ReadState::Readable, ReadState::Readable),
            0
        );
        assert_eq!(
            readable_transition_lower_bound(ReadState::Unknown, ReadState::Readable),
            0
        );
        assert_eq!(
            readable_transition_lower_bound(ReadState::Missing, ReadState::Unknown),
            0
        );
    }

    #[test]
    fn reader_bound_playlists_match_canonical_content_and_preserve_ranges() {
        let canonical_url = url::Url::parse("http://127.0.0.1/hls/session/video.m3u8").unwrap();
        let bound_url = url::Url::parse(&format!(
            "http://127.0.0.1/hls/session/video.m3u8?playback_reader={TEST_READER}"
        ))
        .unwrap();
        let bound = bound_media_playlist();

        let legacy_error = validate_media_playlist_body(&bound_url, &bound, 2).unwrap_err();
        assert_eq!(
            legacy_error,
            "selected production media playlist omitted a valid initialization map"
        );
        validate_media_playlist_body(&canonical_url, canonical_media_playlist(), 2).unwrap();
        compare_reader_bound_playlist(
            &canonical_url,
            &bound_url,
            canonical_media_playlist(),
            &bound,
            TEST_READER,
            true,
        )
        .unwrap();
    }

    #[test]
    fn reader_bound_playlist_rejects_invalid_binding_and_reference_changes() {
        let canonical_url = url::Url::parse("http://127.0.0.1/hls/session/video.m3u8").unwrap();
        let bound_url = url::Url::parse(&format!(
            "http://127.0.0.1/hls/session/video.m3u8?playback_reader={TEST_READER}"
        ))
        .unwrap();
        let bound = bound_media_playlist();
        let rejects = |candidate: &str| {
            compare_reader_bound_playlist(
                &canonical_url,
                &bound_url,
                canonical_media_playlist(),
                candidate,
                TEST_READER,
                true,
            )
            .is_err()
        };

        assert!(rejects(
            &bound.replace(&format!("?playback_reader={TEST_READER}",), "",)
        ));
        assert!(rejects(
            &bound.replace(TEST_READER, "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",)
        ));
        assert!(rejects(&bound.replace(
            &format!("playback_reader={TEST_READER}"),
            &format!("playback_reader={TEST_READER}&playback_reader={TEST_READER}"),
        )));
        assert!(rejects(&bound.replace(
            &format!("playback_reader={TEST_READER}"),
            &format!("playback_reader={TEST_READER}&extra=1"),
        )));
        assert!(rejects(
            &bound.replace("segment=100-200", "segment=100-199")
        ));
        assert!(rejects(
            &bound.replace("BYTERANGE=\"100@0\"", "BYTERANGE=\"101@0\"")
        ));
        assert!(rejects(&bound.replace(
            &format!("video.m4s?playback_reader={TEST_READER}"),
            &format!("http://example.test/video.m4s?playback_reader={TEST_READER}"),
        )));
        assert!(rejects(&bound.replace(
            &format!("video.m4s?playback_reader={TEST_READER}"),
            &format!("video.m4s?playback_reader={TEST_READER}#fragment"),
        )));
        assert!(rejects(&bound.replace(
            &format!("video.m4s?playback_reader={TEST_READER}"),
            &format!("http://user@127.0.0.1/video.m4s?playback_reader={TEST_READER}"),
        )));
    }

    #[test]
    fn reader_bound_master_requires_exact_uri_equivalence() {
        let canonical_url = url::Url::parse("http://127.0.0.1/hls/session/master.m3u8").unwrap();
        let bound_url = url::Url::parse(&format!(
            "http://127.0.0.1/hls/session/master.m3u8?playback_reader={TEST_READER}"
        ))
        .unwrap();
        let canonical = concat!(
            "#EXTM3U\n",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",URI=\"audio.m3u8\"\n",
            "#EXT-X-STREAM-INF:BANDWIDTH=200000,AUDIO=\"audio\"\n",
            "video.m3u8\n",
        );
        let bound = format!(
            "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",URI=\"audio.m3u8?playback_reader={TEST_READER}\"\n#EXT-X-STREAM-INF:BANDWIDTH=200000,AUDIO=\"audio\"\nvideo.m3u8?playback_reader={TEST_READER}\n"
        );
        compare_reader_bound_playlist(
            &canonical_url,
            &bound_url,
            canonical,
            &bound,
            TEST_READER,
            false,
        )
        .unwrap();
        assert!(
            compare_reader_bound_playlist(
                &canonical_url,
                &bound_url,
                canonical,
                &bound.replace("video.m3u8?playback_reader", "other.m3u8?playback_reader"),
                TEST_READER,
                false,
            )
            .is_err()
        );
    }

    #[test]
    fn maximum_bounded_arm_report_stays_within_serialization_limit() {
        assert_eq!(OPT_IN_FIXTURE_GENERATION_TIMEOUT.as_secs(), 240);
        let span = |index: usize| SelectedSpanReport {
            kind: if index.is_multiple_of(2) {
                "Video"
            } else {
                "Audio"
            },
            resource_id: "r".repeat(96),
            variant_id: "v".repeat(96),
            context_id: "c".repeat(96),
            session_id: "s".repeat(96),
            session_generation: 7,
            logical_window_start_seconds: 10.0,
            logical_window_end_seconds: 30.0,
            byte_range_start: index as u64 * 128,
            byte_range_end_exclusive: index as u64 * 128 + 64,
            before_read_state: "missing",
            after_read_state: "readable",
            newly_readable_bytes_lower_bound: 1,
            readable: true,
        };
        let selected_spans = (0..4).map(span).collect::<Vec<_>>();
        let plans = vec![PlanReport {
            plan_id: 0,
            context_id: "c".repeat(96),
            reader_id: "d".repeat(96),
            session_id: "s".repeat(96),
            session_generation: 7,
            target_variant_id: Some("v".repeat(96)),
            window_start_seconds: 10.0,
            window_end_seconds: 30.0,
            initial_window_readable: Some(false),
            initial_inspection: Some(CacheWindowInspectionReport::from(
                CacheWindowInspection::missing(CacheWindowReason::NotCached, 17),
            )),
            final_inspection: Some(CacheWindowInspectionReport::from(
                CacheWindowInspection::readable(29),
            )),
            outcome: "Completed",
            window_readable: true,
            admitted_sample_monotonic_seconds: 100.0,
            terminal_observed_monotonic_seconds: Some(110.0),
            selected_spans: selected_spans.clone(),
        }];
        let transfer = |index: usize| RangeTransferReport {
            kind: Some("Video"),
            context_id: "c".repeat(96),
            reader_id: "d".repeat(96),
            session_id: "s".repeat(96),
            session_generation: 7,
            variant_id: "v".repeat(96),
            resource_id: "r".repeat(96),
            logical_window_start_seconds: 10.0,
            logical_window_end_seconds: 30.0,
            range_start: index as u64 * 128,
            range_end_exclusive: index as u64 * 128 + 64,
            status_code: 206,
            body_complete: Some(true),
            bytes_observed: Some(64),
            request_started_monotonic_seconds: 101.0,
            completed_monotonic_seconds: Some(102.0),
        };
        let origin_range_transfers = (0..4).map(transfer).collect::<Vec<_>>();
        let player_range_transfers = (0..4).map(transfer).collect::<Vec<_>>();
        let report = ArmReport {
            schema_version: 1,
            arm: "on",
            status: "inconclusive",
            eligible: false,
            transport_boundary: ARM_TRANSPORT_BOUNDARY,
            fixture_generation_timeout_seconds: OPT_IN_FIXTURE_GENERATION_TIMEOUT.as_secs(),
            fixture_is_fresh: true,
            cache_is_fresh: true,
            reader: ReaderReport {
                id: "a".repeat(96),
                context_id: "c".repeat(96),
                session_id: "s".repeat(96),
                session_generation: 7,
            },
            native: NativeReport {
                mode: "continuous_native_control_v1",
                requested_duration_seconds: 600,
                deadline_seconds: 720,
                phase_completed: true,
                muted_verified: true,
                system_audio_mute_verified: true,
                automatic_waiting_enabled: true,
                high_low_high_decoded: false,
                decode_censored: false,
                seek_count: 0,
                rate_change_count: 0,
                item_replacement_count: 0,
                buffer_cap_set: false,
                challenge_sample_count: CONTROL_SAMPLE_LIMIT as u64,
                challenge_samples_truncated: false,
            },
            plans,
            origin_range_transfers,
            player_range_transfers,
            plan_history_retention: PlanHistoryRetentionReport {
                observed_matching_candidates: 1,
                internally_retained_records: 1,
                internal_record_limit: FULL_CAPTURE_RECORD_LIMIT,
                serialized_plan_records: 1,
                serialization_record_limit: FULL_CAPTURE_RECORD_LIMIT,
                producer_history_limit: FULL_CAPTURE_RECORD_LIMIT,
                truncated: false,
            },
            transfer_event_retention: TransferEventRetentionReport {
                origin_recovery_range_events_observed: FULL_RANGE_EVENT_LIMIT as u64,
                origin_witnesses_retained: 4,
                origin_ring_limit: FULL_RANGE_EVENT_LIMIT,
                origin_ring_truncated: false,
                player_recovery_range_events_observed: FULL_RANGE_EVENT_LIMIT as u64,
                player_witnesses_retained: 4,
                player_ring_limit: FULL_RANGE_EVENT_LIMIT,
                player_ring_truncated: false,
            },
            logical_range_counts: LogicalRangeCounts {
                requested_resource_ranges: 64,
                readable_resource_ranges: 32,
                deferred_resource_ranges: 32,
            },
            coordinator_diagnostics: CoordinatorDiagnosticsReport {
                admitted_plans: 16,
                completed_plans: 8,
                deferred_plans: 8,
                requested_resource_ranges: 64,
                readable_resource_ranges: 32,
                deferred_resource_ranges: 32,
                recent_plans: (0..FULL_CAPTURE_RECORD_LIMIT)
                    .map(|_| CoordinatorPlanSummaryReport {
                        plan_id: u64::MAX,
                        outcome: "Deferred",
                        defer_reason: Some("CacheInspectionUnavailable"),
                        window_start_seconds: Some(f64::MAX),
                        window_end_seconds: Some(-f64::MAX),
                        requested_resource_ranges: u32::MAX,
                        readable_resource_ranges: u32::MAX,
                        deferred_resource_ranges: u32::MAX,
                        selected_span_count: 1_024,
                        initial_inspection: Some(CacheWindowInspectionReport::from(
                            CacheWindowInspection::unknown(CacheWindowReason::Busy, 31),
                        )),
                        final_inspection: Some(CacheWindowInspectionReport::from(
                            CacheWindowInspection::unknown(CacheWindowReason::IdentityChanged, 47),
                        )),
                    })
                    .collect(),
                projected_history_truncated: false,
                source_history_completeness: "complete",
            },
            attribution: AttributionReport {
                exclusive_attribution: "not_proven",
                causal_faster_selection_claim: false,
            },
            high_video_media_ingress_capture_status: "captured",
            high_video_media_ingress_unavailable_reason: None,
            first_recovery_high_video_media_ingress: Some(
                FirstRecoveryHighVideoMediaIngressReport {
                    resource_id: "r".repeat(96),
                    range_start: u64::MAX,
                    range_end_exclusive: u64::MAX,
                    fragment_ordinal_zero_based: u64::MAX,
                    media_start_seconds: f64::MAX,
                    media_end_seconds: f64::MAX,
                    request_observed_monotonic_seconds: Some(f64::MAX),
                    handler_response_observed: true,
                    handler_status_code: Some(u16::MAX),
                    handler_headers_returned_monotonic_seconds: Some(f64::MAX),
                    handler_headers_returned_semantics: "next_handler_response_returned; not_client_byte_receipt",
                },
            ),
            avmetrics_rendition_switches: Some(AvmetricsRenditionSwitchesReport {
                schema_version: 1,
                clock: "CLOCK_MONOTONIC",
                status: "s".repeat(64),
                starts_count: u64::MAX,
                completions_count: u64::MAX,
                stream_error_count: u64::MAX,
                source_truncated: true,
                source_dropped_count: u64::MAX,
                arm_projection_truncated: true,
                arm_projection_dropped_count: u64::MAX,
                events: (0..AVMETRICS_ARM_EVENT_LIMIT)
                    .map(|_| AvmetricsRenditionSwitchEventReport {
                        sequence: u64::MAX,
                        kind: "switch_complete",
                        media_time_seconds: Some(f64::MAX),
                        callback_monotonic_seconds: Some(f64::MAX),
                        from_bitrate_bps: Some(u64::MAX),
                        to_bitrate_bps: Some(u64::MAX),
                        from_width: Some(u32::MAX),
                        from_height: Some(u32::MAX),
                        to_width: Some(u32::MAX),
                        to_height: Some(u32::MAX),
                        did_succeed: Some(true),
                    })
                    .collect(),
            }),
            first_recovery_high_origin_request: Some(RecoveryRangeRequest {
                elapsed_ms: 1_000,
                monotonic_seconds: Some(100.0),
                range_start: 0,
                range_length: 64,
                status_code: 206,
            }),
            first_recovery_high_completed_source_body: Some(FirstCompletedSourceBody {
                resource_id: "r".repeat(96),
                range_start: 0,
                range_end_exclusive: 64,
                status_code: 206,
                body_complete: true,
                bytes_observed: 64,
                request_started_monotonic_seconds: 100.0,
                completed_monotonic_seconds: Some(101.0),
            }),
            first_recovery_high_decoded_monotonic_seconds: Some(102.0),
            recovery_measurement: project_recovery_measurement(
                &serde_json::json!({
                    "video_size_expectations": {"entries": [
                        {}, {}, {"matched": true, "samples": [
                            {"display_time_seconds": 1.0, "observed_monotonic_seconds": 102.0},
                            {"display_time_seconds": 2.0, "observed_monotonic_seconds": 103.0},
                            {"display_time_seconds": 3.0, "observed_monotonic_seconds": 104.0}
                        ]}
                    ]},
                    "playback_timeline": {
                        "truncated": false,
                        "samples": (1..=RECOVERY_TIMELINE_SAMPLE_LIMIT)
                            .map(|index| serde_json::json!({
                                "observed_monotonic_seconds": 100.0 + index as f64,
                                "playhead_seconds": 90.0,
                                "time_control_status": "playing"
                            }))
                            .collect::<Vec<_>>()
                    },
                    "access_log_observations": {
                        "truncated": false,
                        "events": (0..RECOVERY_ACCESS_LOG_EVENT_LIMIT)
                            .map(|event_index| serde_json::json!({
                                "event_index": event_index,
                                "stalls": event_index
                            }))
                            .collect::<Vec<_>>()
                    }
                }),
                Some(101.0),
            ),
            recovery_preparation: Some(RecoveryPreparationReport {
                plan_id: 0,
                window_start_seconds: 10.0,
                window_end_seconds: 30.0,
                completed: true,
                initial_window_readable: Some(false),
                window_readable: true,
                initial_missing_to_final_readable: true,
                newly_readable_bytes_lower_bound: 4,
                newly_readable_semantics: "one_byte_lower_bound_per_exact_range_none_to_full_some_transition",
                completed_origin_range_overlaps: true,
                player_range_overlap_status: "yes",
                admitted_sample_monotonic_seconds: 100.0,
                terminal_observed_monotonic_seconds: Some(110.0),
                selected_spans,
            }),
            inconclusive_reason: Some("x".repeat(160)),
            retained_assessment_diagnostics: None,
            probe_toggle: Some(ProbeToggleReport {
                preparation_enabled: true,
                probe_enabled: true,
                attempts: u64::MAX,
                successful_samples: u64::MAX,
                first_attempt_monotonic_seconds: Some(f64::MAX),
                first_successful_sample_monotonic_seconds: Some(f64::MAX),
            }),
            full_range_observations: Some(FullRangeObservationsReport {
                origin: (0..FULL_RANGE_EVENT_LIMIT)
                    .map(|index| FullRangeObservationReport {
                        resource_id: "r".repeat(96),
                        kind: "Video",
                        range_start: if index == 0 { 0 } else { u64::MAX },
                        range_end_exclusive: if index == 0 { 64 } else { u64::MAX },
                        status_code: if index == 0 { 206 } else { u16::MAX },
                        body_complete: Some(true),
                        bytes_observed: Some(if index == 0 { 64 } else { u64::MAX }),
                        request_started_monotonic_seconds: if index == 0 {
                            101.0
                        } else {
                            f64::MAX
                        },
                        completed_monotonic_seconds: Some(if index == 0 {
                            102.0
                        } else {
                            f64::MAX
                        }),
                    })
                    .collect(),
                player: Vec::new(),
            }),
        };

        let encoded = serde_json::to_vec(&report).expect("bounded arm report serializes");
        let value: Value = serde_json::from_slice(&encoded).expect("bounded arm report parses");
        assert_eq!(
            value["fixture_generation_timeout_seconds"].as_u64(),
            Some(240)
        );
        assert_eq!(
            value["coordinator_diagnostics"]["admitted_plans"].as_u64(),
            Some(16)
        );
        assert_eq!(
            value["coordinator_diagnostics"]["recent_plans"]
                .as_array()
                .map(Vec::len),
            Some(FULL_CAPTURE_RECORD_LIMIT)
        );
        assert_eq!(
            value["full_range_observations"]["origin"]
                .as_array()
                .unwrap()
                .len(),
            FULL_RANGE_EVENT_LIMIT
        );
        assert_eq!(
            value["full_range_observations"]["player"]
                .as_array()
                .unwrap()
                .len(),
            0
        );
        assert_eq!(
            value["transfer_event_retention"]["origin_recovery_range_events_observed"],
            FULL_RANGE_EVENT_LIMIT as u64
        );
        assert_eq!(
            value["transfer_event_retention"]["origin_witnesses_retained"],
            value["origin_range_transfers"].as_array().unwrap().len()
        );
        assert_eq!(
            value["transfer_event_retention"]["player_witnesses_retained"],
            value["player_range_transfers"].as_array().unwrap().len()
        );
        let raw_keys = value["full_range_observations"]["origin"][0]
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect::<std::collections::BTreeSet<_>>();
        assert_eq!(
            raw_keys,
            std::collections::BTreeSet::from([
                "resource_id",
                "kind",
                "range_start",
                "range_end_exclusive",
                "status_code",
                "body_complete",
                "bytes_observed",
                "request_started_monotonic_seconds",
                "completed_monotonic_seconds",
            ])
        );
        let full_event = &value["full_range_observations"]["origin"][0];
        let selected_event = &value["origin_range_transfers"][0];
        for key in [
            "resource_id",
            "kind",
            "range_start",
            "range_end_exclusive",
            "status_code",
            "body_complete",
            "bytes_observed",
            "request_started_monotonic_seconds",
            "completed_monotonic_seconds",
        ] {
            assert_eq!(full_event[key], selected_event[key]);
        }
        assert_eq!(
            value["plans"][0]["initial_inspection"],
            serde_json::json!({"state": "Missing", "reason": "NotCached", "checked_bytes": 17})
        );
        assert_eq!(
            value["plans"][0]["final_inspection"],
            serde_json::json!({"state": "Readable", "reason": "None", "checked_bytes": 29})
        );
        assert_eq!(
            value["coordinator_diagnostics"]["recent_plans"][0]["initial_inspection"],
            serde_json::json!({"state": "Unknown", "reason": "Busy", "checked_bytes": 31})
        );
        assert_eq!(
            value["coordinator_diagnostics"]["recent_plans"][0]["final_inspection"],
            serde_json::json!({"state": "Unknown", "reason": "IdentityChanged", "checked_bytes": 47})
        );
        assert!(
            value["recovery_preparation"]
                .get("initial_inspection")
                .is_none()
        );
        assert!(
            value["recovery_preparation"]
                .get("final_inspection")
                .is_none()
        );
        for inspection in [
            &value["plans"][0]["initial_inspection"],
            &value["plans"][0]["final_inspection"],
            &value["coordinator_diagnostics"]["recent_plans"][0]["initial_inspection"],
            &value["coordinator_diagnostics"]["recent_plans"][0]["final_inspection"],
        ] {
            let keys = inspection
                .as_object()
                .expect("inspection is an object")
                .keys()
                .map(String::as_str)
                .collect::<std::collections::BTreeSet<_>>();
            assert_eq!(
                keys,
                std::collections::BTreeSet::from(["checked_bytes", "reason", "state"])
            );
        }
        let mut legacy_plan = report.plans[0].clone();
        legacy_plan.initial_inspection = None;
        legacy_plan.final_inspection = None;
        let legacy_plan = serde_json::to_value(legacy_plan).expect("legacy plan serializes");
        assert!(legacy_plan.get("initial_inspection").is_none());
        assert!(legacy_plan.get("final_inspection").is_none());
        assert!(
            encoded.len() <= FULL_ARM_REPORT_LIMIT,
            "maximum bounded report serialized to {} bytes",
            encoded.len()
        );
    }

    #[test]
    fn recovery_measurement_projects_ordered_probe_observations() {
        let probe = serde_json::json!({
            "video_size_expectations": {"entries": [
                {}, {}, {"matched": true, "samples": [
                    {"display_time_seconds": 7.0, "observed_monotonic_seconds": 201.0},
                    {"display_time_seconds": 8.0, "observed_monotonic_seconds": 202.0}
                ]}
            ]},
            "playback_timeline": {"truncated": false, "samples": [{
                "observed_monotonic_seconds": 200.0,
                "playhead_seconds": 180.0,
                "time_control_status": "waiting"
            }]},
            "access_log_observations": {"truncated": false, "events": [{
                "event_index": 4,
                "stalls": 2
            }]}
        });

        let projected = serde_json::to_value(project_recovery_measurement(&probe, Some(199.0)))
            .expect("recovery measurement serializes");
        assert_eq!(projected["recovery_monotonic_seconds"], 199.0);
        assert_eq!(projected["high_samples"][0]["display_time_seconds"], 7.0);
        assert_eq!(
            projected["high_samples"][1]["observed_monotonic_seconds"],
            202.0
        );
        assert_eq!(
            projected["timeline"]["samples"][0]["playhead_seconds"],
            180.0
        );
        assert_eq!(
            projected["timeline"]["samples"][0]["time_control_status"],
            "waiting"
        );
        assert_eq!(projected["access_log"]["events"][0]["event_index"], 4);
        assert_eq!(projected["access_log"]["events"][0]["stalls"], 2);
    }

    #[test]
    fn recovery_measurement_keeps_missing_and_malformed_evidence_unknown() {
        let probe = serde_json::json!({
            "video_size_expectations": {"entries": [
                {}, {}, {"matched": false, "samples": [
                    {"display_time_seconds": 1.0, "observed_monotonic_seconds": 2.0}
                ]}
            ]},
            "playback_timeline": {"truncated": true, "samples": [{
                "observed_monotonic_seconds": 3.0,
                "playhead_seconds": null,
                "time_control_status": "paused"
            }]},
            "access_log_observations": {"truncated": true, "events": [{
                "event_index": 0,
                "stalls": null
            }]}
        });
        let projected = project_recovery_measurement(&probe, Some(f64::NAN));
        let value = serde_json::to_value(projected).expect("unknown evidence serializes");
        assert_eq!(value["recovery_monotonic_seconds"], Value::Null);
        assert_eq!(value["high_samples"], serde_json::json!([]));
        assert_eq!(value["timeline"]["truncated"], true);
        assert_eq!(
            value["timeline"]["samples"][0]["playhead_seconds"],
            Value::Null
        );
        assert_eq!(value["access_log"]["truncated"], true);
        assert_eq!(value["access_log"]["events"][0]["stalls"], Value::Null);

        let malformed_timeline = serde_json::json!({
            "playback_timeline": {"truncated": false, "samples": [
                {"observed_monotonic_seconds": 3.0, "playhead_seconds": 2.0, "time_control_status": "playing"},
                {"observed_monotonic_seconds": "bad", "playhead_seconds": 2.0, "time_control_status": "playing"}
            ]}
        });
        let projected = project_recovery_measurement(&malformed_timeline, None);
        assert!(projected.timeline.is_none());

        let malformed_rows = serde_json::json!({
            "video_size_expectations": {"entries": [
                {}, {}, {"matched": true, "samples": [
                    {"display_time_seconds": 1.0, "observed_monotonic_seconds": 2.0},
                    {"display_time_seconds": 2.0, "observed_monotonic_seconds": "bad"}
                ]}
            ]},
            "access_log_observations": {"truncated": false, "events": [
                {"event_index": 0, "stalls": 1},
                {"event_index": "bad", "stalls": 2}
            ]}
        });
        let projected = project_recovery_measurement(&malformed_rows, None);
        assert!(projected.high_samples.is_empty());
        assert!(projected.access_log.is_none());
    }

    #[test]
    fn recovery_measurement_rejects_over_limit_and_gapped_observations() {
        let high_samples = (0..=RECOVERY_HIGH_SAMPLE_LIMIT)
            .map(|index| {
                serde_json::json!({
                    "display_time_seconds": index as f64,
                    "observed_monotonic_seconds": 10.0 + index as f64
                })
            })
            .collect::<Vec<_>>();
        let duplicate_high_samples = serde_json::json!({
            "video_size_expectations": {"entries": [
                {}, {}, {"matched": true, "samples": [
                    {"display_time_seconds": 1.0, "observed_monotonic_seconds": 10.0},
                    {"display_time_seconds": 1.0, "observed_monotonic_seconds": 11.0}
                ]}
            ]}
        });
        let excessive = serde_json::json!({
            "video_size_expectations": {"entries": [
                {}, {}, {"matched": true, "samples": high_samples}
            ]},
            "playback_timeline": {
                "truncated": false,
                "samples": (0..=RECOVERY_TIMELINE_SAMPLE_LIMIT)
                    .map(|index| serde_json::json!({
                        "observed_monotonic_seconds": 10.0 + index as f64,
                        "playhead_seconds": 1.0,
                        "time_control_status": "playing"
                    }))
                    .collect::<Vec<_>>()
            },
            "access_log_observations": {
                "truncated": false,
                "events": (0..=RECOVERY_ACCESS_LOG_EVENT_LIMIT)
                    .map(|event_index| serde_json::json!({"event_index": event_index}))
                    .collect::<Vec<_>>()
            }
        });
        let projected = project_recovery_measurement(&excessive, None);
        assert!(projected.high_samples.is_empty());
        assert!(projected.timeline.is_none());
        assert!(projected.access_log.is_none());
        assert!(
            project_recovery_measurement(&duplicate_high_samples, None)
                .high_samples
                .is_empty()
        );
    }

    #[test]
    fn coordinator_diagnostics_distinguish_deferred_from_no_admission() {
        let before = test_before(100.0);
        let mut no_admission = HighPreparationObservation::default();
        let no_admission_report = coordinator_diagnostics(&no_admission, false);
        assert_eq!(no_admission_report.admitted_plans, 0);
        assert_eq!(no_admission_report.deferred_plans, 0);
        assert!(no_admission_report.recent_plans.is_empty());

        no_admission.deferred_plans = 1;
        let mut deferred = test_plan(&before, 29, HighPreparationPlanOutcome::Deferred, 0);
        deferred.defer_reason = Some(HighPreparationDeferReason::GlobalJobLimit);
        deferred.deferred_resource_ranges = 2;
        no_admission.plan_history.push(deferred);
        let deferred_report = coordinator_diagnostics(&no_admission, false);
        assert_eq!(deferred_report.admitted_plans, 0);
        assert_eq!(deferred_report.deferred_plans, 1);
        assert_eq!(deferred_report.recent_plans[0].outcome, "Deferred");
        assert_eq!(
            deferred_report.recent_plans[0].defer_reason,
            Some("GlobalJobLimit")
        );
        let serialized = serde_json::to_value(&deferred_report).expect("diagnostics serialize");
        assert_eq!(serialized["deferred_plans"].as_u64(), Some(1));
        assert_eq!(
            serialized["recent_plans"][0]["defer_reason"],
            "GlobalJobLimit"
        );
        assert!(
            serialized["recent_plans"][0]
                .get("initial_inspection")
                .is_none()
        );
        assert!(
            serialized["recent_plans"][0]
                .get("final_inspection")
                .is_none()
        );
    }

    #[test]
    fn full_coordinator_diagnostics_report_completeness_only_without_overflow() {
        let before = test_before(100.0);
        let mut observation = HighPreparationObservation {
            plan_history: (0..38)
                .map(|index| test_plan(&before, index + 1, HighPreparationPlanOutcome::Deferred, 1))
                .collect(),
            ..HighPreparationObservation::default()
        };
        let complete = coordinator_diagnostics(&observation, true);
        assert_eq!(complete.recent_plans.len(), 38);
        assert!(!complete.projected_history_truncated);
        assert_eq!(complete.source_history_completeness, "complete");

        observation.plan_history_overflowed = true;
        let overflowed = coordinator_diagnostics(&observation, true);
        assert!(overflowed.projected_history_truncated);
        assert_eq!(overflowed.source_history_completeness, "incomplete");
    }

    #[test]
    fn coordinator_diagnostics_are_bounded_and_exclude_plan_identities() {
        let before = test_before(100.0);
        let observation = HighPreparationObservation {
            plan_history: (0..TRACKED_PLAN_LIMIT + 2)
                .map(|index| {
                    let mut plan = test_plan(
                        &before,
                        index as u64,
                        HighPreparationPlanOutcome::Admitted,
                        1,
                    );
                    plan.context_id = Some("private-context-marker".to_owned());
                    plan.http_reader_id = Some("private-reader-marker".to_owned());
                    plan.session_id = Some("private-session-marker".to_owned());
                    plan
                })
                .collect(),
            ..HighPreparationObservation::default()
        };

        let diagnostic = coordinator_diagnostics(&observation, false);
        let encoded = serde_json::to_vec(&diagnostic).expect("diagnostics serialize");
        assert_eq!(diagnostic.recent_plans.len(), TRACKED_PLAN_LIMIT);
        assert!(diagnostic.projected_history_truncated);
        assert_eq!(diagnostic.source_history_completeness, "unknown");
        assert!(encoded.len() <= ARM_REPORT_LIMIT);
        let encoded = String::from_utf8(encoded).expect("JSON is UTF-8");
        assert!(!encoded.contains("private-context-marker"));
        assert!(!encoded.contains("private-reader-marker"));
        assert!(!encoded.contains("private-session-marker"));
    }

    #[test]
    fn challenge_response_requires_current_ticket_and_fresh_native_time() {
        let ticket = HlsPlaybackContextTicket {
            context_id: "context".to_owned(),
            challenge: "challenge".to_owned(),
            session_id: "session".to_owned(),
            session_generation: 7,
            next_sequence: 3,
            validity_millis: 5_000,
            http_reader_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".to_owned(),
        };
        let mut sample = NativeSample {
            sample_request_id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned(),
            context_id: "context".to_owned(),
            challenge: "challenge".to_owned(),
            reader_id: ticket.http_reader_id.clone(),
            session_generation: 7,
            sequence: 3,
            sample_monotonic_seconds: 11.0,
            playhead_seconds: Some(4.0),
            continuous_buffered_end_seconds: Some(30.0),
            playback_rate: Some(1.0),
            time_control_status: "playing".to_owned(),
        };
        assert!(challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.context_id = "other-context".to_owned();
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.context_id = "context".to_owned();
        sample.challenge = "other-challenge".to_owned();
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.challenge = "challenge".to_owned();
        sample.reader_id = "other-reader".to_owned();
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.reader_id = ticket.http_reader_id.clone();
        sample.session_generation += 1;
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.session_generation = ticket.session_generation;
        sample.sequence += 1;
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.sequence = ticket.next_sequence;
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            11.0,
            11.5
        ));
        assert!(!challenge_response_is_fresh(
            &sample,
            "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            &ticket,
            10.0,
            11.5
        ));
        sample.time_control_status = "waiting".to_owned();
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.time_control_status = "playing".to_owned();
        sample.continuous_buffered_end_seconds = None;
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            11.5
        ));
        sample.continuous_buffered_end_seconds = Some(30.0);
        assert!(!challenge_response_is_fresh(
            &sample,
            &sample.sample_request_id,
            &ticket,
            10.0,
            20.0
        ));
    }

    fn native_sample_test_bytes(
        ticket: &HlsPlaybackContextTicket,
        request_id: &str,
        sample_monotonic_seconds: f64,
    ) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({
            "sample_request_id": request_id,
            "context_id": ticket.context_id.as_str(),
            "challenge": ticket.challenge.as_str(),
            "reader_id": ticket.http_reader_id.as_str(),
            "session_generation": ticket.session_generation,
            "sequence": ticket.next_sequence,
            "sample_monotonic_seconds": sample_monotonic_seconds,
            "playhead_seconds": 4.0,
            "continuous_buffered_end_seconds": 30.0,
            "playback_rate": 1.0,
            "time_control_status": "playing"
        }))
        .expect("native sample fixture serializes")
    }

    fn write_private_native_sample_test_file(path: &Path, bytes: &[u8]) {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .expect("private sample fixture is created");
        file.write_all(bytes)
            .expect("private sample fixture is written");
        file.sync_all()
            .expect("private sample fixture is persisted");
    }

    fn native_sample_test_directory() -> tempfile::TempDir {
        let directory = tempfile::tempdir().expect("native sample test directory is created");
        fs::set_permissions(directory.path(), fs::Permissions::from_mode(0o700))
            .expect("native sample test directory is private");
        directory
    }

    #[test]
    fn native_sample_atomic_replacement_next_read_accepts_same_ticket() {
        let ticket = HlsPlaybackContextTicket {
            context_id: "context".to_owned(),
            challenge: "challenge".to_owned(),
            session_id: "session".to_owned(),
            session_generation: 7,
            next_sequence: 3,
            validity_millis: 5_000,
            http_reader_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".to_owned(),
        };
        let request_id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
        let old_request_id = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
        let requested_at = 10.0;
        let fresh_sample_time = 10.25;
        let now = 10.5;
        let directory = native_sample_test_directory();
        let sample_path = directory.path().join("sample.json");
        let replacement_path = directory.path().join("sample.next");
        write_private_native_sample_test_file(
            &sample_path,
            &native_sample_test_bytes(&ticket, old_request_id, fresh_sample_time),
        );
        write_private_native_sample_test_file(
            &replacement_path,
            &native_sample_test_bytes(&ticket, request_id, fresh_sample_time),
        );
        assert!(
            read_native_sample_with_before_open(&sample_path, || {
                fs::rename(&replacement_path, &sample_path)
                    .expect("atomic sample replacement is published");
            })
            .expect("replacement during open is safely observed")
            .is_none()
        );

        let accepted = read_native_sample(&sample_path)
            .expect("replacement sample can be read")
            .expect("replacement sample is present on the next read");
        assert_eq!(accepted.sample_request_id, request_id);
        assert_eq!(accepted.context_id, ticket.context_id);
        assert_eq!(accepted.challenge, ticket.challenge);
        assert_eq!(accepted.reader_id, ticket.http_reader_id);
        assert_eq!(accepted.session_generation, ticket.session_generation);
        assert_eq!(accepted.sequence, ticket.next_sequence);
        assert_eq!(accepted.sample_monotonic_seconds, fresh_sample_time);
        assert_eq!(accepted.playhead_seconds, Some(4.0));
        assert_eq!(accepted.continuous_buffered_end_seconds, Some(30.0));
        assert_eq!(accepted.playback_rate, Some(1.0));
        assert_eq!(accepted.time_control_status, "playing");
        assert!(challenge_response_is_fresh(
            &accepted,
            request_id,
            &ticket,
            requested_at,
            now
        ));
    }

    #[test]
    fn native_sample_rejects_in_place_mutation_and_invalid_replacements() {
        let ticket = HlsPlaybackContextTicket {
            context_id: "context".to_owned(),
            challenge: "challenge".to_owned(),
            session_id: "session".to_owned(),
            session_generation: 7,
            next_sequence: 3,
            validity_millis: 5_000,
            http_reader_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".to_owned(),
        };
        let directory = native_sample_test_directory();
        let sample_path = directory.path().join("sample.json");
        let before = native_sample_test_bytes(&ticket, "request", 12.0);
        let after = native_sample_test_bytes(&ticket, "request", 13.0);
        assert_eq!(before.len(), after.len());
        write_private_native_sample_test_file(&sample_path, &before);
        let mutation_error = read_native_sample_with_before_open(&sample_path, || {
            let mut file = OpenOptions::new()
                .write(true)
                .open(&sample_path)
                .expect("published sample remains writable by its owner");
            file.write_all(&after)
                .expect("same-object sample is mutated in place");
            file.sync_all().expect("in-place mutation is persisted");
            file.set_modified(std::time::SystemTime::now() + std::time::Duration::from_secs(10))
                .expect("in-place mutation receives a distinct modification time");
        })
        .err()
        .expect("same-object mutation must not be treated as replacement");
        assert!(mutation_error.contains("native sample identity changed"));

        fn replacement_error(
            directory: &Path,
            name: &str,
            replacement_bytes: &[u8],
            replacement_mode: u32,
        ) -> String {
            let path = directory.join(format!("{name}.json"));
            let replacement = directory.join(format!("{name}.next"));
            write_private_native_sample_test_file(&path, br#"{"sample_request_id":"old"}"#);
            write_private_native_sample_test_file(&replacement, replacement_bytes);
            fs::set_permissions(&replacement, fs::Permissions::from_mode(replacement_mode))
                .expect("replacement fixture mode is set");
            let error = read_native_sample_with_before_open(&path, || {
                fs::rename(&replacement, &path)
                    .expect("invalid replacement is atomically published");
            })
            .err()
            .expect("invalid replacement must not be skipped as benign");
            let _ = fs::remove_file(path);
            error
        }

        let valid_sample = native_sample_test_bytes(&ticket, "request", 14.0);
        assert!(
            replacement_error(directory.path(), "bad-mode", &valid_sample, 0o644)
                .contains("not a bounded private regular file")
        );
        let unreadable_error =
            replacement_error(directory.path(), "unreadable", &valid_sample, 0o000);
        assert!(
            unreadable_error.contains("could not be opened without following links")
                || unreadable_error.contains("not a bounded private regular file")
        );
        assert!(
            replacement_error(
                directory.path(),
                "oversized",
                &vec![b'x'; CONTROL_MESSAGE_LIMIT + 1],
                0o600
            )
            .contains("not a bounded private regular file")
        );
        assert!(
            replacement_error(directory.path(), "invalid-json", b"{", 0o600)
                .contains("continuous-control schema")
        );

        let symlink_path = directory.path().join("symlink-race.json");
        let symlink_target = directory.path().join("symlink-target.json");
        let symlink_source = directory.path().join("symlink.next");
        write_private_native_sample_test_file(&symlink_path, &valid_sample);
        write_private_native_sample_test_file(&symlink_target, &valid_sample);
        std::os::unix::fs::symlink(&symlink_target, &symlink_source)
            .expect("symlink fixture is created");
        let symlink_error = read_native_sample_with_before_open(&symlink_path, || {
            fs::rename(&symlink_source, &symlink_path)
                .expect("symlink replacement is atomically published");
        })
        .err()
        .expect("symlink replacement must not be skipped as benign");
        assert!(symlink_error.contains("could not be opened without following links"));
    }

    #[test]
    fn control_failure_diagnostic_is_bounded_and_redacts_sample_values() {
        let path =
            std::env::temp_dir().join(format!("high-preparation-sample-{}.json", Uuid::new_v4()));
        let sample_json = r#"{
            "sample_request_id":"private-request-token",
            "context_id":"private-context-id",
            "challenge":"private-challenge-token",
            "reader_id":"private-reader-id",
            "session_generation":1,
            "sequence":2,
            "sample_monotonic_seconds":3.0,
            "playhead_seconds":4.0,
            "continuous_buffered_end_seconds":5.0,
            "playback_rate":1.0,
            "time_control_status":"private-player-status"
        }"#;
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        file.write_all(sample_json.as_bytes()).unwrap();
        drop(file);

        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        let rejected_permissions = sample_failure_snapshot(&path);
        assert_eq!(rejected_permissions.mode_is_private, Some(false));
        assert_eq!(rejected_permissions.json_valid, None);
        assert!(rejected_permissions.fields.is_none());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        let diagnostic = ControlFailureDiagnostic {
            schema_version: 1,
            phase: "generated_update",
            error_category: control_failure_details(
                "in-process generated Update rejected the fresh native sample",
            )
            .1,
            update_status_code: Some("failed_precondition"),
            request_sequence: 2,
            elapsed_ms: 120,
            ticket_validity_ms: 5_000,
            client_ticket_age_ms: 120,
            probe_finished: false,
            snapshot_acquired_after_error: true,
            sample: sample_failure_snapshot(&path),
        };
        let encoded = control_failure_diagnostic_json(&diagnostic);
        let _ = fs::remove_file(&path);

        assert!(encoded.len() <= CONTROL_FAILURE_DIAGNOSTIC_LIMIT);
        assert!(encoded.contains("update_rejected"));
        assert!(encoded.contains("\"update_status_code\":\"failed_precondition\""));
        assert!(encoded.contains("\"snapshot_acquired_after_error\":true"));
        assert!(encoded.contains("\"time_control_status\":true"));
        assert!(encoded.contains("\"playback_state\":\"other\""));
        for private_value in [
            "private-request-token",
            "private-context-id",
            "private-challenge-token",
            "private-reader-id",
            "private-player-status",
        ] {
            assert!(!encoded.contains(private_value));
        }
    }

    #[test]
    fn control_failure_categories_are_static_and_unknown_errors_fail_closed() {
        assert_eq!(
            update_status_code_name(tonic::Code::FailedPrecondition),
            "failed_precondition"
        );
        assert_eq!(
            control_failure_details("in-process generated Update rejected the fresh native sample"),
            ("generated_update", "update_rejected")
        );
        assert_eq!(
            control_failure_details("unexpected error containing private data"),
            ("unknown", "unclassified_control_error")
        );
    }
}
