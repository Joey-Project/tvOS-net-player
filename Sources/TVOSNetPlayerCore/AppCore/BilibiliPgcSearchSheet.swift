import SwiftUI
import TVOSNetPlayerCacheClient
#if os(tvOS)
    import UIKit
#endif

public struct BilibiliPgcSearchSheet: View {
    @ObservedObject private var model: BilibiliPgcBrowseViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var searchDraft = ""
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
                    #if os(tvOS)
                        tvOSSearchControls
                    #else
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
                    #endif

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
            #if os(tvOS)
                .navigationDestination(isPresented: $isEditingSearch) {
                    BilibiliPgcSearchEditor(
                        keyword: $searchDraft,
                        onSubmitEditedSearch: submitEditedSearchIfChanged,
                        onSearch: submitCurrentSearch,
                        onCancel: cancelSearchEditing
                    )
                }
            #endif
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
            searchDraft = model.searchKeyword
            if !model.hasSubmittedSearch && model.searchKeyword.isEmpty {
                model.searchScope = initialScope
            }
        }
    }

    #if os(tvOS)
        @State private var isEditingSearch = false

        private var tvOSSearchControls: some View {
            HStack(spacing: 12) {
                Button {
                    searchDraft = model.searchKeyword
                    isEditingSearch = true
                } label: {
                    Label(
                        model.searchKeyword.isEmpty ? "Edit Search" : "Edit Search: \(model.searchKeyword)",
                        systemImage: "magnifyingglass"
                    )
                }
                .accessibilityIdentifier("bilibili-pgc-search-edit")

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
        }

        private func submitCurrentSearch() {
            let keyword = searchDraft
            guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            onSearchContextChanged?()
            isEditingSearch = false
            Task { await model.submitSearch(keyword: keyword) }
        }

        private func cancelSearchEditing() {
            searchDraft = model.searchKeyword
            isEditingSearch = false
        }

        private func submitEditedSearchIfChanged() {
            let editedKeyword = searchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard editedKeyword != model.activeSearchKeyword || model.searchScope != model.activeSearchScope else {
                isEditingSearch = false
                return
            }
            submitCurrentSearch()
        }
    #endif
}

#if os(tvOS)
    private struct BilibiliPgcSearchEditor: View {
        @Binding var keyword: String
        let onSubmitEditedSearch: () -> Void
        let onSearch: () -> Void
        let onCancel: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 24) {
                NativeTVOSSearchField(text: $keyword, onSubmit: onSubmitEditedSearch)
                    .frame(height: 80)
                    .accessibilityIdentifier("bilibili-pgc-search-field")

                HStack(spacing: 20) {
                    Button("Cancel", action: onCancel)
                        .accessibilityIdentifier("bilibili-pgc-search-cancel")

                    Button("Search", action: onSearch)
                        .accessibilityIdentifier("bilibili-pgc-search-submit")
                        .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(48)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle("Edit Search")
        }
    }

    private struct NativeTVOSSearchField: UIViewRepresentable {
        @Binding var text: String
        let onSubmit: () -> Void

        func makeCoordinator() -> Coordinator {
            Coordinator(text: $text, onSubmit: onSubmit)
        }

        func makeUIView(context: Context) -> UITextField {
            let textField = SearchTextField()
            textField.delegate = context.coordinator
            textField.placeholder = "Search anime, movies, or documentaries"
            textField.text = text
            textField.returnKeyType = .search
            textField.accessibilityIdentifier = "bilibili-pgc-search-field"
            return textField
        }

        func updateUIView(_ textField: UITextField, context: Context) {
            context.coordinator.text = $text
            context.coordinator.onSubmit = onSubmit
            if textField.text != text {
                textField.text = text
            }
        }

        private final class SearchTextField: UITextField {
            private var requestedKeyboard = false

            override func didMoveToWindow() {
                super.didMoveToWindow()
                guard window != nil, !requestedKeyboard else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil, !self.requestedKeyboard else { return }
                    self.requestedKeyboard = self.becomeFirstResponder()
                }
            }
        }

        final class Coordinator: NSObject, UITextFieldDelegate {
            var text: Binding<String>
            var onSubmit: () -> Void

            init(text: Binding<String>, onSubmit: @escaping () -> Void) {
                self.text = text
                self.onSubmit = onSubmit
            }

            func textFieldDidChangeSelection(_ textField: UITextField) {
                text.wrappedValue = textField.text ?? ""
            }

            func textFieldShouldReturn(_ textField: UITextField) -> Bool {
                text.wrappedValue = textField.text ?? ""
                onSubmit()
                return true
            }
        }
    }
#endif
