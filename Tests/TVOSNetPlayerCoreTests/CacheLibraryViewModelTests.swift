import XCTest
import TVOSNetPlayerCacheClient
@testable import TVOSNetPlayerCore

final class CacheLibraryViewModelTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaultsSuiteName = "CacheLibraryViewModelTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    @MainActor
    private func waitForHLSCacheStatus(
        on model: CacheLibraryViewModel,
        usedBytes: Int64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<50 {
            if model.hlsCacheStatus?.usedBytes == usedBytes {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for HLS cache status.", file: file, line: line)
    }

    @MainActor
    func testRefreshLoadsServerInfoAndLibraryItems() async {
        let client = FakeCacheControlClient(
            serverInfo: CacheServerSummary(
                id: "server-1",
                name: "Mac mini cache",
                version: "0.1.0",
                mediaBaseURIs: ["http://mac-mini.local:8080"],
                capabilities: ["httpRange"]
            ),
            items: [
                CacheLibraryItem.fixture(id: "item-1", title: "Cached video")
            ],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "mac-mini.local",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.serverAddressText, "mac-mini.local:50051")
        XCTAssertEqual(model.serverName, "Mac mini cache")
        XCTAssertEqual(model.items.map(\.id), ["item-1"])
        XCTAssertFalse(model.supportsResolverSettingsWrite)
        XCTAssertNil(model.resolverSettingsEndpoint)
        XCTAssertEqual(defaults.string(forKey: CacheLibraryViewModel.serverAddressDefaultsKey), "mac-mini.local:50051")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testResolverSettingsCapabilityIsExposedOnlyForLoadedEndpointAndClearedOnDisconnect() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.resolverSettingsWrite]),
            items: [],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "resolver.local",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let result = await model.refresh()
        XCTAssertEqual(result, .succeeded)
        XCTAssertTrue(model.supportsResolverSettingsWrite)
        XCTAssertEqual(model.resolverSettingsEndpoint?.displayAddress, "resolver.local:50051")

        model.serverAddressText = ""

        XCTAssertFalse(model.supportsResolverSettingsWrite)
        XCTAssertNil(model.resolverSettingsEndpoint)
    }

    @MainActor
    func testPgcBrowseCapabilityIsBoundToLoadedEndpointAndClearedWhenServerChanges() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.bilibiliPgcBrowse]),
            items: [],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "pgc.local",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let result = await model.refresh()

        XCTAssertEqual(result, .succeeded)
        XCTAssertTrue(model.supportsBilibiliPgcBrowse)
        XCTAssertEqual(model.bilibiliPgcBrowseEndpoint?.displayAddress, "pgc.local:50051")

        model.serverAddressText = "other.local:50051"

        XCTAssertFalse(model.supportsBilibiliPgcBrowse)
        XCTAssertNil(model.bilibiliPgcBrowseEndpoint)
    }

    @MainActor
    func testPgcBrowseCapabilityClearsAfterCacheServerRefreshFails() async {
        let supportedClient = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.bilibiliPgcBrowse]),
            items: [],
            playbackSource: .fixture()
        )
        let offlineClient = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.bilibiliPgcBrowse]),
            items: [],
            playbackSource: .fixture(),
            getServerInfoError: .serverUnavailable
        )
        let clientFactory = CacheLibraryTestClientFactory([supportedClient, offlineClient])
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "pgc.local",
            defaults: defaults,
            clientFactory: { _ in clientFactory.next() }
        )

        let firstRefreshResult = await model.refresh()
        XCTAssertEqual(firstRefreshResult, .succeeded)
        XCTAssertNotNil(model.bilibiliPgcBrowseEndpoint)

        let secondRefreshResult = await model.refresh()
        XCTAssertEqual(secondRefreshResult, .failed)

        XCTAssertFalse(model.supportsBilibiliPgcBrowse)
        XCTAssertNil(model.bilibiliPgcBrowseEndpoint)
    }

    @MainActor
    func testResolverSettingsRevisionConflictReloadsAndDiscardsDraft() async throws {
        let original = resolverSettingsFixture(revision: 4)
        let latest = ResolverSettingsSnapshot(
            builtin: original.builtin,
            disabledBuiltinHostIDs: ["builtin.example"],
            custom: [
                ResolverCustomEndpoint(
                    name: "Server edit",
                    origin: "https://server.example/",
                    regions: [.hk],
                    enabled: true
                )
            ],
            revision: 5
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.resolverSettingsWrite]),
            items: [],
            playbackSource: .fixture(),
            resolverSettings: original,
            resolverSettingsAfterConflict: latest
        )
        let model = ResolverSettingsViewModel(client: client)
        await model.load()
        try model.addCustom(name: "Local draft", origin: "https://draft.example", regions: [.all])

        await model.save()

        XCTAssertEqual(model.snapshot, latest)
        XCTAssertEqual(model.customEndpoints, latest.custom)
        XCTAssertEqual(model.disabledBuiltinHostIDs, Set(latest.disabledBuiltinHostIDs))
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.errorMessage?.contains("unsaved edits were discarded") == true)
    }

    @MainActor
    func testResolverSettingsValidationAndUnknownRegionPreservation() async throws {
        let original = resolverSettingsFixture(revision: 2)
        let client = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.resolverSettingsWrite]),
            items: [],
            playbackSource: .fixture(),
            resolverSettings: original
        )
        let model = ResolverSettingsViewModel(client: client)
        await model.load()

        XCTAssertThrowsError(
            try model.addCustom(name: "bad\u{0001}name", origin: "https://bad.example", regions: [.all]))
        XCTAssertThrowsError(try model.addCustom(name: "No TLS", origin: "http://plain.example", regions: [.all]))
        XCTAssertThrowsError(try model.addCustom(name: "Bad port", origin: "https://bad.example:port", regions: [.all]))
        XCTAssertThrowsError(try model.addCustom(name: "IP literal", origin: "https://192.0.2.1", regions: [.all]))
        XCTAssertThrowsError(try model.addCustom(name: "No region", origin: "https://region.example", regions: []))
        XCTAssertThrowsError(try model.addCustom(name: "Duplicate", origin: "https://builtin.example", regions: [.all]))
        XCTAssertEqual(model.customEndpoints.first?.regions, [ResolverRegion(rawValue: "future-region")])
        XCTAssertTrue(
            ResolverSettingsViewModel.securityWarning.contains("including bundled built-ins and custom resolvers"))
        XCTAssertFalse(ResolverSettingsViewModel.securityWarning.contains("access_key="))
    }

    @MainActor
    func testResolverSettingsSaveSendsExactDraftAndAdvancesRevision() async throws {
        let original = resolverSettingsFixture(revision: 9)
        let client = FakeCacheControlClient(
            serverInfo: .fixture(capabilities: [CacheServerCapability.resolverSettingsWrite]),
            items: [],
            playbackSource: .fixture(),
            resolverSettings: original
        )
        let model = ResolverSettingsViewModel(client: client)
        await model.load()
        model.setBuiltin(original.builtin[0], enabled: false)
        try model.updateCustom(
            at: 0,
            name: "Edited custom",
            origin: "https://edited.example",
            regions: [.hk, .tw],
            enabled: false
        )
        try model.addCustom(name: "New custom", origin: "https://new.example", regions: [.cn])

        await model.save()

        let expectedCustom = [
            ResolverCustomEndpoint(
                name: "Edited custom",
                origin: "https://edited.example/",
                regions: [.hk, .tw],
                enabled: false
            ),
            ResolverCustomEndpoint(
                name: "New custom",
                origin: "https://new.example/",
                regions: [.cn],
                enabled: true
            ),
        ]
        let request = await client.lastResolverSettingsUpdateRequest
        XCTAssertEqual(request?.disabledBuiltinHostIDs, ["builtin.example"])
        XCTAssertEqual(request?.custom, expectedCustom)
        XCTAssertEqual(request?.expectedRevision, 9)
        XCTAssertEqual(model.snapshot?.revision, 10)
        XCTAssertEqual(model.snapshot?.custom, expectedCustom)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasChanges)
    }

    private func resolverSettingsFixture(revision: UInt64) -> ResolverSettingsSnapshot {
        ResolverSettingsSnapshot(
            builtin: [
                ResolverEndpoint(
                    hostID: "builtin.example",
                    name: "Built-in",
                    origin: "https://builtin.example/",
                    regions: [.all]
                )
            ],
            disabledBuiltinHostIDs: [],
            custom: [
                ResolverCustomEndpoint(
                    name: "Future config",
                    origin: "https://future.example/",
                    regions: [ResolverRegion(rawValue: "future-region")],
                    enabled: true
                )
            ],
            revision: revision
        )
    }

    @MainActor
    func testRefreshAcceptsHTTPSCacheServerURL() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Remote cache"),
            items: [
                .fixture(id: "remote-item", title: "Remote cached video")
            ],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "https://cache.example.com",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.usesTLS
                    ? client
                    : FakeCacheControlClient(
                        serverInfo: .fixture(name: "Unexpected plaintext cache"),
                        items: [],
                        playbackSource: .fixture()
                    )
            }
        )

        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.serverAddressText, "https://cache.example.com")
        XCTAssertEqual(model.serverName, "Remote cache")
        XCTAssertEqual(model.items.map(\.id), ["remote-item"])
        XCTAssertEqual(
            defaults.string(forKey: CacheLibraryViewModel.serverAddressDefaultsKey), "https://cache.example.com")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testRefreshLoadsCacheRoots() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            cacheRoots: [
                .fixture(id: "default", label: "Local Cache", freeBytes: 64_000_000, totalBytes: 128_000_000)
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        XCTAssertEqual(model.cacheRoots.map(\.id), ["default"])
        XCTAssertEqual(model.cacheRoots.first?.displayLabel, "Local Cache")
        XCTAssertTrue(model.cacheRootSummary.contains("Local Cache"))
    }

    @MainActor
    func testRefreshLoadsHLSCacheStatusBestEffort() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                maxBytes: 50 * 1_024 * 1_024 * 1_024,
                usedBytes: 45 * 1_024 * 1_024 * 1_024
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 45 * 1_024 * 1_024 * 1_024)

        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 45 * 1_024 * 1_024 * 1_024)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Auto cleanup starts at 90%") == true)
    }

    @MainActor
    func testHLSCacheSummaryIncludesWeakNetworkPolicyStatus() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                weakNetwork: HLSWeakNetworkStatus(
                    state: "HLS_WEAK_NETWORK_STATE_DEGRADED",
                    message: "Weak upstream detected; advertising lower HLS variants temporarily.",
                    degradedSessionCount: 1,
                    unhealthyVariantCount: 1,
                    retryingVariantCount: 0,
                    cacheOnlySessionCount: 0,
                    lastChangedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertTrue(model.hlsCacheSummary?.contains("Weak upstream detected") == true)
    }

    @MainActor
    func testHLSCacheSummaryIncludesWeakNetworkPolicyStatusWhenEvictionDisabled() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                evictionEnabled: false,
                usedBytes: 42,
                weakNetwork: HLSWeakNetworkStatus(
                    state: "HLS_WEAK_NETWORK_STATE_CACHE_ONLY",
                    message: "Serving HLS from local cache while upstream is degraded.",
                    degradedSessionCount: 1,
                    unhealthyVariantCount: 1,
                    retryingVariantCount: 0,
                    cacheOnlySessionCount: 1,
                    lastChangedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertTrue(model.hlsCacheSummary?.contains("Serving HLS from local cache") == true)
    }

    @MainActor
    func testHLSCacheStatusBadgesExposeCacheOnlyWeakNetworkState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                weakNetwork: HLSWeakNetworkStatus(
                    state: "HLS_WEAK_NETWORK_STATE_CACHE_ONLY",
                    message: "Serving HLS from local cache while upstream is degraded.",
                    degradedSessionCount: 1,
                    unhealthyVariantCount: 2,
                    retryingVariantCount: 0,
                    cacheOnlySessionCount: 1,
                    lastChangedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.label), ["Cache-only playback"])
        XCTAssertEqual(model.hlsCacheStatusBadges.first?.tone, .warning)
        XCTAssertTrue(model.hlsCacheStatusBadges.first?.detail?.contains("2 unhealthy variants") == true)
    }

    @MainActor
    func testHLSCacheStatusBadgesExposeUnknownActiveWeakNetworkState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                weakNetwork: HLSWeakNetworkStatus(
                    state: "HLS_WEAK_NETWORK_STATE_CAPTIVE_PORTAL",
                    message: "",
                    degradedSessionCount: 0,
                    unhealthyVariantCount: 0,
                    retryingVariantCount: 0,
                    cacheOnlySessionCount: 0,
                    lastChangedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.label), ["Weak network active"])
        XCTAssertEqual(model.hlsCacheStatusBadges.first?.tone, .warning)
    }

    @MainActor
    func testHLSCacheStatusBadgesExposeQuotaBlockedWithoutTreatingNormalLastChangeAsRecovered() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                maxBytes: 100,
                usedBytes: 95,
                lastEviction: .fixture(targetReached: false, targetUsedBytes: 80),
                weakNetwork: HLSWeakNetworkStatus(
                    state: "HLS_WEAK_NETWORK_STATE_NORMAL",
                    message: "",
                    degradedSessionCount: 0,
                    unhealthyVariantCount: 0,
                    retryingVariantCount: 0,
                    cacheOnlySessionCount: 0,
                    lastChangedAt: Date(timeIntervalSince1970: 100)
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 95)

        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.label), ["Quota blocked"])
        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.tone), [.error])
    }

    @MainActor
    func testHLSCacheStatusBadgesIgnoreStaleQuotaBlockedEvictionAfterUsageDrops() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                maxBytes: 100,
                usedBytes: 85,
                lastEviction: .fixture(targetReached: false, targetUsedBytes: 80)
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 85)

        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.label), ["Near cleanup watermark"])
        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.tone), [.info])
    }

    @MainActor
    func testHLSCacheStatusBadgesIncludeProjectedBytesForQuotaBlockedEviction() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                maxBytes: 100,
                usedBytes: 20,
                lastEviction: .fixture(
                    targetReached: false,
                    targetUsedBytes: 80,
                    projectedAddedBytes: 75
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 20)

        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.label), ["Quota blocked"])
        XCTAssertEqual(model.hlsCacheStatusBadges.map(\.tone), [.error])
    }

    @MainActor
    func testHLSCacheStatusBadgesHandleVeryLargeWatermarksWithoutOverflow() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                maxBytes: .max,
                highWatermarkBytes: .max,
                usedBytes: .max - 1
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: .max - 1)

        XCTAssertEqual(model.hlsCacheStatusBadges.map { $0.label }, ["Near cleanup watermark"])
    }

    @MainActor
    func testHLSCacheSummaryIncludesPlaybackPositionStatus() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                playback: HLSPlaybackProgressStatus(
                    state: "HLS_PLAYBACK_ACTIVITY_STATE_ACTIVE",
                    message: "Playback is active; keeping nearby HLS cache warm.",
                    sessionID: "session-1",
                    libraryItemID: "bilibili.hls.session-1",
                    variantID: "h264",
                    playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                    positionSeconds: 83,
                    durationSeconds: 300,
                    lastIntent: "PLAYBACK_PROGRESS_INTENT_PLAYING",
                    updatedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertTrue(model.hlsCacheSummary?.contains("Active playback at 1:23 of 5:00") == true)
    }

    @MainActor
    func testManualHLSCacheStatusRefreshUpdatesPlaybackPositionSummary() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                playback: HLSPlaybackProgressStatus(
                    state: "HLS_PLAYBACK_ACTIVITY_STATE_ACTIVE",
                    message: "Playback is active; keeping nearby HLS cache warm.",
                    sessionID: "session-1",
                    libraryItemID: "bilibili.hls.session-1",
                    variantID: "h264",
                    playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                    positionSeconds: 83,
                    durationSeconds: 300,
                    lastIntent: "PLAYBACK_PROGRESS_INTENT_PLAYING",
                    updatedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)
        let callCountBeforeManualRefresh = await client.hlsCacheStatusCallCount

        await model.refreshHLSCacheStatus()

        let callCountAfterManualRefresh = await client.hlsCacheStatusCallCount
        XCTAssertEqual(callCountAfterManualRefresh, callCountBeforeManualRefresh + 1)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Active playback at 1:23 of 5:00") == true)
    }

    @MainActor
    func testManualHLSCacheStatusRefreshWorksBeforeLibraryIsLoaded() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                playback: HLSPlaybackProgressStatus(
                    state: "HLS_PLAYBACK_ACTIVITY_STATE_ACTIVE",
                    message: "Playback is active; keeping nearby HLS cache warm.",
                    sessionID: "session-1",
                    libraryItemID: "bilibili.hls.session-1",
                    variantID: "h264",
                    playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                    positionSeconds: 83,
                    durationSeconds: 300,
                    lastIntent: "PLAYBACK_PROGRESS_INTENT_PLAYING",
                    updatedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refreshHLSCacheStatus()

        let hlsCacheStatusCallCount = await client.hlsCacheStatusCallCount
        XCTAssertEqual(hlsCacheStatusCallCount, 1)
        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 42)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Active playback at 1:23 of 5:00") == true)
    }

    @MainActor
    func testManualHLSCacheStatusRefreshKeepsLatestResponseWhenEarlierRefreshCompletesLast() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatusResponses: [
                .fixture(
                    usedBytes: 21,
                    playback: HLSPlaybackProgressStatus(
                        state: "HLS_PLAYBACK_ACTIVITY_STATE_RECENTLY_STOPPED",
                        message: "Playback stopped; keeping the HLS cache session recent briefly.",
                        sessionID: "session-1",
                        libraryItemID: "bilibili.hls.session-1",
                        variantID: "h264",
                        playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                        positionSeconds: 120,
                        durationSeconds: nil,
                        lastIntent: "PLAYBACK_PROGRESS_INTENT_STOPPED",
                        updatedAt: nil
                    )
                ),
                .fixture(
                    usedBytes: 84,
                    playback: HLSPlaybackProgressStatus(
                        state: "HLS_PLAYBACK_ACTIVITY_STATE_ACTIVE",
                        message: "Playback is active; keeping nearby HLS cache warm.",
                        sessionID: "session-2",
                        libraryItemID: "bilibili.hls.session-2",
                        variantID: "h264",
                        playbackURI: "http://mac-mini.local:8080/hls/session-2/master.m3u8",
                        positionSeconds: 83,
                        durationSeconds: 300,
                        lastIntent: "PLAYBACK_PROGRESS_INTENT_PLAYING",
                        updatedAt: nil
                    )
                ),
            ],
            suspendedHLSCacheStatusCallCounts: [1]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let firstRefresh = Task {
            await model.refreshHLSCacheStatus()
        }
        await client.waitForHLSCacheStatusRequest(callCount: 1)

        let secondRefresh = Task {
            await model.refreshHLSCacheStatus()
        }
        await client.waitForHLSCacheStatusRequest(callCount: 2)
        await secondRefresh.value

        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 84)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Active playback at 1:23 of 5:00") == true)

        await client.releaseHLSCacheStatusRequest(callCount: 1)
        await firstRefresh.value

        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 84)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Active playback at 1:23 of 5:00") == true)
    }

    @MainActor
    func testManualHLSCacheStatusRefreshCancelsInFlightScheduledRefresh() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatusResponses: [
                .fixture(usedBytes: 42),
                .fixture(
                    usedBytes: 84,
                    playback: HLSPlaybackProgressStatus(
                        state: "HLS_PLAYBACK_ACTIVITY_STATE_RECENTLY_STOPPED",
                        message: "Playback stopped; keeping the HLS cache session recent briefly.",
                        sessionID: "session-1",
                        libraryItemID: "bilibili.hls.session-1",
                        variantID: "h264",
                        playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                        positionSeconds: 120,
                        durationSeconds: nil,
                        lastIntent: "PLAYBACK_PROGRESS_INTENT_STOPPED",
                        updatedAt: nil
                    )
                ),
            ],
            suspendedHLSCacheStatusCallCounts: [1]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await client.waitForHLSCacheStatusRequest(callCount: 1)

        let manualRefresh = Task {
            await model.refreshHLSCacheStatus()
        }
        await client.waitForHLSCacheStatusRequest(callCount: 2)
        await manualRefresh.value

        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 84)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Last playback stopped at 2:00") == true)

        await client.releaseHLSCacheStatusRequest(callCount: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(model.hlsCacheStatus?.usedBytes, 84)
        XCTAssertTrue(model.hlsCacheSummary?.contains("Last playback stopped at 2:00") == true)
    }

    @MainActor
    func testHLSCacheSummaryIncludesRecentlyStoppedPlaybackPositionStatus() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(
                usedBytes: 42,
                playback: HLSPlaybackProgressStatus(
                    state: "HLS_PLAYBACK_ACTIVITY_STATE_RECENTLY_STOPPED",
                    message: "Playback stopped; keeping the HLS cache session recent briefly.",
                    sessionID: "session-1",
                    libraryItemID: "bilibili.hls.session-1",
                    variantID: "h264",
                    playbackURI: "http://mac-mini.local:8080/hls/session-1/master.m3u8",
                    positionSeconds: 120,
                    durationSeconds: nil,
                    lastIntent: "PLAYBACK_PROGRESS_INTENT_STOPPED",
                    updatedAt: nil
                )
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        _ = await model.refresh()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)

        XCTAssertTrue(model.hlsCacheSummary?.contains("Last playback stopped at 2:00") == true)
    }

    @MainActor
    func testRefreshDoesNotWaitForSlowHLSCacheStatus() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(),
            hlsCacheStatus: .fixture(usedBytes: 42),
            suspendHLSCacheStatusUntilReleased: true
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        XCTAssertNil(model.hlsCacheStatus)

        await client.waitForHLSCacheStatusRequest()
        await client.releaseHLSCacheStatusRequest()
        await waitForHLSCacheStatus(on: model, usedBytes: 42)
    }

    @MainActor
    func testRefreshIgnoresUnsupportedHLSCacheStatus() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        XCTAssertNil(model.hlsCacheStatus)
        XCTAssertNil(model.hlsCacheSummary)
    }

    @MainActor
    func testDeleteItemRefreshesCacheRoots() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(),
            cacheRootResponses: [
                [.fixture(id: "default", label: "Local Cache", freeBytes: 64_000_000, totalBytes: 128_000_000)],
                [.fixture(id: "default", label: "Local Cache", freeBytes: 96_000_000, totalBytes: 128_000_000)],
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertEqual(model.cacheRoots.first?.freeBytes, 64_000_000)

        let deleted = await model.deleteItem(item)

        XCTAssertTrue(deleted)
        XCTAssertEqual(model.cacheRoots.first?.freeBytes, 96_000_000)
    }

    @MainActor
    func testDeleteItemConfirmsBeforeAdvisoryRefreshCompletes() async throws {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            ),
            suspendedCacheRootCallCounts: [2],
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let preparedURL = await model.playbackURL(for: item)
        XCTAssertNotNil(preparedURL)
        model.finishPreparedPlayback(for: item, didStartPlayback: true)
        XCTAssertTrue(model.isActivePlaybackItem(item))

        var didConfirmDelete = false
        let deleteTask = Task {
            await model.deleteItem(item) {
                didConfirmDelete = true
            }
        }
        await client.waitForDeleteRequest(itemID: "item-a")
        await client.releaseDeleteRequest(itemID: "item-a")
        await client.waitForCacheRootRequest(callCount: 2)

        XCTAssertTrue(didConfirmDelete)
        XCTAssertFalse(model.isActivePlaybackItem(item))
        XCTAssertTrue(model.deletingItemIDs.contains("item-a"))

        await client.releaseCacheRootRequest(callCount: 2)
        let deleted = await deleteTask.value

        XCTAssertTrue(deleted)
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
    }

    @MainActor
    func testDeleteItemDoesNotMutateNewEndpointAfterAdvisoryRefresh() async {
        let originalItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let replacementItem = CacheLibraryItem.fixture(id: "item-a", title: "Server B item")
        let originalClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [originalItem],
            playbackSource: .fixture(),
            suspendedCacheRootCallCounts: [2]
        )
        let replacementClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server B"),
            items: [replacementItem],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.host == "server-a.local" ? originalClient : replacementClient
            }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(originalItem)
        }
        await originalClient.waitForCacheRootRequest(callCount: 2)

        model.serverAddressText = "server-b.local:50051"
        await model.refresh()
        await originalClient.releaseCacheRootRequest(callCount: 2)
        let deleted = await deleteTask.value

        XCTAssertTrue(deleted)
        XCTAssertEqual(model.serverName, "Server B")
        XCTAssertEqual(model.items.map(\.displayTitle), ["Server B item"])
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server B.")
    }

    @MainActor
    func testStaleDeleteConfirmationDoesNotMutateNewEndpointPlaybackOrDeleteState() async {
        let originalItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let replacementItem = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server B item",
            variants: [.fixture(id: "original")]
        )
        let originalClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [originalItem],
            playbackSource: .fixture(),
            suspendedDeleteItemIDs: ["item-a"]
        )
        let replacementClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server B"),
            items: [replacementItem],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://server-b.local:8080/media/item-a/original"
            ),
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.host == "server-a.local" ? originalClient : replacementClient
            }
        )

        await model.refresh()
        var originalDeleteConfirmed = false
        let originalDeleteTask = Task {
            await model.deleteItem(originalItem) {
                originalDeleteConfirmed = true
            }
        }
        await originalClient.waitForDeleteRequest(itemID: "item-a")

        model.serverAddressText = "server-b.local:50051"
        await model.refresh()
        let preparedURL = await model.playbackURL(for: replacementItem)
        XCTAssertNotNil(preparedURL)
        model.finishPreparedPlayback(for: replacementItem, didStartPlayback: true)
        XCTAssertTrue(model.isActivePlaybackItem(replacementItem))

        var replacementDeleteConfirmed = false
        let replacementDeleteTask = Task {
            await model.deleteItem(replacementItem) {
                replacementDeleteConfirmed = true
            }
        }
        await replacementClient.waitForDeleteRequest(itemID: "item-a")

        await originalClient.releaseDeleteRequest(itemID: "item-a")
        let originalDeleted = await originalDeleteTask.value

        XCTAssertTrue(originalDeleted)
        XCTAssertFalse(originalDeleteConfirmed)
        XCTAssertTrue(model.isActivePlaybackItem(replacementItem))
        XCTAssertTrue(model.deletingItemIDs.contains("item-a"))

        await replacementClient.releaseDeleteRequest(itemID: "item-a")
        let replacementDeleted = await replacementDeleteTask.value

        XCTAssertTrue(replacementDeleted)
        XCTAssertTrue(replacementDeleteConfirmed)
        XCTAssertFalse(model.isActivePlaybackItem(replacementItem))
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
    }

    @MainActor
    func testDeleteItemErrorDoesNotMutateNewEndpointAfterAddressChange() async {
        let originalItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let replacementItem = CacheLibraryItem.fixture(id: "item-a", title: "Server B item")
        let originalClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [originalItem],
            playbackSource: .fixture(),
            deleteError: .serverUnavailable,
            suspendedDeleteItemIDs: ["item-a"]
        )
        let replacementClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server B"),
            items: [replacementItem],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.host == "server-a.local" ? originalClient : replacementClient
            }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(originalItem)
        }
        await originalClient.waitForDeleteRequest(itemID: "item-a")

        model.serverAddressText = "server-b.local:50051"
        await model.refresh()
        await originalClient.releaseDeleteRequest(itemID: "item-a")
        let deleted = await deleteTask.value

        XCTAssertFalse(deleted)
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
        XCTAssertEqual(model.serverName, "Server B")
        XCTAssertEqual(model.items.map(\.displayTitle), ["Server B item"])
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server B.")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testDeleteItemRequiresServerCapability() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A", capabilities: []),
            items: [item],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleted = await model.deleteItem(item)

        XCTAssertFalse(deleted)
        XCTAssertFalse(model.canDelete(item))
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        let requestedDeleteItemIDs = await client.requestedDeleteItemIDs
        XCTAssertTrue(requestedDeleteItemIDs.isEmpty)
    }

    @MainActor
    func testReadOnlyListedItemCannotBeDeletedUsingStaleWritableArgument() async {
        let listedItem = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Imported media",
            readOnly: true
        )
        let staleWritableItem = CacheLibraryItem.fixture(id: "item-a", title: "Imported media")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [listedItem],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        XCTAssertFalse(model.canDelete(staleWritableItem))
        let deleted = await model.deleteItem(staleWritableItem)
        XCTAssertFalse(deleted)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        let requestedDeleteItemIDs = await client.requestedDeleteItemIDs
        XCTAssertTrue(requestedDeleteItemIDs.isEmpty)
    }

    @MainActor
    func testCanDeleteUsesCurrentlyListedReadOnlyState() async {
        let listedItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let staleReadOnlyItem = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            readOnly: true
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [listedItem],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        XCTAssertTrue(model.canDelete(staleReadOnlyItem))
    }

    @MainActor
    func testDeleteItemRemovesLoadedItemAndCallsClient() async {
        let firstItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let secondItem = CacheLibraryItem.fixture(id: "item-b", title: "Server B item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [firstItem, secondItem],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleted = await model.deleteItem(firstItem)

        XCTAssertTrue(deleted)
        XCTAssertEqual(model.items.map(\.id), ["item-b"])
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(
            model.statusMessage, "Deleted Server A item from Server A. Loaded 1 cached item(s) from Server A.")
        let requestedDeleteItemIDs = await client.requestedDeleteItemIDs
        XCTAssertEqual(requestedDeleteItemIDs, ["item-a"])
    }

    @MainActor
    func testDeleteItemReloadsFirstPageWhenMoreItemsAreAvailable() async {
        let firstItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let secondItem = CacheLibraryItem.fixture(id: "item-b", title: "Server B item")
        let thirdItem = CacheLibraryItem.fixture(id: "item-c", title: "Server C item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPageResponsesByToken: [
                "": [
                    CacheLibraryItemsPage(items: [firstItem, secondItem], nextPageToken: "2"),
                    CacheLibraryItemsPage(items: [secondItem, thirdItem], nextPageToken: ""),
                ],
                "2": [
                    CacheLibraryItemsPage(items: [thirdItem], nextPageToken: "")
                ],
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), ["item-a", "item-b"])
        XCTAssertTrue(model.hasMoreItems)

        let deleted = await model.deleteItem(firstItem)

        XCTAssertTrue(deleted)
        XCTAssertEqual(model.items.map(\.id), ["item-b", "item-c"])
        XCTAssertFalse(model.hasMoreItems)
        let requestedPageTokens = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokens, ["", ""])

        await model.loadMore()

        let requestedPageTokensAfterLoadMore = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokensAfterLoadMore, ["", ""])
    }

    @MainActor
    func testDeleteItemRemovesStaleRowWhenServerReportsAlreadyDeleted() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(),
            deleteResponsesByItemID: ["item-a": false]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleted = await model.deleteItem(item)

        XCTAssertTrue(deleted)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(
            model.statusMessage,
            "Removed stale Server A item from Server A. Loaded 0 cached item(s) from Server A."
        )
    }

    @MainActor
    func testLoadMoreDisablesDeleteUntilPageCompletes() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(items: [item], nextPageToken: "1"),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
            ],
            suspendedLibraryPageTokens: ["1"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let loadMoreTask = Task {
            await model.loadMore()
        }
        await client.waitForLibraryPageRequest(pageToken: "1")

        XCTAssertTrue(model.isLoadingMore)
        XCTAssertFalse(model.canDelete(item))
        let deleted = await model.deleteItem(item)

        XCTAssertFalse(deleted)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        let requestedDeleteItemIDs = await client.requestedDeleteItemIDs
        XCTAssertTrue(requestedDeleteItemIDs.isEmpty)

        await client.releaseLibraryPageRequest(pageToken: "1")
        await loadMoreTask.value

        XCTAssertFalse(model.isLoadingMore)
        XCTAssertTrue(model.canDelete(item))
        XCTAssertEqual(model.items.map(\.id), ["item-a", "item-b"])
    }

    @MainActor
    func testDeleteDisablesLoadMoreUntilDeleteCompletes() async {
        let firstItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let secondItem = CacheLibraryItem.fixture(id: "item-b", title: "Server B item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPageResponsesByToken: [
                "": [
                    CacheLibraryItemsPage(items: [firstItem], nextPageToken: "1"),
                    CacheLibraryItemsPage(items: [secondItem], nextPageToken: ""),
                ],
                "1": [
                    CacheLibraryItemsPage(items: [secondItem], nextPageToken: "")
                ],
            ],
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(firstItem)
        }
        await client.waitForDeleteRequest(itemID: "item-a")

        XCTAssertTrue(model.deletingItemIDs.contains("item-a"))
        XCTAssertFalse(model.canLoadMore)
        await model.loadMore()

        let requestedPageTokensBeforeDeleteCompletes = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokensBeforeDeleteCompletes, [""])

        await client.releaseDeleteRequest(itemID: "item-a")
        let deleted = await deleteTask.value

        XCTAssertTrue(deleted)
        XCTAssertFalse(model.deletingItemIDs.contains("item-a"))
        XCTAssertEqual(model.items.map(\.id), ["item-b"])
        let requestedPageTokensAfterDeleteCompletes = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokensAfterDeleteCompletes, ["", ""])
    }

    @MainActor
    func testDeleteDisablesOtherDeletesUntilDeleteCompletes() async {
        let firstItem = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let secondItem = CacheLibraryItem.fixture(id: "item-b", title: "Server B item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [firstItem, secondItem],
            playbackSource: .fixture(),
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(firstItem)
        }
        await client.waitForDeleteRequest(itemID: "item-a")

        XCTAssertTrue(model.deletingItemIDs.contains("item-a"))
        XCTAssertFalse(model.canDelete(secondItem))
        let secondDeleted = await model.deleteItem(secondItem)

        XCTAssertFalse(secondDeleted)
        let requestedItemIDsBeforeRelease = await client.requestedDeleteItemIDs
        XCTAssertEqual(requestedItemIDsBeforeRelease, ["item-a"])

        await client.releaseDeleteRequest(itemID: "item-a")
        let firstDeleted = await deleteTask.value

        XCTAssertTrue(firstDeleted)
        XCTAssertTrue(model.deletingItemIDs.isEmpty)
        XCTAssertTrue(model.canDelete(secondItem))
    }

    @MainActor
    func testDeleteDisablesRefreshUntilDeleteCompletes() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(),
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(item)
        }
        await client.waitForDeleteRequest(itemID: "item-a")

        XCTAssertFalse(model.canRefresh)
        await model.refresh()
        XCTAssertTrue(model.deletingItemIDs.contains("item-a"))

        await client.releaseDeleteRequest(itemID: "item-a")
        let deleted = await deleteTask.value

        XCTAssertTrue(deleted)
        XCTAssertTrue(model.canRefresh)
        XCTAssertTrue(model.items.isEmpty)
        let getServerInfoCallCount = await client.getServerInfoCallCount
        XCTAssertEqual(getServerInfoCallCount, 1)
    }

    @MainActor
    func testDeleteDisablesPlaybackForDeletingItem() async {
        let item = CacheLibraryItem.fixture(id: "item-a", title: "Server A item")
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(),
            suspendedDeleteItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let deleteTask = Task {
            await model.deleteItem(item)
        }
        await client.waitForDeleteRequest(itemID: "item-a")

        let playbackURL = await model.playbackURL(for: item)

        XCTAssertNil(playbackURL)
        let requestedPlayback = await client.requestedPlayback
        XCTAssertNil(requestedPlayback)

        await client.releaseDeleteRequest(itemID: "item-a")
        _ = await deleteTask.value
    }

    @MainActor
    func testDeleteItemClearsCachedPlaybackStatusForDeletedItem() async throws {
        let (cacheModel, _) = try await makeConfirmedCachedPlayback()
        let item = try XCTUnwrap(cacheModel.items.first)

        XCTAssertEqual(cacheModel.statusMessage, "Playing Server A item from Server A.")
        XCTAssertTrue(cacheModel.isActivePlaybackItem(item))

        let deleted = await cacheModel.deleteItem(item)

        XCTAssertTrue(deleted)
        XCTAssertTrue(cacheModel.items.isEmpty)
        XCTAssertFalse(cacheModel.isActivePlaybackItem(item))
        XCTAssertEqual(
            cacheModel.statusMessage, "Deleted Server A item from Server A. Loaded 0 cached item(s) from Server A.")
    }

    @MainActor
    func testPlaybackURLRequestsPrimaryVariant() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(),
            items: [],
            playbackSource: .fixture(uri: "http://mac-mini.local:8080/media/item-1/original")
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "mac-mini.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )
        let item = CacheLibraryItem.fixture(
            id: "item-1",
            title: "Cached video",
            variants: [.fixture(id: "original")]
        )

        await model.refresh()
        let url = await model.playbackURL(for: item)

        XCTAssertEqual(url?.absoluteString, "http://mac-mini.local:8080/media/item-1/original")
        XCTAssertEqual(model.statusMessage, "Prepared Cached video from Mac mini cache.")
        let requestedPlayback = await client.requestedPlayback
        XCTAssertEqual(requestedPlayback?.itemID, "item-1")
        XCTAssertEqual(requestedPlayback?.variantID, "original")
    }

    @MainActor
    func testPlaybackURLRejectsSchemelessPlaybackSourceURI() async {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "mac-mini.local:8080/media/item-a/original"
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(for: item)

        XCTAssertNil(url)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Cannot play Server A item.")
        XCTAssertEqual(model.errorMessage, "Cache server returned a non-HTTP playback URL.")
    }

    @MainActor
    func testConfirmedPreparedPlaybackUpdatesPlayingStatus() async throws {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(for: item)
        let playerModel = PlayerViewModel(defaults: defaults, autoplay: false)
        let sequence = playerModel.manualInteractionSequence
        let didStartPlayback = playerModel.loadTransient(
            streamURLText: try XCTUnwrap(url).absoluteString,
            ifManualInteractionSequenceMatches: sequence
        )
        model.finishPreparedPlayback(for: item, didStartPlayback: didStartPlayback)

        XCTAssertTrue(didStartPlayback)
        XCTAssertEqual(model.statusMessage, "Playing Server A item from Server A.")
    }

    @MainActor
    func testPreparedPlaybackRejectedAfterManualInteractionDoesNotShowPlayingStatus() async throws {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(for: item)
        let playerModel = PlayerViewModel(defaults: defaults, autoplay: false)
        let staleSequence = playerModel.manualInteractionSequence
        playerModel.load(streamURLText: "example.com/manual.m3u8")
        let didStartPlayback = playerModel.loadTransient(
            streamURLText: try XCTUnwrap(url).absoluteString,
            ifManualInteractionSequenceMatches: staleSequence
        )
        model.finishPreparedPlayback(for: item, didStartPlayback: didStartPlayback)

        XCTAssertFalse(didStartPlayback)
        XCTAssertEqual(playerModel.loadedURL?.absoluteString, "http://example.com/manual.m3u8")
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server A.")
    }

    @MainActor
    func testClearPlaybackStatusRestoresLoadedLibraryAfterCachedPlayback() async throws {
        let (cacheModel, _) = try await makeConfirmedCachedPlayback()

        cacheModel.clearPlaybackStatus()

        XCTAssertFalse(cacheModel.isLoading)
        XCTAssertNil(cacheModel.errorMessage)
        XCTAssertEqual(cacheModel.statusMessage, "Loaded 1 cached item(s) from Server A.")
    }

    @MainActor
    func testManualStopClearsCachedPlaybackStatus() async throws {
        let (cacheModel, playerModel) = try await makeConfirmedCachedPlayback()

        cacheModel.clearPlaybackStatus()
        playerModel.stop()

        XCTAssertEqual(cacheModel.statusMessage, "Loaded 1 cached item(s) from Server A.")
        XCTAssertEqual(playerModel.statusMessage, "Stopped.")
    }

    @MainActor
    func testManualClearClearsCachedPlaybackStatus() async throws {
        let (cacheModel, playerModel) = try await makeConfirmedCachedPlayback()

        cacheModel.clearPlaybackStatus()
        playerModel.clear()

        XCTAssertEqual(cacheModel.statusMessage, "Loaded 1 cached item(s) from Server A.")
        XCTAssertEqual(playerModel.statusMessage, "Ready for an HTTP or HTTPS stream on your network.")
    }

    @MainActor
    func testManualPlayClearsCachedPlaybackStatus() async throws {
        let (cacheModel, playerModel) = try await makeConfirmedCachedPlayback()

        cacheModel.clearPlaybackStatus()
        playerModel.load(streamURLText: "example.com/manual.m3u8")

        XCTAssertEqual(cacheModel.statusMessage, "Loaded 1 cached item(s) from Server A.")
        XCTAssertEqual(playerModel.loadedURL?.absoluteString, "http://example.com/manual.m3u8")
        XCTAssertEqual(playerModel.statusMessage, "Playing http://example.com/manual.m3u8")
    }

    @MainActor
    func testClearPlaybackStatusCancelsPendingCachedPlayback() async {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            ),
            suspendedPlaybackItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let pendingPlayback = Task {
            await model.playbackURL(for: item)
        }
        await client.waitForPlaybackSourceRequest(itemID: "item-a")

        XCTAssertTrue(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Preparing Server A item...")

        model.clearPlaybackStatus()
        await client.releasePlaybackSourceRequest(itemID: "item-a")
        let url = await pendingPlayback.value

        XCTAssertNil(url)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server A.")
    }

    @MainActor
    func testStalePlaybackResultDoesNotReturnURLForEarlierSelection() async {
        let firstItem = CacheLibraryItem.fixture(
            id: "item-a",
            title: "First cached video",
            variants: [.fixture(id: "original")]
        )
        let secondItem = CacheLibraryItem.fixture(
            id: "item-b",
            title: "Second cached video",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [firstItem, secondItem],
            playbackSource: .fixture(),
            playbackSourcesByItemID: [
                "item-a": .fixture(
                    itemID: "item-a",
                    uri: "http://mac-mini.local:8080/media/item-a/original"
                ),
                "item-b": .fixture(
                    itemID: "item-b",
                    uri: "http://mac-mini.local:8080/media/item-b/original"
                ),
            ],
            suspendedPlaybackItemIDs: ["item-a"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        let stalePlayback = Task {
            await model.playbackURL(for: firstItem)
        }
        await client.waitForPlaybackSourceRequest(itemID: "item-a")

        let latestURL = await model.playbackURL(for: secondItem)
        await client.releasePlaybackSourceRequest(itemID: "item-a")
        let staleURL = await stalePlayback.value

        XCTAssertNil(staleURL)
        XCTAssertEqual(latestURL?.absoluteString, "http://mac-mini.local:8080/media/item-b/original")
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Prepared Second cached video from Server A.")
    }

    @MainActor
    func testPlaybackURLRejectsItemsWithoutPlayableVariants() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(
            for: .fixture(id: "item-without-variants", title: "No variant item", variants: [])
        )

        XCTAssertNil(url)
        let requestedPlayback = await client.requestedPlayback
        XCTAssertNil(requestedPlayback)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Cannot play No variant item.")
        XCTAssertEqual(model.errorMessage, "Cached item has no playable media variants.")
    }

    @MainActor
    func testPlaybackURLRejectsUnsupportedVariantProtocol() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(
            for: .fixture(
                id: "item-with-unsupported-variant",
                title: "Unsupported variant item",
                variants: [.fixture(id: "dash", playbackProtocol: "dash")]
            )
        )

        XCTAssertNil(url)
        let requestedPlayback = await client.requestedPlayback
        XCTAssertNil(requestedPlayback)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Cannot play Unsupported variant item.")
        XCTAssertEqual(model.errorMessage, "Cached item has no playable media variants.")
    }

    @MainActor
    func testPlaybackURLRejectsUnsupportedPlaybackSourceProtocol() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(
                itemID: "item-with-unsupported-source",
                playbackProtocol: "dash"
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(
            for: .fixture(
                id: "item-with-unsupported-source",
                title: "Unsupported source item",
                variants: [.fixture(id: "original", playbackProtocol: "httpFile")]
            )
        )

        XCTAssertNil(url)
        let requestedPlayback = await client.requestedPlayback
        XCTAssertEqual(requestedPlayback?.itemID, "item-with-unsupported-source")
        XCTAssertEqual(requestedPlayback?.variantID, "original")
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Cannot play Unsupported source item.")
        XCTAssertEqual(model.errorMessage, "Cache server returned an unsupported playback protocol.")
    }

    @MainActor
    func testPlaybackURLRejectsMismatchedPlaybackSourceIdentity() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(
                itemID: "different-item",
                variantID: "different-variant",
                uri: "http://mac-mini.local:8080/media/different-item/different-variant"
            )
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(
            for: .fixture(
                id: "item-a",
                title: "Server A item",
                variants: [.fixture(id: "original", playbackProtocol: "httpFile")]
            )
        )

        XCTAssertNil(url)
        let requestedPlayback = await client.requestedPlayback
        XCTAssertEqual(requestedPlayback?.itemID, "item-a")
        XCTAssertEqual(requestedPlayback?.variantID, "original")
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Cannot play Server A item.")
        XCTAssertEqual(model.errorMessage, "Cache server returned a mismatched playback source.")
    }

    @MainActor
    func testInvalidServerAddressDoesNotCallClient() async {
        let client = FakeCacheControlClient(serverInfo: .fixture(), items: [], playbackSource: .fixture())
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "https://mac-mini.local:50051/grpc",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        XCTAssertEqual(model.statusMessage, "Cache server address is invalid.")
        XCTAssertNotNil(model.errorMessage)
        let getServerInfoCallCount = await client.getServerInfoCallCount
        XCTAssertEqual(getServerInfoCallCount, 0)
    }

    @MainActor
    func testServerAddressChangeClearsLoadedLibraryItems() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), ["item-a"])

        model.serverAddressText = "server-b.local:50051"

        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Refresh cache server to load videos.")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testClearingServerAddressRemovesSavedAddress() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertEqual(defaults.string(forKey: CacheLibraryViewModel.serverAddressDefaultsKey), "server-a.local:50051")

        model.serverAddressText = " "

        XCTAssertNil(defaults.string(forKey: CacheLibraryViewModel.serverAddressDefaultsKey))
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Cache server not connected.")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testInvalidAddressDuringInitialRefreshClearsLoadingState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            suspendServerInfoUntilReleased: true
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let initialRefresh = Task {
            await model.refresh()
        }
        await client.waitForServerInfoRequest()
        XCTAssertTrue(model.isLoading)

        model.serverAddressText = "https://server-a.local:50051/grpc"

        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Cache server address is invalid.")
        XCTAssertNotNil(model.errorMessage)

        await client.releaseServerInfoRequests()
        _ = await initialRefresh.value

        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Cache server address is invalid.")
        XCTAssertNotNil(model.errorMessage)
    }

    @MainActor
    func testRefreshRequestsFirstLibraryPage() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        let requestedPageSizes = await client.requestedLibraryPageSizes
        let requestedPageTokens = await client.requestedLibraryPageTokens
        let requestedSearchTexts = await client.requestedLibrarySearchTexts
        XCTAssertEqual(requestedPageSizes, [50])
        XCTAssertEqual(requestedPageTokens, [""])
        XCTAssertEqual(requestedSearchTexts, [nil])
    }

    @MainActor
    func testRefreshAppliesSearchTextToFirstLibraryPage() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        model.searchText = "  ocean clip  "
        await model.refresh()

        let requestedSearchTexts = await client.requestedLibrarySearchTexts
        XCTAssertEqual(requestedSearchTexts, ["ocean clip"])
        XCTAssertEqual(model.activeSearchText, "ocean clip")
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) matching \"ocean clip\" from Server A.")
    }

    @MainActor
    func testLoadMoreAppendsNextLibraryPage() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-a", title: "Server A item")],
                    nextPageToken: "1"
                ),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        model.searchText = "clip"
        await model.refresh()

        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        XCTAssertTrue(model.hasMoreItems)
        XCTAssertTrue(model.canLoadMore)
        XCTAssertEqual(
            model.statusMessage, "Loaded 1 cached item(s) matching \"clip\" from Server A. More items available.")

        await model.loadMore()

        let requestedPageTokens = await client.requestedLibraryPageTokens
        let requestedSearchTexts = await client.requestedLibrarySearchTexts
        XCTAssertEqual(requestedPageTokens, ["", "1"])
        XCTAssertEqual(requestedSearchTexts, ["clip", "clip"])
        XCTAssertEqual(model.items.map(\.id), ["item-a", "item-b"])
        XCTAssertFalse(model.hasMoreItems)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.statusMessage, "Loaded 2 cached item(s) matching \"clip\" from Server A.")
    }

    @MainActor
    func testLoadMoreAppendsAfterEmptyPageWithNextPageToken() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [],
                    nextPageToken: "1"
                ),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()

        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hasMoreItems)
        XCTAssertTrue(model.canLoadMore)
        XCTAssertEqual(model.statusMessage, "Loaded 0 cached item(s) from Server A. More items available.")

        await model.loadMore()

        let requestedPageTokens = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokens, ["", "1"])
        XCTAssertEqual(model.items.map(\.id), ["item-b"])
        XCTAssertFalse(model.hasMoreItems)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server A.")
    }

    @MainActor
    func testLoadMoreRejectsRepeatedNextPageToken() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-a", title: "Server A item")],
                    nextPageToken: "1"
                ),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: "1"
                ),
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        await model.loadMore()

        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        XCTAssertFalse(model.hasMoreItems)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.errorMessage, "Cache server returned a repeated library page token.")
        XCTAssertEqual(model.statusMessage, "Could not load more cached videos.")
    }

    @MainActor
    func testRefreshSupersedesLoadMoreAndClearsLoadingMoreState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-a", title: "Server A item")],
                    nextPageToken: "1"
                ),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
            ],
            suspendedLibraryPageTokens: ["1"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
        XCTAssertTrue(model.canLoadMore)

        let loadMoreTask = Task {
            await model.loadMore()
        }
        await client.waitForLibraryPageRequest(pageToken: "1")
        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isLoadingMore)

        await model.refresh()

        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])

        await client.releaseLibraryPageRequest(pageToken: "1")
        await loadMoreTask.value

        let requestedPageTokens = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokens, ["", "1", ""])
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
    }

    @MainActor
    func testStaleLoadMoreDoesNotClearNewLoadMoreState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByRequest: [
                LibraryPageRequestKey(pageToken: "", searchText: nil): CacheLibraryItemsPage(
                    items: [.fixture(id: "item-a", title: "Server A item")],
                    nextPageToken: "1"
                ),
                LibraryPageRequestKey(pageToken: "1", searchText: nil): CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
                LibraryPageRequestKey(pageToken: "", searchText: "new query"): CacheLibraryItemsPage(
                    items: [.fixture(id: "item-c", title: "Server C item")],
                    nextPageToken: "2"
                ),
                LibraryPageRequestKey(pageToken: "2", searchText: "new query"): CacheLibraryItemsPage(
                    items: [.fixture(id: "item-d", title: "Server D item")],
                    nextPageToken: ""
                ),
            ],
            suspendedLibraryPageTokens: ["1", "2"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let staleLoadMore = Task {
            await model.loadMore()
        }
        await client.waitForLibraryPageRequest(pageToken: "1")
        XCTAssertTrue(model.isLoadingMore)

        model.searchText = "new query"
        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), ["item-c"])
        XCTAssertTrue(model.canLoadMore)
        XCTAssertFalse(model.isLoadingMore)

        let currentLoadMore = Task {
            await model.loadMore()
        }
        await client.waitForLibraryPageRequest(pageToken: "2")
        XCTAssertTrue(model.isLoadingMore)

        await client.releaseLibraryPageRequest(pageToken: "1")
        await staleLoadMore.value

        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isLoadingMore)
        XCTAssertEqual(model.items.map(\.id), ["item-c"])

        await client.releaseLibraryPageRequest(pageToken: "2")
        await currentLoadMore.value

        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertEqual(model.items.map(\.id), ["item-c", "item-d"])
    }

    @MainActor
    func testClearPlaybackStatusDoesNotEnableConcurrentLoadMore() async {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            ),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [item],
                    nextPageToken: "1"
                ),
                "1": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-b", title: "Server B item")],
                    nextPageToken: ""
                ),
            ],
            suspendedLibraryPageTokens: ["1"]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        let playbackURL = await model.playbackURL(for: item)
        XCTAssertNotNil(playbackURL)
        model.finishPreparedPlayback(for: item, didStartPlayback: true)

        let loadMore = Task {
            await model.loadMore()
        }
        await client.waitForLibraryPageRequest(pageToken: "1")
        XCTAssertTrue(model.isLoadingMore)
        XCTAssertFalse(model.canLoadMore)

        model.clearPlaybackStatus()

        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isLoadingMore)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.statusMessage, "Loading more cached videos...")
        await model.loadMore()

        let requestedPageTokensBeforeRelease = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokensBeforeRelease, ["", "1"])

        await client.releaseLibraryPageRequest(pageToken: "1")
        await loadMore.value

        let requestedPageTokensAfterRelease = await client.requestedLibraryPageTokens
        XCTAssertEqual(requestedPageTokensAfterRelease, ["", "1"])
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertEqual(model.items.map(\.id), ["item-a", "item-b"])
    }

    @MainActor
    func testChangingSearchTextMarksLoadedResultsPendingAndDisablesLoadMore() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [],
            playbackSource: .fixture(),
            libraryPagesByToken: [
                "": CacheLibraryItemsPage(
                    items: [.fixture(id: "item-a", title: "Server A item")],
                    nextPageToken: "1"
                )
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await model.refresh()
        XCTAssertTrue(model.hasMoreItems)

        model.searchText = "new query"

        XCTAssertTrue(model.hasPendingSearch)
        XCTAssertFalse(model.hasMoreItems)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Search cache library to update results.")
    }

    @MainActor
    func testSearchChangeDuringInitialRefreshClearsLoadingState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            suspendServerInfoUntilReleased: true
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        let initialRefresh = Task {
            await model.refresh()
        }
        await client.waitForServerInfoRequest()
        XCTAssertTrue(model.isLoading)

        model.searchText = "later query"

        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.statusMessage, "Refresh cache server to load videos.")

        await client.releaseServerInfoRequests()
        let refreshResult = await initialRefresh.value

        XCTAssertEqual(refreshResult, .superseded)
        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.statusMessage, "Refresh cache server to load videos.")
    }

    @MainActor
    func testWhitespaceOnlySearchEditDoesNotCancelInFlightRefresh() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            suspendedServerInfoCallCounts: [2]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        model.searchText = "clip"
        await model.refresh()
        XCTAssertFalse(model.hasPendingSearch)
        XCTAssertEqual(model.activeSearchText, "clip")

        let reload = Task {
            await model.refresh()
        }
        await client.waitForServerInfoRequest(minimumCallCount: 2)
        XCTAssertTrue(model.isLoading)

        model.searchText = "  clip  "

        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.hasPendingSearch)

        await client.releaseServerInfoRequest(callCount: 2)
        _ = await reload.value

        let requestedSearchTexts = await client.requestedLibrarySearchTexts
        XCTAssertEqual(requestedSearchTexts, ["clip", "clip"])
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.activeSearchText, "clip")
        XCTAssertEqual(model.items.map(\.id), ["item-a"])
    }

    @MainActor
    func testRefreshTimeoutClearsLoadingState() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            getServerInfoDelayNanoseconds: 1_000_000_000
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            operationTimeout: .milliseconds(10),
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .failed)
        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Could not load cache library.")
        XCTAssertEqual(model.errorMessage, "Cache server request timed out.")
    }

    @MainActor
    func testRefreshTimeoutDoesNotWaitForNonCooperativeClient() async {
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            getServerInfoDelayNanoseconds: 750_000_000,
            getServerInfoIgnoresCancellation: true
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            operationTimeout: .milliseconds(10),
            clientFactory: { _ in client }
        )

        let start = Date()
        let refreshResult = await model.refresh()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(refreshResult, .failed)
        XCTAssertLessThan(elapsed, 0.5)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Could not load cache library.")
        XCTAssertEqual(model.errorMessage, "Cache server request timed out.")
    }

    @MainActor
    func testPlaybackTimeoutClearsLoadingState() async {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(itemID: "item-a"),
            getPlaybackSourceDelayNanosecondsByItemID: [
                "item-a": 1_000_000_000
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            operationTimeout: .milliseconds(10),
            clientFactory: { _ in client }
        )

        await model.refresh()
        let url = await model.playbackURL(for: item)

        XCTAssertNil(url)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.statusMessage, "Could not prepare Server A item.")
        XCTAssertEqual(model.errorMessage, "Cache server request timed out.")
    }

    @MainActor
    func testRefreshFailureClearsLoadedLibraryItems() async {
        let loadingClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture()
        )
        let failingClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server B"),
            items: [.fixture(id: "item-b", title: "Server B item")],
            playbackSource: .fixture(),
            getServerInfoError: FakeCacheError.serverUnavailable
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.host == "server-a.local" ? loadingClient : failingClient
            }
        )

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), ["item-a"])

        model.serverAddressText = "server-b.local:50051"
        let refreshResult = await model.refresh()

        XCTAssertEqual(refreshResult, .failed)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.serverName, "LAN cache")
        XCTAssertEqual(model.statusMessage, "Could not load cache library.")
        XCTAssertNotNil(model.errorMessage)
    }

    @MainActor
    func testStaleRefreshResultDoesNotOverwriteNewEndpoint() async {
        let slowClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [.fixture(id: "item-a", title: "Server A item")],
            playbackSource: .fixture(),
            suspendServerInfoUntilReleased: true
        )
        let fastClient = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server B"),
            items: [.fixture(id: "item-b", title: "Server B item")],
            playbackSource: .fixture()
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { endpoint in
                endpoint.host == "server-a.local" ? slowClient : fastClient
            }
        )

        let staleRefresh = Task {
            await model.refresh()
        }
        await slowClient.waitForServerInfoRequest()

        model.serverAddressText = "server-b.local:50051"
        await model.refresh()
        await slowClient.releaseServerInfoRequests()
        _ = await staleRefresh.value

        XCTAssertEqual(model.serverAddressText, "server-b.local:50051")
        XCTAssertEqual(model.serverName, "Server B")
        XCTAssertEqual(model.items.map(\.id), ["item-b"])
        XCTAssertEqual(model.statusMessage, "Loaded 1 cached item(s) from Server B.")
    }

    @MainActor
    private func makeConfirmedCachedPlayback() async throws -> (CacheLibraryViewModel, PlayerViewModel) {
        let item = CacheLibraryItem.fixture(
            id: "item-a",
            title: "Server A item",
            variants: [.fixture(id: "original")]
        )
        let client = FakeCacheControlClient(
            serverInfo: .fixture(name: "Server A"),
            items: [item],
            playbackSource: .fixture(
                itemID: "item-a",
                uri: "http://mac-mini.local:8080/media/item-a/original"
            )
        )
        let cacheModel = CacheLibraryViewModel(
            defaultServerAddressText: "server-a.local:50051",
            defaults: defaults,
            clientFactory: { _ in client }
        )

        await cacheModel.refresh()
        let preparedURL = await cacheModel.playbackURL(for: item)
        let url = try XCTUnwrap(preparedURL)
        let playerModel = PlayerViewModel(defaults: defaults, autoplay: false)
        let didStartPlayback = playerModel.loadTransient(streamURLText: url.absoluteString)
        cacheModel.finishPreparedPlayback(for: item, didStartPlayback: didStartPlayback)

        XCTAssertTrue(didStartPlayback)
        XCTAssertEqual(cacheModel.statusMessage, "Playing Server A item from Server A.")
        return (cacheModel, playerModel)
    }
}

private struct LibraryPageRequestKey: Hashable {
    let pageToken: String
    let searchText: String?
}

private actor FakeCacheControlClient: CacheControlClient {
    let serverInfo: CacheServerSummary
    let items: [CacheLibraryItem]
    let playbackSource: CachePlaybackSource
    let cacheRoots: [CacheRoot]
    let hlsCacheStatus: HLSCacheStatus?
    let hlsCacheStatusResponses: [HLSCacheStatus]
    let cacheRootResponses: [[CacheRoot]]
    let deleteResponsesByItemID: [String: Bool]
    let deleteError: FakeCacheError?
    let libraryPagesByRequest: [LibraryPageRequestKey: CacheLibraryItemsPage]
    let libraryPagesByToken: [String: CacheLibraryItemsPage]
    let libraryPageResponsesByToken: [String: [CacheLibraryItemsPage]]
    let getServerInfoDelayNanoseconds: UInt64
    let getPlaybackSourceDelayNanosecondsByItemID: [String: UInt64]
    let playbackSourcesByItemID: [String: CachePlaybackSource]
    let getServerInfoError: FakeCacheError?
    let getServerInfoIgnoresCancellation: Bool
    let suspendServerInfoUntilReleased: Bool
    let suspendHLSCacheStatusUntilReleased: Bool
    let suspendedHLSCacheStatusCallCounts: Set<Int>
    let suspendedServerInfoCallCounts: Set<Int>
    let suspendedCacheRootCallCounts: Set<Int>
    let suspendedLibraryPageTokens: Set<String>
    let suspendedPlaybackItemIDs: Set<String>
    let suspendedDeleteItemIDs: Set<String>
    let resolverSettings: ResolverSettingsSnapshot?
    let resolverSettingsAfterConflict: ResolverSettingsSnapshot?

    private(set) var getServerInfoCallCount = 0
    private(set) var hlsCacheStatusCallCount = 0
    private(set) var cacheRootCallCount = 0
    private(set) var requestedLibraryPageSizes: [Int] = []
    private(set) var requestedLibraryPageTokens: [String] = []
    private(set) var requestedLibrarySearchTexts: [String?] = []
    private(set) var requestedDeleteItemIDs: [String] = []
    private(set) var requestedPlayback: (itemID: String, variantID: String)?
    private var cacheRootResponseIndex = 0
    private var hlsCacheStatusResponseIndex = 0
    private var getServerInfoWaiters: [(minimumCallCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var serverInfoReleaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var serverInfoCallReleaseContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var serverInfoRequestsReleased = false
    private var releasedServerInfoCallCounts: Set<Int> = []
    private var hlsCacheStatusWaiters: [(minimumCallCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var hlsCacheStatusReleaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var hlsCacheStatusCallReleaseContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var hlsCacheStatusRequestsReleased = false
    private var releasedHLSCacheStatusCallCounts: Set<Int> = []
    private var cacheRootWaiters: [(minimumCallCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var cacheRootReleaseContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var releasedCacheRootCallCounts: Set<Int> = []
    private var libraryPageWaiters: [(pageToken: String, continuation: CheckedContinuation<Void, Never>)] = []
    private var libraryPageReleaseContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var requestedLibraryPageTokenSet: Set<String> = []
    private var releasedLibraryPageTokens: Set<String> = []
    private var libraryPageResponseIndexesByToken: [String: Int] = [:]
    private var playbackStartedItemIDs: [String] = []
    private var playbackWaiters: [(itemID: String, continuation: CheckedContinuation<Void, Never>)] = []
    private var playbackReleaseContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var releasedPlaybackItemIDs: Set<String> = []
    private var deleteStartedItemIDs: [String] = []
    private var deleteWaiters: [(itemID: String, continuation: CheckedContinuation<Void, Never>)] = []
    private var deleteReleaseContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var releasedDeleteItemIDs: Set<String> = []
    private var resolverSettingsConflictObserved = false
    private(set) var lastResolverSettingsUpdateRequest: UpdateResolverSettingsRequest?

    init(
        serverInfo: CacheServerSummary,
        items: [CacheLibraryItem],
        playbackSource: CachePlaybackSource,
        cacheRoots: [CacheRoot] = [.fixture()],
        hlsCacheStatus: HLSCacheStatus? = nil,
        hlsCacheStatusResponses: [HLSCacheStatus] = [],
        cacheRootResponses: [[CacheRoot]] = [],
        deleteResponsesByItemID: [String: Bool] = [:],
        deleteError: FakeCacheError? = nil,
        libraryPagesByRequest: [LibraryPageRequestKey: CacheLibraryItemsPage] = [:],
        libraryPagesByToken: [String: CacheLibraryItemsPage] = [:],
        libraryPageResponsesByToken: [String: [CacheLibraryItemsPage]] = [:],
        getServerInfoDelayNanoseconds: UInt64 = 0,
        playbackSourcesByItemID: [String: CachePlaybackSource] = [:],
        getPlaybackSourceDelayNanosecondsByItemID: [String: UInt64] = [:],
        getServerInfoError: FakeCacheError? = nil,
        getServerInfoIgnoresCancellation: Bool = false,
        suspendServerInfoUntilReleased: Bool = false,
        suspendHLSCacheStatusUntilReleased: Bool = false,
        suspendedHLSCacheStatusCallCounts: Set<Int> = [],
        suspendedServerInfoCallCounts: Set<Int> = [],
        suspendedCacheRootCallCounts: Set<Int> = [],
        suspendedLibraryPageTokens: Set<String> = [],
        suspendedPlaybackItemIDs: Set<String> = [],
        suspendedDeleteItemIDs: Set<String> = [],
        resolverSettings: ResolverSettingsSnapshot? = nil,
        resolverSettingsAfterConflict: ResolverSettingsSnapshot? = nil
    ) {
        self.serverInfo = serverInfo
        self.items = items
        self.playbackSource = playbackSource
        self.cacheRoots = cacheRoots
        self.hlsCacheStatus = hlsCacheStatus
        self.hlsCacheStatusResponses = hlsCacheStatusResponses
        self.cacheRootResponses = cacheRootResponses
        self.deleteResponsesByItemID = deleteResponsesByItemID
        self.deleteError = deleteError
        self.libraryPagesByRequest = libraryPagesByRequest
        self.libraryPagesByToken = libraryPagesByToken
        self.libraryPageResponsesByToken = libraryPageResponsesByToken
        self.getServerInfoDelayNanoseconds = getServerInfoDelayNanoseconds
        self.playbackSourcesByItemID = playbackSourcesByItemID
        self.getPlaybackSourceDelayNanosecondsByItemID = getPlaybackSourceDelayNanosecondsByItemID
        self.getServerInfoError = getServerInfoError
        self.getServerInfoIgnoresCancellation = getServerInfoIgnoresCancellation
        self.suspendServerInfoUntilReleased = suspendServerInfoUntilReleased
        self.suspendHLSCacheStatusUntilReleased = suspendHLSCacheStatusUntilReleased
        self.suspendedHLSCacheStatusCallCounts = suspendedHLSCacheStatusCallCounts
        self.suspendedServerInfoCallCounts = suspendedServerInfoCallCounts
        self.suspendedCacheRootCallCounts = suspendedCacheRootCallCounts
        self.suspendedLibraryPageTokens = suspendedLibraryPageTokens
        self.suspendedPlaybackItemIDs = suspendedPlaybackItemIDs
        self.suspendedDeleteItemIDs = suspendedDeleteItemIDs
        self.resolverSettings = resolverSettings
        self.resolverSettingsAfterConflict = resolverSettingsAfterConflict
    }

    func getServerInfo() async throws -> CacheServerSummary {
        getServerInfoCallCount += 1
        let callCount = getServerInfoCallCount
        notifyServerInfoWaiters()
        if suspendServerInfoUntilReleased {
            await waitForServerInfoRelease()
        }
        if suspendedServerInfoCallCounts.contains(callCount) {
            await waitForServerInfoRelease(callCount: callCount)
        }
        if getServerInfoDelayNanoseconds > 0 {
            if getServerInfoIgnoresCancellation {
                await sleepIgnoringCancellation(nanoseconds: getServerInfoDelayNanoseconds)
            } else {
                try await Task.sleep(nanoseconds: getServerInfoDelayNanoseconds)
            }
        }
        if let getServerInfoError {
            throw getServerInfoError
        }
        return serverInfo
    }

    func getResolverSettings() async throws -> ResolverSettingsSnapshot {
        if resolverSettingsConflictObserved, let resolverSettingsAfterConflict {
            return resolverSettingsAfterConflict
        }
        guard let resolverSettings else {
            throw CacheControlClientUnsupportedFeature.resolverSettings
        }
        return resolverSettings
    }

    func updateResolverSettings(_ request: UpdateResolverSettingsRequest) async throws -> ResolverSettingsSnapshot {
        lastResolverSettingsUpdateRequest = request
        if resolverSettingsAfterConflict != nil {
            resolverSettingsConflictObserved = true
            throw CacheControlClientRevisionConflict()
        }
        guard let resolverSettings else {
            throw CacheControlClientUnsupportedFeature.resolverSettings
        }
        return ResolverSettingsSnapshot(
            builtin: resolverSettings.builtin,
            disabledBuiltinHostIDs: request.disabledBuiltinHostIDs,
            custom: request.custom,
            revision: resolverSettings.revision + 1
        )
    }

    func listCacheRoots() async throws -> [CacheRoot] {
        cacheRootCallCount += 1
        let callCount = cacheRootCallCount
        notifyCacheRootWaiters()
        if suspendedCacheRootCallCounts.contains(callCount) {
            await waitForCacheRootRelease(callCount: callCount)
        }

        if cacheRootResponseIndex < cacheRootResponses.count {
            let response = cacheRootResponses[cacheRootResponseIndex]
            cacheRootResponseIndex += 1
            return response
        }

        return cacheRoots
    }

    func getHLSCacheStatus() async throws -> HLSCacheStatus {
        hlsCacheStatusCallCount += 1
        let callCount = hlsCacheStatusCallCount
        notifyHLSCacheStatusWaiters()
        let response: HLSCacheStatus
        if hlsCacheStatusResponseIndex < hlsCacheStatusResponses.count {
            response = hlsCacheStatusResponses[hlsCacheStatusResponseIndex]
            hlsCacheStatusResponseIndex += 1
        } else if let hlsCacheStatus {
            response = hlsCacheStatus
        } else {
            throw CacheControlClientUnsupportedFeature.hlsCacheStatus
        }

        if suspendHLSCacheStatusUntilReleased {
            await waitForHLSCacheStatusRelease()
        }
        if suspendedHLSCacheStatusCallCounts.contains(callCount) {
            await waitForHLSCacheStatusRelease(callCount: callCount)
        }
        return response
    }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        requestedLibraryPageTokens.append(pageToken)
        requestedLibraryPageTokenSet.insert(pageToken)
        requestedLibraryPageSizes.append(pageSize)
        requestedLibrarySearchTexts.append(searchText)
        notifyLibraryPageWaiters(for: pageToken)
        if suspendedLibraryPageTokens.contains(pageToken) {
            await waitForLibraryPageRelease(pageToken: pageToken)
        }

        let requestKey = LibraryPageRequestKey(pageToken: pageToken, searchText: searchText)
        if let page = libraryPagesByRequest[requestKey] {
            return page
        }

        if let pages = libraryPageResponsesByToken[pageToken], !pages.isEmpty {
            let index = libraryPageResponseIndexesByToken[pageToken, default: 0]
            libraryPageResponseIndexesByToken[pageToken] = index + 1
            return pages[min(index, pages.count - 1)]
        }

        if let page = libraryPagesByToken[pageToken] {
            return page
        }

        return CacheLibraryItemsPage(items: items, nextPageToken: "")
    }

    func getPlaybackSource(itemID: String, variantID: String) async throws -> CachePlaybackSource {
        requestedPlayback = (itemID, variantID)
        playbackStartedItemIDs.append(itemID)
        notifyPlaybackWaiters(for: itemID)
        if suspendedPlaybackItemIDs.contains(itemID) {
            await waitForPlaybackRelease(itemID: itemID)
        }
        if let delay = getPlaybackSourceDelayNanosecondsByItemID[itemID], delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }

        return playbackSourcesByItemID[itemID] ?? playbackSource
    }

    func deleteLibraryItem(id: String) async throws -> Bool {
        requestedDeleteItemIDs.append(id)
        deleteStartedItemIDs.append(id)
        notifyDeleteWaiters(for: id)
        if suspendedDeleteItemIDs.contains(id) {
            await waitForDeleteRelease(itemID: id)
        }
        if let deleteError {
            throw deleteError
        }

        return deleteResponsesByItemID[id] ?? true
    }

    func getTask(id: String) async throws -> CacheTask {
        throw FakeCacheError.serverUnavailable
    }

    func watchTasks(ids: [String]) async -> AsyncThrowingStream<CacheTask, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: FakeCacheError.serverUnavailable)
        }
    }

    func cancelTask(id: String) async throws -> CacheTask {
        throw FakeCacheError.serverUnavailable
    }

    func createBilibiliPlaybackTask(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        throw FakeCacheError.serverUnavailable
    }

    func createBilibiliPlaybackTask(
        urlOrID: String,
        selectionID: String?,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        throw FakeCacheError.serverUnavailable
    }

    func waitForServerInfoRequest(minimumCallCount: Int = 1) async {
        guard getServerInfoCallCount < minimumCallCount else {
            return
        }

        await withCheckedContinuation { continuation in
            getServerInfoWaiters.append((minimumCallCount, continuation))
        }
    }

    func waitForCacheRootRequest(callCount: Int) async {
        guard cacheRootCallCount < callCount else {
            return
        }

        await withCheckedContinuation { continuation in
            cacheRootWaiters.append((callCount, continuation))
        }
    }

    func releaseCacheRootRequest(callCount: Int) {
        releasedCacheRootCallCounts.insert(callCount)
        let continuations = cacheRootReleaseContinuations.removeValue(forKey: callCount) ?? []
        continuations.forEach { $0.resume() }
    }

    func releaseServerInfoRequests() {
        serverInfoRequestsReleased = true
        let continuations = serverInfoReleaseContinuations
        serverInfoReleaseContinuations = []
        continuations.forEach { $0.resume() }
    }

    func releaseServerInfoRequest(callCount: Int) {
        releasedServerInfoCallCounts.insert(callCount)
        let continuations = serverInfoCallReleaseContinuations.removeValue(forKey: callCount) ?? []
        continuations.forEach { $0.resume() }
    }

    func waitForHLSCacheStatusRequest() async {
        await waitForHLSCacheStatusRequest(callCount: 1)
    }

    func waitForHLSCacheStatusRequest(callCount: Int) async {
        guard hlsCacheStatusCallCount < callCount else {
            return
        }

        await withCheckedContinuation { continuation in
            hlsCacheStatusWaiters.append((callCount, continuation))
        }
    }

    func releaseHLSCacheStatusRequest() {
        hlsCacheStatusRequestsReleased = true
        let continuations = hlsCacheStatusReleaseContinuations
        hlsCacheStatusReleaseContinuations = []
        continuations.forEach { $0.resume() }
    }

    func releaseHLSCacheStatusRequest(callCount: Int) {
        releasedHLSCacheStatusCallCounts.insert(callCount)
        let continuations = hlsCacheStatusCallReleaseContinuations.removeValue(forKey: callCount) ?? []
        continuations.forEach { $0.resume() }
    }

    func waitForLibraryPageRequest(pageToken: String) async {
        guard !requestedLibraryPageTokenSet.contains(pageToken) else {
            return
        }

        await withCheckedContinuation { continuation in
            libraryPageWaiters.append((pageToken, continuation))
        }
    }

    func releaseLibraryPageRequest(pageToken: String) {
        releasedLibraryPageTokens.insert(pageToken)
        let continuations = libraryPageReleaseContinuations.removeValue(forKey: pageToken) ?? []
        continuations.forEach { $0.resume() }
    }

    func waitForPlaybackSourceRequest(itemID: String) async {
        guard !playbackStartedItemIDs.contains(itemID) else {
            return
        }

        await withCheckedContinuation { continuation in
            playbackWaiters.append((itemID, continuation))
        }
    }

    func releasePlaybackSourceRequest(itemID: String) {
        releasedPlaybackItemIDs.insert(itemID)
        let continuations = playbackReleaseContinuations.removeValue(forKey: itemID) ?? []
        continuations.forEach { $0.resume() }
    }

    func waitForDeleteRequest(itemID: String) async {
        guard !deleteStartedItemIDs.contains(itemID) else {
            return
        }

        await withCheckedContinuation { continuation in
            deleteWaiters.append((itemID, continuation))
        }
    }

    func releaseDeleteRequest(itemID: String) {
        releasedDeleteItemIDs.insert(itemID)
        let continuations = deleteReleaseContinuations.removeValue(forKey: itemID) ?? []
        continuations.forEach { $0.resume() }
    }

    private func notifyServerInfoWaiters() {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        getServerInfoWaiters.removeAll { waiter in
            guard getServerInfoCallCount >= waiter.minimumCallCount else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func notifyCacheRootWaiters() {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        cacheRootWaiters.removeAll { waiter in
            guard cacheRootCallCount >= waiter.minimumCallCount else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func notifyHLSCacheStatusWaiters() {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        hlsCacheStatusWaiters.removeAll { waiter in
            guard hlsCacheStatusCallCount >= waiter.minimumCallCount else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func waitForCacheRootRelease(callCount: Int) async {
        guard !releasedCacheRootCallCounts.contains(callCount) else {
            return
        }

        await withCheckedContinuation { continuation in
            cacheRootReleaseContinuations[callCount, default: []].append(continuation)
        }
    }

    private func waitForServerInfoRelease() async {
        guard !serverInfoRequestsReleased else {
            return
        }

        await withCheckedContinuation { continuation in
            serverInfoReleaseContinuations.append(continuation)
        }
    }

    private func waitForServerInfoRelease(callCount: Int) async {
        guard !releasedServerInfoCallCounts.contains(callCount) else {
            return
        }

        await withCheckedContinuation { continuation in
            serverInfoCallReleaseContinuations[callCount, default: []].append(continuation)
        }
    }

    private func waitForHLSCacheStatusRelease() async {
        guard !hlsCacheStatusRequestsReleased else {
            return
        }

        await withCheckedContinuation { continuation in
            hlsCacheStatusReleaseContinuations.append(continuation)
        }
    }

    private func waitForHLSCacheStatusRelease(callCount: Int) async {
        guard !releasedHLSCacheStatusCallCounts.contains(callCount) else {
            return
        }

        await withCheckedContinuation { continuation in
            hlsCacheStatusCallReleaseContinuations[callCount, default: []].append(continuation)
        }
    }

    private func notifyLibraryPageWaiters(for pageToken: String) {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        libraryPageWaiters.removeAll { waiter in
            guard waiter.pageToken == pageToken else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func waitForLibraryPageRelease(pageToken: String) async {
        guard !releasedLibraryPageTokens.contains(pageToken) else {
            return
        }

        await withCheckedContinuation { continuation in
            libraryPageReleaseContinuations[pageToken, default: []].append(continuation)
        }
    }

    private func notifyPlaybackWaiters(for itemID: String) {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        playbackWaiters.removeAll { waiter in
            guard waiter.itemID == itemID else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func waitForPlaybackRelease(itemID: String) async {
        guard !releasedPlaybackItemIDs.contains(itemID) else {
            return
        }

        await withCheckedContinuation { continuation in
            playbackReleaseContinuations[itemID, default: []].append(continuation)
        }
    }

    private func notifyDeleteWaiters(for itemID: String) {
        var readyContinuations: [CheckedContinuation<Void, Never>] = []
        deleteWaiters.removeAll { waiter in
            guard waiter.itemID == itemID else {
                return false
            }

            readyContinuations.append(waiter.continuation)
            return true
        }
        readyContinuations.forEach { $0.resume() }
    }

    private func waitForDeleteRelease(itemID: String) async {
        guard !releasedDeleteItemIDs.contains(itemID) else {
            return
        }

        await withCheckedContinuation { continuation in
            deleteReleaseContinuations[itemID, default: []].append(continuation)
        }
    }

    private func sleepIgnoringCancellation(nanoseconds: UInt64) async {
        let deadline = Date().addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
        while Date() < deadline {
            let remainingNanoseconds = UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000)
            let interval = min(remainingNanoseconds, 10_000_000)
            guard interval > 0 else {
                return
            }

            do {
                try await Task.sleep(nanoseconds: interval)
            } catch {
                continue
            }
        }
    }
}

private enum FakeCacheError: Error {
    case serverUnavailable
}

private final class CacheLibraryTestClientFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let clients: [any CacheControlClient]
    private var nextClientIndex = 0

    init(_ clients: [any CacheControlClient]) {
        self.clients = clients
    }

    func next() -> any CacheControlClient {
        lock.lock()
        defer { lock.unlock() }
        let client = clients[min(nextClientIndex, clients.count - 1)]
        nextClientIndex += 1
        return client
    }
}

extension CacheServerSummary {
    fileprivate static func fixture(
        name: String = "Mac mini cache",
        capabilities: [String] = [CacheServerCapability.libraryItemDelete]
    ) -> Self {
        Self(id: "server-1", name: name, version: "0.1.0", mediaBaseURIs: [], capabilities: capabilities)
    }
}

extension CacheRoot {
    fileprivate static func fixture(
        id: String = "default",
        label: String = "Local Cache",
        writable: Bool = true,
        freeBytes: Int64 = 128_000_000,
        totalBytes: Int64 = 256_000_000
    ) -> Self {
        Self(
            id: id,
            label: label,
            kind: "CACHE_ROOT_KIND_LOCAL_DIRECTORY",
            path: "/tmp/cache",
            writable: writable,
            freeBytes: freeBytes,
            totalBytes: totalBytes
        )
    }
}

extension HLSCacheStatus {
    fileprivate static func fixture(
        evictionEnabled: Bool = true,
        maxBytes: Int64 = 50 * 1_024 * 1_024 * 1_024,
        highWatermarkPercent: Int = 90,
        lowWatermarkPercent: Int = 80,
        highWatermarkBytes: Int64? = nil,
        lowWatermarkBytes: Int64? = nil,
        usedBytes: Int64 = 0,
        completedSessionCount: Int = 0,
        lastEviction: HLSCacheEvictionSummary? = nil,
        weakNetwork: HLSWeakNetworkStatus? = nil,
        playback: HLSPlaybackProgressStatus? = nil
    ) -> Self {
        Self(
            evictionEnabled: evictionEnabled,
            maxBytes: maxBytes,
            highWatermarkPercent: highWatermarkPercent,
            lowWatermarkPercent: lowWatermarkPercent,
            highWatermarkBytes: highWatermarkBytes ?? watermarkBytes(maxBytes: maxBytes, percent: highWatermarkPercent),
            lowWatermarkBytes: lowWatermarkBytes ?? watermarkBytes(maxBytes: maxBytes, percent: lowWatermarkPercent),
            usedBytes: usedBytes,
            completedSessionCount: completedSessionCount,
            lastEviction: lastEviction,
            weakNetwork: weakNetwork,
            playback: playback
        )
    }

    private static func watermarkBytes(maxBytes: Int64, percent: Int) -> Int64 {
        let quotient = maxBytes / 100
        let remainder = maxBytes % 100
        let percent = Int64(percent)
        return quotient * percent + remainder * percent / 100
    }
}

extension HLSCacheEvictionSummary {
    fileprivate static func fixture(
        targetReached: Bool = true,
        targetUsedBytes: Int64 = 0,
        projectedAddedBytes: Int64 = 0,
        evictedBytes: Int64 = 0
    ) -> Self {
        Self(
            reason: "highWatermark",
            startedUsedBytes: 100,
            finishedUsedBytes: max(0, 100 - evictedBytes),
            targetUsedBytes: targetUsedBytes,
            projectedAddedBytes: projectedAddedBytes,
            evictedBytes: evictedBytes,
            evictedSessionIDs: [],
            targetReached: targetReached,
            completedAt: nil
        )
    }
}

extension CacheLibraryItem {
    fileprivate static func fixture(
        id: String,
        title: String,
        variants: [CacheMediaVariant] = [.fixture()],
        readOnly: Bool = false
    ) -> Self {
        Self(
            id: id,
            title: title,
            subtitle: "",
            source: "localCache",
            sourceID: id,
            posterURI: "",
            variants: variants,
            readOnly: readOnly
        )
    }
}

extension CacheMediaVariant {
    fileprivate static func fixture(id: String = "original", playbackProtocol: String = "httpFile") -> Self {
        Self(
            id: id,
            label: "Original",
            playbackProtocol: playbackProtocol,
            container: "mp4",
            videoCodec: "",
            audioCodec: "",
            width: 1920,
            height: 1080,
            bitrate: 0,
            sizeBytes: 0
        )
    }
}

extension CachePlaybackSource {
    fileprivate static func fixture(
        itemID: String = "item-1",
        variantID: String = "original",
        playbackProtocol: String = "httpFile",
        uri: String = "http://mac-mini.local:8080/media/item-1/original"
    ) -> Self {
        Self(itemID: itemID, variantID: variantID, playbackProtocol: playbackProtocol, uri: uri)
    }
}
