import Foundation

public enum CacheServerEndpointScheme: String, Equatable, Sendable {
    case http
    case https
}

public struct CacheServerEndpoint: Equatable, Sendable {
    public static let defaultPort = 50_051
    public static let defaultTLSPort = 443

    public let scheme: CacheServerEndpointScheme
    public let host: String
    public let port: Int

    public init(host: String, port: Int = Self.defaultPort) {
        self.init(uncheckedHost: host, port: port, scheme: .http)
    }

    public init?(host: String, scheme: CacheServerEndpointScheme) {
        self.init(
            host: host,
            port: Self.defaultPortValue(for: scheme, plaintextDefaultPort: Self.defaultPort),
            scheme: scheme
        )
    }

    public init?(host: String, port: Int, scheme: CacheServerEndpointScheme) {
        guard Self.canUse(host: host, port: port, scheme: scheme) else {
            return nil
        }

        self.init(uncheckedHost: host, port: port, scheme: scheme)
    }

    private init(uncheckedHost host: String, port: Int, scheme: CacheServerEndpointScheme) {
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    public var displayAddress: String {
        let formattedHost = hostForDisplay
        guard scheme == .https else {
            return "\(formattedHost):\(port)"
        }

        if port == Self.defaultTLSPort {
            return "https://\(formattedHost)"
        }

        return "https://\(formattedHost):\(port)"
    }

    public var usesTLS: Bool {
        scheme == .https
    }

    private var hostForDisplay: String {
        if host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) {
            return "[\(host)]"
        }

        return host
    }

    var isIPv6Literal: Bool {
        host.contains(":")
    }

    public static func normalized(from text: String, defaultPort: Int = Self.defaultPort) -> Self? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let endpoint = unbracketedIPv6Endpoint(from: trimmed, defaultPort: defaultPort) {
            return endpoint
        }

        let candidate = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard
            let components = URLComponents(string: candidate),
            let rawScheme = components.scheme?.lowercased(),
            let scheme = CacheServerEndpointScheme(rawValue: rawScheme),
            var host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            return nil
        }

        guard
            components.user == nil,
            components.password == nil,
            components.query == nil,
            components.fragment == nil,
            components.path.isEmpty || components.path == "/"
        else {
            return nil
        }

        guard !(components.port == nil && hasExplicitPortSpecifier(in: candidate, scheme: rawScheme)) else {
            return nil
        }

        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }

        guard !host.isEmpty else {
            return nil
        }

        guard scheme == .http || !isIPLiteral(host) else {
            return nil
        }

        let port = components.port ?? defaultPortValue(for: scheme, plaintextDefaultPort: defaultPort)
        guard (1...65_535).contains(port) else {
            return nil
        }

        return Self(host: host, port: port, scheme: scheme)
    }

    private static func unbracketedIPv6Endpoint(from text: String, defaultPort: Int) -> Self? {
        guard
            !text.contains("://"),
            !text.hasPrefix("["),
            !text.contains("/"),
            text.filter({ $0 == ":" }).count > 1
        else {
            return nil
        }

        return Self(host: text, port: defaultPort)
    }

    private static func defaultPortValue(
        for scheme: CacheServerEndpointScheme,
        plaintextDefaultPort: Int
    ) -> Int {
        switch scheme {
        case .http:
            return plaintextDefaultPort
        case .https:
            return Self.defaultTLSPort
        }
    }

    private static func canUse(host: String, port: Int, scheme: CacheServerEndpointScheme) -> Bool {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        guard (1...65_535).contains(port) else {
            return false
        }
        guard scheme == .http || !isIPLiteral(host) else {
            return false
        }

        return true
    }

    private static func hasExplicitPortSpecifier(in candidate: String, scheme: String) -> Bool {
        let prefix = "\(scheme)://"
        guard candidate.lowercased().hasPrefix(prefix) else {
            return false
        }

        let authorityStart = candidate.index(candidate.startIndex, offsetBy: prefix.count)
        let authorityEnd =
            candidate[authorityStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
            ?? candidate.endIndex
        let authority = candidate[authorityStart..<authorityEnd]
        if authority.hasPrefix("[") {
            guard let closingBracket = authority.firstIndex(of: "]") else {
                return false
            }
            let portSeparator = authority.index(after: closingBracket)
            return portSeparator < authority.endIndex && authority[portSeparator] == ":"
        }

        return authority.contains(":")
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        host.contains(":") || isIPv4Literal(host)
    }

    private static func isIPv4Literal(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return false
        }

        return parts.allSatisfy { part in
            guard
                !part.isEmpty,
                part.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
            else {
                return false
            }
            guard let value = Int(part), (0...255).contains(value) else {
                return false
            }
            return true
        }
    }
}

public struct CacheServerSummary: Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let mediaBaseURIs: [String]
    public let capabilities: [String]

    public init(id: String, name: String, version: String, mediaBaseURIs: [String], capabilities: [String]) {
        self.id = id
        self.name = name
        self.version = version
        self.mediaBaseURIs = mediaBaseURIs
        self.capabilities = capabilities
    }

    public var supportsLibraryItemDelete: Bool {
        capabilities.contains(CacheServerCapability.libraryItemDelete)
    }

    public var supportsBilibiliResolve: Bool {
        capabilities.contains(CacheServerCapability.bilibiliResolve)
    }

    public var supportsBilibiliPgcBrowse: Bool {
        capabilities.contains(CacheServerCapability.bilibiliPgcBrowse)
    }

    public var supportsBilibiliPgcCatalog: Bool {
        capabilities.contains(CacheServerCapability.bilibiliPgcCatalog)
    }

    public var supportsBilibiliPgcSearch: Bool {
        capabilities.contains(CacheServerCapability.bilibiliPgcSearch)
    }

    public var supportsBilibiliTaskSelection: Bool {
        capabilities.contains(CacheServerCapability.bilibiliTaskSelection)
    }

    public var supportsBilibiliResolutionV2: Bool {
        capabilities.contains(CacheServerCapability.bilibiliResolutionV2)
    }

    public var supportsBilibiliExecutionV2: Bool {
        capabilities.contains(CacheServerCapability.bilibiliExecutionV2)
    }

    public var supportsBilibiliCredentialStatus: Bool {
        capabilities.contains(CacheServerCapability.bilibiliCredentialStatus)
    }

    public var supportsBilibiliCredentialProfiles: Bool {
        capabilities.contains(CacheServerCapability.bilibiliCredentialProfiles)
    }

    public var supportsBilibiliLoginSessions: Bool {
        capabilities.contains(CacheServerCapability.bilibiliLoginSessions)
    }

    public var supportsBilibiliAccessKeyLogin: Bool {
        capabilities.contains(CacheServerCapability.bilibiliAccessKeyLogin)
    }

    public var supportsBilibiliCredentialReadiness: Bool {
        capabilities.contains(CacheServerCapability.bilibiliCredentialReadiness)
    }

    public var supportsLanTranscoding: Bool {
        capabilities.contains(CacheServerCapability.lanTranscoding)
    }

    public var supportsBilibiliPlaybackPolicy: Bool {
        capabilities.contains(CacheServerCapability.bilibiliPlaybackPolicy)
    }

    public var supportsTaskOutputV2: Bool {
        capabilities.contains(CacheServerCapability.taskOutputV2)
    }

    public var supportsResolverSettingsWrite: Bool {
        capabilities.contains(CacheServerCapability.resolverSettingsWrite)
    }

    public var supportsMediaDirectorySettings: Bool {
        capabilities.contains(CacheServerCapability.mediaDirectorySettings)
    }

    public var supportsMediaDirectoryFolderBrowsing: Bool {
        capabilities.contains(CacheServerCapability.mediaDirectoryFolderBrowsing)
    }

    public var supportsHLSPlaybackReadiness: Bool {
        capabilities.contains(CacheServerCapability.hlsPlaybackReadiness)
    }

    public var supportsHLSRenditionCatalog: Bool {
        capabilities.contains(CacheServerCapability.hlsRenditionCatalog)
    }

    public var supportsHLSPlaybackContext: Bool {
        capabilities.contains(CacheServerCapability.hlsPlaybackContext)
    }

    public var supportsHLSPlaybackReaderBinding: Bool {
        capabilities.contains(CacheServerCapability.hlsPlaybackReaderBinding)
    }

    public var supportsLocalMediaBrowsing: Bool {
        capabilities.contains(CacheServerCapability.localMediaBrowsing)
    }
}

public struct ResolverRegion: RawRepresentable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    public static let all = Self(rawValue: "all")
    public static let cn = Self(rawValue: "cn")
    public static let hk = Self(rawValue: "hk")
    public static let tw = Self(rawValue: "tw")
    public static let th = Self(rawValue: "th")
    public static let allCases = [all, cn, hk, tw, th]

    public let rawValue: String
    public var id: String { rawValue }

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

public struct ResolverEndpoint: Equatable, Identifiable, Sendable {
    public let hostID: String
    public let name: String
    public let origin: String
    public let regions: [ResolverRegion]

    public var id: String { hostID }

    public init(hostID: String, name: String, origin: String, regions: [ResolverRegion]) {
        self.hostID = hostID
        self.name = name
        self.origin = origin
        self.regions = regions
    }
}

public struct ResolverCustomEndpoint: Equatable, Identifiable, Sendable {
    public let name: String
    public let origin: String
    public let regions: [ResolverRegion]
    public let enabled: Bool

    public var id: String { origin }

    public init(name: String, origin: String, regions: [ResolverRegion], enabled: Bool) {
        self.name = name
        self.origin = origin
        self.regions = regions
        self.enabled = enabled
    }
}

public struct ResolverSettingsSnapshot: Equatable, Sendable {
    public let builtin: [ResolverEndpoint]
    public let disabledBuiltinHostIDs: [String]
    public let custom: [ResolverCustomEndpoint]
    public let revision: UInt64

    public init(
        builtin: [ResolverEndpoint],
        disabledBuiltinHostIDs: [String],
        custom: [ResolverCustomEndpoint],
        revision: UInt64
    ) {
        self.builtin = builtin
        self.disabledBuiltinHostIDs = disabledBuiltinHostIDs
        self.custom = custom
        self.revision = revision
    }
}

public struct UpdateResolverSettingsRequest: Equatable, Sendable {
    public let disabledBuiltinHostIDs: [String]
    public let custom: [ResolverCustomEndpoint]
    public let expectedRevision: UInt64

    public init(
        disabledBuiltinHostIDs: [String],
        custom: [ResolverCustomEndpoint],
        expectedRevision: UInt64
    ) {
        self.disabledBuiltinHostIDs = disabledBuiltinHostIDs
        self.custom = custom
        self.expectedRevision = expectedRevision
    }
}

public struct MediaDirectorySettingsSnapshot: Equatable, Sendable {
    public let revision: UInt64
    public let allowedBaseDirectories: [String]
    public let directories: [String]

    public init(revision: UInt64, allowedBaseDirectories: [String], directories: [String]) {
        self.revision = revision
        self.allowedBaseDirectories = allowedBaseDirectories
        self.directories = directories
    }
}

public struct MediaDirectoryChild: Equatable, Identifiable, Sendable {
    public let name: String
    public let path: String

    public var id: String { path }

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public struct MediaDirectoryChildrenPage: Equatable, Sendable {
    public let directories: [MediaDirectoryChild]
    public let nextAfterName: String?

    public init(directories: [MediaDirectoryChild], nextAfterName: String?) {
        self.directories = directories
        self.nextAfterName = nextAfterName
    }
}

public struct UpdateMediaDirectorySettingsRequest: Equatable, Sendable {
    public let directories: [String]
    public let expectedRevision: UInt64

    public init(directories: [String], expectedRevision: UInt64) {
        self.directories = directories
        self.expectedRevision = expectedRevision
    }
}

public struct CacheHealthStatus: Equatable, Sendable {
    public let state: String
    public let message: String
    public let checkedAt: Date?

    public init(state: String, message: String, checkedAt: Date?) {
        self.state = state
        self.message = message
        self.checkedAt = checkedAt
    }

    public var isServing: Bool {
        state.normalizedCacheProtocolName.removingHealthStatePrefix == "serving"
    }

    public var isDegraded: Bool {
        state.normalizedCacheProtocolName.removingHealthStatePrefix == "degraded"
    }

    public var isNotServing: Bool {
        state.normalizedCacheProtocolName.removingHealthStatePrefix == "notserving"
    }
}

public enum CacheServerCapability {
    public static let bilibiliCredentialStatus = "bilibiliCredentialStatus"
    public static let bilibiliCredentialProfiles = "bilibiliCredentialProfiles"
    public static let bilibiliLoginSessions = "bilibiliLoginSessions"
    public static let bilibiliResolve = "bilibiliResolve"
    public static let bilibiliTaskSelection = "bilibiliTaskSelection"
    public static let bilibiliResolutionV2 = "bilibiliResolutionV2"
    public static let bilibiliExecutionV2 = "bilibiliExecutionV2"
    public static let bilibiliPlaybackPolicy = "bilibiliPlaybackPolicy"
    public static let lanTranscoding = "lanTranscoding"
    public static let libraryItemDelete = "libraryItemDelete"
    public static let taskOutputV2 = "taskOutputV2"
    public static let resolverSettingsWrite = "resolverSettingsWrite"
    public static let mediaDirectorySettings = "mediaDirectorySettings"
    public static let mediaDirectoryFolderBrowsing = "mediaDirectoryFolderBrowsing"
    public static let bilibiliAccessKeyLogin = "bilibiliAccessKeyLogin"
    public static let bilibiliCredentialReadiness = "bilibiliCredentialReadiness"
    public static let hlsPlaybackReadiness = "hlsPlaybackReadiness"
    public static let hlsRenditionCatalog = "hlsRenditionCatalog"
    public static let hlsPlaybackContext = "hlsPlaybackContext"
    public static let hlsPlaybackReaderBinding = "hlsPlaybackReaderBinding"
    public static let bilibiliPgcBrowse = "bilibiliPgcBrowse"
    public static let bilibiliPgcCatalog = "bilibiliPgcCatalog"
    public static let bilibiliPgcSearch = "bilibiliPgcSearch"
    public static let localMediaBrowsing = "localMediaBrowsing"
}

public struct BilibiliPgcTitle: Equatable, Sendable {
    public let seasonID: UInt64
    public let title: String
    public let subtitle: String
    public let episodeID: UInt64?
    public let seasonType: UInt32

    public init(
        seasonID: UInt64,
        title: String,
        subtitle: String,
        episodeID: UInt64? = nil,
        seasonType: UInt32 = 0
    ) {
        self.seasonID = seasonID
        self.title = title
        self.subtitle = subtitle
        self.episodeID = episodeID
        self.seasonType = seasonType
    }

    public var isMovie: Bool {
        seasonType == 2
    }
}

public enum BilibiliPgcIndexKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case anime
    case movie
    case documentary
    case guochuang

    public var id: String { rawValue }
}

public enum BilibiliPgcIndexOrder: String, CaseIterable, Hashable, Identifiable, Sendable {
    case popular
    case recentlyUpdated
    case score
    case releaseDate
    case startDate
    case follow
    case danmaku

    public var id: String { rawValue }

    public var fallbackLabel: String {
        switch self {
        case .popular: "Popularity"
        case .recentlyUpdated: "Recently Updated"
        case .score: "Highest Rated"
        case .releaseDate: "Release Date"
        case .startDate: "Premiere Date"
        case .follow: "Most Followed"
        case .danmaku: "Most Danmaku"
        }
    }
}

public struct BilibiliPgcIndexQuery: Equatable, Sendable {
    public var order: BilibiliPgcIndexOrder
    public var filters: [String: String]

    public init(order: BilibiliPgcIndexOrder = .popular, filters: [String: String] = [:]) {
        self.order = order
        self.filters = filters.filter { !$0.value.isEmpty }
    }

    public func value(for field: String) -> String {
        filters[field] ?? ""
    }

    public mutating func setValue(_ value: String, for field: String) {
        if value.isEmpty {
            filters.removeValue(forKey: field)
        } else {
            filters[field] = value
        }
    }
}

public struct BilibiliPgcIndexFilters: Equatable, Sendable {
    public struct Option: Equatable, Hashable, Sendable {
        public let value: String
        public let label: String

        public init(value: String, label: String) {
            self.value = value
            self.label = label
        }
    }

    public struct Group: Equatable, Identifiable, Sendable {
        public var id: String { field }
        public let field: String
        public let label: String
        public let options: [Option]

        public init(field: String, label: String, options: [Option]) {
            self.field = field
            self.label = label
            self.options = options
        }
    }

    public struct OrderOption: Equatable, Hashable, Identifiable, Sendable {
        public var id: BilibiliPgcIndexOrder { order }
        public let order: BilibiliPgcIndexOrder
        public let label: String

        public init(order: BilibiliPgcIndexOrder, label: String) {
            self.order = order
            self.label = label
        }
    }

    public let groups: [Group]
    public let orders: [OrderOption]

    public init(groups: [Group], orders: [OrderOption]) {
        self.groups = groups
        self.orders = orders
    }
}

public struct BilibiliPgcIndexPage: Equatable, Sendable {
    public let titles: [BilibiliPgcTitle]
    public let nextPage: UInt32?

    public init(titles: [BilibiliPgcTitle], nextPage: UInt32?) {
        self.titles = titles
        self.nextPage = nextPage
    }
}

public enum BilibiliPgcSearchScope: String, CaseIterable, Hashable, Identifiable, Sendable {
    case all
    case anime
    case movie
    case documentary
    case filmAndTv

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All PGC"
        case .anime: "Anime"
        case .movie: "Movies"
        case .documentary: "Documentaries"
        case .filmAndTv: "Film & TV"
        }
    }
}

public struct BilibiliPgcSearchPage: Equatable, Sendable {
    public let titles: [BilibiliPgcTitle]
    public let nextPage: UInt32?
    public let total: UInt64

    public init(titles: [BilibiliPgcTitle], nextPage: UInt32?, total: UInt64 = 0) {
        self.titles = titles
        self.nextPage = nextPage
        self.total = total
    }
}

public enum BilibiliPgcCatalogError: LocalizedError, Equatable {
    case invalidPage
    case invalidFilter
    case invalidSearchQuery
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .invalidPage: "Bilibili returned an invalid catalog page. Try again or change filters."
        case .invalidFilter: "One or more selected filters are invalid for this catalog."
        case .invalidSearchQuery: "Enter a valid search keyword."
        case .unavailable: "The Bilibili PGC catalog is temporarily unavailable. Try again."
        }
    }
}

public struct BilibiliAnimeTimetableDay: Equatable, Sendable {
    public let date: String
    public let dateTimestamp: Int64
    public let isToday: Bool
    public let titles: [BilibiliPgcTitle]

    public init(date: String, dateTimestamp: Int64, isToday: Bool, titles: [BilibiliPgcTitle]) {
        self.date = date
        self.dateTimestamp = dateTimestamp
        self.isToday = isToday
        self.titles = titles
    }
}

public struct BilibiliMovieQuery: Equatable, Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case popular
        case recentlyUpdated
        case score
        case releaseDate
    }

    public var area: String
    public var genre: String
    public var releaseDate: String
    public var order: Order

    public init(area: String = "", genre: String = "", releaseDate: String = "", order: Order = .popular) {
        self.area = area
        self.genre = genre
        self.releaseDate = releaseDate
        self.order = order
    }
}

public struct BilibiliMovieFilters: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let value: String
        public let label: String

        public init(value: String, label: String) {
            self.value = value
            self.label = label
        }
    }

    public let areas: [Option]
    public let genres: [Option]
    public let releaseDates: [Option]

    public init(areas: [Option], genres: [Option], releaseDates: [Option]) {
        self.areas = areas
        self.genres = genres
        self.releaseDates = releaseDates
    }
}

public struct BilibiliMoviePage: Equatable, Sendable {
    public let titles: [BilibiliPgcTitle]
    public let nextPage: UInt32?

    public init(titles: [BilibiliPgcTitle], nextPage: UInt32?) {
        self.titles = titles
        self.nextPage = nextPage
    }
}

public enum BilibiliMovieCatalogError: LocalizedError {
    case invalidPage
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .invalidPage: "Bilibili returned an invalid movie page. Try again or change filters."
        case .unavailable: "The Bilibili movie catalog is temporarily unavailable. Try again."
        }
    }
}

public enum BilibiliCredentialReadiness: String, Equatable, Sendable {
    case unspecified
    case missing
    case checking
    case ready
    case loginRequired
    case unavailable
}

public struct BilibiliCredentialProfile: Equatable, Sendable {
    public let id: String
    public let isDefault: Bool
    public let isActive: Bool
    public let hasWebCookie: Bool
    public let hasAccessKey: Bool
    public let hasTVAccessKey: Bool

    public init(
        id: String,
        isDefault: Bool,
        isActive: Bool,
        hasWebCookie: Bool,
        hasAccessKey: Bool,
        hasTVAccessKey: Bool
    ) {
        self.id = id
        self.isDefault = isDefault
        self.isActive = isActive
        self.hasWebCookie = hasWebCookie
        self.hasAccessKey = hasAccessKey
        self.hasTVAccessKey = hasTVAccessKey
    }
}

public struct BilibiliCredentialProfilesSummary: Equatable, Sendable {
    public let profiles: [BilibiliCredentialProfile]
    public let activeProfileID: String
    public let defaultProfileID: String
    public let checkedAt: Date?

    public init(
        profiles: [BilibiliCredentialProfile],
        activeProfileID: String,
        defaultProfileID: String,
        checkedAt: Date?
    ) {
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.defaultProfileID = defaultProfileID
        self.checkedAt = checkedAt
    }
}

public struct BilibiliCredentialStatus: Equatable, Sendable {
    public let state: String
    public let message: String
    public let credentialPathConfigured: Bool
    public let credentialFileLoaded: Bool
    public let hasWebCookie: Bool
    public let hasAccessKey: Bool
    public let hasTVAccessKey: Bool
    public let restrictedArea: String
    public let restrictedPlayURLProxyCount: UInt32
    public let restrictedAPIProxyCount: UInt32
    public let checkedAt: Date?
    public let activeProfileID: String
    public let defaultProfileID: String
    public let profileCount: UInt32
    public let profiles: [BilibiliCredentialProfile]
    public let webCookieReadiness: BilibiliCredentialReadiness
    public let accessKeyReadiness: BilibiliCredentialReadiness

    public init(
        state: String,
        message: String,
        credentialPathConfigured: Bool,
        credentialFileLoaded: Bool,
        hasWebCookie: Bool,
        hasAccessKey: Bool,
        hasTVAccessKey: Bool,
        restrictedArea: String,
        restrictedPlayURLProxyCount: UInt32,
        restrictedAPIProxyCount: UInt32,
        checkedAt: Date?,
        activeProfileID: String = "",
        defaultProfileID: String = "",
        profileCount: UInt32 = 0,
        profiles: [BilibiliCredentialProfile] = [],
        webCookieReadiness: BilibiliCredentialReadiness = .unspecified,
        accessKeyReadiness: BilibiliCredentialReadiness = .unspecified
    ) {
        self.state = state
        self.message = message
        self.credentialPathConfigured = credentialPathConfigured
        self.credentialFileLoaded = credentialFileLoaded
        self.hasWebCookie = hasWebCookie
        self.hasAccessKey = hasAccessKey
        self.hasTVAccessKey = hasTVAccessKey
        self.restrictedArea = restrictedArea
        self.restrictedPlayURLProxyCount = restrictedPlayURLProxyCount
        self.restrictedAPIProxyCount = restrictedAPIProxyCount
        self.checkedAt = checkedAt
        self.activeProfileID = activeProfileID
        self.defaultProfileID = defaultProfileID
        self.profileCount = profileCount
        self.profiles = profiles
        self.webCookieReadiness = webCookieReadiness
        self.accessKeyReadiness = accessKeyReadiness
    }
}

public enum BilibiliLoginMethod: String, Equatable, Sendable {
    case webQR
    case accessKeyBrowser
}

public struct BilibiliLoginSession: Equatable, Sendable {
    public let id: String
    public let profileID: String
    public let method: String
    public let state: String
    public let message: String
    public let verificationURI: String
    public let createdAt: Date?
    public let expiresAt: Date?

    public init(
        id: String,
        profileID: String,
        method: String,
        state: String,
        message: String,
        verificationURI: String,
        createdAt: Date?,
        expiresAt: Date?
    ) {
        self.id = id
        self.profileID = profileID
        self.method = method
        self.state = state
        self.message = message
        self.verificationURI = verificationURI
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public struct CacheRoot: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let kind: String
    public let path: String
    public let writable: Bool
    public let freeBytes: Int64
    public let totalBytes: Int64
    public let localMediaLabel: String?

    public init(
        id: String,
        label: String,
        kind: String,
        path: String,
        writable: Bool,
        freeBytes: Int64,
        totalBytes: Int64,
        localMediaLabel: String? = nil
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.path = path
        self.writable = writable
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
        self.localMediaLabel = localMediaLabel
    }

    public var displayLabel: String {
        label.isEmpty ? id : label
    }

    public var accessLabel: String {
        writable ? "Writable" : "Read only"
    }

    public var capacityLabel: String {
        guard totalBytes > 0 else {
            return accessLabel
        }

        let free = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(free) free of \(total)"
    }
}

public struct HLSCacheStatus: Equatable, Sendable {
    public let evictionEnabled: Bool
    public let maxBytes: Int64
    public let highWatermarkPercent: Int
    public let lowWatermarkPercent: Int
    public let highWatermarkBytes: Int64
    public let lowWatermarkBytes: Int64
    public let usedBytes: Int64
    public let completedSessionCount: Int
    public let lastEviction: HLSCacheEvictionSummary?
    public let weakNetwork: HLSWeakNetworkStatus?
    public let transcoding: LanTranscodingStatus?
    public let playback: HLSPlaybackProgressStatus?

    public init(
        evictionEnabled: Bool,
        maxBytes: Int64,
        highWatermarkPercent: Int,
        lowWatermarkPercent: Int,
        highWatermarkBytes: Int64,
        lowWatermarkBytes: Int64,
        usedBytes: Int64,
        completedSessionCount: Int,
        lastEviction: HLSCacheEvictionSummary?,
        weakNetwork: HLSWeakNetworkStatus? = nil,
        transcoding: LanTranscodingStatus? = nil,
        playback: HLSPlaybackProgressStatus? = nil
    ) {
        self.evictionEnabled = evictionEnabled
        self.maxBytes = maxBytes
        self.highWatermarkPercent = highWatermarkPercent
        self.lowWatermarkPercent = lowWatermarkPercent
        self.highWatermarkBytes = highWatermarkBytes
        self.lowWatermarkBytes = lowWatermarkBytes
        self.usedBytes = usedBytes
        self.completedSessionCount = completedSessionCount
        self.lastEviction = lastEviction
        self.weakNetwork = weakNetwork
        self.transcoding = transcoding
        self.playback = playback
    }
}

public enum PlaybackProgressIntent: String, Equatable, Sendable {
    case started
    case playing
    case seek
    case paused
    case stopped
}

public struct PlaybackProgressReport: Equatable, Sendable {
    public let playbackURI: String
    public let libraryItemID: String
    public let variantID: String
    public let positionSeconds: Double
    public let durationSeconds: Double?
    public let intent: PlaybackProgressIntent

    public init(
        playbackURI: String,
        libraryItemID: String = "",
        variantID: String = "",
        positionSeconds: Double,
        durationSeconds: Double? = nil,
        intent: PlaybackProgressIntent
    ) {
        self.playbackURI = playbackURI
        self.libraryItemID = libraryItemID
        self.variantID = variantID
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.intent = intent
    }
}

public struct PlaybackProgressReportResult: Equatable, Sendable {
    public let accepted: Bool
    public let sessionID: String
    public let message: String

    public init(accepted: Bool, sessionID: String, message: String) {
        self.accepted = accepted
        self.sessionID = sessionID
        self.message = message
    }
}

public struct HLSPlaybackProgressStatus: Equatable, Sendable {
    private static let maximumFormattedPlaybackSeconds = 100 * 365 * 24 * 60 * 60

    public let state: String
    public let message: String
    public let sessionID: String
    public let libraryItemID: String
    public let variantID: String
    public let playbackURI: String
    public let positionSeconds: Double
    public let durationSeconds: Double?
    public let lastIntent: String
    public let updatedAt: Date?

    public init(
        state: String,
        message: String,
        sessionID: String,
        libraryItemID: String,
        variantID: String,
        playbackURI: String,
        positionSeconds: Double,
        durationSeconds: Double?,
        lastIntent: String,
        updatedAt: Date?
    ) {
        self.state = state
        self.message = message
        self.sessionID = sessionID
        self.libraryItemID = libraryItemID
        self.variantID = variantID
        self.playbackURI = playbackURI
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.lastIntent = lastIntent
        self.updatedAt = updatedAt
    }

    public var isActive: Bool {
        state.normalizedCacheProtocolName.removingPlaybackActivityStatePrefix == "active"
    }

    public var isRecentlyStopped: Bool {
        state.normalizedCacheProtocolName.removingPlaybackActivityStatePrefix == "recentlystopped"
    }

    public var positionLabel: String? {
        guard positionSeconds.isFinite, positionSeconds >= 0 else {
            return nil
        }

        guard let current = Self.formattedPlaybackTime(positionSeconds) else {
            return nil
        }
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else {
            return current
        }

        guard let duration = Self.formattedPlaybackTime(durationSeconds) else {
            return current
        }

        return "\(current) of \(duration)"
    }

    private static func formattedPlaybackTime(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds <= Double(maximumFormattedPlaybackSeconds) else {
            return nil
        }

        let roundedSeconds = max(0, Int(seconds.rounded()))
        let hours = roundedSeconds / 3_600
        let minutes = (roundedSeconds % 3_600) / 60
        let seconds = roundedSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }

        return String(format: "%d:%02d", minutes, seconds)
    }
}

public struct LanTranscodingStatus: Equatable, Sendable {
    public let enabled: Bool
    public let state: String
    public let message: String
    public let profileID: String
    public let targetContainer: String
    public let targetVideoCodec: String
    public let targetAudioCodec: String
    public let maxConcurrentJobs: Int
    public let activeJobCount: Int

    public init(
        enabled: Bool,
        state: String,
        message: String,
        profileID: String,
        targetContainer: String,
        targetVideoCodec: String,
        targetAudioCodec: String,
        maxConcurrentJobs: Int,
        activeJobCount: Int
    ) {
        self.enabled = enabled
        self.state = state
        self.message = message
        self.profileID = profileID
        self.targetContainer = targetContainer
        self.targetVideoCodec = targetVideoCodec
        self.targetAudioCodec = targetAudioCodec
        self.maxConcurrentJobs = maxConcurrentJobs
        self.activeJobCount = activeJobCount
    }
}

public struct HLSWeakNetworkStatus: Equatable, Sendable {
    public let state: String
    public let message: String
    public let degradedSessionCount: Int
    public let unhealthyVariantCount: Int
    public let retryingVariantCount: Int
    public let cacheOnlySessionCount: Int
    public let lastChangedAt: Date?

    public init(
        state: String,
        message: String,
        degradedSessionCount: Int,
        unhealthyVariantCount: Int,
        retryingVariantCount: Int,
        cacheOnlySessionCount: Int,
        lastChangedAt: Date?
    ) {
        self.state = state
        self.message = message
        self.degradedSessionCount = degradedSessionCount
        self.unhealthyVariantCount = unhealthyVariantCount
        self.retryingVariantCount = retryingVariantCount
        self.cacheOnlySessionCount = cacheOnlySessionCount
        self.lastChangedAt = lastChangedAt
    }

    public var isActive: Bool {
        switch stateKind {
        case "", "unspecified", "normal":
            false
        default:
            true
        }
    }

    public var stateKind: String {
        state.normalizedCacheProtocolName.removingWeakNetworkStatePrefix
    }

    public var isRetrying: Bool {
        stateKind == "retrying"
    }

    public var isVariantDowngraded: Bool {
        stateKind == "degraded"
    }

    public var isCacheOnly: Bool {
        stateKind == "cacheonly"
    }

    public var isUpstreamFailed: Bool {
        stateKind == "upstreamfailed"
    }
}

public struct HLSCacheEvictionSummary: Equatable, Sendable {
    public let reason: String
    public let startedUsedBytes: Int64
    public let finishedUsedBytes: Int64
    public let targetUsedBytes: Int64
    public let projectedAddedBytes: Int64
    public let evictedBytes: Int64
    public let evictedSessionIDs: [String]
    public let targetReached: Bool
    public let completedAt: Date?

    public init(
        reason: String,
        startedUsedBytes: Int64,
        finishedUsedBytes: Int64,
        targetUsedBytes: Int64,
        projectedAddedBytes: Int64,
        evictedBytes: Int64,
        evictedSessionIDs: [String],
        targetReached: Bool,
        completedAt: Date?
    ) {
        self.reason = reason
        self.startedUsedBytes = startedUsedBytes
        self.finishedUsedBytes = finishedUsedBytes
        self.targetUsedBytes = targetUsedBytes
        self.projectedAddedBytes = projectedAddedBytes
        self.evictedBytes = evictedBytes
        self.evictedSessionIDs = evictedSessionIDs
        self.targetReached = targetReached
        self.completedAt = completedAt
    }
}

public struct CacheLibraryItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let source: String
    public let sourceID: String
    public let posterURI: String
    public let variants: [CacheMediaVariant]
    public let readOnly: Bool

    public init(
        id: String,
        title: String,
        subtitle: String,
        source: String,
        sourceID: String,
        posterURI: String,
        variants: [CacheMediaVariant],
        readOnly: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.source = source
        self.sourceID = sourceID
        self.posterURI = posterURI
        self.variants = variants
        self.readOnly = readOnly
    }

    public var displayTitle: String {
        title.isEmpty ? id : title
    }

    public var primaryVariant: CacheMediaVariant? {
        for variant in variants {
            let id = variant.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && variant.isPlayableByTVOSClient {
                return variant
            }
        }

        return nil
    }

    public var primaryVariantID: String? {
        primaryVariant?.id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasPlayableVariant: Bool {
        primaryVariantID != nil
    }

    public var isOfflineHLSCache: Bool {
        source.normalizedCacheProtocolName.removingLibrarySourcePrefix == "bilibili"
            && primaryVariant?.isHLS == true
    }

    public var availabilityLabel: String {
        if isOfflineHLSCache {
            return "Offline HLS"
        }

        switch source.normalizedCacheProtocolName.removingLibrarySourcePrefix {
        case "localcache":
            return "LAN file"
        case "mountedsmb":
            return "Mounted SMB"
        case "bilibili":
            return "Bilibili"
        default:
            return source
        }
    }

    public var availabilitySystemImage: String {
        if isOfflineHLSCache {
            return "externaldrive.fill.badge.checkmark"
        }

        switch source.normalizedCacheProtocolName.removingLibrarySourcePrefix {
        case "localcache":
            return "internaldrive"
        case "mountedsmb":
            return "network"
        case "bilibili":
            return "play.tv"
        default:
            return hasPlayableVariant ? "play.rectangle" : "xmark.octagon"
        }
    }
}

public struct CacheMediaVariant: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let playbackProtocol: String
    public let container: String
    public let videoCodec: String
    public let audioCodec: String
    public let width: Int
    public let height: Int
    public let bitrate: Int64
    public let sizeBytes: Int64

    public init(
        id: String,
        label: String,
        playbackProtocol: String,
        container: String,
        videoCodec: String,
        audioCodec: String,
        width: Int,
        height: Int,
        bitrate: Int64,
        sizeBytes: Int64
    ) {
        self.id = id
        self.label = label
        self.playbackProtocol = playbackProtocol
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.sizeBytes = sizeBytes
    }

    public var displayLabel: String {
        if !label.isEmpty {
            return label
        }

        if width > 0 && height > 0 {
            return "\(width)x\(height)"
        }

        return id
    }

    public var isPlayableByTVOSClient: Bool {
        CachePlaybackProtocolSupport.isPlayable(playbackProtocol)
    }

    public var isHLS: Bool {
        playbackProtocol.normalizedCacheProtocolName.removingPlaybackProtocolPrefix == "hls"
    }
}

public struct CachePlaybackSource: Equatable, Sendable {
    public let itemID: String
    public let variantID: String
    public let playbackProtocol: String
    public let uri: String

    public init(itemID: String, variantID: String, playbackProtocol: String, uri: String) {
        self.itemID = itemID
        self.variantID = variantID
        self.playbackProtocol = playbackProtocol
        self.uri = uri
    }

    public var isPlayableByTVOSClient: Bool {
        CachePlaybackProtocolSupport.isPlayable(playbackProtocol)
    }

    public var explicitHTTPURL: URL? {
        let trimmedURI = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let components = URLComponents(string: trimmedURI),
            let scheme = components.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            let host = components.host,
            !host.isEmpty,
            let url = components.url
        else {
            return nil
        }

        return url
    }
}

public enum BilibiliTranscodingPreference: String, CaseIterable, Equatable, Hashable, Sendable {
    case auto
    case never
    case force
}

public enum BilibiliCompatibleVariantPreference: String, CaseIterable, Equatable, Hashable, Sendable {
    case preferCompatible
    case preferRequested
}

public enum BilibiliWeakNetworkPreference: String, CaseIterable, Equatable, Hashable, Sendable {
    case adaptive
    case holdDowngrade
    case avPlayerManaged
}

public struct BilibiliPlaybackPolicy: Equatable, Sendable {
    public static let `default` = Self()

    public let transcodingPreference: BilibiliTranscodingPreference
    public let compatibleVariantPreference: BilibiliCompatibleVariantPreference
    public let weakNetworkPreference: BilibiliWeakNetworkPreference

    public init(
        transcodingPreference: BilibiliTranscodingPreference = .auto,
        compatibleVariantPreference: BilibiliCompatibleVariantPreference = .preferCompatible,
        weakNetworkPreference: BilibiliWeakNetworkPreference = .adaptive
    ) {
        self.transcodingPreference = transcodingPreference
        self.compatibleVariantPreference = compatibleVariantPreference
        self.weakNetworkPreference = weakNetworkPreference
    }

    public var isDefault: Bool {
        self == Self.default
    }
}

public struct BilibiliPlaybackTaskOptions: Equatable, Sendable {
    public let qualityPreference: String
    public let encodingPreference: String
    public let audioLanguagePreference: String
    public let preferTVAPI: Bool
    public let playbackPolicy: BilibiliPlaybackPolicy

    public init(
        qualityPreference: String = "",
        encodingPreference: String = "",
        audioLanguagePreference: String = "",
        preferTVAPI: Bool = false,
        playbackPolicy: BilibiliPlaybackPolicy = .default
    ) {
        self.qualityPreference = qualityPreference
        self.encodingPreference = encodingPreference
        self.audioLanguagePreference = audioLanguagePreference
        self.preferTVAPI = preferTVAPI
        self.playbackPolicy = playbackPolicy
    }
}

public enum BilibiliAPIMode: Equatable, Sendable {
    case unspecified
    case web
    case tv
    case app
    case unknown(Int)
}

public struct BilibiliRequestContext: Equatable, Sendable {
    public static let `default` = Self()

    public let apiMode: BilibiliAPIMode
    public let credentialProfileID: String

    public init(
        apiMode: BilibiliAPIMode = .unspecified,
        credentialProfileID: String = ""
    ) {
        self.apiMode = apiMode
        self.credentialProfileID = credentialProfileID
    }

    public var isDefault: Bool {
        self == Self.default
    }
}

public enum BilibiliVideoCodec: Equatable, Sendable {
    case unspecified
    case auto
    case h264
    case hevc
    case av1
    case unknown(Int)
}

public struct BilibiliPlaybackSpec: Equatable, Sendable {
    public let qualityQN: UInt32
    public let codec: BilibiliVideoCodec
    public let audioLanguage: String
    public let policy: BilibiliPlaybackPolicy

    public init(
        qualityQN: UInt32 = 0,
        codec: BilibiliVideoCodec = .unspecified,
        audioLanguage: String = "",
        policy: BilibiliPlaybackPolicy = .default
    ) {
        self.qualityQN = qualityQN
        self.codec = codec
        self.audioLanguage = audioLanguage
        self.policy = policy
    }
}

public enum BilibiliSubtitleAIPolicy: String, CaseIterable, Equatable, Hashable, Sendable {
    case unspecified
    case include
    case preferNonAI
    case excludeAI
    case onlyAI
}

public enum BilibiliDanmakuFormat: String, CaseIterable, Equatable, Hashable, Sendable {
    case xml
    case ass
}

public enum BilibiliDownloadMode: Equatable, Sendable {
    case unspecified
    case all
    case videoOnly
    case audioOnly
    case subtitleOnly
    case danmakuOnly
    case coverOnly
    case unknown(Int)
}

public struct BilibiliDownloadSpec: Equatable, Sendable {
    public let qualityQN: UInt32
    public let audioLanguage: String
    public let mode: BilibiliDownloadMode
    public let downloadSubtitles: Bool
    public let subtitleAIPolicy: BilibiliSubtitleAIPolicy
    public let downloadDanmaku: Bool
    public let danmakuFormats: [BilibiliDanmakuFormat]
    public let downloadCover: Bool

    public init(
        qualityQN: UInt32 = 0,
        audioLanguage: String = "",
        mode: BilibiliDownloadMode = .unspecified,
        downloadSubtitles: Bool = false,
        subtitleAIPolicy: BilibiliSubtitleAIPolicy = .unspecified,
        downloadDanmaku: Bool = false,
        danmakuFormats: [BilibiliDanmakuFormat] = [],
        downloadCover: Bool = false
    ) {
        self.qualityQN = qualityQN
        self.audioLanguage = audioLanguage
        self.mode = mode
        self.downloadSubtitles = downloadSubtitles
        self.subtitleAIPolicy = subtitleAIPolicy
        self.downloadDanmaku = downloadDanmaku
        self.danmakuFormats = danmakuFormats
        self.downloadCover = downloadCover
    }
}

public enum BilibiliTaskExecution: Equatable, Sendable {
    case playback(BilibiliPlaybackSpec)
    case download(BilibiliDownloadSpec)
}

public struct BilibiliDownloadTaskOptions: Equatable, Sendable {
    public let qualityPreference: String
    public let encodingPreference: String
    public let audioLanguagePreference: String
    public let preferTVAPI: Bool
    public let downloadSubtitles: Bool
    public let downloadDanmaku: Bool
    public let downloadCover: Bool
    public let subtitleAIPolicy: BilibiliSubtitleAIPolicy
    public let danmakuFormats: [BilibiliDanmakuFormat]
    public let downloadMode: BilibiliDownloadMode

    public init(
        qualityPreference: String = "",
        encodingPreference: String = "",
        audioLanguagePreference: String = "",
        preferTVAPI: Bool = false,
        downloadSubtitles: Bool = false,
        downloadDanmaku: Bool = false,
        downloadCover: Bool = false,
        subtitleAIPolicy: BilibiliSubtitleAIPolicy = .unspecified,
        danmakuFormats: [BilibiliDanmakuFormat] = [],
        downloadMode: BilibiliDownloadMode = .unspecified
    ) {
        self.qualityPreference = qualityPreference
        self.encodingPreference = encodingPreference
        self.audioLanguagePreference = audioLanguagePreference
        self.preferTVAPI = preferTVAPI
        self.downloadSubtitles = downloadSubtitles
        self.downloadDanmaku = downloadDanmaku
        self.downloadCover = downloadCover
        self.subtitleAIPolicy = subtitleAIPolicy
        self.danmakuFormats = danmakuFormats
        self.downloadMode = downloadMode
    }
}

public enum BilibiliContentKind: Equatable, Sendable {
    case unspecified
    case videoPage
    case seasonEpisode
    case collectionItem
    case unknown(Int)
}

public struct BilibiliContentIdentity: Equatable, Sendable {
    public let kind: BilibiliContentKind
    public let aid: UInt64
    public let bvid: String
    public let cid: UInt64
    public let epid: UInt64

    public init(
        kind: BilibiliContentKind,
        aid: UInt64,
        bvid: String,
        cid: UInt64,
        epid: UInt64
    ) {
        self.kind = kind
        self.aid = aid
        self.bvid = bvid
        self.cid = cid
        self.epid = epid
    }
}

public struct BilibiliResolveResult: Equatable, Sendable {
    public let source: String
    public let title: String
    public let sourceKind: String
    public let candidates: [BilibiliResolvedCandidate]
    public let defaultSelectionID: String
    public let candidatesTruncated: Bool

    public init(
        source: String,
        title: String,
        sourceKind: String,
        candidates: [BilibiliResolvedCandidate],
        defaultSelectionID: String
    ) {
        self.init(
            source: source,
            title: title,
            sourceKind: sourceKind,
            candidates: candidates,
            defaultSelectionID: defaultSelectionID,
            candidatesTruncated: false
        )
    }

    public init(
        source: String,
        title: String,
        sourceKind: String,
        candidates: [BilibiliResolvedCandidate],
        defaultSelectionID: String,
        candidatesTruncated: Bool
    ) {
        self.source = source
        self.title = title
        self.sourceKind = sourceKind
        self.candidates = candidates
        self.defaultSelectionID = defaultSelectionID
        self.candidatesTruncated = candidatesTruncated
    }

    public var requiresSelection: Bool {
        candidates.count > 1
    }
}

public struct BilibiliResolvedCandidate: Identifiable, Equatable, Sendable {
    public var id: String { selectionID }

    public let selectionID: String
    public let title: String
    public let subtitle: String
    public let sourceKind: String
    public let contentID: String
    public let index: Int
    public let durationSeconds: Int64
    public let coverURI: String

    public init(
        selectionID: String,
        title: String,
        subtitle: String,
        sourceKind: String,
        contentID: String,
        index: Int,
        durationSeconds: Int64,
        coverURI: String
    ) {
        self.selectionID = selectionID
        self.title = title
        self.subtitle = subtitle
        self.sourceKind = sourceKind
        self.contentID = contentID
        self.index = index
        self.durationSeconds = durationSeconds
        self.coverURI = coverURI
    }
}

public struct BilibiliResolutionSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let source: String
    public let title: String
    public let sourceKind: String
    public let createdAt: Date?
    public let expiresAt: Date?
    public let defaultCandidateToken: String
    public let context: BilibiliRequestContext
    public let candidatesTruncated: Bool

    public init(
        id: String,
        source: String,
        title: String,
        sourceKind: String,
        createdAt: Date?,
        expiresAt: Date?,
        defaultCandidateToken: String,
        context: BilibiliRequestContext = .default,
        candidatesTruncated: Bool = false
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.sourceKind = sourceKind
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.defaultCandidateToken = defaultCandidateToken
        self.context = context
        self.candidatesTruncated = candidatesTruncated
    }
}

public struct BilibiliResolutionCandidate: Identifiable, Equatable, Sendable {
    public var id: String { candidateToken }

    public let candidateToken: String
    public let title: String
    public let subtitle: String
    public let sourceKind: String
    public let identity: BilibiliContentIdentity
    public let index: Int
    public let durationSeconds: Int64

    public init(
        candidateToken: String,
        title: String,
        subtitle: String,
        sourceKind: String,
        identity: BilibiliContentIdentity,
        index: Int,
        durationSeconds: Int64
    ) {
        self.candidateToken = candidateToken
        self.title = title
        self.subtitle = subtitle
        self.sourceKind = sourceKind
        self.identity = identity
        self.index = index
        self.durationSeconds = durationSeconds
    }
}

public struct BilibiliResolutionPage: Equatable, Sendable {
    public let session: BilibiliResolutionSession
    public let candidates: [BilibiliResolutionCandidate]
    public let pageInfo: CachePageInfo

    public init(
        session: BilibiliResolutionSession,
        candidates: [BilibiliResolutionCandidate],
        pageInfo: CachePageInfo
    ) {
        self.session = session
        self.candidates = candidates
        self.pageInfo = pageInfo
    }

    public var totalSize: UInt64 { pageInfo.totalSize }
    public var nextPageToken: String { pageInfo.nextPageToken }
    public var snapshotID: String { pageInfo.snapshotID }
    public var hasMoreCandidates: Bool { pageInfo.hasMoreItems }
}

public enum BilibiliResolutionSelection: Equatable, Sendable {
    case single(candidateToken: String)
    case multiple(candidateTokens: [String])
    case range(startCandidateToken: String, endCandidateToken: String)
    case all
}

public enum HlsCacheFillState: String, Equatable, Sendable {
    case unspecified
    case queued
    case filling
    case preempted
    case retrying
    case blockedQuota
    case completed
    case sourceUnavailable
    case failed
    case cancelled
}

public enum HlsCacheFillFailureKind: String, Equatable, Sendable {
    case unspecified
    case safety
    case persistence
    case network
    case sourceUnavailable
}

public struct HlsCacheFillStatus: Equatable, Sendable {
    public let state: HlsCacheFillState
    public let failureKind: HlsCacheFillFailureKind
    public let completedBytes: UInt64
    public let totalBytes: UInt64
    public let totalBytesKnown: Bool
    public let representationID: String
    public let message: String

    public init(
        state: HlsCacheFillState,
        failureKind: HlsCacheFillFailureKind = .unspecified,
        completedBytes: UInt64 = 0,
        totalBytes: UInt64 = 0,
        totalBytesKnown: Bool = false,
        representationID: String = "",
        message: String = ""
    ) {
        self.state = state
        self.failureKind = failureKind
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.totalBytesKnown = totalBytesKnown
        self.representationID = representationID
        self.message = message
    }

    public var progressFraction: Double? {
        guard totalBytesKnown, totalBytes > 0 else {
            return nil
        }

        let fraction = Double(completedBytes) / Double(totalBytes)
        guard fraction.isFinite else {
            return nil
        }
        return min(max(fraction, 0), 1)
    }

    public var progressBytes: UInt64? {
        guard totalBytesKnown, totalBytes > 0 else {
            return nil
        }
        return min(completedBytes, totalBytes)
    }

    public var progressPercentLabel: String? {
        guard let progressFraction else {
            return nil
        }

        return "\(Int((progressFraction * 100).rounded()))%"
    }

    public var displayLabel: String {
        switch state {
        case .unspecified:
            return "Offline fill status unavailable"
        case .queued:
            return "Offline fill queued"
        case .filling:
            return "Filling offline cache"
        case .preempted:
            return "Offline fill paused"
        case .retrying:
            return "Retrying offline cache"
        case .blockedQuota:
            return "Quota blocked; playable online"
        case .completed:
            return "Offline ready"
        case .sourceUnavailable:
            return "Source unavailable; playable online"
        case .failed:
            return failureKind == .network
                ? "Network issue; cache may be partial"
                : "Cache failed; playable online"
        case .cancelled:
            return "Offline fill cancelled"
        }
    }

    public var systemImage: String {
        switch state {
        case .unspecified:
            return "questionmark.circle"
        case .queued:
            return "clock"
        case .filling:
            return "arrow.down.circle"
        case .preempted:
            return "pause.circle"
        case .retrying:
            return "arrow.clockwise.circle"
        case .blockedQuota:
            return "externaldrive.badge.xmark"
        case .completed:
            return "externaldrive.fill.badge.checkmark"
        case .sourceUnavailable:
            return "wifi.slash"
        case .failed:
            return failureKind == .network ? "wifi.slash" : "exclamationmark.triangle"
        case .cancelled:
            return "xmark.circle"
        }
    }
}

public struct BilibiliTaskSelection: Equatable, Sendable {
    public let mode: String
    public let selectionIDs: [String]
    public let rangeStartIndex: Int
    public let rangeEndIndex: Int

    public init(
        mode: String,
        selectionIDs: [String] = [],
        rangeStartIndex: Int = 0,
        rangeEndIndex: Int = 0
    ) {
        self.mode = mode
        self.selectionIDs = selectionIDs
        self.rangeStartIndex = rangeStartIndex
        self.rangeEndIndex = rangeEndIndex
    }
}

public struct BilibiliTaskResultItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let selectionID: String
    public let title: String
    public let subtitle: String
    public let sourceKind: String
    public let contentID: String
    public let index: Int
    public let state: String
    public let message: String
    public let libraryItemID: String
    public let playbackSource: CachePlaybackSource?
    public let playbackSession: CacheBilibiliPlaybackSession?
    public let identity: BilibiliContentIdentity?
    public let hlsCacheFillStatus: HlsCacheFillStatus?

    public init(
        id: String,
        selectionID: String,
        title: String,
        subtitle: String,
        sourceKind: String,
        contentID: String,
        index: Int,
        state: String,
        message: String,
        libraryItemID: String,
        playbackSource: CachePlaybackSource? = nil,
        playbackSession: CacheBilibiliPlaybackSession? = nil,
        identity: BilibiliContentIdentity? = nil,
        hlsCacheFillStatus: HlsCacheFillStatus? = nil
    ) {
        self.id = id
        self.selectionID = selectionID
        self.title = title
        self.subtitle = subtitle
        self.sourceKind = sourceKind
        self.contentID = contentID
        self.index = index
        self.state = state
        self.message = message
        self.libraryItemID = libraryItemID
        self.playbackSource = playbackSource
        self.playbackSession = playbackSession
        self.identity = identity
        self.hlsCacheFillStatus = hlsCacheFillStatus
    }
}

public struct CacheTaskOutputSummary: Equatable, Sendable {
    public let revision: UInt64
    public let resultCount: UInt64
    public let terminalResultCount: UInt64
    public let successfulResultCount: UInt64
    public let failedResultCount: UInt64
    public let cancelledResultCount: UInt64
    public let availableArtifactCount: UInt64
    public let primaryResultID: String

    public init(
        revision: UInt64,
        resultCount: UInt64,
        terminalResultCount: UInt64,
        successfulResultCount: UInt64,
        failedResultCount: UInt64,
        cancelledResultCount: UInt64,
        availableArtifactCount: UInt64,
        primaryResultID: String
    ) {
        self.revision = revision
        self.resultCount = resultCount
        self.terminalResultCount = terminalResultCount
        self.successfulResultCount = successfulResultCount
        self.failedResultCount = failedResultCount
        self.cancelledResultCount = cancelledResultCount
        self.availableArtifactCount = availableArtifactCount
        self.primaryResultID = primaryResultID
    }
}

public struct CacheTaskResultProgress: Equatable, Sendable {
    public let fraction: Double
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let totalBytesKnown: Bool
    public let phase: String
    public let message: String

    public init(
        fraction: Double,
        completedBytes: Int64,
        totalBytes: Int64,
        totalBytesKnown: Bool,
        phase: String,
        message: String
    ) {
        self.fraction = fraction
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.totalBytesKnown = totalBytesKnown
        self.phase = phase
        self.message = message
    }
}

public struct CacheTaskProblem: Equatable, Sendable {
    public let category: String
    public let code: String
    public let message: String
    public let retryable: Bool

    public init(category: String, code: String, message: String, retryable: Bool) {
        self.category = category
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct CacheResourceReference: Identifiable, Equatable, Sendable {
    public let id: String
    public let uri: String
    public let contentType: String
    public let sizeBytes: Int64
    public let sizeKnown: Bool
    public let supportsByteRanges: Bool
    public let etag: String
    public let expiresAt: Date?

    public init(
        id: String,
        uri: String,
        contentType: String,
        sizeBytes: Int64,
        sizeKnown: Bool,
        supportsByteRanges: Bool,
        etag: String,
        expiresAt: Date?
    ) {
        self.id = id
        self.uri = uri
        self.contentType = contentType
        self.sizeBytes = sizeBytes
        self.sizeKnown = sizeKnown
        self.supportsByteRanges = supportsByteRanges
        self.etag = etag
        self.expiresAt = expiresAt
    }
}

public struct CacheTaskResultSubject: Equatable, Sendable {
    public let provider: String
    public let kind: String
    public let id: String
    public let index: UInt32

    public init(provider: String, kind: String, id: String, index: UInt32) {
        self.provider = provider
        self.kind = kind
        self.id = id
        self.index = index
    }
}

public struct BilibiliTaskResultDetails: Equatable, Sendable {
    public let identity: BilibiliContentIdentity?
    public let playbackSession: CacheBilibiliPlaybackSession?
    public let hlsCacheFillStatus: HlsCacheFillStatus?

    public init(
        identity: BilibiliContentIdentity?,
        playbackSession: CacheBilibiliPlaybackSession?,
        hlsCacheFillStatus: HlsCacheFillStatus? = nil
    ) {
        self.identity = identity
        self.playbackSession = playbackSession
        self.hlsCacheFillStatus = hlsCacheFillStatus
    }
}

public enum CacheTaskResultProviderDetails: Equatable, Sendable {
    case bilibili(BilibiliTaskResultDetails)
}

public struct CacheTaskArtifact: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let state: String
    public let title: String
    public let format: String
    public let languageTag: String
    public let isAIGenerated: Bool
    public let resource: CacheResourceReference?
    public let problem: CacheTaskProblem?
    public let libraryItemID: String

    public init(
        id: String,
        kind: String,
        state: String,
        title: String,
        format: String,
        languageTag: String,
        isAIGenerated: Bool,
        resource: CacheResourceReference?,
        problem: CacheTaskProblem?,
        libraryItemID: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.state = state
        self.title = title
        self.format = format
        self.languageTag = languageTag
        self.isAIGenerated = isAIGenerated
        self.resource = resource
        self.problem = problem
        self.libraryItemID = libraryItemID
    }
}

public struct CacheTaskResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let state: String
    public let title: String
    public let subtitle: String
    public let progress: CacheTaskResultProgress?
    public let problem: CacheTaskProblem?
    public let libraryItemID: String
    public let playbackSource: CachePlaybackSource?
    public let artifacts: [CacheTaskArtifact]
    public let createdAt: Date?
    public let updatedAt: Date?
    public let subject: CacheTaskResultSubject?
    public let providerDetails: CacheTaskResultProviderDetails?

    public init(
        id: String,
        state: String,
        title: String,
        subtitle: String,
        progress: CacheTaskResultProgress?,
        problem: CacheTaskProblem?,
        libraryItemID: String,
        playbackSource: CachePlaybackSource?,
        artifacts: [CacheTaskArtifact],
        createdAt: Date?,
        updatedAt: Date?,
        subject: CacheTaskResultSubject? = nil,
        providerDetails: CacheTaskResultProviderDetails? = nil
    ) {
        self.id = id
        self.state = state
        self.title = title
        self.subtitle = subtitle
        self.progress = progress
        self.problem = problem
        self.libraryItemID = libraryItemID
        self.playbackSource = playbackSource
        self.artifacts = artifacts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.subject = subject
        self.providerDetails = providerDetails
    }
}

public struct CachePageInfo: Equatable, Sendable {
    public let totalSize: UInt64
    public let nextPageToken: String
    public let snapshotID: String

    public init(totalSize: UInt64, nextPageToken: String, snapshotID: String) {
        self.totalSize = totalSize
        self.nextPageToken = nextPageToken
        self.snapshotID = snapshotID
    }

    public var hasMoreItems: Bool {
        !nextPageToken.isEmpty
    }
}

public struct CacheTaskResultsPage: Equatable, Sendable {
    public let results: [CacheTaskResult]
    public let pageInfo: CachePageInfo
    public let outputRevision: UInt64

    public init(
        results: [CacheTaskResult],
        pageInfo: CachePageInfo,
        outputRevision: UInt64
    ) {
        self.results = results
        self.pageInfo = pageInfo
        self.outputRevision = outputRevision
    }

    public var totalSize: UInt64 { pageInfo.totalSize }
    public var nextPageToken: String { pageInfo.nextPageToken }
    public var snapshotID: String { pageInfo.snapshotID }
    public var hasMoreResults: Bool { pageInfo.hasMoreItems }
}

public struct CacheTask: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let state: String
    public let source: String
    public let title: String
    public let progress: Double
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let message: String
    public let libraryItemID: String
    public let playbackSource: CachePlaybackSource?
    public let playbackSession: CacheBilibiliPlaybackSession?
    public let bilibiliSelection: BilibiliTaskSelection?
    public let resultItems: [BilibiliTaskResultItem]
    public let outputSummary: CacheTaskOutputSummary?
    public let hlsCacheFillStatus: HlsCacheFillStatus?

    public init(
        id: String,
        kind: String,
        state: String,
        source: String,
        title: String,
        progress: Double,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        message: String,
        libraryItemID: String,
        playbackSource: CachePlaybackSource?,
        playbackSession: CacheBilibiliPlaybackSession?,
        bilibiliSelection: BilibiliTaskSelection? = nil,
        resultItems: [BilibiliTaskResultItem] = [],
        outputSummary: CacheTaskOutputSummary? = nil,
        hlsCacheFillStatus: HlsCacheFillStatus? = nil
    ) {
        self.id = id
        self.kind = kind
        self.state = state
        self.source = source
        self.title = title
        self.progress = progress
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.message = message
        self.libraryItemID = libraryItemID
        self.playbackSource = playbackSource
        self.playbackSession = playbackSession
        self.bilibiliSelection = bilibiliSelection
        self.resultItems = resultItems
        self.outputSummary = outputSummary
        self.hlsCacheFillStatus = hlsCacheFillStatus
    }

    public var isProgressivePlayback: Bool {
        kind.normalizedCacheProtocolName.contains("bilibiliprogressiveplayback")
    }
}

public struct CacheBilibiliPlaybackSession: Equatable, Sendable {
    public let id: String
    public let title: String
    public let contentID: String
    public let selectedVariantID: String
    public let selectedVariant: CacheBilibiliPlaybackVariant?
    public let variants: [CacheBilibiliPlaybackVariant]
    public let transcodingPlan: LanTranscodingPlan?
    public let effectivePolicy: BilibiliPlaybackPolicy?

    public init(
        id: String,
        title: String,
        contentID: String,
        selectedVariantID: String,
        selectedVariant: CacheBilibiliPlaybackVariant?,
        variants: [CacheBilibiliPlaybackVariant],
        transcodingPlan: LanTranscodingPlan? = nil,
        effectivePolicy: BilibiliPlaybackPolicy? = nil
    ) {
        self.id = id
        self.title = title
        self.contentID = contentID
        self.selectedVariantID = selectedVariantID
        self.selectedVariant = selectedVariant
        self.variants = variants
        self.transcodingPlan = transcodingPlan
        self.effectivePolicy = effectivePolicy
    }
}

public struct LanTranscodingPlan: Equatable, Sendable {
    public let state: String
    public let profileID: String
    public let reason: String
    public let sourceVariantID: String
    public let targetContainer: String
    public let targetVideoCodec: String
    public let targetAudioCodec: String
    public let outputProtocol: String

    public init(
        state: String,
        profileID: String,
        reason: String,
        sourceVariantID: String,
        targetContainer: String,
        targetVideoCodec: String,
        targetAudioCodec: String,
        outputProtocol: String
    ) {
        self.state = state
        self.profileID = profileID
        self.reason = reason
        self.sourceVariantID = sourceVariantID
        self.targetContainer = targetContainer
        self.targetVideoCodec = targetVideoCodec
        self.targetAudioCodec = targetAudioCodec
        self.outputProtocol = outputProtocol
    }
}

public struct CacheBilibiliPlaybackVariant: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let sourceKind: String
    public let container: String
    public let videoCodec: String
    public let audioCodec: String
    public let width: Int
    public let height: Int
    public let bitrate: Int64
    public let sizeBytes: Int64

    public init(
        id: String,
        label: String,
        sourceKind: String,
        container: String,
        videoCodec: String,
        audioCodec: String,
        width: Int,
        height: Int,
        bitrate: Int64,
        sizeBytes: Int64
    ) {
        self.id = id
        self.label = label
        self.sourceKind = sourceKind
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.sizeBytes = sizeBytes
    }
}

private enum CachePlaybackProtocolSupport {
    static func isPlayable(_ playbackProtocol: String) -> Bool {
        switch playbackProtocol.normalizedCacheProtocolName.removingPlaybackProtocolPrefix {
        case "httpfile", "hls":
            true
        default:
            false
        }
    }
}

extension String {
    fileprivate var normalizedCacheProtocolName: String {
        lowercased().filter(\.isLetter)
    }

    fileprivate var removingPlaybackProtocolPrefix: String {
        let prefix = "playbackprotocol"
        guard hasPrefix(prefix) else {
            return self
        }

        return String(dropFirst(prefix.count))
    }

    fileprivate var removingWeakNetworkStatePrefix: String {
        let prefix = "hlsweaknetworkstate"
        guard hasPrefix(prefix) else {
            return self
        }

        return String(dropFirst(prefix.count))
    }

    fileprivate var removingPlaybackActivityStatePrefix: String {
        let prefix = "hlsplaybackactivitystate"
        guard hasPrefix(prefix) else {
            return self
        }

        return String(dropFirst(prefix.count))
    }

    fileprivate var removingHealthStatePrefix: String {
        let prefix = "healthstate"
        guard hasPrefix(prefix) else {
            return self
        }

        return String(dropFirst(prefix.count))
    }

    fileprivate var removingLibrarySourcePrefix: String {
        let prefix = "librarysource"
        guard hasPrefix(prefix) else {
            return self
        }

        return String(dropFirst(prefix.count))
    }
}
