//
//  ImportPresentationState.swift
//  Fonic HiFi
//
//  Deterministic presentation state for file-picker and import surfaces.
//

import Foundation

enum ImportPickerSurface: Equatable, Sendable {
    case fileSelection
    case fileManager

    var failureTitle: String {
        switch self {
        case .fileSelection:
            String(localized: "Unable to Select Files")
        case .fileManager:
            String(localized: "Unable to Import Files")
        }
    }

    var failureMessage: String {
        switch self {
        case .fileSelection:
            String(localized: "The file picker could not complete your selection. Try again.")
        case .fileManager:
            String(localized: "The file picker could not complete the import request. Try again.")
        }
    }
}

struct ImportPickerFailure: Identifiable, Equatable, Sendable {
    let surface: ImportPickerSurface

    var id: ImportPickerSurface {
        surface
    }

    var title: String {
        surface.failureTitle
    }

    var message: String {
        surface.failureMessage
    }
}

enum ImportPickerSelection: Equatable {
    case selected([URL])
    case failed(ImportPickerFailure)

    static func resolve(
        _ result: Result<[URL], Error>,
        surface: ImportPickerSurface
    ) -> Self {
        switch result {
        case let .success(urls):
            .selected(urls)
        case .failure:
            .failed(ImportPickerFailure(surface: surface))
        }
    }
}

enum ImportOverlayPhase: Equatable, Sendable {
    case idle
    case running
    case cancelling
    case completed(imported: Int, skipped: Int, failed: Int)
    case cancelled
    case noFilesFound
    case rejected(ImportRejectionReason)

    /// A running or cancelling import. It shows live progress with Cancel and
    /// never blocks tabs, the mini player, or playback.
    var isInProgress: Bool {
        switch self {
        case .running, .cancelling:
            true
        case .idle, .completed, .cancelled, .noFilesFound, .rejected:
            false
        }
    }

    /// An outcome that stays visible until the person acknowledges it. Only a
    /// clean completion dismisses itself; every other ending explains why.
    var requiresAcknowledgement: Bool {
        switch self {
        case let .completed(_, _, failed):
            failed > 0
        case .cancelled, .noFilesFound, .rejected:
            true
        case .idle, .running, .cancelling:
            false
        }
    }
}

/// Keeps a terminal session from reappearing after the user acknowledged it.
/// A new session ID always remains eligible to present, even when the service
/// still holds the previous terminal outcome.
struct ImportOverlayAcknowledgement: Equatable, Sendable {
    private(set) var acknowledgedSessionID: UUID?

    func visibleSessionID(for outcome: ImportSessionOutcome) -> UUID? {
        guard let sessionID = outcome.sessionID,
              sessionID != acknowledgedSessionID else { return nil }
        return sessionID
    }

    mutating func acknowledge(sessionID: UUID) {
        acknowledgedSessionID = sessionID
    }
}

struct ImportProgressPresentationState: Equatable {
    let progress: Double
    let filesProcessed: Int
    let totalFiles: Int
    let statusMessage: String
    let isImporting: Bool
    let isImportComplete: Bool
    let errors: [ImportError]
    let outcome: ImportSessionOutcome
    /// Discovery is still finding files, so `totalFiles` can still grow and
    /// `progress` is not yet meaningful.
    let isDiscovering: Bool

    @MainActor
    init(importService: LibraryImportService) {
        self.init(
            progress: importService.importProgress,
            filesProcessed: importService.filesProcessed,
            totalFiles: importService.totalFiles,
            statusMessage: importService.statusMessage,
            isImporting: importService.isImporting,
            isImportComplete: importService.isImportComplete,
            errors: importService.importErrors,
            outcome: importService.importOutcome,
            isDiscovering: importService.isDiscoveringFiles
        )
    }

    init(
        progress: Double,
        filesProcessed: Int,
        totalFiles: Int,
        statusMessage: String,
        isImporting: Bool,
        isImportComplete: Bool,
        errors: [ImportError],
        outcome: ImportSessionOutcome? = nil,
        isDiscovering: Bool = false
    ) {
        self.progress = progress
        self.filesProcessed = filesProcessed
        self.totalFiles = totalFiles
        self.statusMessage = statusMessage
        self.isImporting = isImporting
        self.isImportComplete = isImportComplete
        self.errors = errors
        self.isDiscovering = isDiscovering
        self.outcome = outcome ?? Self.legacyOutcome(
            statusMessage: statusMessage,
            totalFiles: totalFiles,
            isImporting: isImporting,
            isImportComplete: isImportComplete,
            errors: errors
        )
    }

    init(
        outcome: ImportSessionOutcome,
        progress: Double = 0,
        filesProcessed: Int = 0,
        totalFiles: Int = 0,
        statusMessage: String = "",
        errors: [ImportError] = []
    ) {
        self.init(
            progress: progress,
            filesProcessed: filesProcessed,
            totalFiles: totalFiles,
            statusMessage: statusMessage,
            isImporting: {
                if case .running = outcome { return true }
                if case .cancelling = outcome { return true }
                return false
            }(),
            isImportComplete: {
                if case .completed = outcome { return true }
                return false
            }(),
            errors: errors,
            outcome: outcome
        )
    }

    var failedFileCount: Int {
        errors.count
    }

    /// A determinate fraction needs a final total. While discovery runs the
    /// total keeps growing, so a bar would jump backward.
    var showsDeterminateProgress: Bool {
        !isDiscovering && totalFiles > 0
    }

    var phase: ImportOverlayPhase {
        switch outcome {
        case .idle:
            .idle
        case .running:
            .running
        case .cancelling:
            .cancelling
        case let .completed(_, imported, skipped, failed):
            .completed(imported: imported, skipped: skipped, failed: failed)
        case .cancelled:
            .cancelled
        case .noFilesFound:
            .noFilesFound
        case let .rejected(_, reason):
            .rejected(reason)
        }
    }

    /// Only a completed, error-free pipeline should dismiss hands-free.
    /// Cancellation and empty discovery remain visible so their status is not lost.
    var shouldAutoDismiss: Bool {
        guard case let .completed(_, _, _, failed) = outcome else { return false }
        return failed == 0
    }

    private static func legacyOutcome(
        statusMessage: String,
        totalFiles: Int,
        isImporting: Bool,
        isImportComplete: Bool,
        errors: [ImportError]
    ) -> ImportSessionOutcome {
        let sessionID = UUID()
        if isImporting {
            return .running(sessionID: sessionID)
        }
        if isImportComplete {
            return .completed(
                sessionID: sessionID,
                imported: max(0, totalFiles - errors.count),
                skipped: 0,
                failed: errors.count
            )
        }
        if statusMessage.localizedCaseInsensitiveContains("cancel") {
            return .cancelled(sessionID: sessionID)
        }
        if statusMessage.localizedCaseInsensitiveContains("no audio") {
            return .noFilesFound(sessionID: sessionID)
        }
        return .idle
    }
}
