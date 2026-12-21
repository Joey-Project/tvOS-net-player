import XCTest
import TVOSNetPlayerCacheClient
@testable import TVOSNetPlayerCore

@MainActor
final class BilibiliPgcBrowseViewModelTests: XCTestCase {
    func testAnimeTimetableGroupsTitlesByDayAndSortsChronologically() async throws {
        let later = BilibiliAnimeTimetableDay(
            date: "Friday",
            dateTimestamp: 20,
            isToday: false,
            titles: [.init(seasonID: 2, title: "Later", subtitle: "Episode 2: Arrival")]
        )
        let today = BilibiliAnimeTimetableDay(
            date: "Thursday",
            dateTimestamp: 10,
            isToday: true,
            titles: [.init(seasonID: 1, title: "Today", subtitle: "Episode 1: Beginning")]
        )
        let client = FakePgcBrowseClient(animeDays: [later, today])
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))

        await model.loadAnimeTimetable()

        XCTAssertEqual(model.animeDays, [today, later])
        XCTAssertEqual(
            model.animeDays.flatMap { $0.titles.map(\.subtitle) }, ["Episode 1: Beginning", "Episode 2: Arrival"])
        XCTAssertNil(model.animeErrorMessage)
    }

    func testMovieIndexPaginatesAndDeduplicatesSeasonIDs() async throws {
        let pageOne = BilibiliMoviePage(
            titles: [
                .init(seasonID: 11, title: "First", subtitle: "2024"),
                .init(seasonID: 12, title: "Second", subtitle: "2023"),
            ],
            nextPage: 2
        )
        let pageTwo = BilibiliMoviePage(
            titles: [
                .init(seasonID: 12, title: "Duplicate", subtitle: "2023"),
                .init(seasonID: 13, title: "Third", subtitle: "2022"),
            ],
            nextPage: nil
        )
        let client = FakePgcBrowseClient(moviePages: [1: [.success(pageOne)], 2: [.success(pageTwo)]])
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))

        await model.loadMovies()
        await model.loadMoreMovies()

        let requestedPages = await client.moviePageRequestsSnapshot()
        XCTAssertEqual(requestedPages, [1, 2])
        XCTAssertEqual(model.movieTitles.map(\.seasonID), [11, 12, 13])
        XCTAssertEqual(model.movieTitles.map(\.title), ["First", "Second", "Third"])
        XCTAssertFalse(model.hasMoreMovies)
    }

    func testLoadMoviesUsingEndpointBootstrapsWithoutEndpointObserver() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let page = BilibiliMoviePage(titles: [.init(seasonID: 1, title: "Movie", subtitle: "")], nextPage: nil)
        let client = FakePgcBrowseClient(moviePages: [1: [.success(page)]])
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })

        await model.loadMovies(using: endpoint)

        XCTAssertEqual(model.movieTitles.map(\.seasonID), [1])
        XCTAssertTrue(model.hasLoadedFirstMoviePage)
        let requests = await client.movieRequestsSnapshot()
        XCTAssertEqual(requests.map { $0.page }, [1])
    }

    func testEmptyFirstMoviePageIsLoadedAndFailedFirstPageCanRetry() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let emptyClient = FakePgcBrowseClient(moviePages: [1: [.success(.init(titles: [], nextPage: nil))]])
        let emptyModel = BilibiliPgcBrowseViewModel(clientFactory: { _ in emptyClient })
        await emptyModel.loadMovies(using: endpoint)
        XCTAssertTrue(emptyModel.hasLoadedFirstMoviePage)
        XCTAssertFalse(emptyModel.canRetryMovies)
        XCTAssertNil(emptyModel.movieErrorMessage)

        let retryClient = FakePgcBrowseClient(moviePages: [
            1: [
                .failure(FakePgcBrowseError.pageFailed),
                .success(
                    .init(
                        titles: [.init(seasonID: 2, title: "Recovered", subtitle: "")], nextPage: nil
                    )),
            ]
        ])
        let retryModel = BilibiliPgcBrowseViewModel(clientFactory: { _ in retryClient })
        await retryModel.loadMovies(using: endpoint)
        XCTAssertFalse(retryModel.hasLoadedFirstMoviePage)
        XCTAssertTrue(retryModel.canRetryMovies)
        await retryModel.loadMovies()
        XCTAssertTrue(retryModel.hasLoadedFirstMoviePage)
        XCTAssertEqual(retryModel.movieTitles.map(\.seasonID), [2])
        let requests = await retryClient.movieRequestsSnapshot()
        XCTAssertEqual(requests.map { $0.page }, [1, 1])
    }

    func testApplyingMovieQueryResetsPagesAndIgnoresStaleCompletion() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let original = BilibiliMovieQuery()
        let filtered = BilibiliMovieQuery(area: "jp", order: .score)
        let client = FakePgcBrowseClient(
            moviePages: [
                1: [
                    .success(.init(titles: [.init(seasonID: 3, title: "Stale", subtitle: "")], nextPage: 2)),
                    .success(.init(titles: [.init(seasonID: 4, title: "Filtered", subtitle: "")], nextPage: 3)),
                ]
            ],
            suspendedMovieQueries: ["2:\(original.area)"]
        )
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        await model.loadMovies(using: endpoint)
        let staleRequest = Task { await model.loadMoreMovies() }
        await client.waitForMoviePageRequest(2)
        await model.loadMovieFilters()
        await model.applyMovieQuery(filtered)
        await client.releaseMovieQuery(area: "", page: 2)
        await staleRequest.value

        XCTAssertEqual(model.movieQuery, filtered)
        XCTAssertEqual(model.movieTitles.map(\.seasonID), [4])
        let requests = await client.movieRequestsSnapshot()
        XCTAssertEqual(requests.map { $0.page }, [1, 2, 1])
    }

    func testMovieQueryIsPreservedAcrossPageRequests() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let query = BilibiliMovieQuery(area: "jp", genre: "drama", order: .releaseDate)
        let client = FakePgcBrowseClient(moviePages: [
            1: [
                .success(.init(titles: [.init(seasonID: 5, title: "Default", subtitle: "")], nextPage: 2)),
                .success(.init(titles: [.init(seasonID: 7, title: "Filtered", subtitle: "")], nextPage: 2)),
            ],
            2: [.success(.init(titles: [.init(seasonID: 6, title: "Two", subtitle: "")], nextPage: nil))],
        ])
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        await model.loadMovies(using: endpoint)
        await model.loadMovieFilters()
        await model.applyMovieQuery(query)
        await model.loadMoreMovies()

        let requests = await client.movieRequestsSnapshot()
        XCTAssertEqual(requests.map { $0.query }, [BilibiliMovieQuery(), query, query])
    }

    func testMovieIndexLoadsNearEndAndDoesNotDuplicateInFlightPage() async throws {
        let firstPage = BilibiliMoviePage(
            titles: [.init(seasonID: 16, title: "First", subtitle: "")],
            nextPage: 2
        )
        let secondPage = BilibiliMoviePage(
            titles: [.init(seasonID: 17, title: "Second", subtitle: "")],
            nextPage: nil
        )
        let client = FakePgcBrowseClient(
            moviePages: [1: [.success(firstPage)], 2: [.success(secondPage)]],
            suspendedMoviePages: [2]
        )
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))
        await model.loadMovies()

        let loadMore = Task { await model.loadMoreMoviesIfNeeded(appearingSeasonID: 16) }
        await client.waitForMoviePageRequest(2)
        XCTAssertTrue(model.isLoadingMoreMovies)

        await model.loadMoreMovies()
        await client.releaseMoviePage(2)
        await loadMore.value

        let requestedPages = await client.moviePageRequestsSnapshot()
        XCTAssertEqual(requestedPages, [1, 2])
        XCTAssertEqual(model.movieTitles.map(\.seasonID), [16, 17])
    }

    func testMovieLoadMoreFailureKeepsLoadedTitlesAndCanRetrySamePage() async throws {
        let firstPage = BilibiliMoviePage(
            titles: [.init(seasonID: 21, title: "Loaded", subtitle: "")],
            nextPage: 2
        )
        let secondPage = BilibiliMoviePage(
            titles: [.init(seasonID: 22, title: "Next", subtitle: "")],
            nextPage: nil
        )
        let client = FakePgcBrowseClient(
            moviePages: [
                1: [.success(firstPage)],
                2: [.failure(FakePgcBrowseError.pageFailed), .success(secondPage)],
            ]
        )
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))

        await model.loadMovies()
        await model.loadMoreMovies()

        XCTAssertEqual(model.movieTitles.map(\.seasonID), [21])
        XCTAssertNotNil(model.movieErrorMessage)
        XCTAssertTrue(model.canRetryMovies)

        await model.loadMoreMovies()

        XCTAssertEqual(model.movieTitles.map(\.seasonID), [21, 22])
        XCTAssertNil(model.movieErrorMessage)
        XCTAssertFalse(model.hasMoreMovies)
        let requestedPages = await client.moviePageRequestsSnapshot()
        XCTAssertEqual(requestedPages, [1, 2, 2])
    }

    func testMoviePageLimitRetainsValidContinuationButDoesNotRequestBeyondLimit() async throws {
        let pages: [UInt32: [Result<BilibiliMoviePage, FakePgcBrowseError>]] = Dictionary(
            uniqueKeysWithValues: (1...BilibiliPgcBrowseViewModel.maximumMoviePages).map { page in
                let nextPage = UInt32(page + 1)
                return (
                    UInt32(page),
                    [
                        .success(BilibiliMoviePage(titles: [], nextPage: nextPage))
                    ]
                )
            }
        )
        let client = FakePgcBrowseClient(moviePages: pages)
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))

        await model.loadMovies()
        for _ in 1..<BilibiliPgcBrowseViewModel.maximumMoviePages {
            await model.loadMoreMovies()
        }
        await model.loadMoreMovies()

        XCTAssertTrue(model.hasReachedMoviePageLimit)
        XCTAssertFalse(model.hasMoreMovies)
        XCTAssertFalse(model.canLoadMoreMovies)
        let requestedPages = await client.moviePageRequestsSnapshot()
        XCTAssertEqual(requestedPages.count, BilibiliPgcBrowseViewModel.maximumMoviePages)
        XCTAssertEqual(requestedPages.last, UInt32(BilibiliPgcBrowseViewModel.maximumMoviePages))
    }

    func testStaleAnimeResponseIsIgnoredAfterSupportedEndpointClears() async throws {
        let day = BilibiliAnimeTimetableDay(
            date: "Today",
            dateTimestamp: 10,
            isToday: true,
            titles: [.init(seasonID: 31, title: "Stale", subtitle: "Episode 1")]
        )
        let client = FakePgcBrowseClient(animeDays: [day], suspendAnimeResponse: true)
        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local")))
        let request = Task { await model.loadAnimeTimetable() }
        await client.waitForAnimeRequest()

        model.useSupportedEndpoint(nil)
        await client.releaseAnimeRequest()
        await request.value

        XCTAssertTrue(model.animeDays.isEmpty)
        XCTAssertNil(model.animeErrorMessage)
        XCTAssertFalse(model.isLoadingAnime)
    }
}

private enum FakePgcBrowseError: Error, Sendable {
    case unexpectedCall
    case pageFailed
}

private actor FakePgcBrowseClient: CacheControlClient {
    private let animeDays: [BilibiliAnimeTimetableDay]
    private var moviePages: [UInt32: [Result<BilibiliMoviePage, FakePgcBrowseError>]]
    private let suspendedMoviePages: Set<UInt32>
    private let suspendAnimeResponse: Bool
    private let suspendedMovieQueries: Set<String>
    private var animeRequestStarted = false
    private var animeStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var animeResponseContinuation: CheckedContinuation<[BilibiliAnimeTimetableDay], Error>?
    private var moviePageRequests: [UInt32] = []
    private var movieRequests: [(page: UInt32, query: BilibiliMovieQuery)] = []
    private var moviePageRequestWaiters: [UInt32: [CheckedContinuation<Void, Never>]] = [:]
    private var moviePageResponseContinuations: [UInt32: CheckedContinuation<BilibiliMoviePage, Error>] = [:]
    private var movieQueryResponseContinuations: [String: CheckedContinuation<BilibiliMoviePage, Error>] = [:]

    init(
        animeDays: [BilibiliAnimeTimetableDay] = [],
        moviePages: [UInt32: [Result<BilibiliMoviePage, FakePgcBrowseError>]] = [:],
        suspendedMoviePages: Set<UInt32> = [],
        suspendAnimeResponse: Bool = false,
        suspendedMovieQueries: Set<String> = []
    ) {
        self.animeDays = animeDays
        self.moviePages = moviePages
        self.suspendedMoviePages = suspendedMoviePages
        self.suspendAnimeResponse = suspendAnimeResponse
        self.suspendedMovieQueries = suspendedMovieQueries
    }

    func getServerInfo() async throws -> CacheServerSummary {
        CacheServerSummary(id: "test", name: "Test", version: "1", mediaBaseURIs: [], capabilities: [])
    }

    func getBilibiliAnimeTimetable() async throws -> [BilibiliAnimeTimetableDay] {
        guard suspendAnimeResponse else { return animeDays }
        animeRequestStarted = true
        let waiters = animeStartWaiters
        animeStartWaiters = []
        waiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation { continuation in
            animeResponseContinuation = continuation
        }
    }

    func listBilibiliMovies(page: UInt32) async throws -> BilibiliMoviePage {
        try await listBilibiliMovies(page: page, query: BilibiliMovieQuery())
    }

    func listBilibiliMovies(page: UInt32, query: BilibiliMovieQuery) async throws -> BilibiliMoviePage {
        moviePageRequests.append(page)
        movieRequests.append((page, query))
        let waiters = moviePageRequestWaiters.removeValue(forKey: page) ?? []
        waiters.forEach { $0.resume() }
        if suspendedMoviePages.contains(page) {
            return try await withCheckedThrowingContinuation { continuation in
                moviePageResponseContinuations[page] = continuation
            }
        }
        let suspensionKey = "\(page):\(query.area)"
        if suspendedMovieQueries.contains(suspensionKey) {
            return try await withCheckedThrowingContinuation { continuation in
                movieQueryResponseContinuations[suspensionKey] = continuation
            }
        }
        return try takeMoviePageResponse(page)
    }

    func getBilibiliMovieFilters() async throws -> BilibiliMovieFilters {
        BilibiliMovieFilters(areas: [.init(value: "jp", label: "Japan")], genres: [], releaseDates: [])
    }

    private func takeMoviePageResponse(_ page: UInt32) throws -> BilibiliMoviePage {
        guard var responses = moviePages[page], !responses.isEmpty else {
            throw FakePgcBrowseError.unexpectedCall
        }
        let response = responses.removeFirst()
        moviePages[page] = responses
        return try response.get()
    }

    func listCacheRoots() async throws -> [CacheRoot] {
        throw FakePgcBrowseError.unexpectedCall
    }

    func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?
    ) async throws -> CacheLibraryItemsPage {
        throw FakePgcBrowseError.unexpectedCall
    }

    func getPlaybackSource(itemID: String, variantID: String) async throws -> CachePlaybackSource {
        throw FakePgcBrowseError.unexpectedCall
    }

    func deleteLibraryItem(id: String) async throws -> Bool {
        throw FakePgcBrowseError.unexpectedCall
    }

    func getTask(id: String) async throws -> CacheTask {
        throw FakePgcBrowseError.unexpectedCall
    }

    func watchTasks(ids: [String]) async -> AsyncThrowingStream<CacheTask, Error> {
        AsyncThrowingStream { $0.finish(throwing: FakePgcBrowseError.unexpectedCall) }
    }

    func cancelTask(id: String) async throws -> CacheTask {
        throw FakePgcBrowseError.unexpectedCall
    }

    func createBilibiliPlaybackTask(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        throw FakePgcBrowseError.unexpectedCall
    }

    func waitForAnimeRequest() async {
        guard !animeRequestStarted else { return }
        await withCheckedContinuation { animeStartWaiters.append($0) }
    }

    func releaseAnimeRequest() {
        animeResponseContinuation?.resume(returning: animeDays)
        animeResponseContinuation = nil
    }

    func waitForMoviePageRequest(_ page: UInt32) async {
        guard !moviePageRequests.contains(page) else { return }
        await withCheckedContinuation { moviePageRequestWaiters[page, default: []].append($0) }
    }

    func releaseMoviePage(_ page: UInt32) {
        guard let continuation = moviePageResponseContinuations.removeValue(forKey: page) else { return }
        do {
            continuation.resume(returning: try takeMoviePageResponse(page))
        } catch {
            continuation.resume(throwing: error)
        }
    }

    func moviePageRequestsSnapshot() -> [UInt32] {
        moviePageRequests
    }

    func movieRequestsSnapshot() -> [(page: UInt32, query: BilibiliMovieQuery)] {
        movieRequests
    }

    func releaseMovieQuery(area: String, page: UInt32) {
        guard let continuation = movieQueryResponseContinuations.removeValue(forKey: "\(page):\(area)") else { return }
        do {
            continuation.resume(returning: try takeMoviePageResponse(page))
        } catch {
            continuation.resume(throwing: error)
        }
    }
}
