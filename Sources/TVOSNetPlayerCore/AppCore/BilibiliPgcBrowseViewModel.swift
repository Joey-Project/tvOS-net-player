import Combine
import Foundation
import TVOSNetPlayerCacheClient

@MainActor
public final class BilibiliPgcBrowseViewModel: ObservableObject {
    public static let maximumMoviePages = 100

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

    private let clientFactory: @Sendable (CacheServerEndpoint) -> any CacheControlClient
    private var supportedEndpoint: CacheServerEndpoint?
    private var animeRequestSequence = 0
    private var movieRequestSequence = 0
    private var nextMoviePage: UInt32?
    private var requestedMoviePages: Set<UInt32> = []
    private var inFlightMoviePages: Set<UInt32> = []
    private var automaticMoviePageAttempts: Set<UInt32> = []
    private var movieOptionsRequestSequence = 0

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
            nextMoviePage = validatedNextMoviePage(result.nextPage, after: page)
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

    private func validatedNextMoviePage(_ page: UInt32?, after requestedPage: UInt32) -> UInt32? {
        guard let page,
            page > requestedPage,
            !requestedMoviePages.contains(page)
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

    private static func uniqueTitles(
        _ titles: [BilibiliPgcTitle],
        excluding existingIDs: Set<UInt64> = []
    ) -> [BilibiliPgcTitle] {
        var seenIDs = existingIDs
        return titles.filter { seenIDs.insert($0.seasonID).inserted }
    }
}
