import SwiftUI
import TVOSNetPlayerCacheClient

public struct BilibiliMovieFiltersSheet: View {
    @ObservedObject private var model: BilibiliPgcBrowseViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query: BilibiliMovieQuery
    private let onApply: (BilibiliMovieQuery) -> Void

    public init(model: BilibiliPgcBrowseViewModel, onApply: @escaping (BilibiliMovieQuery) -> Void) {
        self.model = model
        self.onApply = onApply
        _query = State(initialValue: model.movieQuery)
    }

    public var body: some View {
        NavigationStack {
            List {
                if let filters = model.movieFilters {
                    Section {
                        filterRow("Region", options: filters.areas, selection: $query.area)
                        filterRow("Genre", options: filters.genres, selection: $query.genre)
                        filterRow("Release Year", options: filters.releaseDates, selection: $query.releaseDate)
                        choiceRow("Sort By", options: BilibiliMovieQuery.Order.allCases, selection: $query.order) {
                            switch $0 {
                            case .popular: "Popularity"
                            case .recentlyUpdated: "Recently Updated"
                            case .score: "Highest Rated"
                            case .releaseDate: "Newest Releases"
                            }
                        }
                    }
                    Section {
                        Button("Apply Filters") {
                            onApply(query)
                            dismiss()
                        }
                        .accessibilityIdentifier("bilibili-movie-filters-apply")
                        Button("Reset Filters") { query = BilibiliMovieQuery() }
                            .disabled(query == BilibiliMovieQuery())
                    }
                } else if let message = model.movieFilterErrorMessage {
                    Text(message).foregroundStyle(.secondary)
                    Button("Retry") { Task { await model.loadMovieFilters() } }
                } else {
                    ProgressView("Loading filters")
                }
            }
            .navigationTitle("Movie Filters")
        }
        .task { await model.loadMovieFilters() }
    }

    @ViewBuilder
    private func filterRow(
        _ title: String,
        options: [BilibiliMovieFilters.Option],
        selection: Binding<String>
    ) -> some View {
        if !options.isEmpty {
            choiceRow(title, options: [""] + options.map(\.value), selection: selection) { value in
                options.first(where: { $0.value == value })?.label ?? "All"
            }
        }
    }

    private func choiceRow<Value: Hashable>(
        _ title: String,
        options: [Value],
        selection: Binding<Value>,
        label: @escaping (Value) -> String
    ) -> some View {
        NavigationLink {
            FilterChoices(title: title, options: options, selection: selection, label: label)
        } label: {
            LabeledContent(title, value: label(selection.wrappedValue))
        }
    }
}

private struct FilterChoices<Value: Hashable>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let options: [Value]
    @Binding var selection: Value
    let label: (Value) -> String

    var body: some View {
        List(options, id: \.self) { option in
            Button {
                selection = option
                dismiss()
            } label: {
                Group {
                    if option == selection {
                        Label(label(option), systemImage: "checkmark")
                    } else {
                        Text(label(option))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(macOS)
                .buttonStyle(.plain)
            #endif
        }
        .navigationTitle(title)
    }
}
