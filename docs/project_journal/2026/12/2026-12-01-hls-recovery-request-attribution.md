---
id: 20261201-hls-recovery-request-attribution
title: HLS Recovery Request Attribution
status: active
created: 2026-12-01
updated: 2026-12-02
branch: codex/hls-high-preparation-evidence-114
pr: https://github.com/Joey-Project/tvOS-net-player/pull/114
supersedes: []
superseded_by:
---

# HLS Recovery Request Attribution

## Design
- The LAN server owns origin-side quality preparation. Estimate whether the next high-quality segment can arrive before its playback deadline using recent origin goodput and first-byte latency. Protect the continuous near-term low-quality buffer first. When it is safe, high-quality preparation takes priority over distant low-quality prefetch; defer it if available bandwidth makes the deadline unattainable.
- Keep a single native player and default buffering. AVPlayer requests its chosen rendition and the server serves verified, ready bytes from that rendition unchanged. A low-quality request is not proof of a LAN bottleneck. Consider a short-lived, reader-specific low-quality hint only when repeated deadline misses on already-readable data can be distinguished from origin, storage, or queue delays.
- If a matching high-quality media request has already reached the server, first make its range (or the next useful, aligned segment) readable sooner. Reuse matching in-flight work under the existing identity and range checks. Do not fetch the same bytes twice or substitute lower-quality bytes under a high-quality URL. Do not invalidate the low-quality data that AVPlayer already buffered.

## Current State
- The fixed-signed baseline at `5328df3` established real origin transfers and a missing-to-readable ON preparation window, but no earlier decoded high frame in one OFF/ON comparison. That plan targeted media seconds 612-632; the first recovered high frame was at media second 536. These observations do not identify the player's first high media GET or prove a general regression.
- The observation slice separates recovery, first reader-bound high video media GET at LAN ingress, origin request and framed body emission, verified preparation completion, and first sampled high frame. AVFoundation switch events add optional player-side context; the callback observation time is not the HTTP-request start time.

## Experiment
- A credential-free fixed-signed macOS OFF/ON run completed both fresh 600-second arms under the existing 240-second fixture deadline and unchanged assertions. System mute was verified. ON qualified on one exact missing-to-readable preparation window with origin and player overlap witnesses.
- Times below are wall seconds after each arm's origin recovery; the requested windows are media seconds, not wall seconds.

| Milestone | OFF | ON |
| --- | ---: | ---: |
| AVPlayer switch-start callback, 320 to 640 wide | 439.325 | 440.960 |
| First exact high-video segment GET at LAN | 439.328 | 440.967 |
| Handler returned 206 headers | 439.340 | 440.980 |
| First 64 KiB origin body emitted | 439.433 | 441.071 |
| First observed decoded high frame | 493.386 | 444.030 |
| First requested high segment (media seconds) | 534-536 | 482-484 |
| First decoded high frame (media seconds) | 534.000 | 485.033 |

- ON showed high 49.356 seconds earlier but sent its first matched high GET 1.639 seconds later. The first emitted origin chunk only overlaps part of each first requested fragment; neither it nor response headers prove the full body reached AVPlayer. The ON first high frame was outside the first requested high segment.
- The qualifying ON plan covered media seconds 524.5-544.5, was admitted at +462.515 seconds, and was observed terminal/readable at +472.758 seconds. It could not have caused the first +444.030-second high frame. Retained coordinator history is not an exhaustive trace of every transfer. Do not attribute the difference to prewarming or claim it is reproducible.
- Both arms had zero nonplaying observations in the 60- and 510-second continuity projections. Coarse sampled playback cannot rule out a brief stall or black frame. This test was muted.

## Server-Only Recovery Check
- The Rust loopback test `real_small_playback_preparation_samples_enable_same_av_window` uses the production cache path and coordinator, with a test-only sampler and generated in-process timing updates. No player starts and no LAN media segment GET supplies the evidence.
- With the target missing and no measured supply, preparation defers as `MissingOriginSupply`. An injected high-video origin `503` does not produce a valid high-video sample or make the target readable.
- After the source recovers, two nonoverlapping SIDX media reads exercise actual HTTP `206`, identity validation, and the existing `PlaybackPreparation` lane. The 64 KiB logical request total expands to 128 KiB of observed origin bodies. The target is still missing immediately after sampling, then the unchanged coordinator makes both streams in the 20-40s target window readable.
- This proves server-side feasibility under the controlled source, not production probe cadence, cold-start bandwidth cost, client selection or faster display under real WAN conditions. The test does not add an autonomous production trigger.

## Production Probe Slice
- Autonomous origin sampling is off by default. Enable only on an isolated validation server with `--Cache:HlsOriginRecoveryProbe true`. An opted-in server may sample missing supply for a currently authorized, still-useful high-quality window after an accepted playback update. The existing protected continuous buffer, current reader/session generation, matching identity and verified media maps remain required. Fresh evidence of insufficient throughput still defers preparation.
- Sampling uses the existing preparation priority and single-flight cache path. Each batch is bounded to two logical reads of at most 32 KiB, 3 seconds, four Range attempts and 256 KiB of expanded requested origin spans, including cache-path retries. Its dedicated HTTP client does not follow redirects or send implicit retries. If a required startup request cannot fit the budget, it is rejected before sending. Cache hits, failed/partial transfers and unknown cache state are not recovery evidence. One sampling batch is allowed at a time across the server, with a 15-second cooldown after completion or cancellation.
- Re-run normal supply and deadline checks before full preparation. Keep the existing window selection, exact cache readiness, media byte identity, wire/API schemas and native player behavior unchanged.
- For native comparison, hold ordinary preparation on in both arms and vary only the probe. Record probe, first matching LAN GET, exact target readiness and decoded first high frame separately.

## Native Probe-Toggle Check
- Run the explicit origin-probe profile with the fixed signed probe/test paths, fresh fixtures, system mute, unchanged fault sequence, default native buffering and 600 seconds per arm. Keep the original whole-preparation OFF/ON profile separate.
- Check that OFF performs no probe and ON has real qualified recovery evidence. An eligible run is not by itself proof of faster upshift. Inspect independently measured first matching media GET, prepared-window relevance to that request and first decoded high frame, and comparable continuity before treating the result as a reason to advance the PR.
- Run `b705b9ddb0c04656b293db6fb0012d38` completed both fixed-signed, muted 600-second arms. The original runner exited 2 (`inconclusive`): ON observed 37 matching preparation candidates but could retain only 16. OFF retained 14 and completed. Both had regular preparation enabled; OFF made zero probe attempts and ON made one successfully qualified attempt. No PR update or automatic replay followed.
- From the raw arm reports, in wall seconds after source recovery: ON attempted at +0.055, completed its first high-origin body at +0.260, and recorded qualified supply at +0.291. The first exact high-media GET was +441.015 OFF vs +79.190 ON, and the first decoded high frame was +495.029 OFF vs +327.267 ON. This is a promising observation from one run, not validated acceleration.
- ON retained a plan for media seconds 352-372 with real origin and player overlap, missing-to-readable video and audio, and the first high frame at media second 368. The plan was admitted at +67.684 and observed readable at +80.007. The first matched LAN GET arrived at +79.190, so this record does not prove that the complete window was readable before the request or establish causal credit. Both arms showed zero nonplaying samples in the common 60- and 510-second projections; this sampling cannot rule out brief stalls or black frames.
- Use `reports/off.json` and `reports/on.json` as the primary artifacts for this run. The original experimental summary mislabeled the first high-origin request as LAN ingress and plan admission as qualified sample time. The runner-side projection is corrected separately without rewriting the original evidence.
- The explicit probe-toggle profile preserves the full captured matching-plan and recovery range histories for each arm. The test fails closed on a capture or artifact ceiling rather than scoring partial records. The production coordinator and legacy report contract remain unchanged.

## Next Steps
1. Compare both arms with the full-capture probe-toggle harness. Preserve independent missing-to-readable/identity, origin, player and continuity checks and the aggregate artifact limit. Keep readiness and actual client selection as separate success criteria.
2. If an exact high-media request arrives early in a subsequent trace but its bytes are late, inspect exact-range cache readiness and shared foreground work before adding downloads. Use the observed range/segment rather than inferring a relationship from event order alone.
3. Keep production policy unchanged until a follow-up isolates the delay. Retain only the diagnostics needed for that decision. Keep exact-head CI, GitHub Codex review, and independent artifact verification separate from the local experiment.

## Evidence
- [PR #114](https://github.com/Joey-Project/tvOS-net-player/pull/114), baseline `5328df3`: the first decoded high sample was 490.856 seconds after recovery in OFF and 495.118 seconds in ON. The coarse continuity samples do not exclude brief stalls or black frames; muted playback does not establish audible audio.
- Instrumented local run `75d5fd7aa46946188af983e1729c2d8f` retained bounded `reports/off.json`, `reports/on.json`, and `summary.json`. Worktree base `5328df3`; instrumented Rust source SHA-256 `68ad493375666e276edc59711ccb85e9c513eed963276a690ebafef68a865e79`, Swift probe source SHA-256 `7a7af3def5ef406b6cb88c9c6b26a14cc400fd26f809a58dac9a3e4648c48756`.
- Focused checks: 32 Rust helper tests on the same signed test binary, 92 Swift probe self-tests, and 30 Python runner tests. This is local diagnostic evidence, not hosted PR acceptance.
- The focused loopback test passed on source SHA-256 `80ac5266d13d873e6f9e2d67c69690219140299ba8f53b8cbe448ca322506373`. The post-recovery sample took about 62 ms on loopback, a descriptive observation rather than a deadline or WAN performance estimate.
- The opt-in slice passed the complete Rust package suite: 1,522 tests passed, with the six existing native/live opt-ins ignored. The coordinator fixture verifies default-off behavior, no sampling with insufficient buffer, and real source sampling followed by readable audio/video without a LAN media GET. No native probe-toggle comparison or deployment was performed.
- After formatting a config assertion and removing a redundant borrow in the earlier diagnostic, the workspace Rust formatter and Clippy checks passed, as did all 32 focused diagnostic helper tests.
