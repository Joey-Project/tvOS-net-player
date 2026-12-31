import XCTest
@testable import TVOSNetPlayer
import TVOSNetPlayerCore

final class AppCoreIntegrationTests: XCTestCase {
    @MainActor
    func testTVOSAppCanInstantiateSharedAppCoreModels() {
        let playerModel = PlayerViewModel(defaultStreamURLText: "", autoplay: false)
        let cacheModel = CacheLibraryViewModel(defaultServerAddressText: "")
        let bilibiliModel = BilibiliTaskViewModel()

        XCTAssertEqual(playerModel.statusMessage, "Ready for an HTTP or HTTPS stream on your network.")
        XCTAssertEqual(cacheModel.statusMessage, "Cache server not connected.")
        XCTAssertEqual(bilibiliModel.statusMessage, "No Bilibili playback task submitted.")
    }
}

final class PgcPlaybackPresentationHandoffTests: XCTestCase {
    @MainActor
    func testEpisodeDismissalHappensBeforePlaybackStatusRefresh() async {
        var didDismissEpisodePage = false
        var didRefreshPlaybackStatus = false

        let refreshTask = PgcPlaybackPresentationHandoff.completeSuccessfulStart(
            didStartPlayback: true,
            shouldDismissEpisodePage: true,
            dismissEpisodePage: { didDismissEpisodePage = true },
            refreshPlaybackStatus: { didRefreshPlaybackStatus = true }
        )

        XCTAssertTrue(didDismissEpisodePage)
        XCTAssertFalse(didRefreshPlaybackStatus)
        guard let refreshTask else {
            XCTFail("Expected a status refresh task after playback started.")
            return
        }
        await refreshTask.value
        XCTAssertTrue(didRefreshPlaybackStatus)
    }

    @MainActor
    func testFailedPlaybackStartDoesNotDismissOrScheduleRefresh() {
        var didDismissEpisodePage = false
        var didRefreshPlaybackStatus = false

        let refreshTask = PgcPlaybackPresentationHandoff.completeSuccessfulStart(
            didStartPlayback: false,
            shouldDismissEpisodePage: true,
            dismissEpisodePage: { didDismissEpisodePage = true },
            refreshPlaybackStatus: { didRefreshPlaybackStatus = true }
        )

        XCTAssertNil(refreshTask)
        XCTAssertFalse(didDismissEpisodePage)
        XCTAssertFalse(didRefreshPlaybackStatus)
    }
}
