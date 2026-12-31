from __future__ import annotations

import copy
import contextlib
import importlib.util
import io
import json
import tempfile
import sys
import time
import unittest
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).with_name("media-high-preparation-e2e.py")
SPEC = importlib.util.spec_from_file_location("media_high_preparation_e2e", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)


def arm(arm_name: str, *, eligible: bool = False, session_id: str | None = None) -> dict[str, object]:
    reader = {
        "id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" if arm_name == "off" else "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        "context_id": f"{arm_name}-context",
        "session_id": session_id or f"{arm_name}-session",
        "session_generation": 1,
    }
    value: dict[str, object] = {
        "schema_version": 1,
        "arm": arm_name,
        "status": "inconclusive" if arm_name == "on" and not eligible else "complete",
        "eligible": eligible,
        "transport_boundary": runner.TRANSPORT_BOUNDARY,
        "fixture_generation_timeout_seconds": runner.FIXTURE_GENERATION_TIMEOUT_SECONDS,
        "fixture_is_fresh": True,
        "cache_is_fresh": True,
        "reader": reader,
        "native": {
            "mode": "continuous_native_control_v1",
            "requested_duration_seconds": 600,
            "deadline_seconds": 720,
            "muted_verified": True,
            "system_audio_mute_verified": True,
            "automatic_waiting_enabled": True,
            "phase_completed": True,
            "high_low_high_decoded": True,
            "decode_censored": False,
            "seek_count": 0,
            "rate_change_count": 0,
            "item_replacement_count": 0,
            "buffer_cap_set": False,
            "challenge_sample_count": 3,
            "challenge_samples_truncated": False,
        },
        "plans": [],
        "origin_range_transfers": [],
        "player_range_transfers": [],
        "first_recovery_high_origin_request": None,
        "first_recovery_high_completed_source_body": None,
        "first_recovery_high_decoded_monotonic_seconds": None,
        "recovery_preparation": None,
        "inconclusive_reason": None,
        "plan_history_retention": {
            "observed_matching_candidates": 0,
            "internally_retained_records": 0,
            "internal_record_limit": runner.MAX_PLAN_RECORDS,
            "serialized_plan_records": 0,
            "serialization_record_limit": runner.MAX_SERIALIZED_PLAN_RECORDS,
            "producer_history_limit": runner.MAX_PLAN_RECORDS,
            "truncated": False,
        },
        "transfer_event_retention": {
            "origin_recovery_range_events_observed": 0,
            "origin_witnesses_retained": 0,
            "origin_ring_limit": runner.CAUSAL_EVENT_RING_LIMIT,
            "origin_ring_truncated": False,
            "player_recovery_range_events_observed": 0,
            "player_witnesses_retained": 0,
            "player_ring_limit": runner.CAUSAL_EVENT_RING_LIMIT,
            "player_ring_truncated": False,
        },
        "logical_range_counts": {
            "requested_resource_ranges": 0,
            "readable_resource_ranges": 0,
            "deferred_resource_ranges": 0,
        },
        "attribution": {
            "exclusive_attribution": "not_proven",
            "causal_faster_selection_claim": False,
        },
    }
    if eligible:
        spans = [
            {
                "kind": "Video",
                "resource_id": "video-resource",
                "variant_id": "high-variant",
                "context_id": reader["context_id"],
                "session_id": reader["session_id"],
                "session_generation": reader["session_generation"],
                "logical_window_start_seconds": 10.0,
                "logical_window_end_seconds": 30.0,
                "byte_range_start": 10,
                "byte_range_end_exclusive": 11,
                "before_read_state": "missing",
                "after_read_state": "readable",
                "newly_readable_bytes_lower_bound": 1,
                "readable": True,
            },
            {
                "kind": "Audio",
                "resource_id": "audio-resource",
                "variant_id": "high-variant",
                "context_id": reader["context_id"],
                "session_id": reader["session_id"],
                "session_generation": reader["session_generation"],
                "logical_window_start_seconds": 10.0,
                "logical_window_end_seconds": 30.0,
                "byte_range_start": 20,
                "byte_range_end_exclusive": 24,
                "before_read_state": "readable",
                "after_read_state": "readable",
                "newly_readable_bytes_lower_bound": 0,
                "readable": True,
            },
        ]
        value["plans"] = [{
            "plan_id": 1,
            "context_id": reader["context_id"],
            "reader_id": reader["id"],
            "session_id": reader["session_id"],
            "session_generation": reader["session_generation"],
            "window_start_seconds": 10.0,
            "window_end_seconds": 30.0,
            "initial_window_readable": False,
            "outcome": "Completed",
            "window_readable": True,
            "selected_spans": spans,
        }]
        origin_event = {
            "context_id": reader["context_id"],
            "reader_id": reader["id"],
            "session_id": reader["session_id"],
            "session_generation": reader["session_generation"],
            "variant_id": "high-variant",
            "resource_id": "video-resource",
            "logical_window_start_seconds": 10.0,
            "logical_window_end_seconds": 30.0,
            "range_start": 10,
            "range_end_exclusive": 11,
            "status_code": 206,
            "body_complete": True,
            "bytes_observed": 1,
            "request_started_monotonic_seconds": 12.0,
            "completed_monotonic_seconds": 13.0,
        }
        player_event = {
            **origin_event,
            "resource_id": "video-resource",
            "body_complete": None,
            "bytes_observed": None,
        }
        value["plans"][0]["admitted_sample_monotonic_seconds"] = 11.0
        value["recovery_preparation"] = {
            "plan_id": 1,
            "completed": True,
            "initial_window_readable": False,
            "window_readable": True,
            "initial_missing_to_final_readable": True,
            "newly_readable_bytes_lower_bound": 1,
            "newly_readable_semantics": runner.NEWLY_READABLE_SEMANTICS,
            "completed_origin_range_overlaps": True,
            "player_range_overlap_status": "yes",
            "window_start_seconds": 10.0,
            "window_end_seconds": 30.0,
            "admitted_sample_monotonic_seconds": 11.0,
            "terminal_observed_monotonic_seconds": 14.0,
            "selected_spans": spans,
        }
        value["origin_range_transfers"] = [origin_event]
        value["player_range_transfers"] = [player_event]
        value["plan_history_retention"].update({
            "observed_matching_candidates": 1,
            "internally_retained_records": 1,
            "serialized_plan_records": 1,
        })
        value["transfer_event_retention"].update({
            "origin_recovery_range_events_observed": 1,
            "origin_witnesses_retained": 1,
            "player_recovery_range_events_observed": 1,
            "player_witnesses_retained": 1,
        })
        value["first_recovery_high_completed_source_body"] = {
            "resource_id": "video-resource",
            "range_start": 10,
            "range_end_exclusive": 11,
            "status_code": 206,
            "body_complete": True,
            "bytes_observed": 1,
            "request_started_monotonic_seconds": 5.0,
            "completed_monotonic_seconds": 6.0,
        }
    return value


def recovery_measurement(
    *, recovery: object = 1_000.0, third_observed: object = 1_500.0, end_seconds: int = 540,
) -> dict[str, object]:
    samples = [
        {"display_time_seconds": display, "observed_monotonic_seconds": observed}
        for display, observed in ((100.0, 1_010.0), (101.0, 1_020.0), (102.0, third_observed))
    ]
    timeline = [
        {
            "observed_monotonic_seconds": 1_000.0 + elapsed,
            "playhead_seconds": float(max(0, elapsed)),
            "time_control_status": "waiting" if elapsed == 20 else "playing",
        }
        for elapsed in range(-10, end_seconds + 11, 10)
    ]
    return {
        "recovery_monotonic_seconds": recovery,
        "high_samples": samples,
        "timeline": {"truncated": False, "samples": timeline},
        "access_log": {"truncated": False, "events": [
            {"event_index": 1, "stalls": 2}, {"event_index": 2, "stalls": None},
        ]},
    }


def probe_arm(arm_name: str, *, eligible: bool = False) -> dict[str, object]:
    value = arm(arm_name, eligible=eligible)
    value["probe_toggle"] = {
        "preparation_enabled": True,
        "probe_enabled": arm_name == "on",
        "attempts": 0 if arm_name == "off" else 2,
        "successful_samples": 0 if arm_name == "off" else 1,
        "first_attempt_monotonic_seconds": None if arm_name == "off" else 1_005.0,
        "first_successful_sample_monotonic_seconds": None if arm_name == "off" else 1_015.0,
    }
    retention = value["plan_history_retention"]
    retention.update({
        "internal_record_limit": runner.PROBE_PLAN_RECORDS,
        "serialization_record_limit": runner.PROBE_PLAN_RECORDS,
        "producer_history_limit": runner.PROBE_PLAN_RECORDS,
    })
    transfer_retention = value["transfer_event_retention"]
    transfer_retention.update({
        "origin_ring_limit": runner.PROBE_CAUSAL_EVENT_RING_LIMIT,
        "player_ring_limit": runner.PROBE_CAUSAL_EVENT_RING_LIMIT,
    })
    plans = value["plans"]
    def raw_observations(events: list[dict[str, object]]) -> list[dict[str, object]]:
        observations = []
        for event in events:
            kind = next(
                span["kind"]
                for plan in plans
                for span in plan["selected_spans"]
                if span["resource_id"] == event["resource_id"]
                and event["range_start"] < span["byte_range_end_exclusive"]
                and span["byte_range_start"] < event["range_end_exclusive"]
            )
            observations.append({
                "resource_id": event["resource_id"],
                "kind": kind,
                "range_start": event["range_start"],
                "range_end_exclusive": event["range_end_exclusive"],
                "status_code": event["status_code"],
                "body_complete": event["body_complete"],
                "bytes_observed": event["bytes_observed"],
                "request_started_monotonic_seconds": event["request_started_monotonic_seconds"],
                "completed_monotonic_seconds": event["completed_monotonic_seconds"],
            })
        return observations

    value["full_range_observations"] = {
        "origin": raw_observations(value["origin_range_transfers"]),
        "player": raw_observations(value["player_range_transfers"]),
    }
    recent_plans = [{
        "plan_id": plan["plan_id"],
        "outcome": plan["outcome"],
        "defer_reason": None,
        "window_start_seconds": plan["window_start_seconds"],
        "window_end_seconds": plan["window_end_seconds"],
        "requested_resource_ranges": len(plan["selected_spans"]),
        "readable_resource_ranges": len(plan["selected_spans"]),
        "deferred_resource_ranges": 0,
        "selected_span_count": len(plan["selected_spans"]),
    } for plan in plans]
    value["coordinator_diagnostics"] = {
        "admitted_plans": len(plans),
        "completed_plans": sum(plan["outcome"] == "Completed" for plan in plans),
        "deferred_plans": sum(plan["outcome"] == "Deferred" for plan in plans),
        "requested_resource_ranges": sum(plan["requested_resource_ranges"] for plan in recent_plans),
        "readable_resource_ranges": sum(plan["readable_resource_ranges"] for plan in recent_plans),
        "deferred_resource_ranges": sum(plan["deferred_resource_ranges"] for plan in recent_plans),
        "recent_plans": recent_plans,
        "projected_history_truncated": False,
        "source_history_completeness": "complete",
    }
    return value


class MediaHighPreparationRunnerTests(unittest.TestCase):
    def test_probe_preflight_requires_cleanup_verification_self_test_case(self) -> None:
        binary = Path("/stable/probe")
        complete = (
            '{"status":"complete","cases":['
            '"high_preparation_mode_requires_bound_reader_and_fixed_phase_limits",'
            f'"{runner.PROBE_SELF_TEST_CASE}",'
            f'"{runner.PRIVATE_CONTROL_PUBLISH_CASE}"]}}'
        )
        with tempfile.TemporaryDirectory() as temporary:
            with patch.object(runner, "_run_bounded", return_value=(0, complete)) as run_bounded:
                runner._verify_probe_self_test(
                    binary,
                    logs=Path(temporary),
                    env={},
                    deadline=time.monotonic() + 90,
                )
            self.assertEqual(run_bounded.call_args.args[0], [str(binary), "--self-test"])

            missing_case = complete.replace(f',"{runner.PROBE_SELF_TEST_CASE}"', "")
            with patch.object(runner, "_run_bounded", return_value=(0, missing_case)):
                with self.assertRaises(runner.HighPreparationError):
                    runner._verify_probe_self_test(
                        binary,
                        logs=Path(temporary),
                        env={},
                        deadline=time.monotonic() + 90,
                    )

            missing_private_publisher = complete.replace(f',"{runner.PRIVATE_CONTROL_PUBLISH_CASE}"', "")
            with patch.object(runner, "_run_bounded", return_value=(0, missing_private_publisher)):
                with self.assertRaises(runner.HighPreparationError):
                    runner._verify_probe_self_test(
                        binary,
                        logs=Path(temporary),
                        env={},
                        deadline=time.monotonic() + 90,
                    )

    def test_opt_in_runner_has_bounded_budgets_and_exact_test_filter(self) -> None:
        self.assertEqual(
            (runner.TOTAL_BUDGET_SECONDS, runner.COMPILE_BUDGET_SECONDS, runner.RUNTIME_BUDGET_SECONDS,
             runner.FINALIZE_BUDGET_SECONDS, runner.ARTIFACT_BYTES),
            (3600, 1500, 1800, 60, 32 * 1024 * 1024),
        )
        self.assertEqual(
            runner.TEST_NAME,
            "media_high_preparation_native_tests::native_high_preparation_off_on_comparison",
        )
        self.assertEqual(runner.REPORT_BYTES, 64 * 1024)
        self.assertEqual(runner.MAX_ARTIFACT_ENTRIES, 256)

    def test_test_filter_queries_only_the_exact_named_entry_with_existing_cap(self) -> None:
        binary = Path("/stable/cache-server-tests")
        with tempfile.TemporaryDirectory() as temporary:
            with patch.object(runner, "_run_bounded", return_value=(0, f"{runner.TEST_NAME}: test\n")) as run_bounded:
                runner._verify_test_filter(
                    binary,
                    logs=Path(temporary),
                    env={},
                    deadline=runner.time.monotonic() + 90,
                )
        args, kwargs = run_bounded.call_args
        self.assertEqual(args[0], [str(binary), runner.TEST_NAME, "--exact", "--ignored", "--list"])
        self.assertEqual(kwargs["max_output_bytes"], 64 * 1024)
        with patch.object(runner, "_run_bounded", return_value=(0, f"{runner.TEST_NAME}: test\nextra_test: test\n")):
            with self.assertRaises(runner.HighPreparationError):
                runner._verify_test_filter(
                    binary,
                    logs=Path(temporary),
                    env={},
                    deadline=time.monotonic() + 90,
                )

    def test_legacy_ignored_filter_contains_exactly_the_existing_three_cases(self) -> None:
        network = runner._load_network_runner()
        binary = Path("/stable/cache-server-tests")
        listing = "\n".join(f"{name}: test" for name in network.EXPECTED_TESTS) + "\n"
        with tempfile.TemporaryDirectory() as temporary:
            with patch.object(runner, "_run_bounded", return_value=(0, listing)) as run_bounded:
                runner._verify_legacy_native_test_filter(
                    binary,
                    network=network,
                    logs=Path(temporary),
                    env={},
                    deadline=time.monotonic() + 90,
                )
            args, kwargs = run_bounded.call_args
            self.assertEqual(
                args[0],
                [
                    str(binary), "media_acceptance_tests::", "--ignored", "--list",
                    "--skip", network.EXTENDED_DIAGNOSTIC_TEST,
                ],
            )
            self.assertEqual(kwargs["max_output_bytes"], 64 * 1024)
            for invalid_listing in (
                "\n".join(f"{name}: test" for name in network.EXPECTED_TESTS[:-1]) + "\n",
                listing + f"{runner.TEST_NAME}: test\n",
                listing + f"{network.EXPECTED_TESTS[0]}: test\n",
            ):
                with patch.object(runner, "_run_bounded", return_value=(0, invalid_listing)):
                    with self.assertRaises(runner.HighPreparationError):
                        runner._verify_legacy_native_test_filter(
                            binary,
                            network=network,
                            logs=Path(temporary),
                            env={},
                            deadline=time.monotonic() + 90,
                        )

    def test_default_artifact_path_is_portable_for_normal_and_nested_worktrees(self) -> None:
        for root in (Path("/checkout/tvOS-net-player"), Path("/checkout/.codex-tmp/feature")):
            result = runner.default_artifact_root(root)
            self.assertEqual(result, root / "build" / "MediaHighPreparationE2E" / "artifacts")
            self.assertNotIn("hls-high-preparation-20261114", str(result))
            self.assertNotIn("native-worker", str(result))
        self.assertEqual(
            runner.resolve_artifact_root(None, root=Path("/clone")),
            Path("/clone/build/MediaHighPreparationE2E/artifacts"),
        )
        self.assertEqual(runner.resolve_artifact_root("/private/output"), Path("/private/output"))
        with self.assertRaises(runner.HighPreparationError):
            runner.resolve_artifact_root("relative/output")

    def test_artifact_base_preserves_existing_checkpoint_and_creates_private_run_child(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary).resolve() / "owned-output"
            base.mkdir(mode=0o700)
            checkpoint = base / "checkpoint.md"
            checkpoint.write_text("keep", encoding="utf-8")
            before_mode = base.stat().st_mode
            run_dir = runner._private_run_directory(base)
            self.assertTrue(run_dir.is_relative_to(base))
            self.assertEqual(checkpoint.read_text(encoding="utf-8"), "keep")
            self.assertEqual(base.stat().st_mode, before_mode)
            self.assertEqual(run_dir.stat().st_mode & 0o777, 0o700)

    def test_artifact_root_rejects_symlink_without_chmod_or_following_it(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            target = root / "target"
            target.mkdir()
            link = root / "link"
            link.symlink_to(target, target_is_directory=True)
            with self.assertRaises(runner.HighPreparationError):
                runner._private_run_directory(link)

    def test_runner_refuses_to_start_without_explicit_opt_in(self) -> None:
        with self.assertRaises(runner.HighPreparationError):
            runner.run(enabled=False)

    def test_native_command_failure_is_safely_summarized_and_restores_patched_state(self) -> None:
        network = runner._load_network_runner()
        original_artifact_size = network._artifact_size
        original_artifact_limit = network.ARTIFACT_BYTES
        oversized_private_detail = (
            "private-canary.example.invalid/path header-canary=x-value " + "z" * 65_536
        )

        class BuildError(Exception):
            pass

        original_build_run = object()
        local_build = type("LocalBuild", (), {})()
        local_build.BuildError = BuildError
        local_build.RUN = original_build_run
        local_build.load_config = lambda _config_file: {}
        local_build.prepared_targets = lambda _targets, **_kwargs: contextlib.nullcontext({})

        modules = {
            "media_high_preparation_local_build": local_build,
            "media_high_preparation_network_runner": network,
        }

        with tempfile.TemporaryDirectory() as temporary:
            artifact_root = Path(temporary).resolve() / "artifacts"
            with (
                patch.object(runner, "_load_module", side_effect=lambda name, _path: modules[name]),
                patch.object(runner, "_products_from_receipt", return_value=(
                    Path("/mock/probe"), Path("/mock/tests"), {"probe": "mock"},
                )),
                patch.object(runner, "_verify_legacy_native_test_filter"),
                patch.object(runner, "_verify_test_filter"),
                patch.object(runner, "_verify_probe_self_test"),
                patch.object(runner, "mute_and_verify_system_audio"),
                patch.object(runner, "_verify_native_tools"),
                patch.object(network, "_artifact_size", lambda _directory: 0),
                patch.object(network, "ARTIFACT_BYTES", 123_456),
                patch.object(
                    network, "_run_command",
                    side_effect=network.MediaNetworkError(oversized_private_detail),
                ) as run_command,
                contextlib.redirect_stderr(io.StringIO()),
            ):
                patched_artifact_size = network._artifact_size
                result = runner.run(
                    enabled=True, artifact_root=artifact_root, origin_recovery_probe=True,
                )

                self.assertEqual(result, 1)
                self.assertEqual(
                    run_command.call_args.kwargs["env"]["LAN_MEDIA_HIGH_PREPARATION_MODE"],
                    "origin_recovery_probe",
                )
                legacy_result = runner.run(enabled=True, artifact_root=artifact_root)
                self.assertEqual(legacy_result, 1)
                self.assertNotIn(
                    "LAN_MEDIA_HIGH_PREPARATION_MODE", run_command.call_args.kwargs["env"],
                )
                self.assertEqual(run_command.call_count, 2)
                self.assertIs(network._artifact_size, patched_artifact_size)
                self.assertEqual(network.ARTIFACT_BYTES, 123_456)
                self.assertIs(local_build.RUN, original_build_run)

            summaries = list(artifact_root.glob("runs/*/summary.json"))
            self.assertEqual(len(summaries), 2)
            encoded_summary = summaries[0].read_bytes()
            summary = json.loads(encoded_summary)
            expected_message = (
                "Opt-in native comparison command failed; see bounded native-comparison.log."
            )
            self.assertLessEqual(len(encoded_summary), runner.SUMMARY_BYTES)
            self.assertEqual(summary["schema_version"], 1)
            self.assertEqual(summary["status"], "failed")
            self.assertEqual(summary["message"], expected_message)
            self.assertLessEqual(len(summary["message"].encode("utf-8")), 512)
            self.assertNotIn("private-canary.example.invalid", encoded_summary.decode("utf-8"))
            self.assertNotIn("header-canary", encoded_summary.decode("utf-8"))

        self.assertIs(network._artifact_size, original_artifact_size)
        self.assertEqual(network.ARTIFACT_BYTES, original_artifact_limit)

    def test_arm_contract_accepts_only_bound_continuous_muted_report(self) -> None:
        runner.validate_arm_report(arm("off"), expected_arm="off")
        runner.validate_arm_report(arm("on", eligible=True), expected_arm="on")

    def test_legacy_serialization_limit_remains_one_with_sixteen_internal_records(self) -> None:
        value = arm("off")
        self.assertEqual(value["plan_history_retention"]["internal_record_limit"], 16)
        self.assertEqual(value["plan_history_retention"]["serialization_record_limit"], 1)
        value["plan_history_retention"]["serialization_record_limit"] = 16
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="off")

    def test_origin_recovery_probe_contract_is_profile_scoped_and_bounded(self) -> None:
        runner.validate_arm_report(
            probe_arm("off", eligible=True), expected_arm="off", origin_recovery_probe=True,
        )
        runner.validate_arm_report(
            probe_arm("on", eligible=True), expected_arm="on", origin_recovery_probe=True,
        )
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(probe_arm("on"), expected_arm="on")

        invalid_mutations = (
            lambda toggle: toggle.update(preparation_enabled=False),
            lambda toggle: toggle.update(probe_enabled=False),
            lambda toggle: toggle.update(attempts=True),
            lambda toggle: toggle.update(attempts=2**64),
            lambda toggle: toggle.update(successful_samples=3),
            lambda toggle: toggle.update(first_attempt_monotonic_seconds=float("nan")),
            lambda toggle: toggle.update(first_successful_sample_monotonic_seconds=1_004.0),
        )
        for mutate in invalid_mutations:
            value = probe_arm("on", eligible=True)
            mutate(value["probe_toggle"])
            with self.subTest(toggle=value["probe_toggle"]):
                with self.assertRaises(runner.HighPreparationError):
                    runner.validate_arm_report(value, expected_arm="on", origin_recovery_probe=True)

    def test_probe_full_profile_retains_more_than_legacy_plan_and_event_limits(self) -> None:
        value = probe_arm("on", eligible=True)
        base_plan = value["plans"][0]
        plans = []
        recent = []
        for index in range(38):
            plan = copy.deepcopy(base_plan)
            plan["plan_id"] = index + 1
            if index > 0:
                plan["outcome"] = "Deferred"
                plan["window_readable"] = False
                plan["selected_spans"] = []
            plans.append(plan)
            summary = copy.deepcopy(value["coordinator_diagnostics"]["recent_plans"][0])
            summary["plan_id"] = index + 1
            if index > 0:
                summary.update({
                    "outcome": "Deferred",
                    "requested_resource_ranges": 1,
                    "readable_resource_ranges": 0,
                    "deferred_resource_ranges": 1,
                    "selected_span_count": 0,
                })
            recent.append(summary)
        value["plans"] = plans
        value["plan_history_retention"].update({
            "observed_matching_candidates": 38,
            "internally_retained_records": 38,
            "serialized_plan_records": 38,
        })
        coordinator = value["coordinator_diagnostics"]
        coordinator.update({
            "admitted_plans": 38,
            "completed_plans": 1,
            "deferred_plans": 37,
            "requested_resource_ranges": 39,
            "readable_resource_ranges": 2,
            "deferred_resource_ranges": 37,
            "recent_plans": recent,
        })
        self.assertEqual(sum(item["outcome"] == "Deferred" for item in recent), 37)

        event = copy.deepcopy(value["full_range_observations"]["origin"][0])
        origin = [copy.deepcopy(event) for _ in range(100)]
        player_event = copy.deepcopy(value["full_range_observations"]["player"][0])
        player = [copy.deepcopy(player_event) for _ in range(101)]
        value["full_range_observations"] = {"origin": origin, "player": player}
        value["transfer_event_retention"].update({
            "origin_recovery_range_events_observed": len(origin),
            "player_recovery_range_events_observed": len(player),
        })
        runner.validate_arm_report(value, expected_arm="on", origin_recovery_probe=True)

    def test_probe_full_ranges_use_the_raw_event_report_schema(self) -> None:
        value = probe_arm("on", eligible=True)
        raw = value["full_range_observations"]["origin"][0]
        self.assertEqual(set(raw), {
            "resource_id", "kind", "range_start", "range_end_exclusive", "status_code",
            "body_complete", "bytes_observed", "request_started_monotonic_seconds",
            "completed_monotonic_seconds",
        })
        runner.validate_arm_report(value, expected_arm="on", origin_recovery_probe=True)

    def test_probe_full_profile_rejects_partial_retention_reports(self) -> None:
        mutations = (
            lambda value: value["full_range_observations"].pop("player"),
            lambda value: value["full_range_observations"]["origin"].clear(),
            lambda value: value["full_range_observations"]["origin"][0].update(range_start=11),
            lambda value: value["transfer_event_retention"].update(origin_recovery_range_events_observed=2),
            lambda value: value["transfer_event_retention"].update(player_ring_truncated=True),
            lambda value: value["plan_history_retention"].update(truncated=True),
            lambda value: value["plan_history_retention"].update(observed_matching_candidates=2),
            lambda value: value["coordinator_diagnostics"].update(source_history_completeness="unknown"),
            lambda value: value["coordinator_diagnostics"].update(projected_history_truncated=True),
        )
        for index, mutate in enumerate(mutations):
            value = probe_arm("on", eligible=True)
            mutate(value)
            with self.subTest(mutation=index):
                with self.assertRaises(runner.HighPreparationError):
                    runner.validate_arm_report(value, expected_arm="on", origin_recovery_probe=True)

    def test_arm_report_read_is_capped_at_selected_profile_limit_plus_one(self) -> None:
        class ReadProbe:
            def __init__(self, payload: bytes) -> None:
                self.payload = payload
                self.requested: int | None = None

            def __enter__(self) -> ReadProbe:
                return self

            def __exit__(self, *_args: object) -> None:
                return None

            def read(self, size: int) -> bytes:
                self.requested = size
                return self.payload[:size]

        for is_probe, limit in ((False, runner.REPORT_BYTES), (True, runner.PROBE_REPORT_BYTES)):
            stream = ReadProbe(b" " * (limit + 1))
            with patch.object(Path, "open", return_value=stream):
                with self.assertRaises(runner.HighPreparationError):
                    runner._read_arm_report(Path("on.json"), origin_recovery_probe=is_probe)
            self.assertEqual(stream.requested, limit + 1)

    def test_origin_recovery_probe_missing_observations_are_inconclusive_not_speed_gates(self) -> None:
        off = probe_arm("off", eligible=True)
        on = probe_arm("on", eligible=True)
        off["recovery_measurement"] = recovery_measurement(third_observed=1_300.0)
        on["recovery_measurement"] = recovery_measurement(third_observed=1_500.0)
        slower_on = runner.validate_comparison(off, on, origin_recovery_probe=True)
        self.assertEqual(slower_on["comparison_status"], "eligible")
        self.assertFalse(slower_on["recovery_measurements"]["latency"]["confirmed_earlier"])

        on["probe_toggle"]["successful_samples"] = 0  # type: ignore[index]
        on["probe_toggle"]["first_successful_sample_monotonic_seconds"] = None  # type: ignore[index]
        on["status"] = "inconclusive"
        comparison = runner.validate_comparison(off, on, origin_recovery_probe=True)
        self.assertEqual(comparison["comparison_status"], "inconclusive")
        self.assertFalse(comparison["recovery_measurements"]["latency"]["confirmed_earlier"])
        self.assertTrue(
            comparison["recovery_measurements"]["origin_recovery_probe_arms"]
            ["mechanism_proof_is_not_displayed_speedup"]
        )

        missing_attempt_clock = probe_arm("on", eligible=True)
        missing_attempt_clock["probe_toggle"]["first_attempt_monotonic_seconds"] = None  # type: ignore[index]
        runner.validate_arm_report(
            missing_attempt_clock, expected_arm="on", origin_recovery_probe=True,
        )
        self.assertEqual(
            runner.validate_comparison(off, missing_attempt_clock, origin_recovery_probe=True)
            ["comparison_status"],
            "inconclusive",
        )
        missing_attempts = probe_arm("on", eligible=True)
        missing_attempts["probe_toggle"]["attempts"] = 0  # type: ignore[index]
        missing_attempts["probe_toggle"]["successful_samples"] = 0  # type: ignore[index]
        missing_attempts["probe_toggle"]["first_attempt_monotonic_seconds"] = None  # type: ignore[index]
        missing_attempts["probe_toggle"]["first_successful_sample_monotonic_seconds"] = None  # type: ignore[index]
        missing_attempts["status"] = "inconclusive"
        runner.validate_arm_report(missing_attempts, expected_arm="on", origin_recovery_probe=True)
        self.assertEqual(
            runner.validate_comparison(off, missing_attempts, origin_recovery_probe=True)
            ["comparison_status"],
            "inconclusive",
        )

    def test_probe_profile_accepts_eligible_on_with_no_qualified_sample_as_inconclusive(self) -> None:
        on = probe_arm("on", eligible=True)
        on["probe_toggle"]["successful_samples"] = 0  # type: ignore[index]
        on["probe_toggle"]["first_successful_sample_monotonic_seconds"] = None  # type: ignore[index]
        on["status"] = "inconclusive"
        runner.validate_arm_report(on, expected_arm="on", origin_recovery_probe=True)
        comparison = runner.validate_comparison(
            probe_arm("off"), on, origin_recovery_probe=True,
        )
        self.assertEqual(comparison["arms"]["on"], "inconclusive")
        self.assertEqual(comparison["comparison_status"], "inconclusive")

    def test_origin_recovery_summary_projects_qualified_window_separately_from_probe_sample(self) -> None:
        off, on = probe_arm("off"), probe_arm("on", eligible=True)
        on["first_recovery_high_origin_request"] = {"monotonic_seconds": 1_005.0}
        on["high_video_media_ingress_capture_status"] = "captured"
        on["first_recovery_high_video_media_ingress"] = {
            "request_observed_monotonic_seconds": 1_007.0,
            "handler_status_code": 206,
        }
        on["first_recovery_high_decoded_monotonic_seconds"] = 1_050.0
        on["recovery_measurement"] = recovery_measurement()
        summary = runner.validate_comparison(off, on, origin_recovery_probe=True)
        arm_summary = summary["recovery_measurements"]["origin_recovery_probe_arms"]["on"]
        self.assertEqual(
            arm_summary["first_high_lan_get_after_recovery"]["seconds_after_recovery"], 7.0,
        )
        self.assertEqual(arm_summary["first_high_lan_get_after_recovery"]["handler_status_code"], 206)
        self.assertEqual(
            arm_summary["first_high_origin_range_request_after_recovery"]["seconds_after_recovery"], 5.0,
        )
        self.assertEqual(
            arm_summary["first_qualified_sample_after_recovery"]["seconds_after_recovery"], 15.0,
        )
        preparation = arm_summary["recovery_preparation"]
        self.assertEqual(preparation["plan_admitted_sample_monotonic_seconds"], 11.0)
        self.assertEqual(
            preparation["plan_admitted_sample_after_recovery"]["seconds_after_recovery"], -989.0,
        )
        self.assertEqual(preparation["terminal_observed_monotonic_seconds"], 14.0)
        self.assertTrue(preparation["initial_missing_to_final_readable"])
        self.assertFalse(preparation["initial_window_readable"])
        self.assertTrue(preparation["window_readable"])
        self.assertEqual(preparation["window_start_media_seconds"], 10.0)
        self.assertFalse(preparation["window_covers_first_high_sample"])
        self.assertEqual(
            arm_summary["probe_toggle"]["first_successful_sample_monotonic_seconds"], 1_015.0,
        )
        self.assertEqual(
            arm_summary["first_high_decoded_after_recovery"]["seconds_after_recovery"], 50.0,
        )
        on["first_recovery_high_video_media_ingress"]["handler_status_code"] = None  # type: ignore[index]
        arrival = runner._project_origin_recovery_arm(on)["first_high_lan_get_after_recovery"]
        self.assertEqual(arrival, {"status": "available", "seconds_after_recovery": 7.0})

    def test_origin_request_does_not_substitute_for_missing_lan_ingress(self) -> None:
        off, on = probe_arm("off"), probe_arm("on", eligible=True)
        on["first_recovery_high_origin_request"] = {"monotonic_seconds": 1_005.0}
        on["recovery_measurement"] = recovery_measurement()
        summary = runner.validate_comparison(off, on, origin_recovery_probe=True)
        arm_summary = summary["recovery_measurements"]["origin_recovery_probe_arms"]["on"]
        self.assertEqual(
            arm_summary["first_high_lan_get_after_recovery"]["status"], "unavailable",
        )
        self.assertEqual(
            arm_summary["first_high_origin_range_request_after_recovery"]["seconds_after_recovery"], 5.0,
        )

    def test_recovery_sample_media_window_end_is_exclusive(self) -> None:
        off, on = probe_arm("off"), probe_arm("on", eligible=True)
        on["recovery_measurement"] = recovery_measurement()
        on["recovery_measurement"]["high_samples"][0]["display_time_seconds"] = 30.0  # type: ignore[index]
        summary = runner.validate_comparison(off, on, origin_recovery_probe=True)
        arm_summary = summary["recovery_measurements"]["origin_recovery_probe_arms"]["on"]
        self.assertFalse(arm_summary["recovery_preparation"]["window_covers_first_high_sample"])

    def test_optional_coordinator_diagnostics_are_bounded_and_do_not_change_eligibility(self) -> None:
        value = arm("on")
        value["coordinator_diagnostics"] = {
            "admitted_plans": 1,
            "completed_plans": 0,
            "deferred_plans": 1,
            "requested_resource_ranges": 0,
            "readable_resource_ranges": 0,
            "deferred_resource_ranges": 0,
            "recent_plans": [{
                "plan_id": 3,
                "outcome": "Deferred",
                "defer_reason": "GlobalJobLimit",
                "window_start_seconds": 10.0,
                "window_end_seconds": 30.0,
                "requested_resource_ranges": 0,
                "readable_resource_ranges": 0,
                "deferred_resource_ranges": 0,
                "selected_span_count": 0,
            }],
            "projected_history_truncated": False,
            "source_history_completeness": "unknown",
        }
        runner.validate_arm_report(value, expected_arm="on")
        self.assertFalse(value["eligible"])
        self.assertEqual(value["status"], "inconclusive")

        invalid_cases = (
            (
                "counter_type",
                lambda diagnostic: diagnostic.update(admitted_plans=True),
                "Coordinator diagnostic counters are outside their unsigned bounds.",
            ),
            (
                "retention_bound",
                lambda diagnostic: diagnostic.update(
                    recent_plans=[{}] * (runner.MAX_COORDINATOR_DIAGNOSTIC_PLANS + 1)
                ),
                "Coordinator plan summaries exceed their retention bound.",
            ),
            (
                "history_completeness",
                lambda diagnostic: diagnostic.update(source_history_completeness="complete"),
                "Coordinator history completeness metadata is invalid.",
            ),
            (
                "unexpected_identity",
                lambda diagnostic: diagnostic.update(unbounded_identity="private"),
                "Coordinator diagnostics are malformed or contain unexpected fields.",
            ),
            (
                "outcome_type",
                lambda diagnostic: diagnostic["recent_plans"][0].update(outcome=[]),
                "Coordinator plan outcome is unknown.",
            ),
            (
                "defer_reason_type",
                lambda diagnostic: diagnostic["recent_plans"][0].update(defer_reason={}),
                "Coordinator plan defer reason is unknown.",
            ),
            (
                "window_number_bound",
                lambda diagnostic: diagnostic["recent_plans"][0].update(window_start_seconds=10**1000),
                "Coordinator plan window is not finite numeric data.",
            ),
            (
                "unexpected_plan_field",
                lambda diagnostic: diagnostic["recent_plans"][0].update(private_identity="canary"),
                "Coordinator plan summary is malformed or contains unexpected fields.",
            ),
        )
        for case_name, mutate, expected_error in invalid_cases:
            invalid = arm("off")
            invalid_diagnostic = copy.deepcopy(value["coordinator_diagnostics"])
            mutate(invalid_diagnostic)
            invalid["coordinator_diagnostics"] = invalid_diagnostic
            with self.subTest(case=case_name):
                with self.assertRaises(runner.HighPreparationError) as error:
                    runner.validate_arm_report(invalid, expected_arm="off")
                self.assertEqual(str(error.exception), expected_error)

    def test_cache_inspection_diagnostics_are_optional_and_do_not_change_eligibility(self) -> None:
        legacy = arm("on", eligible=True)
        runner.validate_arm_report(legacy, expected_arm="on")
        self.assertTrue(legacy["eligible"])
        self.assertEqual(legacy["status"], "complete")

        value = arm("on", eligible=True)
        initial = {"state": "Missing", "reason": "NotCached", "checked_bytes": 0}
        final = {"state": "Readable", "reason": "None", "checked_bytes": 2**64 - 1}
        value["plans"][0].update(initial_inspection=initial, final_inspection=final)  # type: ignore[index]
        value["coordinator_diagnostics"] = {
            "admitted_plans": 1,
            "completed_plans": 1,
            "deferred_plans": 0,
            "requested_resource_ranges": 2,
            "readable_resource_ranges": 2,
            "deferred_resource_ranges": 0,
            "recent_plans": [{
                "plan_id": 1,
                "outcome": "Completed",
                "defer_reason": None,
                "window_start_seconds": 10.0,
                "window_end_seconds": 30.0,
                "requested_resource_ranges": 2,
                "readable_resource_ranges": 2,
                "deferred_resource_ranges": 0,
                "selected_span_count": 2,
                "initial_inspection": final,
                "final_inspection": initial,
            }],
            "projected_history_truncated": False,
            "source_history_completeness": "unknown",
        }
        runner.validate_arm_report(value, expected_arm="on")
        self.assertTrue(value["eligible"])
        self.assertEqual(value["status"], "complete")

        for state in runner.CACHE_INSPECTION_STATES:
            candidate = copy.deepcopy(value)
            candidate["plans"][0]["initial_inspection"]["state"] = state  # type: ignore[index]
            runner.validate_arm_report(candidate, expected_arm="on")
        for reason in runner.CACHE_INSPECTION_REASONS:
            candidate = copy.deepcopy(value)
            candidate["plans"][0]["initial_inspection"]["reason"] = reason  # type: ignore[index]
            runner.validate_arm_report(candidate, expected_arm="on")

        inconclusive = arm("on")
        inconclusive["coordinator_diagnostics"] = copy.deepcopy(value["coordinator_diagnostics"])
        runner.validate_arm_report(inconclusive, expected_arm="on")
        self.assertFalse(inconclusive["eligible"])
        self.assertEqual(inconclusive["status"], "inconclusive")

    def test_cache_inspection_diagnostics_reject_malformed_values_without_echo(self) -> None:
        invalid_cases = (
            ("null", None, "Cache inspection diagnostic is malformed."),
            ("list", [], "Cache inspection diagnostic is malformed."),
            ("missing_keys", {}, "Cache inspection diagnostic is malformed."),
            ("extra_key", {"state": "Missing", "reason": "NotCached", "checked_bytes": 0, "private": "canary"},
             "Cache inspection diagnostic is malformed."),
            ("unknown_state", {"state": "private-canary", "reason": "NotCached", "checked_bytes": 0},
             "Cache inspection diagnostic state or reason is unknown."),
            ("unknown_reason", {"state": "Missing", "reason": "private-canary", "checked_bytes": 0},
             "Cache inspection diagnostic state or reason is unknown."),
            ("bool", {"state": "Missing", "reason": "NotCached", "checked_bytes": True},
             "Cache inspection checked-byte count is outside its unsigned bound."),
            ("float", {"state": "Missing", "reason": "NotCached", "checked_bytes": 1.0},
             "Cache inspection checked-byte count is outside its unsigned bound."),
            ("negative", {"state": "Missing", "reason": "NotCached", "checked_bytes": -1},
             "Cache inspection checked-byte count is outside its unsigned bound."),
            ("overflow", {"state": "Missing", "reason": "NotCached", "checked_bytes": 2**64},
             "Cache inspection checked-byte count is outside its unsigned bound."),
        )
        for surface in ("selected", "recent"):
            for diagnostic in ("initial_inspection", "final_inspection"):
                for case_name, malformed, expected_error in invalid_cases:
                    with self.subTest(surface=surface, diagnostic=diagnostic, case=case_name):
                        value = arm("on", eligible=True)
                        if surface == "selected":
                            value["plans"][0][diagnostic] = malformed  # type: ignore[index]
                        else:
                            value["coordinator_diagnostics"] = {
                                "admitted_plans": 1,
                                "completed_plans": 0,
                                "deferred_plans": 1,
                                "requested_resource_ranges": 0,
                                "readable_resource_ranges": 0,
                                "deferred_resource_ranges": 0,
                                "recent_plans": [{
                                    "plan_id": 1,
                                    "outcome": "Deferred",
                                    "defer_reason": "GlobalJobLimit",
                                    "window_start_seconds": None,
                                    "window_end_seconds": None,
                                    "requested_resource_ranges": 0,
                                    "readable_resource_ranges": 0,
                                    "deferred_resource_ranges": 0,
                                    "selected_span_count": 0,
                                    diagnostic: malformed,
                                }],
                                "projected_history_truncated": False,
                                "source_history_completeness": "unknown",
                            }
                        with self.assertRaises(runner.HighPreparationError) as error:
                            runner.validate_arm_report(value, expected_arm="on")
                        self.assertEqual(str(error.exception), expected_error)
                        self.assertNotIn("private-canary", str(error.exception))

    def test_arm_contract_requires_the_approved_fixture_generation_timeout(self) -> None:
        self.assertEqual(runner.FIXTURE_GENERATION_TIMEOUT_SECONDS, 240)
        for invalid_value in (120, 480, 240.0, "240", True, None):
            with self.subTest(fixture_generation_timeout_seconds=invalid_value):
                value = arm("off")
                value["fixture_generation_timeout_seconds"] = invalid_value
                with self.assertRaises(runner.HighPreparationError):
                    runner.validate_arm_report(value, expected_arm="off")
        value = arm("off")
        del value["fixture_generation_timeout_seconds"]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="off")

    def test_arm_contract_rejects_mutated_player_controls(self) -> None:
        value = arm("on")
        value["native"]["seek_count"] = 1  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_arm_contract_rejects_logical_range_counts_as_transfer_claims(self) -> None:
        value = arm("on")
        value["plans"] = [{"selected_spans": [], "downloaded_bytes": 12}]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_eligible_on_requires_new_readable_recovery_coverage_and_origin_activity(self) -> None:
        value = arm("on", eligible=True)
        value["recovery_preparation"]["initial_missing_to_final_readable"] = False  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_eligible_on_does_not_recast_unknown_cache_state_as_missing(self) -> None:
        value = arm("on", eligible=True)
        value["recovery_preparation"]["selected_spans"][0]["before_read_state"] = "unknown"  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_eligible_on_requires_both_selected_audio_and_video_ranges(self) -> None:
        value = arm("on", eligible=True)
        video_only = value["recovery_preparation"]["selected_spans"][:1]  # type: ignore[index]
        value["recovery_preparation"]["selected_spans"] = video_only  # type: ignore[index]
        value["plans"][0]["selected_spans"] = video_only  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_eligible_on_rejects_plan_history_truncation_and_retention_mismatch(self) -> None:
        value = arm("on", eligible=True)
        value["plan_history_retention"]["truncated"] = True  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")
        value = arm("on", eligible=True)
        value["transfer_event_retention"]["origin_witnesses_retained"] = 0  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_eligible_on_requires_matching_reader_bound_player_ingress(self) -> None:
        value = arm("on", eligible=True)
        value["player_range_transfers"][0]["reader_id"] = "wrong-reader"  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_arm_report(value, expected_arm="on")

    def test_comparison_requires_fresh_sequential_arms_and_never_claims_causality(self) -> None:
        summary = runner.validate_comparison(arm("off"), arm("on", eligible=True))
        self.assertEqual(summary["comparison_status"], "eligible")
        self.assertEqual(summary["exclusive_attribution"], "not_proven")
        self.assertFalse(summary["causal_faster_selection_claim"])
        self.assertFalse(summary["latency_negative_evidence"])

    def test_recovery_measurements_report_latency_and_shared_extended_continuity(self) -> None:
        off, on = arm("off"), arm("on", eligible=True)
        off_measurement = recovery_measurement(third_observed=1_510.0)
        off_measurement["high_samples"][0]["observed_monotonic_seconds"] = 1_020.0  # type: ignore[index]
        off_measurement["high_samples"][1]["observed_monotonic_seconds"] = 1_030.0  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        on_measurement = recovery_measurement(third_observed=1_505.0)
        on["recovery_measurement"] = on_measurement
        comparison = runner.validate_comparison(off, on)
        measurement = comparison["recovery_measurements"]
        latency = measurement["latency"]
        self.assertEqual(latency["off"]["first_high_latency_seconds"], 20.0)
        self.assertEqual(latency["off"]["third_high_latency_seconds"], 510.0)
        self.assertEqual(latency["off_minus_on_third_high_latency_seconds"], 5.0)
        self.assertTrue(latency["confirmed_earlier"])
        self.assertEqual(measurement["continuity_early"]["status"], "available")
        self.assertEqual(measurement["continuity_early"]["window_seconds"], 60)
        extended = measurement["continuity_extended"]
        self.assertEqual(extended["window_seconds"], 520)
        self.assertEqual(extended["status"], "available")
        self.assertEqual(extended["off"]["in_window_samples"], 53)
        self.assertEqual(extended["off"]["nonplaying_observations"], 1)
        self.assertEqual(
            measurement["access_log_stalls"]["off"]["events"][1]["stalls"], None,
        )
        self.assertTrue(measurement["access_log_stalls"]["diagnostic_only"])
        self.assertEqual(comparison["comparison_status"], "eligible")

    def test_recovery_latency_slowdown_or_missing_recovery_is_not_confirmed_earlier(self) -> None:
        off, on = arm("off"), arm("on")
        off["recovery_measurement"] = recovery_measurement(third_observed=1_400.0)
        on["recovery_measurement"] = recovery_measurement(third_observed=1_500.0)
        slower = runner.validate_comparison(off, on)["recovery_measurements"]["latency"]
        self.assertFalse(slower["confirmed_earlier"])
        self.assertEqual(slower["off_minus_on_third_high_latency_seconds"], -100.0)
        del on["recovery_measurement"]
        missing = runner.validate_comparison(off, on)["recovery_measurements"]
        self.assertIsNone(missing["latency"]["confirmed_earlier"])
        self.assertEqual(missing["continuity_extended"]["status"], "unavailable")
        self.assertEqual(runner.validate_comparison(off, on)["comparison_status"], "inconclusive")

    def test_incomplete_invalid_and_truncated_measurements_are_unavailable(self) -> None:
        invalid_values = (True, -1.0, float("nan"), float("inf"), 10**1000)
        for invalid in invalid_values:
            off, on = arm("off"), arm("on")
            off["recovery_measurement"] = recovery_measurement(recovery=invalid)
            on["recovery_measurement"] = recovery_measurement()
            result = runner.validate_comparison(off, on)["recovery_measurements"]
            with self.subTest(recovery=repr(invalid)):
                self.assertEqual(result["latency"]["off"]["status"], "unavailable")
                self.assertIsNone(result["latency"]["confirmed_earlier"])

        off, on = arm("off"), arm("on")
        off_measurement = recovery_measurement(end_seconds=60)
        off_measurement["timeline"]["truncated"] = True  # type: ignore[index]
        off_measurement["high_samples"][2]["observed_monotonic_seconds"] = True  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        on["recovery_measurement"] = recovery_measurement(end_seconds=60)
        result = runner.validate_comparison(off, on)["recovery_measurements"]
        self.assertEqual(result["latency"]["off"]["status"], "unavailable")
        self.assertEqual(result["continuity_early"]["off"]["status"], "unavailable")
        self.assertEqual(result["continuity_extended"]["status"], "unavailable")
        self.assertEqual(result["access_log_stalls"]["off"]["status"], "available")

        off_measurement = recovery_measurement()
        off_measurement["high_samples"][0]["observed_monotonic_seconds"] = True  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        result = runner.validate_comparison(off, on)["recovery_measurements"]
        self.assertEqual(result["latency"]["off"]["status"], "unavailable")
        self.assertEqual(result["continuity_early"]["off"]["status"], "available")
        self.assertEqual(result["continuity_extended"]["status"], "unavailable")
        off_measurement["access_log"]["truncated"] = True  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        result = runner.validate_comparison(off, on)["recovery_measurements"]
        self.assertEqual(result["access_log_stalls"]["off"]["status"], "unavailable")

    def test_derived_latency_and_continuity_must_remain_finite_and_within_deadline(self) -> None:
        off, on = arm("off"), arm("on")
        off_measurement = recovery_measurement()
        off_measurement["high_samples"][2]["observed_monotonic_seconds"] = 1_721.0  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        on["recovery_measurement"] = recovery_measurement()
        result = runner.validate_comparison(off, on)["recovery_measurements"]
        self.assertEqual(result["latency"]["off"]["status"], "unavailable")
        self.assertIsNone(result["latency"]["confirmed_earlier"])

        recovery = 1e-320
        tiny_step = 5e-324
        timeline = [
            {"observed_monotonic_seconds": observed, "playhead_seconds": playhead,
             "time_control_status": "playing"}
            for observed, playhead in (
                (recovery / 2, 0.0), (recovery, 0.0), (recovery + tiny_step, 1.0),
                (recovery + 2 * tiny_step, 2.0), (recovery + 3 * tiny_step, 3.0),
                (recovery + 4 * tiny_step, 4.0), (recovery + 5 * tiny_step, 5.0),
                (recovery + 61.0, 6.0),
            )
        ]
        timeline_measurement = {"truncated": False, "samples": timeline}
        projected = runner._project_continuity(timeline_measurement, recovery, 60)
        self.assertEqual(projected["status"], "unavailable")

    def test_complete_timeline_regression_is_explicit_without_changing_eligibility(self) -> None:
        off, on = arm("off"), arm("on", eligible=True)
        off_measurement = recovery_measurement()
        off_measurement["timeline"]["samples"][4]["playhead_seconds"] = 19.0  # type: ignore[index]
        off["recovery_measurement"] = off_measurement
        on["recovery_measurement"] = recovery_measurement()
        comparison = runner.validate_comparison(off, on)
        self.assertEqual(comparison["recovery_measurements"]["continuity_early"]["off"]["status"], "regression")
        self.assertEqual(comparison["comparison_status"], "eligible")

    def test_ineligible_on_is_explicitly_inconclusive_not_latency_failure(self) -> None:
        summary = runner.validate_comparison(arm("off"), arm("on"))
        self.assertEqual(summary["comparison_status"], "inconclusive")
        self.assertFalse(summary["latency_negative_evidence"])
        self.assertEqual(runner.comparison_exit_status(summary["comparison_status"]), ("inconclusive", 2))

    def test_eligible_comparison_exit_is_only_for_a_valid_on_arm(self) -> None:
        summary = runner.validate_comparison(arm("off"), arm("on", eligible=True))
        self.assertEqual(runner.comparison_exit_status(summary["comparison_status"]), ("complete", 0))

    def test_comparison_rejects_reused_reader_or_session(self) -> None:
        off = arm("off")
        on = arm("on")
        on["reader"]["id"] = off["reader"]["id"]  # type: ignore[index]
        with self.assertRaises(runner.HighPreparationError):
            runner.validate_comparison(off, on)


if __name__ == "__main__":
    unittest.main()
