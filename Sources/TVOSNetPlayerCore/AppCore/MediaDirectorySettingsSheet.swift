import SwiftUI
import TVOSNetPlayerCacheClient

@MainActor
public struct MediaDirectorySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: MediaDirectorySettingsViewModel
    @State private var pathDraft = ""
    @State private var selectedDirectoryIndex: Int?
    @State private var confirmationAction: ConfirmationAction?
    @State private var isBrowsingFolders: Bool
    @FocusState private var focusedAction: FocusedAction?
    #if os(tvOS)
        @FocusState private var focusedFolderItem: String?
    #endif

    private let onSaved: () async -> Void
    private let onClose: (() -> Void)?
    private let exitRequestID: UUID?

    public init(
        endpoint: CacheServerEndpoint,
        startInFolderBrowser: Bool = false,
        exitRequestID: UUID? = nil,
        onClose: (() -> Void)? = nil,
        onSaved: @escaping () async -> Void
    ) {
        _model = StateObject(wrappedValue: MediaDirectorySettingsViewModel(endpoint: endpoint))
        _isBrowsingFolders = State(initialValue: startInFolderBrowser)
        self.exitRequestID = exitRequestID
        self.onClose = onClose
        self.onSaved = onSaved
    }

    public var body: some View {
        NavigationStack {
            settingsList
                .navigationTitle("Media Directories")
                .toolbar { settingsToolbar }
        }
        .task {
            #if os(tvOS)
                focusedAction = .done
            #endif
            await model.load()
            #if os(tvOS)
                if isBrowsingFolders, let path = model.browsedDirectoryPath {
                    focusBrowserEntry(for: path)
                }
            #endif
        }
        .onChange(of: model.directories) { _, _ in
            selectedDirectoryIndex = nil
        }
        #if os(tvOS)
            .onChange(of: exitRequestID) { _, _ in requestDone() }
        #endif
        #if os(tvOS)
            .interactiveDismissDisabled(model.hasChanges || !canRequestDone)
        #else
            .interactiveDismissDisabled(model.hasChanges)
        #endif
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { confirmationAction != nil },
                set: { if !$0 { confirmationAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if confirmationAction == .done, model.canSave {
                Button("Save Changes") {
                    confirmationAction = nil
                    saveDirectories(closeAfterSave: true)
                }
                .accessibilityIdentifier("media-directory-save-and-close")
            }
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
            #if os(tvOS)
                Section {
                    Button("Done", action: requestDone)
                        .accessibilityIdentifier("media-directory-done")
                        .focused($focusedAction, equals: .done)
                        .disabled(!canRequestDone)
                    if let errorMessage = model.errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("media-directory-save-error")
                    } else if let statusMessage = model.statusMessage {
                        Text(statusMessage).foregroundStyle(.secondary)
                    }
                    if !isBrowsingFolders || !model.supportsFolderBrowsing {
                        saveButton
                    }
                }
            #endif
            if isBrowsingFolders && model.supportsFolderBrowsing {
                folderBrowserSection
                directorySection
                manualEntrySection
            } else {
                directorySection
                manualEntrySection
                if model.supportsFolderBrowsing {
                    folderBrowserSection
                }
            }
            if !model.supportsFolderBrowsing && !model.allowedBaseDirectories.isEmpty {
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
            #if !os(tvOS)
                if let errorMessage = model.errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                } else if let statusMessage = model.statusMessage {
                    Section {
                        Text(statusMessage).foregroundStyle(.secondary)
                    }
                }
            #endif
        }
    }

    #if os(tvOS)
        private var saveButton: some View {
            Button {
                saveDirectories()
            } label: {
                HStack {
                    Spacer()
                    if model.isSaving {
                        ProgressView()
                    } else {
                        Text("Save")
                    }
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("media-directory-save")
            .disabled(!model.canSave)
        }
    #endif

    private var directorySection: some View {
        Section("Directories") {
            if model.directories.isEmpty {
                Text("No directories").foregroundStyle(.secondary)
            }
            ForEach(Array(model.directories.enumerated()), id: \.offset) { entry in
                directoryRow(entry.element, at: entry.offset)
            }
            Button("Remove", role: .destructive, action: removeDirectory)
                .disabled(!canRemoveDirectory)
        }
    }

    @ViewBuilder
    private var folderBrowserSection: some View {
        Section("Folder Browser") {
            if model.allowedBaseDirectories.isEmpty {
                Text("No authorized locations are available.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.allowedBaseDirectories, id: \.self) { root in
                    Button {
                        openFolder(root)
                    } label: {
                        Label(root, systemImage: "externaldrive")
                    }
                    .disabled(!canBrowse)
                    .accessibilityIdentifier("media-directory-root-\(root)")
                }
            }
            if let currentPath = model.browsedDirectoryPath {
                Text(currentPath)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button {
                    openParentFolder()
                } label: {
                    Label("Parent Folder", systemImage: "arrow.up")
                }
                .disabled(!canBrowse || !model.canNavigateToParent)
                #if os(tvOS)
                    .focused($focusedFolderItem, equals: "parent")
                    .accessibilityIdentifier("media-directory-parent-folder")
                #endif
                Button("Add this Folder", action: addBrowsedDirectory)
                    .disabled(!model.canAddBrowsedDirectory)
                    .accessibilityIdentifier("media-directory-add-folder")
                    #if os(tvOS)
                        .focused($focusedFolderItem, equals: "add-folder")
                    #endif
                #if os(tvOS)
                    if isBrowsingFolders && model.hasChanges {
                        saveButton
                    }
                #endif

                if model.isLoadingFolderChildren {
                    ProgressView("Loading Folders")
                }
                if let message = model.folderBrowserErrorMessage {
                    Text(message).foregroundStyle(.red)
                } else if model.didLoadFolderChildren && model.childDirectories.isEmpty {
                    Text("No subfolders.").foregroundStyle(.secondary)
                }
                ForEach(model.childDirectories) { directory in
                    Button {
                        openFolder(directory.path)
                    } label: {
                        Label(directory.name, systemImage: "folder")
                    }
                    .disabled(!canBrowse)
                    #if os(tvOS)
                        .focused($focusedFolderItem, equals: folderFocusID(directory.path))
                        .accessibilityIdentifier("media-directory-child-\(directory.name)")
                    #endif
                }
                if model.nextFolderPageAfterName != nil {
                    Button("Load More Folders") {
                        Task { await model.loadMoreFolderChildren() }
                    }
                    .disabled(!canBrowse)
                }
            }
        }
    }

    private var manualEntrySection: some View {
        Section("Add by Path") {
            HStack {
                pathInput
                Button("Add", action: addDirectory)
                    .disabled(!canEdit || pathDraft.isEmpty)
            }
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
        #if !os(tvOS)
            ToolbarItem(placement: .confirmationAction) {
                HStack {
                    Button("Save") { saveDirectories() }
                        .disabled(!model.canSave)
                    Button("Done", action: requestDone)
                        .disabled(model.isSaving)
                }
            }
        #endif
    }

    private func addDirectory() {
        if model.addDirectory(pathDraft) {
            pathDraft = ""
            selectedDirectoryIndex = nil
        }
    }

    private func addBrowsedDirectory() {
        if model.addBrowsedDirectory() {
            #if !os(tvOS)
                isBrowsingFolders = false
            #endif
            selectedDirectoryIndex = nil
        }
    }

    private func openFolder(_ path: String) {
        Task {
            await model.openFolder(path)
            #if os(tvOS)
                focusBrowserEntry(for: path)
            #endif
        }
    }

    private func openParentFolder() {
        guard let previousPath = model.browsedDirectoryPath else { return }
        Task {
            await model.openParentFolder()
            #if os(tvOS)
                if let parentPath = model.browsedDirectoryPath {
                    focusBrowserEntry(for: parentPath, preferredChildPath: previousPath)
                }
            #endif
        }
    }

    #if os(tvOS)
        private func focusBrowserEntry(for path: String, preferredChildPath: String? = nil) {
            guard model.browsedDirectoryPath == path, model.didLoadFolderChildren else { return }
            if let preferredChildPath,
                model.childDirectories.contains(where: { $0.path == preferredChildPath })
            {
                focusedFolderItem = folderFocusID(preferredChildPath)
            } else if let firstChild = model.childDirectories.first {
                focusedFolderItem = folderFocusID(firstChild.path)
            } else if model.canAddBrowsedDirectory {
                focusedFolderItem = "add-folder"
            } else if model.canNavigateToParent {
                focusedFolderItem = "parent"
            } else {
                focusedFolderItem = "add-folder"
            }
        }

        private func folderFocusID(_ path: String) -> String {
            "child:\(path)"
        }
    #endif

    private func removeDirectory() {
        guard let index = selectedDirectoryIndex else { return }
        if model.removeDirectory(at: index) {
            selectedDirectoryIndex = nil
        }
    }

    private func saveDirectories(closeAfterSave: Bool = false) {
        Task {
            let didSave: Bool = await model.save()
            if didSave {
                if closeAfterSave {
                    close()
                }
                await onSaved()
            }
        }
    }

    private var canEdit: Bool {
        model.isAvailable && !model.isLoading && !model.isSaving && !model.isStale
    }

    private var canBrowse: Bool {
        canEdit && model.supportsFolderBrowsing && !model.isLoadingFolderChildren
    }

    private var canRemoveDirectory: Bool {
        guard let index = selectedDirectoryIndex else { return false }
        return canEdit && model.canRemoveDirectory(at: index)
    }

    private var canRequestDone: Bool {
        #if os(tvOS)
            return !model.isLoading && !model.isSaving && !model.isLoadingFolderChildren
        #else
            return !model.isSaving
        #endif
    }

    private var confirmationTitle: String {
        if confirmationAction == .reload {
            return "Discard changes and reload?"
        }
        return model.canSave ? "Save changes before closing?" : "Discard unsaved changes?"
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
        guard canRequestDone else { return }
        if model.hasChanges {
            confirmationAction = .done
        } else {
            close()
        }
    }

    private func confirmPendingAction() {
        let action = confirmationAction
        confirmationAction = nil
        switch action {
        case .done:
            close()
        case .reload:
            Task { await model.reload() }
        case nil:
            break
        }
    }

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private enum ConfirmationAction {
        case done
        case reload
    }

    private enum FocusedAction: Hashable {
        case done
    }
}
