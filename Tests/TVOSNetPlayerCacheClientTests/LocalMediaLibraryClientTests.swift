import XCTest
@testable import TVOSNetPlayerCacheClient

final class LocalMediaLibraryClientTests: XCTestCase {
    func testLocalMediaCapabilityMatchesWireValue() {
        XCTAssertEqual(
            String(describing: TvosNetPlayer_V1_ServerCapability.localMediaBrowsing),
            CacheServerCapability.localMediaBrowsing
        )

        let summary = CacheServerSummary(
            id: "server-1",
            name: "Cache server",
            version: "1.0.0",
            mediaBaseURIs: [],
            capabilities: [CacheServerCapability.localMediaBrowsing]
        )
        XCTAssertTrue(summary.supportsLocalMediaBrowsing)
    }

    func testCacheRootLocalMediaLabelIsOptionalAndPreservesBasename() {
        let unmarked = CacheRoot(
            id: "root-1",
            label: "Read-only Media 1",
            kind: "CACHE_ROOT_KIND_LOCAL_DIRECTORY",
            path: "/srv/media",
            writable: false,
            freeBytes: 0,
            totalBytes: 0
        )
        let imported = CacheRoot(
            id: "root-2",
            label: "Read-only Media 2",
            kind: "CACHE_ROOT_KIND_LOCAL_DIRECTORY",
            path: "/srv/Movies",
            writable: false,
            freeBytes: 0,
            totalBytes: 0,
            localMediaLabel: "Movies"
        )

        XCTAssertNil(unmarked.localMediaLabel)
        XCTAssertEqual(imported.localMediaLabel, "Movies")
    }

    func testCacheRootLocalMediaLabelMapsFromProtoAndEmptyPrimaryLabelMapsToNil() {
        var importedProto = TvosNetPlayer_V1_CacheRoot()
        importedProto.id = "root-imported"
        importedProto.localMediaLabel = "Movies"

        var primaryProto = TvosNetPlayer_V1_CacheRoot()
        primaryProto.id = "root-primary"

        XCTAssertEqual(CacheRoot(importedProto).localMediaLabel, "Movies")
        XCTAssertNil(CacheRoot(primaryProto).localMediaLabel)
    }

    func testLocalMediaEntryMapsOptionalLibraryItemThroughSharedMapper() {
        var libraryItem = TvosNetPlayer_V1_LibraryItem()
        libraryItem.id = "library-item-1"
        libraryItem.title = "A local video"
        libraryItem.readOnly = true

        var file = TvosNetPlayer_V1_LocalMediaEntry()
        file.name = "video.mkv"
        file.relativePath = "Movies/video.mkv"
        file.item = libraryItem

        var folder = TvosNetPlayer_V1_LocalMediaEntry()
        folder.name = "Movies"
        folder.relativePath = "Movies"

        var response = TvosNetPlayer_V1_ListLocalMediaEntriesResponse()
        response.entries = [folder, file]
        response.nextAfterName = "video.mkv"

        let page = LocalMediaEntriesPage(response)

        XCTAssertEqual(page.nextAfterName, "video.mkv")
        XCTAssertEqual(page.entries.map(\.relativePath), ["Movies", "Movies/video.mkv"])
        XCTAssertTrue(page.entries[0].isDirectory)
        XCTAssertFalse(page.entries[1].isDirectory)
        XCTAssertEqual(page.entries[1].item?.id, "library-item-1")
        XCTAssertEqual(page.entries[1].item?.title, "A local video")
        XCTAssertTrue(page.entries[1].item?.readOnly == true)
    }

    func testLibraryRequestOnlySetsReadOnlyFilterWhenOptedIn() {
        let excluded = GRPCCacheControlClient.listLibraryItemsRequest(
            pageToken: "cursor",
            pageSize: 50,
            searchText: "movie",
            excludeReadOnly: true
        )
        XCTAssertTrue(excluded.filter.excludeReadOnly)
        XCTAssertEqual(excluded.filter.searchText, "movie")

        let unchanged = GRPCCacheControlClient.listLibraryItemsRequest(
            pageToken: "cursor",
            pageSize: 50,
            searchText: nil
        )
        XCTAssertFalse(unchanged.filter.excludeReadOnly)
    }

    func testLocalMediaCursorPreservesRawEntryName() {
        let cursor = "  folder name  "
        let page = LocalMediaEntriesPage(entries: [], nextAfterName: cursor)

        XCTAssertEqual(page.nextAfterName, cursor)
        XCTAssertTrue(page.hasMoreEntries)
        XCTAssertNil(LocalMediaEntriesPage(entries: [], nextAfterName: "").nextAfterName)
    }
}
