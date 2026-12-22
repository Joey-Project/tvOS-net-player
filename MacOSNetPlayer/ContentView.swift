import AVKit
import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import TVOSNetPlayerCacheClient
import TVOSNetPlayerCore

struct ContentView: View {
    @ObservedObject var model: PlayerViewModel
    @ObservedObject var cacheModel: CacheLibraryViewModel
    @ObservedObject var discoveryModel: CacheServerDiscoveryViewModel
    @ObservedObject var bilibiliModel: BilibiliTaskViewModel
    @ObservedObject var diagnosticsModel: CacheServerDiagnosticsViewModel
    @ObservedObject var bilibiliLoginModel: BilibiliLoginViewModel
    @StateObject private var pgcBrowseModel = BilibiliPgcBrowseViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedItemID: CacheLibraryItem.ID?
    @State private var pendingDeleteItem: CacheLibraryItem?
    @State private var isMediaDirectorySettingsPresented = false
    @State private var mediaDirectorySettingsSheetEndpoint: CacheServerEndpoint?
    @State private var presentedPgcBrowseList: PgcBrowseList?
    @State private var activePgcFilterKind: BilibiliPgcIndexKind?
    @State private var isMovieFiltersPresented = false
    @State private var pgcBrowsePresentationID = UUID()
    @State private var pgcResolutionTask: Task<Void, Never>?
    @State private var pgcResolutionPresentationID: UUID?
    @State private var pgcResolutionEndpoint: CacheServerEndpoint?
    @State private var failedPgcSeason: BilibiliPgcTitle?
    @State private var pgcSeasonResolutionError: String?
    @FocusState private var focusedPgcSeasonID: UInt64?
    @State private var isAutoDiscoveryConnecting = false
    @State private var failedAutoDiscoveryServerIDs: Set<String> = []
    @State private var needsSavedPlaybackRevalidation = false
    private let autoDiscoveryRetryDelay: Duration = .seconds(30)

    private enum PgcBrowseList: String, Identifiable, Equatable {
        case animeTimetable
        case animeCatalog
        case movieIndex
        case documentaryCatalog
        case pgcSearch

        var id: String { rawValue }
    }

    var body: some View {
        NavigationSplitView {
            cacheSidebar
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 480)
        } detail: {
            detailPane
        }
        .frame(minWidth: 900, minHeight: 560)
        .task(id: cacheModel.serverAddressText) {
            await bilibiliModel.restoreSavedTask(serverAddressText: cacheModel.serverAddressText)
        }
        .onAppear(perform: selectFirstCacheItemIfNeeded)
        .onAppear {
            pgcBrowseModel.useSupportedEndpoint(cacheModel.bilibiliPgcBrowseEndpoint)
            if !isUITesting {
                discoveryModel.start()
                Task {
                    await bilibiliLoginModel.activate(serverAddressText: cacheModel.serverAddressText)
                }
            }
            diagnosticsModel.useServerAddressText(cacheModel.serverAddressText)
            Task {
                if !isUITesting, cacheModel.hasServerAddress {
                    await diagnosticsModel.refresh()
                }
                if !isUITesting {
                    await autoConnectDiscoveredServerIfNeeded()
                }
            }
        }
        .onDisappear {
            bilibiliLoginModel.deactivate()
        }
        .onChange(of: cacheModel.serverAddressText) { _, newValue in
            diagnosticsModel.useServerAddressText(newValue)
            if !isUITesting {
                Task {
                    await bilibiliLoginModel.activate(serverAddressText: newValue)
                }
            }
        }
        .onChange(of: cacheModel.bilibiliPgcBrowseEndpoint) { _, endpoint in
            closePgcBrowseList()
            pgcBrowseModel.useSupportedEndpoint(endpoint)
        }
        .onChange(of: cacheModel.items) { _, _ in
            selectFirstCacheItemIfNeeded()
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
        .sheet(
            isPresented: $isMediaDirectorySettingsPresented,
            onDismiss: refreshAfterMediaDirectorySettingsDismissal
        ) {
            if let endpoint = mediaDirectorySettingsSheetEndpoint {
                MediaDirectorySettingsSheet(endpoint: endpoint) {
                    _ = await refreshCacheAndDiagnostics()
                }
            }
        }
        .sheet(item: $presentedPgcBrowseList, onDismiss: invalidatePgcResolution) { list in
            Group {
                switch list {
                case .animeTimetable:
                    animeTimetableSheet
                case .animeCatalog:
                    pgcCatalogSheet(kind: .anime, title: "Anime Catalog")
                case .movieIndex:
                    if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                        pgcCatalogSheet(kind: .movie, title: "Movie Index")
                    } else {
                        movieIndexSheet
                    }
                case .documentaryCatalog:
                    pgcCatalogSheet(kind: .documentary, title: "Documentaries")
                case .pgcSearch:
                    BilibiliPgcSearchSheet(
                        model: pgcBrowseModel,
                        initialScope: .all,
                        canSelectTitle: bilibiliModel.canPreparePgcSeason
                            && cacheModel.bilibiliPgcBrowseEndpoint != nil,
                        isResolving: bilibiliModel.isResolving,
                        resolutionError: pgcSeasonResolutionError,
                        onSearchContextChanged: {
                            failedPgcSeason = nil
                            pgcSeasonResolutionError = nil
                        }
                    ) { title in
                        selectPgcTitle(title)
                    }
                }
            }
            .sheet(item: $activePgcFilterKind) { kind in
                BilibiliPgcFiltersSheet(
                    kind: kind,
                    title: macPgcFilterTitle(for: kind),
                    model: pgcBrowseModel
                ) { query in
                    Task { await pgcBrowseModel.applyCatalogQuery(query, for: kind) }
                }
            }
            .sheet(isPresented: $isMovieFiltersPresented) {
                BilibiliMovieFiltersSheet(model: pgcBrowseModel) { query in
                    Task { await pgcBrowseModel.applyMovieQuery(query) }
                }
            }
        }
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
            _ = await refreshCacheAndDiagnostics()
        }
    }

    private func presentPgcBrowseList(_ list: PgcBrowseList) {
        guard let endpoint = cacheModel.bilibiliPgcBrowseEndpoint else { return }
        invalidatePgcResolution()
        pgcBrowsePresentationID = UUID()
        pgcBrowseModel.useSupportedEndpoint(endpoint)
        presentedPgcBrowseList = list
    }

    private func selectPgcTitle(_ title: BilibiliPgcTitle) {
        guard let endpoint = cacheModel.bilibiliPgcBrowseEndpoint,
            presentedPgcBrowseList != nil
        else { return }
        invalidatePgcResolution()
        let presentationID = pgcBrowsePresentationID
        pgcResolutionPresentationID = presentationID
        pgcResolutionEndpoint = endpoint
        failedPgcSeason = nil
        pgcSeasonResolutionError = nil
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
            if prepared {
                closePgcBrowseList()
            } else {
                failedPgcSeason = title
                pgcSeasonResolutionError = bilibiliModel.errorMessage ?? "Could not resolve this season."
            }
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

    private var animeTimetableSheet: some View {
        NavigationStack {
            List {
                if bilibiliModel.isResolving {
                    ProgressView("Resolving selected season")
                }
                if let title = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        Button("Retry \(title.title)") { selectPgcTitle(title) }
                    }
                }
                if let errorMessage = pgcBrowseModel.animeErrorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        Button("Retry") {
                            Task { await pgcBrowseModel.loadAnimeTimetable() }
                        }
                    }
                }
                if pgcBrowseModel.isLoadingAnime && pgcBrowseModel.animeDays.isEmpty {
                    ProgressView("Loading timetable")
                } else if pgcBrowseModel.animeDays.isEmpty {
                    Text(pgcBrowseModel.animeErrorMessage == nil ? "No anime scheduled." : "No timetable available.")
                        .foregroundStyle(.secondary)
                }
                ForEach(pgcBrowseModel.animeDays, id: \.dateTimestamp) { day in
                    Section(day.isToday ? "\(day.date) (Today)" : day.date) {
                        ForEach(day.titles, id: \.seasonID) { title in
                            Button {
                                selectPgcTitle(title)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(title.title)
                                    Text(title.subtitle.isEmpty ? "Season \(title.seasonID)" : title.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .focused($focusedPgcSeasonID, equals: title.seasonID)
                            .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
                            .accessibilityIdentifier("bilibili-pgc-anime-season-\(title.seasonID)")
                        }
                    }
                }
            }
            .navigationTitle("Anime Timetable")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { closePgcBrowseList() }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .task { await pgcBrowseModel.loadAnimeTimetable() }
    }

    private var movieIndexSheet: some View {
        NavigationStack {
            List {
                if bilibiliModel.isResolving {
                    ProgressView("Resolving selected season")
                }
                if let title = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        Button("Retry \(title.title)") { selectPgcTitle(title) }
                    }
                }
                if pgcBrowseModel.isLoadingMovies && pgcBrowseModel.movieTitles.isEmpty {
                    ProgressView("Loading movies")
                }
                if let errorMessage = pgcBrowseModel.movieErrorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        if pgcBrowseModel.canRetryMovies {
                            Button("Retry") {
                                Task {
                                    if pgcBrowseModel.movieTitles.isEmpty {
                                        await pgcBrowseModel.loadMovies()
                                    } else {
                                        await pgcBrowseModel.loadMoreMovies()
                                    }
                                }
                            }
                        }
                    }
                }
                if pgcBrowseModel.movieTitles.isEmpty && !pgcBrowseModel.isLoadingMovies {
                    Text(pgcBrowseModel.movieErrorMessage == nil ? "No movies available." : "No movies loaded.")
                        .foregroundStyle(.secondary)
                }
                ForEach(pgcBrowseModel.movieTitles, id: \.seasonID) { title in
                    Button {
                        selectPgcTitle(title)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title.title)
                            if !title.subtitle.isEmpty {
                                Text(title.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .focused($focusedPgcSeasonID, equals: title.seasonID)
                    .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
                    .accessibilityIdentifier("bilibili-pgc-movie-season-\(title.seasonID)")
                    .task(id: title.seasonID) {
                        await pgcBrowseModel.loadMoreMoviesIfNeeded(appearingSeasonID: title.seasonID)
                    }
                }
                if pgcBrowseModel.isLoadingMoreMovies {
                    ProgressView("Loading more movies")
                }
                if pgcBrowseModel.canLoadMoreMovies {
                    Button("Load More Movies", systemImage: "chevron.down.circle") {
                        Task { await pgcBrowseModel.loadMoreMovies() }
                    }
                    .accessibilityIdentifier("bilibili-pgc-movie-load-more")
                }
                if pgcBrowseModel.hasReachedMoviePageLimit {
                    Text("Movie page limit reached.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Movie Index")
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        isMovieFiltersPresented = true
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease")
                    }
                    .accessibilityIdentifier("bilibili-movie-filters")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { closePgcBrowseList() }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .task { await pgcBrowseModel.loadMovies() }
    }

    private func macPgcFilterTitle(for kind: BilibiliPgcIndexKind) -> String {
        switch kind {
        case .anime: "Anime Filters"
        case .movie: "Movie Filters"
        case .documentary: "Documentary Filters"
        case .guochuang: "Guochuang Filters"
        }
    }

    private func pgcCatalogSheet(kind: BilibiliPgcIndexKind, title sheetTitle: String) -> some View {
        let state = pgcBrowseModel.catalogState(for: kind)
        return NavigationStack {
            List {
                if bilibiliModel.isResolving {
                    ProgressView("Resolving selected season")
                }
                if let failed = failedPgcSeason, let errorMessage = pgcSeasonResolutionError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        Button("Retry \(failed.title)") { selectPgcTitle(failed) }
                    }
                }
                if state.isLoading && state.titles.isEmpty {
                    ProgressView("Loading \(sheetTitle.lowercased())")
                }
                if let errorMessage = state.errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(.red)
                        if pgcBrowseModel.canRetryCatalog(for: kind) {
                            Button("Retry") {
                                Task {
                                    if !state.hasLoadedFirstPage {
                                        await pgcBrowseModel.loadCatalog(kind)
                                    } else {
                                        await pgcBrowseModel.loadMoreCatalog(kind)
                                    }
                                }
                            }
                        }
                    }
                }
                if state.hasLoadedFirstPage,
                    state.titles.isEmpty,
                    !state.isLoading,
                    !state.isLoadingMore,
                    state.errorMessage == nil
                {
                    Text(
                        pgcBrowseModel.canLoadMoreCatalog(for: kind)
                            ? "No matching titles on this page."
                            : (state.query == BilibiliPgcIndexQuery()
                                ? "No titles available." : "No titles match these filters.")
                    )
                    .foregroundStyle(.secondary)
                }
                ForEach(state.titles, id: \.seasonID) { item in
                    Button {
                        selectPgcTitle(item)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .focused($focusedPgcSeasonID, equals: item.seasonID)
                    .disabled(!bilibiliModel.canPreparePgcSeason || cacheModel.bilibiliPgcBrowseEndpoint == nil)
                    .accessibilityIdentifier("bilibili-pgc-\(kind.rawValue)-season-\(item.seasonID)")
                    .task(id: item.seasonID) {
                        await pgcBrowseModel.loadMoreCatalogIfNeeded(kind, appearingSeasonID: item.seasonID)
                    }
                }
                if state.isLoadingMore {
                    ProgressView("Loading more")
                }
                if pgcBrowseModel.canLoadMoreCatalog(for: kind) {
                    Button("Load More", systemImage: "chevron.down.circle") {
                        Task { await pgcBrowseModel.loadMoreCatalog(kind) }
                    }
                    .accessibilityIdentifier("bilibili-pgc-\(kind.rawValue)-load-more")
                }
                if pgcBrowseModel.hasReachedCatalogPageLimit(for: kind) {
                    Text("Page limit reached.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle(sheetTitle)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        activePgcFilterKind = kind
                    } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease")
                    }
                    .accessibilityIdentifier("bilibili-\(kind.rawValue)-filters")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { closePgcBrowseList() }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .task { await pgcBrowseModel.loadCatalog(kind) }
    }

    private var selectedItem: CacheLibraryItem? {
        if let selectedItemID,
            let item = cacheModel.items.first(where: { $0.id == selectedItemID })
        {
            return item
        }

        return cacheModel.items.first
    }

    private var isUITesting: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("--ui-testing")
        #else
            false
        #endif
    }

    private var cacheSidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                TextField(
                    "mac-mini.local:50051 or https://cache.example.com",
                    text: $cacheModel.serverAddressText
                )
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("cache-server-address")
                .onSubmit {
                    Task {
                        await refreshCacheAndDiagnostics()
                    }
                }

                Button {
                    Task {
                        await refreshCacheAndDiagnostics()
                    }
                } label: {
                    Label(cacheModel.isLoading ? "Loading" : "Refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("cache-server-refresh")
                .disabled(!cacheModel.canRefresh)

                if let endpoint = cacheModel.mediaDirectorySettingsEndpoint {
                    Button {
                        mediaDirectorySettingsSheetEndpoint = endpoint
                        isMediaDirectorySettingsPresented = true
                    } label: {
                        Label("Folders", systemImage: "folder")
                    }
                    .help("Media directory settings")
                    .accessibilityIdentifier("media-directory-settings")
                }
            }

            if cacheModel.bilibiliPgcBrowseEndpoint != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button {
                            presentPgcBrowseList(.animeTimetable)
                        } label: {
                            Label("Timetable", systemImage: "calendar")
                        }
                        .accessibilityIdentifier("bilibili-pgc-anime-open")

                        if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                            Button {
                                presentPgcBrowseList(.animeCatalog)
                            } label: {
                                Label("Anime", systemImage: "sparkles.tv")
                            }
                            .accessibilityIdentifier("bilibili-pgc-anime-catalog-open")
                        }

                        Button {
                            presentPgcBrowseList(.movieIndex)
                        } label: {
                            Label("Movies", systemImage: "film.stack")
                        }
                        .accessibilityIdentifier("bilibili-pgc-movie-open")
                    }

                    if cacheModel.bilibiliPgcCatalogEndpoint != nil || cacheModel.bilibiliPgcSearchEndpoint != nil {
                        HStack(spacing: 8) {
                            if cacheModel.bilibiliPgcCatalogEndpoint != nil {
                                Button {
                                    presentPgcBrowseList(.documentaryCatalog)
                                } label: {
                                    Label("Documentaries", systemImage: "globe.asia.australia")
                                }
                                .accessibilityIdentifier("bilibili-pgc-documentary-open")
                            }

                            if cacheModel.bilibiliPgcSearchEndpoint != nil {
                                Button {
                                    presentPgcBrowseList(.pgcSearch)
                                } label: {
                                    Label("Search PGC", systemImage: "magnifyingglass")
                                }
                                .accessibilityIdentifier("bilibili-pgc-search-open")
                            }
                        }
                    }
                }
            }

            Text(cacheModel.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .accessibilityIdentifier("cache-library-status")

            discoveryControls

            HStack(spacing: 8) {
                TextField("Search cached videos", text: $cacheModel.searchText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task {
                            await refreshCacheAndDiagnostics()
                        }
                    }

                Button {
                    Task {
                        await refreshCacheAndDiagnostics()
                    }
                } label: {
                    Label(cacheModel.hasPendingSearch ? "Search" : "Reload", systemImage: "magnifyingglass")
                }
                .disabled(!cacheModel.canRefresh)
            }

            if let errorMessage = cacheModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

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

            if cacheModel.items.isEmpty {
                VStack(spacing: 8) {
                    ContentUnavailableView("No Cached Videos", systemImage: "externaldrive")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    cacheLoadMoreButton
                }
            } else {
                VStack(spacing: 8) {
                    List(selection: $selectedItemID) {
                        ForEach(cacheModel.items) { item in
                            CacheLibraryRow(item: item)
                                .tag(item.id)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(item.displayTitle)
                                .accessibilityIdentifier("cache-library-item")
                        }
                    }
                    .accessibilityIdentifier("cache-library-list")
                    .frame(minHeight: 120, maxHeight: .infinity)

                    cacheLoadMoreButton
                }
            }
        }
        .padding(16)
        .navigationTitle(cacheModel.serverName)
    }

    private var discoveryControls: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(discoveryModel.discoveredServers) { server in
                    Button {
                        Task {
                            await selectDiscoveredServer(server)
                        }
                    } label: {
                        Text(server.displayName)
                    }
                }
            } label: {
                Label("LAN Servers", systemImage: "network")
            }
            .disabled(discoveryModel.discoveredServers.isEmpty || cacheModel.isLoading)

            Text(discoveryModel.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
            .accessibilityIdentifier("cache-library-load-more")
            .disabled(!cacheModel.canLoadMore)
        }
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("macOS Net Player")
                    .font(.title2.weight(.semibold))

                if cacheModel.isLoading {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Text("\(model.statusMessage) \(cacheModel.statusMessage) \(bilibiliModel.statusMessage)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("app-status")
            }

            MacOSNativeControlScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    manualStreamControls
                    selectedCacheItemControls
                    operatorDiagnostics
                    bilibiliLoginControls
                    bilibiliControls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("player-control-scroll")
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            playbackArea
                .frame(minHeight: 270, maxHeight: 400)
        }
        .padding(16)
    }

    private var bilibiliLoginControls: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(bilibiliLoginModel.statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)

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

                    if let link = bilibiliLoginModel.verificationLink,
                        let url = URL(string: link)
                    {
                        HStack(spacing: 10) {
                            Link(destination: url) {
                                Label("Open Login Page", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.bordered)

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(link, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .help("Copy validated login link")
                            .accessibilityLabel("Copy validated login link")
                        }
                    }
                }

                Spacer(minLength: 8)

                if let payload = bilibiliLoginModel.verificationQRPayload {
                    BilibiliLoginQRCode(payload: payload)
                        .frame(width: 240, height: 240)
                        .accessibilityLabel("Bilibili Web login QR code")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Label("Bilibili Login", systemImage: "qrcode")
        }
    }

    private var manualStreamControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                TextField("http://192.168.1.10:38686/video.mp4", text: $model.streamURLText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(loadManualStream)

                if let validationMessage = model.validationMessage {
                    Text(validationMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 10) {
                    Button(action: loadManualStream) {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)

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
            .padding(.top, 4)
        } label: {
            Label("Stream URL", systemImage: "link")
        }
    }

    private var operatorDiagnostics: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(diagnosticsModel.statusMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        if let errorMessage = diagnosticsModel.errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                    }

                    Spacer()

                    if diagnosticsModel.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button {
                        Task {
                            await diagnosticsModel.refresh(serverAddressText: cacheModel.serverAddressText)
                        }
                    } label: {
                        Label("Refresh Diagnostics", systemImage: "stethoscope")
                    }
                    .disabled(!diagnosticsModel.canRefresh)
                }

                if diagnosticsModel.rows.isEmpty {
                    ContentUnavailableView("No Diagnostics Loaded", systemImage: "stethoscope")
                        .frame(maxWidth: .infinity, minHeight: 96)
                } else {
                    LazyVGrid(
                        columns: [
                            GridItem(.adaptive(minimum: 240), alignment: .top)
                        ],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        ForEach(diagnosticsModel.rows) { row in
                            CacheServerDiagnosticTile(row: row)
                        }
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            Label("Cache Server Diagnostics", systemImage: "wrench.and.screwdriver")
        }
    }

    private var bilibiliControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                TextField("BV1xx411c7mD or Bilibili URL", text: $bilibiliModel.sourceText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("bilibili-source")
                    .onSubmit {
                        Task {
                            await bilibiliModel.submit(serverAddressText: cacheModel.serverAddressText)
                        }
                    }

                Picker("Mode", selection: $bilibiliModel.submissionMode) {
                    ForEach(BilibiliTaskSubmissionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("bilibili-mode")

                HStack(spacing: 10) {
                    TextField("Quality", text: $bilibiliModel.qualityPreference)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)

                    if bilibiliModel.submissionMode == .playback {
                        TextField("Codec", text: $bilibiliModel.encodingPreference)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                    }

                    TextField("Audio", text: $bilibiliModel.audioLanguagePreference)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)

                    Spacer()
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
                        .lineLimit(3)
                        .accessibilityIdentifier("bilibili-error")
                }

                if let notice = bilibiliModel.fetchNotice {
                    BilibiliFetchNoticeRow(notice: notice)
                }

                bilibiliResumptionControls

                if shouldShowStandaloneBilibiliNoticeAction {
                    bilibiliReResolveButton
                }

                if bilibiliModel.isWaitingForCandidateSelection {
                    Picker("Selection Mode", selection: $bilibiliModel.candidateSelectionMode) {
                        ForEach(bilibiliModel.availableCandidateSelectionModes) { mode in
                            Text(
                                mode == .all && bilibiliModel.isResolvedCandidateWindowTruncated
                                    ? "Window"
                                    : mode.title
                            ).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if bilibiliModel.candidateSelectionMode == .range {
                        HStack(spacing: 10) {
                            Picker("From", selection: $bilibiliModel.rangeStartCandidateID) {
                                ForEach(bilibiliModel.resolvedCandidates) { candidate in
                                    Text(candidate.title).tag(Optional(candidate.selectionID))
                                }
                            }
                            .frame(width: 180)

                            Picker("To", selection: $bilibiliModel.rangeEndCandidateID) {
                                ForEach(bilibiliModel.resolvedCandidates) { candidate in
                                    Text(candidate.title).tag(Optional(candidate.selectionID))
                                }
                            }
                            .frame(width: 180)
                        }
                    }

                    if let selectionSummary = bilibiliModel.candidateSelectionSummary {
                        Text(selectionSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Text(candidatePageSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    HStack(spacing: 10) {
                        bilibiliReResolveButton

                        Button {
                            bilibiliModel.clearResolvedCandidateSelection()
                        } label: {
                            Label("Clear Selection", systemImage: "xmark.circle")
                        }
                        .disabled(!bilibiliModel.canClearCandidateSelection)
                    }

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(bilibiliModel.resolvedCandidates) { candidate in
                                Button {
                                    bilibiliModel.chooseCandidate(candidate)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(
                                            systemName: bilibiliModel.isCandidateSelected(candidate)
                                                ? "checkmark.circle.fill"
                                                : "circle"
                                        )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(candidate.title)
                                                .lineLimit(1)
                                            if !candidate.subtitle.isEmpty {
                                                Text(candidate.subtitle)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                    }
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
                        }
                    }
                    .frame(height: 220)

                    if bilibiliModel.hasMoreResolvedCandidates {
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
                                        ? "Retry Loading Candidates"
                                        : "Load More Candidates"),
                                systemImage: "arrow.down.circle"
                            )
                        }
                        .disabled(bilibiliModel.isLoadingMoreCandidates)
                    }
                }

                if bilibiliModel.currentTask != nil || bilibiliModel.isSubmitting || bilibiliModel.isResolving {
                    VStack(alignment: .leading, spacing: 6) {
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
                            .accessibilityIdentifier("bilibili.watch.retry")
                            .help("Reconnect to the existing task without submitting it again")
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
                        bilibiliTaskResults
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Task {
                            await bilibiliModel.submit(serverAddressText: cacheModel.serverAddressText)
                        }
                    } label: {
                        Label(bilibiliModel.submitButtonTitle, systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!bilibiliModel.canSubmit)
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
            }
            .padding(.top, 4)
        } label: {
            Label("Bilibili", systemImage: "play.tv")
        }
    }

    private var bilibiliDownloadOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Toggle("Subtitles", isOn: $bilibiliModel.downloadSubtitles)
                Toggle("Danmaku", isOn: $bilibiliModel.downloadDanmaku)
                Toggle("Cover", isOn: $bilibiliModel.downloadCover)
            }

            HStack(spacing: 12) {
                Picker("Subtitle AI", selection: $bilibiliModel.subtitleAIPolicy) {
                    ForEach(bilibiliModel.availableSubtitleAIPolicies, id: \.self) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .frame(width: 180)
                .disabled(!bilibiliModel.downloadSubtitles)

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

                Spacer()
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

                HStack(spacing: 10) {
                    if bilibiliModel.canContinueSavedPlayback {
                        Button {
                            Task {
                                await continueSavedPlayback()
                            }
                        } label: {
                            Label("Continue", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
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
                        .disabled(bilibiliModel.isRestoringTask || !cacheModel.hasServerAddress)
                        .accessibilityIdentifier("bilibili-resumption-retry")

                        Button {
                            bilibiliModel.forgetSavedTask()
                        } label: {
                            Label("Forget", systemImage: "trash")
                        }
                        .accessibilityIdentifier("bilibili-resumption-forget")
                    }
                }
            }
        }
    }

    private var bilibiliPlaybackPolicyControls: some View {
        HStack(spacing: 12) {
            Picker("Transcode", selection: $bilibiliModel.playbackTranscodingPreference) {
                ForEach(bilibiliModel.availableTranscodingPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 150)

            Picker("Variant", selection: $bilibiliModel.playbackCompatibleVariantPreference) {
                ForEach(bilibiliModel.availableCompatibleVariantPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 150)

            Picker("Weak Network", selection: $bilibiliModel.playbackWeakNetworkPreference) {
                ForEach(bilibiliModel.availableWeakNetworkPreferences, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 190)

            Spacer()
        }
    }

    private var shouldShowStandaloneBilibiliNoticeAction: Bool {
        bilibiliModel.fetchNotice?.actionTitle == "Re-resolve"
            && bilibiliModel.canReResolve
            && !bilibiliModel.isWaitingForCandidateSelection
    }

    private var candidatePageSummary: String {
        let count = bilibiliModel.resolvedCandidates.count
        let noun = count == 1 ? "candidate" : "candidates"
        if bilibiliModel.hasMoreResolvedCandidates {
            return "\(count) \(noun) loaded | more items available"
        }
        return bilibiliModel.isResolvedCandidateWindowTruncated
            ? "\(count) \(noun) loaded | limited list ended"
            : "\(count) \(noun) loaded | full list loaded"
    }

    private var bilibiliReResolveButton: some View {
        Button {
            Task {
                await bilibiliModel.reResolve(serverAddressText: cacheModel.serverAddressText)
            }
        } label: {
            Label("Re-resolve", systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(!bilibiliModel.canReResolve)
    }

    private var selectedCacheItemControls: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 16) {
                if let selectedItem {
                    CacheLibraryMetadata(item: selectedItem)

                    Spacer(minLength: 16)

                    Button {
                        Task {
                            await playCachedItem(selectedItem)
                        }
                    } label: {
                        Label("Play Cached", systemImage: "play.rectangle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cache-library-play-cached")
                    .disabled(
                        cacheModel.isLoading
                            || cacheModel.deletingItemIDs.contains(selectedItem.id)
                            || !selectedItem.hasPlayableVariant
                    )

                    Button {
                        pendingDeleteItem = selectedItem
                    } label: {
                        Label(
                            cacheModel.deletingItemIDs.contains(selectedItem.id) ? "Deleting" : "Delete",
                            systemImage: "trash"
                        )
                    }
                    .disabled(!cacheModel.canDelete(selectedItem))
                } else {
                    Text("No cached video selected")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Label("Cached Video", systemImage: "externaldrive.fill")
        }
    }

    @ViewBuilder
    private var bilibiliTaskResults: some View {
        if bilibiliModel.taskResultSummary != nil
            || !bilibiliModel.taskResults.isEmpty
            || bilibiliModel.taskResultsErrorMessage != nil
        {
            if let summary = bilibiliModel.taskResultSummary {
                Text(taskResultPageSummary(totalCount: summary.totalCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !bilibiliModel.taskResults.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(bilibiliModel.taskResults) { result in
                            HStack(alignment: .center, spacing: 10) {
                                BilibiliTaskResultRow(
                                    result: result,
                                    resourceURL: { artifact in bilibiliModel.artifactURL(for: artifact) },
                                    isLibraryItemAvailable: { libraryItemID in
                                        cacheModel.items.contains { $0.id == libraryItemID }
                                    },
                                    openLibraryItem: openBilibiliArtifactInLibrary
                                )

                                Button {
                                    Task {
                                        await playBilibiliTaskResult(result)
                                    }
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                }
                                .disabled(!bilibiliModel.canPlay(result: result))
                                .accessibilityIdentifier("bilibili-result-play-\(result.id)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            if let errorMessage = bilibiliModel.taskResultsErrorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            if bilibiliModel.taskResultsErrorMessage != nil && !bilibiliModel.hasMoreTaskResults {
                Button {
                    Task {
                        await bilibiliModel.retryTaskResults(serverAddressText: cacheModel.serverAddressText)
                    }
                } label: {
                    Label("Retry Results", systemImage: "arrow.clockwise")
                }
                .disabled(bilibiliModel.isLoadingMoreTaskResults)
            }

            if bilibiliModel.hasMoreTaskResults {
                Button {
                    Task {
                        await bilibiliModel.loadMoreTaskResults(
                            serverAddressText: cacheModel.serverAddressText
                        )
                    }
                } label: {
                    Label(
                        bilibiliModel.isLoadingMoreTaskResults ? "Loading Results" : "Load More Results",
                        systemImage: "arrow.down.circle"
                    )
                }
                .disabled(bilibiliModel.isLoadingMoreTaskResults)
            }
        }
    }

    private func taskResultPageSummary(totalCount: Int) -> String {
        let count = bilibiliModel.taskResults.count
        let noun = totalCount == 1 ? "result" : "results"
        return "Showing \(count) of \(totalCount) \(noun)"
    }

    private func openBilibiliArtifactInLibrary(_ libraryItemID: String) {
        guard let item = cacheModel.items.first(where: { $0.id == libraryItemID }) else {
            return
        }
        selectedItemID = item.id
        Task {
            await playCachedItem(item)
        }
    }

    private var playbackArea: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                        if model.playbackState == .buffering {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Playback position pending")
                    .accessibilityIdentifier("player-resume-pending")
                } else {
                    MacOSNativePlayerView(player: player)
                }
            } else {
                ContentUnavailableView("No Stream Loaded", systemImage: "play.rectangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("player-empty-state")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var playbackControls: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    playbackTransportControls
                    playbackSpeedPicker
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        playbackTransportControls
                    }
                    playbackSpeedPicker
                }
            }
        }
    }

    @ViewBuilder
    private var playbackTransportControls: some View {
        Button {
            model.togglePlayback()
        } label: {
            let isPaused = !model.playbackState.canPause
            Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
        }
        .accessibilityIdentifier("playback-toggle")
        .disabled(model.player == nil)

        Button {
            model.skipBackward()
        } label: {
            Label("10s", systemImage: "gobackward.10")
        }
        .accessibilityIdentifier("playback-skip-backward")
        .disabled(!model.canUsePlaybackControls)

        Button {
            model.skipForward()
        } label: {
            Label("10s", systemImage: "goforward.10")
        }
        .accessibilityIdentifier("playback-skip-forward")
        .disabled(!model.canUsePlaybackControls)
    }

    private var playbackSpeedPicker: some View {
        Picker("Speed", selection: playbackSpeedBinding) {
            ForEach(PlayerPlaybackSpeed.allCases) { speed in
                Text(speed.displayTitle).tag(speed)
            }
        }
        .pickerStyle(.segmented)
        .frame(width: 280)
        .accessibilityIdentifier("playback-speed")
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
        let result = await cacheModel.refresh()
        if result != .superseded {
            await diagnosticsModel.refresh(serverAddressText: cacheModel.serverAddressText)
        }
        return result
    }

    @discardableResult
    private func refreshCacheAndDiagnostics() async -> CacheLibraryRefreshResult {
        let result = await cacheModel.refresh()
        if result != .superseded {
            await diagnosticsModel.refresh(serverAddressText: cacheModel.serverAddressText)
        }
        return result
    }

    private func autoConnectDiscoveredServerIfNeeded() async {
        guard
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

    private func selectFirstCacheItemIfNeeded() {
        guard !cacheModel.items.isEmpty else {
            selectedItemID = nil
            return
        }

        if let selectedItemID,
            cacheModel.items.contains(where: { $0.id == selectedItemID })
        {
            return
        }

        selectedItemID = cacheModel.items.first?.id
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
        if cacheModel.hasServerAddress {
            await diagnosticsModel.refresh(serverAddressText: cacheModel.serverAddressText)
        }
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

            VStack(alignment: .leading, spacing: 5) {
                Text(item.displayTitle)
                    .font(.headline)
                    .lineLimit(2)

                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    if let primaryVariant = item.primaryVariant {
                        Text(primaryVariant.displayLabel)
                    }
                    Text(item.availabilityLabel)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct CacheLibraryMetadata: View {
    let item: CacheLibraryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.displayTitle)
                .font(.headline)
                .lineLimit(2)

            if !item.subtitle.isEmpty {
                Text(item.subtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 12) {
                Label(item.availabilityLabel, systemImage: item.availabilitySystemImage)

                if let primaryVariant = item.primaryVariant {
                    Text(primaryVariant.displayLabel)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct BilibiliTaskResultRow: View {
    let result: BilibiliTaskResultPresentation
    let resourceURL: (BilibiliTaskArtifactPresentation) -> URL?
    let isLibraryItemAvailable: (String) -> Bool
    let openLibraryItem: (String) -> Void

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

                ForEach(result.artifacts) { artifact in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artifact.title.isEmpty ? artifact.kind : artifact.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(artifactDetails(artifact))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !artifact.message.isEmpty {
                                Text(artifact.message)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 4)
                        if let url = resourceURL(artifact) {
                            Link(destination: url) {
                                Label("Open", systemImage: "arrow.up.right.square")
                            }
                            .font(.caption)
                        }
                        if artifact.canOpenInLibrary {
                            Button {
                                openLibraryItem(artifact.libraryItemID)
                            } label: {
                                Label("Play Cached", systemImage: "play.rectangle")
                            }
                            .font(.caption)
                            .disabled(!isLibraryItemAvailable(artifact.libraryItemID))
                        }
                    }
                    .padding(.leading, 24)
                }
            }
        } icon: {
            Image(systemName: result.statusSystemImage)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func artifactDetails(_ artifact: BilibiliTaskArtifactPresentation) -> String {
        [artifact.state, artifact.format, artifact.languageTag]
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
    }
}

struct MacOSNativePlayerView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.player = player
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        if playerView.player !== player {
            playerView.player = player
        }
    }

    static func dismantleNSView(_ playerView: AVPlayerView, coordinator: ()) {
        playerView.player = nil
    }
}

struct MacOSNativeControlScrollView<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let hostingView = NSHostingView(rootView: content)
        hostingView.sizingOptions = [.intrinsicContentSize]
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = hostingView
        hostingView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor).isActive = true
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let hostingView = scrollView.documentView as? NSHostingView<Content> else {
            return
        }

        let previousOrigin = scrollView.contentView.bounds.origin
        hostingView.rootView = content
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        scrollView.layoutSubtreeIfNeeded()

        let maximumY = max(0, hostingView.frame.height - scrollView.contentView.bounds.height)
        let retainedOrigin = NSPoint(x: 0, y: min(max(0, previousOrigin.y), maximumY))
        scrollView.contentView.scroll(to: retainedOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

private struct BilibiliFetchNoticeRow: View {
    let notice: BilibiliFetchNotice

    private var color: Color {
        switch notice.tone {
        case .info:
            return .secondary
        case .warning:
            return .orange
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
                    .font(.caption)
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
            return .blue
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(badge.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                if let detail = badge.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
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

private struct CacheServerDiagnosticTile: View {
    let row: CacheServerDiagnosticRow

    private var color: Color {
        switch row.severity {
        case .ready:
            return .green
        case .info:
            return .blue
        case .warning:
            return .orange
        case .error:
            return .red
        case .unknown:
            return .secondary
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(row.value)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                if let detail = row.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        } icon: {
            Image(systemName: row.systemImage)
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct CacheRootRow: View {
    let root: CacheRoot

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(root.displayLabel)
                    .font(.caption.weight(.semibold))
                Text(root.capacityLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: root.writable ? "externaldrive.fill" : "lock.fill")
        }
        .foregroundStyle(.secondary)
    }
}
