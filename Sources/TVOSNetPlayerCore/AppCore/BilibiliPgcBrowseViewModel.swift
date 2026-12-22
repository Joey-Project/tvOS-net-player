import Combine
import Foundation
import TVOSNetPlayerCacheClient

public struct BilibiliPgcCatalogState: Equatable, Sendable {
    public var titles: [BilibiliPgcTitle] = []
    public var errorMessage: String?
    public var isLoading = false
    public var isLoadingMore = false
    public var hasLoadedFirstPage = false
    public var query = BilibiliPgcIndexQuery()
    public var filters: BilibiliPgcIndexFilters?
    public var filterErrorMessage: String?
    public var isLoadingFilters = false
    public var nextPage: UInt32?
    public var requestedPageCount = 0

    public init() {}

    public func hasMore(maximumPages: Int) -> Bool {
        guard nextPage != nil else { return false }
        return requestedPageCount < maximumPages
    }

    public func hasReachedPageLimit(maximumPages: Int) -> Bool {
        requestedPageCount >= maximumPages && nextPage != nil
    }
}

@MainActor
public final class BilibiliPgcBrowseViewModel: ObservableObject {
    public static let maximumMoviePages = 100
    public static let maximumCatalogPages = 100
    public static let maximumSearchPages = 50
    private static let maxEmptyPageAutoAdvances = 2

    @Published public private(set) var animeDays: [BilibiliAnimeTimetableDay] = []
    @Published public private(set) var animeErrorMessage: String?
    @Published public private(set) var isLoadingAnime = false

    @Published public private(set) var movieTitles: [BilibiliPgcTitle] = []
    @Published public private(set) var movieErrorMessage: String?
    @Published public private(set) var isLoadingMovies = false
    @Published public private(set) var isLoadingMoreMovies = false
    @Published public private(set) var hasLoadedFirstMoviePage = false
    @Published public private(set) var movieQuery = BilibiliMovieQuery()
    @Published public private(set) var movieFilters: BilibiliMovieFilters?
    @Published public private(set) var movieFilterErrorMessage: String?
    @Published public private(set) var isLoadingMovieFilters = false

    @Published public private(set) var catalogs: [BilibiliPgcIndexKind: BilibiliPgcCatalogState] = [:]

    @Published public var searchKeyword = ""
    @Published public var searchScope: BilibiliPgcSearchScope = .all {
        didSet {
            if searchScope != oldValue {
                clearStaleSearchResultsForScopeChange()
            }
        }
    }
    @Published public private(set) var searchTitles: [BilibiliPgcTitle] = []
    @Published public private(set) var searchTotal: UInt64 = 0
    @Published public private(set) var searchErrorMessage: String?
    @Published public private(set) var isSearching = false
    @Published public private(set) var isLoadingMoreSearch = false
    @Published public private(set) var hasSubmittedSearch = false
    @Published public private(set) var activeSearchKeyword = ""
    @Published public private(set) var activeSearchScope: BilibiliPgcSearchScope = .all

    private let clientFactory: @Sendable (CacheServerEndpoint) -> any CacheControlClient
    private var supportedEndpoint: CacheServerEndpoint?
    private var animeRequestSequence = 0
    private var movieRequestSequence = 0
    private var nextMoviePage: UInt32?
    private var requestedMoviePages: Set<UInt32> = []
    private var inFlightMoviePages: Set<UInt32> = []
    private var automaticMoviePageAttempts: Set<UInt32> = []
    private var movieOptionsRequestSequence = 0

    private var catalogRequestSequences: [BilibiliPgcIndexKind: Int] = [:]
    private var catalogFilterRequestSequences: [BilibiliPgcIndexKind: Int] = [:]
    private var requestedCatalogPages: [BilibiliPgcIndexKind: Set<UInt32>] = [:]
    private var inFlightCatalogPages: [BilibiliPgcIndexKind: Set<UInt32>] = [:]
    private var automaticCatalogPageAttempts: [BilibiliPgcIndexKind: Set<UInt32>] = [:]

    private var searchRequestSequence = 0
    private var nextSearchPage: UInt32?
    private var requestedSearchPages: Set<UInt32> = []
    private var inFlightSearchPages: Set<UInt32> = []
    private var automaticSearchPageAttempts: Set<UInt32> = []

    public init(
        clientFactory: @escaping @Sendable (CacheServerEndpoint) -> any CacheControlClient = {
            GRPCCacheControlClient(endpoint: $0)
        }
    ) {
        self.clientFactory = clientFactory
    }

    public var hasMoreMovies: Bool {
        guard let nextMoviePage else {
            return false
        }
        return requestedMoviePages.count < Self.maximumMoviePages
            && !requestedMoviePages.contains(nextMoviePage)
    }

    public var canLoadMoreMovies: Bool {
        supportedEndpoint != nil && hasMoreMovies && !isLoadingMovies && !isLoadingMoreMovies
    }

    public var hasReachedMoviePageLimit: Bool {
        requestedMoviePages.count >= Self.maximumMoviePages && nextMoviePage != nil
    }

    public var canRetryMovies: Bool {
        guard movieErrorMessage != nil else {
            return false
        }
        return hasLoadedFirstMoviePage ? hasMoreMovies : supportedEndpoint != nil
    }

    public func catalogState(for kind: BilibiliPgcIndexKind) -> BilibiliPgcCatalogState {
        catalogs[kind] ?? BilibiliPgcCatalogState()
    }

    public func hasMoreCatalogPages(for kind: BilibiliPgcIndexKind) -> Bool {
        let state = catalogState(for: kind)
        guard let nextPage = state.nextPage else { return false }
        let requested = requestedCatalogPages[kind] ?? []
        return requested.count < Self.maximumCatalogPages && !requested.contains(nextPage)
    }

    public func canLoadMoreCatalog(for kind: BilibiliPgcIndexKind) -> Bool {
        let state = catalogState(for: kind)
        return supportedEndpoint != nil
            && hasMoreCatalogPages(for: kind)
            && !state.isLoading
            && !state.isLoadingMore
    }

    public func hasReachedCatalogPageLimit(for kind: BilibiliPgcIndexKind) -> Bool {
        catalogState(for: kind).hasReachedPageLimit(maximumPages: Self.maximumCatalogPages)
    }

    public func canRetryCatalog(for kind: BilibiliPgcIndexKind) -> Bool {
        let state = catalogState(for: kind)
        guard state.errorMessage != nil else { return false }
        return state.hasLoadedFirstPage ? hasMoreCatalogPages(for: kind) : supportedEndpoint != nil
    }

    public var hasMoreSearchResults: Bool {
        guard let nextSearchPage else { return false }
        return requestedSearchPages.count < Self.maximumSearchPages
            && !requestedSearchPages.contains(nextSearchPage)
    }

    public var canLoadMoreSearchResults: Bool {
        supportedEndpoint != nil && hasMoreSearchResults && !isSearching && !isLoadingMoreSearch
    }

    public var canRetrySearch: Bool {
        guard searchErrorMessage != nil, !activeSearchKeyword.isEmpty else { return false }
        return hasSubmittedSearch ? (hasMoreSearchResults || searchTitles.isEmpty) : supportedEndpoint != nil
    }

    public func useSupportedEndpoint(_ endpoint: CacheServerEndpoint?) {
        guard supportedEndpoint != endpoint else {
            return
        }

        supportedEndpoint = endpoint
        animeRequestSequence += 1
        movieOptionsRequestSequence += 1
        animeDays = []
        animeErrorMessage = nil
        isLoadingAnime = false
        isLoadingMovieFilters = false
        movieFilters = nil
        movieFilterErrorMessage = nil
        movieQuery = BilibiliMovieQuery()
        resetMoviePages()

        for kind in BilibiliPgcIndexKind.allCases {
            catalogRequestSequences[kind, default: 0] += 1
            catalogFilterRequestSequences[kind, default: 0] += 1
        }
        catalogs = [:]
        requestedCatalogPages = [:]
        inFlightCatalogPages = [:]
        automaticCatalogPageAttempts = [:]

        resetSearchState(preserveDraftInputs: true)
    }

    private func resetMoviePages() {
        movieRequestSequence += 1
        movieTitles = []
        movieErrorMessage = nil
        isLoadingMovies = false
        isLoadingMoreMovies = false
        nextMoviePage = nil
        requestedMoviePages = []
        inFlightMoviePages = []
        automaticMoviePageAttempts = []
        hasLoadedFirstMoviePage = false
    }

    private func resetCatalogPages(for kind: BilibiliPgcIndexKind) {
        catalogRequestSequences[kind, default: 0] += 1
        var state = catalogState(for: kind)
        state.titles = []
        state.errorMessage = nil
        state.isLoading = false
        state.isLoadingMore = false
        state.hasLoadedFirstPage = false
        state.nextPage = nil
        state.requestedPageCount = 0
        catalogs[kind] = state
        requestedCatalogPages[kind] = []
        inFlightCatalogPages[kind] = []
        automaticCatalogPageAttempts[kind] = []
    }

    private func resetSearchState(preserveDraftInputs: Bool) {
        searchRequestSequence += 1
        if !preserveDraftInputs {
            searchKeyword = ""
        }
        searchTitles = []
        searchTotal = 0
        searchErrorMessage = nil
        isSearching = false
        isLoadingMoreSearch = false
        hasSubmittedSearch = false
        activeSearchKeyword = ""
        nextSearchPage = nil
        requestedSearchPages = []
        inFlightSearchPages = []
        automaticSearchPageAttempts = []
    }

    public func loadAnimeTimetable() async {
        guard let endpoint = supportedEndpoint, !isLoadingAnime else {
            return
        }

        animeRequestSequence += 1
        let requestSequence = animeRequestSequence
        isLoadingAnime = true
        animeErrorMessage = nil
        defer {
            if requestSequence == animeRequestSequence {
                isLoadingAnime = false
            }
        }

        do {
            let days = try await clientFactory(endpoint).getBilibiliAnimeTimetable()
            guard isCurrentAnimeRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }
            animeDays = days.sorted { $0.dateTimestamp < $1.dateTimestamp }
        } catch {
            guard isCurrentAnimeRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }
            animeErrorMessage = error.localizedDescription
        }
    }

    public func loadMovies() async {
        guard supportedEndpoint != nil, !hasLoadedFirstMoviePage, !isLoadingMovies else {
            return
        }
        await requestMoviePage(1, isInitialPage: true)
    }

    public func loadMovies(using endpoint: CacheServerEndpoint?) async {
        guard !Task.isCancelled else { return }
        useSupportedEndpoint(endpoint)
        await loadMovies()
    }

    public func loadMovieFilters() async {
        guard let endpoint = supportedEndpoint, movieFilters == nil, !isLoadingMovieFilters else { return }
        let sequence = movieOptionsRequestSequence
        isLoadingMovieFilters = true
        movieFilterErrorMessage = nil
        defer {
            if sequence == movieOptionsRequestSequence {
                isLoadingMovieFilters = false
            }
        }
        do {
            let filters = try await clientFactory(endpoint).getBilibiliMovieFilters()
            guard sequence == movieOptionsRequestSequence, !Task.isCancelled else { return }
            movieFilters = filters
        } catch {
            guard sequence == movieOptionsRequestSequence, !Task.isCancelled else { return }
            movieFilterErrorMessage =
                error is CacheControlClientUnsupportedOperation
                ? "Movie filters require a newer cache server." : "Movie filters are unavailable. Try again."
        }
    }

    public func applyMovieQuery(_ query: BilibiliMovieQuery) async {
        guard query != movieQuery, movieFilters != nil else { return }
        movieQuery = query
        resetMoviePages()
        await loadMovies()
    }

    public func loadMoreMovies() async {
        guard canLoadMoreMovies, let nextMoviePage else {
            return
        }
        await requestMoviePage(nextMoviePage, isInitialPage: false)
    }

    public func loadMoreMoviesIfNeeded(appearingSeasonID: UInt64) async {
        guard canLoadMoreMovies,
            let nextMoviePage,
            !automaticMoviePageAttempts.contains(nextMoviePage),
            let titleIndex = movieTitles.firstIndex(where: { $0.seasonID == appearingSeasonID }),
            titleIndex >= max(0, movieTitles.count - 3)
        else {
            return
        }

        automaticMoviePageAttempts.insert(nextMoviePage)
        await requestMoviePage(nextMoviePage, isInitialPage: false)
    }

    public func loadCatalog(_ kind: BilibiliPgcIndexKind) async {
        let state = catalogState(for: kind)
        guard supportedEndpoint != nil, !state.hasLoadedFirstPage, !state.isLoading else {
            return
        }
        await requestCatalogPage(kind, page: 1, isInitialPage: true)
    }

    public func loadCatalog(_ kind: BilibiliPgcIndexKind, using endpoint: CacheServerEndpoint?) async {
        guard !Task.isCancelled else { return }
        useSupportedEndpoint(endpoint)
        await loadCatalog(kind)
    }

    public func loadCatalogFilters(_ kind: BilibiliPgcIndexKind) async {
        let state = catalogState(for: kind)
        guard let endpoint = supportedEndpoint, state.filters == nil, !state.isLoadingFilters else { return }
        let sequence = catalogFilterRequestSequences[kind, default: 0]
        var updated = state
        updated.isLoadingFilters = true
        updated.filterErrorMessage = nil
        catalogs[kind] = updated
        defer {
            if catalogFilterRequestSequences[kind, default: 0] == sequence {
                var current = catalogState(for: kind)
                current.isLoadingFilters = false
                catalogs[kind] = current
            }
        }

        do {
            let filters = try await clientFactory(endpoint).getBilibiliPgcIndexFilters(kind: kind)
            guard catalogFilterRequestSequences[kind, default: 0] == sequence,
                supportedEndpoint == endpoint,
                !Task.isCancelled
            else {
                return
            }
            var current = catalogState(for: kind)
            current.filters = filters
            catalogs[kind] = current
        } catch {
            guard catalogFilterRequestSequences[kind, default: 0] == sequence,
                supportedEndpoint == endpoint,
                !Task.isCancelled
            else {
                return
            }
            var current = catalogState(for: kind)
            current.filterErrorMessage =
                error is CacheControlClientUnsupportedOperation
                ? "Catalog filters require a newer cache server." : "Filters are unavailable. Try again."
            catalogs[kind] = current
        }
    }

    public func applyCatalogQuery(_ query: BilibiliPgcIndexQuery, for kind: BilibiliPgcIndexKind) async {
        let current = catalogState(for: kind)
        guard query != current.query, current.filters != nil else { return }
        var updated = current
        updated.query = query
        catalogs[kind] = updated
        resetCatalogPages(for: kind)
        await loadCatalog(kind)
    }

    public func loadMoreCatalog(_ kind: BilibiliPgcIndexKind) async {
        guard canLoadMoreCatalog(for: kind), let nextPage = catalogState(for: kind).nextPage else {
            return
        }
        await requestCatalogPage(kind, page: nextPage, isInitialPage: false)
    }

    public func loadMoreCatalogIfNeeded(_ kind: BilibiliPgcIndexKind, appearingSeasonID: UInt64) async {
        let state = catalogState(for: kind)
        guard canLoadMoreCatalog(for: kind),
            let nextPage = state.nextPage,
            !(automaticCatalogPageAttempts[kind] ?? []).contains(nextPage),
            let titleIndex = state.titles.firstIndex(where: { $0.seasonID == appearingSeasonID }),
            titleIndex >= max(0, state.titles.count - 3)
        else {
            return
        }

        automaticCatalogPageAttempts[kind, default: []].insert(nextPage)
        await requestCatalogPage(kind, page: nextPage, isInitialPage: false)
    }

    public func clearSearch() {
        resetSearchState(preserveDraftInputs: false)
    }

    private func clearStaleSearchResultsForScopeChange() {
        guard
            hasSubmittedSearch || !searchTitles.isEmpty || searchErrorMessage != nil || isSearching
                || isLoadingMoreSearch
        else {
            return
        }
        resetSearchState(preserveDraftInputs: true)
    }

    public func submitSearch(keyword: String? = nil, scope: BilibiliPgcSearchScope? = nil) async {
        if let keyword {
            searchKeyword = keyword
        }
        if let scope {
            searchScope = scope
        }
        let trimmed = searchKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchErrorMessage = "Enter a title to search."
            return
        }
        guard supportedEndpoint != nil else {
            searchErrorMessage = "Connect to a cache server in Settings to search."
            return
        }

        searchRequestSequence += 1
        activeSearchKeyword = trimmed
        activeSearchScope = searchScope
        searchTitles = []
        searchTotal = 0
        searchErrorMessage = nil
        isSearching = false
        isLoadingMoreSearch = false
        hasSubmittedSearch = false
        nextSearchPage = nil
        requestedSearchPages = []
        inFlightSearchPages = []
        automaticSearchPageAttempts = []

        await requestSearchPage(1, isInitialPage: true)
    }

    public func loadMoreSearchResults() async {
        guard canLoadMoreSearchResults, let nextSearchPage else { return }
        await requestSearchPage(nextSearchPage, isInitialPage: false)
    }

    public func loadMoreSearchResultsIfNeeded(appearingSeasonID: UInt64) async {
        guard canLoadMoreSearchResults,
            let nextSearchPage,
            !automaticSearchPageAttempts.contains(nextSearchPage),
            let index = searchTitles.firstIndex(where: { $0.seasonID == appearingSeasonID }),
            index >= max(0, searchTitles.count - 3)
        else {
            return
        }

        automaticSearchPageAttempts.insert(nextSearchPage)
        await requestSearchPage(nextSearchPage, isInitialPage: false)
    }

    private func requestSearchPage(_ page: UInt32, isInitialPage: Bool) async {
        guard let endpoint = supportedEndpoint,
            !activeSearchKeyword.isEmpty,
            requestedSearchPages.count < Self.maximumSearchPages,
            !requestedSearchPages.contains(page),
            !inFlightSearchPages.contains(page),
            !isSearching,
            !isLoadingMoreSearch
        else {
            return
        }

        let requestSequence = searchRequestSequence
        let keyword = activeSearchKeyword
        let scope = activeSearchScope
        inFlightSearchPages.insert(page)
        if isInitialPage {
            isSearching = true
        } else {
            isLoadingMoreSearch = true
        }
        searchErrorMessage = nil
        defer {
            if requestSequence == searchRequestSequence {
                inFlightSearchPages.remove(page)
                isSearching = false
                isLoadingMoreSearch = false
            }
        }

        do {
            let result = try await clientFactory(endpoint).searchBilibiliPgc(
                keyword: keyword,
                scope: scope,
                page: page
            )
            guard isCurrentSearchRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }

            if isInitialPage {
                searchTitles = Self.uniqueTitles(result.titles)
                hasSubmittedSearch = true
            } else {
                searchTitles.append(
                    contentsOf: Self.uniqueTitles(result.titles, excluding: Set(searchTitles.map(\.seasonID))))
            }
            searchTotal = result.total
            requestedSearchPages.insert(page)
            nextSearchPage = validatedNextPage(
                result.nextPage,
                after: page,
                requestedPages: requestedSearchPages
            )
            if result.nextPage != nil, nextSearchPage == nil, requestedSearchPages.count < Self.maximumSearchPages {
                searchErrorMessage = "The cache server returned an invalid or repeated search page."
            }
        } catch {
            guard isCurrentSearchRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }
            searchErrorMessage = error.localizedDescription
        }
    }

    private func requestMoviePage(_ page: UInt32, isInitialPage: Bool) async {
        guard let endpoint = supportedEndpoint,
            requestedMoviePages.count < Self.maximumMoviePages,
            !requestedMoviePages.contains(page),
            !inFlightMoviePages.contains(page),
            !isLoadingMovies,
            !isLoadingMoreMovies
        else {
            return
        }

        let requestSequence = movieRequestSequence
        inFlightMoviePages.insert(page)
        if isInitialPage {
            isLoadingMovies = true
        } else {
            isLoadingMoreMovies = true
        }
        movieErrorMessage = nil
        defer {
            if requestSequence == movieRequestSequence {
                inFlightMoviePages.remove(page)
                isLoadingMovies = false
                isLoadingMoreMovies = false
            }
        }

        do {
            let result = try await clientFactory(endpoint).listBilibiliMovies(page: page, query: movieQuery)
            guard isCurrentMovieRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }

            if isInitialPage {
                movieTitles = Self.uniqueTitles(result.titles)
                hasLoadedFirstMoviePage = true
            } else {
                movieTitles.append(
                    contentsOf: Self.uniqueTitles(result.titles, excluding: Set(movieTitles.map(\.seasonID))))
            }
            requestedMoviePages.insert(page)
            nextMoviePage = validatedNextPage(
                result.nextPage,
                after: page,
                requestedPages: requestedMoviePages
            )
            if result.nextPage != nil, nextMoviePage == nil, requestedMoviePages.count < Self.maximumMoviePages {
                movieErrorMessage = "The cache server returned an invalid or repeated movie page."
            }
        } catch {
            guard isCurrentMovieRequest(requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }
            movieErrorMessage = error.localizedDescription
        }
    }

    private func requestCatalogPage(
        _ kind: BilibiliPgcIndexKind,
        page: UInt32,
        isInitialPage: Bool,
        remainingEmptyAdvances: Int = maxEmptyPageAutoAdvances
    ) async {
        let initialState = catalogState(for: kind)
        let requested = requestedCatalogPages[kind] ?? []
        let inFlight = inFlightCatalogPages[kind] ?? []
        guard let endpoint = supportedEndpoint,
            requested.count < Self.maximumCatalogPages,
            !requested.contains(page),
            !inFlight.contains(page),
            !initialState.isLoading,
            !initialState.isLoadingMore
        else {
            return
        }

        let requestSequence = catalogRequestSequences[kind, default: 0]
        let query = initialState.query
        inFlightCatalogPages[kind, default: []].insert(page)
        var loadingState = initialState
        if isInitialPage {
            loadingState.isLoading = true
        } else {
            loadingState.isLoadingMore = true
        }
        loadingState.errorMessage = nil
        catalogs[kind] = loadingState

        var nextEmptyAdvancePage: UInt32?
        defer {
            if catalogRequestSequences[kind, default: 0] == requestSequence {
                inFlightCatalogPages[kind, default: []].remove(page)
                var finished = catalogState(for: kind)
                finished.isLoading = false
                finished.isLoadingMore = false
                catalogs[kind] = finished
            }
        }

        do {
            let result = try await clientFactory(endpoint).listBilibiliPgcIndex(
                kind: kind,
                page: page,
                query: query
            )
            guard isCurrentCatalogRequest(kind, sequence: requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }

            var updated = catalogState(for: kind)
            if isInitialPage {
                updated.titles = Self.uniqueTitles(result.titles)
                updated.hasLoadedFirstPage = true
            } else {
                updated.titles.append(
                    contentsOf: Self.uniqueTitles(result.titles, excluding: Set(updated.titles.map(\.seasonID))))
            }
            requestedCatalogPages[kind, default: []].insert(page)
            let updatedRequested = requestedCatalogPages[kind] ?? []
            updated.requestedPageCount = updatedRequested.count
            updated.nextPage = validatedNextPage(
                result.nextPage,
                after: page,
                requestedPages: updatedRequested
            )
            if result.nextPage != nil, updated.nextPage == nil, updatedRequested.count < Self.maximumCatalogPages {
                updated.errorMessage = "The cache server returned an invalid or repeated catalog page."
            }
            catalogs[kind] = updated

            if updated.titles.isEmpty,
                updated.errorMessage == nil,
                let nextPage = updated.nextPage,
                remainingEmptyAdvances > 0
            {
                nextEmptyAdvancePage = nextPage
            }
        } catch {
            guard isCurrentCatalogRequest(kind, sequence: requestSequence, endpoint: endpoint), !Task.isCancelled else {
                return
            }
            var updated = catalogState(for: kind)
            updated.errorMessage = error.localizedDescription
            catalogs[kind] = updated
        }

        if let nextPage = nextEmptyAdvancePage,
            isCurrentCatalogRequest(kind, sequence: requestSequence, endpoint: endpoint)
        {
            inFlightCatalogPages[kind, default: []].remove(page)
            var cleared = catalogState(for: kind)
            cleared.isLoading = false
            cleared.isLoadingMore = false
            catalogs[kind] = cleared
            await requestCatalogPage(
                kind,
                page: nextPage,
                isInitialPage: false,
                remainingEmptyAdvances: remainingEmptyAdvances - 1
            )
        }
    }

    private func validatedNextPage(
        _ page: UInt32?,
        after requestedPage: UInt32,
        requestedPages: Set<UInt32>
    ) -> UInt32? {
        guard let page,
            page > requestedPage,
            !requestedPages.contains(page)
        else {
            return nil
        }
        return page
    }

    private func isCurrentAnimeRequest(_ sequence: Int, endpoint: CacheServerEndpoint) -> Bool {
        sequence == animeRequestSequence && supportedEndpoint == endpoint
    }

    private func isCurrentMovieRequest(_ sequence: Int, endpoint: CacheServerEndpoint) -> Bool {
        sequence == movieRequestSequence && supportedEndpoint == endpoint
    }

    private func isCurrentCatalogRequest(
        _ kind: BilibiliPgcIndexKind,
        sequence: Int,
        endpoint: CacheServerEndpoint
    ) -> Bool {
        catalogRequestSequences[kind, default: 0] == sequence && supportedEndpoint == endpoint
    }

    private func isCurrentSearchRequest(_ sequence: Int, endpoint: CacheServerEndpoint) -> Bool {
        sequence == searchRequestSequence && supportedEndpoint == endpoint
    }

    private static func uniqueTitles(
        _ titles: [BilibiliPgcTitle],
        excluding existingIDs: Set<UInt64> = []
    ) -> [BilibiliPgcTitle] {
        var seenIDs = existingIDs
        return titles.filter { seenIDs.insert($0.seasonID).inserted }
    }
}
