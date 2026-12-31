import XCTest
import TVOSNetPlayerCacheClient
@testable import TVOSNetPlayerCore

final class LocalMediaLibraryViewModelTests: XCTestCase {
    @MainActor
    func testRootNavigationPagingAndBackFocusRestoration() async {
        let root = Self.root(id: "local-root")
        let folder = LocalMediaEntry(name: "Movies", relativePath: "Movies", item: nil)
        let rootFile = LocalMediaEntry(
            name: "root.mkv",
            relativePath: "root.mkv",
            item: Self.item("root-item")
        )
        let firstMovie = LocalMediaEntry(
            name: "first.mkv",
            relativePath: "Movies/first.mkv",
            item: Self.item("first-item")
        )
        let secondMovie = LocalMediaEntry(
            name: "second.mkv",
            relativePath: "Movies/second.mkv",
            item: Self.item("second-item")
        )
        let client = LocalMediaPageClient(pages: [
            LocalMediaRequest(rootID: root.id, directory: "", afterName: ""): .init(
                entries: [folder, rootFile],
                nextAfterName: "root.mkv"
            ),
            LocalMediaRequest(rootID: root.id, directory: "Movies", afterName: ""): .init(
                entries: [firstMovie],
                nextAfterName: "first.mkv"
            ),
            LocalMediaRequest(rootID: root.id, directory: "Movies", afterName: "first.mkv"): .init(
                entries: [secondMovie],
                nextAfterName: nil
            ),
        ])
        let endpoint = CacheServerEndpoint(host: "media.local")
        let model = LocalMediaLibraryViewModel(clientFactory: { _ in client })

        await model.openRoot(root, endpoint: endpoint)
        XCTAssertEqual(model.currentRoot, root)
        XCTAssertEqual(model.currentRelativeDirectory, "")
        XCTAssertEqual(model.entries, [folder, rootFile])
        XCTAssertTrue(model.canLoadMore)

        await model.openFolder(folder)
        XCTAssertEqual(model.pathStack, ["Movies"])
        XCTAssertEqual(model.currentRelativeDirectory, "Movies")
        XCTAssertEqual(model.entries, [firstMovie])

        await model.loadMore()
        XCTAssertEqual(model.entries, [firstMovie, secondMovie])
        XCTAssertNil(model.nextPage)
        XCTAssertFalse(model.canLoadMore)

        let focusName = await model.goBack()
        XCTAssertEqual(focusName, "Movies")
        XCTAssertEqual(model.pathStack, [])
        XCTAssertEqual(model.currentRelativeDirectory, "")
        XCTAssertEqual(model.entries, [folder, rootFile])

        let requests = await client.requests
        XCTAssertEqual(requests.map(\.directory), ["", "Movies", "Movies", ""])
        XCTAssertEqual(requests.map(\.afterName), ["", "", "first.mkv", ""])
    }

    @MainActor
    func testRootChangeInvalidatesInFlightFolderResponse() async {
        let firstRoot = Self.root(id: "first-root")
        let secondRoot = Self.root(id: "second-root")
        let slowFolder = LocalMediaEntry(name: "Slow", relativePath: "Slow", item: nil)
        let newEntry = LocalMediaEntry(
            name: "new.mkv",
            relativePath: "new.mkv",
            item: Self.item("new-item")
        )
        let client = LocalMediaPageClient(
            pages: [
                LocalMediaRequest(rootID: firstRoot.id, directory: "", afterName: ""): .init(
                    entries: [slowFolder],
                    nextAfterName: nil
                ),
                LocalMediaRequest(rootID: secondRoot.id, directory: "", afterName: ""): .init(
                    entries: [newEntry],
                    nextAfterName: nil
                ),
            ],
            delayedDirectory: "Slow"
        )
        let firstEndpoint = CacheServerEndpoint(host: "first.local")
        let secondEndpoint = CacheServerEndpoint(host: "second.local")
        let model = LocalMediaLibraryViewModel(clientFactory: { _ in client })

        await model.openRoot(firstRoot, endpoint: firstEndpoint)
        let folderTask = Task { await model.openFolder(slowFolder) }
        await client.waitForDelayedRequest()

        await model.openRoot(secondRoot, endpoint: secondEndpoint)
        await client.completeDelayedRequest(
            with: .init(
                entries: [LocalMediaEntry(name: "stale.mkv", relativePath: "Slow/stale.mkv", item: Self.item("stale"))],
                nextAfterName: nil
            ))
        await folderTask.value

        XCTAssertEqual(model.currentRoot?.id, secondRoot.id)
        XCTAssertEqual(model.pathStack, [])
        XCTAssertEqual(model.entries, [newEntry])
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testRepeatedLocalMediaCursorStopsPaging() async {
        let root = Self.root(id: "local-root")
        let file = LocalMediaEntry(name: "first.mkv", relativePath: "first.mkv", item: Self.item("first"))
        let client = LocalMediaPageClient(pages: [
            LocalMediaRequest(rootID: root.id, directory: "", afterName: ""): .init(
                entries: [file],
                nextAfterName: "repeat"
            ),
            LocalMediaRequest(rootID: root.id, directory: "", afterName: "repeat"): .init(
                entries: [],
                nextAfterName: "repeat"
            ),
        ])
        let model = LocalMediaLibraryViewModel(clientFactory: { _ in client })

        await model.openRoot(root, endpoint: CacheServerEndpoint(host: "media.local"))
        await model.loadMore()

        XCTAssertEqual(model.entries, [file])
        XCTAssertNil(model.nextPage)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.errorMessage, "The cache server returned a repeated local media page cursor.")
    }

    @MainActor
    func testImportedMediaExclusionAppliesToEveryPageAndKeepsEmptyFilteredCursorPageable() async throws {
        let suiteName = "LocalMediaLibraryViewModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let imported = Self.item("imported", readOnly: true)
        let regular = Self.item("regular")
        let client = CacheLibraryPageProbeClient(
            serverInfo: Self.serverInfo(supportsLocalMediaBrowsing: true),
            pages: [
                "": .init(items: [imported], nextPageToken: "cursor-1"),
                "cursor-1": .init(items: [regular], nextPageToken: ""),
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "media.local",
            defaults: defaults,
            excludesImportedMedia: true,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()
        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.items, [])
        XCTAssertTrue(model.canLoadMore)
        XCTAssertTrue(model.supportsLocalMediaBrowsing)
        XCTAssertEqual(model.localMediaBrowseEndpoint?.displayAddress, "media.local:50051")

        await model.loadMore()

        XCTAssertEqual(model.items, [regular])
        let exclusionRequests = await client.exclusionRequests
        XCTAssertEqual(exclusionRequests, [true, true])
        model.serverAddressText = "other.local"
        XCTAssertNil(model.localMediaBrowseEndpoint)
    }

    @MainActor
    func testNoCapabilityPreservesReadOnlyLibraryItemsWhenOptedIn() async throws {
        let suiteName = "LocalMediaLibraryViewModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let imported = Self.item("imported", readOnly: true)
        let client = CacheLibraryPageProbeClient(
            serverInfo: Self.serverInfo(supportsLocalMediaBrowsing: false),
            pages: ["": .init(items: [imported], nextPageToken: "")]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "legacy.local",
            defaults: defaults,
            excludesImportedMedia: true,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()
        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.items, [imported])
        XCTAssertFalse(model.supportsLocalMediaBrowsing)
        XCTAssertNil(model.localMediaBrowseEndpoint)
        let exclusionRequests = await client.exclusionRequests
        XCTAssertEqual(exclusionRequests, [false])
    }

    @MainActor
    func testLegacyClientDefaultFilterOverloadStillAllowsPagingPastEmptyFilteredPage() async throws {
        let suiteName = "LocalMediaLibraryViewModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacy = Self.item("legacy-imported", readOnly: true)
        let current = Self.item("current")
        let client = LegacyCacheLibraryPageClient(
            serverInfo: Self.serverInfo(supportsLocalMediaBrowsing: true),
            pages: [
                "": .init(items: [legacy], nextPageToken: "page-2"),
                "page-2": .init(items: [current], nextPageToken: ""),
            ]
        )
        let model = CacheLibraryViewModel(
            defaultServerAddressText: "legacy-client.local",
            defaults: defaults,
            excludesImportedMedia: true,
            clientFactory: { _ in client }
        )

        let refreshResult = await model.refresh()
        XCTAssertEqual(refreshResult, .succeeded)
        XCTAssertEqual(model.items, [])
        XCTAssertTrue(model.canLoadMore)

        await model.loadMore()

        XCTAssertEqual(model.items, [current])
        let requestedPageTokens = await client.requestedPageTokens
        XCTAssertEqual(requestedPageTokens, ["", "page-2"])
    }

    private static func root(id: String) -> CacheRoot {
        CacheRoot(
            id: id,
            label: id,
            kind: "LOCAL_MEDIA",
            path: "/not-used-by-the-client",
            writable: false,
            freeBytes: 10,
            totalBytes: 20
        )
    }

    private static func item(_ id: String, readOnly: Bool = false) -> CacheLibraryItem {
        CacheLibraryItem(
            id: id,
            title: id,
            subtitle: "",
            source: "localCache",
            sourceID: id,
            posterURI: "",
            variants: [],
            readOnly: readOnly
        )
    }

    private static func serverInfo(supportsLocalMediaBrowsing: Bool) -> CacheServerSummary {
        CacheServerSummary(
            id: "server-1",
            name: "Test cache",
            version: "1.0",
            mediaBaseURIs: [],
            capabilities: supportsLocalMediaBrowsing ? [CacheServerCapability.localMediaBrowsing] : []
        )
    }
}

private extension CacheControlClient {
    func getPlaybackSource(itemID: String, variantID: String) async throws -> CachePlaybackSource {
        throw CacheLibraryTestClientError.unimplemented
    }

    func deleteLibraryItem(id: String) async throws -> Bool {
        false
    }

    func getTask(id: String) async throws -> CacheTask {
        throw CacheLibraryTestClientError.unimplemented
    }

    func watchTasks(ids: [String]) async -> AsyncThrowingStream<CacheTask, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancelTask(id: String) async throws -> CacheTask {
        throw CacheLibraryTestClientError.unimplemented
    }

    func createBilibiliPlaybackTask(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        throw CacheLibraryTestClientError.unimplemented
    }
}

private enum CacheLibraryTestClientError: Error {
    case unimplemented
}

private struct LocalMediaRequest: Hashable, Sendable {
    let rootID: String
    let directory: String
    let afterName: String
}

private actor LocalMediaPageClient: CacheControlClient {
    private let pages: [LocalMediaRequest: LocalMediaEntriesPage]
    private let delayedDirectory: String?
    private var delayedContinuation: CheckedContinuation<LocalMediaEntriesPage, Error>?
    private var delayedRequestStarted = false
    private var delayedRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var requests: [LocalMediaRequest] = []

    init(
        pages: [LocalMediaRequest: LocalMediaEntriesPage],
        delayedDirectory: String? = nil
    ) {
        self.pages = pages
        self.delayedDirectory = delayedDirectory
    }

    func getServerInfo() async throws -> CacheServerSummary {
        CacheServerSummary(id: "server", name: "Server", version: "1", mediaBaseURIs: [], capabilities: [])
    }

    func listCacheRoots() async throws -> [CacheRoot] { [] }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        CacheLibraryItemsPage(items: [], nextPageToken: "")
    }

    func listLocalMediaEntries(
        rootID: String,
        relativeDirectory: String,
        afterName: String?,
        pageSize: Int
    ) async throws -> LocalMediaEntriesPage {
        let request = LocalMediaRequest(rootID: rootID, directory: relativeDirectory, afterName: afterName ?? "")
        requests.append(request)
        if relativeDirectory == delayedDirectory {
            delayedRequestStarted = true
            delayedRequestWaiters.forEach { $0.resume() }
            delayedRequestWaiters = []
            return try await withCheckedThrowingContinuation { delayedContinuation = $0 }
        }
        return pages[request] ?? LocalMediaEntriesPage(entries: [], nextAfterName: nil)
    }

    func waitForDelayedRequest() async {
        guard !delayedRequestStarted else { return }
        await withCheckedContinuation { delayedRequestWaiters.append($0) }
    }

    func completeDelayedRequest(with page: LocalMediaEntriesPage) {
        delayedContinuation?.resume(returning: page)
        delayedContinuation = nil
    }
}

private actor CacheLibraryPageProbeClient: CacheControlClient {
    private let serverInfo: CacheServerSummary
    private let pages: [String: CacheLibraryItemsPage]
    private(set) var exclusionRequests: [Bool] = []

    init(serverInfo: CacheServerSummary, pages: [String: CacheLibraryItemsPage]) {
        self.serverInfo = serverInfo
        self.pages = pages
    }

    func getServerInfo() async throws -> CacheServerSummary { serverInfo }

    func listCacheRoots() async throws -> [CacheRoot] { [] }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        pages[pageToken] ?? CacheLibraryItemsPage(items: [], nextPageToken: "")
    }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?,
        excludeReadOnly: Bool
    ) async throws -> CacheLibraryItemsPage {
        exclusionRequests.append(excludeReadOnly)
        return pages[pageToken] ?? CacheLibraryItemsPage(items: [], nextPageToken: "")
    }
}

private actor LegacyCacheLibraryPageClient: CacheControlClient {
    private let serverInfo: CacheServerSummary
    private let pages: [String: CacheLibraryItemsPage]
    private(set) var requestedPageTokens: [String] = []

    init(serverInfo: CacheServerSummary, pages: [String: CacheLibraryItemsPage]) {
        self.serverInfo = serverInfo
        self.pages = pages
    }

    func getServerInfo() async throws -> CacheServerSummary { serverInfo }

    func listCacheRoots() async throws -> [CacheRoot] { [] }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        requestedPageTokens.append(pageToken)
        return pages[pageToken] ?? CacheLibraryItemsPage(items: [], nextPageToken: "")
    }
}
