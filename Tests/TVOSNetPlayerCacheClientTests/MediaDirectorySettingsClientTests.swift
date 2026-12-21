import XCTest
@testable import TVOSNetPlayerCacheClient

final class MediaDirectorySettingsClientTests: XCTestCase {
    func testCapabilityRequiresMediaDirectorySettingsAdvertisement() {
        let supported = CacheServerSummary(
            id: "server",
            name: "Mac mini",
            version: "1",
            mediaBaseURIs: [],
            capabilities: [CacheServerCapability.mediaDirectorySettings]
        )
        let unsupported = CacheServerSummary(
            id: "server",
            name: "Older server",
            version: "1",
            mediaBaseURIs: [],
            capabilities: []
        )

        XCTAssertTrue(supported.supportsMediaDirectorySettings)
        XCTAssertFalse(unsupported.supportsMediaDirectorySettings)
    }

    func testSettingsModelsPreserveRevisionAndDirectoryOrdering() {
        let snapshot = MediaDirectorySettingsSnapshot(
            revision: 42,
            allowedBaseDirectories: ["/Volumes/Media"],
            directories: ["/Volumes/Media/Shows", "/Volumes/Media/Films"]
        )
        let request = UpdateMediaDirectorySettingsRequest(
            directories: snapshot.directories,
            expectedRevision: snapshot.revision
        )

        XCTAssertEqual(snapshot.revision, 42)
        XCTAssertEqual(snapshot.allowedBaseDirectories, ["/Volumes/Media"])
        XCTAssertEqual(request.directories, ["/Volumes/Media/Shows", "/Volumes/Media/Films"])
        XCTAssertEqual(request.expectedRevision, 42)
    }

    func testFolderBrowsingCapabilityRequiresAdvertisement() {
        let supported = CacheServerSummary(
            id: "server",
            name: "Mac mini",
            version: "1",
            mediaBaseURIs: [],
            capabilities: [CacheServerCapability.mediaDirectoryFolderBrowsing]
        )
        let unsupported = CacheServerSummary(
            id: "server",
            name: "Older server",
            version: "1",
            mediaBaseURIs: [],
            capabilities: [CacheServerCapability.mediaDirectorySettings]
        )

        XCTAssertTrue(supported.supportsMediaDirectoryFolderBrowsing)
        XCTAssertFalse(unsupported.supportsMediaDirectoryFolderBrowsing)
        XCTAssertTrue(unsupported.supportsMediaDirectorySettings)
    }

    func testFolderPagePreservesChildPathsAndContinuationName() {
        let page = MediaDirectoryChildrenPage(
            directories: [
                MediaDirectoryChild(name: "Movies", path: "/Volumes/Media/Movies"),
                MediaDirectoryChild(name: "T5s", path: "/Volumes/Media/T5s"),
            ],
            nextAfterName: "T5s"
        )

        XCTAssertEqual(page.directories.map(\.name), ["Movies", "T5s"])
        XCTAssertEqual(page.directories.map(\.path), ["/Volumes/Media/Movies", "/Volumes/Media/T5s"])
        XCTAssertEqual(page.nextAfterName, "T5s")
    }
}
