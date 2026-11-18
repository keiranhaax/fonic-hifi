//
//  AudioEnvironment.swift
//  Fonic HiFi
//
//  Created by Claude on 8/13/25.
//  Environment values for audio and data service dependency injection
//

import Combine
import SwiftUI

// MARK: - Data Manager Environment

/// Environment key for DataManager dependency injection
struct DataManagerKey: EnvironmentKey {
    static let defaultValue: DataManager? = nil
}

extension EnvironmentValues {
    /// Access to the data manager through environment
    var dataManager: DataManager? {
        get { self[DataManagerKey.self] }
        set { self[DataManagerKey.self] = newValue }
    }
}

// MARK: - Library Repository Environment

/// Environment key for LibraryRepository dependency injection
struct LibraryRepositoryKey: EnvironmentKey {
    static let defaultValue: LibraryRepository? = nil
}

private struct PerformanceMonitorKey: EnvironmentKey {
    static let defaultValue: (any PerformanceMonitoring)? = nil
}

extension EnvironmentValues {
    /// Access to the library repository through environment
    var libraryRepository: LibraryRepository? {
        get { self[LibraryRepositoryKey.self] }
        set { self[LibraryRepositoryKey.self] = newValue }
    }

    var performanceMonitor: (any PerformanceMonitoring)? {
        get { self[PerformanceMonitorKey.self] }
        set { self[PerformanceMonitorKey.self] = newValue }
    }
}

// MARK: - Artwork Service Environment

/// Environment key for ArtworkService dependency injection
struct ArtworkServiceKey: EnvironmentKey {
    static let defaultValue: ArtworkService? = nil
}

private struct ArtworkRevisionKey: EnvironmentKey {
    static let defaultValue: UInt64 = 0
}

extension EnvironmentValues {
    /// Access to the artwork service through environment
    var artworkService: ArtworkService? {
        get { self[ArtworkServiceKey.self] }
        set { self[ArtworkServiceKey.self] = newValue }
    }

    var artworkRevision: UInt64 {
        get { self[ArtworkRevisionKey.self] }
        set { self[ArtworkRevisionKey.self] = newValue }
    }
}

// MARK: - Launch Preparation

private struct LaunchPreparationCompleteKey: EnvironmentKey {
    /// Views outside the app root, such as previews, have nothing to wait for.
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether the launch has finished restoring the playback surface (the
    /// persisted queue or the most recent track), successfully or not.
    var isLaunchPreparationComplete: Bool {
        get { self[LaunchPreparationCompleteKey.self] }
        set { self[LaunchPreparationCompleteKey.self] = newValue }
    }
}

// MARK: - Library Revision

/// Counts library changes after the view appears, so a detail screen can key
/// its reload on them. The first value `libraryRevision` replays on
/// subscription is the state the screen already loaded, so it is skipped.
private struct LibraryChangeCounter: ViewModifier {
    @Environment(\.dataManager) private var dataManager
    @Binding var changes: Int

    func body(content: Content) -> some View {
        content.onReceive(publisher) { _ in
            changes &+= 1
        }
    }

    private var publisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else {
            return Empty(completeImmediately: false).eraseToAnyPublisher()
        }
        return dataManager.$libraryRevision
            .dropFirst()
            .eraseToAnyPublisher()
    }
}

extension View {
    /// Increments `changes` each time the library changes while the view is shown.
    func countingLibraryChanges(_ changes: Binding<Int>) -> some View {
        modifier(LibraryChangeCounter(changes: changes))
    }
}

// MARK: - Convenience Extensions

extension View {
    /// Injects the observable audio engine throughout the view hierarchy.
    func audioEngine(_ audioEngine: AudioEngineFacade) -> some View {
        environmentObject(audioEngine)
    }

    /// Injects the data manager into the environment
    func dataManager(_ dataManager: DataManager) -> some View {
        environment(\.dataManager, dataManager)
    }

    /// Injects an optional data manager into the environment
    func dataManager(_ dataManager: DataManager?) -> some View {
        environment(\.dataManager, dataManager)
    }

    /// Injects the observable import service throughout the view hierarchy.
    func importService(_ importService: LibraryImportService) -> some View {
        environmentObject(importService)
    }

    /// Injects the library repository into the environment
    func libraryRepository(_ repository: LibraryRepository?) -> some View {
        environment(\.libraryRepository, repository)
    }

    /// Injects the artwork service into the environment
    func artworkService(_ service: ArtworkService) -> some View {
        environment(\.artworkService, service)
    }

    /// Injects an optional artwork service into the environment
    func artworkService(_ service: ArtworkService?) -> some View {
        environment(\.artworkService, service)
    }
}
