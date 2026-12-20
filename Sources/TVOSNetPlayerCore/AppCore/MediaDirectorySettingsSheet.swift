import SwiftUI
import TVOSNetPlayerCacheClient

@MainActor
public struct MediaDirectorySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: MediaDirectorySettingsViewModel
    @State private var pathDraft = ""
    @State private var selectedDirectoryIndex: Int?
    @State private var confirmationAction: ConfirmationAction?

    private let onSaved: () async -> Void

    public init(endpoint: CacheServerEndpoint, onSaved: @escaping () async -> Void) {
        _model = StateObject(wrappedValue: MediaDirectorySettingsViewModel(endpoint: endpoint))
        self.onSaved = onSaved
    }

    public var body: some View {
        NavigationStack {
            settingsList
                .navigationTitle("Media Directories")
                .toolbar { settingsToolbar }
        }
        .task {
            await model.load()
        }
        .onChange(of: model.directories) { _, _ in
            selectedDirectoryIndex = nil
        }
        .interactiveDismissDisabled(model.hasChanges)
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { confirmationAction != nil },
                set: { if !$0 { confirmationAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(confirmationButtonTitle, role: .destructive) {
                confirmPendingAction()
            }
            Button("Cancel", role: .cancel) {
                confirmationAction = nil
            }
        }
    }

    private var settingsList: some View {
        List {
            directorySection
            if !model.allowedBaseDirectories.isEmpty {
                Section("Allowed Locations") {
                    ForEach(model.allowedBaseDirectories, id: \.self) { path in
                        Text(path).foregroundStyle(.secondary)
                    }
                }
            }
            if model.isLoading {
                Section {
                    ProgressView("Loading Settings")
                }
            }
            if let errorMessage = model.errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                }
            } else if let statusMessage = model.statusMessage {
                Section {
                    Text(statusMessage).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var directorySection: some View {
        Section("Directories") {
            if model.directories.isEmpty {
                Text("No directories").foregroundStyle(.secondary)
            }
            ForEach(Array(model.directories.enumerated()), id: \.offset) { entry in
                directoryRow(entry.element, at: entry.offset)
            }
            HStack {
                pathInput
                Button("Add", action: addDirectory)
                    .disabled(!canEdit || pathDraft.isEmpty)
            }
            Button("Remove", role: .destructive, action: removeDirectory)
                .disabled(!canRemoveDirectory)
        }
    }

    @ViewBuilder
    private var pathInput: some View {
        #if os(macOS)
            TextField("Absolute path", text: $pathDraft)
        #else
            TextField("Absolute path", text: $pathDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        #endif
    }

    @ToolbarContentBuilder
    private var settingsToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Reload", action: requestReload)
                .disabled(model.isLoading || model.isSaving)
        }
        ToolbarItem(placement: .confirmationAction) {
            HStack {
                Button("Save", action: saveDirectories)
                    .disabled(!model.canSave)
                Button("Done", action: requestDone)
                    .disabled(model.isSaving)
            }
        }
    }

    private func addDirectory() {
        if model.addDirectory(pathDraft) {
            pathDraft = ""
            selectedDirectoryIndex = nil
        }
    }

    private func removeDirectory() {
        guard let index = selectedDirectoryIndex else { return }
        if model.removeDirectory(at: index) {
            selectedDirectoryIndex = nil
        }
    }

    private func saveDirectories() {
        Task {
            let didSave: Bool = await model.save()
            if didSave {
                await onSaved()
            }
        }
    }

    private var canEdit: Bool {
        model.isAvailable && !model.isLoading && !model.isSaving && !model.isStale
    }

    private var canRemoveDirectory: Bool {
        guard let index = selectedDirectoryIndex else { return false }
        return canEdit && model.canRemoveDirectory(at: index)
    }

    private var confirmationTitle: String {
        confirmationAction == .reload ? "Discard changes and reload?" : "Discard unsaved changes?"
    }

    private var confirmationButtonTitle: String {
        confirmationAction == .reload ? "Discard and Reload" : "Discard Changes"
    }

    @ViewBuilder
    private func directoryRow(_ directory: String, at index: Int) -> some View {
        Button {
            selectedDirectoryIndex = index
        } label: {
            HStack {
                Text(directory)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selectedDirectoryIndex == index {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Selected")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
    }

    private func requestReload() {
        if model.hasChanges {
            confirmationAction = .reload
        } else {
            Task { await model.reload() }
        }
    }

    private func requestDone() {
        if model.hasChanges {
            confirmationAction = .done
        } else {
            dismiss()
        }
    }

    private func confirmPendingAction() {
        let action = confirmationAction
        confirmationAction = nil
        switch action {
        case .done:
            dismiss()
        case .reload:
            Task { await model.reload() }
        case nil:
            break
        }
    }

    private enum ConfirmationAction {
        case done
        case reload
    }
}
