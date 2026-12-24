import Combine
import Foundation
import TVOSNetPlayerCacheClient

@MainActor
public final class MediaDirectorySettingsViewModel: ObservableObject {
    public static let unsupportedMessage = "This cache server does not support media directory settings."

    @Published public private(set) var snapshot: MediaDirectorySettingsSnapshot?
    @Published public private(set) var directories: [String] = []
    @Published public private(set) var isAvailable = false
    @Published public private(set) var isLoading = false
    @Published public private(set) var isSaving = false
    @Published public private(set) var isStale = false
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var supportsFolderBrowsing = false
    @Published public private(set) var browsedDirectoryPath: String?
    @Published public private(set) var childDirectories: [MediaDirectoryChild] = []
    @Published public private(set) var nextFolderPageAfterName: String?
    @Published public private(set) var isLoadingFolderChildren = false
    @Published public private(set) var didLoadFolderChildren = false
    @Published public private(set) var folderBrowserErrorMessage: String?

    public let endpoint: CacheServerEndpoint

    private let client: any CacheControlClient
    private var loadRequestID = 0
    private var folderRequestID = 0

    public init(endpoint: CacheServerEndpoint) {
        self.endpoint = endpoint
        client = GRPCCacheControlClient(endpoint: endpoint)
    }

    init(endpoint: CacheServerEndpoint, client: any CacheControlClient) {
        self.endpoint = endpoint
        self.client = client
    }

    public var allowedBaseDirectories: [String] {
        snapshot?.allowedBaseDirectories ?? []
    }

    public var hasChanges: Bool {
        guard let snapshot else { return false }
        return directories != snapshot.directories
    }

    public var canSave: Bool {
        isAvailable && snapshot != nil && hasChanges && !isStale && !isLoading && !isSaving
    }

    public var canAddBrowsedDirectory: Bool {
        guard
            isAvailable,
            supportsFolderBrowsing,
            let browsedDirectoryPath,
            !isLoading,
            !isSaving,
            !isStale,
            !isLoadingFolderChildren
        else {
            return false
        }
        return !directories.contains(browsedDirectoryPath)
    }

    public var canNavigateToParent: Bool {
        guard let browsedDirectoryPath else { return false }
        return Self.parentPath(of: browsedDirectoryPath, allowedBases: allowedBaseDirectories) != nil
    }

    public func load() async {
        guard !isLoading, !isSaving else { return }

        loadRequestID += 1
        let requestID = loadRequestID
        isLoading = true
        isAvailable = false
        folderRequestID += 1
        supportsFolderBrowsing = false
        browsedDirectoryPath = nil
        childDirectories = []
        nextFolderPageAfterName = nil
        isLoadingFolderChildren = false
        didLoadFolderChildren = false
        folderBrowserErrorMessage = nil
        errorMessage = nil
        statusMessage = nil

        defer {
            if requestID == loadRequestID {
                isLoading = false
            }
        }

        do {
            let server = try await client.getServerInfo()
            guard requestID == loadRequestID else { return }
            guard server.supportsMediaDirectorySettings else {
                errorMessage = Self.unsupportedMessage
                return
            }

            let loaded = try await client.getMediaDirectorySettings()
            guard requestID == loadRequestID else { return }
            snapshot = loaded
            directories = loaded.directories
            isAvailable = true
            supportsFolderBrowsing = server.supportsMediaDirectoryFolderBrowsing
            isStale = false
            statusMessage = "Settings loaded."
            if supportsFolderBrowsing, let root = loaded.allowedBaseDirectories.first {
                await openFolder(root)
            }
        } catch {
            guard requestID == loadRequestID else { return }
            errorMessage = Self.message(for: error)
        }
    }

    public func reload() async {
        await load()
    }

    public func openFolder(_ path: String) async {
        guard isAvailable, supportsFolderBrowsing, !isLoadingFolderChildren else { return }
        guard Self.isCanonicalAllowedPath(path, allowedBases: allowedBaseDirectories) else {
            folderBrowserErrorMessage = "Choose a folder at or beneath an authorized location."
            return
        }
        browsedDirectoryPath = path
        childDirectories = []
        nextFolderPageAfterName = nil
        didLoadFolderChildren = false
        await loadFolderChildren(path: path, afterName: nil, appending: false)
    }

    public func openParentFolder() async {
        guard !isLoadingFolderChildren, let browsedDirectoryPath,
            let parent = Self.parentPath(of: browsedDirectoryPath, allowedBases: allowedBaseDirectories)
        else {
            return
        }
        await openFolder(parent)
    }

    public func loadMoreFolderChildren() async {
        guard
            !isLoadingFolderChildren,
            let browsedDirectoryPath,
            let nextFolderPageAfterName
        else {
            return
        }
        await loadFolderChildren(path: browsedDirectoryPath, afterName: nextFolderPageAfterName, appending: true)
    }

    @discardableResult
    public func addBrowsedDirectory() -> Bool {
        guard let browsedDirectoryPath else { return false }
        return addDirectory(browsedDirectoryPath)
    }

    @discardableResult
    public func addDirectory(_ path: String) -> Bool {
        guard isAvailable, !isLoading, !isSaving, !isStale else { return false }
        errorMessage = nil
        statusMessage = nil

        guard let normalizedPath = Self.canonicalAbsolutePath(path) else {
            errorMessage = "Enter an absolute path without empty, . or .. components."
            return false
        }
        guard isAtOrBeneathAllowedBase(normalizedPath) else {
            errorMessage = "Choose a path at or beneath an allowed base."
            return false
        }
        guard !directories.contains(where: { Self.canonicalAbsolutePath($0) == normalizedPath }) else {
            errorMessage = "That directory is already listed."
            return false
        }

        directories.append(normalizedPath)
        return true
    }

    public func canRemoveDirectory(at index: Int) -> Bool {
        guard directories.indices.contains(index) else { return false }
        return isAtOrBeneathAllowedBase(directories[index])
    }

    @discardableResult
    public func removeDirectory(at index: Int) -> Bool {
        guard isAvailable, !isLoading, !isSaving, !isStale, directories.indices.contains(index) else {
            return false
        }
        guard canRemoveDirectory(at: index) else {
            errorMessage = "Only directories at or beneath an allowed base can be removed."
            return false
        }

        directories.remove(at: index)
        errorMessage = nil
        statusMessage = nil
        return true
    }

    @discardableResult
    public func save() async -> Bool {
        guard canSave, let snapshot else { return false }

        isSaving = true
        errorMessage = nil
        statusMessage = nil
        defer { isSaving = false }

        let request = UpdateMediaDirectorySettingsRequest(
            directories: directories,
            expectedRevision: snapshot.revision
        )
        do {
            let saved = try await client.updateMediaDirectorySettings(request)
            self.snapshot = saved
            directories = saved.directories
            isAvailable = true
            isStale = false
            statusMessage = "Settings saved."
            return true
        } catch is CacheControlClientRevisionConflict {
            isStale = true
            errorMessage = "Settings changed on the server. Reload before saving."
        } catch {
            errorMessage = Self.message(for: error)
        }
        return false
    }

    private func isAtOrBeneathAllowedBase(_ path: String) -> Bool {
        allowedBaseDirectories.contains { Self.isAtOrBeneath(path, base: $0) }
    }

    private func loadFolderChildren(path: String, afterName: String?, appending: Bool) async {
        guard !isLoadingFolderChildren else { return }
        folderRequestID += 1
        let requestID = folderRequestID
        isLoadingFolderChildren = true
        folderBrowserErrorMessage = nil
        defer {
            if requestID == folderRequestID {
                isLoadingFolderChildren = false
            }
        }

        do {
            let page = try await client.listMediaDirectoryChildren(
                path: path,
                afterName: afterName,
                pageSize: 100
            )
            guard requestID == folderRequestID else { return }
            guard page.directories.allSatisfy({ Self.isDirectChild($0, of: path) }) else {
                childDirectories = []
                nextFolderPageAfterName = nil
                didLoadFolderChildren = false
                folderBrowserErrorMessage = "The server returned an invalid folder list."
                return
            }
            if appending {
                var existingPaths = Set(childDirectories.map(\.path))
                childDirectories.append(contentsOf: page.directories.filter { existingPaths.insert($0.path).inserted })
            } else {
                childDirectories = page.directories
            }
            nextFolderPageAfterName = page.nextAfterName
            didLoadFolderChildren = true
        } catch let error as CacheControlClientUnsupportedOperation
            where error == .mediaDirectoryFolderBrowsing
        {
            supportsFolderBrowsing = false
            didLoadFolderChildren = false
            folderBrowserErrorMessage = "Folder browsing is unavailable. Enter an absolute path below."
        } catch {
            folderBrowserErrorMessage = Self.message(for: error)
        }
    }

    private static func isCanonicalAllowedPath(_ path: String, allowedBases: [String]) -> Bool {
        canonicalAbsolutePath(path) == path && allowedBases.contains { isAtOrBeneath(path, base: $0) }
    }

    private static func isDirectChild(_ child: MediaDirectoryChild, of parent: String) -> Bool {
        guard
            canonicalAbsolutePath(child.path) == child.path,
            canonicalAbsolutePath(parent) == parent,
            !child.name.isEmpty,
            !child.name.contains("/"),
            child.name != ".",
            child.name != ".."
        else {
            return false
        }
        let expectedPath = parent == "/" ? "/\(child.name)" : "\(parent)/\(child.name)"
        return child.path == expectedPath
    }

    private static func parentPath(of path: String, allowedBases: [String]) -> String? {
        guard
            let base =
                allowedBases
                .filter({ isAtOrBeneath(path, base: $0) })
                .max(by: { $0.count < $1.count }), path != base,
            let separator = path.lastIndex(of: "/")
        else {
            return nil
        }
        let parent = separator == path.startIndex ? "/" : String(path[..<separator])
        return isAtOrBeneath(parent, base: base) ? parent : nil
    }

    private static func isAtOrBeneath(_ path: String, base: String) -> Bool {
        guard
            let candidate = canonicalAbsolutePath(path),
            let allowedBase = canonicalAbsolutePath(base)
        else {
            return false
        }

        if candidate == allowedBase {
            return true
        }
        if allowedBase == "/" {
            return candidate.hasPrefix("/")
        }
        return candidate.hasPrefix(allowedBase + "/")
    }

    private static func canonicalAbsolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }

        let candidate: String
        if path != "/", path.hasSuffix("/") {
            candidate = String(path.dropLast())
        } else {
            candidate = path
        }
        guard candidate != "/" else { return "/" }

        let components = candidate.split(separator: "/", omittingEmptySubsequences: false)
        guard
            components.first?.isEmpty == true,
            components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
            return nil
        }
        return candidate
    }

    private static func message(for error: Error) -> String {
        if let busy = error as? CacheControlClientBusy {
            return busy.message ?? "The cache server is busy. Try again."
        }
        if let unsupported = error as? CacheControlClientUnsupportedOperation,
            unsupported == .mediaDirectorySettings
        {
            return unsupportedMessage
        }
        return error.localizedDescription
    }
}
