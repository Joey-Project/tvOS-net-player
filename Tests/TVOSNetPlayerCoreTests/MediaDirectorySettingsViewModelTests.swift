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
    func testFolderBrowserOpensAllowedRootSupportsDescentAndParent() async {
        let rootPage = MediaDirectoryChildrenPage(
            directories: [MediaDirectoryChild(name: "Movies", path: "/srv/media/Movies")],
            nextAfterName: nil
        )
        let nestedPage = MediaDirectoryChildrenPage(
            directories: [MediaDirectoryChild(name: "T5s", path: "/srv/media/Movies/T5s")],
            nextAfterName: nil
        )
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 1, allowed: ["/srv/media"])],
            folderPages: [
                "/srv/media": ["": rootPage],
                "/srv/media/Movies": ["": nestedPage],
            ]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()
        XCTAssertEqual(model.browsedDirectoryPath, "/srv/media")
        XCTAssertEqual(model.childDirectories, rootPage.directories)
        XCTAssertTrue(model.canAddBrowsedDirectory)

        await model.openFolder("/srv/media/Movies")
        XCTAssertEqual(model.childDirectories, nestedPage.directories)
        await model.openParentFolder()
        XCTAssertEqual(model.browsedDirectoryPath, "/srv/media")
        let requests = await client.folderRequests
        XCTAssertEqual(requests.map(\.path), ["/srv/media", "/srv/media/Movies", "/srv/media"])
    }

    @MainActor
    func testFolderPaginationAppendsAndAddFolderOnlyChangesDraft() async {
        let firstPage = MediaDirectoryChildrenPage(
            directories: [MediaDirectoryChild(name: "A", path: "/srv/media/A")],
            nextAfterName: "A"
        )
        let secondPage = MediaDirectoryChildrenPage(
            directories: [MediaDirectoryChild(name: "B", path: "/srv/media/B")],
            nextAfterName: nil
        )
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 12, allowed: ["/srv/media"])],
            folderPages: ["/srv/media": ["": firstPage, "A": secondPage]]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()
        XCTAssertEqual(model.childDirectories, firstPage.directories)

        await model.loadMoreFolderChildren()
        XCTAssertEqual(model.childDirectories, firstPage.directories + secondPage.directories)
        XCTAssertTrue(model.addBrowsedDirectory())
        XCTAssertEqual(model.directories, ["/srv/media"])
        XCTAssertEqual(model.snapshot?.revision, 12)
        XCTAssertTrue(model.hasChanges)
        let requests = await client.folderRequests
        XCTAssertEqual(requests.map(\.afterName), [nil, "A"])
    }

    @MainActor
    func testOlderServerKeepsManualPathFallbackAndSkipsFolderRPC() async {
        let client = MediaDirectorySettingsClient(
            serverInfo: serverInfo(supportsFolderBrowsing: false),
            settings: [settingsSnapshot(revision: 4, allowed: ["/srv/media"])]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()

        XCTAssertTrue(model.isAvailable)
        XCTAssertFalse(model.supportsFolderBrowsing)
        XCTAssertTrue(model.addDirectory("/srv/media/Manual"))
        let requests = await client.folderRequests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testUnimplementedFolderRPCFallsBackToManualEntry() async {
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 5, allowed: ["/srv/media"])],
            folderBrowsingUnsupported: true
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()

        XCTAssertTrue(model.isAvailable)
        XCTAssertFalse(model.supportsFolderBrowsing)
        XCTAssertTrue(model.addDirectory("/srv/media/Manual"))
        let requests = await client.folderRequests
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testFolderBrowserHandlesEmptyResultsAndRejectsInvalidServerPaths() async {
        let empty = MediaDirectoryChildrenPage(directories: [], nextAfterName: nil)
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 1, allowed: ["/srv/media"])],
            folderPages: ["/srv/media": ["": empty]]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()
        XCTAssertTrue(model.didLoadFolderChildren)
        XCTAssertTrue(model.childDirectories.isEmpty)

        await model.openFolder("/srv/media/../private")
        let requests = await client.folderRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotNil(model.folderBrowserErrorMessage)
    }

    @MainActor
    func testFolderBrowserSurfacesSpecificBusyAndServerErrorMessages() async {
        let busyDetail =
            "This media location is busy or waiting on folder access permissions. Try again or check server permissions."
        let timeoutDetail =
            "Folder listing timed out. Check macOS folder permissions (Full Disk Access) or try a smaller folder."
        let client = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 1, allowed: ["/srv/media", "/srv/external"])],
            folderErrors: [
                "/srv/media": CacheControlClientBusy(message: busyDetail),
                "/srv/external": CacheControlClientServerError(message: timeoutDetail),
            ]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()
        XCTAssertEqual(model.folderBrowserErrorMessage, busyDetail)

        await model.openFolder("/srv/external")
        XCTAssertEqual(model.folderBrowserErrorMessage, timeoutDetail)

        let genericBusyClient = MediaDirectorySettingsClient(
            settings: [settingsSnapshot(revision: 1, allowed: ["/srv/media"])],
            folderErrors: ["/srv/media": CacheControlClientBusy()]
        )
        let genericBusyModel = MediaDirectorySettingsViewModel(endpoint: endpoint, client: genericBusyClient)
        await genericBusyModel.load()
        XCTAssertEqual(genericBusyModel.folderBrowserErrorMessage, "The cache server is busy. Try again.")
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
    func testFolderAddSaveAndReloadUsesServerSnapshot() async {
        let initial = settingsSnapshot(revision: 31, allowed: ["/srv/media"])
        let saved = settingsSnapshot(
            revision: 32,
            allowed: ["/srv/media"],
            directories: ["/srv/media/Approved"]
        )
        let client = MediaDirectorySettingsClient(
            settings: [initial],
            updateOutcome: .success(saved),
            folderPages: [
                "/srv/media": [
                    "": MediaDirectoryChildrenPage(
                        directories: [MediaDirectoryChild(name: "Approved", path: "/srv/media/Approved")],
                        nextAfterName: nil
                    )
                ]
            ]
        )
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)

        await model.load()
        await model.openFolder("/srv/media/Approved")
        XCTAssertTrue(model.addBrowsedDirectory())
        XCTAssertTrue(model.hasChanges)
        let didSave = await model.save()
        XCTAssertTrue(didSave)
        XCTAssertEqual(model.snapshot?.revision, 32)
        XCTAssertFalse(model.hasChanges)

        await model.reload()

        XCTAssertEqual(model.directories, ["/srv/media/Approved"])
        XCTAssertEqual(model.snapshot?.revision, 32)
        XCTAssertFalse(model.hasChanges)
        let settingsCalls = await client.settingsCallCount
        let requests = await client.updateRequests
        XCTAssertEqual(settingsCalls, 2)
        XCTAssertEqual(
            requests,
            [UpdateMediaDirectorySettingsRequest(directories: ["/srv/media/Approved"], expectedRevision: 31)]
        )
    }

    @MainActor
    func testFailedSaveSurfacesErrorAndKeepsDraftForRetryOrReload() async {
        let initial = settingsSnapshot(revision: 44, allowed: ["/srv/media"])
        let client = MediaDirectorySettingsClient(settings: [initial], updateOutcome: .busy)
        let model = MediaDirectorySettingsViewModel(endpoint: endpoint, client: client)
        await model.load()
        XCTAssertTrue(model.addDirectory("/srv/media/local-draft"))

        let didSave = await model.save()
        XCTAssertFalse(didSave)

        XCTAssertEqual(model.directories, ["/srv/media/local-draft"])
        XCTAssertTrue(model.hasChanges)
        XCTAssertFalse(model.isStale)
        XCTAssertEqual(model.errorMessage, "The cache server is busy. Try again.")
        XCTAssertEqual(model.snapshot?.revision, 44)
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

    private func serverInfo(
        supportsSettings: Bool = true,
        supportsFolderBrowsing: Bool = true
    ) -> CacheServerSummary {
        var capabilities: [String] = []
        if supportsSettings {
            capabilities.append(CacheServerCapability.mediaDirectorySettings)
        }
        if supportsFolderBrowsing {
            capabilities.append(CacheServerCapability.mediaDirectoryFolderBrowsing)
        }
        return CacheServerSummary(
            id: "test",
            name: "Test",
            version: "1",
            mediaBaseURIs: [],
            capabilities: capabilities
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
    private let folderPages: [String: [String: MediaDirectoryChildrenPage]]
    private let folderErrors: [String: Error]
    private let folderBrowsingUnsupported: Bool
    private(set) var settingsCallCount = 0
    private(set) var updateRequests: [UpdateMediaDirectorySettingsRequest] = []
    private(set) var folderRequests: [FolderRequest] = []

    init(
        serverInfo: CacheServerSummary = CacheServerSummary(
            id: "test",
            name: "Test",
            version: "1",
            mediaBaseURIs: [],
            capabilities: [
                CacheServerCapability.mediaDirectorySettings,
                CacheServerCapability.mediaDirectoryFolderBrowsing,
            ]
        ),
        settings: [MediaDirectorySettingsSnapshot] = [],
        updateOutcome: UpdateOutcome = .busy,
        folderPages: [String: [String: MediaDirectoryChildrenPage]] = [:],
        folderErrors: [String: Error] = [:],
        folderBrowsingUnsupported: Bool = false
    ) {
        self.serverInfo = serverInfo
        settingsResponses = settings
        currentSettings = settings.first
        self.updateOutcome = updateOutcome
        self.folderPages = folderPages
        self.folderErrors = folderErrors
        self.folderBrowsingUnsupported = folderBrowsingUnsupported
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

    func listMediaDirectoryChildren(
        path: String,
        afterName: String?,
        pageSize: Int
    ) async throws -> MediaDirectoryChildrenPage {
        folderRequests.append(FolderRequest(path: path, afterName: afterName, pageSize: pageSize))
        if folderBrowsingUnsupported {
            throw CacheControlClientUnsupportedOperation.mediaDirectoryFolderBrowsing
        }
        if let folderError = folderErrors[path] {
            throw folderError
        }
        return folderPages[path]?[afterName ?? ""]
            ?? MediaDirectoryChildrenPage(
                directories: [],
                nextAfterName: nil
            )
    }

    struct FolderRequest: Equatable, Sendable {
        let path: String
        let afterName: String?
        let pageSize: Int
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
