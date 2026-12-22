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

    func testAnimeAndDocumentaryCatalogsLoadFiltersApplyQueriesAndAutoAdvanceEmptyMixedPages() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let client = FakePgcBrowseClient(
            catalogFilters: [
                .anime: BilibiliPgcIndexFilters(
                    groups: [
                        .init(field: "year", label: "年份", options: [.init(value: "[2026,2027)", label: "2026")]),
                        .init(field: "style_id", label: "风格", options: [.init(value: "10010", label: "原创")]),
                    ],
                    orders: [.init(order: .startDate, label: "开播时间")]
                ),
                .documentary: BilibiliPgcIndexFilters(
                    groups: [
                        .init(field: "producer_id", label: "出品", options: [.init(value: "4", label: "央视")])
                    ],
                    orders: [.init(order: .danmaku, label: "弹幕数量")]
                ),
            ],
            catalogPages: [
                "anime:1:": [.success(BilibiliPgcIndexPage(titles: [], nextPage: 2))],
                "anime:2:": [
                    .success(
                        BilibiliPgcIndexPage(
                            titles: [.init(seasonID: 301, title: "Anime 2026", subtitle: "全12话", seasonType: 1)],
                            nextPage: nil
                        )
                    )
                ],
                "anime:1:[2026,2027)": [
                    .success(
                        BilibiliPgcIndexPage(
                            titles: [.init(seasonID: 302, title: "Filtered Anime", subtitle: "更新中", seasonType: 1)],
                            nextPage: nil
                        )
                    )
                ],
                "documentary:1:": [
                    .success(
                        BilibiliPgcIndexPage(
                            titles: [.init(seasonID: 401, title: "Doc One", subtitle: "全6集", seasonType: 3)],
                            nextPage: 2
                        )
                    )
                ],
                "documentary:1:4": [
                    .success(
                        BilibiliPgcIndexPage(
                            titles: [.init(seasonID: 402, title: "CCTV Doc", subtitle: "全8集", seasonType: 3)],
                            nextPage: nil
                        )
                    )
                ],
            ]
        )

        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        await model.loadCatalog(.anime, using: endpoint)
        XCTAssertEqual(model.catalogState(for: .anime).titles.map(\.seasonID), [301])

        await model.loadCatalogFilters(.anime)
        XCTAssertEqual(model.catalogState(for: .anime).filters?.groups.count, 2)
        await model.applyCatalogQuery(
            BilibiliPgcIndexQuery(order: .startDate, filters: ["year": "[2026,2027)"]),
            for: .anime
        )
        XCTAssertEqual(model.catalogState(for: .anime).titles.map(\.seasonID), [302])

        await model.loadCatalog(.documentary)
        XCTAssertEqual(model.catalogState(for: .documentary).titles.map(\.seasonID), [401])
        XCTAssertTrue(model.canLoadMoreCatalog(for: .documentary))

        await model.loadCatalogFilters(.documentary)
        await model.applyCatalogQuery(
            BilibiliPgcIndexQuery(order: .danmaku, filters: ["producer_id": "4"]),
            for: .documentary
        )
        XCTAssertEqual(model.catalogState(for: .documentary).titles.map(\.seasonID), [402])
        XCTAssertFalse(model.canLoadMoreCatalog(for: .documentary))
    }

    func testTypedPgcSearchPaginatesAndDiscardsStaleQueryOnNewSubmissionOrEndpointChange() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let client = FakePgcBrowseClient(
            searchPages: [
                "all:1:流浪地球": [
                    .success(
                        BilibiliPgcSearchPage(
                            titles: [.init(seasonID: 48_706, title: "流浪地球3", subtitle: "电影", seasonType: 2)],
                            nextPage: 2,
                            total: 2
                        )
                    )
                ],
                "all:2:流浪地球": [
                    .success(
                        BilibiliPgcSearchPage(
                            titles: [.init(seasonID: 48_707, title: "流浪地球2", subtitle: "电影", seasonType: 2)],
                            nextPage: nil,
                            total: 2
                        )
                    )
                ],
                "documentary:1:舌尖": [
                    .success(
                        BilibiliPgcSearchPage(
                            titles: [.init(seasonID: 95_645, title: "舌尖上的中国4", subtitle: "纪录片", seasonType: 3)],
                            nextPage: nil,
                            total: 1
                        )
                    )
                ],
            ]
        )

        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(endpoint)
        await model.submitSearch(keyword: "流浪地球", scope: .all)
        XCTAssertEqual(model.searchTitles.map(\.seasonID), [48_706])
        XCTAssertEqual(model.searchTotal, 2)
        XCTAssertTrue(model.canLoadMoreSearchResults)

        await model.loadMoreSearchResults()
        XCTAssertEqual(model.searchTitles.map(\.seasonID), [48_706, 48_707])
        XCTAssertFalse(model.canLoadMoreSearchResults)

        await model.submitSearch(keyword: "舌尖", scope: .documentary)
        XCTAssertEqual(model.searchTitles.map(\.seasonID), [95_645])
        XCTAssertEqual(model.activeSearchScope, .documentary)

        model.searchScope = .anime
        XCTAssertTrue(model.searchTitles.isEmpty)
        XCTAssertFalse(model.hasSubmittedSearch)
        XCTAssertEqual(model.searchKeyword, "舌尖")

        model.useSupportedEndpoint(nil)
        XCTAssertTrue(model.searchTitles.isEmpty)
        XCTAssertFalse(model.hasSubmittedSearch)
    }

    func testReplacingInFlightSearchResetsLoadingFlagsAndAppliesNewResults() async throws {
        let endpoint = try XCTUnwrap(CacheServerEndpoint.normalized(from: "cache.local"))
        let client = FakePgcBrowseClient(
            searchPages: [
                "all:1:first": [
                    .success(
                        BilibiliPgcSearchPage(
                            titles: [.init(seasonID: 1001, title: "Stale First", subtitle: "番剧", seasonType: 1)],
                            nextPage: nil,
                            total: 1
                        )
                    )
                ],
                "all:1:second": [
                    .success(
                        BilibiliPgcSearchPage(
                            titles: [.init(seasonID: 1002, title: "Fresh Second", subtitle: "纪录片", seasonType: 3)],
                            nextPage: nil,
                            total: 1
                        )
                    )
                ],
            ],
            suspendedSearchKeys: ["all:1:first"]
        )

        let model = BilibiliPgcBrowseViewModel(clientFactory: { _ in client })
        model.useSupportedEndpoint(endpoint)
        let firstTask = Task { await model.submitSearch(keyword: "first", scope: .all) }
        await client.waitForSearchRequest("all:1:first")
        XCTAssertTrue(model.isSearching)

        await model.submitSearch(keyword: "second", scope: .all)
        XCTAssertEqual(model.searchTitles.map(\.seasonID), [1002])
        XCTAssertFalse(model.isSearching)
        XCTAssertFalse(model.isLoadingMoreSearch)

        await client.releaseSearchRequest("all:1:first")
        await firstTask.value
        XCTAssertEqual(model.searchTitles.map(\.seasonID), [1002])
        XCTAssertFalse(model.isSearching)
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
    private let catalogFilters: [BilibiliPgcIndexKind: BilibiliPgcIndexFilters]
    private var catalogPages: [String: [Result<BilibiliPgcIndexPage, FakePgcBrowseError>]]
    private var searchPages: [String: [Result<BilibiliPgcSearchPage, FakePgcBrowseError>]]
    private let suspendedSearchKeys: Set<String>
    private var startedSearchKeys: Set<String> = []
    private var searchStartWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var searchResponseContinuations: [String: CheckedContinuation<BilibiliPgcSearchPage, Error>] = [:]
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
        suspendedMovieQueries: Set<String> = [],
        catalogFilters: [BilibiliPgcIndexKind: BilibiliPgcIndexFilters] = [:],
        catalogPages: [String: [Result<BilibiliPgcIndexPage, FakePgcBrowseError>]] = [:],
        searchPages: [String: [Result<BilibiliPgcSearchPage, FakePgcBrowseError>]] = [:],
        suspendedSearchKeys: Set<String> = []
    ) {
        self.animeDays = animeDays
        self.moviePages = moviePages
        self.suspendedMoviePages = suspendedMoviePages
        self.suspendAnimeResponse = suspendAnimeResponse
        self.suspendedMovieQueries = suspendedMovieQueries
        self.catalogFilters = catalogFilters
        self.catalogPages = catalogPages
        self.searchPages = searchPages
        self.suspendedSearchKeys = suspendedSearchKeys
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

    func getBilibiliPgcIndexFilters(kind: BilibiliPgcIndexKind) async throws -> BilibiliPgcIndexFilters {
        guard let filters = catalogFilters[kind] else {
            throw FakePgcBrowseError.unexpectedCall
        }
        return filters
    }

    func listBilibiliPgcIndex(
        kind: BilibiliPgcIndexKind,
        page: UInt32,
        query: BilibiliPgcIndexQuery
    ) async throws -> BilibiliPgcIndexPage {
        let filterValue = query.filters.values.sorted().joined(separator: ",")
        let key = "\(kind.rawValue):\(page):\(filterValue)"
        guard var responses = catalogPages[key], !responses.isEmpty else {
            throw FakePgcBrowseError.unexpectedCall
        }
        let response = responses.removeFirst()
        catalogPages[key] = responses
        return try response.get()
    }

    func searchBilibiliPgc(
        keyword: String,
        scope: BilibiliPgcSearchScope,
        page: UInt32
    ) async throws -> BilibiliPgcSearchPage {
        let key = "\(scope.rawValue):\(page):\(keyword)"
        startedSearchKeys.insert(key)
        let waiters = searchStartWaiters.removeValue(forKey: key) ?? []
        waiters.forEach { $0.resume() }
        if suspendedSearchKeys.contains(key) {
            return try await withCheckedThrowingContinuation { continuation in
                searchResponseContinuations[key] = continuation
            }
        }
        return try takeSearchPageResponse(key)
    }

    private func takeSearchPageResponse(_ key: String) throws -> BilibiliPgcSearchPage {
        guard var responses = searchPages[key], !responses.isEmpty else {
            throw FakePgcBrowseError.unexpectedCall
        }
        let response = responses.removeFirst()
        searchPages[key] = responses
        return try response.get()
    }

    func waitForSearchRequest(_ key: String) async {
        guard !startedSearchKeys.contains(key) else { return }
        await withCheckedContinuation { searchStartWaiters[key, default: []].append($0) }
    }

    func releaseSearchRequest(_ key: String) {
        guard let continuation = searchResponseContinuations.removeValue(forKey: key) else { return }
        do {
            continuation.resume(returning: try takeSearchPageResponse(key))
        } catch {
            continuation.resume(throwing: error)
        }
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
