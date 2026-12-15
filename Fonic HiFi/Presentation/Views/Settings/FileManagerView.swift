//
//  FileManagerView.swift
//  Fonic HiFi
//
//  Created by Assistant on 12/22/24.
//

import SwiftUI

@MainActor
struct FileManagerView: View {
    @EnvironmentObject private var importService: LibraryImportService
    @Environment(\.editMode) private var editMode
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppPreferenceKey.showFileExtensions) private var showsFileExtensions = true
    @State private var viewModel: FileManagerViewModel
    /// Bumped when the selection changes and something is still selected. A
    /// counter, so clearing the selection after a delete, an import or Done
    /// does not tick on top of that action's own feedback.
    @State private var selectionTick = 0

    init(viewModel: FileManagerViewModel = .live()) {
        self.viewModel = viewModel
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        // The list stays mounted while a folder reloads, so its scroll position
        // and the pull-to-refresh that started the reload survive.
        fileList(selection: $viewModel.selectedItems)
            .overlay {
                if viewModel.isLoading, viewModel.directoryContents.isEmpty {
                    ProgressView("Loading...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $viewModel.searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text("Search Files")
        )
        .toolbar {
            // Beside the system back button, which returns to Settings.
            if !viewModel.isRootDirectory {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task {
                            await viewModel.navigateToParent()
                        }
                    } label: {
                        Label("Parent Folder", systemImage: "arrow.turn.left.up")
                    }
                    // Toolbar glyphs stay neutral like the system back button.
                    .tint(.primary)
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
                    .disabled(viewModel.directoryContents.isEmpty && editMode?.wrappedValue.isEditing != true)
            }

            ToolbarItem(placement: .topBarTrailing) {
                actionsMenu(sortOption: $viewModel.sortOption)
                    .tint(.primary)
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            // A persistent container, so the bar's insertion and removal
            // animate, as the import status surface does.
            VStack(spacing: 0) {
                if !viewModel.selectedItems.isEmpty {
                    selectionBar
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(
                reduceMotion ? nil : .smooth(duration: DesignTokens.Animation.quickFadeDuration),
                value: viewModel.selectedItems.isEmpty
            )
        }
        .onChange(of: viewModel.selectedItems.count) { _, count in
            if count > 0 {
                selectionTick &+= 1
            }
        }
        .hapticFeedback(.selection, trigger: selectionTick)
        .hapticFeedback(.success, trigger: viewModel.completedDeletions)
        .task {
            await viewModel.loadDirectoryContents()
        }
        .fileImporter(
            isPresented: $viewModel.showingFileImporter,
            allowedContentTypes: AudioImportContentTypes.all,
            allowsMultipleSelection: true
        ) { result in
            Task {
                await viewModel.handlePickerResult(result)
            }
        }
        .alert("Delete Files", isPresented: $viewModel.showingDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                Task {
                    await viewModel.deleteSelectedFiles()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: LocalizedFormatters.deleteFilesConfirmation(
                viewModel.selectedItems.count,
                locale: locale
            ))
        }
        .alert("New Folder", isPresented: $viewModel.showingNewFolderPrompt) {
            TextField("Folder Name", text: $viewModel.newFolderName)
            Button("Create") {
                Task {
                    await viewModel.createFolder()
                }
            }
            .disabled(!viewModel.canCreateFolder)
            Button("Cancel", role: .cancel) {
                viewModel.newFolderName = ""
            }
        } message: {
            Text("Enter a name for the new folder.")
        }
        .alert(
            Text(verbatim: viewModel.pickerFailure?.title ?? ""),
            isPresented: isPresenting($viewModel.pickerFailure),
            presenting: viewModel.pickerFailure
        ) { _ in
            Button("Try Again") {
                viewModel.showingFileImporter = true
            }
            Button("Cancel", role: .cancel) {}
        } message: { failure in
            Text(verbatim: failure.message)
        }
        .alert(
            Text(viewModel.failure.map(operationFailureTitle(for:)) ?? "File Operation Failed"),
            isPresented: isPresenting($viewModel.failure),
            presenting: viewModel.failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            Text(verbatim: failure.message)
        }
        .sheet(item: $viewModel.selectedFileForDetails) { file in
            FileDetailsView(file: file) {
                // Clear the presenting binding before the import starts, so
                // the import status surface cannot sit behind the sheet.
                viewModel.selectedFileForDetails = nil
                Task { @MainActor in
                    await Task.yield()
                    importService.importFiles(from: [file.url])
                }
            }
        }
    }

    /// The open folder's name, or the screen's own title at the root.
    private var navigationTitle: Text {
        if let folderName = viewModel.currentFolderName {
            Text(verbatim: folderName)
        } else {
            Text("File Manager")
        }
    }

    private func fileList(selection: Binding<Set<FileItem>>) -> some View {
        List(selection: selection) {
            ForEach(viewModel.filteredContents, id: \.id) { item in
                let isLibraryManaged = viewModel.isLibraryManaged(item)
                FileRowView(
                    item: item,
                    showsFileExtension: showsFileExtensions,
                    isEditing: editMode?.wrappedValue.isEditing == true,
                    onTap: {
                        Task {
                            await viewModel.open(item)
                        }
                    },
                    onLongPress: {
                        viewModel.showDetails(for: item)
                    }
                )
                .tag(item)
                .selectionDisabled(isLibraryManaged)
                .overlay(alignment: .topTrailing) {
                    if isLibraryManaged {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityValue(
                    isLibraryManaged ? "Library-managed music" : ""
                )
                .accessibilityHint(
                    isLibraryManaged
                        ? "Managed by the music library and unavailable for file operations."
                        : ""
                )
            }
        }
        .overlay {
            if !viewModel.searchText.isEmpty, viewModel.filteredContents.isEmpty {
                ContentUnavailableView.search(text: viewModel.searchText)
            } else if viewModel.showsEmptyFolderState {
                emptyFolderState
            }
        }
        // Rows glide to their new places when the sort order changes.
        .animation(reduceMotion ? nil : .smooth, value: viewModel.sortOption)
        .refreshable {
            await viewModel.loadDirectoryContents()
        }
    }

    /// The service refuses to copy into or create folders in the library's
    /// managed Music folder and everything below it, so those actions are
    /// not offered there.
    private var isCurrentFolderLibraryManaged: Bool {
        viewModel.isLibraryManaged(viewModel.currentDirectory)
    }

    /// An empty folder says so and offers the two ways to fill it, which
    /// otherwise sit in the actions menu.
    private var emptyFolderState: some View {
        ContentUnavailableView {
            Label("Folder is Empty", systemImage: "folder")
        } description: {
            if isCurrentFolderLibraryManaged {
                Text("Music you import into your library is stored in this folder.")
            } else {
                Text("Copy audio files here, or create a folder to organize them.")
            }
        } actions: {
            if !isCurrentFolderLibraryManaged {
                // The same labels and glyphs as the actions menu.
                Button("Copy Files Here", systemImage: "doc.on.doc") {
                    viewModel.showingFileImporter = true
                }
                .buttonStyle(.borderedProminent)

                Button("New Folder", systemImage: "folder.badge.plus") {
                    viewModel.showingNewFolderPrompt = true
                }
            }
        }
        .controlSize(.large)
    }

    /// Selection actions float above the list with the scroll edge effect
    /// behind them. Side by side normally; stacked at accessibility sizes.
    private var selectionBar: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: DesignTokens.Spacing.small))
            : AnyLayout(HStackLayout(spacing: DesignTokens.Spacing.medium))

        return layout {
            Button(role: .destructive) {
                viewModel.requestDeleteSelectedFiles()
            } label: {
                Label {
                    Text(verbatim: LocalizedFormatters.deleteFileCount(
                        viewModel.selectedItems.count,
                        locale: locale
                    ))
                } icon: {
                    Image(systemName: "trash")
                }
            }
            .buttonStyle(.glass)
            .disabled(viewModel.selectedItems.isEmpty)
            .accessibilityIdentifier("DeleteSelectedFilesButton")

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }

            Button("Import Selected") {
                let urls = viewModel.selectedAudioURLsForImport()
                guard !urls.isEmpty else { return }
                importService.importFiles(from: urls)
            }
            .buttonStyle(.glassProminent)
            .disabled(
                viewModel.selectedItems.filter(\.isAudioFile).isEmpty
                    || importService.isImporting
            )
        }
        .controlSize(.large)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .padding(.vertical, DesignTokens.Spacing.small)
    }

    private func actionsMenu(sortOption: Binding<SortOption>) -> some View {
        Menu {
            if !isCurrentFolderLibraryManaged {
                // Copies picked files into this folder; "Import" means adding to the library.
                Button {
                    viewModel.showingFileImporter = true
                } label: {
                    Label("Copy Files Here", systemImage: "doc.on.doc")
                }

                Button {
                    viewModel.showingNewFolderPrompt = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            }

            Button {
                Task {
                    await viewModel.loadDirectoryContents()
                }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }

            Picker(selection: sortOption) {
                ForEach(SortOption.allCases, id: \.self) { option in
                    Label {
                        Text(option.displayName)
                    } icon: {
                        Image(systemName: option.iconName)
                    }
                    .tag(option)
                }
            } label: {
                Label("Sort By", systemImage: "arrow.up.arrow.down")
            }
            .pickerStyle(.menu)
        } label: {
            Label("File Actions", systemImage: "ellipsis")
        }
    }

    private func operationFailureTitle(
        for failure: FileManagerFailure
    ) -> LocalizedStringResource {
        failure.isCancellation ? "Operation Cancelled" : "File Operation Failed"
    }

    private func isPresenting<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue != nil },
            set: { isPresented in
                if !isPresented { value.wrappedValue = nil }
            }
        )
    }
}

#Preview {
    let previewDataManager = DataManager.makePreviewDataManager()
    let importService = DataManager.makePreviewImportService()

    if let previewDataManager, let importService {
        NavigationStack {
            FileManagerView()
        }
        .dataManager(previewDataManager)
        .importService(importService)
    } else {
        Text("Preview unavailable")
    }
}
