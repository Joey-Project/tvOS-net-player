import AVFoundation
import CoreVideo
import Darwin
import Foundation
import QuartzCore

private struct VideoSize: Equatable {
    let width: Int
    let height: Int
}

private func isCanonicalUUIDv4(_ value: String) -> Bool {
    guard value == value.lowercased(),
        let uuid = UUID(uuidString: value),
        uuid.uuidString.lowercased() == value
    else {
        return false
    }
    let bytes = Array(value.utf8)
    return bytes.count == 36 && bytes[14] == 0x34
        && [0x38, 0x39, 0x61, 0x62].contains(bytes[19])
}

private enum RecoveryObservationTrigger {
    static func isFreshEmptyRegularFile(at path: String) -> Bool {
        var pathInfo = stat()
        guard lstat(path, &pathInfo) == 0, (pathInfo.st_mode & S_IFMT) == S_IFREG, pathInfo.st_size == 0
        else {
            return false
        }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        var openedInfo = stat()
        guard fstat(descriptor, &openedInfo) == 0, (openedInfo.st_mode & S_IFMT) == S_IFREG,
            openedInfo.st_size == 0, openedInfo.st_dev == pathInfo.st_dev,
            openedInfo.st_ino == pathInfo.st_ino
        else {
            return false
        }
        return true
    }

    static func runSelfTest() throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("probe-trigger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = directory.appendingPathComponent("empty")
        let nonempty = directory.appendingPathComponent("nonempty")
        let link = directory.appendingPathComponent("link")
        guard FileManager.default.createFile(atPath: empty.path, contents: Data()),
            FileManager.default.createFile(atPath: nonempty.path, contents: Data([1]))
        else {
            throw ProbeFailure(phase: "self_test", domain: "RecoveryObservationTrigger", code: 1)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: empty)
        guard isFreshEmptyRegularFile(at: empty.path),
            !isFreshEmptyRegularFile(at: nonempty.path),
            !isFreshEmptyRegularFile(at: link.path),
            !isFreshEmptyRegularFile(at: directory.appendingPathComponent("missing").path)
        else {
            throw ProbeFailure(phase: "self_test", domain: "RecoveryObservationTrigger", code: 2)
        }
        return ["recovery_trigger_accepts_only_same_identity_empty_regular_file"]
    }
}

private enum LoadedTimeRangeDiagnostics {
    static let maximumObservations = 8

    static func observation(startSeconds: Double, durationSeconds: Double) -> [String: Double]? {
        let endSeconds = startSeconds + durationSeconds
        guard startSeconds.isFinite, startSeconds >= 0,
            durationSeconds.isFinite, durationSeconds >= 0,
            endSeconds.isFinite
        else {
            return nil
        }
        return [
            "start_seconds": startSeconds,
            "duration_seconds": durationSeconds,
            "end_seconds": endSeconds,
        ]
    }

    static func snapshot(_ ranges: [CMTimeRange]) -> [String: Any] {
        var observations: [[String: Double]] = []
        var invalidCount = 0
        var validCount = 0

        for range in ranges {
            let start = CMTimeGetSeconds(range.start)
            let duration = CMTimeGetSeconds(range.duration)
            guard let value = observation(startSeconds: start, durationSeconds: duration) else {
                invalidCount += 1
                continue
            }
            validCount += 1
            if observations.count < maximumObservations {
                observations.append(value)
            }
        }

        return [
            "observations": observations,
            "source_count": ranges.count,
            "valid_count": validCount,
            "invalid_count": invalidCount,
            "truncated": validCount > maximumObservations,
        ]
    }

    static func runSelfTest() throws -> [String] {
        let invalidRanges = [
            observation(startSeconds: .nan, durationSeconds: 1),
            observation(startSeconds: .infinity, durationSeconds: 1),
            observation(startSeconds: -1, durationSeconds: 1),
            observation(startSeconds: 1, durationSeconds: -.infinity),
            observation(startSeconds: 1, durationSeconds: -1),
            observation(startSeconds: Double.greatestFiniteMagnitude, durationSeconds: Double.greatestFiniteMagnitude),
        ]
        guard invalidRanges.allSatisfy({ $0 == nil }) else {
            throw ProbeFailure(phase: "self_test", domain: "LoadedTimeRangeDiagnostics", code: 1)
        }

        let ranges = (0..<maximumObservations + 2).map { index in
            CMTimeRange(
                start: CMTime(seconds: Double(index), preferredTimescale: 600),
                duration: CMTime(seconds: 1, preferredTimescale: 600)
            )
        }
        let snapshot = snapshot(ranges)
        guard (snapshot["observations"] as? [[String: Double]])?.count == maximumObservations,
            snapshot["source_count"] as? Int == maximumObservations + 2,
            snapshot["valid_count"] as? Int == maximumObservations + 2,
            snapshot["invalid_count"] as? Int == 0,
            snapshot["truncated"] as? Bool == true
        else {
            throw ProbeFailure(phase: "self_test", domain: "LoadedTimeRangeDiagnostics", code: 2)
        }
        return [
            "loaded_time_ranges_reject_invalid_nonfinite_negative_and_overflow_values",
            "loaded_time_ranges_cap_observations_and_report_truncation_counts",
        ]
    }
}

private struct PlaybackTimelineDiagnostics {
    static let sampleIntervalSeconds = 10.0
    static let maximumSamples = 96

    private(set) var samples: [[String: Any]] = []
    private(set) var truncated = false

    private var lastElapsedSeconds: Double?
    private var lastMonotonicSeconds: Double?

    static func loadedEndSeconds(playheadSeconds: Double, ranges: [CMTimeRange]) -> Double? {
        guard playheadSeconds.isFinite, playheadSeconds >= 0 else { return nil }
        let intervals = ranges.compactMap { range -> (start: Double, end: Double)? in
            let start = CMTimeGetSeconds(range.start)
            let duration = CMTimeGetSeconds(range.duration)
            guard
                let interval = LoadedTimeRangeDiagnostics.observation(
                    startSeconds: start,
                    durationSeconds: duration
                )
            else {
                return nil
            }
            return (interval["start_seconds"]!, interval["end_seconds"]!)
        }.sorted { $0.start < $1.start }

        let containing = intervals.filter { $0.start <= playheadSeconds && playheadSeconds <= $0.end }
        guard var end = containing.map({ $0.end }).max() else {
            return nil
        }
        for interval in intervals where interval.start > playheadSeconds {
            guard interval.start <= end else { break }
            end = max(end, interval.end)
        }
        return end
    }

    mutating func record(
        elapsedSeconds: Double,
        observedMonotonicSeconds: Double,
        playheadSeconds: Double?,
        ranges: [CMTimeRange],
        decodedWidth: Int?,
        decodedHeight: Int?,
        timeControlStatus: String,
        indicatedBitrate: Double?,
        force: Bool = false
    ) {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0,
            observedMonotonicSeconds.isFinite, observedMonotonicSeconds > 0,
            lastElapsedSeconds.map({ elapsedSeconds >= $0 }) ?? true,
            lastMonotonicSeconds.map({ observedMonotonicSeconds >= $0 }) ?? true,
            lastMonotonicSeconds != observedMonotonicSeconds,
            shouldRecord(at: elapsedSeconds, force: force)
        else {
            return
        }
        guard samples.count < Self.maximumSamples else {
            truncated = true
            lastElapsedSeconds = elapsedSeconds
            lastMonotonicSeconds = observedMonotonicSeconds
            return
        }

        let validPlayhead = playheadSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let loadedEnd = validPlayhead.flatMap { Self.loadedEndSeconds(playheadSeconds: $0, ranges: ranges) }
        let validWidth = decodedWidth.flatMap { $0 > 0 ? $0 : nil }
        let validHeight = decodedHeight.flatMap { $0 > 0 ? $0 : nil }
        let validBitrate = indicatedBitrate.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        samples.append([
            "elapsed_seconds": elapsedSeconds,
            "observed_monotonic_seconds": observedMonotonicSeconds,
            "playhead_seconds": validPlayhead as Any? ?? NSNull(),
            "loaded_end_seconds": loadedEnd as Any? ?? NSNull(),
            "buffered_ahead_seconds": validPlayhead.flatMap { playhead in
                loadedEnd.map { max(0, $0 - playhead) }
            } as Any? ?? NSNull(),
            "decoded_width": validWidth as Any? ?? NSNull(),
            "decoded_height": validHeight as Any? ?? NSNull(),
            "time_control_status": ["paused", "waiting", "playing"].contains(timeControlStatus)
                ? timeControlStatus
                : "other",
            "indicated_bitrate": validBitrate as Any? ?? NSNull(),
        ])
        lastElapsedSeconds = elapsedSeconds
        lastMonotonicSeconds = observedMonotonicSeconds
    }

    func shouldRecord(at elapsedSeconds: Double, force: Bool = false) -> Bool {
        if force { return true }
        guard let lastElapsedSeconds else { return true }
        return elapsedSeconds - lastElapsedSeconds >= Self.sampleIntervalSeconds
    }

    var json: [String: Any] {
        [
            "sample_interval_seconds": Self.sampleIntervalSeconds,
            "maximum_samples": Self.maximumSamples,
            "truncated": truncated,
            "samples": samples,
        ]
    }

    static func runSelfTest() throws -> [String] {
        var recorder = PlaybackTimelineDiagnostics()
        func ranges(_ pairs: [(Double, Double)]) -> [CMTimeRange] {
            pairs.map { start, end in
                CMTimeRange(
                    start: CMTime(seconds: start, preferredTimescale: 600),
                    duration: CMTime(seconds: end - start, preferredTimescale: 600)
                )
            }
        }

        let contiguousEnd = loadedEndSeconds(
            playheadSeconds: 3,
            ranges: ranges([(0, 2), (1.5, 4), (4, 5), (8, 10)]) + [
                CMTimeRange(start: .invalid, duration: CMTime(seconds: 2, preferredTimescale: 600))
            ]
        )
        guard contiguousEnd == 5,
            loadedEndSeconds(playheadSeconds: 6, ranges: ranges([(0, 5), (8, 10)])) == nil,
            loadedEndSeconds(playheadSeconds: .infinity, ranges: ranges([(0, 5)])) == nil
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackTimelineDiagnostics", code: 1)
        }

        let emptyRanges: [CMTimeRange] = []
        recorder.record(
            elapsedSeconds: 0, observedMonotonicSeconds: 100, playheadSeconds: .nan,
            ranges: emptyRanges, decodedWidth: nil, decodedHeight: nil, timeControlStatus: "unexpected",
            indicatedBitrate: .infinity
        )
        recorder.record(
            elapsedSeconds: 9.9, observedMonotonicSeconds: 109.9, playheadSeconds: 2,
            ranges: emptyRanges, decodedWidth: 1920, decodedHeight: 1080,
            timeControlStatus: "playing", indicatedBitrate: 1_000
        )
        guard recorder.samples.count == 1 else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackTimelineDiagnostics", code: 2)
        }
        recorder.record(
            elapsedSeconds: 10, observedMonotonicSeconds: 110, playheadSeconds: 2,
            ranges: ranges([(0, 3), (8, 9)]), decodedWidth: 1920, decodedHeight: 1080,
            timeControlStatus: "playing", indicatedBitrate: 1_000
        )
        recorder.record(
            elapsedSeconds: 10, observedMonotonicSeconds: 110, playheadSeconds: 2,
            ranges: emptyRanges, decodedWidth: nil, decodedHeight: nil, timeControlStatus: "paused",
            indicatedBitrate: nil, force: true
        )
        let sample = recorder.samples.last ?? [:]
        guard recorder.samples.count == 2,
            sample["loaded_end_seconds"] as? Double == 3,
            sample["buffered_ahead_seconds"] as? Double == 1,
            sample["time_control_status"] as? String == "playing"
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackTimelineDiagnostics", code: 3)
        }

        for index in 1...Self.maximumSamples {
            recorder.record(
                elapsedSeconds: 10 + Double(index) * 10,
                observedMonotonicSeconds: 110 + Double(index) * 10,
                playheadSeconds: nil, ranges: emptyRanges, decodedWidth: nil, decodedHeight: nil,
                timeControlStatus: "paused", indicatedBitrate: nil
            )
        }
        let json = recorder.json
        let encoded = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let decoded = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let encodedSamples = decoded?["samples"] as? [[String: Any]]
        let first = encodedSamples?.first
        guard recorder.samples.count == Self.maximumSamples, recorder.truncated,
            decoded?["sample_interval_seconds"] as? Double == 10,
            decoded?["maximum_samples"] as? Int == Self.maximumSamples,
            decoded?["truncated"] as? Bool == true,
            encodedSamples?.count == Self.maximumSamples,
            first?["elapsed_seconds"] as? Double == 0,
            first?["observed_monotonic_seconds"] as? Double == 100,
            first?["playhead_seconds"] is NSNull,
            first?["loaded_end_seconds"] is NSNull,
            first?["buffered_ahead_seconds"] is NSNull,
            first?["decoded_width"] is NSNull,
            first?["decoded_height"] is NSNull,
            first?["indicated_bitrate"] is NSNull,
            first?["time_control_status"] as? String == "other"
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackTimelineDiagnostics", code: 4)
        }
        return [
            "playback_timeline_samples_at_interval_and_bounds_storage_with_truncation",
            "playback_timeline_rejects_nonfinite_values_and_preserves_null_json_fields",
            "playback_timeline_buffer_end_merges_overlaps_but_not_disjoint_ranges",
        ]
    }
}

private final class RenditionSwitchMetricsRecorder: @unchecked Sendable {
    static let maximumEvents = 64

    private let lock = NSLock()
    private var observationStarted = false
    private var unavailable = false
    private var streamErrorCount = 0
    private var startsCount = 0
    private var completionsCount = 0
    private var droppedCount = 0
    private var events: [[String: Any]] = []

    func markStarted() {
        lock.lock()
        observationStarted = true
        lock.unlock()
    }

    func markUnavailable() {
        lock.lock()
        observationStarted = true
        unavailable = true
        lock.unlock()
    }

    func markStreamError() {
        lock.lock()
        streamErrorCount += 1
        lock.unlock()
    }

    func append(_ event: [String: Any], kind: String) {
        lock.lock()
        if kind == "switch_start" {
            startsCount += 1
        } else {
            completionsCount += 1
        }
        if events.count < Self.maximumEvents {
            var boundedEvent = event
            boundedEvent["sequence"] = startsCount + completionsCount
            events.append(boundedEvent)
        } else {
            droppedCount += 1
        }
        lock.unlock()
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let totalCount = startsCount + completionsCount
        let status: String
        if !observationStarted {
            status = "not_started"
        } else if droppedCount > 0 {
            status = "truncated"
        } else if unavailable || (streamErrorCount > 0 && totalCount == 0) {
            status = "unavailable"
        } else if totalCount == 0 {
            status = "no_events"
        } else if streamErrorCount > 0 || startsCount == 0 || completionsCount == 0 {
            status = "partial"
        } else {
            status = "observed"
        }
        return [
            "schema_version": 1,
            "status": status,
            "clock": "CLOCK_MONOTONIC",
            "starts_count": startsCount,
            "completions_count": completionsCount,
            "stream_error_count": streamErrorCount,
            "events": events,
            "truncated": droppedCount > 0,
            "dropped_count": droppedCount,
        ]
    }

    static func makeEvent(
        kind: String,
        mediaTimeSeconds: Double?,
        callbackMonotonicSeconds: Double?,
        fromBitrate: Double?,
        fromSize: CGSize?,
        toBitrate: Double?,
        toSize: CGSize?,
        didSucceed: Bool?
    ) -> [String: Any] {
        func finitePositive(_ value: Double?) -> Any {
            guard let value, value.isFinite, value > 0 else { return NSNull() }
            return value
        }

        func dimension(_ value: CGFloat?) -> Any {
            guard let value, value.isFinite, value > 0, value < CGFloat(Int.max) else { return NSNull() }
            return Int(value.rounded())
        }

        let validMediaTime = mediaTimeSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let validCallbackTime = callbackMonotonicSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return [
            "kind": kind,
            "media_time_seconds": validMediaTime as Any? ?? NSNull(),
            "callback_monotonic_seconds": validCallbackTime as Any? ?? NSNull(),
            "from_bitrate_bps": finitePositive(fromBitrate),
            "to_bitrate_bps": finitePositive(toBitrate),
            "from_width": dimension(fromSize?.width),
            "from_height": dimension(fromSize?.height),
            "to_width": dimension(toSize?.width),
            "to_height": dimension(toSize?.height),
            "did_succeed": didSucceed as Any? ?? NSNull(),
        ]
    }

    static func runSelfTest() throws -> [String] {
        let normalized = makeEvent(
            kind: "switch_start",
            mediaTimeSeconds: .nan,
            callbackMonotonicSeconds: -1,
            fromBitrate: -1,
            fromSize: CGSize(width: 0, height: CGFloat.infinity),
            toBitrate: 2_500_000,
            toSize: CGSize(width: 1280, height: 720),
            didSucceed: nil
        )
        guard normalized["media_time_seconds"] is NSNull,
            normalized["callback_monotonic_seconds"] is NSNull,
            normalized["from_bitrate_bps"] is NSNull,
            normalized["from_width"] is NSNull,
            normalized["from_height"] is NSNull,
            normalized["to_bitrate_bps"] as? Double == 2_500_000,
            normalized["to_width"] as? Int == 1280,
            normalized["to_height"] as? Int == 720,
            normalized["did_succeed"] is NSNull
        else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 1)
        }

        let empty = RenditionSwitchMetricsRecorder()
        empty.markStarted()
        guard empty.snapshot()["status"] as? String == "no_events" else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 2)
        }

        let partial = RenditionSwitchMetricsRecorder()
        partial.markStarted()
        partial.append(normalized, kind: "switch_start")
        guard partial.snapshot()["status"] as? String == "partial" else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 3)
        }

        let unavailable = RenditionSwitchMetricsRecorder()
        unavailable.markUnavailable()
        guard unavailable.snapshot()["status"] as? String == "unavailable" else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 4)
        }

        let observed = RenditionSwitchMetricsRecorder()
        observed.markStarted()
        observed.append(normalized, kind: "switch_start")
        observed.append(normalized, kind: "switch_complete")
        guard observed.snapshot()["status"] as? String == "observed" else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 5)
        }

        let bounded = RenditionSwitchMetricsRecorder()
        bounded.markStarted()
        for _ in 0...Self.maximumEvents {
            bounded.append(normalized, kind: "switch_complete")
        }
        let boundedSnapshot = bounded.snapshot()
        guard boundedSnapshot["status"] as? String == "truncated",
            boundedSnapshot["completions_count"] as? Int == Self.maximumEvents + 1,
            (boundedSnapshot["events"] as? [[String: Any]])?.count == Self.maximumEvents,
            boundedSnapshot["truncated"] as? Bool == true,
            boundedSnapshot["dropped_count"] as? Int == 1
        else {
            throw ProbeFailure(phase: "self_test", domain: "RenditionSwitchMetrics", code: 6)
        }
        return [
            "rendition_switch_metrics_sanitize_nonfinite_and_unavailable_fields",
            "rendition_switch_metrics_report_empty_partial_unavailable_and_observed_states",
            "rendition_switch_metrics_bound_events_and_report_truncation",
        ]
    }
}

@available(macOS 15.0, *)
private func renditionSwitchEventRecord(
    kind: String,
    mediaTime: CMTime,
    fromVariant: AVAssetVariant?,
    toVariant: AVAssetVariant,
    didSucceed: Bool?
) -> [String: Any] {
    let mediaSeconds = CMTimeGetSeconds(mediaTime)
    let callbackSeconds = try? monotonicClockSeconds()
    return RenditionSwitchMetricsRecorder.makeEvent(
        kind: kind,
        mediaTimeSeconds: mediaSeconds,
        callbackMonotonicSeconds: callbackSeconds,
        fromBitrate: fromVariant?.peakBitRate,
        fromSize: fromVariant?.videoAttributes?.presentationSize,
        toBitrate: toVariant.peakBitRate,
        toSize: toVariant.videoAttributes?.presentationSize,
        didSucceed: didSucceed
    )
}

private struct ProbeOptions {
    let url: URL
    let duration: TimeInterval
    let deadline: TimeInterval
    let validateOnly: Bool
    let highPreparationContinuous: Bool
    let readerID: String?
    let controlDirectory: String?
    let expectedVideoSizes: [VideoSize]
    let readyMarkerPath: String?
    let badHighTriggerPath: String?
    let recoveryObservationTriggerPath: String?
    let minimumSteadyPlaySeconds: TimeInterval?
    let controlsAfterVideoSizeExpectations: Bool

    static func parse(_ arguments: [String]) throws -> ProbeOptions {
        var urlValue: String?
        var duration = 60.0
        var deadline = 120.0
        var validateOnly = false
        var highPreparationContinuous = false
        var readerID: String?
        var controlDirectory: String?
        var expectedVideoSizes: [VideoSize]?
        var readyMarkerPath: String?
        var badHighTriggerPath: String?
        var recoveryObservationTriggerPath: String?
        var minimumSteadyPlaySeconds: TimeInterval?
        var controlsAfterVideoSizeExpectations = false
        var index = 0

        while index < arguments.count {
            let option = arguments[index]
            if option == "--validate-only" {
                guard !validateOnly else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                validateOnly = true
                index += 1
                continue
            }
            if option == "--controls-after-video-size-expectations" {
                guard !controlsAfterVideoSizeExpectations else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                controlsAfterVideoSizeExpectations = true
                index += 1
                continue
            }
            if option == "--high-preparation-continuous" {
                guard !highPreparationContinuous else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                highPreparationContinuous = true
                index += 1
                continue
            }
            guard index + 1 < arguments.count else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 1)
            }
            let value = arguments[index + 1]
            switch option {
            case "--url":
                guard urlValue == nil else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                urlValue = value
            case "--duration":
                guard let parsed = Double(value), parsed.isFinite, (30...600).contains(parsed) else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 3)
                }
                duration = parsed
            case "--deadline":
                guard let parsed = Double(value), parsed.isFinite, (15...900).contains(parsed) else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 4)
                }
                deadline = parsed
            case "--reader-id":
                guard readerID == nil else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                readerID = value
            case "--control-directory":
                guard controlDirectory == nil, value.hasPrefix("/"), !value.isEmpty else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 13)
                }
                controlDirectory = value
            case "--expect-video-sizes":
                guard expectedVideoSizes == nil else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 2)
                }
                expectedVideoSizes = try parseVideoSizes(value)
            case "--ready-marker":
                guard readyMarkerPath == nil, value.hasPrefix("/"), !value.isEmpty else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 9)
                }
                readyMarkerPath = value
            case "--bad-high-trigger":
                guard badHighTriggerPath == nil, value.hasPrefix("/"), !value.isEmpty else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 15)
                }
                badHighTriggerPath = value
            case "--recovery-observation-trigger":
                guard recoveryObservationTriggerPath == nil, value.hasPrefix("/"), !value.isEmpty else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 11)
                }
                recoveryObservationTriggerPath = value
            case "--minimum-steady-play-seconds":
                guard minimumSteadyPlaySeconds == nil,
                    let parsed = Double(value), parsed.isFinite, parsed >= 0
                else {
                    throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 12)
                }
                minimumSteadyPlaySeconds = parsed
            default:
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 5)
            }
            index += 2
        }

        guard let urlValue, let components = URLComponents(string: urlValue),
            let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
            components.host != nil, components.user == nil, components.password == nil,
            components.fragment == nil,
            let url = components.url, isLANHost(components.host ?? "")
        else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 6)
        }
        if highPreparationContinuous {
            guard duration == 600, deadline == 720,
                let readerID, isCanonicalUUIDv4(readerID),
                controlDirectory != nil,
                expectedVideoSizes == [
                    VideoSize(width: 640, height: 360),
                    VideoSize(width: 320, height: 180),
                    VideoSize(width: 640, height: 360),
                ],
                !controlsAfterVideoSizeExpectations,
                readyMarkerPath != nil,
                minimumSteadyPlaySeconds == nil
            else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 13)
            }
            let queryItems = components.queryItems ?? []
            guard queryItems.count == 1,
                queryItems[0].name == "playback_reader",
                queryItems[0].value == readerID
            else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 14)
            }
        } else {
            guard components.query == nil, readerID == nil, controlDirectory == nil else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 6)
            }
        }
        guard deadline >= duration + 15 else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 7)
        }
        guard readyMarkerPath == nil || expectedVideoSizes != nil else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 9)
        }
        guard recoveryObservationTriggerPath == nil || expectedVideoSizes != nil else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 11)
        }
        if highPreparationContinuous,
            (badHighTriggerPath == nil) != (recoveryObservationTriggerPath == nil)
        {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 15)
        }
        if badHighTriggerPath != nil {
            guard readyMarkerPath != nil, recoveryObservationTriggerPath != nil,
                expectedVideoSizes == [
                    VideoSize(width: 640, height: 360), VideoSize(width: 320, height: 180),
                ]
                    || expectedVideoSizes == [
                        VideoSize(width: 640, height: 360),
                        VideoSize(width: 320, height: 180),
                        VideoSize(width: 640, height: 360),
                    ]
            else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 15)
            }
        }
        guard
            !controlsAfterVideoSizeExpectations
                || (expectedVideoSizes != nil && duration > 30)
        else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 10)
        }
        guard
            (recoveryObservationTriggerPath == nil && minimumSteadyPlaySeconds == nil)
                || (highPreparationContinuous && minimumSteadyPlaySeconds == nil)
                || (controlsAfterVideoSizeExpectations
                    && (minimumSteadyPlaySeconds ?? 0) <= duration - VideoSizePhasePolicy.controlReserveSeconds)
        else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 12)
        }

        return ProbeOptions(
            url: url,
            duration: duration,
            deadline: deadline,
            validateOnly: validateOnly,
            highPreparationContinuous: highPreparationContinuous,
            readerID: readerID,
            controlDirectory: controlDirectory,
            expectedVideoSizes: expectedVideoSizes ?? [],
            readyMarkerPath: readyMarkerPath,
            badHighTriggerPath: badHighTriggerPath,
            recoveryObservationTriggerPath: recoveryObservationTriggerPath,
            minimumSteadyPlaySeconds: minimumSteadyPlaySeconds,
            controlsAfterVideoSizeExpectations: controlsAfterVideoSizeExpectations
        )
    }

    private static func parseVideoSizes(_ value: String) throws -> [VideoSize] {
        let entries = value.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...8).contains(entries.count) else {
            throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 8)
        }
        var sizes: [VideoSize] = []
        for entry in entries {
            let dimensions = entry.split(separator: "x", omittingEmptySubsequences: false)
            guard dimensions.count == 2,
                dimensions.allSatisfy({ part in
                    !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
                }),
                let width = Int(String(dimensions[0])), (1...8192).contains(width),
                let height = Int(String(dimensions[1])), (1...8192).contains(height)
            else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 8)
            }
            let size = VideoSize(width: width, height: height)
            guard sizes.last != size else {
                throw ProbeFailure(phase: "cli", domain: "ProbeCLI", code: 8)
            }
            sizes.append(size)
        }
        return sizes
    }

    private static func isLANHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if normalized == "localhost" || normalized.hasSuffix(".localhost") || normalized.hasSuffix(".local") {
            return true
        }

        var address4 = in_addr()
        if normalized.withCString({ inet_pton(AF_INET, $0, &address4) }) == 1 {
            let value = UInt32(bigEndian: address4.s_addr)
            return (value >> 24 == 10)
                || (value >> 20 == 0xAC1)
                || (value >> 16 == 0xC0A8)
                || (value >> 16 == 0xA9FE)
                || (value >> 24 == 127)
        }

        var address6 = in6_addr()
        if normalized.withCString({ inet_pton(AF_INET6, $0, &address6) }) == 1 {
            let bytes = withUnsafeBytes(of: address6) { Array($0) }
            return bytes.prefix(15).allSatisfy { $0 == 0 } && bytes.last == 1
                || (bytes[0] & 0xFE) == 0xFC
                || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)
        }
        return false
    }

    @MainActor
    static func runSelfTest() throws -> [String: Any] {
        var passed: [String] = []

        func accept(_ name: String, url: String, duration: Double = 60, deadline: Double = 120) throws {
            let options = try parse([
                "--url", url,
                "--duration", String(duration),
                "--deadline", String(deadline),
                "--validate-only",
            ])
            guard options.validateOnly, options.duration == duration, options.deadline == deadline,
                options.url.scheme == "http" || options.url.scheme == "https",
                isLANHost(options.url.host ?? ""), options.url.user == nil, options.url.password == nil,
                options.url.query == nil, options.url.fragment == nil
            else {
                throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 1)
            }
            passed.append(name)
        }

        func reject(_ name: String, arguments: [String], expectedCode: Int) throws {
            do {
                _ = try parse(arguments)
            } catch let failure as ProbeFailure {
                guard failure.phase == "cli", failure.code == expectedCode else {
                    throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 2)
                }
                passed.append(name)
                return
            }
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 3)
        }

        try accept("ipv4_loopback", url: "http://127.0.0.1/live.m3u8")
        try accept("ipv6_loopback", url: "http://[::1]/live.m3u8")
        try accept("ipv4_private_10", url: "http://10.23.4.5/live.m3u8")
        try accept("ipv4_private_172", url: "http://172.20.4.5/live.m3u8")
        try accept("ipv4_private_192", url: "http://192.168.4.5/live.m3u8")
        try accept("ipv4_link_local", url: "http://169.254.4.5/live.m3u8")
        try accept("ipv6_unique_local", url: "http://[fd12:3456::1]/live.m3u8")
        try accept("ipv6_link_local", url: "http://[fe80::1]/live.m3u8")
        try accept("local_hostname", url: "http://media.local/live.m3u8")
        try accept("minimum_duration_deadline", url: "http://localhost/live.m3u8", duration: 30, deadline: 45)
        try accept("custom_duration_deadline", url: "https://localhost/live.m3u8", duration: 300, deadline: 360)
        let readerID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let highPreparationArguments = [
            "--url", "http://127.0.0.1/hls/session/master.m3u8?playback_reader=" + readerID,
            "--duration", "600",
            "--deadline", "720",
            "--expect-video-sizes", "640x360,320x180,640x360",
            "--ready-marker", "/tmp/high-preparation-decoder-ready.json",
            "--reader-id", readerID,
            "--control-directory", "/tmp/high-preparation-control",
            "--high-preparation-continuous",
        ]
        let highPreparationOptions = try parse(highPreparationArguments + ["--validate-only"])
        guard highPreparationOptions.highPreparationContinuous,
            highPreparationOptions.readerID == readerID,
            highPreparationOptions.controlDirectory == "/tmp/high-preparation-control",
            highPreparationOptions.readyMarkerPath == "/tmp/high-preparation-decoder-ready.json",
            highPreparationOptions.duration == 600, highPreparationOptions.deadline == 720
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 8)
        }
        passed.append("high_preparation_mode_requires_bound_reader_and_fixed_phase_limits")
        let phasedHighPreparationOptions = try parse(
            highPreparationArguments + [
                "--bad-high-trigger", "/tmp/bad-high.trigger",
                "--recovery-observation-trigger", "/tmp/recovery.trigger",
                "--validate-only",
            ])
        guard phasedHighPreparationOptions.highPreparationContinuous,
            phasedHighPreparationOptions.readerID == readerID,
            phasedHighPreparationOptions.controlDirectory == "/tmp/high-preparation-control",
            phasedHighPreparationOptions.readyMarkerPath == "/tmp/high-preparation-decoder-ready.json",
            phasedHighPreparationOptions.badHighTriggerPath == "/tmp/bad-high.trigger",
            phasedHighPreparationOptions.recoveryObservationTriggerPath == "/tmp/recovery.trigger",
            phasedHighPreparationOptions.expectedVideoSizes == [
                VideoSize(width: 640, height: 360),
                VideoSize(width: 320, height: 180),
                VideoSize(width: 640, height: 360),
            ],
            phasedHighPreparationOptions.duration == 600, phasedHighPreparationOptions.deadline == 720
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 18)
        }
        passed.append("high_preparation_continuous_accepts_paired_phase_triggers")
        try reject(
            "high_preparation_reader_query_must_match_argument",
            arguments: [
                "--url",
                "http://127.0.0.1/hls/session/master.m3u8?playback_reader=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
                "--duration", "600",
                "--deadline", "720",
                "--expect-video-sizes", "640x360,320x180,640x360",
                "--ready-marker", "/tmp/high-preparation-decoder-ready.json",
                "--reader-id", readerID,
                "--control-directory", "/tmp/high-preparation-control",
                "--high-preparation-continuous",
            ],
            expectedCode: 14
        )
        for (name, triggerArguments) in [
            (
                "high_preparation_continuous_rejects_bad_high_only",
                ["--bad-high-trigger", "/tmp/bad-high.trigger"]
            ),
            (
                "high_preparation_continuous_rejects_recovery_only",
                ["--recovery-observation-trigger", "/tmp/recovery.trigger"]
            ),
        ] {
            try reject(
                name,
                arguments: highPreparationArguments + triggerArguments,
                expectedCode: 15
            )
        }
        let sizeOptions = try parse([
            "--url", "http://192.168.1.8/live.m3u8",
            "--expect-video-sizes", "1920x1080,1280x720,1920x1080",
        ])
        guard
            sizeOptions.expectedVideoSizes == [
                VideoSize(width: 1920, height: 1080),
                VideoSize(width: 1280, height: 720),
                VideoSize(width: 1920, height: 1080),
            ]
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 4)
        }
        passed.append("video_size_expectations_parse_ordered_high_low_high")
        let markerOptions = try parse([
            "--url", "http://192.168.1.8/live.m3u8",
            "--duration", "130",
            "--deadline", "175",
            "--expect-video-sizes", "640x360,320x180,640x360",
            "--ready-marker", "/tmp/ready.json",
            "--recovery-observation-trigger", "/tmp/recovery.trigger",
            "--minimum-steady-play-seconds", "110",
            "--controls-after-video-size-expectations",
        ])
        guard markerOptions.readyMarkerPath == "/tmp/ready.json",
            markerOptions.badHighTriggerPath == nil,
            markerOptions.recoveryObservationTriggerPath == "/tmp/recovery.trigger",
            markerOptions.minimumSteadyPlaySeconds == 110,
            markerOptions.controlsAfterVideoSizeExpectations
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 5)
        }
        passed.append("marker_and_minimum_steady_play_options_parse")
        let standardPhasedOptions = try parse([
            "--url", "http://192.168.1.8/live.m3u8",
            "--duration", "600",
            "--deadline", "720",
            "--expect-video-sizes", "640x360,320x180,640x360",
            "--ready-marker", "/tmp/ready.json",
            "--bad-high-trigger", "/tmp/bad-high.trigger",
            "--recovery-observation-trigger", "/tmp/recovery.trigger",
            "--controls-after-video-size-expectations",
            "--validate-only",
        ])
        guard standardPhasedOptions.duration == 600, standardPhasedOptions.deadline == 720,
            standardPhasedOptions.expectedVideoSizes == [
                VideoSize(width: 640, height: 360),
                VideoSize(width: 320, height: 180),
                VideoSize(width: 640, height: 360),
            ],
            standardPhasedOptions.readyMarkerPath == "/tmp/ready.json",
            standardPhasedOptions.badHighTriggerPath == "/tmp/bad-high.trigger",
            standardPhasedOptions.recoveryObservationTriggerPath == "/tmp/recovery.trigger",
            standardPhasedOptions.controlsAfterVideoSizeExpectations
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 19)
        }
        passed.append("standard_three_phase_triggers_accept_actual_profile")
        let bufferedMarkerOptions = try parse([
            "--url", "http://192.168.1.8/live.m3u8",
            "--duration", "130",
            "--deadline", "175",
            "--expect-video-sizes", "640x360,320x180",
            "--ready-marker", "/tmp/ready.json",
            "--bad-high-trigger", "/tmp/bad-high.trigger",
            "--recovery-observation-trigger", "/tmp/recovery.trigger",
            "--minimum-steady-play-seconds", "110",
            "--controls-after-video-size-expectations",
        ])
        guard bufferedMarkerOptions.expectedVideoSizes.count == 2,
            bufferedMarkerOptions.minimumSteadyPlaySeconds == 110,
            bufferedMarkerOptions.badHighTriggerPath == "/tmp/bad-high.trigger",
            bufferedMarkerOptions.recoveryObservationTriggerPath == "/tmp/recovery.trigger"
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 14)
        }
        passed.append("buffered_two_phase_markers_accept_actual_profile")
        try reject(
            "bad_high_and_recovery_markers_must_be_paired",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360,320x180",
                "--ready-marker", "/tmp/ready.json",
                "--bad-high-trigger", "/tmp/bad-high.trigger",
            ],
            expectedCode: 15
        )
        try reject(
            "bad_high_trigger_requires_path_value",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--bad-high-trigger",
            ],
            expectedCode: 1
        )
        try reject(
            "bad_high_trigger_requires_absolute_path",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360,320x180,640x360",
                "--recovery-observation-trigger", "/tmp/recovery.trigger",
                "--bad-high-trigger", "bad-high.trigger",
            ],
            expectedCode: 15
        )
        try reject(
            "bad_high_trigger_duplicate_flag",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360,320x180,640x360",
                "--recovery-observation-trigger", "/tmp/recovery.trigger",
                "--bad-high-trigger", "/tmp/bad-high.trigger",
                "--bad-high-trigger", "/tmp/duplicate.trigger",
            ],
            expectedCode: 15
        )
        try reject(
            "bad_high_trigger_requires_progressive_phase_markers",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360",
                "--bad-high-trigger", "/tmp/bad-high.trigger",
            ],
            expectedCode: 15
        )
        try reject("public_ipv4", arguments: ["--url", "http://8.8.8.8/live.m3u8"], expectedCode: 6)
        try reject("public_ipv6", arguments: ["--url", "http://[2001:4860:4860::8888]/live.m3u8"], expectedCode: 6)
        try reject("userinfo", arguments: ["--url", "http://name:secret@192.168.1.8/live.m3u8"], expectedCode: 6)
        try reject("query", arguments: ["--url", "http://192.168.1.8/live.m3u8?token=x"], expectedCode: 6)
        try reject("fragment", arguments: ["--url", "http://192.168.1.8/live.m3u8#part"], expectedCode: 6)
        try reject("missing_url", arguments: [], expectedCode: 6)
        try reject(
            "duration_nan",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--duration", "NaN"],
            expectedCode: 3
        )
        try reject(
            "duration_out_of_range",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--duration", "29"],
            expectedCode: 3
        )
        try reject(
            "deadline_nan",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--deadline", "NaN"],
            expectedCode: 4
        )
        try reject(
            "deadline_too_short",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--duration", "300", "--deadline", "314"],
            expectedCode: 7
        )
        try reject(
            "deadline_below_setup_allowance",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--duration", "30", "--deadline", "44"],
            expectedCode: 7
        )
        try reject(
            "deadline_out_of_range",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--deadline", "901"],
            expectedCode: 4
        )
        try reject(
            "video_size_duplicate_flag",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "1920x1080",
                "--expect-video-sizes", "1280x720",
            ],
            expectedCode: 2
        )
        try reject(
            "ready_marker_requires_video_sizes",
            arguments: ["--url", "http://192.168.1.8/live.m3u8", "--ready-marker", "/tmp/ready.json"],
            expectedCode: 9
        )
        try reject(
            "ready_marker_requires_absolute_path",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360",
                "--ready-marker", "ready.json",
            ],
            expectedCode: 9
        )
        try reject(
            "recovery_trigger_requires_absolute_path",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--expect-video-sizes", "640x360",
                "--recovery-observation-trigger", "trigger",
            ],
            expectedCode: 11
        )
        try reject(
            "minimum_steady_play_must_leave_control_reserve",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--duration", "130",
                "--deadline", "175",
                "--expect-video-sizes", "640x360",
                "--controls-after-video-size-expectations",
                "--minimum-steady-play-seconds", "111",
            ],
            expectedCode: 12
        )
        try reject(
            "controls_after_expectations_require_video_sizes",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--controls-after-video-size-expectations",
            ],
            expectedCode: 10
        )
        try reject(
            "controls_after_expectations_require_duration_over_30_seconds",
            arguments: [
                "--url", "http://192.168.1.8/live.m3u8",
                "--duration", "30",
                "--expect-video-sizes", "640x360",
                "--controls-after-video-size-expectations",
            ],
            expectedCode: 10
        )
        for (name, value) in [
            ("video_size_empty", ""),
            ("video_size_empty_entry", "1920x1080,"),
            ("video_size_malformed", "1920-1080"),
            ("video_size_zero", "0x720"),
            ("video_size_too_large", "8193x720"),
            ("video_size_overflow", "999999999999999999999999999x720"),
            ("video_size_adjacent_duplicate", "1920x1080,1920x1080"),
            ("video_size_too_many", "1x1,2x2,3x3,4x4,5x5,6x6,7x7,8x8,9x9"),
        ] {
            try reject(
                name,
                arguments: ["--url", "http://192.168.1.8/live.m3u8", "--expect-video-sizes", value],
                expectedCode: 8
            )
        }

        passed.append(contentsOf: try VideoSizeExpectationTracker.runSelfTest())
        passed.append(contentsOf: try ReadyMarker.runSelfTest())
        passed.append(contentsOf: try VideoSizePhasePolicy.runSelfTest())
        passed.append(contentsOf: try BoundedObservations.runSelfTest())
        passed.append(contentsOf: try PlayerErrorLogDiagnostics.runSelfTest())
        passed.append(contentsOf: try LoadedTimeRangeDiagnostics.runSelfTest())
        passed.append(contentsOf: try PlaybackTimelineDiagnostics.runSelfTest())
        passed.append(contentsOf: try RenditionSwitchMetricsRecorder.runSelfTest())
        passed.append(contentsOf: try RecoveryObservationTrigger.runSelfTest())
        passed.append(contentsOf: try HighPreparationControl.runSelfTest())
        passed.append(contentsOf: try PlaybackPolicy.runSelfTest())
        passed.append(contentsOf: try PlayerSetup.runSelfTest())
        passed.append(contentsOf: try PlaybackProbe.runSelfTest())
        return ["schema_version": 1, "status": "complete", "passed": passed.count, "cases": passed]
    }
}

private struct ProbeFailure: Error, Sendable {
    let phase: String
    let domain: String
    let code: Int

    var safeDomain: String {
        let scalars = domain.unicodeScalars.prefix(80)
        let safe = String(
            String.UnicodeScalarView(scalars).filter {
                CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
                    .contains($0)
            })
        return safe.isEmpty ? "NSError" : safe
    }

    init(phase: String, domain: String, code: Int) {
        self.phase = phase
        self.domain = domain
        self.code = code
    }

    init(phase: String, error: Error) {
        let nsError = error as NSError
        self.init(phase: phase, domain: nsError.domain, code: nsError.code)
    }
}

private struct HighPreparationChallenge: Decodable {
    let schemaVersion: Int
    let sampleRequestID: String
    let contextID: String
    let challenge: String
    let readerID: String
    let sessionGeneration: UInt64
    let sequence: UInt64
    let validityMillis: UInt64

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sampleRequestID = "sample_request_id"
        case contextID = "context_id"
        case challenge
        case readerID = "reader_id"
        case sessionGeneration = "session_generation"
        case sequence
        case validityMillis = "validity_millis"
    }

    var isValid: Bool {
        schemaVersion == 1
            && isCanonicalUUIDv4(sampleRequestID)
            && UUID(uuidString: contextID) != nil
            && UUID(uuidString: challenge) != nil
            && isCanonicalUUIDv4(readerID)
            && sessionGeneration > 0
            && sequence > 0
            && (1...5_000).contains(validityMillis)
    }
}

private enum HighPreparationControl {
    static let maximumMessageBytes = 4_096
    static let maximumResponses = 1_024

    static func requireReadyDirectory(_ path: String) throws {
        try requireDirectory(path)
    }

    static func readChallenge(
        directory: String,
        beforeOpen: () throws -> Void = {}
    ) throws -> HighPreparationChallenge? {
        try requireDirectory(directory)
        let path = URL(fileURLWithPath: directory).appendingPathComponent("challenge.json").path
        var entry = stat()
        guard Darwin.lstat(path, &entry) == 0 else {
            if errno == ENOENT { return nil }
            throw ProbeFailure(phase: "native_control", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try requireValidChallengeMetadata(entry)

        try beforeOpen()
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw ProbeFailure(phase: "native_control", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = Darwin.close(descriptor) }
        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0 else {
            throw ProbeFailure(phase: "native_control", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try requireValidChallengeMetadata(opened)
        let sameObject = opened.st_dev == entry.st_dev && opened.st_ino == entry.st_ino
        guard !sameObject || sameChallengeContentState(entry, opened) else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 2)
        }

        var bytes = [UInt8](repeating: 0, count: maximumMessageBytes + 1)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBufferPointer { buffer in
                Darwin.read(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 {
                throw ProbeFailure(phase: "native_control", domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if count == 0 { break }
            offset += count
        }
        bytes.removeSubrange(offset..<bytes.count)

        var afterRead = stat()
        guard Darwin.fstat(descriptor, &afterRead) == 0 else {
            throw ProbeFailure(phase: "native_control", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try requireValidChallengeMetadata(afterRead)
        guard opened.st_dev == afterRead.st_dev, opened.st_ino == afterRead.st_ino,
            sameChallengeContentState(opened, afterRead), bytes.count == afterRead.st_size
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 2)
        }
        guard !bytes.isEmpty, bytes.count <= maximumMessageBytes else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 1)
        }

        let challenge: HighPreparationChallenge
        do {
            challenge = try JSONDecoder().decode(HighPreparationChallenge.self, from: Data(bytes))
        } catch {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 3)
        }
        guard challenge.isValid else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 3)
        }
        return sameObject ? challenge : nil
    }

    private static func requireValidChallengeMetadata(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
            info.st_size > 0, info.st_size <= maximumMessageBytes
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 1)
        }
    }

    private static func sameChallengeContentState(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
    }

    static func publish(_ value: [String: Any], fileName: String, directory: String) throws {
        guard fileName == "ready.json" || fileName == "sample.json" else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 6)
        }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        } catch {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 7)
        }
        guard data.count <= maximumMessageBytes else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 4)
        }

        var pathInfo = stat()
        guard Darwin.lstat(directory, &pathInfo) == 0 else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }
        guard pathInfo.st_mode & S_IFMT == S_IFDIR else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 5)
        }
        let directoryDescriptor = Darwin.open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }
        defer { _ = Darwin.close(directoryDescriptor) }

        var openedDirectory = stat()
        guard Darwin.fstat(directoryDescriptor, &openedDirectory) == 0,
            openedDirectory.st_mode & S_IFMT == S_IFDIR,
            openedDirectory.st_dev == pathInfo.st_dev, openedDirectory.st_ino == pathInfo.st_ino,
            openedDirectory.st_uid == getuid(), openedDirectory.st_mode & 0o700 == 0o700,
            openedDirectory.st_mode & 0o077 == 0
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 8)
        }

        let temporaryName = ".native-control-\(UUID().uuidString).tmp"
        let descriptor = temporaryName.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }
        var staged = true
        defer {
            if staged {
                _ = temporaryName.withCString { Darwin.unlinkat(directoryDescriptor, $0, 0) }
            }
        }
        var fileDescriptor: Int32? = descriptor
        defer {
            if let fileDescriptor { _ = Darwin.close(fileDescriptor) }
        }
        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }

        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                let code = count == 0 ? EIO : errno
                throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(code))
            }
            offset += count
        }

        var fileInfo = stat()
        guard Darwin.fstat(descriptor, &fileInfo) == 0,
            fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_uid == getuid(),
            fileInfo.st_mode & 0o777 == 0o600, fileInfo.st_size == data.count
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 9)
        }
        guard Darwin.close(descriptor) == 0 else {
            fileDescriptor = nil
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }
        fileDescriptor = nil

        var currentDirectory = stat()
        guard Darwin.lstat(directory, &currentDirectory) == 0,
            currentDirectory.st_mode & S_IFMT == S_IFDIR,
            currentDirectory.st_dev == openedDirectory.st_dev, currentDirectory.st_ino == openedDirectory.st_ino,
            currentDirectory.st_uid == openedDirectory.st_uid,
            currentDirectory.st_mode & 0o777 == openedDirectory.st_mode & 0o777
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 10)
        }

        let result = temporaryName.withCString { source in
            fileName.withCString { destination in
                Darwin.renameat(directoryDescriptor, source, directoryDescriptor, destination)
            }
        }
        guard result == 0 else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: Int(errno))
        }
        staged = false
    }

    static func runSelfTest() throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("high-preparation-control-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalMask = Darwin.umask(0)
        _ = Darwin.umask(originalMask)
        defer { _ = Darwin.umask(originalMask) }
        let firstChallenge = challengeFixture(sequence: 1)
        let nextChallenge = challengeFixture(sequence: 2)
        try writeChallengeFixture(firstChallenge, directory: directory)
        let challengePath = directory.appendingPathComponent("challenge.json").path
        let observedChallenge = try readChallenge(directory: directory.path) {
            try writeChallengeFixture(nextChallenge, directory: directory)
        }
        guard observedChallenge?.sequence == nil,
            try readChallenge(directory: directory.path)?.sequence == nextChallenge["sequence"] as? UInt64
        else {
            throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 17)
        }
        try FileManager.default.removeItem(atPath: challengePath)

        try writeChallengeFixture(firstChallenge, directory: directory)
        try expectChallengeFailure(domain: "HighPreparationControl", code: 2) {
            _ = try readChallenge(directory: directory.path) {
                try overwriteChallengeFixture(nextChallenge, path: challengePath)
            }
        }

        try writeChallengeFixture(firstChallenge, directory: directory)
        try expectChallengeFailure(domain: "HighPreparationControl", code: 1) {
            _ = try readChallenge(directory: directory.path) {
                try writeChallengeFixture(nextChallenge, directory: directory, permissions: 0o644)
            }
        }

        try writeChallengeFixture(firstChallenge, directory: directory)
        try expectChallengeFailure(domain: "HighPreparationControl", code: 3) {
            _ = try readChallenge(directory: directory.path) {
                try writeChallengeBytesFixture(Data("not-json".utf8), directory: directory)
            }
        }

        try writeChallengeFixture(firstChallenge, directory: directory)
        try expectChallengeFailure(domain: NSPOSIXErrorDomain, code: Int(ELOOP)) {
            _ = try readChallenge(directory: directory.path) {
                try FileManager.default.removeItem(atPath: challengePath)
                try FileManager.default.createSymbolicLink(atPath: challengePath, withDestinationPath: "missing-target")
            }
        }

        try FileManager.default.removeItem(atPath: challengePath)
        guard try readChallenge(directory: directory.path) == nil else {
            throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 18)
        }
        try writeChallengeFixture(firstChallenge, directory: directory)
        try expectChallengeFailure(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) {
            _ = try readChallenge(
                directory: directory.path,
                beforeOpen: {
                    try FileManager.default.removeItem(atPath: challengePath)
                })
        }
        for mask in [mode_t(0o022), mode_t(0o077)] {
            _ = Darwin.umask(mask)
            let value: [String: Any] = ["schema_version": 1, "status": "playing", "sequence": Int(mask)]
            try publish(value, fileName: "sample.json", directory: directory.path)

            let sample = directory.appendingPathComponent("sample.json")
            var info = stat()
            guard Darwin.lstat(sample.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o777 == 0o600
            else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 11)
            }
            let firstData = try Data(contentsOf: sample)
            guard let firstValue = try JSONSerialization.jsonObject(with: firstData) as? [String: Any],
                firstValue["status"] as? String == "playing", firstValue["sequence"] as? Int == Int(mask),
                try JSONSerialization.data(withJSONObject: firstValue, options: [.sortedKeys]) == firstData
            else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 12)
            }
            let firstInode = info.st_ino

            let replacement: [String: Any] = ["schema_version": 1, "status": "replaced", "sequence": Int(mask) + 1]
            try publish(replacement, fileName: "sample.json", directory: directory.path)
            let replacementData = try Data(contentsOf: sample)
            guard let replacementValue = try JSONSerialization.jsonObject(with: replacementData) as? [String: Any],
                replacementValue["status"] as? String == "replaced",
                replacementValue["sequence"] as? Int == Int(mask) + 1,
                replacementData.count <= maximumMessageBytes,
                try JSONSerialization.data(withJSONObject: replacementValue, options: [.sortedKeys]) == replacementData
            else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 13)
            }
            guard Darwin.lstat(sample.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_ino != firstInode
            else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 14)
            }
            let ready: [String: Any] = ["schema_version": 1, "status": "ready"]
            try publish(ready, fileName: "ready.json", directory: directory.path)
            let readyFile = directory.appendingPathComponent("ready.json")
            guard Darwin.lstat(readyFile.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
                let readyValue = try JSONSerialization.jsonObject(with: Data(contentsOf: readyFile)) as? [String: Any],
                readyValue["status"] as? String == "ready"
            else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 16)
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard Set(entries) == ["sample.json", "ready.json"] else {
                throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 15)
            }
        }
        return [
            "high_preparation_control_discards_valid_atomic_replacement_then_reads_fresh_challenge",
            "high_preparation_control_rejects_same_inode_content_mutation",
            "high_preparation_control_rejects_invalid_permission_malformed_and_symlink_replacements",
            "high_preparation_control_treats_initial_missing_as_empty_and_post_lstat_unlink_as_posix_enoent",
            "high_preparation_control_publishes_private_atomic_samples_under_umask_022_and_077",
        ]
    }

    private static func challengeFixture(sequence: UInt64) -> [String: Any] {
        [
            "schema_version": 1,
            "sample_request_id": sequence == 1
                ? "10000000-0000-4000-8000-000000000001" : "20000000-0000-4000-8000-000000000002",
            "context_id": "30000000-0000-4000-8000-000000000003",
            "challenge": sequence == 1
                ? "40000000-0000-4000-8000-000000000004" : "50000000-0000-4000-8000-000000000005",
            "reader_id": "60000000-0000-4000-8000-000000000006",
            "session_generation": 1,
            "sequence": sequence,
            "validity_millis": 1_000,
        ]
    }

    private static func expectChallengeFailure(
        domain: String,
        code: Int,
        operation: () throws -> Void
    ) throws {
        do {
            try operation()
        } catch let failure as ProbeFailure {
            guard failure.domain == domain, failure.code == code else { throw failure }
            return
        }
        throw ProbeFailure(phase: "self_test", domain: "HighPreparationControl", code: 20)
    }

    private static func writeChallengeFixture(
        _ value: [String: Any],
        directory: URL,
        permissions: mode_t = 0o600
    ) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try writeChallengeBytesFixture(data, directory: directory, permissions: permissions)
    }

    private static func writeChallengeBytesFixture(
        _ data: Data,
        directory: URL,
        permissions: mode_t = 0o600
    ) throws {
        let temporary = directory.appendingPathComponent("challenge-fixture-\(UUID().uuidString).tmp")
        let descriptor = temporary.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else {
            throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen { _ = Darwin.close(descriptor) }
        }
        guard Darwin.fchmod(descriptor, permissions) == 0 else {
            throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw ProbeFailure(
                    phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(count == 0 ? EIO : errno)
                )
            }
            offset += count
        }
        guard Darwin.close(descriptor) == 0 else {
            descriptorIsOpen = false
            throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        descriptorIsOpen = false
        let result = temporary.path.withCString { source in
            directory.appendingPathComponent("challenge.json").path.withCString { destination in
                Darwin.rename(source, destination)
            }
        }
        guard result == 0 else {
            throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func overwriteChallengeFixture(_ value: [String: Any], path: String) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let descriptor = path.withCString { Darwin.open($0, O_WRONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = Darwin.close(descriptor) }
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                Darwin.pwrite(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset, off_t(offset))
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw ProbeFailure(phase: "self_test", domain: NSPOSIXErrorDomain, code: Int(count == 0 ? EIO : errno))
            }
            offset += count
        }
    }

    private static func requireDirectory(_ path: String) throws {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 5)
        }
    }
}

@MainActor
private enum PlayerSetup {
    static func configure(_ player: AVPlayer) throws {
        player.isMuted = true
        guard player.isMuted else {
            throw ProbeFailure(phase: "mute", domain: "AVPlayer", code: 1)
        }
        player.automaticallyWaitsToMinimizeStalling = true
    }

    static func runSelfTest() throws -> [String] {
        let player = AVPlayer()
        try configure(player)
        guard player.isMuted, player.automaticallyWaitsToMinimizeStalling else {
            throw ProbeFailure(phase: "self_test", domain: "PlayerSetup", code: 1)
        }
        return ["player_setup_enables_automatic_waiting_and_mute_without_playback"]
    }
}

private struct ReadyMarker: Encodable {
    let schemaVersion: Int
    let expectedWidth: Int
    let expectedHeight: Int
    let distinctFrameCount: Int
    let observedMonotonicSeconds: Double

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case expectedWidth = "expected_width"
        case expectedHeight = "expected_height"
        case distinctFrameCount = "distinct_frame_count"
        case observedMonotonicSeconds = "observed_monotonic_seconds"
    }

    static func publish(path: String, size: VideoSize, monotonicSeconds: Double) throws {
        guard monotonicSeconds.isFinite, monotonicSeconds > 0 else {
            throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: 1)
        }
        let marker = ReadyMarker(
            schemaVersion: 1,
            expectedWidth: size.width,
            expectedHeight: size.height,
            distinctFrameCount: 3,
            observedMonotonicSeconds: monotonicSeconds
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(marker)
        guard data.count <= 1_024 else {
            throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: 2)
        }

        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: Int(errno))
        }
        var descriptorOpen = true
        var removePartial = true
        defer {
            if descriptorOpen { _ = Darwin.close(descriptor) }
            if removePartial { _ = Darwin.unlink(path) }
        }
        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: Int(errno))
        }
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: Int(errno))
            }
            offset += count
        }
        guard Darwin.close(descriptor) == 0 else {
            descriptorOpen = false
            throw ProbeFailure(phase: "ready_marker", domain: "ReadyMarker", code: Int(errno))
        }
        descriptorOpen = false
        removePartial = false
    }

    static func runSelfTest() throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lan-probe-marker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("ready.json").path
        let size = VideoSize(width: 640, height: 360)
        try publish(path: path, size: size, monotonicSeconds: 123.5)
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard original.count <= 1_024,
            (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
            let payload = try JSONSerialization.jsonObject(with: original) as? [String: Any],
            payload["schema_version"] as? Int == 1,
            payload["expected_width"] as? Int == 640,
            payload["expected_height"] as? Int == 360,
            payload["distinct_frame_count"] as? Int == 3,
            payload["observed_monotonic_seconds"] as? Double == 123.5
        else {
            throw ProbeFailure(phase: "self_test", domain: "ReadyMarker", code: 1)
        }
        do {
            try publish(path: path, size: VideoSize(width: 320, height: 180), monotonicSeconds: 124)
            throw ProbeFailure(phase: "self_test", domain: "ReadyMarker", code: 2)
        } catch let failure as ProbeFailure where failure.phase == "ready_marker" && failure.code == EEXIST {
            guard try Data(contentsOf: URL(fileURLWithPath: path)) == original else {
                throw ProbeFailure(phase: "self_test", domain: "ReadyMarker", code: 3)
            }
        }
        return ["ready_marker_is_bounded_private_exclusive_and_no_overwrite"]
    }
}

private enum VideoSizePhasePolicy {
    static let controlReserveSeconds = 20.0

    static func shouldContinueSteadyPlay(
        expectationsComplete: Bool,
        elapsedSeconds: Double,
        requestedDuration: Double,
        minimumSteadyPlaySeconds: Double = 0
    ) -> Bool {
        let steadyEnd = min(
            requestedDuration - controlReserveSeconds,
            max(
                expectationsComplete ? 0 : requestedDuration - controlReserveSeconds,
                minimumSteadyPlaySeconds
            ))
        return elapsedSeconds < steadyEnd
    }

    static func runSelfTest() throws -> [String] {
        guard
            shouldContinueSteadyPlay(
                expectationsComplete: false,
                elapsedSeconds: 20,
                requestedDuration: 90
            ),
            !shouldContinueSteadyPlay(
                expectationsComplete: true,
                elapsedSeconds: 20,
                requestedDuration: 90
            ),
            !shouldContinueSteadyPlay(
                expectationsComplete: false,
                elapsedSeconds: 70,
                requestedDuration: 90
            ),
            shouldContinueSteadyPlay(
                expectationsComplete: true,
                elapsedSeconds: 50,
                requestedDuration: 90,
                minimumSteadyPlaySeconds: 60
            ),
            !shouldContinueSteadyPlay(
                expectationsComplete: true,
                elapsedSeconds: 60,
                requestedDuration: 90,
                minimumSteadyPlaySeconds: 60
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizePhasePolicy", code: 1)
        }
        return ["minimum_steady_play_preserves_control_reserve_and_completion_floor"]
    }
}

private struct VideoSizeExpectationTracker {
    private struct Sample {
        let displayTimeSeconds: Double
        let observedElapsedSeconds: Double?
        let observedMonotonicSeconds: Double?

        var json: [String: Any] {
            [
                "display_time_seconds": displayTimeSeconds,
                "observed_elapsed_seconds": observedElapsedSeconds as Any? ?? NSNull(),
                "observed_monotonic_seconds": observedMonotonicSeconds as Any? ?? NSNull(),
            ]
        }
    }

    private struct Entry {
        let size: VideoSize
        var timestamps = Set<Int64>()
        var samples: [Sample] = []
        var matched: Bool { timestamps.count >= 3 }
    }

    private var entries: [Entry]
    private let phaseAware: Bool
    private var badHighStarted = false
    private var recoveryStarted = false
    private(set) var currentIndex = 0

    init(expectedSizes: [VideoSize], phaseAware: Bool = false) {
        entries = expectedSizes.map { Entry(size: $0) }
        self.phaseAware = phaseAware
    }

    var isComplete: Bool { currentIndex == entries.count }

    mutating func markBadHighStarted() {
        badHighStarted = true
    }

    mutating func markRecoveryStarted() {
        recoveryStarted = true
    }

    mutating func observe(
        width: Int,
        height: Int,
        timestampNanoseconds: Int64,
        displayTimeSeconds: Double? = nil,
        observedElapsedSeconds: Double? = nil,
        observedMonotonicSeconds: Double? = nil
    ) {
        guard currentIndex < entries.count else { return }
        guard !phaseAware || (currentIndex != 1 || badHighStarted),
            !phaseAware || (currentIndex != 2 || recoveryStarted)
        else {
            return
        }
        let size = VideoSize(width: width, height: height)
        guard entries[currentIndex].size == size else { return }
        guard !entries[currentIndex].timestamps.contains(timestampNanoseconds),
            entries[currentIndex].samples.count < 3
        else {
            return
        }
        entries[currentIndex].timestamps.insert(timestampNanoseconds)
        entries[currentIndex].samples.append(
            Sample(
                displayTimeSeconds: displayTimeSeconds ?? Double(timestampNanoseconds) / 1_000_000_000,
                observedElapsedSeconds: observedElapsedSeconds,
                observedMonotonicSeconds: observedMonotonicSeconds
            )
        )
        if entries[currentIndex].matched {
            currentIndex += 1
        }
    }

    var progress: [[String: Any]] {
        entries.enumerated().map { index, entry in
            [
                "expected_width": entry.size.width,
                "expected_height": entry.size.height,
                "matched": index < currentIndex,
                "distinct_frame_count": min(entry.timestamps.count, 3),
                "required_distinct_frame_count": 3,
                "samples": entry.samples.map(\.json),
            ]
        }
    }

    var hasValidNumericSamples: Bool {
        entries.allSatisfy { entry in
            guard entry.samples.count == 3 else { return false }
            var previousElapsed: Double = -.infinity
            var previousMonotonic: Double?
            var monotonicSampleCount = 0
            for sample in entry.samples {
                guard sample.displayTimeSeconds.isFinite,
                    let elapsed = sample.observedElapsedSeconds,
                    elapsed.isFinite, elapsed >= 0, elapsed >= previousElapsed
                else {
                    return false
                }
                if let monotonic = sample.observedMonotonicSeconds {
                    guard monotonic.isFinite, monotonic > 0,
                        previousMonotonic.map({ monotonic >= $0 }) ?? true
                    else {
                        return false
                    }
                    previousMonotonic = monotonic
                    monotonicSampleCount += 1
                }
                previousElapsed = elapsed
            }
            return monotonicSampleCount == 0 || monotonicSampleCount == 3
        }
    }

    static func runSelfTest() throws -> [String] {
        let high = VideoSize(width: 1920, height: 1080)
        let low = VideoSize(width: 1280, height: 720)
        var tracker = VideoSizeExpectationTracker(expectedSizes: [high, low, high])
        tracker.observe(width: low.width, height: low.height, timestampNanoseconds: 1)
        guard tracker.currentIndex == 0 else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 1)
        }
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 10, observedElapsedSeconds: 1)
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 10, observedElapsedSeconds: 1.5)
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 20, observedElapsedSeconds: 2)
        guard tracker.currentIndex == 0, tracker.progress[0]["distinct_frame_count"] as? Int == 2 else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 2)
        }
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 30, observedElapsedSeconds: 3)
        guard tracker.currentIndex == 1 else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 3)
        }
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 40)
        tracker.observe(width: low.width, height: low.height, timestampNanoseconds: 50, observedElapsedSeconds: 4)
        tracker.observe(width: low.width, height: low.height, timestampNanoseconds: 60, observedElapsedSeconds: 5)
        guard tracker.currentIndex == 1 else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 4)
        }
        tracker.observe(width: low.width, height: low.height, timestampNanoseconds: 70, observedElapsedSeconds: 6)
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 80, observedElapsedSeconds: 7)
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 90, observedElapsedSeconds: 8)
        guard !tracker.isComplete else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 5)
        }
        tracker.observe(width: high.width, height: high.height, timestampNanoseconds: 100, observedElapsedSeconds: 9)
        guard tracker.isComplete, tracker.progress.allSatisfy({ $0["matched"] as? Bool == true }) else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 6)
        }
        let samples = tracker.progress.compactMap { $0["samples"] as? [[String: Any]] }.flatMap { $0 }
        let elapsedValues = samples.compactMap { $0["observed_elapsed_seconds"] as? Double }
        guard samples.count == 9, elapsedValues.count == 9,
            zip(elapsedValues, elapsedValues.dropFirst()).allSatisfy({ $0 <= $1 }),
            tracker.hasValidNumericSamples
        else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 7)
        }
        var missingElapsed = VideoSizeExpectationTracker(expectedSizes: [high])
        for index in 0..<3 {
            missingElapsed.observe(
                width: high.width,
                height: high.height,
                timestampNanoseconds: Int64(index + 1)
            )
        }
        guard missingElapsed.isComplete, !missingElapsed.hasValidNumericSamples else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 8)
        }
        var decreasingElapsed = VideoSizeExpectationTracker(expectedSizes: [high])
        for (index, elapsed) in [1.0, 0.5, 2.0].enumerated() {
            decreasingElapsed.observe(
                width: high.width,
                height: high.height,
                timestampNanoseconds: Int64(index + 1),
                observedElapsedSeconds: elapsed,
                observedMonotonicSeconds: Double(index + 1)
            )
        }
        guard decreasingElapsed.isComplete, !decreasingElapsed.hasValidNumericSamples else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 9)
        }
        var monotonicTracker = VideoSizeExpectationTracker(expectedSizes: [high])
        for index in 1...3 {
            monotonicTracker.observe(
                width: high.width,
                height: high.height,
                timestampNanoseconds: Int64(index),
                observedElapsedSeconds: Double(index),
                observedMonotonicSeconds: 1_000 + Double(index)
            )
        }
        let monotonicSamples = monotonicTracker.progress[0]["samples"] as? [[String: Any]] ?? []
        guard monotonicTracker.hasValidNumericSamples,
            monotonicSamples.compactMap({ $0["observed_monotonic_seconds"] as? Double }).count == 3
        else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 10)
        }
        var phaseAwareTracker = VideoSizeExpectationTracker(
            expectedSizes: [high, low, high], phaseAware: true
        )
        for index in 1...3 {
            phaseAwareTracker.observe(
                width: high.width, height: high.height,
                timestampNanoseconds: Int64(index), observedElapsedSeconds: Double(index),
                observedMonotonicSeconds: 1_000 + Double(index)
            )
        }
        for index in 1...3 {
            phaseAwareTracker.observe(
                width: low.width, height: low.height,
                timestampNanoseconds: Int64(10 + index), observedElapsedSeconds: Double(10 + index),
                observedMonotonicSeconds: 1_010 + Double(index)
            )
        }
        guard phaseAwareTracker.currentIndex == 1,
            phaseAwareTracker.progress[1]["distinct_frame_count"] as? Int == 0
        else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 11)
        }
        phaseAwareTracker.markBadHighStarted()
        for index in 1...3 {
            phaseAwareTracker.observe(
                width: low.width, height: low.height,
                timestampNanoseconds: Int64(20 + index), observedElapsedSeconds: Double(20 + index),
                observedMonotonicSeconds: 1_020 + Double(index)
            )
        }
        for index in 1...3 {
            phaseAwareTracker.observe(
                width: high.width, height: high.height,
                timestampNanoseconds: Int64(30 + index), observedElapsedSeconds: Double(30 + index),
                observedMonotonicSeconds: 1_030 + Double(index)
            )
        }
        guard phaseAwareTracker.currentIndex == 2,
            phaseAwareTracker.progress[2]["distinct_frame_count"] as? Int == 0
        else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 12)
        }
        phaseAwareTracker.markRecoveryStarted()
        for index in 1...3 {
            phaseAwareTracker.observe(
                width: high.width, height: high.height,
                timestampNanoseconds: Int64(40 + index), observedElapsedSeconds: Double(40 + index),
                observedMonotonicSeconds: 1_040 + Double(index)
            )
        }
        guard phaseAwareTracker.isComplete, phaseAwareTracker.hasValidNumericSamples else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 13)
        }
        var bufferedPhaseTracker = VideoSizeExpectationTracker(
            expectedSizes: [high, low], phaseAware: true
        )
        for index in 1...3 {
            bufferedPhaseTracker.observe(
                width: high.width, height: high.height,
                timestampNanoseconds: Int64(100 + index), observedElapsedSeconds: Double(100 + index),
                observedMonotonicSeconds: 1_100 + Double(index)
            )
        }
        for index in 1...3 {
            bufferedPhaseTracker.observe(
                width: low.width, height: low.height,
                timestampNanoseconds: Int64(110 + index), observedElapsedSeconds: Double(110 + index),
                observedMonotonicSeconds: 1_110 + Double(index)
            )
        }
        guard bufferedPhaseTracker.currentIndex == 1 else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 15)
        }
        bufferedPhaseTracker.markBadHighStarted()
        for index in 1...3 {
            bufferedPhaseTracker.observe(
                width: low.width, height: low.height,
                timestampNanoseconds: Int64(120 + index), observedElapsedSeconds: Double(120 + index),
                observedMonotonicSeconds: 1_120 + Double(index)
            )
        }
        guard bufferedPhaseTracker.isComplete, bufferedPhaseTracker.hasValidNumericSamples else {
            throw ProbeFailure(phase: "self_test", domain: "VideoSizeExpectationTracker", code: 16)
        }
        return [
            "video_size_expectations_require_ordered_three_unique_timestamps",
            "duplicate_timestamps_and_out_of_order_sizes_do_not_advance",
            "video_size_expectations_allow_high_low_high",
            "video_size_expectations_retain_three_unique_samples_with_monotonic_elapsed_times",
            "video_size_expectations_require_numeric_elapsed_times_for_completion",
            "video_size_expectations_reject_nonmonotonic_elapsed_times",
            "video_size_expectations_retain_shared_monotonic_timestamps",
            "phase_aware_video_size_expectations_ignore_low_frames_before_bad_high",
            "phase_aware_video_size_expectations_ignore_recovered_high_before_recovery",
            "phase_aware_video_size_expectations_accept_three_unique_samples_per_phase",
            "phase_aware_video_size_expectations_accept_two_stage_buffered_profile",
        ]
    }
}

private struct BoundedObservations {
    private let limit: Int
    private var values: [Int: [String: Any]] = [:]
    private(set) var truncated = false

    init(limit: Int = 32) {
        self.limit = limit
    }

    mutating func append(_ value: [String: Any]) {
        let index = values.count
        guard index < limit else {
            truncated = true
            return
        }
        values[index] = value
    }

    mutating func upsert(index: Int, value: [String: Any]) {
        guard index >= 0, index < limit else {
            truncated = true
            return
        }
        values[index] = value
    }

    var observations: [[String: Any]] {
        values.keys.sorted().compactMap { values[$0] }
    }

    static func runSelfTest() throws -> [String] {
        var observations = BoundedObservations(limit: 2)
        observations.append(["width": 1920, "height": 1080])
        observations.append(["width": 1280, "height": 720])
        observations.append(["width": 640, "height": 360])
        observations.upsert(index: 1, value: ["event_index": 1, "observed_bitrate": 1_000])
        guard observations.observations.count == 2, observations.truncated,
            observations.observations[1]["event_index"] as? Int == 1
        else {
            throw ProbeFailure(phase: "self_test", domain: "BoundedObservations", code: 1)
        }
        var accessLog = BoundedObservations()
        for index in 0..<33 {
            accessLog.upsert(index: index, value: ["event_index": index])
        }
        guard accessLog.observations.count == 32, accessLog.truncated,
            accessLog.observations.first?["event_index"] as? Int == 0,
            accessLog.observations.last?["event_index"] as? Int == 31
        else {
            throw ProbeFailure(phase: "self_test", domain: "BoundedObservations", code: 2)
        }
        return [
            "decoded_and_access_log_observations_are_bounded_and_mark_truncation",
            "access_log_retains_first_32_and_marks_33rd_event_truncated",
        ]
    }
}

private enum PlayerErrorLogDiagnostics {
    static let maximumEvents = 32

    static func safeDomain(_ domain: String?) -> String {
        switch domain {
        case .some("AVFoundationErrorDomain"): "avfoundation"
        case .some("CoreMediaErrorDomain"): "core_media"
        case .some("NSOSStatusErrorDomain"): "os_status"
        case .some("NSURLErrorDomain"): "url"
        default: "other"
        }
    }

    static func snapshot(
        _ events: [(statusCode: Int, domain: String?)],
        limit: Int = maximumEvents
    ) -> (observations: [[String: Any]], truncated: Bool) {
        let observations = events.prefix(limit).enumerated().map { index, event in
            [
                "event_index": index,
                "status_code": event.statusCode,
                "domain": safeDomain(event.domain),
            ] as [String: Any]
        }
        return (observations, events.count > limit)
    }

    static func runSelfTest() throws -> [String] {
        let values = (0..<33).map { index in
            (statusCode: index + 400, domain: index == 0 ? "untrusted.example/path" : "NSURLErrorDomain")
        }
        let result = snapshot(values)
        guard result.observations.count == maximumEvents,
            result.truncated,
            result.observations.first?["event_index"] as? Int == 0,
            result.observations.last?["event_index"] as? Int == 31,
            result.observations.first?["status_code"] as? Int == 400,
            result.observations.first?["domain"] as? String == "other",
            result.observations.last?["domain"] as? String == "url"
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlayerErrorLogDiagnostics", code: 1)
        }
        let encoded = try JSONSerialization.data(withJSONObject: result.observations)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        guard !encodedText.contains("untrusted.example") && !encodedText.contains("/path") else {
            throw ProbeFailure(phase: "self_test", domain: "PlayerErrorLogDiagnostics", code: 2)
        }
        return [
            "player_error_log_retains_at_most_32_numeric_records_and_marks_truncation",
            "player_error_log_maps_unknown_domains_to_fixed_other_value",
        ]
    }
}

private enum PlaybackPolicy {
    enum Readiness: Equatable {
        case wait
        case shortInput
        case unsupportedDuration
        case ready
    }

    static func readiness(
        itemReady: Bool,
        durationSeconds: Double,
        requestedDuration: Double
    ) -> Readiness {
        guard itemReady else { return .wait }
        guard durationSeconds.isFinite, durationSeconds > 0 else { return .unsupportedDuration }
        guard durationSeconds >= requestedDuration else { return .shortInput }
        return .ready
    }

    static func canComplete(
        decodedFrameCount: Int,
        audioEvidencePresent: Bool,
        uniqueDisplayTimeCount: Int,
        controlsComplete: Bool
    ) -> Bool {
        decodedFrameCount > 0 && audioEvidencePresent && uniqueDisplayTimeCount >= 3 && controlsComplete
    }

    static func runSelfTest() throws -> [String] {
        guard readiness(itemReady: false, durationSeconds: .nan, requestedDuration: 60) == .wait else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 1)
        }

        let unknownTracksAfterReady = readiness(itemReady: true, durationSeconds: 60, requestedDuration: 60)
        guard unknownTracksAfterReady == .ready,
            !canComplete(
                decodedFrameCount: 0,
                audioEvidencePresent: false,
                uniqueDisplayTimeCount: 3,
                controlsComplete: true
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 2)
        }

        guard
            canComplete(
                decodedFrameCount: 3,
                audioEvidencePresent: true,
                uniqueDisplayTimeCount: 3,
                controlsComplete: true
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 3)
        }

        guard
            !canComplete(
                decodedFrameCount: 0,
                audioEvidencePresent: true,
                uniqueDisplayTimeCount: 3,
                controlsComplete: true
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 4)
        }

        guard
            !canComplete(
                decodedFrameCount: 3,
                audioEvidencePresent: false,
                uniqueDisplayTimeCount: 3,
                controlsComplete: true
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 5)
        }

        guard
            !canComplete(
                decodedFrameCount: 3,
                audioEvidencePresent: true,
                uniqueDisplayTimeCount: 2,
                controlsComplete: true
            ),
            !canComplete(
                decodedFrameCount: 3,
                audioEvidencePresent: true,
                uniqueDisplayTimeCount: 3,
                controlsComplete: false
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 6)
        }

        guard
            readiness(
                itemReady: true,
                durationSeconds: .infinity,
                requestedDuration: 60
            ) == .unsupportedDuration,
            readiness(
                itemReady: true,
                durationSeconds: 30,
                requestedDuration: 60
            ) == .shortInput,
            readiness(
                itemReady: true,
                durationSeconds: 120,
                requestedDuration: 60
            ) == .ready,
            canComplete(
                decodedFrameCount: 3,
                audioEvidencePresent: true,
                uniqueDisplayTimeCount: 3,
                controlsComplete: true
            )
        else {
            throw ProbeFailure(phase: "self_test", domain: "PlaybackPolicy", code: 7)
        }

        return [
            "unknown_metadata_waits_for_item_ready",
            "ready_unknown_tracks_do_not_fail_preflight",
            "unknown_tracks_require_decoded_frames_and_audio_evidence",
            "missing_video_frames_cannot_complete",
            "missing_audio_evidence_cannot_complete",
            "unique_times_and_all_controls_required",
            "finite_duration_and_full_evidence_required",
        ]
    }
}

@MainActor
private final class PlaybackProbe {
    private let options: ProbeOptions
    private var videoSizeExpectations: VideoSizeExpectationTracker
    private let start = DispatchTime.now().uptimeNanoseconds
    private var end: UInt64 { start + UInt64(options.deadline * 1_000_000_000) }
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private var decodedFrames = 0
    private var uniqueDisplayTimes = Set<Int64>()
    private var lastDecodedWidth: Int?
    private var lastDecodedHeight: Int?
    private var playbackTimeline = PlaybackTimelineDiagnostics()
    private let renditionSwitchMetrics = RenditionSwitchMetricsRecorder()
    private var renditionSwitchMetricsTasks: [Task<Void, Never>] = []
    private var decodedVideoSizeObservations = BoundedObservations()
    private var accessLogObservations = BoundedObservations()
    private var frameSamples: [[String: Any]] = []
    private var steps: [[String: Any]] = []
    private var videoTrackPresent = false
    private var audioTrackPresent = false
    private var videoTrackCount = 0
    private var audioTrackCount = 0
    private var enabledVideoTrackCount = 0
    private var enabledAudioTrackCount = 0
    private var itemDurationSeconds: Double?
    private var presentationWidth = 0
    private var presentationHeight = 0
    private var itemReadyAtMetadataCapture = false
    private var audioTrackEvidenceSource = "not_inspected"
    private var audioEvidenceLookupError: [String: Any]?
    private var finalPlayerState: [String: Any]?
    private var finalHighPreparationMutedVerification: Bool?
    private var finalHighPreparationAutomaticWaitingVerification: Bool?
    private var recoveryObservation: [String: Any]?
    private var steadyPlayEndObservation: [String: Any]?
    private var finalPlayerErrorLog: [[String: Any]] = []
    private var finalPlayerErrorLogTruncated = false
    private var endedEarly = false
    private var endObserver: NSObjectProtocol?
    private var readyMarkerPublished = false
    private var highPreparationReadyPublished = false
    private var highPreparationChallengeCount = 0
    private var lastHighPreparationRequestID: String?

    init(options: ProbeOptions) {
        self.options = options
        videoSizeExpectations = VideoSizeExpectationTracker(
            expectedSizes: options.expectedVideoSizes,
            phaseAware: options.badHighTriggerPath != nil
        )
    }

    static func runSelfTest() throws -> [String] {
        let readerID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let options = try ProbeOptions.parse([
            "--url", "http://127.0.0.1/hls/session/master.m3u8?playback_reader=\(readerID)",
            "--duration", "600",
            "--deadline", "720",
            "--expect-video-sizes", "640x360,320x180,640x360",
            "--ready-marker", "/tmp/high-preparation-decoder-ready.json",
            "--reader-id", readerID,
            "--control-directory", "/tmp/high-preparation-control",
            "--high-preparation-continuous",
        ])

        let probe = PlaybackProbe(options: options)
        let player = AVPlayer()
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = true
        probe.player = player
        probe.captureFinalPlayerState()
        probe.cleanup()

        guard probe.player == nil else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 15)
        }
        let serialized = probe.result(status: "inconclusive", error: nil)
        guard let report = serialized["high_preparation_continuous"] as? [String: Any],
            report["muted_verified"] as? Bool == true,
            report["automatic_waiting_enabled"] as? Bool == true,
            (serialized["avmetrics_rendition_switches"] as? [String: Any])?["status"] as? String
                == "not_started"
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 16)
        }

        let uncaptured = PlaybackProbe(options: options).result(status: "inconclusive", error: nil)
        guard let uncapturedReport = uncaptured["high_preparation_continuous"] as? [String: Any],
            uncapturedReport["muted_verified"] as? Bool == false,
            uncapturedReport["automatic_waiting_enabled"] as? Bool == false,
            (uncaptured["avmetrics_rendition_switches"] as? [String: Any])?["status"] as? String
                == "not_started"
        else {
            throw ProbeFailure(phase: "self_test", domain: "ProbeSelfTest", code: 17)
        }
        return ["high_preparation_player_verification_survives_cleanup"]
    }

    func run() async -> (Int32, [String: Any]) {
        do {
            let status = try await execute()
            await stopRenditionSwitchMetrics()
            captureFinalPlayerState()
            cleanup()
            let acceptedStatus =
                status == "completed"
                || (options.highPreparationContinuous && status == "inconclusive")
            return (acceptedStatus ? 0 : 3, result(status: status, error: nil))
        } catch let failure as ProbeFailure {
            await stopRenditionSwitchMetrics()
            captureFinalPlayerState()
            cleanup()
            return (2, result(status: status(for: failure), error: failure))
        } catch {
            await stopRenditionSwitchMetrics()
            captureFinalPlayerState()
            cleanup()
            let failure = ProbeFailure(phase: "runtime", error: error)
            return (2, result(status: "failed", error: failure))
        }
    }

    private func execute() async throws -> String {
        if options.highPreparationContinuous {
            return try await executeHighPreparationContinuous()
        }
        let playerItem = AVPlayerItem(url: options.url)
        playerItem.add(output)
        item = playerItem
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endedEarly = true
            }
        }
        let avPlayer = AVPlayer(playerItem: playerItem)
        try PlayerSetup.configure(avPlayer)
        player = avPlayer

        try await waitUntilReady()
        itemReadyAtMetadataCapture = true
        let tracks = playerItem.tracks
        let videoTracks = tracks.filter { $0.assetTrack?.mediaType == .video }
        let audioTracks = tracks.filter { $0.assetTrack?.mediaType == .audio }
        videoTrackCount = videoTracks.count
        audioTrackCount = audioTracks.count
        enabledVideoTrackCount = videoTracks.filter { $0.isEnabled }.count
        enabledAudioTrackCount = audioTracks.filter { $0.isEnabled }.count
        videoTrackPresent = enabledVideoTrackCount > 0
        let duration = CMTimeGetSeconds(playerItem.duration)
        itemDurationSeconds = duration.isFinite ? duration : nil
        let presentationSize = playerItem.presentationSize
        presentationWidth = Int(presentationSize.width)
        presentationHeight = Int(presentationSize.height)

        switch PlaybackPolicy.readiness(
            itemReady: true,
            durationSeconds: duration,
            requestedDuration: options.duration
        ) {
        case .wait:
            throw ProbeFailure(phase: "ready", domain: "PlaybackPolicy", code: 1)
        case .shortInput:
            return "short_input"
        case .unsupportedDuration:
            return "unsupported_duration"
        case .ready:
            break
        }
        try await inspectAudioEvidence(for: playerItem)

        let playbackStart = DispatchTime.now().uptimeNanoseconds
        try startPlayback(avPlayer, phase: "play")
        if options.controlsAfterVideoSizeExpectations {
            try await steadyPlayUntilVideoSizeExpectations(playbackStart: playbackStart)
            steadyPlayEndObservation = try playerObservation()
        } else {
            try await activePhase("play", seconds: min(8, options.duration * 0.2))
        }

        avPlayer.pause()
        let pausedAt = seconds(avPlayer.currentTime())
        let pauseStart = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - pauseStart < 1_000_000_000 {
            try checkDeadline(phase: "pause")
            try await Task.sleep(for: .milliseconds(50))
        }
        let pauseDrift = abs(seconds(avPlayer.currentTime()) - pausedAt)
        steps.append([
            "name": "pause",
            "status": pauseDrift <= 0.25 ? "completed" : "drift",
            "time_seconds": seconds(avPlayer.currentTime()),
            "drift_seconds": pauseDrift,
        ])
        guard pauseDrift <= 0.25 else {
            throw ProbeFailure(phase: "pause", domain: "ProbePlayback", code: 2)
        }

        try startPlayback(avPlayer, phase: "resume")
        try await activePhase("resume", seconds: 3)

        let total = itemDurationSeconds ?? 0
        if total > 1 {
            let current = max(0, seconds(avPlayer.currentTime()))
            let forward = min(current + 5, max(0, total - 0.25))
            if forward > current + 0.25 {
                try await seek(to: forward, name: "seek_forward", player: avPlayer)
                try await activePhase("seek_forward_play", seconds: 2)
                let back = max(0, forward - 3)
                try await seek(to: back, name: "seek_back", player: avPlayer)
                try await activePhase("seek_back_play", seconds: 2)
            } else {
                steps.append(["name": "seek_forward", "status": "skipped", "reason": "end_of_asset"])
                steps.append(["name": "seek_back", "status": "skipped", "reason": "forward_seek_unavailable"])
            }
        } else {
            steps.append(["name": "seek_forward", "status": "skipped", "reason": "duration_unknown"])
            steps.append(["name": "seek_back", "status": "skipped", "reason": "duration_unknown"])
        }

        try setRate(1.25, player: avPlayer, phase: "rate_1_25")
        try await activePhase("rate_1_25", seconds: 3, expectedRate: 1.25)
        try setRate(1, player: avPlayer, phase: "rate_reset")

        let elapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - playbackStart) / 1_000_000_000
        if elapsed < options.duration {
            try startPlayback(avPlayer, phase: "duration_remainder")
            try await activePhase("duration_remainder", seconds: options.duration - elapsed)
        }

        guard videoSizeExpectations.isComplete else {
            throw ProbeFailure(phase: "video_size_expectations", domain: "DecodedVideoSizeTracker", code: 1)
        }
        guard videoSizeExpectations.hasValidNumericSamples else {
            throw ProbeFailure(phase: "video_size_expectations", domain: "DecodedVideoSizeTracker", code: 2)
        }
        guard uniqueDisplayTimes.count >= 3 else {
            throw ProbeFailure(phase: "decode", domain: "AVPlayerItemVideoOutput", code: 1)
        }
        let controlsComplete = [
            "play", "pause", "resume", "seek_forward", "seek_forward_play", "seek_back", "seek_back_play", "rate_1_25",
            "duration_remainder",
        ].allSatisfy { required in
            steps.contains { $0["name"] as? String == required && $0["status"] as? String == "completed" }
        }
        guard
            PlaybackPolicy.canComplete(
                decodedFrameCount: decodedFrames,
                audioEvidencePresent: audioTrackPresent,
                uniqueDisplayTimeCount: uniqueDisplayTimes.count,
                controlsComplete: controlsComplete
            )
        else {
            return audioTrackPresent ? "failed" : "lack_audio"
        }
        return "completed"
    }

    private func executeHighPreparationContinuous() async throws -> String {
        guard let controlDirectory = options.controlDirectory,
            let readerID = options.readerID
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 6)
        }
        try HighPreparationControl.requireReadyDirectory(controlDirectory)

        let playerItem = AVPlayerItem(url: options.url)
        playerItem.add(output)
        item = playerItem
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endedEarly = true
            }
        }
        let avPlayer = AVPlayer(playerItem: playerItem)
        try PlayerSetup.configure(avPlayer)
        player = avPlayer

        try await waitUntilReady()
        itemReadyAtMetadataCapture = true
        let tracks = playerItem.tracks
        let videoTracks = tracks.filter { $0.assetTrack?.mediaType == .video }
        let audioTracks = tracks.filter { $0.assetTrack?.mediaType == .audio }
        videoTrackCount = videoTracks.count
        audioTrackCount = audioTracks.count
        enabledVideoTrackCount = videoTracks.filter { $0.isEnabled }.count
        enabledAudioTrackCount = audioTracks.filter { $0.isEnabled }.count
        videoTrackPresent = enabledVideoTrackCount > 0
        let duration = CMTimeGetSeconds(playerItem.duration)
        itemDurationSeconds = duration.isFinite ? duration : nil
        let presentationSize = playerItem.presentationSize
        presentationWidth = Int(presentationSize.width)
        presentationHeight = Int(presentationSize.height)

        guard
            case .ready = PlaybackPolicy.readiness(
                itemReady: true,
                durationSeconds: duration,
                requestedDuration: options.duration
            )
        else {
            throw ProbeFailure(phase: "ready", domain: "PlaybackPolicy", code: 2)
        }
        try await inspectAudioEvidence(for: playerItem)
        if #available(macOS 15.0, *) {
            startRenditionSwitchMetrics(for: playerItem)
        } else {
            renditionSwitchMetrics.markUnavailable()
        }
        try startPlayback(avPlayer, phase: "continuous_play")

        let playbackStart = DispatchTime.now().uptimeNanoseconds
        let playbackEnd = playbackStart + UInt64(options.duration * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < playbackEnd {
            try checkDeadline(phase: "continuous_play")
            if endedEarly {
                throw ProbeFailure(phase: "continuous_play", domain: "ProbePlayback", code: 1)
            }
            try publishHighPreparationReadyIfPlaying(
                player: avPlayer,
                readerID: readerID,
                directory: controlDirectory
            )
            try respondToHighPreparationChallenge(player: avPlayer, directory: controlDirectory)
            try sampleFrame(phase: "continuous_high_preparation")
            try await Task.sleep(for: .milliseconds(33))
        }

        return videoSizeExpectations.isComplete && decodedFrames > 0 ? "completed" : "inconclusive"
    }

    @available(macOS 15.0, *)
    private func startRenditionSwitchMetrics(for playerItem: AVPlayerItem) {
        renditionSwitchMetrics.markStarted()
        let starts = playerItem.metrics(forType: AVMetricPlayerItemVariantSwitchStartEvent.self)
        let completions = playerItem.metrics(forType: AVMetricPlayerItemVariantSwitchEvent.self)
        let recorder = renditionSwitchMetrics
        renditionSwitchMetricsTasks = [
            Task.detached(priority: .utility) {
                do {
                    for try await event in starts {
                        recorder.append(
                            renditionSwitchEventRecord(
                                kind: "switch_start",
                                mediaTime: event.mediaTime,
                                fromVariant: event.fromVariant,
                                toVariant: event.toVariant,
                                didSucceed: nil
                            ),
                            kind: "switch_start"
                        )
                    }
                } catch {
                    if !Task.isCancelled { recorder.markStreamError() }
                }
            },
            Task.detached(priority: .utility) {
                do {
                    for try await event in completions {
                        recorder.append(
                            renditionSwitchEventRecord(
                                kind: "switch_complete",
                                mediaTime: event.mediaTime,
                                fromVariant: event.fromVariant,
                                toVariant: event.toVariant,
                                didSucceed: event.didSucceed
                            ),
                            kind: "switch_complete"
                        )
                    }
                } catch {
                    if !Task.isCancelled { recorder.markStreamError() }
                }
            },
        ]
    }

    private func stopRenditionSwitchMetrics() async {
        for task in renditionSwitchMetricsTasks {
            task.cancel()
        }
        for task in renditionSwitchMetricsTasks {
            await task.value
        }
        renditionSwitchMetricsTasks.removeAll()
    }

    private func publishHighPreparationReadyIfPlaying(
        player: AVPlayer,
        readerID: String,
        directory: String
    ) throws {
        guard !highPreparationReadyPublished,
            player.timeControlStatus == .playing,
            abs(Double(player.rate) - 1) < 0.01
        else {
            return
        }
        let playhead = CMTimeGetSeconds(player.currentTime())
        guard playhead.isFinite, playhead > 0 else { return }
        let sampleTime = try monotonicClockSeconds()
        let ranges = item?.loadedTimeRanges.map(\.timeRangeValue) ?? []
        let bufferEnd = PlaybackTimelineDiagnostics.loadedEndSeconds(
            playheadSeconds: playhead,
            ranges: ranges
        )
        try HighPreparationControl.publish(
            [
                "schema_version": 1,
                "status": "playing",
                "reader_id": readerID,
                "sample_monotonic_seconds": sampleTime,
                "playhead_seconds": playhead,
                "continuous_buffered_end_seconds": bufferEnd as Any? ?? NSNull(),
                "playback_rate": Double(player.rate),
            ],
            fileName: "ready.json",
            directory: directory
        )
        highPreparationReadyPublished = true
    }

    private func respondToHighPreparationChallenge(player: AVPlayer, directory: String) throws {
        guard let challenge = try HighPreparationControl.readChallenge(directory: directory),
            challenge.sampleRequestID != lastHighPreparationRequestID
        else {
            return
        }
        guard challenge.readerID == options.readerID,
            highPreparationChallengeCount < HighPreparationControl.maximumResponses
        else {
            throw ProbeFailure(phase: "native_control", domain: "HighPreparationControl", code: 7)
        }

        let playhead = CMTimeGetSeconds(player.currentTime())
        let ranges = item?.loadedTimeRanges.map(\.timeRangeValue) ?? []
        let bufferEnd =
            playhead.isFinite && playhead >= 0
            ? PlaybackTimelineDiagnostics.loadedEndSeconds(playheadSeconds: playhead, ranges: ranges)
            : nil
        let rate = Double(player.rate)
        let status: String
        switch player.timeControlStatus {
        case .paused:
            status = "paused"
        case .waitingToPlayAtSpecifiedRate:
            status = "waiting"
        case .playing:
            status = "playing"
        @unknown default:
            status = "other"
        }
        try HighPreparationControl.publish(
            [
                "schema_version": 1,
                "sample_request_id": challenge.sampleRequestID,
                "context_id": challenge.contextID,
                "challenge": challenge.challenge,
                "reader_id": challenge.readerID,
                "session_generation": challenge.sessionGeneration,
                "sequence": challenge.sequence,
                "sample_monotonic_seconds": try monotonicClockSeconds(),
                "playhead_seconds": playhead.isFinite && playhead >= 0 ? playhead as Any : NSNull(),
                "continuous_buffered_end_seconds": bufferEnd as Any? ?? NSNull(),
                "playback_rate": rate.isFinite ? rate as Any : NSNull(),
                "time_control_status": status,
            ],
            fileName: "sample.json",
            directory: directory
        )
        lastHighPreparationRequestID = challenge.sampleRequestID
        highPreparationChallengeCount += 1
    }

    private func inspectAudioEvidence(for playerItem: AVPlayerItem) async throws {
        if enabledAudioTrackCount > 0 {
            audioTrackPresent = true
            audioTrackEvidenceSource = "enabled_av_player_item_track_after_ready"
            return
        }

        do {
            try checkDeadline(phase: "audible_media_group")
            let group = try await playerItem.asset.loadMediaSelectionGroup(for: .audible)
            try checkDeadline(phase: "audible_media_group")
            guard let group else {
                audioTrackEvidenceSource = "no_audible_group_after_ready"
                return
            }
            if playerItem.currentMediaSelection.selectedMediaOption(in: group) != nil {
                audioTrackPresent = true
                audioTrackEvidenceSource = "selected_audible_media_option_after_ready"
            } else {
                audioTrackEvidenceSource = "no_selected_audible_option_after_ready"
            }
        } catch let failure as ProbeFailure where failure.domain == "ProbeDeadline" {
            throw failure
        } catch {
            let failure = ProbeFailure(phase: "audible_media_group", error: error)
            audioEvidenceLookupError = ["domain": failure.safeDomain, "code": failure.code]
            audioTrackEvidenceSource = "audible_group_load_failed"
        }
    }

    private func waitUntilReady() async throws {
        while true {
            try checkDeadline(phase: "ready")
            guard let item else { throw ProbeFailure(phase: "ready", domain: "Probe", code: 1) }
            switch item.status {
            case .readyToPlay:
                return
            case .failed:
                throw ProbeFailure(phase: "ready", error: item.error ?? NSError(domain: "AVPlayerItem", code: 1))
            case .unknown:
                try await Task.sleep(for: .milliseconds(100))
            @unknown default:
                throw ProbeFailure(phase: "ready", domain: "AVPlayerItem", code: 2)
            }
        }
    }

    private func activePhase(
        _ name: String,
        seconds duration: TimeInterval,
        expectedRate: Float = 1
    ) async throws {
        let before = decodedFrames
        let phaseStart = DispatchTime.now().uptimeNanoseconds
        let mediaStart = player.map { seconds($0.currentTime()) } ?? 0
        let phaseEnd = phaseStart + UInt64(duration * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < phaseEnd {
            try checkDeadline(phase: name)
            if endedEarly {
                throw ProbeFailure(phase: name, domain: "ProbePlayback", code: 1)
            }
            try sampleFrame(phase: name)
            try await Task.sleep(for: .milliseconds(33))
        }
        let wallElapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - phaseStart) / 1_000_000_000
        let mediaEnd = player.map { seconds($0.currentTime()) } ?? mediaStart
        let mediaAdvance = mediaEnd - mediaStart
        let actualRate = player?.rate ?? 0
        let rateAccepted = abs(actualRate - expectedRate) < 0.01
        let clockAdvanced = mediaAdvance >= max(0.1, wallElapsed * Double(expectedRate) * 0.25)
        steps.append([
            "name": name,
            "status": decodedFrames > before && rateAccepted && clockAdvanced ? "completed" : "failed",
            "frames": decodedFrames - before,
            "elapsed_seconds": wallElapsed,
            "time_seconds": mediaEnd,
            "media_advance_seconds": mediaAdvance,
            "expected_rate": expectedRate,
            "actual_rate": actualRate,
            "rate_accepted": rateAccepted,
            "clock_advanced": clockAdvanced,
        ])
        guard decodedFrames > before, rateAccepted, clockAdvanced else {
            throw ProbeFailure(phase: name, domain: "AVPlayerItemVideoOutput", code: 2)
        }
    }

    private func steadyPlayUntilVideoSizeExpectations(playbackStart: UInt64) async throws {
        let before = decodedFrames
        let phaseStart = DispatchTime.now().uptimeNanoseconds
        let mediaStart = player.map { seconds($0.currentTime()) } ?? 0
        while VideoSizePhasePolicy.shouldContinueSteadyPlay(
            expectationsComplete: videoSizeExpectations.isComplete,
            elapsedSeconds: TimeInterval(DispatchTime.now().uptimeNanoseconds - playbackStart)
                / 1_000_000_000,
            requestedDuration: options.duration,
            minimumSteadyPlaySeconds: options.minimumSteadyPlaySeconds ?? 0
        ) {
            try checkDeadline(phase: "play")
            if endedEarly {
                throw ProbeFailure(phase: "play", domain: "ProbePlayback", code: 1)
            }
            try observeRecoveryTriggerIfReady()
            try sampleFrame(phase: "play")
            try await Task.sleep(for: .milliseconds(33))
        }
        let wallElapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - phaseStart) / 1_000_000_000
        let mediaEnd = player.map { seconds($0.currentTime()) } ?? mediaStart
        let mediaAdvance = mediaEnd - mediaStart
        let rateAccepted = abs((player?.rate ?? 0) - 1) < 0.01
        let clockAdvanced = mediaAdvance >= max(0.1, wallElapsed * 0.25)
        let complete = videoSizeExpectations.isComplete && decodedFrames > before && rateAccepted && clockAdvanced
        steps.append([
            "name": "play",
            "status": complete ? "completed" : "failed",
            "frames": decodedFrames - before,
            "elapsed_seconds": wallElapsed,
            "time_seconds": mediaEnd,
            "media_advance_seconds": mediaAdvance,
            "expected_rate": 1,
            "actual_rate": player?.rate ?? 0,
            "rate_accepted": rateAccepted,
            "clock_advanced": clockAdvanced,
            "video_size_expectations_complete": videoSizeExpectations.isComplete,
        ])
        guard complete else {
            throw ProbeFailure(phase: "video_size_expectations", domain: "DecodedVideoSizeTracker", code: 3)
        }
    }

    private func seek(to targetSeconds: Double, name: String, player: AVPlayer) async throws {
        try checkDeadline(phase: name)
        let target = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player.pause()
        let finished = try await withDeadline(phase: name) {
            await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        guard finished, abs(seconds(player.currentTime()) - targetSeconds) < 0.5 else {
            throw ProbeFailure(phase: name, domain: "AVPlayer", code: 1)
        }
        steps.append(["name": name, "status": "completed", "target_seconds": targetSeconds])
        try startPlayback(player, phase: name)
    }

    private func withDeadline<Value: Sendable>(
        phase: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try checkDeadline(phase: phase)
        let remaining = TimeInterval(end - DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(remaining))
                throw ProbeFailure(phase: phase, domain: "ProbeDeadline", code: 1)
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else {
                throw ProbeFailure(phase: phase, domain: "ProbeDeadline", code: 1)
            }
            return value
        }
    }

    private func sampleFrame(phase: String) throws {
        guard item != nil else { return }
        captureAccessLog()
        captureTimeline()
        let hostTime = CACurrentMediaTime()
        let itemTime = output.itemTime(forHostTime: hostTime)
        guard output.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        var displayTime = CMTime.invalid
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime),
            CVPixelBufferGetWidth(pixelBuffer) > 0, CVPixelBufferGetHeight(pixelBuffer) > 0,
            CVPixelBufferGetDataSize(pixelBuffer) > 0
        else {
            return
        }
        decodedFrames += 1
        let displaySeconds = CMTimeGetSeconds(displayTime)
        if displaySeconds.isFinite {
            uniqueDisplayTimes.insert(Int64((displaySeconds * 1_000).rounded()))
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        lastDecodedWidth = width
        lastDecodedHeight = height
        var sizeObservation: [String: Any] = ["width": width, "height": height]
        let timestampNanoseconds = displaySeconds * 1_000_000_000
        if displaySeconds.isFinite, timestampNanoseconds.isFinite,
            timestampNanoseconds > Double(Int64.min), timestampNanoseconds < Double(Int64.max)
        {
            sizeObservation["display_time_seconds"] = displaySeconds
            if let path = options.badHighTriggerPath,
                RecoveryObservationTrigger.isFreshEmptyRegularFile(at: path)
            {
                videoSizeExpectations.markBadHighStarted()
            }
            if let path = options.recoveryObservationTriggerPath,
                RecoveryObservationTrigger.isFreshEmptyRegularFile(at: path)
            {
                videoSizeExpectations.markRecoveryStarted()
            }
            videoSizeExpectations.observe(
                width: width,
                height: height,
                timestampNanoseconds: Int64(timestampNanoseconds.rounded()),
                displayTimeSeconds: displaySeconds,
                observedElapsedSeconds: TimeInterval(DispatchTime.now().uptimeNanoseconds - start)
                    / 1_000_000_000,
                observedMonotonicSeconds: videoSizeExpectations.isComplete ? nil : try monotonicClockSeconds()
            )
            try publishReadyMarkerIfReady()
        }
        decodedVideoSizeObservations.append(sizeObservation)
        if frameSamples.count < 12 {
            frameSamples.append([
                "phase": phase,
                "display_time_seconds": displaySeconds.isFinite ? displaySeconds : 0,
                "width": width,
                "height": height,
            ])
        }
    }

    private func publishReadyMarkerIfReady() throws {
        guard !readyMarkerPublished, let path = options.readyMarkerPath,
            let first = videoSizeExpectations.progress.first,
            first["matched"] as? Bool == true,
            let samples = first["samples"] as? [[String: Any]], samples.count == 3,
            let timestamp = samples.last?["observed_monotonic_seconds"] as? Double
        else {
            return
        }
        try ReadyMarker.publish(
            path: path,
            size: VideoSize(
                width: first["expected_width"] as? Int ?? 0,
                height: first["expected_height"] as? Int ?? 0
            ),
            monotonicSeconds: timestamp
        )
        readyMarkerPublished = true
    }

    private func captureAccessLog() {
        guard let events = item?.accessLog()?.events else { return }
        for (index, event) in events.prefix(33).enumerated() {
            var observation: [String: Any] = ["event_index": index]
            if event.indicatedBitrate.isFinite, event.indicatedBitrate >= 0 {
                observation["indicated_bitrate"] = event.indicatedBitrate
            }
            if event.observedBitrate.isFinite, event.observedBitrate >= 0 {
                observation["observed_bitrate"] = event.observedBitrate
            }
            if event.numberOfBytesTransferred >= 0 {
                observation["bytes_transferred"] = event.numberOfBytesTransferred
            }
            if event.numberOfStalls >= 0 {
                observation["stalls"] = event.numberOfStalls
            }
            accessLogObservations.upsert(index: index, value: observation)
        }
    }

    private func captureTimeline(force: Bool = false) {
        let elapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        guard playbackTimeline.shouldRecord(at: elapsed, force: force),
            let observedMonotonicSeconds = try? monotonicClockSeconds(),
            let player
        else {
            return
        }
        let events = item?.accessLog()?.events ?? []
        let indicatedBitrate = events.reversed().first(where: {
            $0.indicatedBitrate.isFinite && $0.indicatedBitrate >= 0
        })?.indicatedBitrate
        let status: String
        switch player.timeControlStatus {
        case .paused:
            status = "paused"
        case .waitingToPlayAtSpecifiedRate:
            status = "waiting"
        case .playing:
            status = "playing"
        @unknown default:
            status = "other"
        }
        playbackTimeline.record(
            elapsedSeconds: elapsed,
            observedMonotonicSeconds: observedMonotonicSeconds,
            playheadSeconds: CMTimeGetSeconds(player.currentTime()),
            ranges: item?.loadedTimeRanges.map(\.timeRangeValue) ?? [],
            decodedWidth: lastDecodedWidth,
            decodedHeight: lastDecodedHeight,
            timeControlStatus: status,
            indicatedBitrate: indicatedBitrate,
            force: force
        )
    }

    private func startPlayback(_ player: AVPlayer, phase: String) throws {
        try requireMuted(player, phase: phase)
        player.play()
    }

    private func setRate(_ rate: Float, player: AVPlayer, phase: String) throws {
        if rate > 0 {
            try requireMuted(player, phase: phase)
        }
        player.rate = rate
    }

    private func requireMuted(_ player: AVPlayer, phase: String) throws {
        guard player.isMuted else {
            throw ProbeFailure(phase: phase, domain: "AVPlayerMute", code: 1)
        }
    }

    private func checkDeadline(phase: String) throws {
        guard DispatchTime.now().uptimeNanoseconds < end else {
            throw ProbeFailure(phase: phase, domain: "ProbeDeadline", code: 1)
        }
        if let item, item.status == .failed {
            throw ProbeFailure(phase: phase, error: item.error ?? NSError(domain: "AVPlayerItem", code: 1))
        }
    }

    private func seconds(_ time: CMTime) -> Double {
        let value = CMTimeGetSeconds(time)
        return value.isFinite ? value : 0
    }

    private func status(for failure: ProbeFailure) -> String {
        if failure.domain == "ProbePlayback" && failure.code == 1 {
            return "ended_early"
        }
        if failure.domain == "AVFoundationErrorDomain" && failure.code == -11828 {
            return "unsupported"
        }
        return "failed"
    }

    private func result(status: String, error: ProbeFailure?) -> [String: Any] {
        var value: [String: Any] = [
            "schema_version": 1,
            "status": status,
            "requested_duration_seconds": options.duration,
            "overall_deadline_seconds": options.deadline,
            "deadline_mode": "cooperative",
            "ready_marker_published": readyMarkerPublished,
            "elapsed_seconds": TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000,
            "decoded_frame_count": decodedFrames,
            "unique_display_time_count": uniqueDisplayTimes.count,
            "video_track_present": videoTrackPresent,
            "video_evidence_present": decodedFrames > 0,
            "video_evidence_source": decodedFrames > 0
                ? "decoded_pixel_buffer"
                : enabledVideoTrackCount > 0 ? "enabled_item_track_metadata_only" : "none",
            "audio_track_present": audioTrackPresent,
            "audio_track_evidence_source": audioTrackEvidenceSource,
            "audio_evidence_lookup_error": audioEvidenceLookupError as Any? ?? NSNull(),
            "item_status_at_metadata_capture": itemReadyAtMetadataCapture ? "readyToPlay" as Any : NSNull(),
            "item_video_track_count": videoTrackCount,
            "item_audio_track_count": audioTrackCount,
            "enabled_video_track_count": enabledVideoTrackCount,
            "enabled_audio_track_count": enabledAudioTrackCount,
            "item_duration_seconds": itemDurationSeconds.map { $0 as Any } ?? NSNull(),
            "presentation_width": presentationWidth,
            "presentation_height": presentationHeight,
            "frame_samples": frameSamples,
            "decoded_video_sizes": [
                "observations": decodedVideoSizeObservations.observations,
                "truncated": decodedVideoSizeObservations.truncated,
            ],
            "video_size_expectations": [
                "enabled": !options.expectedVideoSizes.isEmpty,
                "complete": options.expectedVideoSizes.isEmpty ? NSNull() : videoSizeExpectations.isComplete as Any,
                "semantics": "ordered_decoded_size_subsequence",
                "minimum_distinct_display_timestamps_per_size": 3,
                "entries": videoSizeExpectations.progress,
            ],
            "access_log_observations": [
                "events": accessLogObservations.observations,
                "truncated": accessLogObservations.truncated,
            ],
            "playback_timeline": playbackTimeline.json,
            "steps": steps,
            "final_player_state": finalPlayerState as Any? ?? NSNull(),
            "recovery_observation": recoveryObservation as Any? ?? NSNull(),
            "steady_play_end_observation": steadyPlayEndObservation as Any? ?? NSNull(),
            "final_player_error_log": [
                "events": finalPlayerErrorLog,
                "truncated": finalPlayerErrorLogTruncated,
            ],
        ]
        if options.highPreparationContinuous {
            value["high_preparation_continuous"] = [
                "mode": "continuous_native_control_v1",
                "reader_id": options.readerID as Any? ?? NSNull(),
                "ready_marker_published": highPreparationReadyPublished,
                "challenge_sample_count": highPreparationChallengeCount,
                "challenge_sample_limit": HighPreparationControl.maximumResponses,
                "challenge_samples_truncated": highPreparationChallengeCount >= HighPreparationControl.maximumResponses,
                "high_low_high_decoded": videoSizeExpectations.isComplete,
                "muted_verified": finalHighPreparationMutedVerification == true,
                "automatic_waiting_enabled": finalHighPreparationAutomaticWaitingVerification == true,
                "seek_count": 0,
                "rate_change_count": 0,
                "item_replacement_count": 0,
                "buffer_cap_set": false,
            ]
            value["avmetrics_rendition_switches"] = renditionSwitchMetrics.snapshot()
        }
        if let error {
            value["error"] = ["phase": error.phase, "domain": error.safeDomain, "code": error.code]
        }
        return value
    }

    private func captureFinalPlayerState() {
        captureFinalPlayerErrorLog()
        finalPlayerState = playerStateSnapshot()
        if options.highPreparationContinuous, let player {
            finalHighPreparationMutedVerification = player.isMuted
            finalHighPreparationAutomaticWaitingVerification = player.automaticallyWaitsToMinimizeStalling
        }
    }

    private func observeRecoveryTriggerIfReady() throws {
        guard recoveryObservation == nil, let path = options.recoveryObservationTriggerPath,
            RecoveryObservationTrigger.isFreshEmptyRegularFile(at: path)
        else {
            return
        }
        recoveryObservation = try playerObservation()
        if recoveryObservation != nil {
            captureTimeline(force: true)
        }
    }

    private func playerObservation() throws -> [String: Any]? {
        guard let snapshot = playerStateSnapshot() else { return nil }
        return [
            "observed_monotonic_seconds": try monotonicClockSeconds(),
            "player_state": snapshot,
        ]
    }

    private func playerStateSnapshot() -> [String: Any]? {
        guard let player else { return nil }

        let itemStatus: String
        switch item?.status {
        case .unknown:
            itemStatus = "unknown"
        case .readyToPlay:
            itemStatus = "ready_to_play"
        case .failed:
            itemStatus = "failed"
        case nil:
            itemStatus = "no_item"
        @unknown default:
            itemStatus = "other"
        }

        let timeControlStatus: String
        switch player.timeControlStatus {
        case .paused:
            timeControlStatus = "paused"
        case .waitingToPlayAtSpecifiedRate:
            timeControlStatus = "waiting"
        case .playing:
            timeControlStatus = "playing"
        @unknown default:
            timeControlStatus = "other"
        }

        let waitingReason: String
        switch player.reasonForWaitingToPlay {
        case .evaluatingBufferingRate:
            waitingReason = "evaluating_buffering_rate"
        case .toMinimizeStalls:
            waitingReason = "minimize_stalls"
        case .noItemToPlay:
            waitingReason = "no_item"
        case nil:
            waitingReason = "none"
        default:
            waitingReason = "other"
        }

        let rate = player.rate
        let playheadSeconds = CMTimeGetSeconds(player.currentTime())
        let preferredForwardBufferDuration = player.currentItem.map { $0.preferredForwardBufferDuration }
        let loadedTimeRanges = item.map {
            LoadedTimeRangeDiagnostics.snapshot($0.loadedTimeRanges.map(\.timeRangeValue))
        }
        return [
            "automatically_waits_to_minimize_stalling": player.automaticallyWaitsToMinimizeStalling,
            "item_status": itemStatus,
            "time_control_status": timeControlStatus,
            "rate": rate.isFinite ? rate as Any : NSNull(),
            "buffer_empty": item?.isPlaybackBufferEmpty as Any? ?? NSNull(),
            "likely_to_keep_up": item?.isPlaybackLikelyToKeepUp as Any? ?? NSNull(),
            "buffer_full": item?.isPlaybackBufferFull as Any? ?? NSNull(),
            "playhead_seconds": playheadSeconds.isFinite && playheadSeconds >= 0 ? playheadSeconds as Any : NSNull(),
            "preferred_forward_buffer_duration_seconds": preferredForwardBufferDuration.map {
                $0.isFinite && $0 >= 0 ? $0 as Any : NSNull()
            } ?? NSNull(),
            "loaded_time_ranges": loadedTimeRanges as Any? ?? NSNull(),
            "waiting_reason": waitingReason,
        ]
    }

    private func captureFinalPlayerErrorLog() {
        guard let events = item?.errorLog()?.events else { return }
        let boundedEvents = events.prefix(PlayerErrorLogDiagnostics.maximumEvents + 1).map {
            (statusCode: $0.errorStatusCode, domain: $0.errorDomain)
        }
        let snapshot = PlayerErrorLogDiagnostics.snapshot(boundedEvents)
        finalPlayerErrorLog = snapshot.observations
        finalPlayerErrorLogTruncated = snapshot.truncated || events.count > boundedEvents.count
    }

    private func cleanup() {
        player?.pause()
        if let item {
            item.remove(output)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if !options.highPreparationContinuous {
            player?.replaceCurrentItem(with: nil)
        }
        item = nil
        player = nil
    }
}

private func monotonicClockSeconds() throws -> Double {
    var value = timespec()
    guard clock_gettime(CLOCK_MONOTONIC, &value) == 0,
        value.tv_sec >= 0, (0..<1_000_000_000).contains(value.tv_nsec)
    else {
        throw ProbeFailure(phase: "video_size_expectations", domain: "NativeMonotonicClock", code: Int(errno))
    }
    let seconds = Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000
    guard seconds.isFinite, seconds > 0 else {
        throw ProbeFailure(phase: "video_size_expectations", domain: "NativeMonotonicClock", code: 1)
    }
    return seconds
}

@main
private struct LANPlaybackProbe {
    @MainActor
    static func main() async {
        var exitCode: Int32 = 64
        var payload: [String: Any] = [:]
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--self-test"] {
                exitCode = 0
                payload = try ProbeOptions.runSelfTest()
            } else {
                let options = try ProbeOptions.parse(arguments)
                if options.validateOnly {
                    exitCode = 0
                    let expectationTracker = VideoSizeExpectationTracker(expectedSizes: options.expectedVideoSizes)
                    payload = [
                        "schema_version": 1,
                        "status": "validated",
                        "requested_duration_seconds": options.duration,
                        "overall_deadline_seconds": options.deadline,
                        "decoded_video_sizes": ["observations": [[String: Any]](), "truncated": false],
                        "video_size_expectations": [
                            "enabled": !options.expectedVideoSizes.isEmpty,
                            "complete": NSNull(),
                            "semantics": "ordered_decoded_size_subsequence",
                            "minimum_distinct_display_timestamps_per_size": 3,
                            "entries": expectationTracker.progress,
                        ],
                        "access_log_observations": ["events": [[String: Any]](), "truncated": false],
                    ]
                } else {
                    (exitCode, payload) = await PlaybackProbe(options: options).run()
                }
            }
        } catch let failure as ProbeFailure {
            exitCode = CommandLine.arguments.dropFirst().first == "--self-test" ? 1 : 64
            payload = [
                "schema_version": 1,
                "status": "failed",
                "elapsed_seconds": 0,
                "error": ["phase": failure.phase, "domain": failure.safeDomain, "code": failure.code],
            ]
        } catch {
            exitCode = 64
            let failure = ProbeFailure(phase: "cli", error: error)
            payload = [
                "schema_version": 1,
                "status": "failed",
                "elapsed_seconds": 0,
                "error": ["phase": failure.phase, "domain": failure.safeDomain, "code": failure.code],
            ]
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .fragmentsAllowed])
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        } catch {
            FileHandle.standardError.write(
                Data(
                    "{\"status\":\"failed\",\"error\":{\"phase\":\"json\",\"domain\":\"Foundation\",\"code\":1}}\n".utf8
                ))
            exit(EXIT_FAILURE)
        }
        exit(exitCode)
    }
}
