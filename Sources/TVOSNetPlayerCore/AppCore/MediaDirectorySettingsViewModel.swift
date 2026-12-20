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

    public let endpoint: CacheServerEndpoint

    private let client: any CacheControlClient
    private var loadRequestID = 0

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

    public func load() async {
        guard !isLoading, !isSaving else { return }

        loadRequestID += 1
        let requestID = loadRequestID
        isLoading = true
        isAvailable = false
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
            isStale = false
            statusMessage = "Settings loaded."
        } catch {
            guard requestID == loadRequestID else { return }
            errorMessage = Self.message(for: error)
        }
    }

    public func reload() async {
        await load()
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
        if error is CacheControlClientBusy {
            return "The cache server is busy. Try again."
        }
        if let unsupported = error as? CacheControlClientUnsupportedOperation,
            unsupported == .mediaDirectorySettings
        {
            return unsupportedMessage
        }
        return error.localizedDescription
    }
}
