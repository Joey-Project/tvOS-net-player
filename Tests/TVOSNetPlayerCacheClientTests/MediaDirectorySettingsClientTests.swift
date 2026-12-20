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
}
