import XCTest
import TVOSNetPlayerCacheClient
@testable import TVOSNetPlayerCore

final class MediaDirectorySettingsViewModelTests: XCTestCase {
    @MainActor
    func testCapabilityGatesSettingsLoad() async {
        let client = MediaDirectorySettingsClient(serverInfo: serverInfo(supportsSettings: false))
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()

        XCTAssertFalse(model.isAvailable)
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.errorMessage, MediaDirectorySettingsViewModel.unsupportedMessage)
        let settingsCalls = await client.settingsCallCount
        XCTAssertEqual(settingsCalls, 0)
    }

    @MainActor
    func testAddRequiresAbsolutePathAtOrBeneathAllowedBase() async {
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 1, allowed: ["/srv/media"])]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()

        XCTAssertFalse(model.addDirectory("relative/path"))
        XCTAssertTrue(model.addDirectory("/srv/media"))
        XCTAssertFalse(model.addDirectory("/srv/media-old/movie"))
        XCTAssertFalse(model.addDirectory("/srv/media/../private"))
        XCTAssertFalse(model.addDirectory("/srv/media//movie"))
        XCTAssertTrue(model.addDirectory("/srv/media/new/"))
        XCTAssertEqual(model.directories, ["/srv/media", "/srv/media/new"])
    }

    @MainActor
    func testRemovalRequiresExplicitRemovableListedEntryAndPreservesOthers() async {
        let initial = settingsSnapshot(
            revision: 2,
            allowed: ["/srv/media"],
            directories: ["/srv/media", "/srv/media/old", "/outside/keep", "/srv/media-old/keep"]
        )
        let model = MediaDirectorySettingsViewModel(
            endpoint: endpoint,
            client: MediaDirectorySettingsClient(settings: [initial])
        )
        await model.load()

        XCTAssertFalse(model.removeDirectory(at: 99))
        XCTAssertTrue(model.canRemoveDirectory(at: 0))
        XCTAssertTrue(model.removeDirectory(at: 0))
        XCTAssertTrue(model.canRemoveDirectory(at: 0))
        XCTAssertTrue(model.removeDirectory(at: 0))
        XCTAssertFalse(model.removeDirectory(at: 0))
        XCTAssertEqual(model.directories, ["/outside/keep", "/srv/media-old/keep"])
    }

    @MainActor
    func testSaveUsesLoadedRevisionAndPreservesNonRemovableDirectories() async {
        let initial = settingsSnapshot(
            revision: 72,
            allowed: ["/mnt/media"],
            directories: ["/outside/keep", "/mnt/media/old"]
        )
        let saved = settingsSnapshot(
            revision: 73,
            allowed: ["/mnt/media"],
            directories: ["/outside/keep", "/mnt/media/new"]
        )
        let client = MediaDirectorySettingsClient(settings: [initial], updateOutcome: .success(saved))
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()

        XCTAssertTrue(model.addDirectory("/mnt/media/new"))
        XCTAssertTrue(model.removeDirectory(at: 1))
        let didSave = await model.save()
        XCTAssertTrue(didSave)

        let requests = await client.updateRequests
        XCTAssertEqual(
            requests,
            [
                UpdateMediaDirectorySettingsRequest(
                    directories: ["/outside/keep", "/mnt/media/new"],
                    expectedRevision: 72
                )
            ]
        )
        XCTAssertEqual(model.snapshot?.revision, 73)
        XCTAssertFalse(model.hasChanges)
    }

    @MainActor
    func testAbortedSaveKeepsDraftStaleUntilExplicitReloadWithoutRetry() async {
        let initial = settingsSnapshot(revision: 9, allowed: ["/srv/media"])
        let latest = settingsSnapshot(
            revision: 10,
            allowed: ["/srv/media"],
            directories: ["/srv/media/server-value"]
        )
        let client = MediaDirectorySettingsClient(
            settings: [initial, latest],
            updateOutcome: .conflict
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()
        XCTAssertTrue(model.addDirectory("/srv/media/local-draft"))

        let firstSaveSucceeded = await model.save()
        XCTAssertFalse(firstSaveSucceeded)
        XCTAssertTrue(model.isStale)
        XCTAssertEqual(model.directories, ["/srv/media/local-draft"])
        XCTAssertEqual(model.snapshot?.revision, 9)
        let retrySucceeded = await model.save()
        XCTAssertFalse(retrySucceeded)

        let readsBeforeReload = await client.settingsCallCount
        let requestsBeforeReload = await client.updateRequests
        XCTAssertEqual(readsBeforeReload, 1)
        XCTAssertEqual(requestsBeforeReload.count, 1)

        await model.reload()

        XCTAssertEqual(model.directories, ["/srv/media/server-value"])
        XCTAssertEqual(model.snapshot?.revision, 10)
        XCTAssertFalse(model.isStale)
        let readsAfterReload = await client.settingsCallCount
        XCTAssertEqual(readsAfterReload, 2)
    }

    private var endpoint: CacheServerEndpoint {
        CacheServerEndpoint(host: "127.0.0.1", port: 50_051)
    }

    private func serverInfo(supportsSettings: Bool = true) -> CacheServerSummary {
        CacheServerSummary(
            id: "test",
            name: "Test",
            version: "1",
            mediaBaseURIs: [],
            capabilities: supportsSettings ? [CacheServerCapability.mediaDirectorySettings] : []
        )
    }

    private func settingsSnapshot(
        revision: UInt64,
        allowed: [String],
        directories: [String] = []
    ) -> MediaDirectorySettingsSnapshot {
        MediaDirectorySettingsSnapshot(
            revision: revision,
            allowedBaseDirectories: allowed,
            directories: directories
        )
    }
}

private actor MediaDirectorySettingsClient: CacheControlClient {
    private let serverInfo: CacheServerSummary
    private var settingsResponses: [MediaDirectorySettingsSnapshot]
    private var currentSettings: MediaDirectorySettingsSnapshot?
    private let updateOutcome: UpdateOutcome
    private(set) var settingsCallCount = 0
    private(set) var updateRequests: [UpdateMediaDirectorySettingsRequest] = []

    init(
        serverInfo: CacheServerSummary = CacheServerSummary(
            id: "test",
            name: "Test",
            version: "1",
            mediaBaseURIs: [],
            capabilities: [CacheServerCapability.mediaDirectorySettings]
        ),
        settings: [MediaDirectorySettingsSnapshot] = [],
        updateOutcome: UpdateOutcome = .busy
    ) {
        self.serverInfo = serverInfo
        settingsResponses = settings
        currentSettings = settings.first
        self.updateOutcome = updateOutcome
    }

    func getServerInfo() async throws -> CacheServerSummary {
        serverInfo
    }

    func listCacheRoots() async throws -> [CacheRoot] {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func getPlaybackSource(itemID: String, variantID: String) async throws -> CachePlaybackSource {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func deleteLibraryItem(id: String) async throws -> Bool {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func createBilibiliPlaybackTask(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func getTask(id: String) async throws -> CacheTask {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func watchTasks(ids: [String]) async -> AsyncThrowingStream<CacheTask, Error> {
        AsyncThrowingStream { $0.finish(throwing: MediaDirectorySettingsTestError.unexpectedCall) }
    }

    func cancelTask(id: String) async throws -> CacheTask {
        throw MediaDirectorySettingsTestError.unexpectedCall
    }

    func getMediaDirectorySettings() async throws -> MediaDirectorySettingsSnapshot {
        settingsCallCount += 1
        if !settingsResponses.isEmpty {
            currentSettings = settingsResponses.removeFirst()
        }
        guard let currentSettings else {
            throw MediaDirectorySettingsTestError.missingSettings
        }
        return currentSettings
    }

    func updateMediaDirectorySettings(
        _ request: UpdateMediaDirectorySettingsRequest
    ) async throws -> MediaDirectorySettingsSnapshot {
        updateRequests.append(request)
        switch updateOutcome {
        case .success(let snapshot):
            currentSettings = snapshot
            return snapshot
        case .conflict:
            throw CacheControlClientRevisionConflict()
        case .busy:
            throw CacheControlClientBusy()
        }
    }

    enum UpdateOutcome: Sendable {
        case success(MediaDirectorySettingsSnapshot)
        case conflict
        case busy
    }
}

private enum MediaDirectorySettingsTestError: Error, Sendable {
    case missingSettings
    case unexpectedCall
}
