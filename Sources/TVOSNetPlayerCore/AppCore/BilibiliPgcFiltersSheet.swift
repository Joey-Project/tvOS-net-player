import SwiftUI
import TVOSNetPlayerCacheClient

public struct BilibiliPgcFiltersSheet: View {
    @ObservedObject private var model: BilibiliPgcBrowseViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query: BilibiliPgcIndexQuery
    private let kind: BilibiliPgcIndexKind
    private let navigationTitle: String
    private let onApply: (BilibiliPgcIndexQuery) -> Void

    public init(
        kind: BilibiliPgcIndexKind,
        title: String,
        model: BilibiliPgcBrowseViewModel,
        onApply: @escaping (BilibiliPgcIndexQuery) -> Void
    ) {
        self.kind = kind
        self.navigationTitle = title
        self.model = model
        self.onApply = onApply
        _query = State(initialValue: model.catalogState(for: kind).query)
    }

    private var state: BilibiliPgcCatalogState {
        model.catalogState(for: kind)
    }

    public var body: some View {
        NavigationStack {
            List {
                if let filters = state.filters {
                    Section {
                        ForEach(filters.groups) { group in
                            filterRow(group)
                        }
                        if !filters.orders.isEmpty {
                            choiceRow(
                                "Sort By",
                                options: filters.orders.map(\.order),
                                selection: $query.order
                            ) { order in
                                filters.orders.first(where: { $0.order == order })?.label ?? order.fallbackLabel
                            }
                        }
                    }
                    Section {
                        Button("Apply Filters") {
                            onApply(query)
                            dismiss()
                        }
                        .accessibilityIdentifier("bilibili-pgc-filters-apply-\(kind.rawValue)")
                        Button("Reset Filters") {
                            query = BilibiliPgcIndexQuery()
                        }
                        .disabled(query == BilibiliPgcIndexQuery())
                        .accessibilityIdentifier("bilibili-pgc-filters-reset-\(kind.rawValue)")
                    }
                } else if let message = state.filterErrorMessage {
                    Text(message).foregroundStyle(.secondary)
                    Button("Retry") {
                        Task { await model.loadCatalogFilters(kind) }
                    }
                } else {
                    ProgressView("Loading filters")
                }
            }
            .navigationTitle(navigationTitle)
            #if os(macOS)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
            #endif
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 380)
        #endif
        .task { await model.loadCatalogFilters(kind) }
    }

    @ViewBuilder
    private func filterRow(_ group: BilibiliPgcIndexFilters.Group) -> some View {
        if !group.options.isEmpty {
            choiceRow(
                group.label,
                options: [""] + group.options.map(\.value),
                selection: Binding(
                    get: { query.value(for: group.field) },
                    set: { query.setValue($0, for: group.field) }
                )
            ) { value in
                group.options.first(where: { $0.value == value })?.label ?? "All"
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
            PgcFilterChoices(title: title, options: options, selection: selection, label: label)
        } label: {
            LabeledContent(title, value: label(selection.wrappedValue))
        }
    }
}

private struct PgcFilterChoices<Value: Hashable>: View {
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
