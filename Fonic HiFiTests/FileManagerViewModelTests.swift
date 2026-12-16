@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class FileManagerViewModelTests: XCTestCase {
    private var rootDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileManagerViewModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDown() async throws {
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        rootDirectory = nil
        try await super.tearDown()
    }

    func testListSearchAndSortUseObservableSnapshot() async throws {
        let older = rootDirectory.appendingPathComponent("Alpha.mp3")
        let newer = rootDirectory.appendingPathComponent("Beta.flac")
        try Data(repeating: 1, count: 4).write(to: older)
        try Data(repeating: 2, count: 12).write(to: newer)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 100)],
            ofItemAtPath: older.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 200)],
            ofItemAtPath: newer.path
        )

        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()

        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Alpha.mp3", "Beta.flac"])

        viewModel.searchText = "beta"
        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Beta.flac"])

        viewModel.searchText = ""
        viewModel.sortOption = .date
        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Beta.flac", "Alpha.mp3"])

        viewModel.sortOption = .size
        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Beta.flac", "Alpha.mp3"])
    }

    func testSearchDropsHiddenSelectionsFromBothFileActions() async throws {
        let model = makeViewModel()
        for name in ["First", "Second"] {
            try FileManager.default.createDirectory(at: rootDirectory.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        await model.loadDirectoryContents()
        model.selectedItems = Set(model.directoryContents)
        model.searchText = "second"
        XCTAssertEqual(model.selectedItems.map(\.name), ["Second"])
        model.requestDeleteSelectedFiles()
        XCTAssertTrue(model.showingDeleteConfirmation)
        model.searchText = "missing"
        XCTAssertFalse(model.showingDeleteConfirmation)
        model.selectedItems = Set(model.directoryContents)
        model.searchText = ""
        XCTAssertTrue(model.selectedItems.isEmpty)
        XCTAssertTrue(model.selectedAudioURLsForImport().isEmpty)
    }

    func testNewFolderChecksTheTrimmedName() {
        let model = makeViewModel()
        for name in ["", "  ", ".", " .. ", "one/two", "\0"] {
            model.newFolderName = name
            XCTAssertFalse(model.canCreateFolder)
        }
        model.newFolderName = " Saved music "
        XCTAssertTrue(model.canCreateFolder)
    }

    func testServiceCreatesFolderAndUsesCollisionSafeCopyNames() async throws {
        let sourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileManagerSource-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }

        let source = sourceDirectory.appendingPathComponent("Track.mp3")
        let contents = Data("audio fixture".utf8)
        try contents.write(to: source)

        let service = FileSystemService(rootDirectory: rootDirectory)
        try await service.createDirectory(named: "Inbox", in: rootDirectory)
        try await service.copyItems(at: [source, source], to: rootDirectory)

        let items = try await service.listDirectory(at: rootDirectory)
        XCTAssertEqual(
            Set(items.map(\.name)),
            Set(["Inbox", "Track.mp3", "Track copy 1.mp3"])
        )
        XCTAssertEqual(
            try Data(contentsOf: rootDirectory.appendingPathComponent("Track copy 1.mp3")),
            contents
        )
    }

    func testServiceRejectsLocationsOutsideConfiguredRoot() async {
        let service = FileSystemService(rootDirectory: rootDirectory)

        do {
            _ = try await service.listDirectory(
                at: rootDirectory.deletingLastPathComponent()
            )
            XCTFail("Expected an outside-root failure")
        } catch let error as FileSystemServiceError {
            XCTAssertEqual(error, .outsideRoot)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let escapeLink = rootDirectory.appendingPathComponent("Outside")
        do {
            try FileManager.default.createSymbolicLink(
                at: escapeLink,
                withDestinationURL: rootDirectory.deletingLastPathComponent()
            )
            _ = try await service.listDirectory(at: escapeLink)
            XCTFail("Expected a symlink escape to be rejected")
        } catch let error as FileSystemServiceError {
            XCTAssertEqual(error, .outsideRoot)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testServiceRejectsPathTraversalFolderName() async {
        let service = FileSystemService(rootDirectory: rootDirectory)

        do {
            try await service.createDirectory(named: "../Outside", in: rootDirectory)
            XCTFail("Expected an invalid-folder-name failure")
        } catch let error as FileSystemServiceError {
            XCTAssertEqual(error, .invalidFolderName)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testServiceCopyFailureLeavesNoDestination() async throws {
        let sourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileManagerDirectorySource-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }

        let service = FileSystemService(rootDirectory: rootDirectory)

        do {
            try await service.copyItems(at: [sourceDirectory], to: rootDirectory)
            XCTFail("Expected a copy failure for a directory source")
        } catch let error as FileSystemServiceError {
            XCTAssertEqual(error, .copyFailed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: rootDirectory.appendingPathComponent(sourceDirectory.lastPathComponent).path
            )
        )
    }

    func testServiceCancellationRemovesPartialDestination() async throws {
        let sourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileManagerCancellationSource-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }

        let source = sourceDirectory.appendingPathComponent("Large.mp3")
        try Data(repeating: 7, count: 512 * 1024).write(to: source)

        let service = FileSystemService(
            rootDirectory: rootDirectory,
            copyBufferSize: 1
        )
        let destination = rootDirectory.appendingPathComponent(source.lastPathComponent)
        let operation = Task {
            try await service.copyItems(at: [source], to: rootDirectory)
        }

        for _ in 0 ..< 10000 {
            if FileManager.default.fileExists(atPath: destination.path) {
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        operation.cancel()
        do {
            try await operation.value
            XCTFail("Expected the copy task to be cancelled")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testDeleteUpdatesContentsAndSelection() async throws {
        let file = rootDirectory.appendingPathComponent("Delete Me.mp3")
        try Data("fixture".utf8).write(to: file)

        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()
        let item = try XCTUnwrap(viewModel.directoryContents.first)
        viewModel.selectedItems = [item]

        await viewModel.deleteSelectedFiles()

        XCTAssertTrue(viewModel.selectedItems.isEmpty)
        XCTAssertTrue(viewModel.directoryContents.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testManagedMediaIsExposedAndExcludedFromSelection() async throws {
        let unrelatedFile = rootDirectory.appendingPathComponent("Unrelated.mp3")
        try Data("fixture".utf8).write(to: unrelatedFile)
        let musicDirectory = rootDirectory.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDirectory, withIntermediateDirectories: true)
        let albumDirectory = musicDirectory.appendingPathComponent("Album", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDirectory, withIntermediateDirectories: true)
        let managedFile = albumDirectory.appendingPathComponent("Managed.mp3")
        try Data("managed fixture".utf8).write(to: managedFile)

        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()
        let rootItem = try XCTUnwrap(
            viewModel.directoryContents.first { $0.url == unrelatedFile }
        )
        let musicItem = try XCTUnwrap(
            viewModel.directoryContents.first { $0.url == musicDirectory }
        )

        XCTAssertFalse(viewModel.isLibraryManaged(rootItem))
        XCTAssertTrue(viewModel.isLibraryManaged(musicItem))
        viewModel.selectedItems = [rootItem, musicItem]
        XCTAssertEqual(viewModel.selectedItems, [rootItem])
        viewModel.requestDeleteSelectedFiles()
        XCTAssertTrue(viewModel.showingDeleteConfirmation)

        await viewModel.open(musicItem)
        let albumItem = try XCTUnwrap(
            viewModel.directoryContents.first { $0.url == albumDirectory }
        )
        XCTAssertTrue(viewModel.isLibraryManaged(albumItem))
        viewModel.selectedItems = [albumItem]
        XCTAssertTrue(viewModel.selectedItems.isEmpty)

        await viewModel.open(albumItem)
        let managedItem = try XCTUnwrap(
            viewModel.directoryContents.first { $0.url == managedFile }
        )
        XCTAssertTrue(viewModel.isLibraryManaged(managedItem))
        viewModel.selectedItems = [managedItem]
        XCTAssertTrue(viewModel.selectedItems.isEmpty)
    }

    func testFailureSurfacesTypedPresentationState() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: FailingFileSystemService()
        )

        await viewModel.loadDirectoryContents()

        XCTAssertEqual(viewModel.failure?.operation, .load)
        XCTAssertEqual(
            viewModel.failure?.message,
            FileSystemServiceError.listFailed.errorDescription
        )
        XCTAssertEqual(viewModel.failure?.isCancellation, false)
    }

    func testLibraryOwnedFailureSurfacesDistinctPresentationState() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: LibraryOwnedFailureFileSystemService()
        )
        let item = FileItem(
            id: "library-owned-fixture",
            name: "Fixture.flac",
            url: rootDirectory.appendingPathComponent("Fixture.flac"),
            isDirectory: false,
            size: 0,
            dateModified: .distantPast
        )
        viewModel.selectedItems = [item]

        await viewModel.deleteSelectedFiles()

        XCTAssertEqual(viewModel.failure?.operation, .delete)
        XCTAssertEqual(
            viewModel.failure?.message,
            FileSystemServiceError.libraryOwnedMedia.errorDescription
        )
        XCTAssertFalse(viewModel.failure?.isCancellation ?? true)
    }

    func testFailedDirectoryNavigationKeepsPreviousDirectory() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: FailingFileSystemService()
        )
        let childURL = rootDirectory.appendingPathComponent("Child", isDirectory: true)
        let item = FileItem(
            id: childURL.absoluteString,
            name: childURL.lastPathComponent,
            url: childURL,
            isDirectory: true,
            size: 0,
            dateModified: .distantPast
        )

        await viewModel.open(item)

        XCTAssertEqual(viewModel.currentDirectory, rootDirectory.standardizedFileURL)
        XCTAssertEqual(viewModel.failure?.operation, .load)
    }

    func testDisplayNameHonorsFileExtensionPreference() {
        func item(_ name: String, isDirectory: Bool = false) -> FileItem {
            FileItem(
                id: name,
                name: name,
                url: rootDirectory.appendingPathComponent(name, isDirectory: isDirectory),
                isDirectory: isDirectory,
                size: 0,
                dateModified: .distantPast
            )
        }

        XCTAssertEqual(item("Track.mp3").displayName(showingExtension: true), "Track.mp3")
        XCTAssertEqual(item("Track.mp3").displayName(showingExtension: false), "Track")
        XCTAssertEqual(item("Live.2024.FLAC").displayName(showingExtension: false), "Live.2024")
        XCTAssertEqual(item("README").displayName(showingExtension: false), "README")
        XCTAssertEqual(item(".DS_Store").displayName(showingExtension: false), ".DS_Store")
        XCTAssertEqual(
            item("Album.Vol.1", isDirectory: true).displayName(showingExtension: false),
            "Album.Vol.1",
            "Folders keep their full name"
        )
    }

    func testCurrentFolderNameFollowsNavigation() async throws {
        let folder = rootDirectory.appendingPathComponent("Live Sets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()
        XCTAssertNil(viewModel.currentFolderName, "The root keeps the screen's own title")

        let folderItem = try XCTUnwrap(viewModel.directoryContents.first { $0.isDirectory })
        await viewModel.open(folderItem)
        XCTAssertEqual(viewModel.currentFolderName, "Live Sets")

        await viewModel.navigateToParent()
        XCTAssertNil(viewModel.currentFolderName)
        XCTAssertTrue(viewModel.isRootDirectory)
    }

    func testSearchTextClearsWhenTheFolderChanges() async throws {
        let folder = rootDirectory.appendingPathComponent("Live Sets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4).write(to: folder.appendingPathComponent("Encore.mp3"))

        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()

        viewModel.searchText = "live"
        await viewModel.loadDirectoryContents()
        XCTAssertEqual(viewModel.searchText, "live", "Reloading the same folder keeps the query")

        let folderItem = try XCTUnwrap(viewModel.filteredContents.first { $0.isDirectory })
        await viewModel.open(folderItem)
        XCTAssertEqual(viewModel.searchText, "", "The new folder must not open filtered by the old query")
        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Encore.mp3"])

        viewModel.searchText = "encore"
        await viewModel.navigateToParent()
        XCTAssertEqual(viewModel.searchText, "")
        XCTAssertEqual(viewModel.filteredContents.map(\.name), ["Live Sets"])
    }

    func testFailedNavigationKeepsTheSearchText() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: FailingFileSystemService()
        )
        let childURL = rootDirectory.appendingPathComponent("Child", isDirectory: true)
        let item = FileItem(
            id: childURL.absoluteString,
            name: childURL.lastPathComponent,
            url: childURL,
            isDirectory: true,
            size: 0,
            dateModified: .distantPast
        )
        viewModel.searchText = "child"

        await viewModel.open(item)

        XCTAssertEqual(viewModel.searchText, "child", "The folder did not change, so the query stays")
    }

    func testEmptyFolderStateNeedsASuccessfulListing() async throws {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.showsEmptyFolderState, "Nothing is known before the first listing")

        await viewModel.loadDirectoryContents()
        XCTAssertTrue(viewModel.showsEmptyFolderState)

        viewModel.searchText = "anything"
        XCTAssertFalse(viewModel.showsEmptyFolderState, "A search has its own no-results state")
        viewModel.searchText = ""

        try Data(repeating: 1, count: 4).write(to: rootDirectory.appendingPathComponent("Alpha.mp3"))
        await viewModel.loadDirectoryContents()
        XCTAssertFalse(viewModel.showsEmptyFolderState)
    }

    func testFailedFirstListingIsNotAnEmptyFolder() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: FailingFileSystemService()
        )

        await viewModel.loadDirectoryContents()

        XCTAssertEqual(viewModel.failure?.operation, .load)
        XCTAssertFalse(viewModel.showsEmptyFolderState, "A folder that could not be listed is not known to be empty")
    }

    func testOnlyASuccessfulDeleteCountsForTheHaptic() async throws {
        let file = rootDirectory.appendingPathComponent("Delete Me.mp3")
        try Data("fixture".utf8).write(to: file)
        let viewModel = makeViewModel()
        await viewModel.loadDirectoryContents()
        viewModel.selectedItems = Set(viewModel.directoryContents)

        await viewModel.deleteSelectedFiles()
        XCTAssertEqual(viewModel.completedDeletions, 1)

        let failing = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: LibraryOwnedFailureFileSystemService()
        )
        failing.selectedItems = [
            FileItem(
                id: "library-owned-fixture",
                name: "Fixture.flac",
                url: rootDirectory.appendingPathComponent("Fixture.flac"),
                isDirectory: false,
                size: 0,
                dateModified: .distantPast
            ),
        ]

        await failing.deleteSelectedFiles()
        XCTAssertEqual(failing.completedDeletions, 0)
        XCTAssertEqual(failing.failure?.operation, .delete)
    }

    func testFileDurationShowsHoursFromOneHour() {
        let english = Locale(identifier: "en_US")
        func duration(_ seconds: Double?) -> String? {
            AudioMetadata(duration: seconds, title: nil, artist: nil, album: nil, genre: nil, year: nil)
                .formattedDuration(locale: english)
        }

        XCTAssertEqual(duration(125.9), "2:05")
        XCTAssertEqual(duration(3599), "59:59")
        XCTAssertEqual(duration(3600), "1:00:00")
        XCTAssertEqual(duration(5400), "1:30:00", "A 90-minute file must not read 90:00")
        XCTAssertNil(duration(nil))
        XCTAssertNil(duration(.nan), "A duration that is not a number has nothing to show")
    }

    func testCancelledLoadKeepsTheListWithoutAnAlert() async throws {
        try Data(repeating: 1, count: 4).write(to: rootDirectory.appendingPathComponent("Alpha.mp3"))
        let service = GatedListFileSystemService(rootDirectory: rootDirectory)
        let viewModel = FileManagerViewModel(rootDirectory: rootDirectory, service: service)
        await viewModel.loadDirectoryContents()
        XCTAssertEqual(viewModel.directoryContents.map(\.name), ["Alpha.mp3"])

        await service.holdNextList()
        let reload = Task { await viewModel.loadDirectoryContents() }
        await service.waitUntilHeld()
        XCTAssertTrue(viewModel.isLoading)
        XCTAssertEqual(viewModel.directoryContents.map(\.name), ["Alpha.mp3"], "The list stays while a reload runs")

        reload.cancel()
        await service.releaseHeldList()
        await reload.value

        XCTAssertNil(viewModel.failure, "A cancelled load must not raise an alert")
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.directoryContents.map(\.name), ["Alpha.mp3"])
    }

    /// P-FIL-01: a partial copy changes the source listing, but must not take over a newly opened folder.
    func testPartialCopiesRefreshOnlyTheirOwnVisibleFolder() async throws {
        let root = try XCTUnwrap(rootDirectory)
        let child = root.appendingPathComponent("Next", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        enum Navigation: CaseIterable { case stay, opening, opened }
        for navigation in Navigation.allCases {
            let navigate = navigation != .stay
            for count in 1 ... 4 {
                let service = GatedListFileSystemService(rootDirectory: root)
                let model = FileManagerViewModel(rootDirectory: root, service: service)
                await model.loadDirectoryContents()
                let folder = try XCTUnwrap(model.directoryContents.first { $0.url.standardizedFileURL == child.standardizedFileURL })
                let sources = try makeTemporaryTestDirectory(named: "PartialCopy", testCase: self)
                let urls = try (0 ..< count).map { index in
                    let url = sources.appendingPathComponent("Part-\(count)-\(navigation)-\(index).wav")
                    try makeValidPCMTestWAVData().write(to: url)
                    return url
                }
                let started = expectation(description: "Copy reached its last item")
                await service.pauseBeforeCopyFailure { started.fulfill() }
                let copy = Task { await model.copyImportedFiles(urls + [sources.appendingPathComponent("Missing.wav")]) }
                await fulfillment(of: [started], timeout: 5)
                var opening: Task<Void, Never>?
                if navigation == .opened {
                    await model.open(folder)
                } else {
                    let listing = expectation(description: "Folder listing began")
                    await service.holdNextList { listing.fulfill() }
                    if navigate {
                        opening = Task { await model.open(folder) }
                    } else {
                        await service.releaseCopy()
                    }
                    await fulfillment(of: [listing], timeout: 5)
                    XCTAssertNil(model.failure, "The partial result must load before the error appears")
                }
                if navigate { await service.releaseCopy() } else { await service.releaseHeldList() }
                await copy.value
                XCTAssertEqual(model.failure?.operation, .copy)
                await service.releaseHeldList()
                await opening?.value
                let listings = await service.listings
                XCTAssertEqual(listings, [root.standardizedFileURL, (navigate ? child : root).standardizedFileURL])
                XCTAssertEqual(model.currentDirectory.standardizedFileURL, (navigate ? child : root).standardizedFileURL)
                let names = Set(model.directoryContents.map(\.name))
                XCTAssertEqual(names.intersection(urls.map(\.lastPathComponent)).count, navigate ? 0 : count)
            }
        }
    }

    func testCopyCancellationSurfacesTypedState() async {
        let viewModel = FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: SuspendedFileSystemService()
        )
        let operation = Task {
            await viewModel.copyImportedFiles([
                rootDirectory.appendingPathComponent("Source.mp3"),
            ])
        }

        await Task.yield()
        operation.cancel()
        await operation.value

        XCTAssertEqual(viewModel.failure?.operation, .copy)
        XCTAssertEqual(viewModel.failure?.isCancellation, true)
    }

    private func makeViewModel() -> FileManagerViewModel {
        FileManagerViewModel(
            rootDirectory: rootDirectory,
            service: FileSystemService(rootDirectory: rootDirectory)
        )
    }
}

private struct FailingFileSystemService: FileSystemServicing {
    func listDirectory(at _: URL) async throws -> [FileItem] {
        throw FileSystemServiceError.listFailed
    }

    func createDirectory(named _: String, in _: URL) async throws {
        throw FileSystemServiceError.createDirectoryFailed
    }

    func copyItems(at _: [URL], to _: URL) async throws {
        throw FileSystemServiceError.copyFailed
    }

    func deleteItems(at _: [URL]) async throws {
        throw FileSystemServiceError.deleteFailed
    }
}

private struct SuspendedFileSystemService: FileSystemServicing {
    func listDirectory(at _: URL) async throws -> [FileItem] {
        []
    }

    func createDirectory(named _: String, in _: URL) async throws {}

    func copyItems(at _: [URL], to _: URL) async throws {
        try await Task.sleep(for: .seconds(60))
    }

    func deleteItems(at _: [URL]) async throws {}
}

/// Lists the real folder, but can hold one listing until released.
private actor GatedListFileSystemService: FileSystemServicing {
    private let service: FileSystemService
    private(set) var listings: [URL] = []
    private var beforeFailure: (@Sendable () -> Void)?
    private var copyHeld = false

    func pauseBeforeCopyFailure(_ notify: @escaping @Sendable () -> Void) {
        beforeFailure = notify
        copyHeld = true
    }

    func releaseCopy() {
        copyHeld = false
    }

    private var holdsNextList = false
    private var heldList: CheckedContinuation<Void, Never>?
    private var holdObservers: [CheckedContinuation<Void, Never>] = []

    init(rootDirectory: URL) {
        service = FileSystemService(rootDirectory: rootDirectory)
    }

    private var listStarted: (@Sendable () -> Void)?

    func holdNextList(onStart: (@Sendable () -> Void)? = nil) {
        listStarted = onStart
        holdsNextList = true
    }

    func waitUntilHeld() async {
        guard heldList == nil else { return }
        await withCheckedContinuation { holdObservers.append($0) }
    }

    func releaseHeldList() {
        heldList?.resume()
        heldList = nil
    }

    func listDirectory(at directory: URL) async throws -> [FileItem] {
        listings.append(directory.standardizedFileURL)
        if holdsNextList {
            holdsNextList = false
            listStarted?()
            listStarted = nil
            await withCheckedContinuation { continuation in
                heldList = continuation
                holdObservers.forEach { $0.resume() }
                holdObservers = []
            }
        }
        try Task.checkCancellation()
        return try await service.listDirectory(at: directory)
    }

    func createDirectory(named name: String, in directory: URL) async throws {
        try await service.createDirectory(named: name, in: directory)
    }

    func copyItems(at sourceURLs: [URL], to directory: URL) async throws {
        if let beforeFailure {
            try await service.copyItems(at: Array(sourceURLs.dropLast()), to: directory)
            beforeFailure()
            let deadline = ContinuousClock.now + .seconds(5)
            while copyHeld && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertFalse(copyHeld, "Partial copy was not released before its deadline")
            throw FileSystemServiceError.copyFailed
        }

        try await service.copyItems(at: sourceURLs, to: directory)
    }

    func deleteItems(at urls: [URL]) async throws {
        try await service.deleteItems(at: urls)
    }
}

private struct LibraryOwnedFailureFileSystemService: FileSystemServicing {
    func listDirectory(at _: URL) async throws -> [FileItem] {
        []
    }

    func createDirectory(named _: String, in _: URL) async throws {}

    func copyItems(at _: [URL], to _: URL) async throws {}

    func deleteItems(at _: [URL]) async throws {
        throw FileSystemServiceError.libraryOwnedMedia
    }
}
