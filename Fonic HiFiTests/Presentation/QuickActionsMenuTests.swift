// Fonic HiFiTests/Presentation/QuickActionsMenuTests.swift
import Testing
@testable import Fonic_HiFi

@Suite("QuickActionAvailability Tests")
struct QuickActionAvailabilityTests {

    @Test("Read-only library disables import and playlist creation")
    func readOnlyDisablesMutations() {
        let availability = QuickActionAvailability(
            isReadOnly: true,
            isImporting: false,
            isSurpriseMeRunning: false
        )

        #expect(availability.isImportDisabled)
        #expect(availability.isCreatePlaylistDisabled)
        #expect(!availability.isSurpriseMeRunning)
    }

    @Test("Active import disables only import")
    func importingDisablesOnlyImport() {
        let availability = QuickActionAvailability(
            isReadOnly: false,
            isImporting: true,
            isSurpriseMeRunning: false
        )

        #expect(availability.isImportDisabled)
        #expect(!availability.isCreatePlaylistDisabled)
    }

    @Test("Surprise Me running state is exposed for the menu")
    func surpriseMeRunningExposed() {
        let availability = QuickActionAvailability(
            isReadOnly: false,
            isImporting: false,
            isSurpriseMeRunning: true
        )

        #expect(availability.isSurpriseMeRunning)
        #expect(!availability.isImportDisabled)
        #expect(!availability.isCreatePlaylistDisabled)
    }

    @Test("Contexts compare by availability, not by their action closure")
    func contextEqualityIgnoresTheActionClosure() {
        let idle = QuickActionAvailability(isReadOnly: false, isImporting: false, isSurpriseMeRunning: false)
        let importing = QuickActionAvailability(isReadOnly: false, isImporting: true, isSurpriseMeRunning: false)

        #expect(QuickActionsContext(availability: idle, select: { _ in }) == QuickActionsContext(availability: idle, select: { _ in }))
        #expect(QuickActionsContext(availability: idle, select: { _ in }) != QuickActionsContext(availability: importing, select: { _ in }))
    }
}
