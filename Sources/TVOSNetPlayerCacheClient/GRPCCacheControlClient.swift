import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import SwiftProtobuf

public final class GRPCCacheControlClient: CacheControlClient {
    private let endpoint: CacheServerEndpoint
    private let rpcTimeout: Duration
    private let maxLibraryPages: Int
    private let maxLibraryItems: Int
    private let allowPartialLibraryResults: Bool

    public init(
        endpoint: CacheServerEndpoint,
        rpcTimeout: Duration = .seconds(10),
        maxLibraryPages: Int = 100,
        maxLibraryItems: Int = 5_000,
        allowPartialLibraryResults: Bool = false
    ) {
        self.endpoint = endpoint
        self.rpcTimeout = rpcTimeout
        self.maxLibraryPages = max(1, maxLibraryPages)
        self.maxLibraryItems = max(1, maxLibraryItems)
        self.allowPartialLibraryResults = allowPartialLibraryResults
    }

    public func getServerInfo() async throws -> CacheServerSummary {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
            let response = try await service.getServerInfo(
                TvosNetPlayer_V1_GetServerInfoRequest(),
                options: callOptions
            )
            return CacheServerSummary(response)
        }
    }

    public func getResolverSettings() async throws -> ResolverSettingsSnapshot {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                let response = try await service.getResolverSettings(
                    TvosNetPlayer_V1_GetResolverSettingsRequest(),
                    options: callOptions
                )
                return ResolverSettingsSnapshot(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.resolverSettings
        }
    }

    public func updateResolverSettings(
        _ settings: UpdateResolverSettingsRequest
    ) async throws -> ResolverSettingsSnapshot {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_UpdateResolverSettingsRequest()
                request.disabledBuiltinHostIds = settings.disabledBuiltinHostIDs
                request.custom = settings.custom.map(TvosNetPlayer_V1_ResolverCustomEndpoint.init)
                request.expectedRevision = settings.expectedRevision
                let response = try await service.updateResolverSettings(request, options: callOptions)
                return ResolverSettingsSnapshot(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.resolverSettings
        } catch let error as RPCError where error.code == .aborted || error.code == .failedPrecondition {
            throw CacheControlClientRevisionConflict()
        }
    }

    public func getMediaDirectorySettings() async throws -> MediaDirectorySettingsSnapshot {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                let response = try await service.getMediaDirectorySettings(
                    TvosNetPlayer_V1_GetMediaDirectorySettingsRequest(),
                    options: callOptions
                )
                return MediaDirectorySettingsSnapshot(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.mediaDirectorySettings
        }
    }

    public func updateMediaDirectorySettings(
        _ settings: UpdateMediaDirectorySettingsRequest
    ) async throws -> MediaDirectorySettingsSnapshot {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_UpdateMediaDirectorySettingsRequest()
                request.expectedRevision = settings.expectedRevision
                request.directories = settings.directories
                let response = try await service.updateMediaDirectorySettings(request, options: callOptions)
                return MediaDirectorySettingsSnapshot(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.mediaDirectorySettings
        } catch let error as RPCError where error.code == .aborted {
            throw CacheControlClientRevisionConflict()
        } catch let error as RPCError where error.code == .resourceExhausted {
            throw CacheControlClientBusy(message: error.message)
        } catch let error as RPCError {
            let trimmed = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                throw CacheControlClientServerError(message: trimmed)
            }
            throw error
        }
    }

    public func listMediaDirectoryChildren(
        path: String,
        afterName: String? = nil,
        pageSize: Int = 100
    ) async throws -> MediaDirectoryChildrenPage {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ListMediaDirectoryChildrenRequest()
                request.path = path
                request.afterName = afterName ?? ""
                request.pageSize = UInt32(max(1, min(200, pageSize)))
                let response = try await service.listMediaDirectoryChildren(request, options: callOptions)
                return MediaDirectoryChildrenPage(
                    directories: response.directories.map {
                        MediaDirectoryChild(name: $0.name, path: $0.path)
                    },
                    nextAfterName: response.nextAfterName.isEmpty ? nil : response.nextAfterName
                )
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.mediaDirectoryFolderBrowsing
        } catch let error as RPCError where error.code == .resourceExhausted {
            throw CacheControlClientBusy(message: error.message)
        } catch let error as RPCError {
            let trimmed = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                throw CacheControlClientServerError(message: trimmed)
            }
            throw error
        }
    }

    public func listLocalMediaEntries(
        rootID: String,
        relativeDirectory: String,
        afterName: String? = nil,
        pageSize: Int = 50
    ) async throws -> LocalMediaEntriesPage {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_LibraryService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ListLocalMediaEntriesRequest()
                request.rootID = rootID
                request.relativeDirectory = relativeDirectory
                request.afterName = afterName ?? ""
                request.pageSize = UInt32(max(1, min(200, pageSize)))
                let response = try await service.listLocalMediaEntries(request, options: callOptions)
                return LocalMediaEntriesPage(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.localMediaBrowsing
        } catch let error as RPCError where error.code == .resourceExhausted {
            throw CacheControlClientBusy(message: error.message)
        } catch let error as RPCError {
            let trimmed = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                throw CacheControlClientServerError(message: trimmed)
            }
            throw error
        }
    }

    public func checkHealth() async throws -> CacheHealthStatus {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                let response = try await service.checkHealth(
                    TvosNetPlayer_V1_CheckHealthRequest(),
                    options: callOptions
                )
                return CacheHealthStatus(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.healthCheck
        }
    }

    public func getBilibiliCredentialStatus() async throws -> BilibiliCredentialStatus {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                let response = try await service.getBilibiliCredentialStatus(
                    TvosNetPlayer_V1_GetBilibiliCredentialStatusRequest(),
                    options: callOptions
                )
                return BilibiliCredentialStatus(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliCredentialStatus
        }
    }

    public func listBilibiliCredentialProfiles() async throws -> BilibiliCredentialProfilesSummary {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                let response = try await service.listBilibiliCredentialProfiles(
                    TvosNetPlayer_V1_ListBilibiliCredentialProfilesRequest(),
                    options: callOptions
                )
                return BilibiliCredentialProfilesSummary(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliCredentialProfiles
        }
    }

    public func startBilibiliLoginSession(
        profileID: String,
        method: BilibiliLoginMethod = .webQR
    ) async throws -> BilibiliLoginSession {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_StartBilibiliLoginSessionRequest()
                request.profileID = profileID
                request.method = TvosNetPlayer_V1_BilibiliLoginMethod(method)
                let response = try await service.startBilibiliLoginSession(
                    request,
                    options: loginStartCallOptions
                )
                return BilibiliLoginSession(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliLoginSessions
        }
    }

    public func getBilibiliLoginSession(id: String) async throws -> BilibiliLoginSession {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_ServerService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_GetBilibiliLoginSessionRequest()
                request.sessionID = id
                let response = try await service.getBilibiliLoginSession(request, options: callOptions)
                return BilibiliLoginSession(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliLoginSessions
        }
    }

    public func listCacheRoots() async throws -> [CacheRoot] {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
            let response = try await service.listCacheRoots(
                TvosNetPlayer_V1_ListCacheRootsRequest(),
                options: callOptions
            )
            return response.roots.map(CacheRoot.init)
        }
    }

    public func getBilibiliAnimeTimetable() async throws -> [BilibiliAnimeTimetableDay] {
        try Task.checkCancellation()
        do {
            let days = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let response = try await service.getBilibiliAnimeTimetable(
                    TvosNetPlayer_V1_GetBilibiliAnimeTimetableRequest(),
                    options: callOptions
                )
                return response.days.map(BilibiliAnimeTimetableDay.init)
            }
            try Task.checkCancellation()
            return days
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.bilibiliPgcBrowse
            }
            throw error
        }
    }

    public func listBilibiliMovies(page: UInt32) async throws -> BilibiliMoviePage {
        try await listBilibiliMovies(page: page, query: BilibiliMovieQuery())
    }

    public func listBilibiliMovies(page: UInt32, query: BilibiliMovieQuery) async throws -> BilibiliMoviePage {
        try Task.checkCancellation()
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ListBilibiliMoviesRequest()
                request.page = page
                request.area = query.area
                request.genre = query.genre
                request.releaseDate = query.releaseDate
                switch query.order {
                case .popular: request.order = .popular
                case .recentlyUpdated: request.order = .recentlyUpdated
                case .score: request.order = .score
                case .releaseDate: request.order = .releaseDate
                }
                return try await service.listBilibiliMovies(request, options: callOptions)
            }
            try Task.checkCancellation()
            return BilibiliMoviePage(result)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError {
                switch rpcError.code {
                case .unimplemented: throw CacheControlClientUnsupportedOperation.bilibiliPgcBrowse
                case .dataLoss: throw BilibiliMovieCatalogError.invalidPage
                case .unavailable, .deadlineExceeded: throw BilibiliMovieCatalogError.unavailable
                default: break
                }
            }
            throw error
        }
    }

    public func getBilibiliMovieFilters() async throws -> BilibiliMovieFilters {
        try Task.checkCancellation()
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                try await TvosNetPlayer_V1_TaskService.Client(wrapping: client).getBilibiliMovieFilters(
                    TvosNetPlayer_V1_GetBilibiliMovieFiltersRequest(),
                    options: callOptions
                )
            }
            try Task.checkCancellation()
            return BilibiliMovieFilters(
                areas: result.areas.map { .init(value: $0.value, label: $0.label) },
                genres: result.genres.map { .init(value: $0.value, label: $0.label) },
                releaseDates: result.releaseDates.map { .init(value: $0.value, label: $0.label) }
            )
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.bilibiliPgcBrowse
            }
            throw error
        }
    }

    public func listBilibiliPgcIndex(
        kind: BilibiliPgcIndexKind,
        page: UInt32,
        query: BilibiliPgcIndexQuery
    ) async throws -> BilibiliPgcIndexPage {
        try Task.checkCancellation()
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ListBilibiliPgcIndexRequest()
                request.kind = TvosNetPlayer_V1_BilibiliPgcIndexKind(kind)
                request.page = page
                request.order = TvosNetPlayer_V1_BilibiliPgcIndexOrder(query.order)
                request.filters = query.filters.keys.sorted().compactMap { field in
                    guard let value = query.filters[field], !value.isEmpty else { return nil }
                    var selection = TvosNetPlayer_V1_BilibiliPgcFilterSelection()
                    selection.field = field
                    selection.value = value
                    return selection
                }
                return try await service.listBilibiliPgcIndex(request, options: callOptions)
            }
            try Task.checkCancellation()
            return BilibiliPgcIndexPage(result)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError {
                switch rpcError.code {
                case .unimplemented: throw CacheControlClientUnsupportedOperation.bilibiliPgcCatalog
                case .invalidArgument: throw BilibiliPgcCatalogError.invalidFilter
                case .dataLoss: throw BilibiliPgcCatalogError.invalidPage
                case .unavailable, .deadlineExceeded: throw BilibiliPgcCatalogError.unavailable
                default: break
                }
            }
            throw error
        }
    }

    public func getBilibiliPgcIndexFilters(kind: BilibiliPgcIndexKind) async throws -> BilibiliPgcIndexFilters {
        try Task.checkCancellation()
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                var request = TvosNetPlayer_V1_GetBilibiliPgcIndexFiltersRequest()
                request.kind = TvosNetPlayer_V1_BilibiliPgcIndexKind(kind)
                return try await TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                    .getBilibiliPgcIndexFilters(request, options: callOptions)
            }
            try Task.checkCancellation()
            return BilibiliPgcIndexFilters(result)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError {
                switch rpcError.code {
                case .unimplemented: throw CacheControlClientUnsupportedOperation.bilibiliPgcCatalog
                case .unavailable, .deadlineExceeded: throw BilibiliPgcCatalogError.unavailable
                default: break
                }
            }
            throw error
        }
    }

    public func searchBilibiliPgc(
        keyword: String,
        scope: BilibiliPgcSearchScope,
        page: UInt32
    ) async throws -> BilibiliPgcSearchPage {
        try Task.checkCancellation()
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                var request = TvosNetPlayer_V1_SearchBilibiliPgcRequest()
                request.keyword = keyword
                request.scope = TvosNetPlayer_V1_BilibiliPgcSearchScope(scope)
                request.page = page
                return try await TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                    .searchBilibiliPgc(request, options: callOptions)
            }
            try Task.checkCancellation()
            return BilibiliPgcSearchPage(result)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let rpcError = error as? RPCError {
                switch rpcError.code {
                case .unimplemented: throw CacheControlClientUnsupportedOperation.bilibiliPgcSearch
                case .invalidArgument: throw BilibiliPgcCatalogError.invalidSearchQuery
                case .dataLoss: throw BilibiliPgcCatalogError.invalidPage
                case .unavailable, .deadlineExceeded: throw BilibiliPgcCatalogError.unavailable
                default: break
                }
            }
            throw error
        }
    }

    public func getHLSCacheStatus() async throws -> HLSCacheStatus {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
            let response = try await service.getHlsCacheStatus(
                TvosNetPlayer_V1_GetHlsCacheStatusRequest(),
                options: callOptions
            )
            return HLSCacheStatus(response)
        }
    }

    public func getHLSPlaybackReadiness(
        _ readinessRequest: HLSPlaybackReadinessRequest
    ) async throws -> HLSPlaybackReadiness {
        try Task.checkCancellation()
        try readinessRequest.validate()
        do {
            let readiness = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_GetHlsPlaybackReadinessRequest()
                request.sessionID = readinessRequest.sessionID
                request.variantID = readinessRequest.variantID
                request.windowStartSeconds = readinessRequest.windowStartSeconds
                request.windowDurationSeconds = readinessRequest.windowDurationSeconds
                let response = try await service.getHlsPlaybackReadiness(request, options: callOptions)
                return try HLSPlaybackReadiness(response, matching: readinessRequest)
            }
            try Task.checkCancellation()
            return readiness
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.hlsPlaybackReadiness
            }
            if let validationError = error as? HLSPlaybackReadinessValidationError {
                throw validationError
            }
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func getHLSRenditionCatalog(
        _ catalogRequest: HLSRenditionCatalogRequest
    ) async throws -> HLSRenditionCatalog {
        try Task.checkCancellation()
        try catalogRequest.validate()
        do {
            let catalog = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_GetHlsRenditionCatalogRequest()
                request.sessionID = catalogRequest.sessionID
                let response = try await service.getHlsRenditionCatalog(request, options: callOptions)
                return try HLSRenditionCatalog(response, matching: catalogRequest)
            }
            try Task.checkCancellation()
            return catalog
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.hlsRenditionCatalog
            }
            if let validationError = error as? HLSRenditionCatalogValidationError {
                throw validationError
            }
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func openHLSPlaybackContext(
        _ request: HLSPlaybackContextOpenRequest
    ) async throws -> HLSPlaybackContextTicket {
        try Task.checkCancellation()
        try request.validate()
        do {
            let ticket = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                let response = try await service.openHlsPlaybackContext(
                    TvosNetPlayer_V1_OpenHlsPlaybackContextRequest(request),
                    options: callOptions
                )
                let ticket = HLSPlaybackContextTicket(response)
                try ticket.validate(matching: request)
                return ticket
            }
            try Task.checkCancellation()
            return ticket
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.hlsPlaybackContext
            }
            if let validationError = error as? HLSPlaybackContextValidationError {
                throw validationError
            }
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func updateHLSPlaybackContext(
        _ request: HLSPlaybackContextUpdateRequest
    ) async throws -> HLSPlaybackContextTicket {
        try Task.checkCancellation()
        try request.validate()
        do {
            let ticket = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                let response = try await service.updateHlsPlaybackContext(
                    TvosNetPlayer_V1_UpdateHlsPlaybackContextRequest(request),
                    options: callOptions
                )
                let ticket = HLSPlaybackContextTicket(response)
                try ticket.validate(matching: request)
                return ticket
            }
            try Task.checkCancellation()
            return ticket
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.hlsPlaybackContext
            }
            if let validationError = error as? HLSPlaybackContextValidationError {
                throw validationError
            }
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func closeHLSPlaybackContext(
        _ request: HLSPlaybackContextCloseRequest
    ) async throws -> HLSPlaybackContextCloseResponse {
        try Task.checkCancellation()
        try request.validate()
        do {
            let response = try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                let response = try await service.closeHlsPlaybackContext(
                    TvosNetPlayer_V1_CloseHlsPlaybackContextRequest(request),
                    options: playbackContextCloseCallOptions
                )
                return HLSPlaybackContextCloseResponse(response)
            }
            try Task.checkCancellation()
            return response
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if let rpcError = error as? RPCError, rpcError.code == .unimplemented {
                throw CacheControlClientUnsupportedOperation.hlsPlaybackContext
            }
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func reportPlaybackProgress(_ report: PlaybackProgressReport) async throws -> PlaybackProgressReportResult {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ReportPlaybackProgressRequest()
                request.playbackUri = report.playbackURI
                request.libraryItemID = report.libraryItemID
                request.variantID = report.variantID
                request.positionSeconds = report.positionSeconds
                request.durationSeconds = report.durationSeconds ?? 0
                request.intent = TvosNetPlayer_V1_PlaybackProgressIntent(report.intent)
                let response = try await service.reportPlaybackProgress(request, options: callOptions)
                return PlaybackProgressReportResult(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.playbackProgressReporting
        }
    }

    public func listLibraryItemsPage(
        pageToken: String = "",
        pageSize: Int = 50,
        searchText: String? = nil
    ) async throws -> CacheLibraryItemsPage {
        try await listLibraryItemsPage(
            pageToken: pageToken,
            pageSize: pageSize,
            searchText: searchText,
            excludeReadOnly: false
        )
    }

    public func listLibraryItemsPage(
        pageToken: String,
        pageSize: Int,
        searchText: String?,
        excludeReadOnly: Bool
    ) async throws -> CacheLibraryItemsPage {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_LibraryService.Client(wrapping: client)
            let request = Self.listLibraryItemsRequest(
                pageToken: pageToken,
                pageSize: pageSize,
                searchText: searchText,
                excludeReadOnly: excludeReadOnly
            )
            let response = try await service.listLibraryItems(request, options: callOptions)
            return CacheLibraryItemsPage(response)
        }
    }

    public func listLibraryItems(pageSize: Int = 50, searchText: String? = nil) async throws -> [CacheLibraryItem] {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_LibraryService.Client(wrapping: client)
            return try await collectCacheLibraryItems(
                maxPages: maxLibraryPages,
                maxItems: maxLibraryItems,
                allowPartialResults: allowPartialLibraryResults
            ) { pageToken in
                let request = Self.listLibraryItemsRequest(
                    pageToken: pageToken,
                    pageSize: pageSize,
                    searchText: searchText
                )
                let response = try await service.listLibraryItems(request, options: callOptions)
                return CacheLibraryItemsPage(response)
            }
        }
    }

    public func getPlaybackSource(itemID: String, variantID: String) async throws -> CachePlaybackSource {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_LibraryService.Client(wrapping: client)
            var request = TvosNetPlayer_V1_GetPlaybackSourceRequest()
            request.itemID = itemID
            request.variantID = variantID
            let response = try await service.getPlaybackSource(request, options: callOptions)
            return CachePlaybackSource(response)
        }
    }

    public func deleteLibraryItem(id: String) async throws -> Bool {
        try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_CacheService.Client(wrapping: client)
            var request = TvosNetPlayer_V1_DeleteLibraryItemRequest()
            request.id = id
            let response = try await service.deleteLibraryItem(request, options: callOptions)
            return response.deleted
        }
    }

    public func resolveBilibiliInput(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions = BilibiliPlaybackTaskOptions()
    ) async throws -> BilibiliResolveResult {
        if let requiredCapability = Self.requiredCapabilityForBilibiliPlaybackPolicy(options: options) {
            let serverInfo = try await getServerInfo()
            guard serverInfo.capabilities.contains(requiredCapability) else {
                throw Self.unsupportedFeature(forMissingCapability: requiredCapability)
            }
        }

        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_ResolveBilibiliInputRequest()
                request.urlOrID = urlOrID
                request.options = TvosNetPlayer_V1_BilibiliPlaybackOptions(options)
                let response = try await service.resolveBilibiliInput(request, options: callOptions)
                return BilibiliResolveResult(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliResolve
        }
    }

    public func startBilibiliResolution(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions = BilibiliPlaybackTaskOptions(),
        pageSize: Int = 50
    ) async throws -> BilibiliResolutionPage {
        try await startBilibiliResolution(
            urlOrID: urlOrID,
            options: options,
            context: .default,
            pageSize: pageSize
        )
    }

    public func startBilibiliResolution(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions,
        context: BilibiliRequestContext,
        pageSize: Int
    ) async throws -> BilibiliResolutionPage {
        let request = try Self.startBilibiliResolutionRequest(
            urlOrID: urlOrID,
            options: options,
            context: context,
            pageSize: pageSize
        )
        let requiredCapabilities = Self.requiredCapabilitiesForBilibiliResolution(
            options: options,
            context: context
        )
        if !requiredCapabilities.isEmpty {
            let serverInfo = try await getServerInfo()
            for requiredCapability in requiredCapabilities {
                guard serverInfo.capabilities.contains(requiredCapability) else {
                    throw Self.unsupportedFeature(forMissingCapability: requiredCapability)
                }
            }
        }

        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let response = try await service.startBilibiliResolution(
                    request,
                    options: resolutionStartCallOptions
                )
                return BilibiliResolutionPage(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliResolutionV2
        }
    }

    public func listBilibiliResolutionCandidates(
        sessionID: String,
        pageToken: String = "",
        pageSize: Int = 50
    ) async throws -> BilibiliResolutionPage {
        let request = try Self.listBilibiliResolutionCandidatesRequest(
            sessionID: sessionID,
            pageToken: pageToken,
            pageSize: pageSize
        )

        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let response = try await service.listBilibiliResolutionCandidates(request, options: callOptions)
                return BilibiliResolutionPage(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliResolutionV2
        }
    }

    public func createBilibiliPlaybackTask(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions = BilibiliPlaybackTaskOptions()
    ) async throws -> CacheTask {
        try await createBilibiliPlaybackTask(
            urlOrID: urlOrID,
            selectionID: nil,
            options: options
        )
    }

    public func createBilibiliPlaybackTask(
        urlOrID: String,
        selectionID: String? = nil,
        options: BilibiliPlaybackTaskOptions = BilibiliPlaybackTaskOptions()
    ) async throws -> CacheTask {
        let normalizedSelectionID = selectionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try await createBilibiliPlaybackTask(
            urlOrID: urlOrID,
            selectionID: normalizedSelectionID,
            selection: nil,
            options: options
        )
    }

    public func createBilibiliPlaybackTask(
        urlOrID: String,
        selection: BilibiliTaskSelection?,
        options: BilibiliPlaybackTaskOptions = BilibiliPlaybackTaskOptions()
    ) async throws -> CacheTask {
        try await createBilibiliPlaybackTask(
            urlOrID: urlOrID,
            selectionID: nil,
            selection: selection,
            options: options
        )
    }

    private func createBilibiliPlaybackTask(
        urlOrID: String,
        selectionID: String?,
        selection: BilibiliTaskSelection?,
        options: BilibiliPlaybackTaskOptions
    ) async throws -> CacheTask {
        let normalizedSelectionID = selectionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requiredCapabilities = Self.requiredCapabilitiesForBilibiliPlaybackTask(
            selectionID: normalizedSelectionID,
            selection: selection,
            options: options
        )
        if !requiredCapabilities.isEmpty {
            let serverInfo = try await getServerInfo()
            for requiredCapability in requiredCapabilities {
                guard serverInfo.capabilities.contains(requiredCapability) else {
                    throw Self.unsupportedFeature(forMissingCapability: requiredCapability)
                }
            }
        }

        return try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
            var request = TvosNetPlayer_V1_CreateBilibiliPlaybackTaskRequest()
            request.urlOrID = urlOrID
            request.options = TvosNetPlayer_V1_BilibiliPlaybackOptions(options)
            request.selectionID = normalizedSelectionID
            if let selection {
                request.selection = TvosNetPlayer_V1_BilibiliTaskSelection(selection)
            }
            let response = try await service.createBilibiliPlaybackTask(request, options: callOptions)
            return CacheTask(response)
        }
    }

    public func createBilibiliPlaybackTaskV2(
        sessionID: String,
        selection: BilibiliResolutionSelection
    ) async throws -> CacheTask {
        let request = try Self.createBilibiliPlaybackTaskV2Request(
            sessionID: sessionID,
            selection: selection
        )

        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let response = try await service.createBilibiliPlaybackTaskV2(request, options: callOptions)
                return CacheTask(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedFeature.bilibiliResolutionV2
        }
    }

    public func createBilibiliTaskV2(
        sessionID: String,
        selection: BilibiliResolutionSelection,
        execution: BilibiliTaskExecution
    ) async throws -> CacheTask {
        let request = try Self.createBilibiliTaskV2Request(
            sessionID: sessionID,
            selection: selection,
            execution: execution
        )
        let serverInfo = try await getServerInfo()
        guard serverInfo.supportsBilibiliExecutionV2 else {
            throw CacheControlClientUnsupportedOperation.bilibiliExecutionV2
        }

        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let response = try await service.createBilibiliTaskV2(request, options: callOptions)
                return CacheTask(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.bilibiliExecutionV2
        }
    }

    public func createBilibiliTask(
        urlOrID: String,
        options: BilibiliDownloadTaskOptions = BilibiliDownloadTaskOptions()
    ) async throws -> CacheTask {
        let request = try Self.createBilibiliTaskRequest(urlOrID: urlOrID, options: options)
        if let requiredCapability = Self.requiredCapabilityForLegacyBilibiliDownloadMode(
            options.downloadMode
        ) {
            let serverInfo = try await getServerInfo()
            guard serverInfo.capabilities.contains(requiredCapability) else {
                throw Self.unsupportedFeature(forMissingCapability: requiredCapability)
            }
        }

        return try await withGRPCClient(
            transport: .http2NIOTS(
                target: endpoint.grpcTarget,
                transportSecurity: endpoint.grpcTransportSecurity
            )
        ) { client in
            let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
            let response = try await service.createBilibiliTask(request, options: callOptions)
            return CacheTask(response)
        }
    }

    static func createBilibiliTaskRequest(
        urlOrID: String,
        options: BilibiliDownloadTaskOptions
    ) throws -> TvosNetPlayer_V1_CreateBilibiliTaskRequest {
        try validateLegacyBilibiliDownloadMode(options.downloadMode)

        var request = TvosNetPlayer_V1_CreateBilibiliTaskRequest()
        request.urlOrID = urlOrID
        request.options = TvosNetPlayer_V1_BilibiliDownloadOptions(options)
        return request
    }

    private static func validateLegacyBilibiliDownloadMode(_ mode: BilibiliDownloadMode) throws {
        switch mode {
        case .unspecified, .all, .videoOnly, .audioOnly:
            return
        case .subtitleOnly, .danmakuOnly, .coverOnly:
            throw CacheControlClientUnsupportedOperation.bilibiliExecutionV2
        case .unknown:
            throw CacheControlClientRequestValidationError.invalidBilibiliDownloadMode
        }
    }

    static func requiredCapabilityForLegacyBilibiliDownloadMode(
        _ mode: BilibiliDownloadMode
    ) -> String? {
        switch mode {
        case .videoOnly, .audioOnly:
            return CacheServerCapability.bilibiliExecutionV2
        case .unspecified, .all, .subtitleOnly, .danmakuOnly, .coverOnly, .unknown:
            return nil
        }
    }

    static func requiredCapabilityForBilibiliPlaybackTask(
        selectionID: String,
        selection: BilibiliTaskSelection?
    ) -> String? {
        if selection != nil {
            return CacheServerCapability.bilibiliTaskSelection
        }
        let normalizedSelectionID = selectionID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedSelectionID.isEmpty {
            return CacheServerCapability.bilibiliResolve
        }
        return nil
    }

    static func requiredCapabilitiesForBilibiliPlaybackTask(
        selectionID: String,
        selection: BilibiliTaskSelection?,
        options: BilibiliPlaybackTaskOptions
    ) -> [String] {
        var capabilities: [String] = []
        if let selectionCapability = requiredCapabilityForBilibiliPlaybackTask(
            selectionID: selectionID,
            selection: selection
        ) {
            capabilities.append(selectionCapability)
        }
        if let policyCapability = requiredCapabilityForBilibiliPlaybackPolicy(options: options) {
            capabilities.append(policyCapability)
        }
        return capabilities
    }

    static func requiredCapabilityForBilibiliPlaybackPolicy(
        options: BilibiliPlaybackTaskOptions
    ) -> String? {
        options.playbackPolicy.isDefault ? nil : CacheServerCapability.bilibiliPlaybackPolicy
    }

    static func requiredCapabilitiesForBilibiliResolution(
        options: BilibiliPlaybackTaskOptions,
        context: BilibiliRequestContext
    ) -> [String] {
        var capabilities: [String] = []
        if let policyCapability = requiredCapabilityForBilibiliPlaybackPolicy(options: options) {
            capabilities.append(policyCapability)
        }
        if !context.isDefault {
            capabilities.append(CacheServerCapability.bilibiliExecutionV2)
        }
        return capabilities
    }

    private static func unsupportedFeature(forMissingCapability capability: String)
        -> any Error
    {
        if capability == CacheServerCapability.bilibiliTaskSelection {
            return CacheControlClientUnsupportedFeature.bilibiliTaskSelection
        }
        if capability == CacheServerCapability.bilibiliResolutionV2 {
            return CacheControlClientUnsupportedFeature.bilibiliResolutionV2
        }
        if capability == CacheServerCapability.bilibiliPlaybackPolicy {
            return CacheControlClientUnsupportedFeature.bilibiliPlaybackPolicy
        }
        if capability == CacheServerCapability.bilibiliExecutionV2 {
            return CacheControlClientUnsupportedOperation.bilibiliExecutionV2
        }
        return CacheControlClientUnsupportedFeature.bilibiliResolve
    }

    public func getTask(id: String) async throws -> CacheTask {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_GetTaskRequest()
                request.id = id
                let response = try await service.getTask(request, options: callOptions)
                return CacheTask(response)
            }
        } catch {
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func listTaskResults(
        taskID: String,
        pageToken: String = "",
        pageSize: Int = 50
    ) async throws -> CacheTaskResultsPage {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                let request = Self.listTaskResultsRequest(
                    taskID: taskID,
                    pageToken: pageToken,
                    pageSize: pageSize
                )
                let response = try await service.listTaskResults(request, options: callOptions)
                return CacheTaskResultsPage(response)
            }
        } catch let error as RPCError where error.code == .unimplemented {
            throw CacheControlClientUnsupportedOperation.taskOutputV2
        }
    }

    public func cancelTask(id: String) async throws -> CacheTask {
        do {
            return try await withGRPCClient(
                transport: .http2NIOTS(
                    target: endpoint.grpcTarget,
                    transportSecurity: endpoint.grpcTransportSecurity
                )
            ) { client in
                let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                var request = TvosNetPlayer_V1_CancelTaskRequest()
                request.id = id
                let response = try await service.cancelTask(request, options: callOptions)
                return CacheTask(response)
            }
        } catch {
            throw CacheTaskControlError.mapTransportError(error, callerIsCancelled: Task.isCancelled)
        }
    }

    public func watchTasks(ids: [String] = []) async -> AsyncThrowingStream<CacheTask, Error> {
        AsyncThrowingStream { continuation in
            let streamTask = Task {
                do {
                    try await withGRPCClient(
                        transport: .http2NIOTS(
                            target: endpoint.grpcTarget,
                            transportSecurity: endpoint.grpcTransportSecurity
                        )
                    ) { client in
                        let service = TvosNetPlayer_V1_TaskService.Client(wrapping: client)
                        var request = TvosNetPlayer_V1_WatchTasksRequest()
                        request.ids = ids
                        try await service.watchTasks(request, options: streamCallOptions) { response in
                            for try await event in response.messages where event.hasTask {
                                continuation.yield(CacheTask(event.task))
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(
                        throwing: CacheTaskControlError.mapTransportError(
                            error,
                            callerIsCancelled: Task.isCancelled
                        )
                    )
                }
            }

            continuation.onTermination = { _ in
                streamTask.cancel()
            }
        }
    }

    private var callOptions: CallOptions {
        var options = CallOptions.defaults
        options.timeout = rpcTimeout
        return options
    }

    private var playbackContextCloseCallOptions: CallOptions {
        var options = CallOptions.defaults
        options.timeout = min(rpcTimeout, .seconds(1))
        return options
    }

    var loginStartCallOptions: CallOptions {
        var options = callOptions
        options.timeout = max(rpcTimeout, .seconds(90))
        return options
    }

    var resolutionStartCallOptions: CallOptions {
        var options = callOptions
        options.timeout = max(rpcTimeout, .seconds(120))
        return options
    }

    private var streamCallOptions: CallOptions {
        CallOptions.defaults
    }

    static func startBilibiliResolutionRequest(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions,
        pageSize: Int
    ) throws -> TvosNetPlayer_V1_StartBilibiliResolutionRequest {
        try startBilibiliResolutionRequest(
            urlOrID: urlOrID,
            options: options,
            context: .default,
            pageSize: pageSize
        )
    }

    static func startBilibiliResolutionRequest(
        urlOrID: String,
        options: BilibiliPlaybackTaskOptions,
        context: BilibiliRequestContext,
        pageSize: Int
    ) throws -> TvosNetPlayer_V1_StartBilibiliResolutionRequest {
        let normalizedURLOrID = urlOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedURLOrID.isEmpty else {
            throw CacheControlClientInvalidRequest.bilibiliResolutionInputRequired
        }

        var request = TvosNetPlayer_V1_StartBilibiliResolutionRequest()
        request.urlOrID = normalizedURLOrID
        request.options = TvosNetPlayer_V1_BilibiliPlaybackOptions(options)
        request.page = bilibiliResolutionPageRequest(pageToken: "", pageSize: pageSize)
        if !context.isDefault {
            request.context = TvosNetPlayer_V1_BilibiliRequestContext(context)
        }
        return request
    }

    static func listBilibiliResolutionCandidatesRequest(
        sessionID: String,
        pageToken: String,
        pageSize: Int
    ) throws -> TvosNetPlayer_V1_ListBilibiliResolutionCandidatesRequest {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CacheControlClientInvalidRequest.bilibiliResolutionSessionIDRequired
        }

        var request = TvosNetPlayer_V1_ListBilibiliResolutionCandidatesRequest()
        request.sessionID = sessionID
        request.page = bilibiliResolutionPageRequest(pageToken: pageToken, pageSize: pageSize)
        return request
    }

    static func createBilibiliPlaybackTaskV2Request(
        sessionID: String,
        selection: BilibiliResolutionSelection
    ) throws -> TvosNetPlayer_V1_CreateBilibiliPlaybackTaskV2Request {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CacheControlClientInvalidRequest.bilibiliResolutionSessionIDRequired
        }

        var request = TvosNetPlayer_V1_CreateBilibiliPlaybackTaskV2Request()
        request.sessionID = sessionID
        request.selection = try TvosNetPlayer_V1_BilibiliResolutionSelection(selection)
        return request
    }

    static func createBilibiliTaskV2Request(
        sessionID: String,
        selection: BilibiliResolutionSelection,
        execution: BilibiliTaskExecution
    ) throws -> TvosNetPlayer_V1_CreateBilibiliTaskV2Request {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CacheControlClientInvalidRequest.bilibiliResolutionSessionIDRequired
        }

        var request = TvosNetPlayer_V1_CreateBilibiliTaskV2Request()
        request.sessionID = sessionID
        request.selection = try TvosNetPlayer_V1_BilibiliResolutionSelection(selection)
        switch execution {
        case .playback(let spec):
            request.playback = TvosNetPlayer_V1_BilibiliPlaybackSpec(spec)
        case .download(let spec):
            request.download = TvosNetPlayer_V1_BilibiliDownloadSpec(spec)
        }
        return request
    }

    static func listTaskResultsRequest(
        taskID: String,
        pageToken: String,
        pageSize: Int
    ) -> TvosNetPlayer_V1_ListTaskResultsRequest {
        var request = TvosNetPlayer_V1_ListTaskResultsRequest()
        request.taskID = taskID
        request.page = bilibiliResolutionPageRequest(pageToken: pageToken, pageSize: pageSize)
        return request
    }

    private static func bilibiliResolutionPageRequest(
        pageToken: String,
        pageSize: Int
    ) -> TvosNetPlayer_V1_PageRequest {
        var page = TvosNetPlayer_V1_PageRequest()
        page.pageSize = UInt32(clamping: max(0, min(pageSize, 200)))
        page.pageToken = pageToken
        return page
    }

    static func listLibraryItemsRequest(
        pageToken: String,
        pageSize: Int,
        searchText: String?,
        excludeReadOnly: Bool = false
    ) -> TvosNetPlayer_V1_ListLibraryItemsRequest {
        var request = TvosNetPlayer_V1_ListLibraryItemsRequest()
        request.pageSize = Int32(clamping: max(1, min(pageSize, 200)))
        request.pageToken = pageToken

        let trimmedSearchText = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedSearchText.isEmpty {
            request.filter.searchText = trimmedSearchText
        }
        if excludeReadOnly {
            request.filter.excludeReadOnly = true
        }

        return request
    }
}

extension CacheServerEndpoint {
    var grpcTransportSecurity: HTTP2ClientTransport.TransportServices.TransportSecurity {
        usesTLS ? .tls : .plaintext
    }

    var grpcTargetKind: CacheServerEndpointGRPCTargetKind {
        if isIPv6Literal && !usesTLS {
            return .ipv6Literal
        }

        return .dns
    }

    var grpcTarget: any ResolvableTarget {
        switch grpcTargetKind {
        case .ipv6Literal:
            return .ipv6(address: host, port: port)
        case .dns:
            return .dns(host: host, port: grpcDNSTargetPort)
        }
    }

    var grpcDNSTargetPort: Int? {
        usesTLS && port == Self.defaultTLSPort ? nil : port
    }
}

enum CacheServerEndpointGRPCTargetKind: Equatable {
    case dns
    case ipv6Literal
}

enum CacheLibraryPaginationError: Error, Equatable {
    case repeatedPageToken(String)
    case exceededPageLimit(Int)
    case exceededItemLimit(Int)
}

func collectCacheLibraryItems(
    maxPages: Int = 100,
    maxItems: Int = 5_000,
    allowPartialResults: Bool = false,
    fetchPage: (String) async throws -> CacheLibraryItemsPage
) async throws -> [CacheLibraryItem] {
    var allItems: [CacheLibraryItem] = []
    var pageToken = ""
    var seenNextPageTokens = Set<String>()
    var pageCount = 0

    while true {
        pageCount += 1
        let page = try await fetchPage(pageToken)
        allItems.append(contentsOf: page.items)

        guard allItems.count <= maxItems else {
            throw CacheLibraryPaginationError.exceededItemLimit(maxItems)
        }

        guard !page.nextPageToken.isEmpty else {
            return allItems
        }

        guard pageCount < maxPages else {
            if allowPartialResults {
                return allItems
            }

            throw CacheLibraryPaginationError.exceededPageLimit(maxPages)
        }

        guard seenNextPageTokens.insert(page.nextPageToken).inserted else {
            throw CacheLibraryPaginationError.repeatedPageToken(page.nextPageToken)
        }

        pageToken = page.nextPageToken
    }
}

extension CacheServerSummary {
    fileprivate init(_ proto: TvosNetPlayer_V1_ServerInfo) {
        self.init(
            id: proto.id,
            name: proto.name,
            version: proto.version,
            mediaBaseURIs: proto.mediaBaseUris,
            capabilities: proto.capabilities.map { String(describing: $0) }
        )
    }
}

extension BilibiliPgcTitle {
    init(_ proto: TvosNetPlayer_V1_BilibiliPgcTitle) {
        self.init(
            seasonID: proto.seasonID,
            title: proto.title,
            subtitle: proto.subtitle,
            episodeID: proto.episodeID == 0 ? nil : proto.episodeID,
            seasonType: proto.seasonType
        )
    }
}

extension TvosNetPlayer_V1_BilibiliPgcIndexKind {
    init(_ kind: BilibiliPgcIndexKind) {
        switch kind {
        case .anime: self = .anime
        case .movie: self = .movie
        case .documentary: self = .documentary
        case .guochuang: self = .guochuang
        }
    }
}

extension TvosNetPlayer_V1_BilibiliPgcIndexOrder {
    init(_ order: BilibiliPgcIndexOrder) {
        switch order {
        case .popular: self = .popular
        case .recentlyUpdated: self = .recentlyUpdated
        case .score: self = .score
        case .releaseDate: self = .releaseDate
        case .startDate: self = .startDate
        case .follow: self = .follow
        case .danmaku: self = .danmaku
        }
    }
}

extension BilibiliPgcIndexOrder {
    init?(_ proto: TvosNetPlayer_V1_BilibiliPgcIndexOrder) {
        switch proto {
        case .popular: self = .popular
        case .recentlyUpdated: self = .recentlyUpdated
        case .score: self = .score
        case .releaseDate: self = .releaseDate
        case .startDate: self = .startDate
        case .follow: self = .follow
        case .danmaku: self = .danmaku
        case .UNRECOGNIZED: return nil
        }
    }
}

extension TvosNetPlayer_V1_BilibiliPgcSearchScope {
    init(_ scope: BilibiliPgcSearchScope) {
        switch scope {
        case .all: self = .all
        case .anime: self = .anime
        case .movie: self = .movie
        case .documentary: self = .documentary
        case .filmAndTv: self = .filmAndTv
        }
    }
}

extension BilibiliPgcIndexPage {
    init(_ proto: TvosNetPlayer_V1_BilibiliPgcIndexPage) {
        self.init(
            titles: proto.titles.map(BilibiliPgcTitle.init),
            nextPage: proto.nextPage == 0 ? nil : proto.nextPage
        )
    }
}

extension BilibiliPgcIndexFilters {
    init(_ proto: TvosNetPlayer_V1_BilibiliPgcIndexFilters) {
        self.init(
            groups: proto.groups.map { group in
                Group(
                    field: group.field,
                    label: group.label,
                    options: group.options.map { Option(value: $0.value, label: $0.label) }
                )
            },
            orders: proto.orders.compactMap { option in
                guard let order = BilibiliPgcIndexOrder(option.order) else { return nil }
                return OrderOption(order: order, label: option.label)
            }
        )
    }
}

extension BilibiliPgcSearchPage {
    init(_ proto: TvosNetPlayer_V1_BilibiliPgcSearchPage) {
        self.init(
            titles: proto.titles.map(BilibiliPgcTitle.init),
            nextPage: proto.nextPage == 0 ? nil : proto.nextPage,
            total: proto.total
        )
    }
}

extension BilibiliAnimeTimetableDay {
    init(_ proto: TvosNetPlayer_V1_BilibiliAnimeTimetableDay) {
        self.init(
            date: proto.date,
            dateTimestamp: proto.dateTs,
            isToday: proto.isToday,
            titles: proto.titles.map(BilibiliPgcTitle.init)
        )
    }
}

extension BilibiliMoviePage {
    init(_ proto: TvosNetPlayer_V1_BilibiliMoviePage) {
        self.init(
            titles: proto.titles.map(BilibiliPgcTitle.init),
            nextPage: proto.nextPage == 0 ? nil : proto.nextPage
        )
    }
}

extension ResolverSettingsSnapshot {
    fileprivate init(_ proto: TvosNetPlayer_V1_ResolverSettingsSnapshot) {
        self.init(
            builtin: proto.builtin.map(ResolverEndpoint.init),
            disabledBuiltinHostIDs: proto.disabledBuiltinHostIds,
            custom: proto.custom.map(ResolverCustomEndpoint.init),
            revision: proto.revision
        )
    }
}

extension MediaDirectorySettingsSnapshot {
    fileprivate init(_ proto: TvosNetPlayer_V1_MediaDirectorySettingsSnapshot) {
        self.init(
            revision: proto.revision,
            allowedBaseDirectories: proto.allowedBaseDirectories,
            directories: proto.directories
        )
    }
}

extension ResolverEndpoint {
    fileprivate init(_ proto: TvosNetPlayer_V1_ResolverEndpoint) {
        self.init(
            hostID: proto.hostID,
            name: proto.name,
            origin: proto.origin,
            regions: proto.regions.compactMap(ResolverRegion.init(rawValue:))
        )
    }
}

extension ResolverCustomEndpoint {
    fileprivate init(_ proto: TvosNetPlayer_V1_ResolverCustomEndpoint) {
        self.init(
            name: proto.name,
            origin: proto.origin,
            regions: proto.regions.compactMap(ResolverRegion.init(rawValue:)),
            enabled: proto.enabled
        )
    }

}

extension TvosNetPlayer_V1_ResolverCustomEndpoint {
    fileprivate init(_ model: ResolverCustomEndpoint) {
        self.init()
        name = model.name
        origin = model.origin
        regions = model.regions.map(\.rawValue)
        enabled = model.enabled
    }
}

extension CacheHealthStatus {
    fileprivate init(_ proto: TvosNetPlayer_V1_HealthStatus) {
        self.init(
            state: String(describing: proto.state),
            message: proto.message,
            checkedAt: proto.hasCheckedAt ? Date(proto.checkedAt) : nil
        )
    }
}

extension BilibiliCredentialStatus {
    init(_ proto: TvosNetPlayer_V1_BilibiliCredentialStatus) {
        self.init(
            state: String(describing: proto.state),
            message: proto.message,
            credentialPathConfigured: proto.credentialPathConfigured,
            credentialFileLoaded: proto.credentialFileLoaded,
            hasWebCookie: proto.webCookiePresent,
            hasAccessKey: proto.accessKeyPresent,
            hasTVAccessKey: proto.tvAccessKeyPresent,
            restrictedArea: proto.restrictedArea,
            restrictedPlayURLProxyCount: proto.restrictedPlayurlProxyCount,
            restrictedAPIProxyCount: proto.restrictedApiProxyCount,
            checkedAt: proto.hasCheckedAt ? Date(proto.checkedAt) : nil,
            activeProfileID: proto.activeProfileID,
            defaultProfileID: proto.defaultProfileID,
            profileCount: proto.profileCount,
            profiles: proto.profiles.map(BilibiliCredentialProfile.init),
            webCookieReadiness: BilibiliCredentialReadiness(proto.webCookieReadiness),
            accessKeyReadiness: BilibiliCredentialReadiness(proto.accessKeyReadiness)
        )
    }
}

extension BilibiliCredentialProfile {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliCredentialProfile) {
        self.init(
            id: proto.id,
            isDefault: proto.isDefault,
            isActive: proto.isActive,
            hasWebCookie: proto.webCookiePresent,
            hasAccessKey: proto.accessKeyPresent,
            hasTVAccessKey: proto.tvAccessKeyPresent
        )
    }
}

extension BilibiliCredentialProfilesSummary {
    fileprivate init(_ proto: TvosNetPlayer_V1_ListBilibiliCredentialProfilesResponse) {
        self.init(
            profiles: proto.profiles.map(BilibiliCredentialProfile.init),
            activeProfileID: proto.activeProfileID,
            defaultProfileID: proto.defaultProfileID,
            checkedAt: proto.hasCheckedAt ? Date(proto.checkedAt) : nil
        )
    }
}

extension BilibiliLoginSession {
    init(_ proto: TvosNetPlayer_V1_BilibiliLoginSession) {
        self.init(
            id: proto.id,
            profileID: proto.profileID,
            method: Self.methodName(proto.method),
            state: String(describing: proto.state),
            message: proto.message,
            verificationURI: proto.verificationUri,
            createdAt: proto.hasCreatedAt ? Date(proto.createdAt) : nil,
            expiresAt: proto.hasExpiresAt ? Date(proto.expiresAt) : nil
        )
    }

    private static func methodName(_ method: TvosNetPlayer_V1_BilibiliLoginMethod) -> String {
        switch method {
        case .webQr:
            BilibiliLoginMethod.webQR.rawValue
        case .accessKeyBrowser:
            BilibiliLoginMethod.accessKeyBrowser.rawValue
        case .unspecified, .UNRECOGNIZED(_):
            "unspecified"
        }
    }
}

extension TvosNetPlayer_V1_BilibiliLoginMethod {
    init(_ method: BilibiliLoginMethod) {
        switch method {
        case .webQR:
            self = .webQr
        case .accessKeyBrowser:
            self = .accessKeyBrowser
        }
    }
}

extension BilibiliCredentialReadiness {
    init(_ readiness: TvosNetPlayer_V1_BilibiliCredentialReadiness) {
        switch readiness {
        case .unspecified:
            self = .unspecified
        case .missing:
            self = .missing
        case .checking:
            self = .checking
        case .ready:
            self = .ready
        case .loginRequired:
            self = .loginRequired
        case .unavailable:
            self = .unavailable
        case .UNRECOGNIZED(_):
            self = .unspecified
        }
    }
}

extension CacheRoot {
    init(_ proto: TvosNetPlayer_V1_CacheRoot) {
        self.init(
            id: proto.id,
            label: proto.label,
            kind: String(describing: proto.kind),
            path: proto.path,
            writable: proto.writable,
            freeBytes: proto.freeBytes,
            totalBytes: proto.totalBytes,
            localMediaLabel: proto.localMediaLabel.isEmpty ? nil : proto.localMediaLabel
        )
    }
}

extension HLSCacheStatus {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsCacheStatus) {
        self.init(
            evictionEnabled: proto.evictionEnabled,
            maxBytes: proto.maxBytes,
            highWatermarkPercent: Int(proto.highWatermarkPercent),
            lowWatermarkPercent: Int(proto.lowWatermarkPercent),
            highWatermarkBytes: proto.highWatermarkBytes,
            lowWatermarkBytes: proto.lowWatermarkBytes,
            usedBytes: proto.usedBytes,
            completedSessionCount: Int(proto.completedSessionCount),
            lastEviction: proto.hasLastEviction ? HLSCacheEvictionSummary(proto.lastEviction) : nil,
            weakNetwork: proto.hasWeakNetwork ? HLSWeakNetworkStatus(proto.weakNetwork) : nil,
            transcoding: proto.hasTranscoding ? LanTranscodingStatus(proto.transcoding) : nil,
            playback: proto.hasPlayback ? HLSPlaybackProgressStatus(proto.playback) : nil
        )
    }
}

extension PlaybackProgressReportResult {
    fileprivate init(_ proto: TvosNetPlayer_V1_ReportPlaybackProgressResponse) {
        self.init(
            accepted: proto.accepted,
            sessionID: proto.sessionID,
            message: proto.message
        )
    }
}

extension HLSPlaybackProgressStatus {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsPlaybackProgressStatus) {
        self.init(
            state: String(describing: proto.state),
            message: proto.message,
            sessionID: proto.sessionID,
            libraryItemID: proto.libraryItemID,
            variantID: proto.variantID,
            playbackURI: proto.playbackUri,
            positionSeconds: proto.positionSeconds,
            durationSeconds: proto.durationSeconds > 0 ? proto.durationSeconds : nil,
            lastIntent: String(describing: proto.lastIntent),
            updatedAt: proto.hasUpdatedAt ? Date(proto.updatedAt) : nil
        )
    }
}

extension LanTranscodingStatus {
    fileprivate init(_ proto: TvosNetPlayer_V1_LanTranscodingStatus) {
        self.init(
            enabled: proto.enabled,
            state: String(describing: proto.state),
            message: proto.message,
            profileID: proto.profileID,
            targetContainer: proto.targetContainer,
            targetVideoCodec: proto.targetVideoCodec,
            targetAudioCodec: proto.targetAudioCodec,
            maxConcurrentJobs: Int(proto.maxConcurrentJobs),
            activeJobCount: Int(proto.activeJobCount)
        )
    }
}

extension HLSWeakNetworkStatus {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsWeakNetworkStatus) {
        self.init(
            state: String(describing: proto.state),
            message: proto.message,
            degradedSessionCount: Int(proto.degradedSessionCount),
            unhealthyVariantCount: Int(proto.unhealthyVariantCount),
            retryingVariantCount: Int(proto.retryingVariantCount),
            cacheOnlySessionCount: Int(proto.cacheOnlySessionCount),
            lastChangedAt: proto.hasLastChangedAt ? Date(proto.lastChangedAt) : nil
        )
    }
}

extension HLSCacheEvictionSummary {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsCacheEvictionSummary) {
        self.init(
            reason: proto.reason,
            startedUsedBytes: proto.startedUsedBytes,
            finishedUsedBytes: proto.finishedUsedBytes,
            targetUsedBytes: proto.targetUsedBytes,
            projectedAddedBytes: proto.projectedAddedBytes,
            evictedBytes: proto.evictedBytes,
            evictedSessionIDs: proto.evictedSessionIds,
            targetReached: proto.targetReached,
            completedAt: proto.hasCompletedAt ? Date(proto.completedAt) : nil
        )
    }
}

extension CacheLibraryItem {
    init(_ proto: TvosNetPlayer_V1_LibraryItem) {
        self.init(
            id: proto.id,
            title: proto.title,
            subtitle: proto.subtitle,
            source: String(describing: proto.source),
            sourceID: proto.sourceID,
            posterURI: proto.posterUri,
            variants: proto.variants.map(CacheMediaVariant.init),
            readOnly: proto.readOnly
        )
    }
}

extension LocalMediaEntry {
    init(_ proto: TvosNetPlayer_V1_LocalMediaEntry) {
        self.init(
            name: proto.name,
            relativePath: proto.relativePath,
            item: proto.hasItem ? CacheLibraryItem(proto.item) : nil
        )
    }
}

extension LocalMediaEntriesPage {
    init(_ proto: TvosNetPlayer_V1_ListLocalMediaEntriesResponse) {
        self.init(
            entries: proto.entries.map(LocalMediaEntry.init),
            nextAfterName: proto.nextAfterName
        )
    }
}

extension CacheLibraryItemsPage {
    fileprivate init(_ proto: TvosNetPlayer_V1_ListLibraryItemsResponse) {
        self.init(
            items: proto.items.map(CacheLibraryItem.init),
            nextPageToken: proto.nextPageToken
        )
    }
}

extension CacheMediaVariant {
    fileprivate init(_ proto: TvosNetPlayer_V1_MediaVariant) {
        self.init(
            id: proto.id,
            label: proto.label,
            playbackProtocol: String(describing: proto.`protocol`),
            container: proto.container,
            videoCodec: proto.videoCodec,
            audioCodec: proto.audioCodec,
            width: Int(proto.width),
            height: Int(proto.height),
            bitrate: proto.bitrate,
            sizeBytes: proto.sizeBytes
        )
    }
}

extension CachePlaybackSource {
    fileprivate init(_ proto: TvosNetPlayer_V1_PlaybackSource) {
        self.init(
            itemID: proto.itemID,
            variantID: proto.variantID,
            playbackProtocol: String(describing: proto.`protocol`),
            uri: proto.uri
        )
    }
}

extension BilibiliResolveResult {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliResolveResult) {
        self.init(
            source: proto.source,
            title: proto.title,
            sourceKind: proto.sourceKind,
            candidates: proto.candidates.map(BilibiliResolvedCandidate.init),
            defaultSelectionID: proto.defaultSelectionID,
            candidatesTruncated: proto.candidatesTruncated
        )
    }
}

extension BilibiliResolvedCandidate {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliResolvedCandidate) {
        self.init(
            selectionID: proto.selectionID,
            title: proto.title,
            subtitle: proto.subtitle,
            sourceKind: proto.sourceKind,
            contentID: proto.contentID,
            index: Int(proto.index),
            durationSeconds: proto.durationSeconds,
            coverURI: proto.coverUri
        )
    }
}

extension BilibiliResolutionPage {
    init(_ proto: TvosNetPlayer_V1_BilibiliResolutionPage) {
        self.init(
            session: BilibiliResolutionSession(proto.session),
            candidates: proto.candidates.map(BilibiliResolutionCandidate.init),
            pageInfo: CachePageInfo(proto.pageInfo)
        )
    }
}

extension BilibiliResolutionSession {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliResolutionSession) {
        self.init(
            id: proto.id,
            source: proto.source,
            title: proto.title,
            sourceKind: proto.sourceKind,
            createdAt: proto.hasCreatedAt ? Date(proto.createdAt) : nil,
            expiresAt: proto.hasExpiresAt ? Date(proto.expiresAt) : nil,
            defaultCandidateToken: proto.defaultCandidateToken,
            context: proto.hasContext ? BilibiliRequestContext(proto.context) : .default,
            candidatesTruncated: proto.candidatesTruncated
        )
    }
}

extension BilibiliResolutionCandidate {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliResolutionCandidate) {
        self.init(
            candidateToken: proto.candidateToken,
            title: proto.title,
            subtitle: proto.subtitle,
            sourceKind: proto.sourceKind,
            identity: BilibiliContentIdentity(proto.identity),
            index: Int(proto.index),
            durationSeconds: proto.durationSeconds
        )
    }
}

extension BilibiliContentIdentity {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliContentIdentity) {
        self.init(
            kind: BilibiliContentKind(proto.kind),
            aid: proto.aid,
            bvid: proto.bvid,
            cid: proto.cid,
            epid: proto.epid
        )
    }
}

extension BilibiliContentKind {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliContentKind) {
        switch proto {
        case .unspecified:
            self = .unspecified
        case .videoPage:
            self = .videoPage
        case .seasonEpisode:
            self = .seasonEpisode
        case .collectionItem:
            self = .collectionItem
        case .UNRECOGNIZED(let rawValue):
            self = .unknown(rawValue)
        }
    }
}

extension TvosNetPlayer_V1_BilibiliResolutionSelection {
    fileprivate init(_ selection: BilibiliResolutionSelection) throws {
        self.init()

        switch selection {
        case .single(let candidateToken):
            try validateBilibiliCandidateTokens([candidateToken])
            mode = .single
            candidateTokens = [candidateToken]
        case .multiple(let candidateTokens):
            guard !candidateTokens.isEmpty else {
                throw CacheControlClientInvalidRequest.invalidBilibiliResolutionSelection
            }
            try validateBilibiliCandidateTokens(candidateTokens)
            mode = .multiple
            self.candidateTokens = candidateTokens
        case .range(let startCandidateToken, let endCandidateToken):
            try validateBilibiliCandidateTokens([startCandidateToken, endCandidateToken])
            mode = .range
            rangeStartCandidateToken = startCandidateToken
            rangeEndCandidateToken = endCandidateToken
        case .all:
            mode = .all
        }
    }
}

private func validateBilibiliCandidateTokens(_ candidateTokens: [String]) throws {
    guard candidateTokens.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
        throw CacheControlClientInvalidRequest.invalidBilibiliResolutionSelection
    }
}

extension BilibiliTaskSelection {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliTaskSelection) {
        self.init(
            mode: String(describing: proto.mode),
            selectionIDs: proto.selectionIds,
            rangeStartIndex: Int(proto.rangeStartIndex),
            rangeEndIndex: Int(proto.rangeEndIndex)
        )
    }
}

extension TvosNetPlayer_V1_BilibiliTaskSelection {
    fileprivate init(_ selection: BilibiliTaskSelection) {
        self.init()
        mode = TvosNetPlayer_V1_BilibiliTaskSelectionMode(selection.mode)
        selectionIds = selection.selectionIDs
        rangeStartIndex = clampedSelectionIndex(selection.rangeStartIndex)
        rangeEndIndex = clampedSelectionIndex(selection.rangeEndIndex)
    }
}

private func clampedSelectionIndex(_ value: Int) -> UInt32 {
    if value <= 0 {
        return 0
    }
    if value >= Int(UInt32.max) {
        return UInt32.max
    }
    return UInt32(value)
}

extension TvosNetPlayer_V1_BilibiliTaskSelectionMode {
    fileprivate init(_ mode: String) {
        switch mode {
        case "default":
            self = .default
        case "current":
            self = .current
        case "single":
            self = .single
        case "multiple":
            self = .multiple
        case "range":
            self = .range
        case "all":
            self = .all
        default:
            self = .unspecified
        }
    }
}

extension BilibiliTaskResultItem {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliTaskResultItem) {
        self.init(
            id: proto.id,
            selectionID: proto.selectionID,
            title: proto.title,
            subtitle: proto.subtitle,
            sourceKind: proto.sourceKind,
            contentID: proto.contentID,
            index: Int(proto.index),
            state: String(describing: proto.state),
            message: proto.message,
            libraryItemID: proto.libraryItemID,
            playbackSource: proto.hasPlaybackSource ? CachePlaybackSource(proto.playbackSource) : nil,
            playbackSession: proto.hasPlaybackSession ? CacheBilibiliPlaybackSession(proto.playbackSession) : nil,
            identity: proto.hasIdentity ? BilibiliContentIdentity(proto.identity) : nil,
            hlsCacheFillStatus: proto.hasHlsCacheFillStatus
                ? HlsCacheFillStatus(proto.hlsCacheFillStatus)
                : nil
        )
    }
}

extension HlsCacheFillStatus {
    init(_ proto: TvosNetPlayer_V1_HlsCacheFillStatus) {
        self.init(
            state: HlsCacheFillState(proto.state),
            failureKind: HlsCacheFillFailureKind(proto.failureKind),
            completedBytes: proto.completedBytes,
            totalBytes: proto.totalBytes,
            totalBytesKnown: proto.totalBytesKnown,
            representationID: proto.representationID,
            message: proto.message
        )
    }
}

extension HlsCacheFillState {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsCacheFillState) {
        switch proto {
        case .unspecified, .UNRECOGNIZED(_):
            self = .unspecified
        case .queued:
            self = .queued
        case .filling:
            self = .filling
        case .preempted:
            self = .preempted
        case .retrying:
            self = .retrying
        case .blockedQuota:
            self = .blockedQuota
        case .completed:
            self = .completed
        case .sourceUnavailable:
            self = .sourceUnavailable
        case .failed:
            self = .failed
        case .cancelled:
            self = .cancelled
        }
    }
}

extension HlsCacheFillFailureKind {
    fileprivate init(_ proto: TvosNetPlayer_V1_HlsCacheFillFailureKind) {
        switch proto {
        case .unspecified, .UNRECOGNIZED(_):
            self = .unspecified
        case .safety:
            self = .safety
        case .persistence:
            self = .persistence
        case .network:
            self = .network
        case .sourceUnavailable:
            self = .sourceUnavailable
        }
    }
}

extension CacheTaskOutputSummary {
    init(_ proto: TvosNetPlayer_V1_TaskOutputSummary) {
        self.init(
            revision: proto.revision,
            resultCount: proto.resultCount,
            terminalResultCount: proto.terminalResultCount,
            successfulResultCount: proto.successfulResultCount,
            failedResultCount: proto.failedResultCount,
            cancelledResultCount: proto.cancelledResultCount,
            availableArtifactCount: proto.availableArtifactCount,
            primaryResultID: proto.primaryResultID
        )
    }
}

extension CacheTaskResultProgress {
    init(_ proto: TvosNetPlayer_V1_TaskResultProgress) {
        self.init(
            fraction: proto.fraction,
            completedBytes: proto.completedBytes,
            totalBytes: proto.totalBytes,
            totalBytesKnown: proto.totalBytesKnown,
            phase: proto.phase,
            message: proto.message
        )
    }
}

extension CacheTaskProblem {
    init(_ proto: TvosNetPlayer_V1_TaskProblem) {
        self.init(
            category: String(describing: proto.category),
            code: proto.code,
            message: proto.message,
            retryable: proto.retryable
        )
    }
}

extension CacheResourceReference {
    init(_ proto: TvosNetPlayer_V1_CacheResourceRef) {
        self.init(
            id: proto.id,
            uri: proto.uri,
            contentType: proto.contentType,
            sizeBytes: proto.sizeBytes,
            sizeKnown: proto.sizeKnown,
            supportsByteRanges: proto.supportsByteRanges,
            etag: proto.etag,
            expiresAt: proto.hasExpiresAt ? Date(proto.expiresAt) : nil
        )
    }
}

extension CacheTaskArtifact {
    init(_ proto: TvosNetPlayer_V1_TaskArtifact) {
        self.init(
            id: proto.id,
            kind: String(describing: proto.kind),
            state: String(describing: proto.state),
            title: proto.title,
            format: proto.format,
            languageTag: proto.languageTag,
            isAIGenerated: proto.isAiGenerated,
            resource: proto.hasResource ? CacheResourceReference(proto.resource) : nil,
            problem: proto.hasProblem ? CacheTaskProblem(proto.problem) : nil,
            libraryItemID: proto.libraryItemID
        )
    }
}

extension CacheTaskResultSubject {
    fileprivate init(_ proto: TvosNetPlayer_V1_TaskResultSubject) {
        self.init(
            provider: proto.provider,
            kind: proto.kind,
            id: proto.id,
            index: proto.index
        )
    }
}

extension BilibiliTaskResultDetails {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliTaskResultDetails) {
        self.init(
            identity: proto.hasIdentity ? BilibiliContentIdentity(proto.identity) : nil,
            playbackSession: proto.hasPlaybackSession
                ? CacheBilibiliPlaybackSession(proto.playbackSession)
                : nil,
            hlsCacheFillStatus: proto.hasHlsCacheFillStatus
                ? HlsCacheFillStatus(proto.hlsCacheFillStatus)
                : nil
        )
    }
}

extension CacheTaskResultProviderDetails {
    fileprivate init?(_ proto: TvosNetPlayer_V1_TaskResultProviderDetails) {
        switch proto.details {
        case .bilibili(let details):
            self = .bilibili(BilibiliTaskResultDetails(details))
        case nil:
            return nil
        }
    }
}

extension CacheTaskResult {
    init(_ proto: TvosNetPlayer_V1_TaskResult) {
        self.init(
            id: proto.id,
            state: String(describing: proto.state),
            title: proto.title,
            subtitle: proto.subtitle,
            progress: proto.hasProgress ? CacheTaskResultProgress(proto.progress) : nil,
            problem: proto.hasProblem ? CacheTaskProblem(proto.problem) : nil,
            libraryItemID: proto.libraryItemID,
            playbackSource: proto.hasPlaybackSource ? CachePlaybackSource(proto.playbackSource) : nil,
            artifacts: proto.artifacts.map(CacheTaskArtifact.init),
            createdAt: proto.hasCreatedAt ? Date(proto.createdAt) : nil,
            updatedAt: proto.hasUpdatedAt ? Date(proto.updatedAt) : nil,
            subject: proto.hasSubject ? CacheTaskResultSubject(proto.subject) : nil,
            providerDetails: proto.hasProviderDetails
                ? CacheTaskResultProviderDetails(proto.providerDetails)
                : nil
        )
    }
}

extension CachePageInfo {
    init(_ proto: TvosNetPlayer_V1_PageInfo) {
        self.init(
            totalSize: proto.totalSize,
            nextPageToken: proto.nextPageToken,
            snapshotID: proto.snapshotID
        )
    }
}

extension CacheTaskResultsPage {
    init(_ proto: TvosNetPlayer_V1_ListTaskResultsResponse) {
        self.init(
            results: proto.results.map(CacheTaskResult.init),
            pageInfo: CachePageInfo(proto.pageInfo),
            outputRevision: proto.outputRevision
        )
    }
}

extension CacheTask {
    init(_ proto: TvosNetPlayer_V1_Task) {
        self.init(
            id: proto.id,
            kind: String(describing: proto.kind),
            state: String(describing: proto.state),
            source: proto.source,
            title: proto.title,
            progress: proto.progress,
            downloadedBytes: proto.downloadedBytes,
            totalBytes: proto.totalBytes,
            message: proto.message,
            libraryItemID: proto.libraryItemID,
            playbackSource: proto.hasPlaybackSource ? CachePlaybackSource(proto.playbackSource) : nil,
            playbackSession: proto.hasPlaybackSession ? CacheBilibiliPlaybackSession(proto.playbackSession) : nil,
            bilibiliSelection: proto.hasBilibiliSelection
                ? BilibiliTaskSelection(proto.bilibiliSelection)
                : nil,
            resultItems: proto.resultItems.map(BilibiliTaskResultItem.init),
            outputSummary: proto.hasOutputSummary
                ? CacheTaskOutputSummary(proto.outputSummary)
                : nil,
            hlsCacheFillStatus: proto.hasHlsCacheFillStatus
                ? HlsCacheFillStatus(proto.hlsCacheFillStatus)
                : nil
        )
    }
}

extension CacheBilibiliPlaybackSession {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliPlaybackSession) {
        self.init(
            id: proto.id,
            title: proto.title,
            contentID: proto.contentID,
            selectedVariantID: proto.selectedVariantID,
            selectedVariant: proto.hasSelectedVariant
                ? CacheBilibiliPlaybackVariant(proto.selectedVariant)
                : nil,
            variants: proto.variants.map(CacheBilibiliPlaybackVariant.init),
            transcodingPlan: proto.hasTranscodingPlan
                ? LanTranscodingPlan(proto.transcodingPlan)
                : nil,
            effectivePolicy: proto.hasEffectivePolicy
                ? BilibiliPlaybackPolicy(proto.effectivePolicy)
                : nil
        )
    }
}

extension LanTranscodingPlan {
    fileprivate init(_ proto: TvosNetPlayer_V1_LanTranscodingPlan) {
        self.init(
            state: String(describing: proto.state),
            profileID: proto.profileID,
            reason: proto.reason,
            sourceVariantID: proto.sourceVariantID,
            targetContainer: proto.targetContainer,
            targetVideoCodec: proto.targetVideoCodec,
            targetAudioCodec: proto.targetAudioCodec,
            outputProtocol: String(describing: proto.outputProtocol)
        )
    }
}

extension CacheBilibiliPlaybackVariant {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliPlaybackVariant) {
        self.init(
            id: proto.id,
            label: proto.label,
            sourceKind: proto.sourceKind,
            container: proto.container,
            videoCodec: proto.videoCodec,
            audioCodec: proto.audioCodec,
            width: Int(proto.width),
            height: Int(proto.height),
            bitrate: proto.bitrate,
            sizeBytes: proto.sizeBytes
        )
    }
}

extension BilibiliRequestContext {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliRequestContext) {
        self.init(
            apiMode: BilibiliAPIMode(proto.apiMode),
            credentialProfileID: proto.credentialProfileID
        )
    }
}

extension BilibiliAPIMode {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliApiMode) {
        switch proto {
        case .unspecified:
            self = .unspecified
        case .web:
            self = .web
        case .tv:
            self = .tv
        case .app:
            self = .app
        case .UNRECOGNIZED(let rawValue):
            self = .unknown(rawValue)
        }
    }
}

extension TvosNetPlayer_V1_BilibiliRequestContext {
    init(_ context: BilibiliRequestContext) {
        self.init()
        apiMode = TvosNetPlayer_V1_BilibiliApiMode(context.apiMode)
        credentialProfileID = context.credentialProfileID
    }
}

extension TvosNetPlayer_V1_BilibiliApiMode {
    init(_ mode: BilibiliAPIMode) {
        switch mode {
        case .unspecified:
            self = .unspecified
        case .web:
            self = .web
        case .tv:
            self = .tv
        case .app:
            self = .app
        case .unknown(let rawValue):
            self = .UNRECOGNIZED(rawValue)
        }
    }
}

extension TvosNetPlayer_V1_BilibiliPlaybackSpec {
    init(_ spec: BilibiliPlaybackSpec) {
        self.init()
        qualityQn = spec.qualityQN
        codec = TvosNetPlayer_V1_BilibiliVideoCodec(spec.codec)
        audioLanguage = spec.audioLanguage
        policy = TvosNetPlayer_V1_BilibiliPlaybackPolicy(spec.policy)
    }
}

extension TvosNetPlayer_V1_BilibiliVideoCodec {
    init(_ codec: BilibiliVideoCodec) {
        switch codec {
        case .unspecified:
            self = .unspecified
        case .auto:
            self = .auto
        case .h264:
            self = .h264
        case .hevc:
            self = .hevc
        case .av1:
            self = .av1
        case .unknown(let rawValue):
            self = .UNRECOGNIZED(rawValue)
        }
    }
}

extension TvosNetPlayer_V1_BilibiliDownloadSpec {
    init(_ spec: BilibiliDownloadSpec) {
        self.init()
        qualityQn = spec.qualityQN
        audioLanguage = spec.audioLanguage
        mode = TvosNetPlayer_V1_BilibiliDownloadMode(spec.mode)
        downloadSubtitles = spec.downloadSubtitles
        subtitleAiPolicy = TvosNetPlayer_V1_BilibiliSubtitleAiPolicy(spec.subtitleAIPolicy)
        downloadDanmaku = spec.downloadDanmaku
        danmakuFormats = spec.danmakuFormats.map(TvosNetPlayer_V1_BilibiliDanmakuFormat.init)
        downloadCover = spec.downloadCover
    }
}

extension TvosNetPlayer_V1_BilibiliDownloadMode {
    init(_ mode: BilibiliDownloadMode) {
        switch mode {
        case .unspecified:
            self = .unspecified
        case .all:
            self = .all
        case .videoOnly:
            self = .videoOnly
        case .audioOnly:
            self = .audioOnly
        case .subtitleOnly:
            self = .subtitleOnly
        case .danmakuOnly:
            self = .danmakuOnly
        case .coverOnly:
            self = .coverOnly
        case .unknown(let rawValue):
            self = .UNRECOGNIZED(rawValue)
        }
    }
}

extension TvosNetPlayer_V1_BilibiliPlaybackOptions {
    init(_ options: BilibiliPlaybackTaskOptions) {
        self.init()
        qualityPreference = options.qualityPreference
        encodingPreference = options.encodingPreference
        audioLanguage = options.audioLanguagePreference
        preferTvApi = options.preferTVAPI
        playbackPolicy = TvosNetPlayer_V1_BilibiliPlaybackPolicy(options.playbackPolicy)
    }
}

extension BilibiliPlaybackPolicy {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliPlaybackPolicy) {
        self.init(
            transcodingPreference: BilibiliTranscodingPreference(proto.transcodingPreference),
            compatibleVariantPreference: BilibiliCompatibleVariantPreference(proto.compatibleVariantPreference),
            weakNetworkPreference: BilibiliWeakNetworkPreference(proto.weakNetworkPreference)
        )
    }
}

extension BilibiliTranscodingPreference {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliTranscodingPreference) {
        switch proto {
        case .auto:
            self = .auto
        case .never:
            self = .never
        case .force:
            self = .force
        case .unspecified, .UNRECOGNIZED(_):
            self = .auto
        }
    }
}

extension BilibiliCompatibleVariantPreference {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliCompatibleVariantPreference) {
        switch proto {
        case .preferCompatible:
            self = .preferCompatible
        case .preferRequested:
            self = .preferRequested
        case .unspecified, .UNRECOGNIZED(_):
            self = .preferCompatible
        }
    }
}

extension BilibiliWeakNetworkPreference {
    fileprivate init(_ proto: TvosNetPlayer_V1_BilibiliWeakNetworkPreference) {
        switch proto {
        case .adaptive:
            self = .adaptive
        case .holdDowngrade:
            self = .holdDowngrade
        case .avplayerManaged:
            self = .avPlayerManaged
        case .unspecified, .UNRECOGNIZED(_):
            self = .adaptive
        }
    }
}

extension TvosNetPlayer_V1_BilibiliPlaybackPolicy {
    init(_ policy: BilibiliPlaybackPolicy) {
        self.init()
        transcodingPreference = TvosNetPlayer_V1_BilibiliTranscodingPreference(policy.transcodingPreference)
        compatibleVariantPreference = TvosNetPlayer_V1_BilibiliCompatibleVariantPreference(
            policy.compatibleVariantPreference
        )
        weakNetworkPreference = TvosNetPlayer_V1_BilibiliWeakNetworkPreference(policy.weakNetworkPreference)
    }
}

extension TvosNetPlayer_V1_BilibiliTranscodingPreference {
    init(_ preference: BilibiliTranscodingPreference) {
        switch preference {
        case .auto:
            self = .auto
        case .never:
            self = .never
        case .force:
            self = .force
        }
    }
}

extension TvosNetPlayer_V1_BilibiliCompatibleVariantPreference {
    init(_ preference: BilibiliCompatibleVariantPreference) {
        switch preference {
        case .preferCompatible:
            self = .preferCompatible
        case .preferRequested:
            self = .preferRequested
        }
    }
}

extension TvosNetPlayer_V1_BilibiliWeakNetworkPreference {
    init(_ preference: BilibiliWeakNetworkPreference) {
        switch preference {
        case .adaptive:
            self = .adaptive
        case .holdDowngrade:
            self = .holdDowngrade
        case .avPlayerManaged:
            self = .avplayerManaged
        }
    }
}

extension TvosNetPlayer_V1_BilibiliDownloadOptions {
    init(_ options: BilibiliDownloadTaskOptions) {
        self.init()
        qualityPreference = options.qualityPreference
        encodingPreference = options.encodingPreference
        audioLanguage = options.audioLanguagePreference
        preferTvApi = options.preferTVAPI
        downloadSubtitles = options.downloadSubtitles
        downloadDanmaku = options.downloadDanmaku
        downloadCover = options.downloadCover
        subtitleAiPolicy = TvosNetPlayer_V1_BilibiliSubtitleAiPolicy(options.subtitleAIPolicy)
        danmakuFormats = options.danmakuFormats.map(TvosNetPlayer_V1_BilibiliDanmakuFormat.init)
        downloadMode = TvosNetPlayer_V1_BilibiliDownloadMode(options.downloadMode)
    }
}

extension TvosNetPlayer_V1_BilibiliSubtitleAiPolicy {
    init(_ policy: BilibiliSubtitleAIPolicy) {
        switch policy {
        case .unspecified:
            self = .unspecified
        case .include:
            self = .include
        case .preferNonAI:
            self = .preferNonAi
        case .excludeAI:
            self = .excludeAi
        case .onlyAI:
            self = .onlyAi
        }
    }
}

extension TvosNetPlayer_V1_BilibiliDanmakuFormat {
    init(_ format: BilibiliDanmakuFormat) {
        switch format {
        case .xml:
            self = .xml
        case .ass:
            self = .ass
        }
    }
}

extension TvosNetPlayer_V1_PlaybackProgressIntent {
    fileprivate init(_ intent: PlaybackProgressIntent) {
        switch intent {
        case .started:
            self = .started
        case .playing:
            self = .playing
        case .seek:
            self = .seek
        case .paused:
            self = .paused
        case .stopped:
            self = .stopped
        }
    }
}

extension Date {
    fileprivate init(_ proto: Google_Protobuf_Timestamp) {
        self.init(
            timeIntervalSince1970: TimeInterval(proto.seconds)
                + TimeInterval(proto.nanos) / 1_000_000_000
        )
    }
}
