import Foundation
import XCTest

@MainActor
final class UIPlaybackTests: XCTestCase {
    private enum SetupError: Error {
        case missingServerAddress(String)
    }

    private struct SourceInputError: Error, CustomStringConvertible {
        let description: String
    }

    private var app: XCUIApplication!
    private var serverAddress = ""
    private var didLaunchApp = false

    override func setUp() async throws {
        try await super.setUp()
        try await MainActor.run {
            continueAfterFailure = false

            let addressVariable =
                name.contains("testRemoteConnectPageSelectAndPlayRealFixture")
                    || name.contains("testLocalMediaBrowsesNestedFixtureAndKeepsCacheSeparate")
                ? "UI_E2E_SERVER_ADDRESS"
                : "UI_E2E_TASK_SERVER_ADDRESS"
            guard
                let address = ProcessInfo.processInfo.environment[addressVariable]?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !address.isEmpty
            else {
                throw SetupError.missingServerAddress(addressVariable)
            }

            serverAddress = address
            app = XCUIApplication()
            app.launchArguments = ["--ui-testing"]
            app.launch()
            didLaunchApp = true
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            if didLaunchApp {
                if testRun?.failureCount ?? 0 > 0 {
                    let screenshot = XCTAttachment(screenshot: app.screenshot())
                    screenshot.name = "Failure screenshot"
                    screenshot.lifetime = .keepAlways
                    add(screenshot)

                    let accessibilityTree = XCTAttachment(string: app.debugDescription)
                    accessibilityTree.name = "Failure accessibility tree"
                    accessibilityTree.lifetime = .keepAlways
                    add(accessibilityTree)
                }

                app.terminate()
                didLaunchApp = false
            }
        }
        try await super.tearDown()
    }

    func testRemoteConnectPageSelectAndPlayRealFixture() throws {
        let remote = XCUIRemote.shared
        let addressField = app.textFields["cache-server-address"]
        XCTAssertTrue(addressField.waitForExistence(timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 10) { addressField.hasFocus })
        let libraryStatus = app.staticTexts["cache-library-status"]
        let refresh = app.buttons["cache-server-refresh"]
        let libraryItems = app.buttons.matching(identifier: "cache-library-item")
        XCTAssertTrue(
            waitUntil(timeout: 10) { status(libraryStatus, contains: "Cache server not connected.") },
            "Expected an initially disconnected cache server. Status: \(accessibilityDescription(libraryStatus)); "
                + "address: \(accessibilityDescription(addressField)); cached items: \(libraryItems.count)"
        )
        XCTAssertTrue(
            serverAddressIsEmpty(addressField), "Unexpected initial address: \(accessibilityDescription(addressField))"
        )
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))
        XCTAssertFalse(refresh.isEnabled, "Refresh should be disabled until an address is entered.")
        XCTAssertEqual(libraryItems.count, 0, "An isolated launch should not load any cache library items.")
        verifyDisconnectedHomeTabTraversal(addressField: addressField)

        remote.press(.select)
        addressField.typeText(serverAddress)
        addressField.typeText("\n")

        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            remote.press(.menu)
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) { !keyboard.exists },
            "The address keyboard did not dismiss after submission."
        )
        XCTAssertTrue(
            waitUntil(timeout: 60) { refresh.exists && refresh.isEnabled },
            "Refresh did not become enabled after address submission. Status: \(accessibilityDescription(libraryStatus))"
        )
        XCTAssertTrue(
            waitUntil(timeout: 10) { addressField.hasFocus || refresh.hasFocus },
            "Submission did not return focus to the address controls. \(connectionFocusDescription())"
        )
        XCTAssertTrue(
            focusDown(until: refresh, limit: 3),
            "The refresh control below the address field did not receive remote focus. \(connectionFocusDescription())"
        )
        remote.press(.select)

        let firstCachePageDeadline = Date().addingTimeInterval(60)
        XCTAssertTrue(
            waitUntil(timeout: max(0, firstCachePageDeadline.timeIntervalSinceNow)) {
                status(libraryStatus, contains: "Loaded 50 cached item(s)")
            },
            "The app did not load the first real catalog page. Status: \(accessibilityDescription(libraryStatus))"
        )

        XCTAssertTrue(openCacheSettingsPage(), "The connected Cache page did not become selectable in Settings.")
        let cacheRoot = app.scrollViews.matching(identifier: "cache-management-content").element
        XCTAssertTrue(isVisible(cacheRoot), "The connected Cache settings page is not visible.")
        XCTAssertTrue(app.textFields["bilibili-source"].exists, "Bilibili work must remain accessible in Cache.")
        let cacheOpener = app.buttons["cache-library-open"]
        XCTAssertTrue(cacheOpener.exists, "The library opener must remain accessible in Cache.")
        XCTAssertTrue(
            moveFocus(until: cacheOpener, direction: .down, limit: 40, deadline: firstCachePageDeadline)
        )
        remote.press(.select)
        let cacheList = identifiedElement("cache-library-list")
        let nativeLibraryStatus = identifiedElement("cache-library-list-status")
        XCTAssertTrue(
            waitUntil(timeout: min(10, max(0, firstCachePageDeadline.timeIntervalSinceNow))) { cacheList.exists },
            "The cache library did not open as a native list."
        )

        let loadMore = cacheList.buttons["cache-library-load-more"]
        XCTAssertTrue(
            focusDown(until: loadMore, limit: 80),
            "Remote focus could not reach the next-page control in the real library."
        )
        remote.press(.select)
        XCTAssertTrue(
            waitUntil(timeout: 30) { status(nativeLibraryStatus, contains: "Loaded 55 cached item(s)") },
            "The app did not load the second catalog page. Status: \(accessibilityDescription(nativeLibraryStatus))"
        )

        let fixture = cacheList.buttons
            .matching(identifier: "cache-library-item")
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Fixture 055"))
            .firstMatch
        XCTAssertTrue(
            focusDown(until: fixture, limit: 20),
            "Remote navigation did not materialize and focus Fixture 055 after paging. "
                + "Target: \(accessibilityDescription(fixture)); \(libraryFocusDescription())"
        )
        let deleteFixture = cacheList.buttons
            .matching(identifier: "cache-library-delete-item")
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Fixture 055"))
            .firstMatch
        XCTAssertTrue(
            deleteFixture.exists,
            "The read-only Fixture 055 row should expose its disabled delete control."
        )
        XCTAssertFalse(
            deleteFixture.isEnabled,
            "The UI E2E cache server does not grant library-item deletion."
        )
        remote.press(.select)

        let timeline = identifiedElement("playback-timeline")
        let state = identifiedElement("playback-state")
        XCTAssertTrue(
            timeline.waitForExistence(timeout: 25),
            "Playback timeline is missing after selecting Fixture 055. \(accessibilityDescription(timeline))"
        )
        XCTAssertTrue(
            state.waitForExistence(timeout: 25),
            "Playback state is missing after selecting Fixture 055. \(accessibilityDescription(state))"
        )
        XCTAssertTrue(
            waitUntilTimelineState(state, equals: "playing", timeout: 30),
            "Fixture 055 did not enter playing state. \(accessibilityDescription(state)); "
                + "timeline: \(accessibilityDescription(timeline))"
        )
        let fullscreen = assertNativeFullscreenPlayer()
        XCTAssertTrue(isVisible(fullscreen), "Selecting a cache item must present the native fullscreen player.")
        let retainedCheckpoint = try XCTUnwrap(
            waitForTimeline(timeout: 45) { $0 >= 5 },
            "Fixture 055 did not reach a useful retained-playback checkpoint. "
                + accessibilityDescription(timeline)
        )
        remote.press(.menu)
        assertReturnedToCachePage(origin: fixture, fallback: cacheOpener)

        let resumePlayback = cacheRoot.buttons["resume-active-playback"]
        XCTAssertTrue(
            resumePlayback.waitForExistence(timeout: 5),
            "Cache must expose Resume Playback while the dismissed player is retained."
        )
        XCTAssertTrue(resumePlayback.isEnabled, "Resume Playback must be enabled for a retained player.")
        XCTAssertTrue(
            moveFocusUsingRemote(until: resumePlayback, directions: [.up, .down, .left, .right], limitPerDirection: 20)
                && resumePlayback.isHittable,
            "Remote focus could not reach the retained-player Resume Playback button. "
                + accessibilityDescription(resumePlayback)
        )
        remote.press(.select)

        let resumedFullscreen = identifiedElement("player-fullscreen")
        let resumedTimeline = fullscreenElement("playback-timeline")
        let resumedState = fullscreenElement("playback-state")
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                isVisible(resumedFullscreen) && resumedTimeline.exists && resumedState.exists
                    && resumedState.value as? String == "playing"
            },
            "Resume Playback did not reopen the retained native player. "
                + accessibilityDescription(resumedFullscreen)
        )
        let firstResumedSample = try XCTUnwrap(
            timelineSeconds(), "The retained player's first fullscreen timeline sample is missing."
        )
        XCTAssertGreaterThanOrEqual(
            firstResumedSample,
            retainedCheckpoint - 1.5,
            "Resume Playback reset the timeline instead of reopening the retained player. "
                + accessibilityDescription(resumedTimeline)
        )
        let resumedProgress = try XCTUnwrap(
            waitForTimeline(timeout: 10) { $0 >= firstResumedSample + 1 },
            "The retained player did not continue progressing after Resume Playback. "
                + accessibilityDescription(resumedTimeline)
        )
        XCTAssertGreaterThan(resumedProgress, firstResumedSample)
        remote.press(.menu)
        assertReturnedToCachePage(origin: resumePlayback, fallback: cacheOpener)
    }

    func testLocalMediaBrowsesNestedFixtureAndKeepsCacheSeparate() throws {
        let remote = XCUIRemote.shared
        let addressField = app.textFields["cache-server-address"]
        XCTAssertTrue(addressField.waitForExistence(timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 10) { addressField.hasFocus })
        XCTAssertTrue(serverAddressIsEmpty(addressField))
        remote.press(.select)
        addressField.typeText(serverAddress)
        addressField.typeText("\n")

        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            remote.press(.menu)
        }
        XCTAssertTrue(waitUntil(timeout: 10) { !keyboard.exists })
        let refresh = app.buttons["cache-server-refresh"]
        let libraryStatus = app.staticTexts["cache-library-status"]
        XCTAssertTrue(waitUntil(timeout: 60) { refresh.exists && refresh.isEnabled })
        XCTAssertTrue(focusDown(until: refresh, limit: 3))
        remote.press(.select)
        XCTAssertTrue(
            waitUntil(timeout: 60) { status(libraryStatus, contains: "Loaded 50 cached item(s)") },
            "The isolated cache server did not finish connecting. " + accessibilityDescription(libraryStatus)
        )

        let settingsTab = homeTab(identifier: "home-tab-settings", label: "Settings")
        let localMediaTab = homeTab(identifier: "home-tab-local-media", label: "Local Media")
        XCTAssertTrue(localMediaTab.waitForExistence(timeout: 10))
        XCTAssertTrue(focusHomeTabFromContent(settingsTab))
        remote.press(.left)
        XCTAssertTrue(waitUntil(timeout: 5) { localMediaTab.hasFocus })
        remote.press(.select)
        let localMediaContent = identifiedElement("local-media-content")
        let localMediaRoot = app.buttons["local-media-root"]
        XCTAssertTrue(
            waitUntil(timeout: 15) { isVisible(localMediaContent) && isVisible(localMediaRoot) },
            "Local Media did not show its imported native list."
        )
        XCTAssertEqual(localMediaRoot.label, "ReadOnlyMedia, read only")

        let refreshLocal = app.buttons["local-media-refresh"]
        let addFolder = app.buttons["local-media-add-folder"]
        if !addFolder.hasFocus {
            XCTAssertTrue(focusDown(until: refreshLocal, limit: 4))
            remote.press(.right)
        }
        XCTAssertTrue(waitUntil(timeout: 5) { addFolder.hasFocus })
        remote.press(.select)

        let pickerRoots = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "media-directory-root-")
        )
        let pickerRoot = pickerRoots.firstMatch
        XCTAssertTrue(pickerRoot.waitForExistence(timeout: 20))
        XCTAssertEqual(pickerRoots.count, 1, "The isolated server must expose exactly its configured picker root.")
        XCTAssertTrue(pickerRoot.identifier.hasSuffix("/LanMediaBrowseRoot"))

        let firstPickerFolder = app.buttons["media-directory-child-Local Media Picker"]
        XCTAssertTrue(
            waitUntil(timeout: 20) { listButtonHasFocus("media-directory-child-Local Media Picker") },
            "The loaded picker root did not focus its first folder. " + accessibilityDescription(firstPickerFolder)
        )
        remote.press(.select)
        let nestedPickerFolder = app.buttons["media-directory-child-Nested Picker Folder"]
        XCTAssertTrue(
            waitUntil(timeout: 20) { listButtonHasFocus("media-directory-child-Nested Picker Folder") },
            "The loaded nested picker directory did not focus its first folder. "
                + accessibilityDescription(nestedPickerFolder)
        )
        remote.press(.select)

        let addThisFolder = app.buttons["media-directory-add-folder"]
        let parentFolder = app.buttons["media-directory-parent-folder"]
        XCTAssertTrue(
            waitUntil(timeout: 20) { listButtonHasFocus("media-directory-add-folder") },
            "An empty picker directory should focus Add this Folder. " + accessibilityDescription(addThisFolder)
        )
        XCTAssertTrue(parentFolder.exists && parentFolder.isEnabled)
        remote.press(.up)
        XCTAssertTrue(waitUntil(timeout: 5) { listButtonHasFocus("media-directory-parent-folder") })

        let pickerDone = app.buttons["media-directory-done"]
        remote.press(.menu)
        XCTAssertTrue(
            waitUntil(timeout: 15) { !pickerDone.exists && isVisible(localMediaContent) },
            "Closing the unmodified folder picker did not return to Local Media."
        )
        XCTAssertTrue(waitUntil(timeout: 5) { addFolder.hasFocus })
        XCTAssertTrue(
            focusDownToListButton("local-media-root", limit: 3),
            "Remote Down from Add Media Folder did not reach the registered directory."
        )
        remote.press(.select)
        let nestedFolder = app.buttons.matching(identifier: "local-media-folder")
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Nested"))
            .firstMatch

        XCTAssertTrue(
            waitUntil(timeout: 20) { nestedFolder.exists && nestedFolder.isEnabled },
            "The imported media root did not expose its nested folder. " + accessibilityDescription(nestedFolder)
        )
        XCTAssertTrue(waitUntil(timeout: 5) { listButtonHasFocus("local-media-folder") })
        remote.press(.select)

        let fixtureFile = app.buttons.matching(identifier: "local-media-file")
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Fixture 055"))
            .firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 20) { fixtureFile.exists && fixtureFile.isEnabled },
            "The nested imported folder did not expose Fixture 055. " + accessibilityDescription(fixtureFile)
        )
        XCTAssertTrue(waitUntil(timeout: 5) { listButtonHasFocus("local-media-file") })
        remote.press(.select)

        let timeline = fullscreenElement("playback-timeline")
        let playbackState = fullscreenElement("playback-state")
        XCTAssertTrue(timeline.waitForExistence(timeout: 25))
        XCTAssertTrue(playbackState.waitForExistence(timeout: 25))
        XCTAssertTrue(waitUntilTimelineState(playbackState, equals: "playing", timeout: 30))
        XCTAssertTrue(isVisible(assertNativeFullscreenPlayer()))
        let playbackCheckpoint = try XCTUnwrap(waitForTimeline(timeout: 30) { $0 >= 2 })
        let advancingCheckpoint = try XCTUnwrap(
            waitForTimeline(timeout: 10) { $0 >= playbackCheckpoint + 1 },
            "The imported Fixture 055 did not advance in the fullscreen player. " + accessibilityDescription(timeline)
        )
        XCTAssertGreaterThan(advancingCheckpoint, playbackCheckpoint)

        remote.press(.menu)
        let localMediaBack = app.buttons["local-media-back"]
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                !identifiedElement("player-fullscreen").exists && isVisible(localMediaContent)
                    && fixtureFile.exists && localMediaBack.exists
            },
            "Playback did not return to the same nested Local Media folder."
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { listButtonHasFocus("local-media-file") },
            "Remote focus did not return to the imported fixture after playback. "
                + accessibilityDescription(fixtureFile)
        )

        XCTAssertTrue(focusHomeTabFromContent(localMediaTab))
        remote.press(.right)
        XCTAssertTrue(waitUntil(timeout: 5) { settingsTab.hasFocus })
        remote.press(.select)
        XCTAssertTrue(waitUntil(timeout: 10) { isVisible(identifiedElement("settings-tab-content")) })
        XCTAssertTrue(openCacheSettingsPage(), "Cache did not open as its separate Settings subpage.")
        let cacheManagement = app.scrollViews.matching(identifier: "cache-management-content").element
        XCTAssertTrue(isVisible(cacheManagement))
        XCTAssertFalse(isVisible(localMediaContent), "The Local Media tab must not remain visible on the Cache page.")
        let cacheOpener = app.buttons["cache-library-open"]
        XCTAssertTrue(cacheOpener.exists)
        XCTAssertTrue(app.textFields["bilibili-source"].exists)
        XCTAssertTrue(moveFocus(until: cacheOpener, direction: .down, limit: 40))
        remote.press(.select)
        let cacheList = identifiedElement("cache-library-list")
        let cacheListStatus = identifiedElement("cache-library-list-status")
        XCTAssertTrue(waitUntil(timeout: 10) { cacheList.exists })
        let cacheSearch = cacheList.textFields["cache-library-search"]
        let reload = cacheList.buttons["cache-library-search-submit"]
        if !reload.hasFocus {
            XCTAssertTrue(focusDown(until: cacheSearch, limit: 4))
            remote.press(.right)
        }
        XCTAssertTrue(waitUntil(timeout: 5) { reload.hasFocus && reload.isEnabled })
        remote.press(.select)
        XCTAssertTrue(
            waitUntil(timeout: 30) { status(cacheListStatus, contains: "Loaded 50 cached item(s)") },
            "The local-media import changed the isolated cache page. " + accessibilityDescription(cacheListStatus)
        )
        let cachedItems = cacheList.buttons.matching(identifier: "cache-library-item")
        remote.press(.left)
        XCTAssertTrue(waitUntil(timeout: 5) { cacheSearch.hasFocus })
        // Search both copies by their shared title; the pagination case covers all 55 cache rows.
        remote.press(.select)
        cacheSearch.typeText("Fixture 055")
        cacheSearch.typeText("\n")
        if keyboard.exists { remote.press(.menu) }
        XCTAssertTrue(
            waitUntil(timeout: 30) {
                status(cacheListStatus, contains: "Loaded 1 cached item(s) matching \"Fixture 055\"")
            },
            "Searching the shared title must exclude the read-only Local Media copy."
        )
        let cachedFixture = cachedItems.matching(NSPredicate(format: "label CONTAINS[c] %@", "Fixture 055"))
        XCTAssertEqual(cachedFixture.count, 1, "The cached original should appear once without its read-only copy.")
    }

    func testAutomaticTaskWatchRecoversWithoutResubmission() throws {
        executionTimeAllowance = 600
        try prepareTaskWatchScenario(source: "BV1QtjA6BEB8")
        XCUIRemote.shared.press(.select)

        let reconnecting = identifiedElement("bilibili.watch.status")
        XCTAssertTrue(
            waitUntil(timeout: 60) { status(reconnecting, contains: "Reconnecting task updates") },
            "The submitted task did not show reconnecting task updates within 60 seconds. "
                + accessibilityDescription(identifiedElement("bilibili-task-status"))
        )
        XCTAssertTrue(status(reconnecting, contains: "Reconnecting task updates"))
        let taskStatus = identifiedElement("bilibili-task-status")
        let terminalDeadline = Date().addingTimeInterval(60)
        XCTAssertTrue(
            waitUntil(timeout: max(0, terminalDeadline.timeIntervalSinceNow)) {
                status(taskStatus, contains: "Automatic recovery fixture is cached for LAN playback.")
            },
            "The original task did not reach the fixture's automatic-recovery terminal status. "
                + accessibilityDescription(taskStatus)
        )
        let resultsList = openResultsList(deadline: terminalDeadline)
        let resultStatus = resultsList.descendants(matching: .any)
            .matching(identifier: "bilibili-result-status-ui-e2e-automatic-result").element
        XCTAssertTrue(
            waitUntil(timeout: max(0, terminalDeadline.timeIntervalSinceNow)) {
                status(resultStatus, contains: "Cached")
            }
        )
        closeResultsList(resultsList, deadline: terminalDeadline)
        XCTAssertFalse(reconnecting.exists, "The terminal task must stop showing a reconnecting state.")
        XCTAssertFalse(
            identifiedElement("bilibili.watch.error").exists, "A recovered task must not retain a watch error.")
        XCTAssertFalse(identifiedElement("bilibili.watch.retry").exists, "A terminal task must not offer watch retry.")
    }

    func testManualTaskWatchReconnectPreservesPlayback() throws {
        executionTimeAllowance = 600
        try prepareTaskWatchScenario(source: "BV1uW4y1s7zN")
        XCUIRemote.shared.press(.select)

        let rootWatchError = identifiedElement("bilibili.watch.error")
        let rootReconnect = identifiedElement("bilibili.watch.retry")
        let rootReconnecting = identifiedElement("bilibili.watch.status")
        XCTAssertTrue(
            waitUntil(timeout: 100) {
                rootWatchError.exists && rootReconnect.exists && !rootReconnecting.exists
            },
            "Automatic task-watch retries did not stop with an error and the production reconnect control. "
                + accessibilityDescription(identifiedElement("bilibili-task-status"))
        )
        XCTAssertFalse(rootWatchError.label.isEmpty, "The exhausted watch error must expose user-visible text.")

        let resultReadyDeadline = Date().addingTimeInterval(20)
        let resultsList = openResultsList(deadline: resultReadyDeadline)
        let play = resultsList.buttons["bilibili-result-play-ui-e2e-manual-result"]
        XCTAssertTrue(
            waitUntil(timeout: max(0, resultReadyDeadline.timeIntervalSinceNow)) { play.exists && play.isEnabled })
        XCTAssertTrue(
            moveFocus(until: play, direction: .down, limit: 80, deadline: resultReadyDeadline),
            "Remote focus could not reach the visible result Play control. " + taskWatchFocusDescription(target: play)
        )
        XCTAssertTrue(play.isEnabled, "The fixture's task media must be playable while updates are unavailable.")
        XCUIRemote.shared.press(.select)

        let playerDeadline = Date().addingTimeInterval(20)
        let fullscreen = assertNativeFullscreenPlayer(deadline: playerDeadline)
        let timeline = fullscreenElement("playback-timeline")
        let playbackState = fullscreenElement("playback-state")
        XCTAssertTrue(isVisible(fullscreen), "Task playback must use the native fullscreen player.")
        XCTAssertTrue(timeline.waitForExistence(timeout: max(0, playerDeadline.timeIntervalSinceNow)))
        XCTAssertTrue(
            waitUntilTimelineState(
                playbackState, equals: "playing", timeout: max(0, playerDeadline.timeIntervalSinceNow))
        )

        let watchError = fullscreenElement("bilibili.watch.error")
        let reconnecting = fullscreenElement("bilibili.watch.status")
        let retryAvailable = fullscreenElement("bilibili.watch.retry-available")
        XCTAssertTrue(
            waitUntil(timeout: 15) { watchError.exists && retryAvailable.exists && !reconnecting.exists },
            "Fullscreen did not preserve the exhausted watch state and expose its retry-available observation. "
                + accessibilityDescription(fullscreenElement("bilibili-task-status"))
        )
        XCTAssertFalse(watchError.label.isEmpty, "The exhausted watch error must expose user-visible text.")

        let beforeOfflineProgress = try XCTUnwrap(waitForTimeline(timeout: 15) { $0 >= 2 })
        XCTAssertNotNil(
            waitForTimeline(timeout: 10) { $0 >= beforeOfflineProgress + 1.5 },
            "The available task media did not advance while task updates remained unavailable. "
                + accessibilityDescription(timeline)
        )
        XCTAssertTrue(watchError.exists, "The watch error should remain visible until manual reconnection.")

        let reconnect = fullscreen.buttons.matching(identifier: "bilibili.watch.retry.fullscreen").firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 5) { reconnect.exists && reconnect.isEnabled && reconnect.isHittable },
            "The fullscreen reconnect button was not exposed as an actionable control."
        )
        XCTAssertTrue(reconnect.isEnabled && reconnect.isHittable)
        XCTAssertTrue(
            moveFocusUsingRemote(until: reconnect, directions: [.down, .up, .left, .right], limitPerDirection: 8),
            "Remote focus could not reach the native Reconnect Updates control without leaving fullscreen. "
                + taskWatchFocusDescription(target: reconnect)
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) {
                reconnect.exists && reconnect.isEnabled && reconnect.isHittable && reconnect.hasFocus
            }
        )
        let beforeReconnect = try XCTUnwrap(timelineSeconds())
        XCUIRemote.shared.press(.select)
        let taskStatus = fullscreenElement("bilibili-task-status")
        let reconnectDeadline = Date().addingTimeInterval(60)
        XCTAssertTrue(
            waitUntil(timeout: max(0, reconnectDeadline.timeIntervalSinceNow)) {
                status(taskStatus, contains: "Playing Manual recovery fixture.")
            },
            "Manual reconnect did not finish observing the original task. " + accessibilityDescription(taskStatus)
        )
        XCTAssertFalse(watchError.exists, "Successful manual reconnection must clear the stale watch warning.")
        XCTAssertFalse(retryAvailable.exists, "Successful recovery must clear the retry-available model state.")
        XCTAssertTrue(waitUntilTimelineState(playbackState, equals: "playing", timeout: 10))
        XCTAssertNotNil(
            waitForTimeline(timeout: 10) { $0 >= beforeReconnect + 1 },
            "Playback did not remain progressing across manual task-watch reconnection. "
                + accessibilityDescription(timeline)
        )

        XCUIRemote.shared.press(.menu)
        assertReturnedToCachePage(origin: play, fallback: app.buttons["bilibili-results-open"])
        let recoveredResults = openResultsList(deadline: reconnectDeadline)
        XCTAssertTrue(
            waitUntil(timeout: max(0, reconnectDeadline.timeIntervalSinceNow)) {
                status(
                    recoveredResults.descendants(matching: .any)
                        .matching(identifier: "bilibili-result-status-ui-e2e-manual-result").element,
                    contains: "Cached"
                )
            }
        )
        closeResultsList(recoveredResults, deadline: reconnectDeadline)
    }

    func testSilentTaskWatchReconcilesWithoutInterruptingPlayback() throws {
        executionTimeAllowance = 600
        try prepareTaskWatchScenario(source: "BV1s7ZxqR9Kp")
        XCUIRemote.shared.press(.select)

        let taskStatus = identifiedElement("bilibili-task-status")
        let rootReconnecting = identifiedElement("bilibili.watch.status")
        let rootWatchError = identifiedElement("bilibili.watch.error")
        let rootRetry = identifiedElement("bilibili.watch.retry")
        var observedFalseWatchState = false
        let initialReadyDeadline = Date().addingTimeInterval(20)
        let playable = waitUntil(timeout: max(0, initialReadyDeadline.timeIntervalSinceNow)) {
            if status(rootReconnecting, contains: "Reconnecting task updates")
                || rootWatchError.exists || rootRetry.exists
            {
                observedFalseWatchState = true
                return true
            }
            return status(taskStatus, contains: "Silent task reconciliation fixture is ready to play.")
        }
        XCTAssertFalse(observedFalseWatchState, "A healthy silent watch exposed reconnect or retry UI.")
        XCTAssertTrue(
            playable && !observedFalseWatchState,
            "The silent task did not expose its initial playable output. " + accessibilityDescription(taskStatus)
        )
        XCTAssertFalse(status(rootReconnecting, contains: "Reconnecting task updates"))
        XCTAssertFalse(rootWatchError.exists)
        XCTAssertFalse(rootRetry.exists)

        let resultsList = openResultsList(deadline: initialReadyDeadline)
        let play = resultsList.buttons["bilibili-result-play-ui-e2e-silent-result"]
        XCTAssertTrue(
            waitUntil(timeout: max(0, initialReadyDeadline.timeIntervalSinceNow)) { play.exists && play.isEnabled })
        XCTAssertTrue(
            moveFocus(until: play, direction: .down, limit: 80, deadline: initialReadyDeadline),
            "Remote focus could not reach the silent task Play control. " + taskWatchFocusDescription(target: play)
        )
        XCTAssertTrue(play.isEnabled, "The silent task media must remain playable while its watch is open.")
        XCUIRemote.shared.press(.select)

        let playerDeadline = Date().addingTimeInterval(20)
        let fullscreen = assertNativeFullscreenPlayer(deadline: playerDeadline)
        let timeline = fullscreenElement("playback-timeline")
        let playbackState = fullscreenElement("playback-state")
        XCTAssertTrue(isVisible(fullscreen), "Task playback must use the native fullscreen player.")
        XCTAssertTrue(timeline.waitForExistence(timeout: max(0, playerDeadline.timeIntervalSinceNow)))
        XCTAssertTrue(
            waitUntilTimelineState(
                playbackState, equals: "playing", timeout: max(0, playerDeadline.timeIntervalSinceNow))
        )
        let fullscreenTaskStatus = fullscreenElement("bilibili-task-status")
        let fullscreenTaskState = fullscreenElement("bilibili-fullscreen-task-state")
        let reconnecting = fullscreenElement("bilibili.watch.status")
        let watchError = fullscreenElement("bilibili.watch.error")
        let retryAvailable = fullscreenElement("bilibili.watch.retry-available")
        XCTAssertTrue(
            fullscreenTaskStatus.exists,
            "The fullscreen read-only overlay must expose the live task/watch model status."
        )
        XCTAssertFalse(
            status(reconnecting, contains: "Reconnecting task updates")
                || watchError.exists || retryAvailable.exists,
            "A healthy silent watch must not expose reconnect or retry UI in fullscreen."
        )
        XCTAssertTrue(
            status(fullscreenTaskStatus, contains: "Playing Silent task reconciliation fixture."),
            "The fullscreen status did not preserve the playing task state. "
                + accessibilityDescription(fullscreenTaskStatus)
        )
        XCTAssertTrue(
            waitUntil(timeout: 10) { status(fullscreenTaskState, contains: "playable") },
            "The silent task did not expose its actual playable model state. "
                + accessibilityDescription(fullscreenTaskState)
        )
        let duringSilence = try XCTUnwrap(
            waitForTimeline(timeout: 15) { $0 >= 2 },
            "Silent-task playback did not start. "
                + accessibilityDescription(timeline)
        )
        XCTAssertNotNil(
            waitForTimeline(timeout: 10) { $0 >= duringSilence + 1.5 },
            "Playback did not advance while task updates were silent. " + accessibilityDescription(timeline)
        )
        let duration = try XCTUnwrap(playbackTimeline(), accessibilityDescription(timeline)).duration
        XCTAssertGreaterThanOrEqual(duration, 90, "The task media must cover the bounded reconciliation window.")

        let reconciliationDeadline = Date().addingTimeInterval(75)
        let reconciled = waitUntil(timeout: max(0, reconciliationDeadline.timeIntervalSinceNow)) {
            if status(reconnecting, contains: "Reconnecting task updates")
                || watchError.exists || retryAvailable.exists
            {
                observedFalseWatchState = true
                return true
            }
            return status(fullscreenTaskState, contains: "succeeded")
        }
        XCTAssertFalse(observedFalseWatchState, "A healthy silent watch exposed reconnect or retry UI.")
        XCTAssertTrue(
            reconciled && !observedFalseWatchState,
            "The original silent task did not reconcile to cached output within 75 seconds. "
                + accessibilityDescription(fullscreenTaskState)
        )
        XCTAssertFalse(status(reconnecting, contains: "Reconnecting task updates"))
        XCTAssertFalse(watchError.exists)
        XCTAssertFalse(retryAvailable.exists)
        XCTAssertTrue(waitUntilTimelineState(playbackState, equals: "playing", timeout: 10))
        let afterReconciliation = try XCTUnwrap(timelineSeconds(), accessibilityDescription(timeline))
        XCTAssertNotNil(
            waitForTimeline(timeout: 10) { $0 >= afterReconciliation + 1.5 },
            "Playback did not continue across silent reconciliation while fullscreen. "
                + accessibilityDescription(timeline)
        )

        XCUIRemote.shared.press(.menu)
        assertReturnedToCachePage(origin: play, fallback: app.buttons["bilibili-results-open"])
        let reconciledResults = openResultsList(deadline: reconciliationDeadline)
        XCTAssertTrue(
            waitUntil(timeout: max(0, reconciliationDeadline.timeIntervalSinceNow)) {
                status(
                    reconciledResults.descendants(matching: .any)
                        .matching(identifier: "bilibili-result-status-ui-e2e-silent-result").element,
                    contains: "Cached"
                )
            }
        )
        closeResultsList(reconciledResults, deadline: reconciliationDeadline)
    }

    func testRelaunchRestoresTaskAndExplicitPlaybackPosition() throws {
        executionTimeAllowance = 600
        let remote = XCUIRemote.shared
        try prepareResumptionScenario()
        remote.press(.select)

        let selectedResultID = "ui-e2e-resumption-result"
        let decoyResultID = "ui-e2e-resumption-decoy-result"
        let taskStatus = identifiedElement("bilibili-task-status")
        let initialResultsDeadline = Date().addingTimeInterval(75)
        XCTAssertTrue(
            waitUntil(timeout: max(0, initialResultsDeadline.timeIntervalSinceNow)) {
                status(taskStatus, contains: "2 Bilibili results are cached for LAN playback.")
            },
            "The fixture did not restore both the decoy and exact selected task results. "
                + accessibilityDescription(taskStatus)
        )

        let initialResults = openResultsList(deadline: initialResultsDeadline)
        let initialSelectedStatus = initialResults.descendants(matching: .any)
            .matching(identifier: "bilibili-result-status-\(selectedResultID)").element
        let initialDecoyStatus = initialResults.descendants(matching: .any)
            .matching(identifier: "bilibili-result-status-\(decoyResultID)").element
        let initialSelectedPlay = initialResults.buttons["bilibili-result-play-\(selectedResultID)"]
        let initialDecoyPlay = initialResults.buttons["bilibili-result-play-\(decoyResultID)"]
        let initialPlaybackState = initialResults.descendants(matching: .any)
            .matching(identifier: "bilibili-results-playback-state").element
        XCTAssertTrue(
            waitUntil(timeout: max(0, initialResultsDeadline.timeIntervalSinceNow)) {
                status(initialSelectedStatus, contains: "Cached") && status(initialDecoyStatus, contains: "Cached")
                    && initialSelectedPlay.exists && initialSelectedPlay.isEnabled
                    && initialDecoyPlay.exists && initialDecoyPlay.isEnabled
                    && initialPlaybackState.value as? String == "empty"
            },
            "The native list did not expose both the exact selected result and decoy."
        )
        XCTAssertEqual(initialPlaybackState.value as? String, "empty")
        XCTAssertTrue(
            moveFocus(until: initialDecoyPlay, direction: .down, limit: 50, deadline: initialResultsDeadline)
        )
        XCTAssertEqual(initialDecoyPlay.identifier, "bilibili-result-play-\(decoyResultID)")
        XCTAssertEqual(initialPlaybackState.value as? String, "empty")
        XCTAssertTrue(
            moveFocus(until: initialSelectedPlay, direction: .down, limit: 50, deadline: initialResultsDeadline)
        )
        XCTAssertEqual(initialSelectedPlay.identifier, "bilibili-result-play-\(selectedResultID)")
        XCTAssertEqual(initialPlaybackState.value as? String, "empty")
        remote.press(.select)
        let playerDeadline = Date().addingTimeInterval(20)
        let fullscreen = assertNativeFullscreenPlayer(deadline: playerDeadline)
        let timeline = fullscreenElement("playback-timeline")
        let playbackState = fullscreenElement("playback-state")
        XCTAssertTrue(isVisible(fullscreen), "Task playback must use the native fullscreen player.")
        XCTAssertTrue(timeline.waitForExistence(timeout: max(0, playerDeadline.timeIntervalSinceNow)))
        XCTAssertTrue(
            waitUntilTimelineState(
                playbackState, equals: "playing", timeout: max(0, playerDeadline.timeIntervalSinceNow))
        )
        XCTAssertNotNil(
            waitForTimeline(timeout: 20) { $0 >= 5 },
            "The exact selected task result did not reach a nonzero checkpoint. "
                + accessibilityDescription(timeline)
        )

        remote.press(.playPause)
        let savedCheckpoint = try pausedCheckpointBaseline(state: playbackState, timeline: timeline)
        XCTAssertGreaterThan(savedCheckpoint, 0, "The inactive checkpoint must be nonzero.")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            waitUntil(timeout: 20) { app.state == .runningBackground || app.state == .notRunning },
            "The player did not leave the foreground before termination. State: \(app.state)"
        )
        app.terminate()
        app.launchArguments = ["--ui-testing", "--ui-testing-preserve-preferences"]
        app.launch()

        let animeRoot = identifiedElement("anime-timetable-list")
        let animeTab = homeTab(identifier: "home-tab-anime", label: "Anime")
        let moviesTab = homeTab(identifier: "home-tab-movies", label: "Movies")
        let documentariesTab = homeTab(identifier: "home-tab-documentaries", label: "Documentaries")
        let localMediaTab = homeTab(identifier: "home-tab-local-media", label: "Local Media")
        let settingsTab = homeTab(identifier: "home-tab-settings", label: "Settings")
        XCTAssertTrue(animeRoot.waitForExistence(timeout: 25), "Relaunch should restore the Anime native list root.")
        XCTAssertTrue(isVisible(animeRoot))
        XCTAssertFalse(
            waitUntil(timeout: 2) { identifiedElement("player-fullscreen").exists },
            "Relaunch must not mount or autoplay the native player before explicit Continue."
        )
        let relaunchedFullscreen = identifiedElement("player-fullscreen")
        XCTAssertFalse(
            relaunchedFullscreen.exists, "Relaunch must not mount the native player before explicit Continue.")
        if relaunchedFullscreen.exists { return }
        XCTAssertFalse(
            playbackState.exists && playbackState.value as? String == "playing",
            "Playback started automatically before explicit Continue."
        )
        XCTAssertTrue(focusHomeTabFromContent(animeTab))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitUntil(timeout: 5) { moviesTab.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(isVisible(identifiedElement("movie-index-list")))
        XCTAssertTrue(focusHomeTabFromContent(moviesTab))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitUntil(timeout: 5) { documentariesTab.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(isVisible(identifiedElement("documentary-index-list")))
        XCTAssertTrue(focusHomeTabFromContent(documentariesTab))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitUntil(timeout: 5) { localMediaTab.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(waitUntil(timeout: 10) { isVisible(identifiedElement("local-media-content")) })
        XCTAssertTrue(focusHomeTabFromContent(localMediaTab))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitUntil(timeout: 5) { settingsTab.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(waitUntil(timeout: 10) { isVisible(identifiedElement("settings-tab-content")) })
        XCTAssertTrue(openCacheSettingsPage())
        let restoredResultsDeadline = Date().addingTimeInterval(75)
        guard
            waitUntil(
                timeout: max(0, restoredResultsDeadline.timeIntervalSinceNow),
                condition: {
                    status(taskStatus, contains: "2 Bilibili results are cached for LAN playback.")
                })
        else {
            XCTFail("The cached task summary was not restored after relaunch. " + accessibilityDescription(taskStatus))
            return
        }

        let resultsOpener = app.buttons["bilibili-results-open"]
        XCTAssertTrue(
            moveFocusUsingRemote(
                until: resultsOpener, directions: [.up, .down], limitPerDirection: 20, deadline: restoredResultsDeadline
            ),
            "Remote focus could not reach the explicit task-results navigation control. "
                + taskWatchFocusDescription(target: resultsOpener)
        )
        remote.press(.select)
        let resultsList = identifiedElement("bilibili-results-list")
        let resultsClose = app.buttons["bilibili-results-close"]
        let nativeSelectedStatus = resultsList.descendants(matching: .any)
            .matching(identifier: "bilibili-result-status-\(selectedResultID)").element
        let nativeDecoyStatus = resultsList.descendants(matching: .any)
            .matching(identifier: "bilibili-result-status-\(decoyResultID)").element
        let nativeSelectedPlay = resultsList.buttons["bilibili-result-play-\(selectedResultID)"]
        let nativeDecoyPlay = resultsList.buttons["bilibili-result-play-\(decoyResultID)"]
        let nativePlaybackState = resultsList.descendants(matching: .any)
            .matching(identifier: "bilibili-results-playback-state").element
        XCTAssertTrue(
            waitUntil(timeout: min(10, max(0, restoredResultsDeadline.timeIntervalSinceNow))) {
                resultsList.exists && resultsClose.exists && resultsClose.isHittable
                    && (resultsClose.hasFocus
                        || resultsList.buttons.allElementsBoundByIndex.contains {
                            $0.isHittable && $0.hasFocus
                        })
            },
            "The task-results list did not open with a usable focus target."
        )
        XCTAssertEqual(nativePlaybackState.value as? String, "empty")
        XCTAssertTrue(
            waitUntil(timeout: max(0, restoredResultsDeadline.timeIntervalSinceNow)) {
                status(nativeSelectedStatus, contains: "Cached") && status(nativeDecoyStatus, contains: "Cached")
                    && nativeSelectedPlay.exists && nativeSelectedPlay.isEnabled
                    && nativeDecoyPlay.exists && nativeDecoyPlay.isEnabled
            },
            "The native list did not restore both the exact selected result and its decoy."
        )
        XCTAssertEqual(nativePlaybackState.value as? String, "empty")
        XCTAssertTrue(moveFocus(until: nativeDecoyPlay, direction: .down, limit: 50, deadline: restoredResultsDeadline))
        XCTAssertEqual(nativeDecoyPlay.identifier, "bilibili-result-play-\(decoyResultID)")
        XCTAssertEqual(nativePlaybackState.value as? String, "empty")
        XCTAssertTrue(
            waitUntil(timeout: max(0, restoredResultsDeadline.timeIntervalSinceNow)) {
                nativeDecoyPlay.exists && nativeDecoyPlay.hasFocus && nativeDecoyPlay.isHittable
                    && nativeDecoyPlay.isEnabled
            }
        )
        XCTAssertTrue(
            moveFocus(until: nativeSelectedPlay, direction: .down, limit: 50, deadline: restoredResultsDeadline))
        XCTAssertEqual(nativeSelectedPlay.identifier, "bilibili-result-play-\(selectedResultID)")
        XCTAssertEqual(nativePlaybackState.value as? String, "empty")
        XCTAssertTrue(
            waitUntil(timeout: max(0, restoredResultsDeadline.timeIntervalSinceNow)) {
                nativeSelectedPlay.exists && nativeSelectedPlay.hasFocus && nativeSelectedPlay.isHittable
                    && nativeSelectedPlay.isEnabled
            }
        )
        XCTAssertEqual(nativePlaybackState.value as? String, "empty")
        remote.press(.menu)
        XCTAssertTrue(
            waitUntil(timeout: min(10, max(0, restoredResultsDeadline.timeIntervalSinceNow))) {
                !resultsList.exists && resultsOpener.exists && resultsOpener.hasFocus
            },
            "Closing the native results list must restore focus to its opener."
        )

        let continueButton = app.buttons["bilibili-resumption-continue"]
        let retryRestoreButton = app.buttons["bilibili-resumption-retry"]
        let forgetButton = app.buttons["bilibili-resumption-forget"]
        guard
            focusContinueFromResumptionRow(
                continueButton: continueButton,
                retryRestoreButton: retryRestoreButton,
                forgetButton: forgetButton,
                limit: 100
            )
        else {
            XCTFail(
                "Remote focus could not descend from the address landmark to enabled Continue. "
                    + taskWatchFocusDescription(target: continueButton)
            )
            return
        }
        guard
            moveFocus(until: forgetButton, direction: .right, limit: 8, deadline: restoredResultsDeadline),
            waitUntil(
                timeout: max(0, restoredResultsDeadline.timeIntervalSinceNow),
                condition: {
                    forgetButton.exists && forgetButton.hasFocus && forgetButton.isHittable && forgetButton.isEnabled
                }
            )
        else {
            XCTFail(
                "Remote focus could not align with Forget without activating the resumption row. "
                    + taskWatchFocusDescription(target: forgetButton)
            )
            return
        }
        RunLoop.current.run(until: Date().addingTimeInterval(2.2))
        XCTAssertFalse(identifiedElement("player-fullscreen").exists, "Relaunch mounted a player before Continue.")
        XCTAssertFalse(
            playbackState.exists && playbackState.value as? String == "playing",
            "Playback started while focus moved across the resumption controls."
        )

        guard
            focusContinueFromResumptionRow(
                continueButton: continueButton,
                retryRestoreButton: retryRestoreButton,
                forgetButton: forgetButton,
                limit: 100
            )
        else {
            XCTFail(
                "Remote focus could not reach enabled, hittable Continue from the resumption row. "
                    + taskWatchFocusDescription(target: continueButton)
            )
            return
        }
        remote.press(.select)

        XCTAssertTrue(
            waitUntil(timeout: 20) { isVisible(identifiedElement("player-fullscreen")) },
            "Explicit Continue did not present the native fullscreen player."
        )
        XCTAssertTrue(
            waitUntil(timeout: 30) {
                fullscreenElement("playback-resume-observation").exists
                    && playbackState.exists
                    && playbackState.value as? String == "playing"
                    && playbackResumePositionObservationMatches(
                        checkpoint: savedCheckpoint,
                        resultID: selectedResultID
                    )
            },
            "Explicit Continue did not start playback at the observed saved position for the exact result near "
                + "\(savedCheckpoint). State: \(accessibilityDescription(playbackState)); timeline: "
                + "\(accessibilityDescription(timeline)); observation: "
                + accessibilityDescription(fullscreenElement("playback-resume-observation"))
        )
        let resumeObservation = try XCTUnwrap(playbackResumeObservationValues())
        XCTAssertEqual(resumeObservation["source"], "validated-resume-seek")
        XCTAssertNotNil(UUID(uuidString: resumeObservation["requestID"] ?? ""))
        XCTAssertEqual(resumeObservation["resultID"], selectedResultID)
        let requestedPosition = try XCTUnwrap(Double(resumeObservation["requested"] ?? ""))
        let observedPosition = try XCTUnwrap(Double(resumeObservation["observed"] ?? ""))
        XCTAssertLessThanOrEqual(abs(requestedPosition - savedCheckpoint), 2)
        XCTAssertLessThanOrEqual(abs(observedPosition - savedCheckpoint), 2)
        XCTAssertLessThanOrEqual(abs(observedPosition - requestedPosition), 1)
        let restoredAt = try XCTUnwrap(timelineSeconds(), accessibilityDescription(timeline))
        XCTAssertNotNil(
            waitForTimeline(timeout: 15) { $0 >= restoredAt + 1.5 },
            "Playback did not advance after explicit Continue. \(accessibilityDescription(timeline))"
        )
    }

    private func verifyDisconnectedHomeTabTraversal(addressField: XCUIElement) {
        let remote = XCUIRemote.shared
        let anime = homeTab(identifier: "home-tab-anime", label: "Anime")
        let movies = homeTab(identifier: "home-tab-movies", label: "Movies")
        let documentaries = homeTab(identifier: "home-tab-documentaries", label: "Documentaries")
        let localMedia = homeTab(identifier: "home-tab-local-media", label: "Local Media")
        let settings = homeTab(identifier: "home-tab-settings", label: "Settings")
        XCTAssertTrue(anime.exists && movies.exists && documentaries.exists && localMedia.exists && settings.exists)
        XCTAssertTrue(isVisible(identifiedElement("settings-tab-content")))
        XCTAssertTrue(addressField.hasFocus, "The disconnected fixture must begin in Settings with address focus.")
        XCTAssertTrue(
            moveFocus(until: settings, direction: .up, limit: 30),
            "Remote focus could not reach the native Settings tab from its server field."
        )

        for expected in [localMedia, documentaries, movies, anime] {
            remote.press(.left)
            XCTAssertTrue(waitUntil(timeout: 3) { expected.hasFocus }, "Remote left did not focus the expected tab.")
        }
        remote.press(.select)
        assertDisconnectedPgcRoot(
            tab: anime, rootIdentifier: "anime-timetable-list", label: "Anime")

        XCTAssertTrue(focusHomeTabFromContent(anime))
        remote.press(.right)
        XCTAssertTrue(waitUntil(timeout: 3) { movies.hasFocus })
        remote.press(.select)
        assertDisconnectedPgcRoot(tab: movies, rootIdentifier: "movie-index-list", label: "Movies")

        XCTAssertTrue(focusHomeTabFromContent(movies))
        remote.press(.right)
        XCTAssertTrue(waitUntil(timeout: 3) { documentaries.hasFocus })
        remote.press(.select)
        assertDisconnectedPgcRoot(
            tab: documentaries, rootIdentifier: "documentary-index-list", label: "Documentaries")

        XCTAssertTrue(focusHomeTabFromContent(documentaries))
        remote.press(.right)
        XCTAssertTrue(waitUntil(timeout: 3) { localMedia.hasFocus })
        remote.press(.select)
        XCTAssertTrue(isVisible(identifiedElement("local-media-content")))
        XCTAssertTrue(focusHomeTabFromContent(localMedia))
        remote.press(.right)
        XCTAssertTrue(waitUntil(timeout: 3) { settings.hasFocus })
        remote.press(.select)
        XCTAssertTrue(isVisible(identifiedElement("settings-tab-content")))
        XCTAssertTrue(
            moveFocus(until: addressField, direction: .down, limit: 30),
            "Selecting Settings after Local Media did not restore actionable server-field focus."
        )
        XCTAssertTrue(openCacheSettingsPage())
        let cacheRoot = app.scrollViews.matching(identifier: "cache-management-content").element
        XCTAssertTrue(isVisible(cacheRoot))
        XCTAssertTrue(app.textFields["bilibili-source"].exists)
        let cacheLibrary = app.buttons["cache-library-open"]
        XCTAssertTrue(waitUntil(timeout: 5) { cacheLibrary.exists && cacheLibrary.hasFocus })
        remote.press(.menu)
        XCTAssertTrue(waitUntil(timeout: 10) { !isVisible(cacheRoot) && addressField.isEnabled })
        XCTAssertTrue(
            moveFocus(until: addressField, direction: .up, limit: 3),
            "Returning from the disconnected Cache page did not restore Settings navigation."
        )
    }

    private func assertDisconnectedPgcRoot(tab: XCUIElement, rootIdentifier: String, label: String) {
        let root = identifiedElement(rootIdentifier)
        let unavailable = root.descendants(matching: .staticText).matching(
            NSPredicate(
                format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@",
                "connect to a cache server",
                "disconnected",
                "not connected",
                "unsupported"
            )
        ).firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 10) { isVisible(root) && isVisible(unavailable) },
            "The selected \(label) root did not show its disconnected/unsupported content state. "
                + accessibilityDescription(root) + "; state: \(accessibilityDescription(unavailable))"
        )
        XCTAssertTrue(tab.exists, "The selected \(label) tab control is missing.")
    }

    private func homeTab(identifier: String, label: String) -> XCUIElement {
        let identified = identifiedElement(identifier)
        if identified.exists { return identified }
        let visibleLabel = app.buttons[label]
        if visibleLabel.exists { return visibleLabel }
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func focusHomeTabFromContent(_ tab: XCUIElement) -> Bool {
        tab.exists && tab.hasFocus || moveFocus(until: tab, direction: .up, limit: 30)
    }

    private func openCacheSettingsPage() -> Bool {
        let cacheRoot = app.scrollViews.matching(identifier: "cache-management-content").element
        if isVisible(cacheRoot) { return true }
        let settings = homeTab(identifier: "home-tab-settings", label: "Settings")
        guard settings.exists else { return false }
        guard focusHomeTabFromContent(settings) else { return false }
        let settingsRoot = identifiedElement("settings-tab-content")
        if !isVisible(settingsRoot) {
            XCUIRemote.shared.press(.select)
            guard waitUntil(timeout: 10, condition: { isVisible(settingsRoot) }) else { return false }
        }
        let cacheOpener = app.buttons["settings-cache-open"]
        guard waitUntil(timeout: 10, condition: { cacheOpener.exists && cacheOpener.isEnabled }) else { return false }
        let addressField = app.textFields["cache-server-address"]
        let refresh = app.buttons["cache-server-refresh"]
        if !cacheOpener.hasFocus {
            if !addressField.hasFocus && !refresh.hasFocus {
                guard moveFocus(until: addressField, direction: .down, limit: 4) else { return false }
            }
            if addressField.hasFocus {
                XCUIRemote.shared.press(.down)
            }
            if !cacheOpener.hasFocus && (addressField.hasFocus || refresh.hasFocus) {
                XCUIRemote.shared.press(.right)
            } else if !cacheOpener.hasFocus {
                XCUIRemote.shared.press(.up)
                if addressField.hasFocus || refresh.hasFocus {
                    XCUIRemote.shared.press(.right)
                }
            }
        }
        guard cacheOpener.hasFocus else { return false }
        XCUIRemote.shared.press(.select)
        return waitUntil(timeout: 10) { isVisible(cacheRoot) }
    }

    private func assertReturnedToCachePage(origin: XCUIElement, fallback: XCUIElement) {
        let cacheRoot = app.scrollViews.matching(identifier: "cache-management-content").element
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                !identifiedElement("player-fullscreen").exists && isVisible(cacheRoot)
            },
            "Menu must dismiss fullscreen and return to the Cache settings page."
        )
        let originFocused =
            origin.exists && origin.isEnabled
            && moveFocusUsingRemote(until: origin, directions: [.down, .up, .left, .right], limitPerDirection: 20)
            && origin.isHittable
        if !originFocused {
            XCTAssertTrue(
                fallback.exists && fallback.isEnabled
                    && moveFocusUsingRemote(
                        until: fallback, directions: [.down, .up, .left, .right], limitPerDirection: 20
                    ) && fallback.isHittable,
                "Neither the original item nor its Cache opener regained actionable focus. "
                    + taskWatchFocusDescription(target: fallback)
            )
        }
    }

    private func isVisible(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        if element.isHittable { return true }
        let frame = element.frame
        return frame.width > 0 && frame.height > 0 && frame.intersects(app.frame)
    }

    private func fullscreenElement(_ identifier: String) -> XCUIElement {
        identifiedElement("player-fullscreen").descendants(matching: .any)
            .matching(identifier: identifier).firstMatch
    }

    private func assertNativeFullscreenPlayer(deadline: Date? = nil) -> XCUIElement {
        let fullscreen = identifiedElement("player-fullscreen")
        if let deadline {
            XCTAssertTrue(
                waitUntil(timeout: max(0, deadline.timeIntervalSinceNow)) {
                    isVisible(fullscreen)
                        && fullscreenElement("playback-timeline").exists
                        && fullscreenElement("playback-state").value as? String == "playing"
                },
                "Playback did not hand off to the visible native fullscreen player with a playing timeline. "
                    + accessibilityDescription(fullscreen)
            )
        }
        XCTAssertTrue(isVisible(fullscreen), "Playback must use the native fullscreen player.")
        XCTAssertTrue(
            fullscreenElement("playback-timeline").exists && fullscreenElement("playback-state").exists,
            "Playback observations must be exposed while the fullscreen player is active."
        )
        XCTAssertFalse(identifiedElement("playback-toggle").exists, "The old inline playback control must be absent.")
        XCTAssertFalse(
            identifiedElement("player-empty-state").exists, "The fullscreen player must not show an inline placeholder."
        )
        return fullscreen
    }

    private func prepareTaskWatchScenario(source: String) throws {
        let remote = XCUIRemote.shared
        let addressField = app.textFields["cache-server-address"]
        XCTAssertTrue(addressField.waitForExistence(timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 10) { addressField.hasFocus })
        XCTAssertTrue(
            serverAddressIsEmpty(addressField), "Unexpected initial address: \(accessibilityDescription(addressField))")
        remote.press(.select)
        addressField.typeText(serverAddress)
        if app.keyboards.firstMatch.exists {
            remote.press(.menu)
        }
        XCTAssertTrue(waitUntil(timeout: 10) { !app.keyboards.firstMatch.exists })
        XCTAssertTrue(openCacheSettingsPage(), "The Bilibili controls must be reachable in the Cache settings page.")

        let sourceField = app.textFields["bilibili-source"]
        XCTAssertTrue(sourceField.waitForExistence(timeout: 15))
        XCTAssertTrue(
            focusDown(until: sourceField, limit: 80),
            "Remote focus could not reach the Bilibili source field. \(accessibilityDescription(sourceField))"
        )
        try enterSource(source, in: sourceField)

        let submit = app.buttons["bilibili-submit"]
        XCTAssertTrue(
            focusDown(until: submit, limit: 80),
            "Remote focus could not reach the visible Bilibili submit control. \(accessibilityDescription(submit))"
        )
        try requireSourceValue(source, in: sourceField, phase: "before enabling Submit")
        XCTAssertTrue(submit.isEnabled, "The single-result Bilibili input should be ready for one submission.")
    }

    private func prepareResumptionScenario() throws {
        let remote = XCUIRemote.shared
        let addressField = app.textFields["cache-server-address"]
        XCTAssertTrue(addressField.waitForExistence(timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 10) { addressField.hasFocus })
        XCTAssertTrue(serverAddressIsEmpty(addressField))
        remote.press(.select)
        addressField.typeText(serverAddress)
        addressField.typeText("\n")

        let keyboard = app.keyboards.firstMatch
        if app.keyboards.firstMatch.exists {
            remote.press(.menu)
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) { !keyboard.exists },
            "The address keyboard did not dismiss after submission."
        )

        let refresh = app.buttons["cache-server-refresh"]
        let libraryStatus = app.staticTexts["cache-library-status"]
        XCTAssertTrue(
            waitUntil(timeout: 60) { refresh.exists && refresh.isEnabled },
            "Refresh did not become enabled after address submission. Status: \(accessibilityDescription(libraryStatus))"
        )
        XCTAssertTrue(
            waitUntil(timeout: 10) { addressField.hasFocus || refresh.hasFocus },
            "Submission did not return focus to the address controls. " + connectionFocusDescription()
        )
        XCTAssertTrue(
            focusDown(until: refresh, limit: 3),
            "The refresh control below the address field did not receive remote focus. "
                + connectionFocusDescription()
        )
        remote.press(.select)
        XCTAssertTrue(
            waitUntil(timeout: 45) { status(libraryStatus, contains: "Loaded 0 cached item(s)") },
            "The production Connect flow did not persist the fixture endpoint. "
                + accessibilityDescription(libraryStatus)
        )
        XCTAssertTrue(openCacheSettingsPage(), "The Bilibili controls must be reachable in the Cache settings page.")

        let sourceField = app.textFields["bilibili-source"]
        XCTAssertTrue(
            focusDown(until: sourceField, limit: 80),
            "Remote focus could not reach the Bilibili source field. " + accessibilityDescription(sourceField)
        )
        let source = "BV1xK4y1P7mN"
        try enterSource(source, in: sourceField)

        let submit = app.buttons["bilibili-submit"]
        XCTAssertTrue(
            focusDown(until: submit, limit: 80),
            "Remote focus could not reach the task submit control. " + accessibilityDescription(submit)
        )
        try requireSourceValue(source, in: sourceField, phase: "before enabling Submit")
        XCTAssertTrue(submit.isEnabled)
    }

    private func enterSource(_ source: String, in field: XCUIElement) throws {
        let remote = XCUIRemote.shared
        remote.press(.select)
        let keyboard = app.keyboards.firstMatch
        // Remote UI focus may leave the source field when the native keyboard opens.
        guard waitUntil(timeout: 5, condition: { keyboard.exists }) else {
            throw SourceInputError(
                description: "Bilibili editing keyboard did not appear after selecting the source field. "
                    + sourceInputDescription(field, expected: source)
            )
        }

        var expectedPrefix = ""
        for character in source {
            expectedPrefix.append(character)
            field.typeText(String(character))
            guard waitUntil(timeout: 2, condition: { field.value as? String == expectedPrefix }) else {
                throw SourceInputError(
                    description: "Bilibili source input stopped before accepting the next character. "
                        + sourceInputDescription(
                            field, expected: source, valueWhileEditing: field.value as? String
                        )
                )
            }
        }

        let valueWhileEditing = field.value as? String
        try requireSourceValue(source, in: field, phase: "while editing, before keyboard dismissal")

        remote.press(.menu)
        guard waitUntil(timeout: 10, condition: { !keyboard.exists }) else {
            throw SourceInputError(
                description: "Bilibili source keyboard did not dismiss. "
                    + sourceInputDescription(
                        field, expected: source, valueWhileEditing: valueWhileEditing
                    )
            )
        }
        try requireSourceValue(
            source, in: field, phase: "after keyboard dismissal", valueWhileEditing: valueWhileEditing)
    }

    private func requireSourceValue(
        _ expected: String,
        in field: XCUIElement,
        phase: String,
        valueWhileEditing: String? = nil
    ) throws {
        guard field.value as? String == expected else {
            throw SourceInputError(
                description: "Bilibili source value mismatch \(phase). "
                    + sourceInputDescription(
                        field, expected: expected, valueWhileEditing: valueWhileEditing
                    )
            )
        }
    }

    private func sourceInputDescription(
        _ field: XCUIElement,
        expected: String,
        valueWhileEditing: String? = nil
    ) -> String {
        "expected=\(boundedTextDescription(expected)), actual=\(boundedTextDescription(field.value as? String)), "
            + "valueWhileEditing=\(boundedTextDescription(valueWhileEditing)), "
            + "fieldFocused=\(field.hasFocus), keyboardPresent=\(app.keyboards.firstMatch.exists)"
    }

    private func boundedTextDescription(_ value: String?) -> String {
        guard let value else { return "<non-string>" }
        let prefix = String(decoding: value.utf8.prefix(48), as: UTF8.self)
        return "utf8Length=\(value.utf8.count), prefix=\(String(reflecting: prefix))"
    }

    private func pausedCheckpointBaseline(state: XCUIElement, timeline: XCUIElement) throws -> Double {
        XCTAssertTrue(
            waitUntilTimelineState(state, equals: "paused", timeout: 10),
            "Pause did not settle before checkpointing. \(accessibilityDescription(state)); "
                + "timeline: \(accessibilityDescription(timeline))"
        )
        let baseline = try XCTUnwrap(timelineSeconds(), accessibilityDescription(timeline))
        RunLoop.current.run(until: Date().addingTimeInterval(2.2))
        let current = try XCTUnwrap(timelineSeconds(), accessibilityDescription(timeline))
        XCTAssertEqual(state.value as? String, "paused")
        XCTAssertLessThanOrEqual(
            abs(current - baseline),
            1,
            "Playback time moved while paused before the relaunch checkpoint. Baseline: \(baseline); current: \(current)"
        )
        return current
    }

    private func taskWatchFocusDescription(target: XCUIElement) -> String {
        let submit = app.buttons["bilibili-submit"]
        let reconnect = identifiedElement("bilibili.watch.retry")
        let focusedControl = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true"))
            .firstMatch
        let focusedDescription =
            focusedControl.exists
            ? "id=\(focusedControl.identifier.debugDescription), label=\(focusedControl.label.debugDescription)"
            : "none"
        let targetExists = target.exists
        return "targetExists=\(targetExists), targetEnabled=\(targetExists && target.isEnabled), "
            + "targetHittable=\(targetExists && target.isHittable), targetFocused=\(targetExists && target.hasFocus), "
            + "submitFocused=\(submit.exists && submit.hasFocus), "
            + "reconnectFocused=\(reconnect.exists && reconnect.hasFocus), focusedControl={\(focusedDescription)}; "
            + "target: \(accessibilityDescription(target))"
    }

    private func identifiedElement(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).element
    }

    private func status(_ element: XCUIElement, contains expectedText: String) -> Bool {
        guard element.exists else { return false }
        return element.label.contains(expectedText) || (element.value as? String)?.contains(expectedText) == true
    }

    private func serverAddressIsEmpty(_ element: XCUIElement) -> Bool {
        guard let value = element.value as? String else { return false }
        return value.isEmpty || value == element.placeholderValue
    }

    private func accessibilityDescription(_ element: XCUIElement) -> String {
        guard element.exists else { return "exists=false" }
        return "label=\(element.label.debugDescription), value=\(String(describing: element.value))"
    }

    private func connectionFocusDescription() -> String {
        let address = app.textFields["cache-server-address"]
        let refresh = app.buttons["cache-server-refresh"]
        return "addressFocused=\(address.hasFocus), refreshFocused=\(refresh.hasFocus), "
            + "refreshEnabled=\(refresh.isEnabled), keyboardPresent=\(app.keyboards.firstMatch.exists), "
            + "status: \(accessibilityDescription(app.staticTexts["cache-library-status"]))"
    }

    private func libraryFocusDescription() -> String {
        let items = app.buttons.matching(identifier: "cache-library-item").allElementsBoundByIndex
        let focused = items.first(where: { $0.hasFocus }).map { accessibilityDescription($0) } ?? "none"
        return "focusedLibraryItem: \(focused); materializedLibraryItems: \(items.count)"
    }

    private func focusDown(until element: XCUIElement, limit: Int) -> Bool {
        moveFocus(until: element, direction: .down, limit: limit)
    }

    private func listButtonHasFocus(_ identifier: String) -> Bool {
        if app.buttons.matching(identifier: identifier).allElementsBoundByIndex.contains(where: { $0.hasFocus }) {
            return true
        }
        // tvOS may assign focus to the native list cell rather than its nested button.
        return app.cells.containing(.button, identifier: identifier).allElementsBoundByIndex.contains { $0.hasFocus }
    }

    private func focusDownToListButton(_ identifier: String, limit: Int) -> Bool {
        for _ in 0..<limit {
            if listButtonHasFocus(identifier) { return true }
            XCUIRemote.shared.press(.down)
        }
        return listButtonHasFocus(identifier)
    }

    private func openResultsList(deadline: Date? = nil) -> XCUIElement {
        let list = identifiedElement("bilibili-results-list")
        if list.exists { return list }
        let cacheRoot = app.scrollViews.matching(identifier: "cache-management-content").element
        let opener = app.buttons["bilibili-results-open"]
        let sourceField = app.textFields["bilibili-source"]
        let submit = app.buttons["bilibili-submit"]
        let direction: XCUIRemote.Button = sourceField.hasFocus || submit.hasFocus ? .up : .down
        XCTAssertTrue(isVisible(cacheRoot), "Task results can only open from the Cache settings page.")
        XCTAssertTrue(
            moveFocus(until: opener, direction: direction, limit: 100, deadline: deadline),
            "Remote focus could not reach the explicit task-results opener. "
                + taskWatchFocusDescription(target: opener)
        )
        XCUIRemote.shared.press(.select)
        let close = app.buttons["bilibili-results-close"]
        let openTimeout = min(10, max(0, deadline?.timeIntervalSinceNow ?? 10))
        XCTAssertTrue(
            waitUntil(timeout: openTimeout) {
                list.exists && close.exists && close.isHittable
                    && (close.hasFocus
                        || list.buttons.allElementsBoundByIndex.contains { $0.isHittable && $0.hasFocus })
            },
            "The native task-results list did not open with a focused, hittable control."
        )
        return list
    }

    private func closeResultsList(_ list: XCUIElement, deadline: Date? = nil) {
        let opener = app.buttons["bilibili-results-open"]
        let close = app.buttons["bilibili-results-close"]
        XCTAssertTrue(list.exists && close.exists && close.isHittable)
        XCUIRemote.shared.press(.menu)
        let closeTimeout = min(10, max(0, deadline?.timeIntervalSinceNow ?? 10))
        XCTAssertTrue(
            waitUntil(timeout: closeTimeout) { !list.exists && opener.exists && opener.hasFocus },
            "Closing task results must restore focus to its opener."
        )
    }

    private func focusContinueFromResumptionRow(
        continueButton: XCUIElement,
        retryRestoreButton: XCUIElement,
        forgetButton: XCUIElement,
        limit: Int
    ) -> Bool {
        let rowControls = [continueButton, retryRestoreButton, forgetButton]
        var presses = 0

        while presses < limit && !rowControls.contains(where: { $0.exists && $0.hasFocus }) {
            XCUIRemote.shared.press(.down)
            presses += 1
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        guard rowControls.contains(where: { $0.exists && $0.hasFocus }) else { return false }

        while presses < limit && !(continueButton.exists && continueButton.hasFocus) {
            XCUIRemote.shared.press(.left)
            presses += 1
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }

        return continueButton.exists && continueButton.hasFocus && continueButton.isHittable && continueButton.isEnabled
    }

    private func moveFocus(
        until element: XCUIElement,
        direction: XCUIRemote.Button,
        limit: Int,
        deadline: Date? = nil
    ) -> Bool {
        for _ in 0..<limit {
            if let deadline, Date() >= deadline { return false }
            let isFocused = element.exists && element.hasFocus
            if let deadline, Date() >= deadline { return false }
            if isFocused {
                return true
            }
            if let deadline, Date() >= deadline { return false }
            XCUIRemote.shared.press(direction)
            let remaining = deadline?.timeIntervalSinceNow ?? 0.15
            guard remaining > 0 else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(min(0.15, remaining)))
        }
        guard deadline.map({ Date() < $0 }) ?? true else { return false }
        let isFocused = element.exists && element.hasFocus
        return (deadline.map { Date() < $0 } ?? true) && isFocused
    }

    private func moveFocusUsingRemote(
        until element: XCUIElement,
        directions: [XCUIRemote.Button],
        limitPerDirection: Int,
        deadline: Date? = nil
    ) -> Bool {
        for direction in directions {
            if deadline.map({ Date() >= $0 }) ?? false { return false }
            if element.exists && element.hasFocus { return true }
            if moveFocus(until: element, direction: direction, limit: limitPerDirection, deadline: deadline) {
                return true
            }
        }
        return element.exists && element.hasFocus && (deadline.map { Date() < $0 } ?? true)
    }

    private func playbackTimeline() -> (current: Double, duration: Double)? {
        let value = fullscreenElement("playback-timeline").value
        guard
            let string = value as? String,
            let separator = string.firstIndex(of: "/"),
            let current = Double(string[..<separator]),
            let duration = Double(string[string.index(after: separator)...])
        else { return nil }
        return (current, duration)
    }

    private func timelineSeconds() -> Double? {
        playbackTimeline()?.current
    }

    private func playbackResumeObservationValues() -> [String: String]? {
        let value = fullscreenElement("playback-resume-observation").value as? String
        guard let value, let data = value.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
    }

    private func playbackResumePositionObservationMatches(checkpoint: Double, resultID: String) -> Bool {
        guard let observation = playbackResumeObservationValues(),
            let requested = Double(observation["requested"] ?? ""),
            let observed = Double(observation["observed"] ?? ""),
            requested.isFinite,
            observed.isFinite
        else { return false }
        return observation["source"] == "validated-resume-seek"
            && UUID(uuidString: observation["requestID"] ?? "") != nil
            && observation["resultID"] == resultID
            && abs(requested - checkpoint) <= 2
            && abs(observed - checkpoint) <= 2
            && abs(observed - requested) <= 1
    }

    private func waitForTimeline(timeout: TimeInterval, matching predicate: (Double) -> Bool) -> Double? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let seconds = timelineSeconds(), predicate(seconds) {
                return seconds
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return nil
    }

    private func waitUntilTimelineState(
        _ element: XCUIElement,
        equals expectedValue: String,
        timeout: TimeInterval
    ) -> Bool {
        waitUntil(timeout: timeout) { element.exists && element.value as? String == expectedValue }
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return condition()
    }

}
