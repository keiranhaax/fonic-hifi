//
//  FileManagerViewModel.swift
//  Fonic HiFi
//

import Foundation
import Observation
import OSLog

enum SortOption: CaseIterable, Sendable {
    case name, date, size, type

    var displayName: LocalizedStringResource {
        switch self {
        case .name: "Name"
        case .date: "Date Modified"
        case .size: "Size"
        case .type: "Type"
        }
    }

    var iconName: String {
        switch self {
        case .name: "textformat"
        case .date: "calendar"
        case .size: "arrow.up.arrow.down"
        case .type: "doc"
        }
    }
}

extension FileItem {
    /// The name File Manager shows for this item. With extensions hidden, a
    /// file drops its final extension; folders, and names with no extension
    /// such as ".DS_Store", keep their full name.
    func displayName(showingExtension: Bool) -> String {
        guard !showingExtension, !isDirectory else { return name }
        let trimmed = (name as NSString).deletingPathExtension
        return trimmed.isEmpty ? name : trimmed
    }
}

struct FileManagerFailure: Identifiable, Equatable {
    enum Operation: Equatable {
        case load
        case createFolder
        case copy
        case delete
    }

    let id = UUID()
    let operation: Operation
    let message: String
    let isCancellation: Bool

    static func == (lhs: FileManagerFailure, rhs: FileManagerFailure) -> Bool {
        lhs.operation == rhs.operation
            && lhs.message == rhs.message
            && lhs.isCancellation == rhs.isCancellation
    }
}

@MainActor
@Observable
final class FileManagerViewModel {
    private(set) var currentDirectory: URL
    private(set) var directoryContents: [FileItem] = []
    private var selectedItemsStorage: Set<FileItem> = []
    var selectedItems: Set<FileItem> {
        get { selectedItemsStorage }
        set {
            selectedItemsStorage = newValue.filter { !isLibraryManaged($0) && matchesSearch($0) }
        }
    }
    private(set) var isLoading = false
    /// Whether a folder has been listed successfully. Until then an empty
    /// list is "not loaded yet" or "failed to load", not an empty folder.
    private(set) var hasLoadedContents = false
    /// Bumped after each delete that succeeded, for the confirmation haptic.
    private(set) var completedDeletions = 0
    var showingDeleteConfirmation = false
    var showingFileImporter = false
    var pickerFailure: ImportPickerFailure?
    var searchText = "" {
        didSet {
            guard !selectedItems.isEmpty else { return }
            selectedItemsStorage = selectedItemsStorage.filter { matchesSearch($0) }
            if selectedItems.isEmpty { showingDeleteConfirmation = false }
        }
    }
    var sortOption: SortOption = .name
    var selectedFileForDetails: FileItem?
    var showingNewFolderPrompt = false
    var newFolderName = ""
    var canCreateFolder: Bool {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
    var failure: FileManagerFailure?

    @ObservationIgnored private let rootDirectory: URL
    @ObservationIgnored private let service: any FileSystemServicing
    @ObservationIgnored private let logger = Log.logger(.presentation)
    @ObservationIgnored private var loadGeneration: UInt = 0
    /// The folder the newest load is listing, until that load ends.
    @ObservationIgnored private var loadingDirectory: URL?

    init(
        rootDirectory: URL,
        service: any FileSystemServicing
    ) {
        let root = rootDirectory.standardizedFileURL
        self.rootDirectory = root
        currentDirectory = root
        self.service = service
    }

    static func live() -> FileManagerViewModel {
        let root = FileSystemService.defaultDirectory
        return FileManagerViewModel(
            rootDirectory: root,
            service: FileSystemService(rootDirectory: root)
        )
    }

    private func matchesSearch(_ item: FileItem) -> Bool {
        searchText.isEmpty || item.name.localizedCaseInsensitiveContains(searchText)
    }

    var filteredContents: [FileItem] {
        let filtered = searchText.isEmpty ? directoryContents : directoryContents.filter { matchesSearch($0) }

        return filtered.sorted { first, second in
            switch sortOption {
            case .name:
                first.name.localizedCaseInsensitiveCompare(second.name) == .orderedAscending
            case .date:
                first.dateModified > second.dateModified
            case .size:
                first.size > second.size
            case .type:
                first.fileExtension.localizedCaseInsensitiveCompare(second.fileExtension)
                    == .orderedAscending
            }
        }
    }

    /// The open folder was listed and holds nothing. False while a listing
    /// runs, before the first one succeeds, and while a search filters the
    /// list, which has its own "no results" state.
    var showsEmptyFolderState: Bool {
        hasLoadedContents && !isLoading && directoryContents.isEmpty && searchText.isEmpty
    }

    var isRootDirectory: Bool {
        currentDirectory.standardizedFileURL == rootDirectory.standardizedFileURL
    }

    /// The open folder's name, or `nil` at the root, where the screen keeps
    /// its own title.
    var currentFolderName: String? {
        isRootDirectory ? nil : currentDirectory.lastPathComponent
    }

    var managedMediaRoot: URL {
        FileSystemService.managedMediaRoot(for: rootDirectory)
    }

    func isLibraryManaged(_ item: FileItem) -> Bool {
        isLibraryManaged(item.url)
    }

    func isLibraryManaged(_ url: URL) -> Bool {
        FileSystemService.isLibraryManaged(url, under: rootDirectory)
    }

    func loadDirectoryContents() async {
        await loadDirectoryContents(at: currentDirectory)
    }

    private func loadDirectoryContents(at directory: URL) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        loadingDirectory = directory
        defer {
            if generation == loadGeneration {
                isLoading = false
                loadingDirectory = nil
            }
        }

        do {
            let items = try await service.listDirectory(at: directory)
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            if directory != currentDirectory {
                // The query filtered the folder being left. A reload of the
                // same folder, or a navigation that failed, keeps it.
                searchText = ""
            }
            currentDirectory = directory
            directoryContents = items
            hasLoadedContents = true
            selectedItems = selectedItems.intersection(Set(items))
        } catch is CancellationError {
            // A cancelled load, such as a pull to refresh SwiftUI ended early,
            // keeps the current list and is not an error worth an alert.
            return
        } catch {
            guard generation == loadGeneration else { return }
            present(error, operation: .load)
        }
    }

    func navigateToParent() async {
        guard !isRootDirectory else { return }
        let parentDirectory = currentDirectory.deletingLastPathComponent()
        await loadDirectoryContents(at: parentDirectory)
    }

    func open(_ item: FileItem) async {
        guard item.isDirectory else {
            selectedFileForDetails = item
            return
        }
        await loadDirectoryContents(at: item.url)
    }

    func showDetails(for item: FileItem) {
        selectedFileForDetails = item
    }

    func requestDeleteSelectedFiles() {
        let deletableItems = selectedItems.filter { !isLibraryManaged($0) }
        guard !deletableItems.isEmpty else {
            selectedItems.removeAll()
            return
        }
        selectedItems = Set(deletableItems)
        showingDeleteConfirmation = true
    }

    func deleteSelectedFiles() async {
        let urls = selectedItems
            .filter { !isLibraryManaged($0) }
            .map(\.url)
        guard !urls.isEmpty else { return }
        let directory = currentDirectory

        do {
            try await service.deleteItems(at: urls)
            completedDeletions &+= 1
            selectedItems.removeAll()
            await reloadAfterMutation(in: directory)
        } catch {
            // Items deleted before the failure are gone, so the list must
            // follow. The failure is presented last so a failed reload
            // does not replace it.
            await reloadAfterMutation(in: directory)
            present(error, operation: .delete)
        }
    }

    func copyImportedFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let directory = currentDirectory

        do {
            try await service.copyItems(at: urls, to: directory)
            await reloadAfterMutation(in: directory)
        } catch {
            // Items copied before the failure are in the folder. The failure
            // is presented last so a failed reload does not replace it.
            await reloadAfterMutation(in: directory)
            present(error, operation: .copy)
        }
    }

    func createFolder() async {
        let name = newFolderName
        let directory = currentDirectory
        do {
            try await service.createDirectory(named: name, in: directory)
            newFolderName = ""
            await reloadAfterMutation(in: directory)
        } catch {
            present(error, operation: .createFolder)
        }
    }

    func selectedAudioURLsForImport() -> [URL] {
        let urls = selectedItems
            .filter(\.isAudioFile)
            .map(\.url)
        guard !urls.isEmpty else { return [] }

        selectedItems.removeAll()
        return urls
    }

    func handlePickerResult(_ result: Result<[URL], Error>) async {
        switch ImportPickerSelection.resolve(result, surface: .fileManager) {
        case let .selected(urls):
            await copyImportedFiles(urls)
        case let .failed(pickerFailure):
            if case let .failure(error) = result {
                logger.error("File import failed: \(error.localizedDescription, privacy: .private)")
            }
            self.pickerFailure = pickerFailure
        }
    }

    private func present(_ error: Error, operation: FileManagerFailure.Operation) {
        if error is CancellationError {
            failure = FileManagerFailure(
                operation: operation,
                message: String(localized: "The file operation was cancelled."),
                isCancellation: true
            )
            return
        }

        let message = (error as? LocalizedError)?.errorDescription
            ?? String(localized: "The file operation could not be completed.")
        failure = FileManagerFailure(
            operation: operation,
            message: message,
            isCancellation: false
        )
        logger.error(
            "File Manager operation failed: \(message, privacy: .private)"
        )
    }

    /// Reloads the folder an operation changed. When the listener has opened
    /// another folder since, or is still opening one, that load owns the list
    /// and a reload of this folder would drop it.
    private func reloadAfterMutation(in directory: URL) async {
        let reloadTask = Task { @MainActor [weak self] in
            guard let self, (loadingDirectory ?? currentDirectory) == directory else { return }
            await loadDirectoryContents()
        }
        await reloadTask.value
    }
}
