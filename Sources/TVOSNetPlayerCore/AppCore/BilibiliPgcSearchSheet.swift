import SwiftUI
import TVOSNetPlayerCacheClient

public struct BilibiliPgcSearchSheet: View {
    @ObservedObject private var model: BilibiliPgcBrowseViewModel
    @Environment(\.dismiss) private var dismiss
    private let initialScope: BilibiliPgcSearchScope
    private let canSelectTitle: Bool
    private let isResolving: Bool
    private let resolutionError: String?
    private let onSearchContextChanged: (() -> Void)?
    private let onSelectTitle: (BilibiliPgcTitle) -> Void

    public init(
        model: BilibiliPgcBrowseViewModel,
        initialScope: BilibiliPgcSearchScope = .all,
        canSelectTitle: Bool = true,
        isResolving: Bool = false,
        resolutionError: String? = nil,
        onSearchContextChanged: (() -> Void)? = nil,
        onSelectTitle: @escaping (BilibiliPgcTitle) -> Void
    ) {
        self.model = model
        self.initialScope = initialScope
        self.canSelectTitle = canSelectTitle
        self.isResolving = isResolving
        self.resolutionError = resolutionError
        self.onSearchContextChanged = onSearchContextChanged
        self.onSelectTitle = onSelectTitle
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Search Bilibili PGC") {
                    HStack(spacing: 12) {
                        TextField("Search anime, movies, or documentaries", text: $model.searchKeyword)
                            .submitLabel(.search)
                            .accessibilityIdentifier("bilibili-pgc-search-field")
                            .onSubmit {
                                onSearchContextChanged?()
                                Task { await model.submitSearch() }
                            }
                        Button {
                            onSearchContextChanged?()
                            Task { await model.submitSearch() }
                        } label: {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        .accessibilityIdentifier("bilibili-pgc-search-submit")
                        .disabled(
                            model.isSearching
                                || model.searchKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }

                    Picker("Scope", selection: $model.searchScope) {
                        ForEach(BilibiliPgcSearchScope.allCases) { scope in
                            Text(scope.title).tag(scope)
                        }
                    }
                    #if os(macOS)
                        .pickerStyle(.segmented)
                    #endif
                    .accessibilityIdentifier("bilibili-pgc-search-scope")
                }

                if isResolving {
                    Section { ProgressView("Resolving selected PGC item") }
                }

                if let resolutionError {
                    Section {
                        Text(resolutionError)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                if model.isSearching && model.searchTitles.isEmpty {
                    Section { ProgressView("Searching Bilibili PGC") }
                }

                if let errorMessage = model.searchErrorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                        if model.canRetrySearch {
                            Button {
                                Task {
                                    if model.searchTitles.isEmpty {
                                        await model.submitSearch()
                                    } else {
                                        await model.loadMoreSearchResults()
                                    }
                                }
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                            }
                        }
                    }
                }

                if model.hasSubmittedSearch,
                    model.searchTitles.isEmpty,
                    !model.isSearching,
                    model.searchErrorMessage == nil
                {
                    Section {
                        Text("No matching PGC titles found.")
                            .foregroundStyle(.secondary)
                    }
                }

                if !model.searchTitles.isEmpty {
                    Section("Results (\(model.searchTotal))") {
                        ForEach(model.searchTitles, id: \.seasonID) { title in
                            Button {
                                onSelectTitle(title)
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
                            .disabled(!canSelectTitle)
                            .accessibilityIdentifier("bilibili-pgc-search-season-\(title.seasonID)")
                            .task(id: title.seasonID) {
                                await model.loadMoreSearchResultsIfNeeded(appearingSeasonID: title.seasonID)
                            }
                        }
                    }
                }

                if model.isLoadingMoreSearch {
                    Section { ProgressView("Loading more results") }
                }

                if model.canLoadMoreSearchResults {
                    Section {
                        Button {
                            Task { await model.loadMoreSearchResults() }
                        } label: {
                            Label("Load More Results", systemImage: "chevron.down.circle")
                        }
                        .accessibilityIdentifier("bilibili-pgc-search-load-more")
                    }
                }
            }
            .navigationTitle("PGC Search")
            #if os(macOS)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            #endif
        }
        #if os(macOS)
            .frame(minWidth: 560, minHeight: 460)
        #endif
        .onChange(of: model.searchScope) { _, _ in
            onSearchContextChanged?()
        }
        .onAppear {
            if !model.hasSubmittedSearch && model.searchKeyword.isEmpty {
                model.searchScope = initialScope
            }
        }
    }
}
