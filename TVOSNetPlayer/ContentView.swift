import SwiftUI
import AVKit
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
    @StateObject private var pgcBrowseModel = BilibiliPgcBrowseViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingDeleteItem: CacheLibraryItem?
    @State private var isCacheLibraryPresented = false
    @State private var areBilibiliCandidatesPresented = false
    @State private var areBilibiliResultsPresented = false
    @State private var presentedPgcBrowseList: PgcBrowseList?
    @State private var pgcBrowsePresentationID = UUID()
    @State private var pgcResolutionTask: Task<Void, Never>?
    @State private var pgcResolutionPresentationID: UUID?
    @State private var pgcResolutionEndpoint: CacheServerEndpoint?
    @State private var failedPgcSeason: BilibiliPgcTitle?
    @State private var pgcSeasonResolutionError: String?
    @State private var shouldPresentCandidatesAfterPgcDismissal = false
    @State private var pgcBrowseReturnFocus: FocusedControl = .animeTimetableOpen
    @State private var isLoginQRPresented = false
    @State private var isResolverSettingsPresented = false
    @State private var isMediaDirectorySettingsPresented = false
    @State private var mediaDirectorySettingsSheetEndpoint: CacheServerEndpoint?
    @State private var isAutoDiscoveryConnecting = false
    @State private var failedAutoDiscoveryServerIDs: Set<String> = []
    @State private var needsSavedPlaybackRevalidation = false
    @FocusState private var focusedControl: FocusedControl?
    private let autoDiscoveryRetryDelay: Duration = .seconds(30)

    private enum FocusedControl: Hashable {
        case cacheServerField
        case refreshButton
        case cacheLibraryOpen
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
        case pgcAnimeSeason(UInt64)
        case pgcMovieSeason(UInt64)
        case pgcMovieLoadMore
        case bilibiliResultsOpen
        case bilibiliTaskResultsLoadMoreButton
        case bilibiliTaskResultsRetryButton
        case urlField
        case playButton
        case playbackToggleButton
        case playbackSkipBackwardButton
        case playbackSkipForwardButton
    }

    private enum PgcBrowseList: String, Identifiable, Equatable {
        case animeTimetable
        case movieIndex

        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("TVOS Net Player")
                        .font(.largeTitle.weight(.semibold))
                    Text("\(model.statusMessage) \(cacheModel.statusMessage) \(bilibiliModel.statusMessage)")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("app-status")
                }

                HStack(alignment: .top, spacing: 34) {
                    cacheControls
                        .frame(width: 500)

                    VStack(alignment: .leading, spacing: 22) {
                        manualStreamControls
                        playbackArea
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 58)
        }
        .task(id: cacheModel.serverAddressText) {
            await bilibiliModel.restoreSavedTask(serverAddressText: cacheModel.serverAddressText)
        }
        .onAppear {
            pgcBrowseModel.useSupportedEndpoint(cacheModel.bilibiliPgcBrowseEndpoint)
            if !isUITesting {
                discoveryModel.start()
                Task {
                    await bilibiliLoginModel.activate(serverAddressText: cacheModel.serverAddressText)
                }
            }
            focusedControl =
                cacheModel.serverAddressText.isEmpty
                ? .cacheServerField
                : (model.streamURLText.isEmpty ? .refreshButton : .playButton)
            if !isUITesting {
                Task {
                    await autoConnectDiscoveredServerIfNeeded()
                }
            }
        }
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
            closePgcBrowseList()
            pgcBrowseModel.useSupportedEndpoint(endpoint)
            if endpoint == nil {
                shouldPresentCandidatesAfterPgcDismissal = false
            }
        }
        .onChange(of: bilibiliLoginModel.verificationQRPayload) { _, payload in
            isLoginQRPresented = payload != nil
        }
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
        .onChange(of: scenePhase) { previousPhase, phase in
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
        .fullScreenCover(
            isPresented: $isCacheLibraryPresented,
            onDismiss: {
                focusedControl = .cacheLibraryOpen
            }
        ) {
            cacheLibraryListScreen
        }
        .fullScreenCover(
            isPresented: $areBilibiliCandidatesPresented,
            onDismiss: {
                focusedControl = .bilibiliCandidatesOpen
            }
        ) {
            bilibiliCandidatesListScreen
        }
        .fullScreenCover(
            isPresented: $areBilibiliResultsPresented,
            onDismiss: {
                focusedControl = .bilibiliResultsOpen
            }
        ) {
            bilibiliResultsListScreen
        }
        .fullScreenCover(item: $presentedPgcBrowseList, onDismiss: handlePgcBrowseDismissal) { list in
            switch list {
            case .animeTimetable:
                animeTimetableListScreen
            case .movieIndex:
                movieIndexListScreen
            }
        }
        .sheet(isPresented: $isLoginQRPresented) {
            bilibiliLoginQRSheet
        }
        .sheet(isPresented: $isResolverSettingsPresented) {
            if let endpoint = cacheModel.resolverSettingsEndpoint {
                ResolverSettingsSheet(endpoint: endpoint)
            }
        }
        .sheet(
            isPresented: $isMediaDirectorySettingsPresented,
            onDismiss: refreshAfterMediaDirectorySettingsDismissal
        ) {
            if let endpoint = mediaDirectorySettingsSheetEndpoint {
                MediaDirectorySettingsSheet(endpoint: endpoint) {
                    _ = await cacheModel.refresh()
                }
            }
        }
    }

    private func presentMediaDirectorySettings() {
        guard let endpoint = cacheModel.mediaDirectorySettingsEndpoint else { return }
        mediaDirectorySettingsSheetEndpoint = endpoint
        isMediaDirectorySettingsPresented = true
    }

    private func refreshAfterMediaDirectorySettingsDismissal() {
        guard let openedEndpoint = mediaDirectorySettingsSheetEndpoint else { return }
        mediaDirectorySettingsSheetEndpoint = nil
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

    private var cacheControls: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                Text(cacheModel.serverName)
                    .font(.title2.weight(.semibold))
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
                    .onSubmit {
                        Task {
                            await cacheModel.refresh()
                        }
                    }
                    .focused($focusedControl, equals: .cacheServerField)

                    if let errorMessage = cacheModel.errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                HStack(spacing: 14) {
                    Button {
                        Task {
                            await cacheModel.refresh()
                        }
                    } label: {
                        Label(cacheModel.isLoading ? "Loading" : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cache-server-refresh")
                    .disabled(!cacheModel.canRefresh)
                    .focused($focusedControl, equals: .refreshButton)

                    if cacheModel.supportsResolverSettingsWrite,
                        cacheModel.resolverSettingsEndpoint != nil
                    {
                        Button {
                            isResolverSettingsPresented = true
                        } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("media-directory-settings")
                    }

                    if cacheModel.mediaDirectorySettingsEndpoint != nil {
                        Button(action: presentMediaDirectorySettings) {
                            Label("Media Folders", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                nativeListOpeners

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
                bilibiliControls
            }
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("cache-controls-scroll")
    }

    private var nativeListOpeners: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isCacheLibraryPresented = true
            } label: {
                Label("Cache Library (\(cacheModel.items.count))", systemImage: "externaldrive")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .cacheLibraryOpen)
            .accessibilityIdentifier("cache-library-open")

            if cacheModel.bilibiliPgcBrowseEndpoint != nil {
                Button {
                    presentPgcBrowseList(.animeTimetable)
                } label: {
                    Label("Anime Timetable", systemImage: "calendar")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .focused($focusedControl, equals: .animeTimetableOpen)
                .accessibilityIdentifier("bilibili-pgc-anime-open")

                Button {
                    presentPgcBrowseList(.movieIndex)
                } label: {
                    Label("Movie Index", systemImage: "film.stack")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .focused($focusedControl, equals: .movieIndexOpen)
                .accessibilityIdentifier("bilibili-pgc-movie-open")
            }

            Button {
                areBilibiliCandidatesPresented = true
            } label: {
                Label("Resolved Candidates (\(bilibiliModel.resolvedCandidates.count))", systemImage: "list.bullet")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .bilibiliCandidatesOpen)
            .accessibilityIdentifier("bilibili-candidates-open")

            Button {
                areBilibiliResultsPresented = true
            } label: {
                Label("Task Results (\(bilibiliModel.taskResults.count))", systemImage: "rectangle.stack")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focused($focusedControl, equals: .bilibiliResultsOpen)
            .accessibilityIdentifier("bilibili-results-open")
        }
    }

    private func presentPgcBrowseList(_ list: PgcBrowseList) {
        guard let endpoint = cacheModel.bilibiliPgcBrowseEndpoint else { return }
        invalidatePgcResolution()
        pgcBrowsePresentationID = UUID()
        pgcBrowseModel.useSupportedEndpoint(endpoint)
        pgcBrowseReturnFocus = list == .animeTimetable ? .animeTimetableOpen : .movieIndexOpen
        focusedControl = pgcBrowseReturnFocus
        presentedPgcBrowseList = list
    }

    private func presentCandidatesAfterPgcDismissal() {
        guard shouldPresentCandidatesAfterPgcDismissal else {
            focusedControl = pgcBrowseReturnFocus
            return
        }
        shouldPresentCandidatesAfterPgcDismissal = false
        areBilibiliCandidatesPresented = true
    }

    private func handlePgcBrowseDismissal() {
        invalidatePgcResolution()
        presentCandidatesAfterPgcDismissal()
    }

    private func selectPgcTitle(_ title: BilibiliPgcTitle) {
        guard let endpoint = cacheModel.bilibiliPgcBrowseEndpoint,
            presentedPgcBrowseList != nil
        else { return }
        invalidatePgcResolution()
        let presentationID = pgcBrowsePresentationID
        pgcResolutionPresentationID = presentationID
        pgcResolutionEndpoint = endpoint
        pgcResolutionTask = Task {
            let prepared = await bilibiliModel.resolvePgcSeason(
                seasonID: title.seasonID,
                serverAddressText: endpoint.displayAddress
            )
            guard !Task.isCancelled,
                pgcResolutionPresentationID == presentationID,
                pgcBrowsePresentationID == presentationID,
                pgcResolutionEndpoint == endpoint,
                cacheModel.bilibiliPgcBrowseEndpoint == endpoint,
                presentedPgcBrowseList != nil
            else { return }
            guard prepared else {
                failedPgcSeason = title
                pgcSeasonResolutionError = bilibiliModel.errorMessage ?? "Could not resolve this season."
                return
            }
            shouldPresentCandidatesAfterPgcDismissal = true
            closePgcBrowseList()
        }
    }

    private func invalidatePgcResolution() {
        bilibiliModel.invalidatePgcResolution()
        pgcResolutionTask?.cancel()
        pgcResolutionTask = nil
        pgcResolutionPresentationID = nil
        pgcResolutionEndpoint = nil
        failedPgcSeason = nil
        pgcSeasonResolutionError = nil
    }

    private func closePgcBrowseList() {
        invalidatePgcResolution()
        presentedPgcBrowseList = nil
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
                isCacheLibraryPresented = false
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
                                    await playCachedItem(item)
                                    isCacheLibraryPresented = false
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
        .onExitCommand { isCacheLibraryPresented = false }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var animeTimetableListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Anime Timetable", closeID: "bilibili-pgc-anime-close") {
                closePgcBrowseList()
            }
            List {
                if bilibiliModel.isResolving {
                    Section {
                        ProgressView("Resolving selected season")
                    }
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
                            pgcBrowseModel.animeErrorMessage == nil ? "No anime scheduled." : "No timetable available."
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                ForEach(pgcBrowseModel.animeDays, id: \.dateTimestamp) { day in
                    Section(day.isToday ? "\(day.date) (Today)" : day.date) {
                        ForEach(day.titles, id: \.seasonID) { title in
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
                            .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
                            .focused($focusedControl, equals: .pgcAnimeSeason(title.seasonID))
                            .accessibilityIdentifier("bilibili-pgc-anime-season-\(title.seasonID)")
                        }
                    }
                }
            }
            .accessibilityIdentifier("bilibili-pgc-anime-list")
        }
        .task { await pgcBrowseModel.loadAnimeTimetable() }
        .onExitCommand { closePgcBrowseList() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var movieIndexListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Movie Index", closeID: "bilibili-pgc-movie-close") {
                closePgcBrowseList()
            }
            List {
                if bilibiliModel.isResolving {
                    Section { ProgressView("Resolving selected season") }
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
                                    if pgcBrowseModel.movieTitles.isEmpty {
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
                if pgcBrowseModel.movieTitles.isEmpty, !pgcBrowseModel.isLoadingMovies {
                    Section {
                        Text(pgcBrowseModel.movieErrorMessage == nil ? "No movies available." : "No movies loaded.")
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
                            .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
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
            .accessibilityIdentifier("bilibili-pgc-movie-list")
        }
        .task { await pgcBrowseModel.loadMovies() }
        .onExitCommand { closePgcBrowseList() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var bilibiliCandidatesListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Resolved Candidates", closeID: "bilibili-candidates-close") {
                areBilibiliCandidatesPresented = false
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
        .onExitCommand { areBilibiliCandidatesPresented = false }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var bilibiliResultsListScreen: some View {
        VStack(spacing: 0) {
            nativeListHeader(title: "Task Results", closeID: "bilibili-results-close") {
                areBilibiliResultsPresented = false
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
        .onExitCommand { areBilibiliResultsPresented = false }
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
                    areBilibiliResultsPresented = false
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
                        await bilibiliModel.submit(serverAddressText: cacheModel.serverAddressText)
                    }
                } label: {
                    Label(bilibiliModel.submitButtonTitle, systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!bilibiliModel.canSubmit)
                .focused($focusedControl, equals: .bilibiliSubmitButton)
                .accessibilityIdentifier("bilibili-submit")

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

    private var playbackArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            playerSurface
            PlaybackTimelineStatus(model: model)
            if isUITesting {
                PlaybackResumePositionObservationStatus(model: model)
            }
            playbackControls
        }
    }

    private var playerSurface: some View {
        Group {
            if let player = model.player {
                if model.isPlaybackPositionUnrestored {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.white.opacity(0.08))
                        if model.playbackState == .buffering {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Playback position pending")
                    .accessibilityIdentifier("player-resume-pending")
                } else {
                    VideoPlayer(player: player)
                        .id(model.loadedURL)
                }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.white.opacity(0.08))
                    Text("Enter a local or remote stream URL")
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("player-empty-state")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var playbackControls: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            HStack(spacing: 12) {
                Button {
                    model.togglePlayback()
                } label: {
                    let isPaused = !model.playbackState.canPause
                    Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                }
                .accessibilityIdentifier("playback-toggle")
                .focused($focusedControl, equals: .playbackToggleButton)
                .disabled(model.player == nil)

                Button {
                    model.skipBackward()
                } label: {
                    Label("10s", systemImage: "gobackward.10")
                }
                .accessibilityIdentifier("playback-skip-backward")
                .focused($focusedControl, equals: .playbackSkipBackwardButton)
                .disabled(!model.canUsePlaybackControls)

                Button {
                    model.skipForward()
                } label: {
                    Label("10s", systemImage: "goforward.10")
                }
                .accessibilityIdentifier("playback-skip-forward")
                .focused($focusedControl, equals: .playbackSkipForwardButton)
                .disabled(!model.canUsePlaybackControls)

                Picker("Speed", selection: playbackSpeedBinding) {
                    ForEach(PlayerPlaybackSpeed.allCases) { speed in
                        Text(speed.displayTitle).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 360)
                .accessibilityIdentifier("playback-speed")
            }
        }
    }

    private var playbackSpeedBinding: Binding<PlayerPlaybackSpeed> {
        Binding(
            get: { model.playbackSpeed },
            set: { model.setPlaybackSpeed($0) }
        )
    }

    private func playCachedItem(_ item: CacheLibraryItem) async {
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
            await refreshPlaybackProgressStatus()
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
            await refreshPlaybackProgressStatus()
        }
    }

    private func playBilibiliTaskResult(_ result: BilibiliTaskResultPresentation) async {
        let manualInteractionSequence = model.manualInteractionSequence
        guard let url = bilibiliModel.playableURL(for: result) else {
            return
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
            await refreshPlaybackProgressStatus()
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
            await refreshPlaybackProgressStatus()
        }
    }

    private func loadManualStream() {
        cacheModel.clearPlaybackStatus()
        bilibiliModel.clearPlaybackStatus()
        model.load()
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
