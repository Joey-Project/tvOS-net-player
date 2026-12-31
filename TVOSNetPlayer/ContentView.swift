import SwiftUI
import AVKit
import UIKit
import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import TVOSNetPlayerCore
import TVOSNetPlayerCacheClient

struct ContentView: View {
    @ObservedObject var model: PlayerViewModel
    @ObservedObject var cacheModel: CacheLibraryViewModel
    @ObservedObject var discoveryModel: CacheServerDiscoveryViewModel
    @ObservedObject var bilibiliModel: BilibiliTaskViewModel
    @ObservedObject var bilibiliLoginModel: BilibiliLoginViewModel
    @StateObject private var localMediaModel = LocalMediaLibraryViewModel()
    @StateObject private var pgcBrowseModel = BilibiliPgcBrowseViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingDeleteItem: CacheLibraryItem?
    @State private var selectedHomeTab: HomeTab
    @State private var isCacheManagementPresented = false
    @State private var activeFullscreen: FullscreenRoute?
    @State private var presentedFullscreenRoute: FullscreenRoute?
    @State private var mediaDirectoryPresentation: MediaDirectorySettingsPresentation?
    @State private var mediaDirectoryExitRequestID: UUID?
    @Namespace private var mediaDirectoryFocusScope
    @Namespace private var cacheManagementFocusScope
    @State private var pgcBrowsePresentationID = UUID()
    @State private var pgcResolutionTask: Task<Void, Never>?
    @State private var pgcResolutionPresentationID: UUID?
    @State private var pgcResolutionEndpoint: CacheServerEndpoint?
    @State private var failedPgcSeason: BilibiliPgcTitle?
    @State private var pgcSeasonResolutionError: String?
    @State private var pgcEpisodeTitle: BilibiliPgcTitle?
    @State private var pgcEpisodeOrder: PgcEpisodeOrder = .ascending
    @State private var pgcEpisodeJumpText = ""
    @State private var pgcEpisodeNavigationMessage: String?
    @State private var isNavigatingPgcEpisodes = false
    @State private var pgcEpisodeNavigationID: UUID?
    @State private var pgcPlaybackLaunchID: UUID?
    @State private var pgcPlaybackAutoLaunchID: UUID?
    @State private var pgcPlaybackErrorMessage: String?
    @State private var pendingPgcPlayback: PendingPgcPlayback?
    @State private var candidateReturnFocus: FocusedControl = .bilibiliCandidatesOpen
    @State private var candidateFlowEndpoint: CacheServerEndpoint?
    @State private var isLoginQRPresented = false
    @State private var isResolverSettingsPresented = false
    @State private var isMovieFiltersPresented = false
    @State private var activePgcFilterKind: BilibiliPgcIndexKind?
    @State private var activePgcSearchScope: BilibiliPgcSearchScope?
    @State private var animeBrowseMode: AnimeBrowseMode = .timetable
    @State private var isAutoDiscoveryConnecting = false
    @State private var failedAutoDiscoveryServerIDs: Set<String> = []
    @State private var needsSavedPlaybackRevalidation = false
    @State private var hasAttemptedInitialConfiguredRefresh = false
    @State private var isPlaybackPresentationPending = false
    @State private var playbackReturnTab: HomeTab = .settings
    @State private var playbackReturnFocus: FocusedControl = .cacheLibraryOpen
    @State private var isLocalMediaPlaybackPreparing = false
    @State private var localMediaPlaybackError: String?
    @State private var retainedFullscreenPosition: RetainedFullscreenPosition?
    @State private var fullscreenResumeAttempt: FullscreenResumeAttempt?
    @State private var fullscreenResumeFailure: String?
    @FocusState private var focusedControl: FocusedControl?
    private let autoDiscoveryRetryDelay: Duration = .seconds(30)
    private let fullscreenResumePositionTolerance: TimeInterval = 0.35

    init(
        model: PlayerViewModel,
        cacheModel: CacheLibraryViewModel,
        discoveryModel: CacheServerDiscoveryViewModel,
        bilibiliModel: BilibiliTaskViewModel,
        bilibiliLoginModel: BilibiliLoginViewModel
    ) {
        self.model = model
        self.cacheModel = cacheModel
        self.discoveryModel = discoveryModel
        self.bilibiliModel = bilibiliModel
        self.bilibiliLoginModel = bilibiliLoginModel
        _selectedHomeTab = State(initialValue: cacheModel.hasServerAddress ? .anime : .settings)
    }

    private enum HomeTab: String, CaseIterable, Hashable, Identifiable {
        case anime
        case movies
        case documentaries
        case localMedia
        case settings

        var id: String { rawValue }
    }

    private enum AnimeBrowseMode: String, CaseIterable, Hashable, Identifiable {
        case timetable
        case catalog

        var id: String { rawValue }

        var title: String {
            switch self {
            case .timetable: "Timetable"
            case .catalog: "Catalog"
            }
        }
    }

    private enum FullscreenRoute: Identifiable, Equatable {
        case cacheLibrary
        case bilibiliCandidates
        case pgcEpisodes
        case bilibiliResults
        case player

        var id: String {
            switch self {
            case .cacheLibrary: "cacheLibrary"
            case .bilibiliCandidates: "bilibiliCandidates"
            case .pgcEpisodes: "pgcEpisodes"
            case .bilibiliResults: "bilibiliResults"
            case .player: "player"
            }
        }
    }

    private struct MediaDirectorySettingsPresentation: Identifiable, Equatable {
        let id = UUID()
        let endpoint: CacheServerEndpoint
        let startsInFolderBrowser: Bool
        let returnFocus: FocusedControl
    }

    private enum FocusedControl: Hashable {
        case cacheServerField
        case refreshButton
        case localMediaRefresh
        case localMediaAdd
        case localMediaBack
        case localMediaRoot(String)
        case localMediaFolder(String)
        case localMediaFile(String)
        case cacheManagementOpen
        case cacheLibraryOpen
        case mediaDirectorySettings
        case resumeActivePlayback(HomeTab)
        case animeTimetableOpen
        case movieIndexOpen
        case cacheSearchField
        case cacheSearchButton
        case cacheLoadMoreButton
        case bilibiliField
        case bilibiliSubmitButton
        case bilibiliContinueButton
        case bilibiliRetryRestoreButton
        case bilibiliForgetButton
        case bilibiliCandidateLoadMoreButton
        case bilibiliCandidatesOpen
        case pgcAnimeSeason(AnimeTimetableEntryID)
        case pgcMovieSeason(UInt64)
        case pgcMovieLoadMore
        case pgcCatalogSeason(BilibiliPgcIndexKind, UInt64)
        case pgcCatalogLoadMore(BilibiliPgcIndexKind)
        case pgcEpisodeCandidate(String)
        case pgcEpisodeJump
        case pgcEpisodeJumpButton
        case pgcEpisodeFirst
        case pgcEpisodeLatest
        case pgcEpisodeLoadMore
        case pgcEpisodeCancel
        case bilibiliResultsOpen
        case bilibiliTaskResultsLoadMoreButton
        case bilibiliTaskResultsRetryButton
        case urlField
        case playButton
        case playbackToggleButton
        case playbackSkipBackwardButton
        case playbackSkipForwardButton
        case retryFullscreenResume
    }

    private struct AnimeTimetableEntryID: Hashable {
        let seasonID: UInt64
        let episodeID: UInt64?
    }

    private struct AnimeTimetableEntry: Identifiable {
        let id: AnimeTimetableEntryID
        let title: BilibiliPgcTitle
    }

    private enum PgcEpisodeOrder: String, CaseIterable, Identifiable {
        case ascending
        case descending

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ascending: "Ascending"
            case .descending: "Descending"
            }
        }
    }

    private struct PendingPgcPlayback {
        let launchID: UUID
        let title: BilibiliPgcTitle
        let target: BilibiliPgcPlaybackTarget
        let endpoint: CacheServerEndpoint
        let returnTab: HomeTab
        let returnFocus: FocusedControl
        let manualInteractionSequence: Int
        let expectsEpisodePage: Bool
    }

    private struct RetainedFullscreenPosition {
        let player: AVPlayer
        let item: AVPlayerItem
        let seconds: TimeInterval
    }

    private struct FullscreenResumeAttempt: Identifiable {
        let id = UUID()
        let checkpoint: RetainedFullscreenPosition
    }

    private enum PgcBrowseList: String, Identifiable, Equatable {
        case animeTimetable
        case animeCatalog
        case movieIndex
        case documentaryCatalog
        case pgcSearch

        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            settingsSheetsHomeTabView
                .opacity(mediaDirectoryPresentation == nil && !isCacheManagementPresented ? 1 : 0)
                .allowsHitTesting(mediaDirectoryPresentation == nil && !isCacheManagementPresented)
                .disabled(mediaDirectoryPresentation != nil || isCacheManagementPresented)
                .accessibilityHidden(mediaDirectoryPresentation != nil || isCacheManagementPresented)
            if isCacheManagementPresented {
                cacheManagementContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.ignoresSafeArea())
                    .zIndex(1)
            }
            if let presentation = mediaDirectoryPresentation {
                MediaDirectorySettingsSheet(
                    endpoint: presentation.endpoint,
                    startInFolderBrowser: presentation.startsInFolderBrowser,
                    exitRequestID: mediaDirectoryExitRequestID,
                    onClose: { closeMediaDirectorySettings(presentation) }
                ) {
                    await refreshAfterMediaDirectorySave()
                }
                .focusScope(mediaDirectoryFocusScope)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
                .zIndex(1)
                #if os(tvOS)
                    .onExitCommand { requestMediaDirectoryClose() }
                #endif
                .preferredColorScheme(.dark)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .fullScreenCover(item: $activeFullscreen, onDismiss: handleFullscreenDismissal) { route in
            fullscreenDestination(for: route)
        }
        .sheet(isPresented: $isMovieFiltersPresented) {
            BilibiliMovieFiltersSheet(model: pgcBrowseModel) { query in
                Task { await pgcBrowseModel.applyMovieQuery(query) }
            }
        }
        .sheet(item: $activePgcFilterKind) { kind in
            BilibiliPgcFiltersSheet(
                kind: kind,
                title: pgcFilterSheetTitle(for: kind),
                model: pgcBrowseModel
            ) { query in
                Task { await pgcBrowseModel.applyCatalogQuery(query, for: kind) }
            }
        }
        .sheet(item: $activePgcSearchScope) { scope in
            BilibiliPgcSearchSheet(
                model: pgcBrowseModel,
                initialScope: scope,
                canSelectTitle: bilibiliModel.canPreparePgcSeason && cacheModel.bilibiliPgcBrowseEndpoint != nil,
                isResolving: bilibiliModel.isResolving,
                resolutionError: pgcSeasonResolutionError,
                onSearchContextChanged: {
                    failedPgcSeason = nil
                    pgcSeasonResolutionError = nil
                }
            ) { title in
                activePgcSearchScope = nil
                selectPgcTitle(title, fromSearch: true)
            }
        }
    }

    private var settingsSheetsHomeTabView: some View {
        navigationObservedHomeTabView
            .sheet(isPresented: $isLoginQRPresented) {
                bilibiliLoginQRSheet
            }
            .sheet(isPresented: $isResolverSettingsPresented) {
                if let endpoint = cacheModel.resolverSettingsEndpoint {
                    ResolverSettingsSheet(endpoint: endpoint)
                }
            }
    }

    private var homeTabView: some View {
        TabView(selection: $selectedHomeTab) {
            animeTimetableListScreen
                .tabItem { Label("Anime", systemImage: "calendar").accessibilityIdentifier("home-tab-anime") }
                .tag(HomeTab.anime)

            movieIndexListScreen
                .tabItem { Label("Movies", systemImage: "film.stack").accessibilityIdentifier("home-tab-movies") }
                .tag(HomeTab.movies)

            documentaryIndexListScreen
                .tabItem {
                    Label("Documentaries", systemImage: "globe.asia.australia")
                        .accessibilityIdentifier("home-tab-documentaries")
                }
                .tag(HomeTab.documentaries)

            localMediaContent
                .tabItem { Label("Local Media", systemImage: "folder").accessibilityIdentifier("home-tab-local-media") }
                .tag(HomeTab.localMedia)

            settingsTabContent
                .tabItem { Label("Settings", systemImage: "gearshape").accessibilityIdentifier("home-tab-settings") }
                .tag(HomeTab.settings)
        }
        .preferredColorScheme(.dark)
    }

    private var serverObservedHomeTabView: some View {
        homeTabView
            .task(id: cacheModel.serverAddressText) {
                await bilibiliModel.restoreSavedTask(serverAddressText: cacheModel.serverAddressText)
            }
            .onAppear(perform: handleHomeAppear)
            .onDisappear {
                bilibiliLoginModel.deactivate()
            }
            .onChange(of: cacheModel.serverAddressText) { _, newValue in
                if !isUITesting {
                    Task {
                        await bilibiliLoginModel.activate(serverAddressText: newValue)
                    }
                }
            }
            .onChange(of: cacheModel.bilibiliPgcBrowseEndpoint) { _, endpoint in
                handlePgcBrowseEndpointChange(endpoint)
            }
            .onChange(of: cacheModel.localMediaBrowseEndpoint) { _, endpoint in
                localMediaModel.invalidateEndpoint(endpoint)
            }
            .onChange(of: cacheModel.cacheRoots) { _, _ in
                localMediaModel.reset()
            }
            .onChange(of: bilibiliLoginModel.verificationQRPayload) { _, payload in
                isLoginQRPresented = payload != nil
            }
    }

    private var playbackObservedHomeTabView: some View {
        serverObservedHomeTabView
            .onChange(of: discoveryModel.discoveredServers) { _, _ in
                if !isUITesting {
                    Task {
                        await autoConnectDiscoveredServerIfNeeded()
                    }
                }
            }
            .onChange(of: model.playbackProgressStatusRefreshRequestID) { _, _ in
                Task {
                    await refreshPlaybackProgressStatus()
                }
            }
            .onChange(of: model.loadedURL) { _, _ in
                presentPendingPlaybackIfReady()
            }
            .onChange(of: model.isPlaybackPositionUnrestored) { _, _ in
                presentPendingPlaybackIfReady()
            }
    }

    private var taskObservedHomeTabView: some View {
        playbackObservedHomeTabView
            .onChange(of: bilibiliModel.taskResults) { _, _ in
                attemptPendingPgcPlayback()
            }
            .onChange(of: bilibiliModel.taskResultsErrorMessage) { _, _ in
                attemptPendingPgcPlayback()
            }
            .onChange(of: bilibiliModel.isLoadingMoreTaskResults) { _, _ in
                attemptPendingPgcPlayback()
            }
            .onChange(of: bilibiliModel.currentTask?.state) { _, _ in
                attemptPendingPgcPlayback()
            }
    }

    private var navigationObservedHomeTabView: some View {
        taskObservedHomeTabView
            .onChange(of: selectedHomeTab) { oldTab, newTab in
                handleSelectedHomeTabChange(from: oldTab, to: newTab)
            }
            .onChange(of: scenePhase) { previousPhase, phase in
                handleScenePhaseChange(from: previousPhase, to: phase)
            }
    }

    private func handlePgcBrowseEndpointChange(_ endpoint: CacheServerEndpoint?) {
        invalidatePgcResolution()
        pgcBrowseModel.useSupportedEndpoint(endpoint)
        if candidateFlowEndpoint != nil, candidateFlowEndpoint != endpoint {
            candidateFlowEndpoint = nil
            if activeFullscreen == .bilibiliCandidates {
                dismissFullscreen(.bilibiliCandidates)
            } else if activeFullscreen == .pgcEpisodes {
                dismissFullscreen(.pgcEpisodes)
            }
        }
    }

    @ViewBuilder
    private func fullscreenDestination(for route: FullscreenRoute) -> some View {
        switch route {
        case .cacheLibrary:
            cacheLibraryListScreen
        case .bilibiliCandidates:
            bilibiliCandidatesListScreen
        case .pgcEpisodes:
            pgcEpisodesListScreen
        case .bilibiliResults:
            bilibiliResultsListScreen
        case .player:
            if let player = model.player {
                nativePlayerScreen(player)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
    }

    private func handleHomeAppear() {
        pgcBrowseModel.useSupportedEndpoint(cacheModel.bilibiliPgcBrowseEndpoint)
        if !isUITesting {
            discoveryModel.start()
            Task {
                await bilibiliLoginModel.activate(serverAddressText: cacheModel.serverAddressText)
            }
        }
        focusedControl = cacheModel.hasServerAddress ? nil : .cacheServerField
        if !isUITesting, cacheModel.hasServerAddress, !hasAttemptedInitialConfiguredRefresh {
            hasAttemptedInitialConfiguredRefresh = true
            let address = cacheModel.serverAddressText
            Task {
                guard cacheModel.serverAddressText == address else { return }
                _ = await cacheModel.refresh()
            }
        }
        if !isUITesting {
            Task {
                await autoConnectDiscoveredServerIfNeeded()
            }
        }
    }

    private func handleSelectedHomeTabChange(from oldTab: HomeTab, to newTab: HomeTab) {
        if oldTab != newTab,
            matchesPgcTab(oldTab),
            pgcResolutionTask != nil
        {
            invalidatePgcResolution()
        }
        if oldTab != newTab {
            pendingPgcPlayback = nil
            pgcPlaybackLaunchID = nil
            pgcPlaybackAutoLaunchID = nil
        }
        if newTab == .settings, !cacheModel.hasServerAddress {
            focusedControl = .cacheServerField
        } else {
            focusedControl = nil
        }
    }

    private func handleScenePhaseChange(from previousPhase: ScenePhase, to phase: ScenePhase) {
        if phase == .inactive || phase == .background {
            model.checkpointPlayback()
            if previousPhase == .active {
                needsSavedPlaybackRevalidation = true
            }
        } else if phase == .active, needsSavedPlaybackRevalidation {
            needsSavedPlaybackRevalidation = false
            let address = cacheModel.serverAddressText
            Task {
                guard cacheModel.serverAddressText == address else { return }
                await bilibiliModel.revalidateSavedPlaybackOnActivation(serverAddressText: address)
            }
        }
    }

    private func matchesPgcTab(_ tab: HomeTab) -> Bool {
        switch tab {
        case .anime, .movies, .documentaries: true
        case .localMedia, .settings: false
        }
    }

    private func pgcFilterSheetTitle(for kind: BilibiliPgcIndexKind) -> String {
        switch kind {
        case .anime: "Anime Filters"
        case .movie: "Movie Filters"
        case .documentary: "Documentary Filters"
        case .guochuang: "Guochuang Filters"
        }
    }

    private func presentMediaDirectorySettings(
        startInFolderBrowser: Bool = false,
        returnFocus: FocusedControl
    ) {
        guard canPresentFullscreen,
            !isPlaybackPresentationPending,
            let endpoint = cacheModel.mediaDirectorySettingsEndpoint
        else { return }
        mediaDirectoryPresentation = MediaDirectorySettingsPresentation(
            endpoint: endpoint,
            startsInFolderBrowser: startInFolderBrowser,
            returnFocus: returnFocus
        )
    }

    private func presentCacheManagement() {
        guard canPresentFullscreen, !isPlaybackPresentationPending else { return }
        isCacheManagementPresented = true
        focusedControl = .cacheLibraryOpen
    }

    private func closeCacheManagement() {
        guard isCacheManagementPresented, activeFullscreen == nil else { return }
        isCacheManagementPresented = false
        focusedControl = .cacheManagementOpen
        presentPendingPlaybackIfReady()
    }

    private func refreshAfterMediaDirectorySave() async {
        _ = await cacheModel.refresh()
        localMediaModel.reset()
        localMediaPlaybackError = nil
    }

    private func refreshLocalMedia() {
        localMediaPlaybackError = nil
        if localMediaModel.currentRoot != nil {
            Task {
                await localMediaModel.reload()
                focusFirstLocalMediaEntry()
            }
        } else {
            Task {
                _ = await cacheModel.refresh()
                localMediaModel.invalidateEndpoint(cacheModel.localMediaBrowseEndpoint)
            }
        }
    }

    private func openLocalMediaRoot(_ root: CacheRoot) {
        guard let endpoint = cacheModel.localMediaBrowseEndpoint else { return }
        localMediaPlaybackError = nil
        Task {
            await localMediaModel.openRoot(root, endpoint: endpoint)
            focusFirstLocalMediaEntry()
        }
    }

    private func openLocalMediaFolder(_ entry: LocalMediaEntry) {
        guard entry.isDirectory, !localMediaModel.isLoading else { return }
        localMediaPlaybackError = nil
        Task {
            await localMediaModel.openFolder(entry)
            focusFirstLocalMediaEntry()
        }
    }

    private func focusFirstLocalMediaEntry() {
        guard let entry = localMediaModel.entries.first else {
            focusedControl = .localMediaBack
            return
        }
        focusedControl =
            entry.isDirectory
            ? .localMediaFolder(entry.relativePath)
            : .localMediaFile(entry.relativePath)
    }

    private func goBackInLocalMedia() {
        guard let root = localMediaModel.currentRoot else { return }
        guard localMediaModel.canGoBack else {
            localMediaModel.reset()
            focusedControl = .localMediaRoot(root.id)
            return
        }

        Task {
            guard let focusName = await localMediaModel.goBack() else {
                focusedControl = .localMediaBack
                return
            }
            let parent = localMediaModel.currentRelativeDirectory
            let path = parent.isEmpty ? focusName : "\(parent)/\(focusName)"
            focusedControl = .localMediaFolder(path)
        }
    }

    private func handleLocalMediaExit() {
        guard localMediaModel.currentRoot != nil else { return }
        goBackInLocalMedia()
    }

    private func requestMediaDirectoryClose() {
        mediaDirectoryExitRequestID = UUID()
    }

    private func closeMediaDirectorySettings(_ presentation: MediaDirectorySettingsPresentation) {
        guard mediaDirectoryPresentation == presentation else { return }
        mediaDirectoryPresentation = nil
        focusedControl = presentation.returnFocus
        refreshAfterMediaDirectorySettingsDismissal(openedEndpoint: presentation.endpoint)
        presentPendingPlaybackIfReady()
    }

    private func refreshAfterMediaDirectorySettingsDismissal(openedEndpoint: CacheServerEndpoint) {
        guard
            cacheModel.mediaDirectorySettingsEndpoint != openedEndpoint,
            cacheModel.hasServerAddress
        else {
            return
        }
        Task {
            await cacheModel.refresh()
        }
    }

    private var cacheManagementContent: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Cache", closeID: "cache-management-close") {
                closeCacheManagement()
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 24) {
                    Text(cacheModel.statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("cache-tab-status")
                    nativeListOpeners
                    Divider()
                    bilibiliControls
                }
                .padding(.horizontal, 72)
                .padding(.vertical, 32)
            }
            .accessibilityIdentifier("cache-tab-content")
        }
        .accessibilityIdentifier("cache-management-content")
        .focusScope(cacheManagementFocusScope)
        .defaultFocus($focusedControl, .cacheLibraryOpen)
        .onExitCommand { closeCacheManagement() }
        .preferredColorScheme(.dark)
    }

    private var localMediaContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text("Local Media")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    refreshLocalMedia()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 54, height: 54)
                }
                .buttonStyle(.bordered)
                .focused($focusedControl, equals: .localMediaRefresh)
                .accessibilityLabel("Refresh Local Media")
                .accessibilityIdentifier("local-media-refresh")
                Button {
                    presentMediaDirectorySettings(
                        startInFolderBrowser: true,
                        returnFocus: .localMediaAdd
                    )
                } label: {
                    Label("Add Media Folder", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .focused($focusedControl, equals: .localMediaAdd)
                .disabled(cacheModel.mediaDirectorySettingsEndpoint == nil)
                .accessibilityIdentifier("local-media-add-folder")
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 24)

            List {
                if localMediaModel.currentRoot == nil {
                    localMediaRootsSection
                } else {
                    localMediaEntriesSections
                }

                if isLocalMediaPlaybackPreparing {
                    Section {
                        ProgressView(cacheModel.statusMessage)
                    }
                } else if let localMediaPlaybackError {
                    Section {
                        Text(localMediaPlaybackError)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("local-media-playback-error")
                    }
                }
            }
            .accessibilityIdentifier("local-media-content")
        }
        .defaultFocus($focusedControl, .localMediaRefresh)
        .onExitCommand(perform: handleLocalMediaExit)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var localMediaRootsSection: some View {
        Section("Media Folders") {
            if cacheModel.isLoading {
                ProgressView("Loading Media Folders")
            } else if cacheModel.localMediaBrowseEndpoint == nil {
                if !cacheModel.hasServerAddress {
                    Text("No cache server connected.")
                        .foregroundStyle(.secondary)
                } else if let errorMessage = cacheModel.errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                } else {
                    Text("This cache server does not support Local Media browsing.")
                        .foregroundStyle(.secondary)
                }
            } else {
                let roots = cacheModel.cacheRoots.filter { !$0.writable && $0.localMediaLabel != nil }
                if roots.isEmpty {
                    Text("No local media folders are configured.")
                        .foregroundStyle(.secondary)
                }
                ForEach(roots) { root in
                    let label = root.localMediaLabel ?? root.displayLabel
                    Button {
                        openLocalMediaRoot(root)
                    } label: {
                        Label(label, systemImage: "folder")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .focused($focusedControl, equals: .localMediaRoot(root.id))
                    .accessibilityLabel("\(label), read only")
                    .accessibilityIdentifier("local-media-root")
                    .disabled(localMediaModel.isLoading)
                }
            }
        }
    }

    @ViewBuilder
    private var localMediaEntriesSections: some View {
        Section {
            Button(action: goBackInLocalMedia) {
                Label("Back", systemImage: "chevron.left")
            }
            .focused($focusedControl, equals: .localMediaBack)
            .accessibilityIdentifier("local-media-back")
            if let root = localMediaModel.currentRoot {
                let relativeDirectory = localMediaModel.currentRelativeDirectory
                let label = root.localMediaLabel ?? root.displayLabel
                Text(relativeDirectory.isEmpty ? label : "\(label) / \(relativeDirectory)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }

        Section("Contents") {
            if localMediaModel.isLoading && localMediaModel.entries.isEmpty {
                ProgressView("Loading Local Media")
            }
            if !localMediaModel.isLoading,
                localMediaModel.entries.isEmpty,
                localMediaModel.errorMessage == nil
            {
                Text("This folder is empty.")
                    .foregroundStyle(.secondary)
            }
            ForEach(localMediaModel.entries) { entry in
                localMediaEntryRow(entry)
            }
            if localMediaModel.isLoadingMore {
                ProgressView("Loading More")
            } else if localMediaModel.canLoadMore {
                Button {
                    Task { await localMediaModel.loadMore() }
                } label: {
                    Label("Load More", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("local-media-load-more")
            }
            if let errorMessage = localMediaModel.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("local-media-error")
            }
        }
    }

    @ViewBuilder
    private func localMediaEntryRow(_ entry: LocalMediaEntry) -> some View {
        if let item = entry.item {
            Button {
                playLocalMediaItem(item, entry: entry)
            } label: {
                Label(entry.name, systemImage: "play.rectangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .focused($focusedControl, equals: .localMediaFile(entry.relativePath))
            .accessibilityLabel(entry.name)
            .accessibilityIdentifier("local-media-file")
            .disabled(isLocalMediaPlaybackPreparing || !item.hasPlayableVariant)
        } else {
            Button {
                openLocalMediaFolder(entry)
            } label: {
                Label(entry.name, systemImage: "folder")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .focused($focusedControl, equals: .localMediaFolder(entry.relativePath))
            .accessibilityIdentifier("local-media-folder")
            .disabled(localMediaModel.isLoading)
        }
    }

    private var nativeListOpeners: some View {
        VStack(alignment: .leading, spacing: 8) {
            resumeActivePlaybackButton(in: .settings)

            Button {
                presentFullscreen(.cacheLibrary)
            } label: {
                Label("Cache Library (\(cacheModel.items.count))", systemImage: "externaldrive")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .cacheLibraryOpen)
            .accessibilityIdentifier("cache-library-open")

            Button {
                candidateFlowEndpoint = nil
                candidateReturnFocus = .bilibiliCandidatesOpen
                presentFullscreen(.bilibiliCandidates)
            } label: {
                Label("Resolved Candidates (\(bilibiliModel.resolvedCandidates.count))", systemImage: "list.bullet")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .bilibiliCandidatesOpen)
            .accessibilityIdentifier("bilibili-candidates-open")

            Button {
                presentFullscreen(.bilibiliResults)
            } label: {
                Label("Task Results (\(bilibiliModel.taskResults.count))", systemImage: "rectangle.stack")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .bilibiliResultsOpen)
            .accessibilityIdentifier("bilibili-results-open")
        }
    }

    private var settingsTabContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                Text("Settings")
                    .font(.title2.weight(.semibold))
                Text(cacheModel.serverName)
                    .font(.headline)
                Text(cacheModel.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("cache-library-status")

                VStack(alignment: .leading, spacing: 10) {
                    TextField(
                        "mac-mini.local:50051 or https://cache.example.com",
                        text: $cacheModel.serverAddressText
                    )
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .accessibilityIdentifier("cache-server-address")
                    .onSubmit { Task { await cacheModel.refresh() } }
                    .focused($focusedControl, equals: .cacheServerField)

                    if let errorMessage = cacheModel.errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                HStack(spacing: 14) {
                    Button {
                        Task { await cacheModel.refresh() }
                    } label: {
                        Label(cacheModel.isLoading ? "Loading" : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cache-server-refresh")
                    .disabled(!cacheModel.canRefresh)
                    .focused($focusedControl, equals: .refreshButton)

                    Button {
                        presentCacheManagement()
                    } label: {
                        Label("Cache", systemImage: "externaldrive")
                    }
                    .buttonStyle(.bordered)
                    .focused($focusedControl, equals: .cacheManagementOpen)
                    .accessibilityIdentifier("settings-cache-open")

                    if cacheModel.supportsResolverSettingsWrite,
                        cacheModel.resolverSettingsEndpoint != nil
                    {
                        Button {
                            isResolverSettingsPresented = true
                        } label: {
                            Label("Resolver", systemImage: "gearshape")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("resolver-settings")
                    }

                    if cacheModel.mediaDirectorySettingsEndpoint != nil {
                        Button {
                            presentMediaDirectorySettings(returnFocus: .mediaDirectorySettings)
                        } label: {
                            Label("Media Folders", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .focused($focusedControl, equals: .mediaDirectorySettings)
                        .accessibilityIdentifier("media-directory-settings")
                    }
                }

                discoveryControls
                bilibiliLoginControls

                if !cacheModel.cacheRoots.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(cacheModel.cacheRoots) { root in
                            CacheRootRow(root: root)
                        }
                    }
                }

                if let hlsCacheSummary = cacheModel.hlsCacheSummary {
                    Label(hlsCacheSummary, systemImage: "externaldrive.badge.timemachine")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }

                if !cacheModel.hlsCacheStatusBadges.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(cacheModel.hlsCacheStatusBadges) { badge in
                            CacheStatusBadgeRow(badge: badge)
                        }
                    }
                }

                Divider()
                resumeActivePlaybackButton(in: .settings)
                manualStreamControls
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 42)
        }
        .accessibilityIdentifier("settings-tab-content")
    }

    private var canPresentFullscreen: Bool {
        activeFullscreen == nil && presentedFullscreenRoute == nil && mediaDirectoryPresentation == nil
    }

    private func presentFullscreen(_ route: FullscreenRoute) {
        guard canPresentFullscreen else { return }
        // Keep the route until onDismiss; the binding becomes nil before that callback.
        presentedFullscreenRoute = route
        activeFullscreen = route
    }

    private func dismissFullscreen(_ route: FullscreenRoute) {
        guard activeFullscreen == route else { return }
        if route == .player {
            captureFullscreenPosition(from: model.player)
        }
        activeFullscreen = nil
    }

    private func handleFullscreenDismissal() {
        let route = presentedFullscreenRoute
        presentedFullscreenRoute = nil
        switch route {
        case .cacheLibrary:
            focusedControl = .cacheLibraryOpen
        case .bilibiliCandidates:
            focusedControl = candidateReturnFocus
            candidateFlowEndpoint = nil
        case .pgcEpisodes:
            focusedControl = candidateReturnFocus
            pgcEpisodeNavigationID = nil
            isNavigatingPgcEpisodes = false
            if !isPlaybackPresentationPending {
                pgcPlaybackLaunchID = nil
                pendingPgcPlayback = nil
                pgcPlaybackAutoLaunchID = nil
            }
            candidateFlowEndpoint = nil
        case .bilibiliResults:
            focusedControl = .bilibiliResultsOpen
        case .player:
            pauseAndCheckpointPlayback()
            fullscreenResumeAttempt = nil
            fullscreenResumeFailure = nil
            isPlaybackPresentationPending = false
            selectedHomeTab = playbackReturnTab
            focusedControl = playbackReturnFocus
        case nil:
            break
        }
        presentPendingPlaybackIfReady()
    }

    private func pauseAndCheckpointPlayback() {
        model.player?.pause()
        model.checkpointPlayback()
    }

    private var canResumeActivePlayback: Bool {
        guard let player = model.player,
            model.loadedURL != nil,
            player.currentItem != nil,
            !model.isPlaybackPositionUnrestored
        else {
            return false
        }
        return model.playbackState != .finished
    }

    @ViewBuilder
    private func resumeActivePlaybackButton(in tab: HomeTab) -> some View {
        if canResumeActivePlayback {
            Button(action: resumeActivePlayback) {
                Label("Resume Playback", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .focused($focusedControl, equals: .resumeActivePlayback(tab))
            .accessibilityIdentifier("resume-active-playback")
        }
    }

    private func resumeActivePlayback() {
        guard canResumeActivePlayback, canPresentFullscreen else { return }
        if let checkpoint = retainedFullscreenPosition,
            model.player === checkpoint.player,
            checkpoint.player.currentItem === checkpoint.item
        {
            checkpoint.player.pause()
            fullscreenResumeFailure = nil
            fullscreenResumeAttempt = FullscreenResumeAttempt(checkpoint: checkpoint)
        } else {
            retainedFullscreenPosition = nil
            fullscreenResumeAttempt = nil
            fullscreenResumeFailure = nil
            if model.playbackState == .paused {
                model.togglePlayback()
            }
        }
        playbackReturnTab = selectedHomeTab
        playbackReturnFocus = .resumeActivePlayback(selectedHomeTab)
        presentFullscreen(.player)
    }

    private func captureFullscreenPosition(from player: AVPlayer?) {
        guard let player, model.player === player, let item = player.currentItem else { return }
        player.pause()
        guard model.player === player, player.currentItem === item else { return }
        if retainedFullscreenPosition?.player === player,
            retainedFullscreenPosition?.item === item
        {
            return
        }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        retainedFullscreenPosition = RetainedFullscreenPosition(
            player: player,
            item: item,
            seconds: seconds
        )
    }

    private func restoreFullscreenPosition(_ attempt: FullscreenResumeAttempt) async {
        let checkpoint = attempt.checkpoint
        guard isCurrentFullscreenResumeAttempt(attempt),
            model.player === checkpoint.player,
            checkpoint.player.currentItem === checkpoint.item
        else {
            failFullscreenResume(attempt, message: "The active media changed before its position could be restored.")
            return
        }

        let player = checkpoint.player
        let item = checkpoint.item
        player.pause()
        let currentSeconds = player.currentTime().seconds
        if currentSeconds.isFinite,
            abs(currentSeconds - checkpoint.seconds) <= fullscreenResumePositionTolerance
        {
            completeFullscreenResume(attempt)
            return
        }

        guard item.status == .readyToPlay,
            item.seekableTimeRanges.contains(where: { value in
                let range = value.timeRangeValue
                let start = range.start.seconds
                let end = CMTimeRangeGetEnd(range).seconds
                return start.isFinite && end.isFinite && checkpoint.seconds >= start && checkpoint.seconds <= end
            })
        else {
            failFullscreenResume(attempt, message: "This item cannot seek to the saved position.")
            return
        }

        let target = CMTime(seconds: checkpoint.seconds, preferredTimescale: 600)
        let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                continuation.resume(returning: finished)
            }
        }

        guard !Task.isCancelled,
            isCurrentFullscreenResumeAttempt(attempt),
            model.player === player,
            player.currentItem === item
        else {
            return
        }
        let restoredSeconds = player.currentTime().seconds
        guard finished,
            restoredSeconds.isFinite,
            abs(restoredSeconds - checkpoint.seconds) <= fullscreenResumePositionTolerance
        else {
            failFullscreenResume(attempt, message: "The saved-position seek did not reach the retained position.")
            return
        }

        completeFullscreenResume(attempt)
    }

    private func completeFullscreenResume(_ attempt: FullscreenResumeAttempt) {
        guard isCurrentFullscreenResumeAttempt(attempt),
            model.player === attempt.checkpoint.player,
            attempt.checkpoint.player.currentItem === attempt.checkpoint.item
        else {
            return
        }
        retainedFullscreenPosition = nil
        fullscreenResumeAttempt = nil
        fullscreenResumeFailure = nil
        model.togglePlayback()
    }

    private func isCurrentFullscreenResumeAttempt(_ attempt: FullscreenResumeAttempt) -> Bool {
        activeFullscreen == .player && fullscreenResumeAttempt?.id == attempt.id
    }

    private func failFullscreenResume(_ attempt: FullscreenResumeAttempt, message: String) {
        guard isCurrentFullscreenResumeAttempt(attempt) else { return }
        let checkpoint = attempt.checkpoint
        if model.player === checkpoint.player, checkpoint.player.currentItem === checkpoint.item {
            checkpoint.player.pause()
        }
        fullscreenResumeFailure = message
        focusedControl = .retryFullscreenResume
    }

    private func retryFullscreenResume() {
        guard let attempt = fullscreenResumeAttempt else { return }
        fullscreenResumeFailure = nil
        fullscreenResumeAttempt = FullscreenResumeAttempt(checkpoint: attempt.checkpoint)
    }

    private func presentPendingPlaybackIfReady() {
        guard isPlaybackPresentationPending,
            model.player != nil,
            !model.isPlaybackPositionUnrestored,
            canPresentFullscreen
        else {
            return
        }
        isPlaybackPresentationPending = false
        presentFullscreen(.player)
    }

    private func selectPgcTitle(_ title: BilibiliPgcTitle, fromSearch: Bool = false) {
        guard let endpoint = cacheModel.bilibiliPgcBrowseEndpoint else { return }
        let list: PgcBrowseList
        let returnTab: HomeTab
        let returnFocus: FocusedControl
        if fromSearch {
            list = .pgcSearch
            returnTab = selectedHomeTab
            switch selectedHomeTab {
            case .anime:
                returnFocus = .pgcCatalogSeason(.anime, title.seasonID)
            case .movies:
                returnFocus = .pgcMovieSeason(title.seasonID)
            case .documentaries:
                returnFocus = .pgcCatalogSeason(.documentary, title.seasonID)
            case .localMedia, .settings:
                returnFocus = .cacheLibraryOpen
            }
        } else {
            switch selectedHomeTab {
            case .anime:
                returnTab = .anime
                if animeBrowseMode == .timetable {
                    list = .animeTimetable
                    returnFocus = .pgcAnimeSeason(
                        AnimeTimetableEntryID(seasonID: title.seasonID, episodeID: title.episodeID)
                    )
                } else {
                    list = .animeCatalog
                    returnFocus = .pgcCatalogSeason(.anime, title.seasonID)
                }
            case .movies:
                list = .movieIndex
                returnTab = .movies
                returnFocus = .pgcMovieSeason(title.seasonID)
            case .documentaries:
                list = .documentaryCatalog
                returnTab = .documentaries
                returnFocus = .pgcCatalogSeason(.documentary, title.seasonID)
            case .localMedia, .settings:
                return
            }
        }
        invalidatePgcResolution()
        pgcBrowsePresentationID = UUID()
        let presentationID = pgcBrowsePresentationID
        pgcResolutionPresentationID = presentationID
        pgcResolutionEndpoint = endpoint
        candidateReturnFocus = returnFocus
        pgcEpisodeTitle = title
        pgcEpisodeNavigationMessage = nil
        pgcPlaybackErrorMessage = nil

        if list == .animeTimetable, let episodeID = title.episodeID, episodeID > 0 {
            pgcResolutionTask = Task {
                let requestID = UUID()
                pgcPlaybackLaunchID = requestID
                let target = await bilibiliModel.playPgcEpisode(
                    episodeID: episodeID,
                    serverAddressText: endpoint.displayAddress
                )
                guard isCurrentPgcSelection(presentationID, endpoint: endpoint, tab: returnTab) else { return }
                finishPgcPlaybackLaunch(
                    target,
                    requestID: requestID,
                    title: title,
                    endpoint: endpoint,
                    returnTab: returnTab,
                    returnFocus: returnFocus,
                    openEpisodePageWhenSelectionIsRequired: true
                )
                pgcResolutionTask = nil
                pgcResolutionPresentationID = nil
                pgcResolutionEndpoint = nil
            }
            return
        }

        let shouldDirectPlaySingleFilm = list == .movieIndex || (list == .pgcSearch && title.isMovie)

        pgcResolutionTask = Task {
            let prepared = await bilibiliModel.resolvePgcSeason(
                seasonID: title.seasonID,
                serverAddressText: endpoint.displayAddress
            )
            guard isCurrentPgcSelection(presentationID, endpoint: endpoint, tab: returnTab) else { return }
            guard prepared else {
                failedPgcSeason = title
                pgcSeasonResolutionError = bilibiliModel.errorMessage ?? "Could not resolve this season."
                pgcResolutionTask = nil
                pgcResolutionPresentationID = nil
                pgcResolutionEndpoint = nil
                return
            }
            candidateFlowEndpoint = endpoint

            if shouldDirectPlaySingleFilm, bilibiliModel.resolvedCandidateTotalSize == 1,
                bilibiliModel.resolvedCandidates.count == 1,
                let candidate = bilibiliModel.resolvedCandidates.first
            {
                let requestID = UUID()
                pgcPlaybackLaunchID = requestID
                let target = await bilibiliModel.playResolvedPgcCandidate(
                    candidate,
                    serverAddressText: endpoint.displayAddress
                )
                guard isCurrentPgcSelection(presentationID, endpoint: endpoint, tab: returnTab) else { return }
                finishPgcPlaybackLaunch(
                    target,
                    requestID: requestID,
                    title: title,
                    endpoint: endpoint,
                    returnTab: returnTab,
                    returnFocus: returnFocus,
                    openEpisodePageWhenSelectionIsRequired: false
                )
            } else {
                presentPgcEpisodePage(title: title, endpoint: endpoint)
            }
            pgcResolutionTask = nil
            pgcResolutionPresentationID = nil
            pgcResolutionEndpoint = nil
        }
    }

    private func isCurrentPgcSelection(
        _ presentationID: UUID,
        endpoint: CacheServerEndpoint,
        tab: HomeTab
    ) -> Bool {
        !Task.isCancelled
            && pgcResolutionPresentationID == presentationID
            && pgcBrowsePresentationID == presentationID
            && pgcResolutionEndpoint == endpoint
            && cacheModel.bilibiliPgcBrowseEndpoint == endpoint
            && selectedHomeTab == tab
    }

    private func presentPgcEpisodePage(title: BilibiliPgcTitle, endpoint: CacheServerEndpoint) {
        pgcEpisodeTitle = title
        pgcEpisodeNavigationMessage = nil
        candidateFlowEndpoint = endpoint
        presentFullscreen(.pgcEpisodes)
    }

    private func finishPgcPlaybackLaunch(
        _ target: BilibiliPgcPlaybackTarget?,
        requestID: UUID,
        title: BilibiliPgcTitle,
        endpoint: CacheServerEndpoint,
        returnTab: HomeTab,
        returnFocus: FocusedControl,
        openEpisodePageWhenSelectionIsRequired: Bool
    ) {
        guard pgcPlaybackLaunchID == requestID else { return }
        pgcPlaybackLaunchID = nil
        guard let target else {
            if openEpisodePageWhenSelectionIsRequired,
                bilibiliModel.isWaitingForCandidateSelection,
                bilibiliModel.errorMessage == nil
            {
                presentPgcEpisodePage(title: title, endpoint: endpoint)
            } else {
                failedPgcSeason = title
                pgcSeasonResolutionError = bilibiliModel.errorMessage ?? "Could not start playback for this episode."
            }
            return
        }

        pendingPgcPlayback = PendingPgcPlayback(
            launchID: requestID,
            title: title,
            target: target,
            endpoint: endpoint,
            returnTab: returnTab,
            returnFocus: returnFocus,
            manualInteractionSequence: model.manualInteractionSequence,
            expectsEpisodePage: activeFullscreen == .pgcEpisodes
        )
        pgcPlaybackAutoLaunchID = requestID
        attemptPendingPgcPlayback()
    }

    private func selectPgcEpisode(_ candidate: BilibiliResolvedCandidate) {
        guard let endpoint = candidateFlowEndpoint,
            cacheModel.bilibiliPgcBrowseEndpoint == endpoint,
            let title = pgcEpisodeTitle
        else {
            return
        }
        let requestID = UUID()
        pgcPlaybackLaunchID = requestID
        pgcPlaybackErrorMessage = nil
        let returnTab: HomeTab = matchesPgcTab(selectedHomeTab) ? selectedHomeTab : .anime
        Task {
            let target = await bilibiliModel.playResolvedPgcCandidate(
                candidate,
                serverAddressText: endpoint.displayAddress
            )
            guard pgcPlaybackLaunchID == requestID,
                candidateFlowEndpoint == endpoint,
                cacheModel.bilibiliPgcBrowseEndpoint == endpoint
            else {
                return
            }
            finishPgcPlaybackLaunch(
                target,
                requestID: requestID,
                title: title,
                endpoint: endpoint,
                returnTab: returnTab,
                returnFocus: candidateReturnFocus,
                openEpisodePageWhenSelectionIsRequired: false
            )
            if target == nil {
                pgcPlaybackErrorMessage = bilibiliModel.errorMessage ?? "Could not start this episode."
            }
        }
    }

    private func invalidatePgcResolution() {
        bilibiliModel.invalidatePgcResolution()
        pgcResolutionTask?.cancel()
        pgcResolutionTask = nil
        pgcResolutionPresentationID = nil
        pgcResolutionEndpoint = nil
        pgcPlaybackLaunchID = nil
        pgcPlaybackAutoLaunchID = nil
        pendingPgcPlayback = nil
        pgcEpisodeNavigationID = nil
        isNavigatingPgcEpisodes = false
        failedPgcSeason = nil
        pgcSeasonResolutionError = nil
    }

    private func nativeListHeader(title: String, closeID: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 24) {
            Button("Done", action: dismiss)
                .buttonStyle(.bordered)
                .accessibilityIdentifier(closeID)
            Text(title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 24)
        .background(Color.black)
    }

    private var cacheLibraryListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Cache Library", closeID: "cache-library-close") {
                dismissFullscreen(.cacheLibrary)
            }
            Text(cacheModel.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("cache-library-list-status")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 12)

            List {
                Section("Search") {
                    HStack(spacing: 12) {
                        TextField("Search cached videos", text: $cacheModel.searchText)
                            .textContentType(.none)
                            .submitLabel(.search)
                            .accessibilityIdentifier("cache-library-search")
                            .onSubmit { Task { await cacheModel.refresh() } }
                            .focused($focusedControl, equals: .cacheSearchField)
                        Button {
                            Task { await cacheModel.refresh() }
                        } label: {
                            Label(cacheModel.hasPendingSearch ? "Search" : "Reload", systemImage: "magnifyingglass")
                        }
                        .buttonStyle(.bordered)
                        .disabled(!cacheModel.canRefresh)
                        .focused($focusedControl, equals: .cacheSearchButton)
                        .accessibilityIdentifier("cache-library-search-submit")
                    }
                    if cacheModel.isLoading { ProgressView("Loading cache library") }
                    if let errorMessage = cacheModel.errorMessage {
                        Text(errorMessage).font(.callout).foregroundStyle(.red)
                    }
                }

                Section("Videos") {
                    if cacheModel.items.isEmpty {
                        Text(cacheModel.isLoading ? "Loading cached videos" : "No cached videos")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(cacheModel.items) { item in
                        HStack(spacing: 16) {
                            Button {
                                Task {
                                    await playCachedItem(
                                        item,
                                        returningTo: selectedHomeTab,
                                        focus: .cacheLibraryOpen
                                    )
                                    dismissFullscreen(.cacheLibrary)
                                }
                            } label: {
                                CacheLibraryRow(item: item)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(item.displayTitle)
                            .accessibilityIdentifier("cache-library-item")
                            .disabled(
                                cacheModel.isLoading || cacheModel.deletingItemIDs.contains(item.id)
                                    || !item.hasPlayableVariant)

                            Button {
                                pendingDeleteItem = item
                            } label: {
                                Label(
                                    cacheModel.deletingItemIDs.contains(item.id) ? "Deleting" : "Delete",
                                    systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Delete \(item.displayTitle)")
                            .accessibilityIdentifier("cache-library-delete-item")
                            .disabled(!cacheModel.canDelete(item))
                        }
                    }
                    cacheLoadMoreButton
                }
            }
            .accessibilityIdentifier("cache-library-list")
        }
        .confirmationDialog(
            "Delete Cached Video?",
            isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingDeleteItem = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteItem
        ) { item in
            Button("Delete", role: .destructive) {
                confirmDeleteCachedItem(item)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteItem = nil
            }
        } message: { item in
            Text("Delete \(item.displayTitle) from the cache server.")
        }
        .onExitCommand { dismissFullscreen(.cacheLibrary) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var animeTimetableListScreen: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text(animeBrowseMode == .timetable ? "Anime Timetable" : "Anime Catalog")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                    Picker("Anime View", selection: $animeBrowseMode) {
                        ForEach(AnimeBrowseMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 340)
                    .accessibilityIdentifier("bilibili-anime-mode-picker")

                    if animeBrowseMode == .catalog {
                        Button {
                            activePgcFilterKind = .anime
                        } label: {
                            Label("Filters", systemImage: "line.3.horizontal.decrease")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("bilibili-anime-filters")
                    }
                }
                if cacheModel.bilibiliPgcSearchEndpoint != nil {
                    Button {
                        activePgcSearchScope = .anime
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("bilibili-anime-search")
                }
            }
            .padding(.horizontal, 72)
            .padding(.top, 24)

            if animeBrowseMode == .catalog, cacheModel.bilibiliPgcCatalogEndpoint != nil {
                pgcCatalogListView(
                    kind: .anime,
                    sectionTitle: "Anime",
                    loadingLabel: "Loading anime",
                    loadingMoreLabel: "Loading more anime",
                    loadMoreLabel: "Load More Anime",
                    emptyLabel: "No anime available.",
                    filteredEmptyLabel: "No anime match these filters.",
                    pageLimitLabel: "Anime page limit reached.",
                    listAccessibilityID: "anime-catalog-list",
                    itemAccessibilityPrefix: "bilibili-pgc-anime-catalog-season-",
                    loadMoreAccessibilityID: "bilibili-pgc-anime-catalog-load-more"
                )
            } else {
                List {
                    if cacheModel.bilibiliPgcBrowseEndpoint == nil {
                        Section {
                            Text("Connect to a cache server in Settings to load the anime timetable.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if bilibiliModel.isResolving {
                        Section { ProgressView("Resolving selected PGC item") }
                    }
                    if let title = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                        Section {
                            Text(errorMessage).font(.callout).foregroundStyle(.red)
                            Button {
                                selectPgcTitle(title)
                            } label: {
                                Label("Retry \(title.title)", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    if let errorMessage = pgcBrowseModel.animeErrorMessage {
                        Section {
                            Text(errorMessage).font(.callout).foregroundStyle(.red)
                            Button {
                                Task { await pgcBrowseModel.loadAnimeTimetable() }
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    if pgcBrowseModel.isLoadingAnime && pgcBrowseModel.animeDays.isEmpty {
                        Section { ProgressView("Loading timetable") }
                    } else if pgcBrowseModel.animeDays.isEmpty {
                        Section {
                            Text(
                                pgcBrowseModel.animeErrorMessage == nil
                                    ? "No anime scheduled." : "No timetable available."
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(pgcBrowseModel.animeDays, id: \.dateTimestamp) { day in
                        Section(day.isToday ? "\(day.date) (Today)" : day.date) {
                            ForEach(
                                day.titles.map {
                                    AnimeTimetableEntry(
                                        id: AnimeTimetableEntryID(seasonID: $0.seasonID, episodeID: $0.episodeID),
                                        title: $0
                                    )
                                }
                            ) { entry in
                                let title = entry.title
                                Button {
                                    selectPgcTitle(title)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(title.title).lineLimit(2)
                                        Text(title.subtitle.isEmpty ? "Season \(title.seasonID)" : title.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                                .disabled(
                                    !bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil
                                )
                                .focused($focusedControl, equals: .pgcAnimeSeason(entry.id))
                                .accessibilityIdentifier(
                                    "bilibili-pgc-anime-season-\(entry.id.seasonID)-\(entry.id.episodeID.map(String.init) ?? "season")"
                                )
                            }
                        }
                    }
                }
                .accessibilityIdentifier("anime-timetable-list")
            }
        }
        .task(id: cacheModel.bilibiliPgcBrowseEndpoint?.displayAddress) {
            await pgcBrowseModel.loadAnimeTimetable()
        }
        .task(id: "\(animeBrowseMode.rawValue)|\(cacheModel.bilibiliPgcCatalogEndpoint?.displayAddress ?? "")") {
            if animeBrowseMode == .catalog, let endpoint = cacheModel.bilibiliPgcCatalogEndpoint {
                await pgcBrowseModel.loadCatalog(.anime, using: endpoint)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    private var movieIndexListScreen: some View {
        let usesGenericCatalog = cacheModel.bilibiliPgcCatalogEndpoint != nil
        return VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text("Movies")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if cacheModel.bilibiliPgcBrowseEndpoint != nil {
                    Button {
                        if usesGenericCatalog {
                            activePgcFilterKind = .movie
                        } else {
                            isMovieFiltersPresented = true
                        }
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("bilibili-movie-filters")
                }
                if cacheModel.bilibiliPgcSearchEndpoint != nil {
                    Button {
                        activePgcSearchScope = .movie
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("bilibili-movie-search")
                }
            }
            .padding(.horizontal, 72)
            .padding(.top, 24)

            if usesGenericCatalog {
                pgcCatalogListView(
                    kind: .movie,
                    sectionTitle: "Movies",
                    loadingLabel: "Loading movies",
                    loadingMoreLabel: "Loading more movies",
                    loadMoreLabel: "Load More Movies",
                    emptyLabel: "No movies available.",
                    filteredEmptyLabel: "No movies match these filters.",
                    pageLimitLabel: "Movie page limit reached.",
                    listAccessibilityID: "movie-index-list",
                    itemAccessibilityPrefix: "bilibili-pgc-movie-season-",
                    loadMoreAccessibilityID: "bilibili-pgc-movie-load-more",
                    useLegacyMovieFocus: true
                )
            } else {
                List {
                    if cacheModel.bilibiliPgcBrowseEndpoint == nil {
                        Section {
                            Text("Connect to a cache server in Settings to load the movie index.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if bilibiliModel.isResolving {
                        Section { ProgressView("Resolving selected PGC item") }
                    }
                    if let title = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                        Section {
                            Text(errorMessage).font(.callout).foregroundStyle(.red)
                            Button {
                                selectPgcTitle(title)
                            } label: {
                                Label("Retry \(title.title)", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    if pgcBrowseModel.isLoadingMovies && pgcBrowseModel.movieTitles.isEmpty {
                        Section { ProgressView("Loading movies") }
                    }
                    if let errorMessage = pgcBrowseModel.movieErrorMessage {
                        Section {
                            Text(errorMessage).font(.callout).foregroundStyle(.red)
                            if pgcBrowseModel.canRetryMovies {
                                Button {
                                    Task {
                                        if !pgcBrowseModel.hasLoadedFirstMoviePage {
                                            await pgcBrowseModel.loadMovies()
                                        } else {
                                            await pgcBrowseModel.loadMoreMovies()
                                        }
                                    }
                                } label: {
                                    Label("Retry", systemImage: "arrow.clockwise")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    if pgcBrowseModel.hasLoadedFirstMoviePage,
                        pgcBrowseModel.movieTitles.isEmpty,
                        pgcBrowseModel.movieErrorMessage == nil
                    {
                        Section {
                            Text(
                                pgcBrowseModel.movieQuery == BilibiliMovieQuery()
                                    ? "No movies available." : "No movies match these filters."
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                    if !pgcBrowseModel.movieTitles.isEmpty {
                        Section("Movies") {
                            ForEach(pgcBrowseModel.movieTitles, id: \.seasonID) { title in
                                Button {
                                    selectPgcTitle(title)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(title.title).lineLimit(2)
                                        if !title.subtitle.isEmpty {
                                            Text(title.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                                .disabled(
                                    !bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil
                                )
                                .focused($focusedControl, equals: .pgcMovieSeason(title.seasonID))
                                .accessibilityIdentifier("bilibili-pgc-movie-season-\(title.seasonID)")
                                .task(id: title.seasonID) {
                                    await pgcBrowseModel.loadMoreMoviesIfNeeded(appearingSeasonID: title.seasonID)
                                }
                            }
                        }
                    }
                    if pgcBrowseModel.isLoadingMoreMovies {
                        Section { ProgressView("Loading more movies") }
                    }
                    if pgcBrowseModel.canLoadMoreMovies {
                        Section {
                            Button {
                                Task { await pgcBrowseModel.loadMoreMovies() }
                            } label: {
                                Label("Load More Movies", systemImage: "chevron.down.circle")
                            }
                            .buttonStyle(.bordered)
                            .focused($focusedControl, equals: .pgcMovieLoadMore)
                            .accessibilityIdentifier("bilibili-pgc-movie-load-more")
                        }
                    }
                    if pgcBrowseModel.hasReachedMoviePageLimit {
                        Section { Text("Movie page limit reached.").foregroundStyle(.secondary) }
                    }
                }
                .accessibilityIdentifier("movie-index-list")
            }
        }
        .task(id: "\(cacheModel.bilibiliPgcBrowseEndpoint?.displayAddress ?? "")|\(usesGenericCatalog)") {
            if usesGenericCatalog {
                await pgcBrowseModel.loadCatalog(.movie, using: cacheModel.bilibiliPgcCatalogEndpoint)
            } else {
                await pgcBrowseModel.loadMovies(using: cacheModel.bilibiliPgcBrowseEndpoint)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    private var documentaryIndexListScreen: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text("Documentaries")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                    Button {
                        activePgcFilterKind = .documentary
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("bilibili-documentary-filters")
                }
                if cacheModel.bilibiliPgcSearchEndpoint != nil {
                    Button {
                        activePgcSearchScope = .documentary
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("bilibili-documentary-search")
                }
            }
            .padding(.horizontal, 72)
            .padding(.top, 24)

            if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                pgcCatalogListView(
                    kind: .documentary,
                    sectionTitle: "Documentaries",
                    loadingLabel: "Loading documentaries",
                    loadingMoreLabel: "Loading more documentaries",
                    loadMoreLabel: "Load More Documentaries",
                    emptyLabel: "No documentaries available.",
                    filteredEmptyLabel: "No documentaries match these filters.",
                    pageLimitLabel: "Documentary page limit reached.",
                    listAccessibilityID: "documentary-index-list",
                    itemAccessibilityPrefix: "bilibili-pgc-documentary-season-",
                    loadMoreAccessibilityID: "bilibili-pgc-documentary-load-more"
                )
            } else {
                List {
                    Section {
                        Text(
                            cacheModel.bilibiliPgcBrowseEndpoint == nil
                                ? "Connect to a cache server in Settings to load documentaries."
                                : "Documentary browsing requires a newer cache server."
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("documentary-index-list")
            }
        }
        .task(id: cacheModel.bilibiliPgcCatalogEndpoint) {
            guard let endpoint = cacheModel.bilibiliPgcCatalogEndpoint else { return }
            await pgcBrowseModel.loadCatalog(.documentary, using: endpoint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    private func pgcCatalogListView(
        kind: BilibiliPgcIndexKind,
        sectionTitle: String,
        loadingLabel: String,
        loadingMoreLabel: String,
        loadMoreLabel: String,
        emptyLabel: String,
        filteredEmptyLabel: String,
        pageLimitLabel: String,
        listAccessibilityID: String,
        itemAccessibilityPrefix: String,
        loadMoreAccessibilityID: String,
        useLegacyMovieFocus: Bool = false
    ) -> some View {
        let state = pgcBrowseModel.catalogState(for: kind)
        return List {
            if bilibiliModel.isResolving {
                Section { ProgressView("Resolving selected PGC item") }
            }
            if let title = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                Section {
                    Text(errorMessage).font(.callout).foregroundStyle(.red)
                    Button {
                        selectPgcTitle(title)
                    } label: {
                        Label("Retry \(title.title)", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
            }
            if state.isLoading && state.titles.isEmpty {
                Section { ProgressView(loadingLabel) }
            }
            if let errorMessage = state.errorMessage {
                Section {
                    Text(errorMessage).font(.callout).foregroundStyle(.red)
                    if pgcBrowseModel.canRetryCatalog(for: kind) {
                        Button {
                            Task {
                                if !state.hasLoadedFirstPage {
                                    await pgcBrowseModel.loadCatalog(kind)
                                } else {
                                    await pgcBrowseModel.loadMoreCatalog(kind)
                                }
                            }
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            if state.hasLoadedFirstPage,
                state.titles.isEmpty,
                state.errorMessage == nil,
                !state.isLoading,
                !state.isLoadingMore
            {
                Section {
                    Text(
                        pgcBrowseModel.canLoadMoreCatalog(for: kind)
                            ? "No matching titles on this page. Load more to continue."
                            : (state.query == BilibiliPgcIndexQuery() ? emptyLabel : filteredEmptyLabel)
                    )
                    .foregroundStyle(.secondary)
                }
            }
            if !state.titles.isEmpty {
                Section(sectionTitle) {
                    ForEach(state.titles, id: \.seasonID) { title in
                        Button {
                            selectPgcTitle(title)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(title.title).lineLimit(2)
                                if !title.subtitle.isEmpty {
                                    Text(title.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
                        .focused(
                            $focusedControl,
                            equals: useLegacyMovieFocus
                                ? .pgcMovieSeason(title.seasonID)
                                : .pgcCatalogSeason(kind, title.seasonID)
                        )
                        .accessibilityIdentifier("\(itemAccessibilityPrefix)\(title.seasonID)")
                        .task(id: title.seasonID) {
                            await pgcBrowseModel.loadMoreCatalogIfNeeded(kind, appearingSeasonID: title.seasonID)
                        }
                    }
                }
            }
            if state.isLoadingMore {
                Section { ProgressView(loadingMoreLabel) }
            }
            if pgcBrowseModel.canLoadMoreCatalog(for: kind) {
                Section {
                    Button {
                        Task { await pgcBrowseModel.loadMoreCatalog(kind) }
                    } label: {
                        Label(loadMoreLabel, systemImage: "chevron.down.circle")
                    }
                    .buttonStyle(.bordered)
                    .focused(
                        $focusedControl,
                        equals: useLegacyMovieFocus ? .pgcMovieLoadMore : .pgcCatalogLoadMore(kind)
                    )
                    .accessibilityIdentifier(loadMoreAccessibilityID)
                }
            }
            if pgcBrowseModel.hasReachedCatalogPageLimit(for: kind) {
                Section { Text(pageLimitLabel).foregroundStyle(.secondary) }
            }
        }
        .accessibilityIdentifier(listAccessibilityID)
    }

    private var bilibiliCandidatesListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Resolved Candidates", closeID: "bilibili-candidates-close") {
                dismissFullscreen(.bilibiliCandidates)
            }
            List {
                Section("Selection") {
                    if bilibiliModel.isWaitingForCandidateSelection {
                        Picker("Selection Mode", selection: $bilibiliModel.candidateSelectionMode) {
                            ForEach(bilibiliModel.availableCandidateSelectionModes) { mode in
                                Text(
                                    mode == .all && bilibiliModel.isResolvedCandidateWindowTruncated
                                        ? "Window" : mode.title
                                ).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        if bilibiliModel.candidateSelectionMode == .range {
                            Picker("From", selection: $bilibiliModel.rangeStartCandidateID) {
                                ForEach(bilibiliModel.resolvedCandidates) { candidate in
                                    Text(candidate.title).tag(Optional(candidate.selectionID))
                                }
                            }
                            Picker("To", selection: $bilibiliModel.rangeEndCandidateID) {
                                ForEach(bilibiliModel.resolvedCandidates) { candidate in
                                    Text(candidate.title).tag(Optional(candidate.selectionID))
                                }
                            }
                        }
                        if let summary = bilibiliModel.candidateSelectionSummary {
                            Text(summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(candidatePaginationSummary).font(.caption).foregroundStyle(.secondary)
                        bilibiliReResolveButton
                        Button {
                            bilibiliModel.clearResolvedCandidateSelection()
                        } label: {
                            Label("Clear Selection", systemImage: "xmark.circle")
                        }
                        .buttonStyle(.bordered)
                        .disabled(!bilibiliModel.canClearCandidateSelection)
                    } else {
                        Text(bilibiliModel.statusMessage).foregroundStyle(.secondary)
                        if shouldShowStandaloneBilibiliNoticeAction { bilibiliReResolveButton }
                    }
                    if let errorMessage = bilibiliModel.errorMessage {
                        Text(errorMessage).font(.callout).foregroundStyle(.red)
                    }
                    if let notice = bilibiliModel.fetchNotice { BilibiliFetchNoticeRow(notice: notice) }
                }
                if bilibiliModel.isWaitingForCandidateSelection {
                    Section("Candidates") {
                        if bilibiliModel.resolvedCandidates.isEmpty {
                            Text("No candidates loaded").foregroundStyle(.secondary)
                        }
                        ForEach(bilibiliModel.resolvedCandidates) { candidate in
                            Button {
                                bilibiliModel.chooseCandidate(candidate)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(
                                        systemName: bilibiliModel.isCandidateSelected(candidate)
                                            ? "checkmark.circle.fill" : "circle")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(candidate.title).lineLimit(1)
                                        if !candidate.subtitle.isEmpty {
                                            Text(candidate.subtitle).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.bordered)
                            .disabled(bilibiliModel.candidateSelectionMode == .all)
                            .accessibilityIdentifier("bilibili-candidate")
                            .task(id: candidate.selectionID) {
                                await bilibiliModel.loadMoreResolvedCandidatesIfNeeded(
                                    appearingCandidateID: candidate.selectionID,
                                    serverAddressText: cacheModel.serverAddressText
                                )
                            }
                        }
                        if bilibiliModel.hasMoreResolvedCandidates || bilibiliModel.isLoadingMoreCandidates {
                            Button {
                                Task {
                                    await bilibiliModel.loadMoreResolvedCandidates(
                                        serverAddressText: cacheModel.serverAddressText
                                    )
                                }
                            } label: {
                                Label(
                                    bilibiliModel.isLoadingMoreCandidates
                                        ? "Loading Candidates"
                                        : (bilibiliModel.canRetryResolvedCandidatePage
                                            ? "Retry Loading Candidates" : "Load More Candidates"),
                                    systemImage: bilibiliModel.isLoadingMoreCandidates
                                        ? "hourglass" : "chevron.down.circle")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!bilibiliModel.hasMoreResolvedCandidates || bilibiliModel.isLoadingMoreCandidates)
                            .focused($focusedControl, equals: .bilibiliCandidateLoadMoreButton)
                        }
                    }
                }
            }
            .accessibilityIdentifier("bilibili-candidates-list")
        }
        .onExitCommand { dismissFullscreen(.bilibiliCandidates) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var pgcEpisodesListScreen: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                nativeListHeader(title: pgcEpisodeTitle?.title ?? "Episodes", closeID: "bilibili-pgc-episodes-close") {
                    dismissFullscreen(.pgcEpisodes)
                }
                List {
                    Section("Episodes") {
                        Picker("Order", selection: $pgcEpisodeOrder) {
                            ForEach(PgcEpisodeOrder.allCases) { order in
                                Text(order.title).tag(order)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack(spacing: 16) {
                            TextField("Episode number", text: $pgcEpisodeJumpText)
                                .keyboardType(.numberPad)
                                .submitLabel(.go)
                                .focused($focusedControl, equals: .pgcEpisodeJump)
                                .accessibilityIdentifier("bilibili-pgc-episode-number")
                                .onSubmit {
                                    jumpToPgcEpisode(using: proxy)
                                }
                            Button {
                                jumpToPgcEpisode(using: proxy)
                            } label: {
                                Label("Jump", systemImage: "arrow.turn.down.right")
                            }
                            .buttonStyle(.bordered)
                            .disabled(isNavigatingPgcEpisodes)
                            .focused($focusedControl, equals: .pgcEpisodeJumpButton)
                            .accessibilityIdentifier("bilibili-pgc-episode-jump")
                        }

                        HStack(spacing: 16) {
                            Button {
                                if let first = bilibiliModel.resolvedCandidates.first {
                                    focusPgcEpisode(first, using: proxy)
                                } else {
                                    pgcEpisodeNavigationMessage = "No loaded episodes are available."
                                }
                            } label: {
                                Label("First", systemImage: "backward.end")
                            }
                            .buttonStyle(.bordered)
                            .disabled(isNavigatingPgcEpisodes)
                            .focused($focusedControl, equals: .pgcEpisodeFirst)
                            .accessibilityIdentifier("bilibili-pgc-episode-first")

                            Button {
                                loadLatestPgcEpisode(using: proxy)
                            } label: {
                                Label(isNavigatingPgcEpisodes ? "Loading" : "Latest", systemImage: "forward.end")
                            }
                            .buttonStyle(.bordered)
                            .disabled(isNavigatingPgcEpisodes || bilibiliModel.isLoadingMoreCandidates)
                            .focused($focusedControl, equals: .pgcEpisodeLatest)
                            .accessibilityIdentifier("bilibili-pgc-episode-latest")
                        }

                        Text(
                            "Loaded \(bilibiliModel.resolvedCandidates.count) of \(bilibiliModel.resolvedCandidateTotalSize)"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if bilibiliModel.isResolvedCandidateWindowTruncated {
                            Text("The server limited this episode snapshot; the latest item may be outside it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let message = pgcEpisodeNavigationMessage {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                        }
                        if let message = pgcPlaybackErrorMessage {
                            Text(message).font(.callout).foregroundStyle(.red)
                        }
                        if let watchError = bilibiliModel.watchErrorMessage {
                            Text(watchError).font(.callout).foregroundStyle(.red)
                            Button {
                                bilibiliModel.retryTaskUpdates()
                            } label: {
                                Label("Retry Updates", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!bilibiliModel.canRetryTaskUpdates)
                        }
                        if pgcPlaybackLaunchID != nil || bilibiliModel.isSubmitting {
                            ProgressView("Preparing selected episode")
                        } else if pendingPgcPlayback != nil, let task = bilibiliModel.currentTask {
                            Text(task.state.replacingOccurrences(of: "TASK_STATE_", with: ""))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if bilibiliModel.canCancel {
                                Button(role: .destructive) {
                                    pendingPgcPlayback = nil
                                    Task { await bilibiliModel.cancel(serverAddressText: cacheModel.serverAddressText) }
                                } label: {
                                    Label("Cancel Playback", systemImage: "xmark.circle")
                                }
                                .buttonStyle(.bordered)
                                .focused($focusedControl, equals: .pgcEpisodeCancel)
                            }
                        }
                        if isNavigatingPgcEpisodes || bilibiliModel.isLoadingMoreCandidates {
                            ProgressView("Loading episodes")
                        }

                        let orderedEpisodes = orderedPgcEpisodes(bilibiliModel.resolvedCandidates)
                        if orderedEpisodes.isEmpty && !isNavigatingPgcEpisodes {
                            Text(
                                bilibiliModel.resolvedCandidateTotalSize == 0
                                    ? "No episodes found." : "No episodes loaded."
                            )
                            .foregroundStyle(.secondary)
                        }
                        ForEach(orderedEpisodes) { candidate in
                            Button {
                                selectPgcEpisode(candidate)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    if let number = bilibiliModel.publishedPgcEpisodeNumber(for: candidate) {
                                        Text("Episode \(number)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(candidate.title.isEmpty ? candidate.subtitle : candidate.title)
                                        .lineLimit(2)
                                    if !candidate.subtitle.isEmpty && candidate.subtitle != candidate.title {
                                        Text(candidate.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.bordered)
                            .disabled(
                                pgcPlaybackLaunchID != nil
                                    || !bilibiliModel.canPlayResolvedPgcCandidate(candidate)
                                    || cacheModel.bilibiliPgcBrowseEndpoint != candidateFlowEndpoint
                            )
                            .focused($focusedControl, equals: .pgcEpisodeCandidate(candidate.selectionID))
                            .accessibilityIdentifier("bilibili-pgc-episode-\(candidate.selectionID)")
                            .id(candidate.selectionID)
                        }

                        if bilibiliModel.hasMoreResolvedCandidates {
                            Button {
                                pgcEpisodeNavigationMessage = nil
                                Task {
                                    await bilibiliModel.loadMoreResolvedCandidates(
                                        serverAddressText: cacheModel.serverAddressText)
                                }
                            } label: {
                                Label("Load More Episodes", systemImage: "chevron.down.circle")
                            }
                            .buttonStyle(.bordered)
                            .disabled(bilibiliModel.isLoadingMoreCandidates || isNavigatingPgcEpisodes)
                            .focused($focusedControl, equals: .pgcEpisodeLoadMore)
                            .accessibilityIdentifier("bilibili-pgc-episode-load-more")
                        }
                    }
                }
                .accessibilityIdentifier("bilibili-pgc-episodes-list")
            }
            .onExitCommand { dismissFullscreen(.pgcEpisodes) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .preferredColorScheme(.dark)
        }
    }

    private func orderedPgcEpisodes(_ candidates: [BilibiliResolvedCandidate]) -> [BilibiliResolvedCandidate] {
        let numbered = candidates.enumerated().filter {
            bilibiliModel.publishedPgcEpisodeNumber(for: $0.element) != nil
        }
        let unnumbered = candidates.enumerated().filter {
            bilibiliModel.publishedPgcEpisodeNumber(for: $0.element) == nil
        }
        let sorted = numbered.sorted { left, right in
            let leftNumber = bilibiliModel.publishedPgcEpisodeNumber(for: left.element) ?? 0
            let rightNumber = bilibiliModel.publishedPgcEpisodeNumber(for: right.element) ?? 0
            if leftNumber == rightNumber { return left.offset < right.offset }
            return pgcEpisodeOrder == .ascending ? leftNumber < rightNumber : leftNumber > rightNumber
        }
        return (sorted + unnumbered).map(\.element)
    }

    private func focusPgcEpisode(_ candidate: BilibiliResolvedCandidate, using proxy: ScrollViewProxy) {
        pgcEpisodeNavigationMessage = nil
        focusedControl = .pgcEpisodeCandidate(candidate.selectionID)
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(candidate.selectionID, anchor: .center)
        }
    }

    private func jumpToPgcEpisode(using proxy: ScrollViewProxy) {
        guard let number = Int(pgcEpisodeJumpText), number > 0 else {
            pgcEpisodeNavigationMessage = "Enter a positive published episode number."
            return
        }
        let navigationID = UUID()
        pgcEpisodeNavigationID = navigationID
        isNavigatingPgcEpisodes = true
        pgcEpisodeNavigationMessage = nil
        Task {
            let lookup = await bilibiliModel.resolvedPgcEpisode(
                number: number,
                serverAddressText: cacheModel.serverAddressText
            )
            guard pgcEpisodeNavigationID == navigationID else { return }
            pgcEpisodeNavigationID = nil
            isNavigatingPgcEpisodes = false
            if lookup.isComplete, let candidate = lookup.candidate {
                pgcEpisodeNavigationMessage = lookup.message
                focusPgcEpisode(candidate, using: proxy)
            } else if lookup.isComplete {
                pgcEpisodeNavigationMessage = "Episode \(number) is not in the available episode snapshot."
            } else {
                pgcEpisodeNavigationMessage = lookup.message ?? "Could not finish searching the episode snapshot."
            }
        }
    }

    private func loadLatestPgcEpisode(using proxy: ScrollViewProxy) {
        let navigationID = UUID()
        pgcEpisodeNavigationID = navigationID
        isNavigatingPgcEpisodes = true
        pgcEpisodeNavigationMessage = nil
        Task {
            let lookup = await bilibiliModel.latestResolvedPgcEpisode(serverAddressText: cacheModel.serverAddressText)
            guard pgcEpisodeNavigationID == navigationID else { return }
            pgcEpisodeNavigationID = nil
            isNavigatingPgcEpisodes = false
            guard lookup.isComplete else {
                pgcEpisodeNavigationMessage = lookup.message ?? "Could not reach the end of the episode snapshot."
                return
            }
            guard let candidate = lookup.candidate else {
                pgcEpisodeNavigationMessage = "No episodes are available in this snapshot."
                return
            }
            pgcEpisodeNavigationMessage = lookup.message
            focusPgcEpisode(candidate, using: proxy)
        }
    }

    private var bilibiliResultsListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Task Results", closeID: "bilibili-results-close") {
                dismissFullscreen(.bilibiliResults)
            }
            List {
                Section("Task") {
                    Text(bilibiliModel.statusMessage).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("bilibili-results-task-status")
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let hasPlayer = model.player != nil
                        Text(hasPlayer ? model.playbackState.displayTitle : "No active playback")
                            .accessibilityValue(hasPlayer ? model.playbackState.rawValue : "empty")
                            .accessibilityIdentifier("bilibili-results-playback-state")
                    }
                    if bilibiliModel.currentTask != nil || bilibiliModel.isSubmitting || bilibiliModel.isResolving {
                        ProgressView(value: bilibiliModel.progress)
                        if let summary = bilibiliModel.activePlaybackPolicySummary {
                            Text(summary).font(.caption).foregroundStyle(.secondary)
                        }
                        if let badge = bilibiliModel.progressiveCacheStatusBadge {
                            Label(badge.label, systemImage: badge.systemImage)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let fill = bilibiliModel.progressiveCacheFillStatus,
                            let fraction = fill.progressFraction
                        {
                            ProgressView(value: fraction)
                            Text(
                                "Offline fill: \(fill.progressBytes ?? 0) / \(fill.totalBytes) bytes (\(fill.progressPercentLabel ?? ""))"
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let errorMessage = bilibiliModel.errorMessage {
                        Text(errorMessage).font(.callout).foregroundStyle(.red)
                    }
                    if let summary = bilibiliModel.taskResultSummary {
                        Text(summary.statusMessage).font(.callout)
                        ProgressView(value: summary.progress)
                        Text(taskResultsPaginationSummary(totalCount: summary.totalCount))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Results") {
                    if let errorMessage = bilibiliModel.taskResultsErrorMessage {
                        Text(errorMessage).font(.callout).foregroundStyle(.red)
                    }
                    if bilibiliModel.taskResultsErrorMessage != nil && !bilibiliModel.hasMoreTaskResults {
                        Button {
                            Task {
                                await bilibiliModel.retryTaskResults(serverAddressText: cacheModel.serverAddressText)
                            }
                        } label: {
                            Label("Retry Results", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(bilibiliModel.isLoadingMoreTaskResults)
                        .focused($focusedControl, equals: .bilibiliTaskResultsRetryButton)
                    }
                    if bilibiliModel.taskResults.isEmpty && !bilibiliModel.hasMoreTaskResults
                        && !bilibiliModel.isLoadingMoreTaskResults
                    {
                        Text("No task results").foregroundStyle(.secondary)
                    }
                    ForEach(bilibiliModel.taskResults) { result in taskResultRow(result) }
                    if bilibiliModel.isLoadingMoreTaskResults { ProgressView("Loading results") }
                    if bilibiliModel.hasMoreTaskResults || bilibiliModel.isLoadingMoreTaskResults {
                        Button {
                            Task {
                                await bilibiliModel.loadMoreTaskResults(serverAddressText: cacheModel.serverAddressText)
                            }
                        } label: {
                            Label(
                                bilibiliModel.isLoadingMoreTaskResults ? "Loading Results" : "Load More Results",
                                systemImage: bilibiliModel.isLoadingMoreTaskResults
                                    ? "hourglass" : "chevron.down.circle")
                        }
                        .buttonStyle(.bordered)
                        .disabled(!bilibiliModel.hasMoreTaskResults || bilibiliModel.isLoadingMoreTaskResults)
                        .focused($focusedControl, equals: .bilibiliTaskResultsLoadMoreButton)
                    }
                }
            }
            .accessibilityIdentifier("bilibili-results-list")
        }
        .onExitCommand { dismissFullscreen(.bilibiliResults) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func taskResultRow(_ result: BilibiliTaskResultPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                Task {
                    await playBilibiliTaskResult(result)
                    dismissFullscreen(.bilibiliResults)
                }
            } label: {
                Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .disabled(!bilibiliModel.canPlay(result: result))
            .accessibilityLabel("Play \(result.title)")
            .accessibilityIdentifier("bilibili-result-play-\(result.id)")
            BilibiliTaskResultRow(result: result)
            ForEach(result.artifacts) { artifact in BilibiliTaskArtifactRow(artifact: artifact) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var isUITesting: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("--ui-testing")
        #else
            false
        #endif
    }

    private var bilibiliLoginControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bilibili Login")
                .font(.headline)
            Text(bilibiliLoginModel.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if bilibiliLoginModel.canStartLogin {
                Button {
                    Task {
                        await bilibiliLoginModel.startLogin()
                    }
                } label: {
                    Label(
                        bilibiliLoginModel.isStartingLogin ? "Starting Login" : "Sign In with QR Code",
                        systemImage: "qrcode"
                    )
                }
                .buttonStyle(.bordered)
                .disabled(bilibiliLoginModel.isStartingLogin)
            }

            if bilibiliLoginModel.canStartAccessKeyLogin {
                Button {
                    Task { await bilibiliLoginModel.startAccessKeyLogin() }
                } label: {
                    Label("Sign In with Browser", systemImage: "key.horizontal")
                }
                .buttonStyle(.bordered)
                .disabled(bilibiliLoginModel.isStartingLogin)
            }

            if bilibiliLoginModel.canCheckReadiness {
                Button {
                    Task { await bilibiliLoginModel.refreshReadiness() }
                } label: {
                    Label("Check Status", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }

            if bilibiliLoginModel.verificationQRPayload != nil {
                Button {
                    isLoginQRPresented = true
                } label: {
                    Label("Show Login QR Code", systemImage: "qrcode")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var bilibiliLoginQRSheet: some View {
        VStack(spacing: 24) {
            Text("Bilibili Web Login")
                .font(.title2.weight(.semibold))
            Text(bilibiliLoginModel.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let payload = bilibiliLoginModel.verificationQRPayload {
                BilibiliLoginQRCode(payload: payload)
                    .frame(width: 360, height: 360)
                    .accessibilityLabel("Bilibili Web login QR code")
            }

            if let link = bilibiliLoginModel.verificationLink {
                Text(link)
                    .font(.caption)
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 760)
            }

            Button("Close") {
                isLoginQRPresented = false
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var discoveryControls: some View {
        if discoveryModel.isSearching || discoveryModel.errorMessage != nil || !discoveryModel.discoveredServers.isEmpty
        {
            VStack(alignment: .leading, spacing: 8) {
                Text(discoveryModel.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                ForEach(discoveryModel.discoveredServers.prefix(4)) { server in
                    Button {
                        Task {
                            await selectDiscoveredServer(server)
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.displayName)
                                Text(server.detailText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "network")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(cacheModel.isLoading)
                }
            }
        }
    }

    @ViewBuilder
    private var cacheLoadMoreButton: some View {
        if cacheModel.hasMoreItems {
            Button {
                Task {
                    await cacheModel.loadMore()
                }
            } label: {
                Label(
                    cacheModel.isLoadingMore ? "Loading More" : "Load More",
                    systemImage: "chevron.down.circle"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!cacheModel.canLoadMore)
            .focused($focusedControl, equals: .cacheLoadMoreButton)
            .accessibilityIdentifier("cache-library-load-more")
        }
    }

    private var bilibiliControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bilibili")
                .font(.title3.weight(.semibold))

            TextField("BV1xx411c7mD or Bilibili URL", text: $bilibiliModel.sourceText)
                .keyboardType(.URL)
                .submitLabel(.go)
                .accessibilityIdentifier("bilibili-source")
                .onSubmit {
                    Task {
                        await bilibiliModel.submit(serverAddressText: cacheModel.serverAddressText)
                    }
                }
                .focused($focusedControl, equals: .bilibiliField)

            Button {
                Task {
                    await bilibiliModel.submit(serverAddressText: cacheModel.serverAddressText)
                }
            } label: {
                Label(bilibiliModel.submitButtonTitle, systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!bilibiliModel.canSubmit)
            .focused($focusedControl, equals: .bilibiliSubmitButton)
            .accessibilityIdentifier("bilibili-submit")

            Picker("Mode", selection: $bilibiliModel.submissionMode) {
                ForEach(BilibiliTaskSubmissionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("bilibili-mode")

            HStack(spacing: 10) {
                TextField("Quality", text: $bilibiliModel.qualityPreference)
                    .textContentType(.none)

                if bilibiliModel.submissionMode == .playback {
                    TextField("Codec", text: $bilibiliModel.encodingPreference)
                        .textContentType(.none)
                }

                TextField("Audio", text: $bilibiliModel.audioLanguagePreference)
                    .textContentType(.none)
            }

            if bilibiliModel.submissionMode == .playback {
                bilibiliPlaybackPolicyControls
            }

            if bilibiliModel.submissionMode == .download {
                bilibiliDownloadOptions
            }

            if let errorMessage = bilibiliModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("bilibili-error")
            }

            if let notice = bilibiliModel.fetchNotice {
                BilibiliFetchNoticeRow(notice: notice)
            }

            bilibiliResumptionControls

            if shouldShowStandaloneBilibiliNoticeAction {
                bilibiliReResolveButton
            }

            if bilibiliModel.currentTask != nil || bilibiliModel.isSubmitting || bilibiliModel.isResolving {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: bilibiliModel.progress)
                    Text(bilibiliModel.statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("bilibili-task-status")
                    if bilibiliModel.isReconnecting {
                        Label("Reconnecting task updates", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("bilibili.watch.status")
                    }
                    if let message = bilibiliModel.watchErrorMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("bilibili.watch.error")
                    }
                    if bilibiliModel.canRetryTaskUpdates {
                        Button {
                            bilibiliModel.retryTaskUpdates()
                        } label: {
                            Label("Reconnect Updates", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("bilibili.watch.retry")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                    }
                    if let summary = bilibiliModel.activePlaybackPolicySummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let badge = bilibiliModel.progressiveCacheStatusBadge {
                        Label(badge.label, systemImage: badge.systemImage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let fillStatus = bilibiliModel.progressiveCacheFillStatus,
                        let fillProgress = fillStatus.progressFraction
                    {
                        ProgressView(value: fillProgress)
                        Text(
                            "Offline fill: \(fillStatus.progressBytes ?? 0) / \(fillStatus.totalBytes) bytes (\(fillStatus.progressPercentLabel ?? ""))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 12) {
                Button {
                    Task {
                        await playBilibiliTask()
                    }
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .disabled(!bilibiliModel.canPlay)
                .accessibilityIdentifier("bilibili-play")

                Button {
                    Task {
                        await bilibiliModel.cancel(serverAddressText: cacheModel.serverAddressText)
                    }
                } label: {
                    Label(bilibiliModel.isCancelling ? "Cancelling" : "Cancel", systemImage: "xmark.circle")
                }
                .disabled(!bilibiliModel.canCancel)
                .accessibilityIdentifier("bilibili-cancel")
            }

            HStack(spacing: 12) {
                Button {
                    Task {
                        await bilibiliModel.retry(serverAddressText: cacheModel.serverAddressText)
                    }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .disabled(!bilibiliModel.canRetry)
                .accessibilityIdentifier("bilibili-retry")

                Button {
                    bilibiliModel.clearTask()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(!bilibiliModel.canClear)
                .accessibilityIdentifier("bilibili-clear")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
    }

    private var bilibiliDownloadOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Toggle("Subtitles", isOn: $bilibiliModel.downloadSubtitles)
                Toggle("Danmaku", isOn: $bilibiliModel.downloadDanmaku)
                Toggle("Cover", isOn: $bilibiliModel.downloadCover)
            }

            Picker("Subtitle AI", selection: $bilibiliModel.subtitleAIPolicy) {
                ForEach(bilibiliModel.availableSubtitleAIPolicies, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            .disabled(!bilibiliModel.downloadSubtitles)

            HStack(spacing: 16) {
                ForEach(bilibiliModel.availableDanmakuFormats, id: \.self) { format in
                    Toggle(
                        format.title,
                        isOn: Binding(
                            get: { bilibiliModel.isDanmakuFormatSelected(format) },
                            set: { bilibiliModel.setDanmakuFormat(format, selected: $0) }
                        )
                    )
                    .disabled(!bilibiliModel.downloadDanmaku)
                }
            }
        }
    }

    @ViewBuilder
    private var bilibiliResumptionControls: some View {
        if bilibiliModel.hasSavedTask || bilibiliModel.resumptionMessage != nil {
            VStack(alignment: .leading, spacing: 8) {
                if bilibiliModel.isRestoringTask {
                    ProgressView("Restoring saved task")
                        .controlSize(.small)
                }
                if let message = bilibiliModel.resumptionMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("bilibili-resumption-message")
                }

                HStack(spacing: 12) {
                    if bilibiliModel.canContinueSavedPlayback {
                        Button {
                            Task {
                                await continueSavedPlayback()
                            }
                        } label: {
                            Label("Continue", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .focused($focusedControl, equals: .bilibiliContinueButton)
                        .accessibilityIdentifier("bilibili-resumption-continue")
                    }

                    if bilibiliModel.hasSavedTask {
                        Button {
                            Task {
                                await bilibiliModel.retrySavedTask(
                                    serverAddressText: cacheModel.serverAddressText
                                )
                            }
                        } label: {
                            Label("Retry Restore", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(bilibiliModel.isRestoringTask || !cacheModel.hasServerAddress)
                        .focused($focusedControl, equals: .bilibiliRetryRestoreButton)
                        .accessibilityIdentifier("bilibili-resumption-retry")

                        Button {
                            bilibiliModel.forgetSavedTask()
                        } label: {
                            Label("Forget", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .focused($focusedControl, equals: .bilibiliForgetButton)
                        .accessibilityIdentifier("bilibili-resumption-forget")
                    }
                }
            }
        }
    }

    private var shouldShowStandaloneBilibiliNoticeAction: Bool {
        bilibiliModel.fetchNotice?.actionTitle == "Re-resolve"
            && bilibiliModel.canReResolve
            && !bilibiliModel.isWaitingForCandidateSelection
    }

    private var bilibiliReResolveButton: some View {
        Button {
            Task {
                await bilibiliModel.reResolve(serverAddressText: cacheModel.serverAddressText)
            }
        } label: {
            Label("Re-resolve", systemImage: "arrow.triangle.2.circlepath")
        }
        .buttonStyle(.bordered)
        .disabled(!bilibiliModel.canReResolve)
    }

    private var manualStreamControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("http://192.168.1.10:38686/video.mp4", text: $model.streamURLText)
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit(loadManualStream)
                .focused($focusedControl, equals: .urlField)

            if let validationMessage = model.validationMessage {
                Text(validationMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let playbackProgressReportingMessage = model.playbackProgressReportingMessage {
                Text(playbackProgressReportingMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 18) {
                Button(action: loadManualStream) {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .focused($focusedControl, equals: .playButton)

                Button(action: stopManualStream) {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(model.player == nil)

                Button(action: clearManualStream) {
                    Label("Clear", systemImage: "xmark.circle")
                }
                .disabled(!model.canClear)
            }
        }
    }

    private var bilibiliPlaybackPolicyControls: some View {
        HStack(spacing: 10) {
            Picker("Transcode", selection: $bilibiliModel.playbackTranscodingPreference) {
                ForEach(bilibiliModel.availableTranscodingPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)

            Picker("Variant", selection: $bilibiliModel.playbackCompatibleVariantPreference) {
                ForEach(bilibiliModel.availableCompatibleVariantPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)

            Picker("Weak Network", selection: $bilibiliModel.playbackWeakNetworkPreference) {
                ForEach(bilibiliModel.availableWeakNetworkPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var candidatePaginationSummary: String {
        let count = bilibiliModel.resolvedCandidates.count
        let noun = count == 1 ? "candidate" : "candidates"
        if bilibiliModel.hasMoreResolvedCandidates {
            return "\(count) \(noun) loaded | more items available"
        }
        return bilibiliModel.isResolvedCandidateWindowTruncated
            ? "\(count) \(noun) loaded | limited list ended"
            : "\(count) \(noun) loaded | full list loaded"
    }

    private func taskResultsPaginationSummary(totalCount: Int) -> String {
        let loadedCount = bilibiliModel.taskResults.count
        let noun = totalCount == 1 ? "result" : "results"
        if totalCount > loadedCount || bilibiliModel.hasMoreTaskResults {
            return "Showing \(loadedCount) of \(totalCount) \(noun) | next page available"
        }
        return "Showing \(loadedCount) of \(totalCount) \(noun)"
    }

    private func nativePlayerScreen(_ player: AVPlayer) -> some View {
        ZStack(alignment: .topLeading) {
            NativePlayerControllerRepresentable(
                player: player,
                model: model,
                onRequestDismiss: {
                    guard model.player === player else { return }
                    dismissFullscreen(.player)
                }
            )
            .ignoresSafeArea()

            if bilibiliModel.canRetryTaskUpdates {
                Button {
                    bilibiliModel.retryTaskUpdates()
                } label: {
                    Label("Reconnect Updates", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("bilibili.watch.retry.fullscreen")
                .focusSection()
                .padding(.top, 48)
                .padding(.trailing, 64)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if isUITesting {
                PlayerFullscreenTestingOverlay(model: model, bilibiliModel: bilibiliModel)
                    .padding(.top, 48)
                    .padding(.leading, 64)
                    .allowsHitTesting(false)
            }

            if let fullscreenResumeFailure {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Playback position not restored")
                        .font(.headline)
                    Text(fullscreenResumeFailure)
                        .font(.callout)
                    Button(action: retryFullscreenResume) {
                        Label("Retry Resume", systemImage: "arrow.clockwise")
                    }
                    .focused($focusedControl, equals: .retryFullscreenResume)
                    .accessibilityIdentifier("fullscreen-resume-retry")
                }
                .padding(24)
                .background(Color.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 48)
                .padding(.leading, 64)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityIdentifier("fullscreen-resume-failure")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player-fullscreen")
        .background(Color.black.ignoresSafeArea())
        .onExitCommand { dismissFullscreen(.player) }
        .task(id: fullscreenResumeAttempt?.id) {
            guard let attempt = fullscreenResumeAttempt else { return }
            await restoreFullscreenPosition(attempt)
        }
        .preferredColorScheme(.dark)
    }

    private func armPlaybackPresentation(returningTo tab: HomeTab, focus: FocusedControl) {
        retainedFullscreenPosition = nil
        fullscreenResumeAttempt = nil
        fullscreenResumeFailure = nil
        playbackReturnTab = tab
        playbackReturnFocus = focus
        isPlaybackPresentationPending = true
        presentPendingPlaybackIfReady()
    }

    private func playCachedItem(
        _ item: CacheLibraryItem,
        returningTo tab: HomeTab,
        focus: FocusedControl
    ) async {
        let manualInteractionSequence = model.manualInteractionSequence
        guard let url = await cacheModel.playbackURL(for: item) else {
            return
        }

        let progressContext = playbackProgressContext(for: item, playbackURL: url)
        let didStartPlayback = model.loadTransient(
            streamURLText: url.absoluteString,
            progressContext: progressContext,
            ifManualInteractionSequenceMatches: manualInteractionSequence
        )
        bilibiliModel.clearPlaybackStatus()
        cacheModel.finishPreparedPlayback(for: item, didStartPlayback: didStartPlayback)
        if didStartPlayback {
            armPlaybackPresentation(returningTo: tab, focus: focus)
            await refreshPlaybackProgressStatus()
        }
    }

    private func playLocalMediaItem(_ item: CacheLibraryItem, entry: LocalMediaEntry) {
        guard !isLocalMediaPlaybackPreparing else { return }
        isLocalMediaPlaybackPreparing = true
        localMediaPlaybackError = nil
        let manualInteractionSequence = model.manualInteractionSequence

        Task {
            guard let url = await cacheModel.playbackURL(for: item) else {
                localMediaPlaybackError = cacheModel.errorMessage ?? cacheModel.statusMessage
                isLocalMediaPlaybackPreparing = false
                focusedControl = .localMediaFile(entry.relativePath)
                return
            }

            let didStartPlayback = model.loadTransient(
                streamURLText: url.absoluteString,
                progressContext: playbackProgressContext(for: item, playbackURL: url),
                ifManualInteractionSequenceMatches: manualInteractionSequence
            )
            bilibiliModel.clearPlaybackStatus()
            isLocalMediaPlaybackPreparing = false
            if didStartPlayback {
                armPlaybackPresentation(
                    returningTo: .localMedia,
                    focus: .localMediaFile(entry.relativePath)
                )
                await refreshPlaybackProgressStatus()
            } else {
                focusedControl = .localMediaFile(entry.relativePath)
            }
        }
    }

    private func deleteCachedItem(_ item: CacheLibraryItem) async {
        let manualInteractionSequence = model.manualInteractionSequence
        let shouldStopActivePlayback =
            cacheModel.isActivePlaybackItem(item)
            || bilibiliModel.isActivePlaybackLibraryItem(id: item.id)
        let didRemove = await cacheModel.deleteItem(item) {
            if shouldStopActivePlayback, model.manualInteractionSequence == manualInteractionSequence {
                model.stop()
            }
        }
        if didRemove {
            bilibiliModel.clearTaskIfCachedLibraryItemDeleted(id: item.id)
        }
    }

    private func confirmDeleteCachedItem(_ item: CacheLibraryItem) {
        pendingDeleteItem = nil
        Task {
            await deleteCachedItem(item)
        }
    }

    @discardableResult
    private func selectDiscoveredServer(_ server: DiscoveredCacheServer) async -> CacheLibraryRefreshResult {
        discoveryModel.select(server)
        cacheModel.useDiscoveredServer(server)
        return await cacheModel.refresh()
    }

    private func autoConnectDiscoveredServerIfNeeded() async {
        guard
            !isUITesting,
            !isAutoDiscoveryConnecting,
            !cacheModel.hasServerAddress,
            let server = discoveryModel.discoveredServers.first(where: {
                !failedAutoDiscoveryServerIDs.contains($0.id)
            })
        else {
            return
        }

        isAutoDiscoveryConnecting = true
        let refreshResult = await selectDiscoveredServer(server)
        isAutoDiscoveryConnecting = false
        switch refreshResult {
        case .succeeded:
            failedAutoDiscoveryServerIDs = []
        case .failed:
            markAutoDiscoveryFailure(server)
            await autoConnectDiscoveredServerIfNeeded()
        case .superseded:
            break
        }
    }

    private func markAutoDiscoveryFailure(_ server: DiscoveredCacheServer) {
        let inserted = failedAutoDiscoveryServerIDs.insert(server.id).inserted
        cacheModel.clearFailedDiscoveredServer(server)
        guard inserted else {
            return
        }

        Task { @MainActor in
            try? await Task.sleep(for: autoDiscoveryRetryDelay)
            failedAutoDiscoveryServerIDs.remove(server.id)
            await autoConnectDiscoveredServerIfNeeded()
        }
    }

    private func playBilibiliTask() async {
        let manualInteractionSequence = model.manualInteractionSequence
        guard let url = bilibiliModel.playableURL else {
            return
        }

        cacheModel.clearPlaybackStatus()
        let progressContext = bilibiliModel.playbackProgressContext(
            serverAddressText: cacheModel.serverAddressText
        )
        let didStartPlayback = model.loadTransient(
            streamURLText: url.absoluteString,
            progressContext: progressContext,
            ifManualInteractionSequenceMatches: manualInteractionSequence
        )
        bilibiliModel.finishPreparedPlayback(didStartPlayback: didStartPlayback)
        if didStartPlayback {
            armPlaybackPresentation(returningTo: selectedHomeTab, focus: .bilibiliSubmitButton)
            await refreshPlaybackProgressStatus()
        }
    }

    private func playBilibiliTaskResult(_ result: BilibiliTaskResultPresentation) async {
        let didStart = startBilibiliTaskResult(
            result,
            returningTo: .settings,
            focus: .bilibiliResultsOpen,
            manualInteractionSequence: model.manualInteractionSequence
        )
        if didStart {
            await refreshPlaybackProgressStatus()
        }
    }

    private func startBilibiliTaskResult(
        _ result: BilibiliTaskResultPresentation,
        returningTo tab: HomeTab,
        focus: FocusedControl,
        manualInteractionSequence: Int
    ) -> Bool {
        guard model.manualInteractionSequence == manualInteractionSequence else { return false }
        guard let url = bilibiliModel.playableURL(for: result) else {
            return false
        }

        cacheModel.clearPlaybackStatus()
        let progressContext = bilibiliModel.playbackProgressContext(
            for: result,
            serverAddressText: cacheModel.serverAddressText
        )
        let didStartPlayback = model.loadTransient(
            streamURLText: url.absoluteString,
            progressContext: progressContext,
            ifManualInteractionSequenceMatches: manualInteractionSequence
        )
        bilibiliModel.finishPreparedPlayback(result: result, didStartPlayback: didStartPlayback)
        if didStartPlayback {
            armPlaybackPresentation(returningTo: tab, focus: focus)
        }
        return didStartPlayback
    }

    private func attemptPendingPgcPlayback() {
        guard let pending = pendingPgcPlayback else { return }
        let expectedRoute: FullscreenRoute? = pending.expectsEpisodePage ? .pgcEpisodes : nil
        guard pgcPlaybackAutoLaunchID == pending.launchID,
            activeFullscreen == expectedRoute,
            selectedHomeTab == pending.returnTab,
            cacheModel.bilibiliPgcBrowseEndpoint == pending.endpoint,
            model.manualInteractionSequence == pending.manualInteractionSequence
        else {
            pendingPgcPlayback = nil
            if pgcPlaybackAutoLaunchID == pending.launchID {
                pgcPlaybackAutoLaunchID = nil
            }
            return
        }
        guard bilibiliModel.currentTask?.id == pending.target.taskID else {
            if bilibiliModel.currentTask != nil {
                pendingPgcPlayback = nil
            }
            return
        }

        if let result = bilibiliModel.readyPgcPlaybackResult(for: pending.target) {
            pendingPgcPlayback = nil
            Task {
                guard pgcPlaybackAutoLaunchID == pending.launchID,
                    activeFullscreen == expectedRoute,
                    selectedHomeTab == pending.returnTab,
                    cacheModel.bilibiliPgcBrowseEndpoint == pending.endpoint,
                    bilibiliModel.currentTask?.id == pending.target.taskID,
                    model.manualInteractionSequence == pending.manualInteractionSequence
                else {
                    if pgcPlaybackAutoLaunchID == pending.launchID {
                        pgcPlaybackAutoLaunchID = nil
                    }
                    return
                }
                pgcPlaybackAutoLaunchID = nil
                let didStart = startBilibiliTaskResult(
                    result,
                    returningTo: pending.returnTab,
                    focus: pending.returnFocus,
                    manualInteractionSequence: pending.manualInteractionSequence
                )
                PgcPlaybackPresentationHandoff.completeSuccessfulStart(
                    didStartPlayback: didStart,
                    shouldDismissEpisodePage: pending.expectsEpisodePage && activeFullscreen == .pgcEpisodes,
                    dismissEpisodePage: { dismissFullscreen(.pgcEpisodes) },
                    refreshPlaybackStatus: { await refreshPlaybackProgressStatus() }
                )
            }
            return
        }

        if bilibiliModel.currentTaskFailedOrCancelled {
            recordPendingPgcPlaybackFailure(
                pending,
                message: bilibiliModel.errorMessage ?? bilibiliModel.statusMessage
            )
            return
        }

        if bilibiliModel.currentTaskIsTerminal {
            if bilibiliModel.isAwaitingCurrentTaskResultsSnapshot {
                return
            }
            recordPendingPgcPlaybackFailure(
                pending,
                message: bilibiliModel.taskResultsErrorMessage
                    ?? bilibiliModel.errorMessage
                    ?? bilibiliModel.statusMessage
            )
        }
    }

    private func recordPendingPgcPlaybackFailure(_ pending: PendingPgcPlayback, message: String) {
        pendingPgcPlayback = nil
        pgcPlaybackAutoLaunchID = nil
        if pending.expectsEpisodePage {
            pgcPlaybackErrorMessage = message
        } else {
            failedPgcSeason = pending.title
            pgcSeasonResolutionError = message
        }
    }

    private func continueSavedPlayback() async {
        let address = cacheModel.serverAddressText
        let manualInteractionSequence = model.manualInteractionSequence
        guard let endpoint = CacheServerEndpoint.normalized(from: address),
            let prepared = await bilibiliModel.prepareSavedPlayback(serverAddressText: address)
        else {
            return
        }

        guard !Task.isCancelled,
            cacheModel.serverAddressText == address,
            CacheServerEndpoint.normalized(from: cacheModel.serverAddressText) == endpoint,
            prepared.checkpoint.identity.task.matches(endpoint: endpoint),
            model.manualInteractionSequence == manualInteractionSequence
        else {
            return
        }

        cacheModel.clearPlaybackStatus()
        let didStartPlayback = await bilibiliModel.resumePreparedPlayback(prepared) {
            await model.loadTransientResumption(
                streamURLText: prepared.url.absoluteString,
                progressContext: prepared.progressContext,
                resumeCheckpoint: prepared.checkpoint,
                ifManualInteractionSequenceMatches: manualInteractionSequence
            )
        }
        if didStartPlayback {
            armPlaybackPresentation(returningTo: selectedHomeTab, focus: .bilibiliContinueButton)
            await refreshPlaybackProgressStatus()
        }
    }

    private func loadManualStream() {
        cacheModel.clearPlaybackStatus()
        bilibiliModel.clearPlaybackStatus()
        let previousPlayer = model.player
        model.load()
        if let player = model.player, player !== previousPlayer {
            armPlaybackPresentation(returningTo: .settings, focus: .playButton)
        }
    }

    private func stopManualStream() {
        cacheModel.clearPlaybackStatus()
        bilibiliModel.clearPlaybackStatus()
        model.stop()
    }

    private func clearManualStream() {
        cacheModel.clearPlaybackStatus()
        bilibiliModel.clearPlaybackStatus()
        model.clear()
    }

    private func playbackProgressContext(
        for item: CacheLibraryItem,
        playbackURL: URL
    ) -> PlayerPlaybackProgressContext? {
        guard item.isOfflineHLSCache else {
            return nil
        }
        guard let endpoint = CacheServerEndpoint.normalized(from: cacheModel.serverAddressText) else {
            return nil
        }

        return PlayerPlaybackProgressContext(
            endpoint: endpoint,
            playbackURI: playbackURL.absoluteString,
            libraryItemID: item.id,
            variantID: item.primaryVariantID ?? ""
        )
    }

    private func refreshPlaybackProgressStatus() async {
        await model.flushPlaybackProgressReports()
        await cacheModel.refreshHLSCacheStatus()
    }
}

@MainActor
enum PgcPlaybackPresentationHandoff {
    @discardableResult
    static func completeSuccessfulStart(
        didStartPlayback: Bool,
        shouldDismissEpisodePage: Bool,
        dismissEpisodePage: @MainActor () -> Void,
        refreshPlaybackStatus: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard didStartPlayback else { return nil }
        if shouldDismissEpisodePage {
            dismissEpisodePage()
        }
        return Task {
            await refreshPlaybackStatus()
        }
    }
}

@MainActor
private struct NativePlayerControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer
    let model: PlayerViewModel
    let onRequestDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onRequestDismiss: onRequestDismiss)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.delegate = context.coordinator
        context.coordinator.observeDefaultRate(of: player)
        updateNativeSpeeds(on: controller)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onRequestDismiss = onRequestDismiss
        controller.delegate = context.coordinator
        if controller.player !== player {
            controller.player = player
        }
        context.coordinator.observeDefaultRate(of: player)
        updateNativeSpeeds(on: controller)
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.onRequestDismiss = nil
        controller.delegate = nil
        controller.player = nil
    }

    private func updateNativeSpeeds(on controller: AVPlayerViewController) {
        guard #available(tvOS 16.0, *) else { return }
        let speeds = PlayerPlaybackSpeed.allCases.map {
            AVPlaybackSpeed(rate: $0.rate, localizedName: $0.displayTitle)
        }
        if controller.speeds.map(\.rate) != speeds.map(\.rate) {
            controller.speeds = speeds
        }
        if player.defaultRate == model.playbackSpeed.rate,
            controller.selectedSpeed?.rate != model.playbackSpeed.rate,
            let selectedSpeed = controller.speeds.first(where: { $0.rate == model.playbackSpeed.rate })
        {
            controller.selectSpeed(selectedSpeed)
        }
    }

    @MainActor
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        private let model: PlayerViewModel
        var onRequestDismiss: (() -> Void)?
        private weak var observedPlayer: AVPlayer?
        private var rateObservation: NSKeyValueObservation?

        init(
            model: PlayerViewModel,
            onRequestDismiss: @escaping () -> Void
        ) {
            self.model = model
            self.onRequestDismiss = onRequestDismiss
            super.init()
        }

        nonisolated func playerViewControllerShouldDismiss(_ playerViewController: AVPlayerViewController) -> Bool {
            Task { @MainActor [weak self] in
                self?.onRequestDismiss?()
            }
            return false
        }

        func observeDefaultRate(of player: AVPlayer) {
            guard observedPlayer !== player else { return }
            rateObservation = nil
            observedPlayer = player
            rateObservation = player.observe(\.defaultRate, options: [.new]) { [weak self] _, change in
                guard let rate = change.newValue else { return }
                Task { @MainActor [weak self] in
                    self?.synchronizeModelSpeed(to: rate)
                }
            }
        }

        private func synchronizeModelSpeed(to rate: Float) {
            guard let speed = PlayerPlaybackSpeed.allCases.first(where: { abs($0.rate - rate) < 0.001 }),
                model.playbackSpeed != speed
            else {
                return
            }
            model.setPlaybackSpeed(speed)
        }
    }
}

private struct PlayerFullscreenTestingOverlay: View {
    @ObservedObject var model: PlayerViewModel
    @ObservedObject var bilibiliModel: BilibiliTaskViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Fullscreen Playback")
                .font(.caption.weight(.semibold))
            PlaybackTimelineStatus(model: model)

            if bilibiliModel.currentTask != nil || bilibiliModel.isSubmitting || bilibiliModel.isResolving {
                Text(bilibiliModel.statusMessage)
                    .font(.caption)
                    .accessibilityIdentifier("bilibili-task-status")
                if let task = bilibiliModel.currentTask {
                    Text(task.state.lowercased())
                        .font(.caption)
                        .accessibilityIdentifier("bilibili-fullscreen-task-state")
                }
                if bilibiliModel.isReconnecting {
                    Text("Reconnecting task updates")
                        .font(.caption)
                        .accessibilityIdentifier("bilibili.watch.status")
                }
                if let message = bilibiliModel.watchErrorMessage {
                    Text(message)
                        .font(.caption)
                        .accessibilityIdentifier("bilibili.watch.error")
                }
                if bilibiliModel.canRetryTaskUpdates {
                    Text("Reconnect Updates available")
                        .font(.caption)
                        .accessibilityIdentifier("bilibili.watch.retry-available")
                }
            }

            if let notice = bilibiliModel.fetchNotice {
                BilibiliFetchNoticeRow(notice: notice)
                    .accessibilityIdentifier("bilibili-fetch-notice")
            }
            PlaybackResumePositionObservationStatus(model: model)
        }
        .padding(16)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .focusable(false)
    }
}

private struct PlaybackTimelineStatus: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let seconds = model.player?.currentTime().seconds ?? 0
            let duration = model.player?.currentItem?.duration.seconds ?? 0
            let validSeconds = Self.safeSeconds(seconds)
            let validDuration = Self.safeSeconds(duration)
            let state = model.playbackState

            HStack(spacing: 12) {
                Text("Playback \(Self.timeLabel(validSeconds)) / \(Self.timeLabel(validDuration))")
                    .accessibilityLabel("Playback timeline")
                    .accessibilityValue(String(format: "%.1f/%.1f", validSeconds, validDuration))
                    .accessibilityIdentifier("playback-timeline")

                Text(state.displayTitle)
                    .accessibilityValue(state.rawValue)
                    .accessibilityIdentifier("playback-state")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private static func timeLabel(_ seconds: Double) -> String {
        let totalSeconds = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private static func safeSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        return min(max(0, seconds), Double(Int32.max))
    }
}

private struct PlaybackResumePositionObservationStatus: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        if let observation = model.playbackResumePositionObservation {
            Text("Restored playback position")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Playback resume observation")
                .accessibilityValue(Self.value(for: observation))
                .accessibilityIdentifier("playback-resume-observation")
        }
    }

    private static func value(for observation: PlaybackResumePositionObservation) -> String {
        let identity = observation.identity
        let values: [String: String] = [
            "source": observation.source.rawValue,
            "requestID": observation.requestID.uuidString,
            "serverID": identity.task.serverID,
            "taskID": identity.task.taskID,
            "resultID": identity.resultID ?? "",
            "libraryItemID": identity.libraryItemID,
            "variantID": identity.variantID,
            "requested": String(observation.requestedPositionSeconds),
            "observed": String(observation.observedPositionSeconds),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

private struct BilibiliLoginQRCode: View {
    let payload: String
    private static let context = CIContext()

    var body: some View {
        Group {
            if let image = qrImage {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(24)
                    .background(Color.white)
            } else {
                Image(systemName: "qrcode")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }

    private var qrImage: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }
        return Self.context.createCGImage(output, from: output.extent)
    }
}

private struct CacheLibraryRow: View {
    let item: CacheLibraryItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.availabilitySystemImage)
                .foregroundStyle(item.hasPlayableVariant ? Color.secondary : Color.red)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 8) {
                Text(item.displayTitle)
                    .font(.headline)
                    .lineLimit(2)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 10) {
                    if let primaryVariant = item.primaryVariant {
                        Text(primaryVariant.displayLabel)
                    }
                    Text(item.availabilityLabel)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }
}

private struct BilibiliTaskResultRow: View {
    let result: BilibiliTaskResultPresentation

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(result.statusLabel)
                        .accessibilityIdentifier("bilibili-result-status-\(result.id)")
                    if !result.subtitle.isEmpty {
                        Text(result.subtitle)
                    }
                    if !result.message.isEmpty, result.isFailed || result.isCancelled {
                        Text(result.message)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if let fillStatus = result.hlsCacheFillStatus {
                    Label(fillStatus.displayLabel, systemImage: fillStatus.systemImage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let fillProgress = fillStatus.progressFraction {
                        ProgressView(value: fillProgress)
                        Text(
                            "\(fillStatus.progressBytes ?? 0) / \(fillStatus.totalBytes) bytes (\(fillStatus.progressPercentLabel ?? ""))"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } icon: {
            Image(systemName: result.statusSystemImage)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BilibiliTaskArtifactRow: View {
    let artifact: BilibiliTaskArtifactPresentation

    private var detail: String {
        [artifact.kind, artifact.state, artifact.format, artifact.languageTag]
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(artifact.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !artifact.message.isEmpty {
                    Text(artifact.message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        } icon: {
            Image(systemName: artifact.isAvailable ? "doc.text" : "doc.text.magnifyingglass")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 28)
    }
}

private struct BilibiliFetchNoticeRow: View {
    let notice: BilibiliFetchNotice

    private var color: Color {
        switch notice.tone {
        case .info:
            return .secondary
        case .warning:
            return .yellow
        case .error:
            return .red
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(notice.title)
                    .font(.caption.weight(.semibold))
                Text(notice.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        } icon: {
            Image(systemName: notice.systemImage)
        }
        .foregroundStyle(color)
    }
}

private struct CacheStatusBadgeRow: View {
    let badge: CacheStatusBadge

    private var color: Color {
        switch badge.tone {
        case .ready:
            return .green
        case .info:
            return .secondary
        case .warning:
            return .yellow
        case .error:
            return .red
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(badge.label)
                    .font(.caption.weight(.semibold))
                if let detail = badge.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        } icon: {
            Image(systemName: badge.systemImage)
        }
        .foregroundStyle(color)
    }
}

private struct CacheRootRow: View {
    let root: CacheRoot

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: root.writable ? "externaldrive.fill" : "lock.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text(root.displayLabel)
                    .font(.caption.weight(.semibold))
                Text(root.capacityLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.secondary)
    }
}

private struct ResolverSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ResolverSettingsViewModel
    @State private var isEditorPresented = false
    @State private var editingEndpointID: String?
    @State private var showingDiscardConfirmation = false

    init(endpoint: CacheServerEndpoint) {
        _model = StateObject(
            wrappedValue: ResolverSettingsViewModel(client: GRPCCacheControlClient(endpoint: endpoint))
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(ResolverSettingsViewModel.securityWarning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.yellow)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.isLoading && model.snapshot == nil {
                    Section {
                        ProgressView("Loading resolver settings")
                    }
                }

                if !model.builtinEndpoints.isEmpty {
                    Section("Built-in Resolvers") {
                        ForEach(model.builtinEndpoints) { endpoint in
                            Toggle(
                                isOn: Binding(
                                    get: { !model.disabledBuiltinHostIDs.contains(endpoint.hostID) },
                                    set: { model.setBuiltin(endpoint, enabled: $0) }
                                )
                            ) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(endpoint.name)
                                    Text(
                                        "\(endpoint.origin) · \(endpoint.regions.map(\.rawValue).joined(separator: ", "))"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Custom Resolvers") {
                    ForEach(model.customEndpoints) { endpoint in
                        HStack(spacing: 16) {
                            Button {
                                editingEndpointID = endpoint.id
                                isEditorPresented = true
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(endpoint.name)
                                        .foregroundStyle(.primary)
                                    Text(
                                        "\(endpoint.origin) · \(endpoint.regions.map(\.rawValue).joined(separator: ", "))"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)

                            Toggle(
                                "Enabled",
                                isOn: Binding(
                                    get: {
                                        model.customEndpoints.first(where: { $0.id == endpoint.id })?.enabled ?? false
                                    },
                                    set: { enabled in
                                        update(endpointID: endpoint.id, enabled: enabled)
                                    }
                                )
                            )

                            Button(role: .destructive) {
                                remove(endpointID: endpoint.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel("Remove \(endpoint.name)")
                        }
                    }

                    Button {
                        editingEndpointID = nil
                        isEditorPresented = true
                    } label: {
                        Label("Add Resolver", systemImage: "plus")
                    }
                    .disabled(model.customEndpoints.count >= 32)
                }

                if let errorMessage = model.errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let statusMessage = model.statusMessage {
                    Section {
                        Text(statusMessage)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Resolver Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        if model.hasChanges {
                            showingDiscardConfirmation = true
                        } else {
                            dismiss()
                        }
                    }
                    .accessibilityHint("Close resolver settings")
                }
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await model.reload() }
                    } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isLoading || model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await model.save() }
                    } label: {
                        Label(model.isSaving ? "Saving" : "Save", systemImage: "checkmark")
                    }
                    .disabled(!model.isAvailable || !model.hasChanges || model.isLoading || model.isSaving)
                }
            }
            .task { await model.load() }
            .confirmationDialog(
                "Discard Unsaved Changes?",
                isPresented: $showingDiscardConfirmation,
                titleVisibility: .visible
            ) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("Your resolver changes have not been saved.")
            }
            .sheet(isPresented: $isEditorPresented) {
                ResolverCustomEndpointEditor(
                    endpoint: editingEndpointID.flatMap { id in model.customEndpoints.first { $0.id == id } }
                ) { name, origin, regions in
                    do {
                        if let editingEndpointID,
                            let index = model.customEndpoints.firstIndex(where: { $0.id == editingEndpointID })
                        {
                            try model.updateCustom(
                                at: index,
                                name: name,
                                origin: origin,
                                regions: regions,
                                enabled: model.customEndpoints[index].enabled
                            )
                        } else if editingEndpointID != nil {
                            return Self.message(for: .missingEntry)
                        } else {
                            try model.addCustom(name: name, origin: origin, regions: regions)
                        }
                        return nil
                    } catch let error as ResolverSettingsValidationError {
                        return Self.message(for: error)
                    } catch {
                        return error.localizedDescription
                    }
                }
            }
        }
    }

    private func update(endpointID: String, enabled: Bool) {
        guard let index = model.customEndpoints.firstIndex(where: { $0.id == endpointID }) else { return }
        let endpoint = model.customEndpoints[index]
        try? model.updateCustom(
            at: index,
            name: endpoint.name,
            origin: endpoint.origin,
            regions: endpoint.regions,
            enabled: enabled
        )
    }

    private func remove(endpointID: String) {
        guard let index = model.customEndpoints.firstIndex(where: { $0.id == endpointID }) else { return }
        model.removeCustom(at: index)
    }

    private static func message(for error: ResolverSettingsValidationError) -> String {
        switch error {
        case .invalidName: "Enter a name without control characters (128 bytes maximum)."
        case .invalidOrigin: "Enter an HTTPS origin with no path, credentials, query, or fragment."
        case .invalidRegions: "Select at least one region."
        case .duplicateHost: "That hostname is already used by another resolver."
        case .missingEntry: "This resolver is no longer available. Reload settings and try again."
        case .tooManyEntries: "A maximum of 32 custom resolvers is supported."
        }
    }
}

private struct ResolverCustomEndpointEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var origin: String
    @State private var selectedRegions: Set<ResolverRegion>
    @State private var validationMessage: String?

    let onSave: (String, String, [ResolverRegion]) -> String?

    init(
        endpoint: ResolverCustomEndpoint?,
        onSave: @escaping (String, String, [ResolverRegion]) -> String?
    ) {
        _name = State(initialValue: endpoint?.name ?? "")
        _origin = State(initialValue: endpoint?.origin ?? "https://")
        _selectedRegions = State(initialValue: Set(endpoint?.regions ?? [.all]))
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Resolver") {
                    TextField("Name", text: $name)
                    TextField("HTTPS origin", text: $origin)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Regions") {
                    ForEach(ResolverRegion.allCases) { region in
                        Toggle(
                            region.rawValue.uppercased(),
                            isOn: Binding(
                                get: { selectedRegions.contains(region) },
                                set: { isSelected in
                                    if isSelected {
                                        selectedRegions.insert(region)
                                    } else {
                                        selectedRegions.remove(region)
                                    }
                                }
                            )
                        )
                    }
                    ForEach(
                        selectedRegions.filter { !ResolverRegion.allCases.contains($0) }.sorted {
                            $0.rawValue < $1.rawValue
                        }
                    ) { region in
                        Label("Preserved region: \(region.rawValue)", systemImage: "lock")
                            .foregroundStyle(.secondary)
                    }
                }

                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(name.isEmpty ? "Add Resolver" : "Edit Resolver")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        validationMessage = onSave(name, origin, selectedRegions.sorted { $0.rawValue < $1.rawValue })
                        if validationMessage == nil { dismiss() }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedRegions.isEmpty)
                }
            }
        }
    }
}
