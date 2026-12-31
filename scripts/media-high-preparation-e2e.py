#!/usr/bin/env python3
"""Run the opt-in, credential-free native high-preparation comparison."""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_ARTIFACT_ROOT = ROOT / "build" / "MediaHighPreparationE2E" / "artifacts"
TOTAL_BUDGET_SECONDS = 60 * 60
COMPILE_BUDGET_SECONDS = 25 * 60
RUNTIME_BUDGET_SECONDS = 30 * 60
FINALIZE_BUDGET_SECONDS = 60
FIXTURE_GENERATION_TIMEOUT_SECONDS = 240
ARTIFACT_BYTES = 32 * 1024 * 1024
COMMAND_LOG_BYTES = 8 * 1024 * 1024
REPORT_BYTES = 64 * 1024
PROBE_REPORT_BYTES = 8 * 1024 * 1024
SUMMARY_BYTES = 16 * 1024
OUTPUT_RESERVE_BYTES = SUMMARY_BYTES + 2 * REPORT_BYTES + 4 * 1024
PROBE_OUTPUT_RESERVE_BYTES = SUMMARY_BYTES + 2 * PROBE_REPORT_BYTES + 4 * 1024
MAX_ARTIFACT_ENTRIES = 256
MAX_PLAN_RECORDS = 16
MAX_SERIALIZED_PLAN_RECORDS = 1
PROBE_PLAN_RECORDS = 1024
MAX_SELECTED_SPANS = 4
MAX_COORDINATOR_DIAGNOSTIC_PLANS = 16
CAUSAL_EVENT_RING_LIMIT = 96
PROBE_CAUSAL_EVENT_RING_LIMIT = 8192
COORDINATOR_PLAN_OUTCOMES = {"Admitted", "Completed", "Deferred", "Cancelled", "Failed"}
COORDINATOR_DEFER_REASONS = {
    "Disabled", "InvalidReader", "NoCurrentContext", "SessionUnavailable",
    "MissingContentIdentity", "IneligiblePrimary", "InsufficientBuffer",
    "MissingOriginSupply", "MissingSidxMap", "UnsafeWindow", "RangeBatchLimit",
    "NoRuntime", "ReaderStateLimit", "Cooldown", "AlreadyActive", "GlobalJobLimit",
    "WindowAlreadyReadable", "WindowNoLongerRelevant", "CacheInspectionUnavailable",
    "JobDeadlineExceeded", "OwnershipChanged", "Seek", "PausedOrStopped", "Preempted",
    "RangeFailure", "WindowNotReadable",
}
CACHE_INSPECTION_STATES = {"Readable", "Missing", "Unknown"}
CACHE_INSPECTION_REASONS = {
    "None", "NotCached", "IndexUnavailable", "OutOfRange", "Busy",
    "BudgetExceeded", "IdentityChanged", "IoFailure",
}
TEST_NAME = "media_high_preparation_native_tests::native_high_preparation_off_on_comparison"
PROBE_SELF_TEST_CASE = "high_preparation_player_verification_survives_cleanup"
PRIVATE_CONTROL_PUBLISH_CASE = "high_preparation_control_publishes_private_atomic_samples_under_umask_022_and_077"
ARM_REPORTS = {"off": "off.json", "on": "on.json"}
TRANSPORT_BOUNDARY = "in_process_generated_cache_service_trait"
NEWLY_READABLE_SEMANTICS = "one_byte_lower_bound_per_exact_range_none_to_full_some_transition"
RECOVERY_MEASUREMENT_NOTE = (
    "Coarse sampled playback cannot exclude brief stalls or a black screen."
)
PROBE_TOGGLE_FIELDS = {
    "preparation_enabled", "probe_enabled", "attempts", "successful_samples",
    "first_attempt_monotonic_seconds", "first_successful_sample_monotonic_seconds",
}


class HighPreparationError(RuntimeError):
    pass


def _validate_cache_inspection_fields(plan: dict[str, Any]) -> None:
    expected_keys = {"state", "reason", "checked_bytes"}
    for key in ("initial_inspection", "final_inspection"):
        if key not in plan:
            continue
        inspection = plan[key]
        if not isinstance(inspection, dict) or set(inspection) != expected_keys:
            raise HighPreparationError("Cache inspection diagnostic is malformed.")
        if type(inspection["state"]) is not str or inspection["state"] not in CACHE_INSPECTION_STATES \
            or type(inspection["reason"]) is not str or inspection["reason"] not in CACHE_INSPECTION_REASONS:
            raise HighPreparationError("Cache inspection diagnostic state or reason is unknown.")
        checked_bytes = inspection["checked_bytes"]
        if type(checked_bytes) is not int or not 0 <= checked_bytes <= (2**64 - 1):
            raise HighPreparationError("Cache inspection checked-byte count is outside its unsigned bound.")


def _load_module(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise HighPreparationError(f"Could not load the {name} helper.")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def default_artifact_root(root: Path = ROOT) -> Path:
    return root / "build" / "MediaHighPreparationE2E" / "artifacts"


def resolve_artifact_root(value: str | None, *, root: Path = ROOT) -> Path:
    if value is None:
        return default_artifact_root(root)
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise HighPreparationError("--artifact-dir must be an absolute path.")
    return path


def _ensure_owned_directory(path: Path) -> Path:
    if not path.is_absolute():
        raise HighPreparationError("Artifact root must be an absolute path.")
    if ".." in path.parts:
        raise HighPreparationError("Artifact root must not contain parent traversal.")
    current = Path(path.anchor)
    for component in path.parts[1:]:
        current = current / component
        try:
            info = current.lstat()
        except FileNotFoundError:
            try:
                current.mkdir(mode=0o700)
            except FileExistsError:
                pass
            try:
                info = current.lstat()
            except OSError as error:
                raise HighPreparationError("Artifact root could not be created safely.") from error
        except OSError as error:
            raise HighPreparationError("Artifact root could not be inspected safely.") from error
        if current.is_symlink() or not current.is_dir():
            raise HighPreparationError("Artifact root path contains a symlink or non-directory.")
        if current == path and info.st_uid != os.getuid():
            raise HighPreparationError("Artifact root is not owned by the current user.")
    return path


def _private_run_directory(artifact_root: Path | None = None) -> Path:
    root = _ensure_owned_directory((artifact_root or default_artifact_root()).expanduser())
    runs = root / "runs"
    try:
        runs.mkdir(mode=0o700)
    except FileExistsError:
        info = runs.lstat()
        if runs.is_symlink() or not runs.is_dir() or info.st_uid != os.getuid():
            raise HighPreparationError("Artifact run directory is not owned and regular.")
    path = runs / uuid.uuid4().hex
    path.mkdir(mode=0o700)
    return path


def artifact_usage(directory: Path) -> tuple[int, int]:
    total = 0
    entries = 0
    for current, dirs, files in os.walk(directory, followlinks=False):
        base = Path(current)
        entries += len(dirs) + len(files)
        if entries > MAX_ARTIFACT_ENTRIES:
            raise HighPreparationError("Artifact tree exceeded its entry-count bound.")
        for name in dirs + files:
            item = base / name
            if item.is_symlink():
                raise HighPreparationError("Artifact tree contains a symlink.")
        for name in files:
            item = base / name
            if not item.is_file():
                raise HighPreparationError("Artifact tree contains a non-regular file.")
            total += item.stat().st_size
            if total > ARTIFACT_BYTES:
                raise HighPreparationError("Artifact tree exceeded its 32 MiB bound.")
    return total, entries


def _clean_environment() -> dict[str, str]:
    allowed = (
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ",
        "TERM", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "SWIFT_EXEC", "CARGO_HOME",
        "RUSTUP_HOME", "RUSTUP_TOOLCHAIN", "CARGO_TARGET_DIR", "CARGO_BUILD_BUILD_DIR",
    )
    result = {key: os.environ[key] for key in allowed if key in os.environ}
    result.setdefault("PATH", os.defpath)
    return result


def _run_bounded(
    argv: list[str], *, log_path: Path, env: dict[str, str], timeout_seconds: float,
    max_output_bytes: int,
) -> tuple[int, str]:
    ui = _load_module("media_high_preparation_ui", ROOT / "scripts" / "ui-e2e.py")
    artifact_dir = log_path.parent.parent
    used_bytes, _ = artifact_usage(artifact_dir)
    remaining = ARTIFACT_BYTES - OUTPUT_RESERVE_BYTES - used_bytes
    if remaining <= 0:
        raise HighPreparationError("No artifact budget remains for bounded command output.")
    result = ui.run_process(
        argv,
        log_path=log_path,
        timeout_seconds=max(0.1, timeout_seconds),
        max_output_bytes=min(max_output_bytes, remaining),
        env=env,
        cwd=ROOT,
    )
    if result.timed_out:
        raise HighPreparationError(f"Bounded command timed out: {log_path.name}")
    if result.output_limited:
        raise HighPreparationError(f"Bounded command exceeded its output cap: {log_path.name}")
    return int(result.returncode), log_path.read_text(encoding="utf-8", errors="replace")


def _verify_native_tools(env: dict[str, str]) -> None:
    if sys.platform != "darwin":
        raise HighPreparationError("Native AVPlayer comparison is available only on macOS.")
    missing = [name for name in ("ffmpeg", "ffprobe", "osascript") if shutil.which(name, path=env["PATH"]) is None]
    if missing:
        raise HighPreparationError("Required local native media tools are unavailable: " + ", ".join(missing))


def _listed_test_names(output: str) -> list[str]:
    suffix = ": test"
    return [line[:-len(suffix)] for line in output.splitlines() if line.endswith(suffix)]


def _verify_test_filter(test_binary: Path, *, logs: Path, env: dict[str, str], deadline: float) -> None:
    code, output = _run_bounded(
        [str(test_binary), TEST_NAME, "--exact", "--ignored", "--list"],
        log_path=logs / "high-preparation-test-list.log",
        env=env,
        timeout_seconds=min(60, deadline - time.monotonic()),
        max_output_bytes=64 * 1024,
    )
    listed = _listed_test_names(output)
    if code != 0 or listed != [TEST_NAME]:
        raise HighPreparationError("Stable test binary does not contain exactly the ignored opt-in test.")


def _verify_legacy_native_test_filter(
    test_binary: Path, *, network: Any, logs: Path, env: dict[str, str], deadline: float,
) -> None:
    code, output = _run_bounded(
        [
            str(test_binary), "media_acceptance_tests::", "--ignored", "--list",
            "--skip", network.EXTENDED_DIAGNOSTIC_TEST,
        ],
        log_path=logs / "legacy-native-test-list.log",
        env=env,
        timeout_seconds=min(60, deadline - time.monotonic()),
        max_output_bytes=64 * 1024,
    )
    listed = _listed_test_names(output)
    expected = set(network.EXPECTED_TESTS)
    if code != 0 or len(listed) != len(expected) or set(listed) != expected:
        raise HighPreparationError("Legacy ignored-test filter must contain exactly its three existing native cases.")


def _verify_probe_self_test(probe_binary: Path, *, logs: Path, env: dict[str, str], deadline: float) -> None:
    code, output = _run_bounded(
        [str(probe_binary), "--self-test"],
        log_path=logs / "probe-self-test.log",
        env=env,
        timeout_seconds=min(60, deadline - time.monotonic()),
        max_output_bytes=64 * 1024,
    )
    try:
        value = json.loads(output)
    except json.JSONDecodeError as error:
        raise HighPreparationError("Probe self-test did not return JSON.") from error
    required_cases = {
        "high_preparation_mode_requires_bound_reader_and_fixed_phase_limits",
        PROBE_SELF_TEST_CASE,
        PRIVATE_CONTROL_PUBLISH_CASE,
    }
    if code != 0 or value.get("status") != "complete" or not required_cases.issubset(value.get("cases", [])):
        raise HighPreparationError("Probe self-test did not validate the required continuous-only control contracts.")


def _load_network_runner() -> Any:
    return _load_module("media_high_preparation_network_runner", ROOT / "scripts" / "media-network-e2e.py")


def _build_and_run_locked(
    *, config_file: Path | None, logs: Path, artifact_dir: Path, reports: Path,
    env: dict[str, str], started: float, total_deadline: float,
    origin_recovery_probe: bool = False,
) -> tuple[Path, Path, dict[str, str], float]:
    local_build = _load_module("media_high_preparation_local_build", ROOT / "scripts" / "local_build.py")
    network = _load_network_runner()
    config = local_build.load_config(config_file)
    compile_deadline = min(started + COMPILE_BUDGET_SECONDS, total_deadline - RUNTIME_BUDGET_SECONDS - FINALIZE_BUDGET_SECONDS)
    output_reserve_bytes = PROBE_OUTPUT_RESERVE_BYTES if origin_recovery_probe else OUTPUT_RESERVE_BYTES
    build_started = time.monotonic()
    invocation = 0
    original_run = local_build.RUN

    def bounded_build_run(argv: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal invocation
        invocation += 1
        timeout_seconds = compile_deadline - time.monotonic()
        if timeout_seconds <= 0:
            raise local_build.BuildError("high-preparation build exceeded its 25-minute compile budget")
        available = ARTIFACT_BYTES - output_reserve_bytes - network._artifact_size(artifact_dir)
        limit = min(COMMAND_LOG_BYTES, available)
        if limit <= 0:
            raise local_build.BuildError("high-preparation artifact budget is exhausted")
        log_path = logs / f"signed-build-{invocation}.log"
        command_env = kwargs.get("env", env)
        command_env = network.clean_environment(command_env) if isinstance(command_env, dict) else env
        command_cwd = kwargs.get("cwd", ROOT)
        result = network.ui.run_process(
            list(argv), log_path=log_path, timeout_seconds=timeout_seconds,
            max_output_bytes=limit, env=command_env, cwd=Path(command_cwd),
        )
        if result.timed_out:
            raise local_build.BuildError(f"signed build exceeded its shared deadline; log: {log_path.name}")
        if result.output_limited:
            raise local_build.BuildError(f"signed build exceeded its output cap; log: {log_path.name}")
        output = log_path.read_text(encoding="utf-8", errors="replace")
        if result.returncode != 0 and kwargs.get("check", True):
            raise local_build.BuildError(f"signed build exited {result.returncode}; log: {log_path.name}")
        return subprocess.CompletedProcess(list(argv), result.returncode, output, "")

    try:
        local_build.RUN = bounded_build_run
        with local_build.prepared_targets({"probe", "media-tests"}, config_file=config_file) as receipt:
            compile_seconds = time.monotonic() - build_started
            if compile_seconds > COMPILE_BUDGET_SECONDS:
                raise HighPreparationError("Pinned product preparation exceeded its 25-minute compile budget.")
            probe, test_binary, identities = _products_from_receipt(local_build, receipt, config)
            _verify_legacy_native_test_filter(
                test_binary, network=network, logs=logs, env=env, deadline=total_deadline,
            )
            _verify_test_filter(test_binary, logs=logs, env=env, deadline=total_deadline)
            _verify_probe_self_test(probe, logs=logs, env=env, deadline=total_deadline)
            mute_and_verify_system_audio(logs=logs, env=env, deadline=total_deadline)
            test_env = dict(env)
            test_env["LAN_MEDIA_ACCEPTANCE_PROBE_BINARY"] = str(probe)
            test_env["LAN_MEDIA_HIGH_PREPARATION_ARTIFACTS"] = str(reports)
            test_env["LAN_MEDIA_HIGH_PREPARATION_SYSTEM_MUTED"] = "verified"
            if origin_recovery_probe:
                test_env["LAN_MEDIA_HIGH_PREPARATION_MODE"] = "origin_recovery_probe"
            argv = [
                str(test_binary), TEST_NAME, "--exact", "--ignored", "--nocapture",
                "--test-threads=1", "--color=never",
            ]
            runtime_deadline = min(total_deadline - FINALIZE_BUDGET_SECONDS, time.monotonic() + RUNTIME_BUDGET_SECONDS)
            log_path = logs / "native-comparison.log"
            previous_artifact_limit = network.ARTIFACT_BYTES
            previous_artifact_size = network._artifact_size

            def bounded_artifact_size(directory: Path, *, limit: int = ARTIFACT_BYTES) -> int:
                try:
                    size, _ = artifact_usage(directory)
                except HighPreparationError as error:
                    raise network.MediaNetworkError(str(error)) from error
                if size > limit:
                    raise network.MediaNetworkError("Retained artifact output exceeded its byte bound.")
                return size

            network._artifact_size = bounded_artifact_size
            network.ARTIFACT_BYTES = min(previous_artifact_limit, ARTIFACT_BYTES - output_reserve_bytes)
            try:
                try:
                    code = network._run_command(
                        argv, log_path=log_path, env=test_env,
                        timeout=runtime_deadline - time.monotonic(), artifact_dir=artifact_dir,
                        cargo_artifact_monitor=True,
                    ).returncode
                except network.MediaNetworkError as error:
                    raise HighPreparationError(
                        "Opt-in native comparison command failed; see bounded native-comparison.log."
                    ) from error
            finally:
                network.ARTIFACT_BYTES = previous_artifact_limit
                network._artifact_size = previous_artifact_size
            if code != 0:
                raise HighPreparationError("Opt-in native comparison test failed; see retained bounded log.")
            return probe, test_binary, identities, compile_seconds
    except local_build.BuildError as error:
        raise HighPreparationError("Pinned stable build or signing verification failed.") from error
    finally:
        local_build.RUN = original_run


def _products_from_receipt(
    local_build: Any, receipt: dict[str, Any], config: dict[str, Any],
) -> tuple[Path, Path, dict[str, str]]:
    root = config["durable_root"]
    products: dict[str, Path] = {}
    identities: dict[str, str] = {}
    for target in ("probe", "media-tests"):
        item = receipt.get("products", {}).get(target)
        if not isinstance(item, dict):
            raise HighPreparationError("Pinned build receipt omitted a required stable product.")
        path = Path(str(item.get("path", "")))
        expected = root / local_build.PRODUCTS[target]
        if path != expected or path.is_symlink() or not path.is_file():
            raise HighPreparationError("Pinned build returned a non-stable executable path.")
        details = local_build.verify_product(target, path, config, item)
        if any(details.get(key) != item.get(key) for key in (
            "identifier", "team_id", "certificate_sha1", "designated_requirement", "cdhash",
        )):
            raise HighPreparationError("Pinned executable signature did not match its receipt.")
        products[target] = path
        identities[target] = str(item["cdhash"])
    return products["probe"], products["media-tests"], identities


def mute_and_verify_system_audio(*, logs: Path, env: dict[str, str], deadline: float) -> None:
    for name, expression, expected in (
        ("system-mute-set.log", "set volume output muted true", None),
        ("system-mute-verify.log", "output muted of (get volume settings)", "true"),
    ):
        code, output = _run_bounded(
            ["osascript", "-e", expression],
            log_path=logs / name,
            env=env,
            timeout_seconds=min(10, deadline - time.monotonic()),
            max_output_bytes=4_096,
        )
        if code != 0 or (expected is not None and output.strip().lower() != expected):
            raise HighPreparationError("System audio mute could not be set and verified.")


def _read_arm_report(path: Path, *, origin_recovery_probe: bool = False) -> dict[str, Any]:
    report_limit = PROBE_REPORT_BYTES if origin_recovery_probe else REPORT_BYTES
    try:
        with path.open("rb") as stream:
            raw = stream.read(report_limit + 1)
    except OSError as error:
        raise HighPreparationError(f"Missing bounded arm report: {path.name}") from error
    if len(raw) > report_limit:
        raise HighPreparationError(f"Arm report exceeded {report_limit} bytes: {path.name}")
    try:
        value = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise HighPreparationError(f"Arm report was not valid JSON: {path.name}") from error
    validate_arm_report(value, expected_arm=path.stem, origin_recovery_probe=origin_recovery_probe)
    return value


def _validate_probe_toggle(value: Any, *, expected_arm: str) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) != PROBE_TOGGLE_FIELDS:
        raise HighPreparationError("Origin-recovery probe toggle report is malformed.")
    if value.get("preparation_enabled") is not True or value.get("probe_enabled") is not (expected_arm == "on"):
        raise HighPreparationError("Origin-recovery probe toggle identity is invalid.")
    for key in ("attempts", "successful_samples"):
        count = value.get(key)
        if type(count) is not int or not 0 <= count <= (2**64 - 1):
            raise HighPreparationError("Origin-recovery probe counters are outside their unsigned bounds.")
    if value["successful_samples"] > value["attempts"]:
        raise HighPreparationError("Origin-recovery verified samples exceed attempts.")
    attempt_time = value.get("first_attempt_monotonic_seconds")
    success_time = value.get("first_successful_sample_monotonic_seconds")
    for timestamp in (attempt_time, success_time):
        if timestamp is not None and not _finite_number(timestamp, positive=True):
            raise HighPreparationError("Origin-recovery probe clock is invalid.")
    if (value["attempts"] == 0 and attempt_time is not None) \
        or (value["successful_samples"] == 0 and success_time is not None):
        raise HighPreparationError("Origin-recovery counters and first-event clocks disagree.")
    if attempt_time is not None and success_time is not None and success_time < attempt_time:
        raise HighPreparationError("Origin-recovery probe clocks are out of order.")
    if expected_arm == "off" and (value["attempts"] != 0 or value["successful_samples"] != 0):
        raise HighPreparationError("OFF must not attempt or verify origin-recovery samples.")
    return value


def validate_arm_report(value: Any, *, expected_arm: str, origin_recovery_probe: bool = False) -> None:
    if not isinstance(value, dict) or value.get("schema_version") != 1:
        raise HighPreparationError("Arm report schema is invalid.")
    if expected_arm not in ARM_REPORTS or value.get("arm") != expected_arm:
        raise HighPreparationError("Arm report identity is invalid.")
    if value.get("transport_boundary") != TRANSPORT_BOUNDARY:
        raise HighPreparationError("Arm report used an unapproved transport boundary.")
    if value.get("status") not in ("complete", "inconclusive") or type(value.get("eligible")) is not bool:
        raise HighPreparationError("Arm report status is invalid.")
    if expected_arm == "off" and value.get("status") != "complete":
        raise HighPreparationError("OFF must complete its full automatic native phase.")
    if expected_arm == "on" and not origin_recovery_probe \
        and value["eligible"] != (value.get("status") == "complete"):
        raise HighPreparationError("ON eligibility and explicit inconclusive status disagree.")
    if value.get("fixture_is_fresh") is not True or value.get("cache_is_fresh") is not True:
        raise HighPreparationError("Each arm must use an independent fresh fixture and cache.")
    fixture_generation_timeout = value.get("fixture_generation_timeout_seconds")
    if type(fixture_generation_timeout) is not int or fixture_generation_timeout != FIXTURE_GENERATION_TIMEOUT_SECONDS:
        raise HighPreparationError("Arm report fixture-generation timeout differs from the approved opt-in limit.")
    reader = value.get("reader")
    if not isinstance(reader, dict) or not isinstance(reader.get("id"), str):
        raise HighPreparationError("Arm report is missing its native reader binding.")
    if not _is_uuid4(reader["id"]) or not all(isinstance(reader.get(key), str) and reader[key] for key in ("context_id", "session_id")):
        raise HighPreparationError("Arm report context/reader binding is invalid.")
    if type(reader.get("session_generation")) is not int or reader["session_generation"] <= 0:
        raise HighPreparationError("Arm report session generation is invalid.")
    native = value.get("native")
    if not isinstance(native, dict) or native.get("mode") != "continuous_native_control_v1":
        raise HighPreparationError("Arm report did not use the continuous-only native mode.")
    if (native.get("requested_duration_seconds"), native.get("deadline_seconds")) != (600, 720):
        raise HighPreparationError("Arm report phase bounds differ from the approved profile.")
    if native.get("phase_completed") is not True:
        raise HighPreparationError("Native automatic phase did not run to its bounded completion.")
    if type(native.get("challenge_sample_count")) is not int or not 0 <= native["challenge_sample_count"] <= 1024:
        raise HighPreparationError("Native challenge sampling exceeded its response bound.")
    if native.get("challenge_samples_truncated") is not False:
        raise HighPreparationError("Native challenge response records were truncated.")
    if native.get("muted_verified") is not True or native.get("automatic_waiting_enabled") is not True:
        raise HighPreparationError("Arm report did not verify mute and default automatic buffering.")
    if native.get("system_audio_mute_verified") is not True:
        raise HighPreparationError("Arm report did not bind playback to verified system mute.")
    if origin_recovery_probe:
        toggle = _validate_probe_toggle(value.get("probe_toggle"), expected_arm=expected_arm)
        if expected_arm == "on" and (value["eligible"] and toggle["successful_samples"] > 0) \
            != (value.get("status") == "complete"):
            raise HighPreparationError("ON probe-profile eligibility, samples, and status disagree.")
    elif "probe_toggle" in value:
        raise HighPreparationError("Origin-recovery probe evidence is outside its explicit profile.")
    if any(native.get(key) != expected for key, expected in (
        ("seek_count", 0), ("rate_change_count", 0), ("item_replacement_count", 0), ("buffer_cap_set", False),
    )):
        raise HighPreparationError("Measured playback modified a prohibited native control.")
    decoded = native.get("high_low_high_decoded")
    decode_censored = native.get("decode_censored")
    if type(decoded) is not bool or type(decode_censored) is not bool \
        or decode_censored != (not decoded and value["eligible"] is True):
        raise HighPreparationError("Decode censoring is permitted only with otherwise eligible preparation.")
    plans = value.get("plans")
    plan_limit = PROBE_PLAN_RECORDS if origin_recovery_probe else MAX_SERIALIZED_PLAN_RECORDS
    if not isinstance(plans, list) or len(plans) > plan_limit:
        raise HighPreparationError("Plan evidence is missing or exceeds its record bound.")
    for plan in plans:
        if not isinstance(plan, dict) or not isinstance(plan.get("selected_spans"), list) or len(plan["selected_spans"]) > MAX_SELECTED_SPANS:
            raise HighPreparationError("Plan evidence is malformed or exceeds its span bound.")
        _validate_cache_inspection_fields(plan)
        if "downloaded_bytes" in plan or "origin_attempts" in plan:
            raise HighPreparationError("Logical plan observations were mislabeled as transfer evidence.")
    plan_retention = value.get("plan_history_retention")
    if not isinstance(plan_retention, dict) or any(
        type(plan_retention.get(key)) is not int
        for key in (
            "observed_matching_candidates", "internally_retained_records", "internal_record_limit",
            "serialized_plan_records", "serialization_record_limit", "producer_history_limit",
        )
    ) or type(plan_retention.get("truncated")) is not bool:
        raise HighPreparationError("Plan history retention metadata is missing or malformed.")
    if plan_retention["observed_matching_candidates"] < plan_retention["internally_retained_records"] \
        or plan_retention["internally_retained_records"] > plan_retention["internal_record_limit"] \
        or plan_retention["internal_record_limit"] != (PROBE_PLAN_RECORDS if origin_recovery_probe else MAX_PLAN_RECORDS) \
        or plan_retention["serialized_plan_records"] != len(plans) \
        or plan_retention["serialization_record_limit"] != plan_limit \
        or plan_retention["producer_history_limit"] != (PROBE_PLAN_RECORDS if origin_recovery_probe else MAX_PLAN_RECORDS):
        raise HighPreparationError("Plan history retention counts do not match retained evidence.")
    if origin_recovery_probe and (
        plan_retention["observed_matching_candidates"] != plan_retention["internally_retained_records"]
        or plan_retention["internally_retained_records"] != len(plans)
        or plan_retention["truncated"]
    ):
        raise HighPreparationError("Full probe plan history is incomplete or truncated.")
    if value["eligible"] and plan_retention["truncated"]:
        raise HighPreparationError("Truncated matching plan history cannot establish eligibility.")
    for key in ("origin_range_transfers", "player_range_transfers"):
        events = value.get(key)
        if not isinstance(events, list) or len(events) > MAX_SELECTED_SPANS:
            raise HighPreparationError(f"Arm report {key} is missing or exceeds its record bound.")
    full_ranges = value.get("full_range_observations")
    if origin_recovery_probe:
        if not isinstance(full_ranges, dict) or set(full_ranges) != {"origin", "player"}:
            raise HighPreparationError("Full probe range observations are missing or malformed.")
        for name in ("origin", "player"):
            observations = full_ranges[name]
            if not isinstance(observations, list) or len(observations) > PROBE_CAUSAL_EVENT_RING_LIMIT:
                raise HighPreparationError(f"Full {name} range observations exceed their retention bound.")
            for event in observations:
                if not _valid_raw_range_observation(event):
                    raise HighPreparationError(f"Full {name} range observation is malformed.")
    elif "full_range_observations" in value:
        raise HighPreparationError("Full range observations are outside their explicit profile.")
    transfer_retention = value.get("transfer_event_retention")
    if not isinstance(transfer_retention, dict):
        raise HighPreparationError("Transfer event retention metadata is missing.")
    for name, events in (("origin", value["origin_range_transfers"]), ("player", value["player_range_transfers"])):
        fields = (
            f"{name}_recovery_range_events_observed",
            f"{name}_witnesses_retained",
            f"{name}_ring_limit",
        )
        if any(type(transfer_retention.get(field)) is not int for field in fields) \
            or type(transfer_retention.get(f"{name}_ring_truncated")) is not bool:
            raise HighPreparationError(f"{name.title()} transfer retention metadata is malformed.")
        ring_limit = PROBE_CAUSAL_EVENT_RING_LIMIT if origin_recovery_probe else CAUSAL_EVENT_RING_LIMIT
        if transfer_retention[fields[0]] < transfer_retention[fields[1]] \
            or transfer_retention[fields[1]] != len(events) \
            or transfer_retention[fields[2]] != ring_limit:
            raise HighPreparationError(f"{name.title()} transfer retention counts do not match bounded witnesses.")
        if origin_recovery_probe:
            observations = full_ranges[name]
            if transfer_retention[fields[0]] != len(observations) \
                or transfer_retention[f"{name}_ring_truncated"] \
                or any(not _selected_event_matches_raw_observation(event, observations, value) for event in events):
                raise HighPreparationError(f"Full {name} range history is incomplete or truncated.")
    first_body = value.get("first_recovery_high_completed_source_body")
    if first_body is not None:
        if not isinstance(first_body, dict):
            raise HighPreparationError("First recovery high source-body evidence is malformed.")
        start, end, observed = (
            first_body.get("range_start"),
            first_body.get("range_end_exclusive"),
            first_body.get("bytes_observed"),
        )
        started = first_body.get("request_started_monotonic_seconds")
        completed = first_body.get("completed_monotonic_seconds")
        if first_body.get("status_code") != 206 or first_body.get("body_complete") is not True \
            or not all(type(number) is int for number in (start, end, observed)) \
            or end <= start or observed != end - start \
            or type(started) not in (int, float) or type(completed) not in (int, float) \
            or not math.isfinite(started) or not math.isfinite(completed) or completed < started:
            raise HighPreparationError("First recovery high body was not proven complete at its exact range length.")
    first_decoded = value.get("first_recovery_high_decoded_monotonic_seconds")
    if first_decoded is not None and (
        type(first_decoded) not in (int, float) or not math.isfinite(first_decoded) or first_decoded <= 0
    ):
        raise HighPreparationError("First recovery high decode timestamp is invalid.")
    logical = value.get("logical_range_counts")
    if not isinstance(logical, dict) or any(
        type(logical.get(key)) is not int or logical[key] < 0
        for key in ("requested_resource_ranges", "readable_resource_ranges", "deferred_resource_ranges")
    ):
        raise HighPreparationError("Arm report omitted the named logical resource-range counters.")
    if "downloaded_bytes" in logical or "origin_attempts" in logical:
        raise HighPreparationError("Logical coordinator counters were mislabeled as transfer evidence.")
    coordinator = value.get("coordinator_diagnostics")
    if "coordinator_diagnostics" in value or origin_recovery_probe:
        expected_coordinator_keys = {
            "admitted_plans", "completed_plans", "deferred_plans", "requested_resource_ranges",
            "readable_resource_ranges", "deferred_resource_ranges", "recent_plans",
            "projected_history_truncated", "source_history_completeness",
        }
        if not isinstance(coordinator, dict) or set(coordinator) != expected_coordinator_keys:
            raise HighPreparationError("Coordinator diagnostics are malformed or contain unexpected fields.")
        for key in (
            "admitted_plans", "completed_plans", "deferred_plans", "requested_resource_ranges",
            "readable_resource_ranges", "deferred_resource_ranges",
        ):
            if type(coordinator.get(key)) is not int or not 0 <= coordinator[key] <= (2**64 - 1):
                raise HighPreparationError("Coordinator diagnostic counters are outside their unsigned bounds.")
        recent = coordinator.get("recent_plans")
        coordinator_plan_limit = PROBE_PLAN_RECORDS if origin_recovery_probe else MAX_COORDINATOR_DIAGNOSTIC_PLANS
        if not isinstance(recent, list) or len(recent) > coordinator_plan_limit:
            raise HighPreparationError("Coordinator plan summaries exceed their retention bound.")
        required_plan_keys = {
            "plan_id", "outcome", "defer_reason", "window_start_seconds", "window_end_seconds",
            "requested_resource_ranges", "readable_resource_ranges", "deferred_resource_ranges",
            "selected_span_count",
        }
        optional_plan_keys = {"initial_inspection", "final_inspection"}
        for plan in recent:
            if not isinstance(plan, dict) or not required_plan_keys.issubset(plan) \
                or set(plan) - required_plan_keys - optional_plan_keys:
                raise HighPreparationError("Coordinator plan summary is malformed or contains unexpected fields.")
            _validate_cache_inspection_fields(plan)
            if type(plan.get("plan_id")) is not int or not 0 <= plan["plan_id"] <= (2**64 - 1):
                raise HighPreparationError("Coordinator plan identifier is outside its unsigned bound.")
            if type(plan.get("outcome")) is not str or plan["outcome"] not in COORDINATOR_PLAN_OUTCOMES:
                raise HighPreparationError("Coordinator plan outcome is unknown.")
            if plan.get("defer_reason") is not None and (
                type(plan["defer_reason"]) is not str
                or plan["defer_reason"] not in COORDINATOR_DEFER_REASONS
            ):
                raise HighPreparationError("Coordinator plan defer reason is unknown.")
            for key in ("window_start_seconds", "window_end_seconds"):
                number = plan.get(key)
                if number is not None and (
                    type(number) not in (int, float)
                    or (type(number) is int and abs(number) > 2**53)
                    or (type(number) is float and not math.isfinite(number))
                ):
                    raise HighPreparationError("Coordinator plan window is not finite numeric data.")
            for key in (
                "requested_resource_ranges", "readable_resource_ranges", "deferred_resource_ranges",
            ):
                if type(plan.get(key)) is not int or not 0 <= plan[key] <= (2**32 - 1):
                    raise HighPreparationError("Coordinator plan range count is outside its unsigned bound.")
            if type(plan.get("selected_span_count")) is not int or not 0 <= plan["selected_span_count"] <= 1024:
                raise HighPreparationError("Coordinator selected-span count exceeds its bound.")
        if origin_recovery_probe:
            if coordinator.get("projected_history_truncated") is not False \
                or coordinator.get("source_history_completeness") != "complete":
                raise HighPreparationError("Full coordinator history is incomplete or truncated.")
        elif type(coordinator.get("projected_history_truncated")) is not bool \
            or coordinator.get("source_history_completeness") != "unknown":
            raise HighPreparationError("Coordinator history completeness metadata is invalid.")
    attribution = value.get("attribution")
    if not isinstance(attribution, dict) or attribution.get("exclusive_attribution") != "not_proven":
        raise HighPreparationError("Arm report must preserve the exclusive-attribution limitation.")
    if attribution.get("causal_faster_selection_claim") is not False:
        raise HighPreparationError("Arm report must not claim causal faster selection.")
    if value["eligible"]:
        evidence = value.get("recovery_preparation")
        if not isinstance(evidence, dict) or evidence.get("completed") is not True \
            or evidence.get("initial_window_readable") is not False or evidence.get("window_readable") is not True:
            raise HighPreparationError("Eligible ON evidence requires an initially incomplete, finally readable window.")
        if evidence.get("initial_missing_to_final_readable") is not True:
            raise HighPreparationError("Eligible ON evidence requires measured missing-to-readable byte coverage.")
        if evidence.get("newly_readable_semantics") != NEWLY_READABLE_SEMANTICS:
            raise HighPreparationError("Eligible ON evidence omitted the approved one-byte lower-bound semantics.")
        lower_bound = evidence.get("newly_readable_bytes_lower_bound")
        if type(lower_bound) is not int or lower_bound <= 0:
            raise HighPreparationError("Eligible ON evidence requires a positive exact-range lower bound.")
        if evidence.get("completed_origin_range_overlaps") is not True:
            raise HighPreparationError("Eligible ON evidence requires completed real origin range activity.")
        if evidence.get("player_range_overlap_status") != "yes":
            raise HighPreparationError("Eligible ON evidence requires a matching player range overlap.")
        spans = evidence.get("selected_spans")
        if not isinstance(spans, list) or not spans:
            raise HighPreparationError("Eligible ON evidence must include the selected byte spans.")
        if not {"Video", "Audio"}.issubset({span.get("kind") for span in spans if isinstance(span, dict)}):
            raise HighPreparationError("Eligible ON evidence must retain selected video and audio ranges.")
        plan_id = evidence.get("plan_id")
        matching_plans = [plan for plan in plans if plan.get("plan_id") == plan_id]
        if not any(
            plan.get("outcome") == "Completed"
            and plan.get("initial_window_readable") is False
            and plan.get("window_readable") is True
            and plan.get("context_id") == reader["context_id"]
            and plan.get("reader_id") == reader["id"]
            and plan.get("session_id") == reader["session_id"]
            and plan.get("session_generation") == reader["session_generation"]
            for plan in matching_plans
        ):
            raise HighPreparationError("Eligible ON evidence must retain its completed coordinator plan.")
        if not any(plan.get("selected_spans") == spans for plan in matching_plans):
            raise HighPreparationError("Selected recovery spans do not match the retained coordinator plan.")
        lower_bound_sum = 0
        for span in spans:
            if not isinstance(span, dict):
                raise HighPreparationError("Selected span evidence is malformed.")
            start = span.get("byte_range_start")
            end = span.get("byte_range_end_exclusive")
            added = span.get("newly_readable_bytes_lower_bound")
            before_state = span.get("before_read_state")
            if not all(type(number) is int for number in (start, end, added)) or end <= start:
                raise HighPreparationError("Selected SIDX byte range is invalid.")
            if before_state not in ("missing", "readable", "unknown") \
                or span.get("after_read_state") != "readable" or span.get("readable") is not True:
                raise HighPreparationError("Eligible ON evidence did not prove every selected A/V range readable.")
            expected_lower_bound = 1 if before_state == "missing" else 0
            if added != expected_lower_bound:
                raise HighPreparationError("Unknown or already-readable cache state was recast as a missing-byte delta.")
            lower_bound_sum += added
            if not _span_matches_reader_window(span, reader, evidence):
                raise HighPreparationError("Selected span identity does not match its context, generation, variant, or window.")
        if lower_bound_sum != lower_bound:
            raise HighPreparationError("Recovery lower bound did not match exact selected-range transitions.")
        origin_events = value["origin_range_transfers"]
        if not any(
            _completed_origin_overlap(event, spans, reader, evidence)
            for event in origin_events if isinstance(event, dict)
        ):
            raise HighPreparationError("Eligible ON evidence lacks a completed origin body overlapping selected bytes.")
        player_events = value["player_range_transfers"]
        if not any(
            _player_ingress_overlap(event, spans, reader, evidence)
            for event in player_events if isinstance(event, dict)
        ):
            raise HighPreparationError("Eligible ON evidence lacks matching reader-bound player ingress overlap.")


def _is_uuid4(value: str) -> bool:
    try:
        parsed = uuid.UUID(value)
    except (ValueError, AttributeError):
        return False
    return str(parsed) == value and parsed.version == 4


def _valid_raw_range_observation(event: Any) -> bool:
    expected = {
        "resource_id", "kind", "range_start", "range_end_exclusive", "status_code", "body_complete",
        "bytes_observed", "request_started_monotonic_seconds", "completed_monotonic_seconds",
    }
    if not isinstance(event, dict) or set(event) != expected:
        return False
    if type(event.get("resource_id")) is not str or not event["resource_id"] \
        or event.get("kind") not in ("Video", "Audio"):
        return False
    start, end = event.get("range_start"), event.get("range_end_exclusive")
    status = event.get("status_code")
    if not all(type(number) is int and 0 <= number <= (2**64 - 1) for number in (start, end)) \
        or end <= start or type(status) is not int or not 0 <= status <= (2**16 - 1):
        return False
    if event.get("body_complete") is not None and type(event["body_complete"]) is not bool:
        return False
    observed = event.get("bytes_observed")
    if observed is not None and (type(observed) is not int or not 0 <= observed <= (2**64 - 1)):
        return False
    started, completed = event.get("request_started_monotonic_seconds"), event.get("completed_monotonic_seconds")
    if not _finite_number(started, positive=True) \
        or (completed is not None and not _finite_number(completed, positive=True)):
        return False
    return completed is None or completed >= started


def _selected_event_matches_raw_observation(
    event: dict[str, Any], observations: list[Any], report: dict[str, Any],
) -> bool:
    if not isinstance(event, dict):
        return False
    for plan in report["plans"]:
        for span in plan["selected_spans"]:
            if not isinstance(span, dict):
                continue
            if span.get("resource_id") != event.get("resource_id") or not _ranges_overlap(event, span):
                continue
            projected = {
                "resource_id": event["resource_id"],
                "kind": span["kind"],
                "range_start": event["range_start"],
                "range_end_exclusive": event["range_end_exclusive"],
                "status_code": event["status_code"],
                "body_complete": event["body_complete"],
                "bytes_observed": event["bytes_observed"],
                "request_started_monotonic_seconds": event["request_started_monotonic_seconds"],
                "completed_monotonic_seconds": event["completed_monotonic_seconds"],
            }
            if projected in observations:
                return True
    return False


def _ranges_overlap(left: dict[str, Any], right: dict[str, Any]) -> bool:
    try:
        left_start, left_end = left["range_start"], left["range_end_exclusive"]
        right_start, right_end = right["byte_range_start"], right["byte_range_end_exclusive"]
    except (KeyError, TypeError):
        return False
    return all(type(value) is int for value in (left_start, left_end, right_start, right_end)) \
        and left_start < right_end and right_start < left_end


def _span_matches_reader_window(
    span: dict[str, Any], reader: dict[str, Any], evidence: dict[str, Any],
) -> bool:
    return (
        span.get("context_id") == reader.get("context_id")
        and span.get("session_id") == reader.get("session_id")
        and span.get("session_generation") == reader.get("session_generation")
        and span.get("kind") in ("Video", "Audio")
        and isinstance(span.get("variant_id"), str) and bool(span["variant_id"])
        and isinstance(span.get("resource_id"), str) and bool(span["resource_id"])
        and span.get("logical_window_start_seconds") == evidence.get("window_start_seconds")
        and span.get("logical_window_end_seconds") == evidence.get("window_end_seconds")
    )


def _event_matches_span(
    event: dict[str, Any], span: dict[str, Any], reader: dict[str, Any], evidence: dict[str, Any],
) -> bool:
    return (
        event.get("context_id") == reader.get("context_id")
        and event.get("reader_id") == reader.get("id")
        and event.get("session_id") == reader.get("session_id")
        and event.get("session_generation") == reader.get("session_generation")
        and event.get("variant_id") == span.get("variant_id")
        and event.get("resource_id") == span.get("resource_id")
        and event.get("logical_window_start_seconds") == evidence.get("window_start_seconds")
        and event.get("logical_window_end_seconds") == evidence.get("window_end_seconds")
        and type(event.get("request_started_monotonic_seconds")) in (int, float)
        and math.isfinite(event["request_started_monotonic_seconds"])
        and event["request_started_monotonic_seconds"] >= evidence.get("admitted_sample_monotonic_seconds", float("inf"))
        and _ranges_overlap(event, span)
    )


def _completed_origin_overlap(
    event: dict[str, Any], spans: list[Any], reader: dict[str, Any], evidence: dict[str, Any],
) -> bool:
    start = event.get("range_start")
    end = event.get("range_end_exclusive")
    observed = event.get("bytes_observed")
    started = event.get("request_started_monotonic_seconds")
    completed = event.get("completed_monotonic_seconds")
    if event.get("status_code") != 206 or event.get("body_complete") is not True:
        return False
    if not all(type(value) is int for value in (start, end, observed)) or end <= start or observed != end - start:
        return False
    if type(started) not in (int, float) or type(completed) not in (int, float) \
        or not math.isfinite(started) or not math.isfinite(completed) or completed < started:
        return False
    return any(
        _event_matches_span(event, span, reader, evidence)
        for span in spans if isinstance(span, dict)
    )


def _player_ingress_overlap(
    event: dict[str, Any], spans: list[Any], reader: dict[str, Any], evidence: dict[str, Any],
) -> bool:
    start = event.get("range_start")
    end = event.get("range_end_exclusive")
    if event.get("status_code") != 206 or not all(type(value) is int for value in (start, end)) or end <= start:
        return False
    return any(
        _event_matches_span(event, span, reader, evidence)
        for span in spans if isinstance(span, dict)
    )


def _finite_number(value: Any, *, positive: bool = False) -> bool:
    if type(value) not in (int, float):
        return False
    try:
        return math.isfinite(value) and (not positive or value > 0)
    except (OverflowError, TypeError, ValueError):
        return False


def _recovery_epoch(measurement: Any) -> int | float | None:
    if not isinstance(measurement, dict):
        return None
    recovery = measurement.get("recovery_monotonic_seconds")
    return recovery if _finite_number(recovery, positive=True) else None


def _project_high_latency(measurement: Any, deadline_seconds: int) -> dict[str, Any]:
    unavailable = {"status": "unavailable", "reason": "missing_or_invalid_data"}
    if not isinstance(measurement, dict):
        return unavailable
    recovery = _recovery_epoch(measurement)
    samples = measurement.get("high_samples")
    if recovery is None or not isinstance(samples, list) \
        or not 1 <= len(samples) <= 3:
        return unavailable
    previous_display = -math.inf
    previous_observed = recovery
    latencies: list[float] = []
    for sample in samples:
        if not isinstance(sample, dict) or set(sample) != {
            "display_time_seconds", "observed_monotonic_seconds",
        }:
            return unavailable
        display = sample["display_time_seconds"]
        observed = sample["observed_monotonic_seconds"]
        if not _finite_number(display) or display < 0 or not _finite_number(observed, positive=True) \
            or display <= previous_display or observed <= previous_observed:
            return unavailable
        previous_display = display
        previous_observed = observed
        latency = observed - recovery
        if not math.isfinite(latency) or not 0 <= latency <= deadline_seconds:
            return unavailable
        latencies.append(latency)
    if len(latencies) < 3:
        return unavailable
    return {
        "status": "available",
        "recovery_monotonic_seconds": recovery,
        "first_high_latency_seconds": latencies[0],
        "third_high_latency_seconds": latencies[2],
    }


def _timeline_points(measurement: Any) -> list[tuple[float, float, str]] | None:
    if not isinstance(measurement, dict) or set(measurement) != {"truncated", "samples"} \
        or measurement.get("truncated") is not False:
        return None
    samples = measurement.get("samples")
    if not isinstance(samples, list) or not 1 <= len(samples) <= 96:
        return None
    points: list[tuple[float, float, str]] = []
    previous_observed = -math.inf
    for sample in samples:
        if not isinstance(sample, dict) or set(sample) != {
            "observed_monotonic_seconds", "playhead_seconds", "time_control_status",
        }:
            return None
        observed = sample["observed_monotonic_seconds"]
        playhead = sample["playhead_seconds"]
        status = sample["time_control_status"]
        if not _finite_number(observed, positive=True) or observed <= previous_observed \
            or not _finite_number(playhead) or playhead < 0 \
            or type(status) is not str or status not in ("playing", "waiting", "paused", "other"):
            return None
        points.append((observed, playhead, status))
        previous_observed = observed
    return points


def _project_continuity(measurement: Any, recovery: Any, duration: int) -> dict[str, Any]:
    unavailable = {"status": "unavailable", "reason": "insufficient_or_invalid_samples"}
    if not _finite_number(recovery, positive=True):
        return unavailable
    points = _timeline_points(measurement)
    if points is None:
        return unavailable
    start, end = recovery, recovery + duration
    if not math.isfinite(end):
        return unavailable
    in_window = [point for point in points if start <= point[0] <= end]
    before = [point for point in points if point[0] < start]
    after = [point for point in points if point[0] > end]
    if not before or not after or len(in_window) < 5:
        return unavailable
    bracketed = [before[-1], *in_window, after[0]]
    if any(right[0] - left[0] > 20 for left, right in zip(bracketed, bracketed[1:])):
        return unavailable
    if any(right[1] < left[1] for left, right in zip(in_window, in_window[1:])):
        return {"status": "regression", "reason": "playhead_decreased"}
    ratios = []
    for left, right in zip(in_window, in_window[1:]):
        ratio = (right[1] - left[1]) / (right[0] - left[0])
        if not math.isfinite(ratio):
            return unavailable
        ratios.append(ratio)
    return {
        "status": "available",
        "window_seconds": duration,
        "in_window_samples": len(in_window),
        "nonplaying_observations": sum(point[2] != "playing" for point in in_window),
        "lowest_playhead_wall_ratio": min(ratios),
        "limitation": RECOVERY_MEASUREMENT_NOTE,
    }


def _project_stalls(measurement: Any) -> dict[str, Any]:
    unavailable = {"status": "unavailable", "reason": "missing_or_invalid_data"}
    if not isinstance(measurement, dict) or set(measurement) != {"truncated", "events"} \
        or measurement.get("truncated") is not False:
        return unavailable
    events = measurement.get("events")
    if not isinstance(events, list) or len(events) > 32:
        return unavailable
    projected = []
    previous_index = -1
    for event in events:
        if not isinstance(event, dict) or set(event) != {"event_index", "stalls"}:
            return unavailable
        index, stalls = event["event_index"], event["stalls"]
        if type(index) is not int or not 0 <= index <= (2**64 - 1) or index <= previous_index \
            or (stalls is not None and (type(stalls) is not int or not 0 <= stalls <= (2**64 - 1))):
            return unavailable
        projected.append({"event_index": index, "stalls": stalls})
        previous_index = index
    return {"status": "available", "events": projected}


def _relative_monotonic_time(timestamp: Any, recovery: Any) -> dict[str, Any]:
    if not _finite_number(timestamp, positive=True) or not _finite_number(recovery, positive=True):
        return {"status": "unavailable", "reason": "missing_or_invalid_clock"}
    delta = timestamp - recovery
    if not math.isfinite(delta):
        return {"status": "unavailable", "reason": "missing_or_invalid_clock"}
    return {"status": "available", "seconds_after_recovery": delta}


def _project_origin_recovery_arm(value: dict[str, Any]) -> dict[str, Any]:
    measurement = value.get("recovery_measurement")
    recovery = _recovery_epoch(measurement)
    request = value.get("first_recovery_high_origin_request")
    request_time = request.get("monotonic_seconds") if isinstance(request, dict) else None
    ingress = (
        value.get("first_recovery_high_video_media_ingress")
        if value.get("high_video_media_ingress_capture_status") == "captured" else None
    )
    ingress_time = ingress.get("request_observed_monotonic_seconds") if isinstance(ingress, dict) else None
    ingress_status = ingress.get("handler_status_code") if isinstance(ingress, dict) else None
    body = value.get("first_recovery_high_completed_source_body")
    body_time = body.get("completed_monotonic_seconds") if isinstance(body, dict) else None
    decoded_time = value.get("first_recovery_high_decoded_monotonic_seconds")
    recovery_preparation = value.get("recovery_preparation")
    prep = recovery_preparation if isinstance(recovery_preparation, dict) else {}
    admitted_time = prep.get("admitted_sample_monotonic_seconds")
    terminal_time = prep.get("terminal_observed_monotonic_seconds")
    window_start = prep.get("window_start_seconds")
    window_end = prep.get("window_end_seconds")
    window_valid = _finite_number(window_start) and _finite_number(window_end) and window_end > window_start
    samples = measurement.get("high_samples") if isinstance(measurement, dict) else None
    first_sample = samples[0] if isinstance(samples, list) and samples else None
    first_media_time = first_sample.get("display_time_seconds") if isinstance(first_sample, dict) else None
    media_coverage: bool | None = None
    if window_valid and _finite_number(first_media_time) and first_media_time >= 0:
        media_coverage = window_start <= first_media_time < window_end
    toggle = value.get("probe_toggle")
    probe_toggle = {
        key: toggle[key] for key in PROBE_TOGGLE_FIELDS
    } if isinstance(toggle, dict) else None
    successful_sample_time = (
        toggle.get("first_successful_sample_monotonic_seconds") if isinstance(toggle, dict) else None
    )
    lan_get = _relative_monotonic_time(ingress_time, recovery)
    if lan_get["status"] == "available" and type(ingress_status) is int and 100 <= ingress_status <= 599:
        lan_get["handler_status_code"] = ingress_status
    return {
        "probe_toggle": probe_toggle,
        "first_high_lan_get_after_recovery": lan_get,
        "first_high_origin_range_request_after_recovery": _relative_monotonic_time(request_time, recovery),
        "first_high_source_body_complete_after_recovery": _relative_monotonic_time(body_time, recovery),
        "first_qualified_sample_after_recovery": _relative_monotonic_time(successful_sample_time, recovery),
        "first_high_decoded_after_recovery": _relative_monotonic_time(decoded_time, recovery),
        "recovery_preparation": {
            "plan_admitted_sample_monotonic_seconds": (
                admitted_time if _finite_number(admitted_time, positive=True) else None
            ),
            "plan_admitted_sample_after_recovery": _relative_monotonic_time(admitted_time, recovery),
            "terminal_observed_monotonic_seconds": (
                terminal_time if _finite_number(terminal_time, positive=True) else None
            ),
            "initial_window_readable": prep.get("initial_window_readable")
            if type(prep.get("initial_window_readable")) is bool else None,
            "window_readable": prep.get("window_readable")
            if type(prep.get("window_readable")) is bool else None,
            "initial_missing_to_final_readable": prep.get("initial_missing_to_final_readable")
            if type(prep.get("initial_missing_to_final_readable")) is bool else None,
            "window_start_media_seconds": window_start if window_valid else None,
            "window_end_media_seconds": window_end if window_valid else None,
            "first_high_sample_media_seconds": (
                first_media_time if _finite_number(first_media_time) and first_media_time >= 0 else None
            ),
            "window_covers_first_high_sample": media_coverage,
        },
        "independent_high_sample_latency": _project_high_latency(
            measurement, value["native"]["deadline_seconds"],
        ),
        "continuity_60_seconds": _project_continuity(
            measurement.get("timeline") if isinstance(measurement, dict) else None,
            recovery, 60,
        ),
    }


def _compare_measurements(
    off: dict[str, Any], on: dict[str, Any], *, origin_recovery_probe: bool = False,
) -> dict[str, Any]:
    off_latency = _project_high_latency(
        off.get("recovery_measurement"), off["native"]["deadline_seconds"],
    )
    on_latency = _project_high_latency(
        on.get("recovery_measurement"), on["native"]["deadline_seconds"],
    )
    latency: dict[str, Any] = {"off": off_latency, "on": on_latency}
    if off_latency["status"] == "available" and on_latency["status"] == "available":
        for name in ("first_high_latency_seconds", "third_high_latency_seconds"):
            delta = off_latency[name] - on_latency[name]
            latency[f"off_minus_on_{name}"] = delta
        latency["confirmed_earlier"] = all(
            latency[f"off_minus_on_{name}"] > 0
            for name in ("first_high_latency_seconds", "third_high_latency_seconds")
        )
    else:
        latency["confirmed_earlier"] = None

    early = {"window_seconds": 60}
    off_data = off.get("recovery_measurement")
    on_data = on.get("recovery_measurement")
    off_recovery = _recovery_epoch(off_data)
    on_recovery = _recovery_epoch(on_data)
    early_off = _project_continuity(
        off_data.get("timeline") if isinstance(off_data, dict) else None,
        off_recovery, 60,
    )
    early_on = _project_continuity(
        on_data.get("timeline") if isinstance(on_data, dict) else None,
        on_recovery, 60,
    )
    early.update({"off": early_off, "on": early_on})
    early["status"] = (
        "available"
        if all(item["status"] == "available" for item in (early_off, early_on))
        else "unavailable"
    )

    extended: dict[str, Any] = {"status": "unavailable", "reason": "third_high_latency_unavailable"}
    if off_latency["status"] == "available" and on_latency["status"] == "available":
        duration = max(60, math.ceil(max(
            off_latency["third_high_latency_seconds"], on_latency["third_high_latency_seconds"],
        ) / 10) * 10 + 10)
        off_extended = _project_continuity(
            off_data.get("timeline"), off_recovery, duration,
        )
        on_extended = _project_continuity(
            on_data.get("timeline"), on_recovery, duration,
        )
        extended = {
        "status": (
            "available"
            if all(item["status"] == "available" for item in (off_extended, on_extended))
            else "unavailable"
        ),
            "window_seconds": duration,
            "off": off_extended,
            "on": on_extended,
        }
    result = {
        "latency": latency,
        "continuity_early": early,
        "continuity_extended": extended,
        "access_log_stalls": {
            "off": _project_stalls(off_data.get("access_log") if isinstance(off_data, dict) else None),
            "on": _project_stalls(on_data.get("access_log") if isinstance(on_data, dict) else None),
            "diagnostic_only": True,
        },
    }
    if origin_recovery_probe:
        result["origin_recovery_probe_arms"] = {
            "off": _project_origin_recovery_arm(off),
            "on": _project_origin_recovery_arm(on),
            "mechanism_proof_is_not_displayed_speedup": True,
        }
    return result


def validate_comparison(
    off: dict[str, Any], on: dict[str, Any], *, origin_recovery_probe: bool = False,
) -> dict[str, Any]:
    validate_arm_report(off, expected_arm="off", origin_recovery_probe=origin_recovery_probe)
    validate_arm_report(on, expected_arm="on", origin_recovery_probe=origin_recovery_probe)
    if off["reader"]["id"] == on["reader"]["id"] or off["reader"]["session_id"] == on["reader"]["session_id"]:
        raise HighPreparationError("OFF and ON must use distinct fresh reader/session bindings.")
    if off["eligible"] and not origin_recovery_probe:
        raise HighPreparationError("OFF cannot claim new-coordinator preparation eligibility.")
    probe_complete = True
    if origin_recovery_probe:
        on_toggle = on["probe_toggle"]
        probe_complete = (
            on_toggle["attempts"] > 0
            and on_toggle["successful_samples"] > 0
            and on_toggle["first_attempt_monotonic_seconds"] is not None
            and on_toggle["first_successful_sample_monotonic_seconds"] is not None
        )
    comparison_status = (
        "eligible"
        if off["status"] == "complete" and on["status"] == "complete" \
        and on["eligible"] and probe_complete
        else "inconclusive"
    )
    return {
        "schema_version": 1,
        "status": "complete",
        "comparison_status": comparison_status,
        "arms": {"off": off["status"], "on": on["status"]},
        "exclusive_attribution": "not_proven",
        "causal_faster_selection_claim": False,
        "latency_negative_evidence": False,
        "recovery_measurements": _compare_measurements(
            off, on, origin_recovery_probe=origin_recovery_probe,
        ),
    }


def comparison_exit_status(comparison_status: str) -> tuple[str, int]:
    if comparison_status == "eligible":
        return "complete", 0
    if comparison_status == "inconclusive":
        return "inconclusive", 2
    raise HighPreparationError("Comparison status is not recognized.")


def _atomic_write_json(path: Path, value: dict[str, Any], maximum_bytes: int) -> None:
    encoded = (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
    if len(encoded) > maximum_bytes:
        raise HighPreparationError("Final summary exceeded its byte bound.")
    temporary = path.with_name(path.name + ".tmp")
    with temporary.open("xb") as stream:
        stream.write(encoded)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)


def run(
    *, enabled: bool, config_file: Path | None = None, artifact_root: Path | None = None,
    origin_recovery_probe: bool = False,
) -> int:
    if not enabled:
        raise HighPreparationError("This runner is opt-in; pass --run explicitly.")
    started = time.monotonic()
    total_deadline = started + TOTAL_BUDGET_SECONDS
    run_dir = _private_run_directory(artifact_root)
    logs = run_dir / "logs"
    reports = run_dir / "reports"
    logs.mkdir(mode=0o700)
    reports.mkdir(mode=0o700)
    status = "failed"
    exit_code = 1
    comparison_status: str | None = None
    finalize_started: float | None = None
    summary: dict[str, Any] = {"schema_version": 1, "status": status}
    try:
        env = _clean_environment()
        _verify_native_tools(env)
        _probe_binary, _test_binary, identities, compile_seconds = _build_and_run_locked(
            config_file=config_file, logs=logs, artifact_dir=run_dir, reports=reports,
            env=env, started=started, total_deadline=total_deadline,
            origin_recovery_probe=origin_recovery_probe,
        )
        finalize_started = time.monotonic()
        if finalize_started > total_deadline - FINALIZE_BUDGET_SECONDS:
            raise HighPreparationError("No reserved finalization time remained after the native run.")
        off = _read_arm_report(
            reports / ARM_REPORTS["off"], origin_recovery_probe=origin_recovery_probe,
        )
        on = _read_arm_report(
            reports / ARM_REPORTS["on"], origin_recovery_probe=origin_recovery_probe,
        )
        comparison = validate_comparison(off, on, origin_recovery_probe=origin_recovery_probe)
        comparison_status = str(comparison["comparison_status"])
        summary = {
            **comparison,
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "compile_seconds": round(compile_seconds, 3),
            "compile_mode": "local_build_prepared_targets_locked_through_both_arms",
            "stable_products": identities,
            "runtime_limit_seconds": RUNTIME_BUDGET_SECONDS,
            "artifact_limit_bytes": ARTIFACT_BYTES,
        }
        status, exit_code = comparison_exit_status(comparison_status)
    except (HighPreparationError, OSError, ValueError) as error:
        summary = {
            "schema_version": 1,
            "status": "failed",
            "message": " ".join(str(error).split())[:512],
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "compile_mode": "local_build_prepared_targets_locked_through_both_arms",
        }
    finally:
        if finalize_started is not None and time.monotonic() - finalize_started > FINALIZE_BUDGET_SECONDS:
            status = "failed"
            exit_code = 1
        summary["status"] = status
        summary["elapsed_seconds"] = round(time.monotonic() - started, 3)
        try:
            _atomic_write_json(run_dir / "summary.json", summary, SUMMARY_BYTES)
            artifact_usage(run_dir)
        except (HighPreparationError, OSError):
            status = "failed"
            exit_code = 1
    label = "INCONCLUSIVE" if status == "inconclusive" else status.upper()
    print(f"[media-high-preparation] {label}: {run_dir}", file=sys.stderr, flush=True)
    return exit_code


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", action="store_true", help="Explicitly opt in to the muted native comparison.")
    parser.add_argument(
        "--origin-recovery-probe", action="store_true",
        help="Explicitly select the origin-recovery probe measurement profile (also requires --run).",
    )
    parser.add_argument("--local-config", help="Use an existing public local signing-profile path.")
    parser.add_argument("--artifact-dir", help="Use this owned absolute artifact base; a fresh run directory is created below it.")
    args = parser.parse_args(argv)
    try:
        config_file = Path(args.local_config).expanduser() if args.local_config else None
        if config_file is not None and not config_file.is_absolute():
            raise HighPreparationError("--local-config must be an absolute path.")
        artifact_root = resolve_artifact_root(args.artifact_dir)
        return run(
            enabled=args.run, config_file=config_file, artifact_root=artifact_root,
            origin_recovery_probe=args.origin_recovery_probe,
        )
    except HighPreparationError as error:
        print(f"[media-high-preparation] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
