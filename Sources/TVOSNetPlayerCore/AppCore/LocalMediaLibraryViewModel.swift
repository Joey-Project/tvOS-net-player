import Combine
import Foundation
import TVOSNetPlayerCacheClient

@MainActor
public final class LocalMediaLibraryViewModel: ObservableObject {
    private static let pageSize = 50

    @Published public private(set) var currentRoot: CacheRoot?
    @Published public private(set) var pathStack: [String] = []
    @Published public private(set) var entries: [LocalMediaEntry] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var isLoadingMore = false
    @Published public private(set) var nextPage: String?
    @Published public private(set) var errorMessage: String?

    private let clientFactory: @Sendable (CacheServerEndpoint) -> any CacheControlClient
    private var endpoint: CacheServerEndpoint?
    private var generation = 0
    private var requestedCursors: Set<String> = []

    public init(
        clientFactory: @escaping @Sendable (CacheServerEndpoint) -> any CacheControlClient = {
            GRPCCacheControlClient(endpoint: $0)
        }
    ) {
        self.clientFactory = clientFactory
    }

    public var currentRelativeDirectory: String {
        pathStack.last ?? ""
    }

    public var canGoBack: Bool {
        !pathStack.isEmpty
    }

    public var canLoadMore: Bool {
        currentRoot != nil && endpoint != nil && nextPage != nil && !isLoading
    }

    public func openRoot(_ root: CacheRoot, endpoint: CacheServerEndpoint) async {
        currentRoot = root
        self.endpoint = endpoint
        pathStack = []
        await reload()
    }

    public func openFolder(_ entry: LocalMediaEntry) async {
        guard
            entry.isDirectory,
            entries.contains(entry),
            Self.isImmediateChild(entry, of: currentRelativeDirectory)
        else {
            return
        }

        pathStack.append(entry.relativePath)
        await reload()
    }

    @discardableResult
    public func goBack() async -> String? {
        guard let leavingDirectory = pathStack.popLast() else {
            return nil
        }

        let focusName = leavingDirectory.split(separator: "/").last.map(String.init)
        await reload()
        return focusName
    }

    public func reload() async {
        guard currentRoot != nil, endpoint != nil else {
            reset()
            return
        }

        generation += 1
        entries = []
        nextPage = nil
        requestedCursors = []
        errorMessage = nil
        await fetchPage(afterName: nil, generation: generation, append: false)
    }

    public func loadMore() async {
        guard canLoadMore, !isLoadingMore, let nextPage else {
            return
        }

        await fetchPage(afterName: nextPage, generation: generation, append: true)
    }

    public func invalidateEndpoint(_ availableEndpoint: CacheServerEndpoint?) {
        guard endpoint != availableEndpoint else {
            return
        }
        reset()
    }

    public func reset() {
        generation += 1
        endpoint = nil
        currentRoot = nil
        pathStack = []
        entries = []
        nextPage = nil
        requestedCursors = []
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
    }

    private func fetchPage(afterName: String?, generation requestGeneration: Int, append: Bool) async {
        guard let currentRoot, let endpoint else {
            return
        }

        let rootID = currentRoot.id
        let directory = currentRelativeDirectory
        let requestedCursor = afterName ?? ""
        let client = clientFactory(endpoint)
        if append {
            isLoadingMore = true
        } else {
            isLoading = true
            isLoadingMore = false
        }
        errorMessage = nil

        defer {
            if requestGeneration == generation {
                isLoading = false
                isLoadingMore = false
            }
        }

        do {
            let page = try await client.listLocalMediaEntries(
                rootID: rootID,
                relativeDirectory: directory,
                afterName: afterName,
                pageSize: Self.pageSize
            )
            guard isCurrent(requestGeneration, endpoint: endpoint, rootID: rootID, directory: directory) else {
                return
            }

            if let nextAfterName = page.nextAfterName,
                nextAfterName == requestedCursor || requestedCursors.contains(nextAfterName)
            {
                nextPage = nil
                errorMessage = "The cache server returned a repeated local media page cursor."
                return
            }

            requestedCursors.insert(requestedCursor)
            if append {
                entries.append(contentsOf: page.entries)
            } else {
                entries = page.entries
            }
            nextPage = page.nextAfterName
        } catch {
            guard isCurrent(requestGeneration, endpoint: endpoint, rootID: rootID, directory: directory) else {
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    private func isCurrent(
        _ requestGeneration: Int,
        endpoint requestedEndpoint: CacheServerEndpoint,
        rootID: String,
        directory: String
    ) -> Bool {
        requestGeneration == generation
            && endpoint == requestedEndpoint
            && currentRoot?.id == rootID
            && currentRelativeDirectory == directory
    }

    private static func isImmediateChild(_ entry: LocalMediaEntry, of directory: String) -> Bool {
        guard !entry.name.isEmpty, entry.name != ".", entry.name != "..", !entry.name.contains("/") else {
            return false
        }
        let expectedPath = directory.isEmpty ? entry.name : "\(directory)/\(entry.name)"
        return entry.relativePath == expectedPath
    }
}
