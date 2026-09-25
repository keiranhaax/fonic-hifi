import SwiftUI
import UIKit

/// Root-hosted import feedback that remains visible while the user moves
/// between tabs, navigation pushes, and file-manager contexts.
@MainActor
struct ImportStatusOverlay: View {
    @EnvironmentObject private var importService: LibraryImportService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.themePalette) private var theme
    @AppStorage("enableHapticFeedback") private var hapticsEnabled = true
    @AccessibilityFocusState private var titleFocused: Bool

    @State private var acknowledgement = ImportOverlayAcknowledgement()
    @State private var detailsPresented = false
    @State private var terminalAnimation = 0

    private var presentation: ImportProgressPresentationState {
        ImportProgressPresentationState(importService: importService)
    }

    private var visibleSessionID: UUID? {
        acknowledgement.visibleSessionID(for: presentation.outcome)
    }

    var body: some View {
        Group {
            if visibleSessionID != nil {
                overlayContent
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
            }
        }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.standardFadeDuration),
            value: visibleSessionID
        )
        // Re-run for the same session as it moves from running to a terminal
        // outcome; the session ID alone is intentionally stable throughout
        // the lifecycle.
        .task(id: importService.importOutcome) {
            await handleSessionPresentation()
        }
        .onChange(of: importService.importOutcome) { _, _ in
            terminalAnimation &+= 1
        }
        .sheet(isPresented: $detailsPresented) {
            ImportErrorDetailsView(errors: importService.importErrors)
        }
    }

    private var overlayContent: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .accessibilityHidden(true)

            modalCard
        }
        .allowsHitTesting(true)
        // Keep the stable host identifier on the non-modal container. An
        // interactive card remains a modal accessibility element, which maps
        // to an Alert in UIKit's accessibility tree.
        .accessibilityIdentifier("ImportStatusOverlay")
    }

    @ViewBuilder
    private var modalCard: some View {
        switch presentation.phase {
        case .completed(_, _, 0):
            card
        default:
            card
                .accessibilityAddTraits(.isModal)
        }
    }

    private var card: some View {
        VStack(spacing: DesignTokens.ImportOverlay.contentSpacing) {
            statusIcon

            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityFocused($titleFocused)
                .accessibilityIdentifier("ImportStatusOverlayTitle")

            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)

            controls
        }
        .padding(DesignTokens.ImportOverlay.cardPadding)
        .frame(maxWidth: DesignTokens.ImportOverlay.maxWidth)
        .background(Color(uiColor: .systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.large, style: .continuous))
        .overlay {
            if differentiateWithoutColor {
                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.large, style: .continuous)
                    .strokeBorder(.secondary.opacity(0.7), lineWidth: 1)
            }
        }
        .shadow(color: .black.opacity(0.2), radius: 18, y: 8)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch presentation.phase {
        case .running, .cancelling:
            ZStack {
                ProgressView(value: presentation.progress)
                    .progressViewStyle(.circular)
                    .tint(theme.accent)
                    .scaleEffect(1.35)
                Text("\(presentation.filesProcessed)/\(presentation.totalFiles)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .transaction { transaction in
                        transaction.animation = reduceMotion ? nil : .easeInOut(duration: 0.2)
                    }
                    .accessibilityHidden(true)
            }
            .frame(width: 64, height: 64)
        case .completed:
            if reduceMotion {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56, weight: .medium))
                    .foregroundStyle(.green)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56, weight: .medium))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: terminalAnimation)
            }
        case .cancelled:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 56, weight: .medium))
                .foregroundStyle(.orange)
        case .noFilesFound:
            Image(systemName: "music.note.list")
                .font(.system(size: 52, weight: .medium))
                .foregroundStyle(.secondary)
        case .rejected:
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 52, weight: .medium))
                .foregroundStyle(.orange)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch presentation.phase {
        case .running, .cancelling:
            Button {
                importService.cancelImport()
            } label: {
                Text(presentation.phase == .cancelling ? "Cancelling…" : "Cancel")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(presentation.phase == .cancelling)
            .accessibilityIdentifier("ImportStatusOverlayCancelButton")
        case .completed(_, _, let failed) where failed > 0:
            terminalButtons(showDetails: true)
        case .completed:
            EmptyView()
        case .cancelled, .noFilesFound, .rejected:
            terminalButtons(showDetails: !importService.importErrors.isEmpty)
        case .idle:
            EmptyView()
        }
    }

    private func terminalButtons(showDetails: Bool) -> some View {
        VStack(spacing: DesignTokens.Spacing.small) {
            if showDetails {
                Button("Details") {
                    detailsPresented = true
                }
                .controlSize(.large)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("ImportStatusOverlayDetailsButton")
            }

            Button("Done") {
                acknowledgeCurrentSession()
            }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(theme.accent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("ImportStatusOverlayDoneButton")
        }
    }

    private var title: String {
        switch presentation.phase {
        case .running:
            "Importing Music"
        case .cancelling:
            "Cancelling Import"
        case let .completed(_, _, failed) where failed > 0:
            "Import Finished with Issues"
        case .completed:
            "Import Complete"
        case .cancelled:
            "Import Cancelled"
        case .noFilesFound:
            "No Audio Files Found"
        case .rejected:
            "Import Unavailable"
        case .idle:
            ""
        }
    }

    private var detail: String {
        switch presentation.phase {
        case .running, .cancelling:
            return String(
                localized: "Processed \(presentation.filesProcessed) of \(presentation.totalFiles) files",
                comment: "Import overlay progress count"
            )
        case let .completed(imported, skipped, failed):
            return String(
                localized: "\(imported) added, \(skipped) already in your library, \(failed) failed",
                comment: "Import overlay completion summary"
            )
        case .cancelled:
            return "The import stopped before all selected files were processed."
        case .noFilesFound:
            return "No supported audio files were found in the selection."
        case .rejected:
            return importService.statusMessage
        case .idle:
            return ""
        }
    }

    private func handleSessionPresentation() async {
        guard let sessionID = visibleSessionID else { return }
        switch presentation.phase {
        case .completed(let imported, _, let failed) where failed == 0:
            if hapticsEnabled {
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)
            }
            var announcement = AttributedString(
                String(localized: "Import complete, \(imported) tracks added", comment: "VoiceOver import completion announcement")
            )
            announcement.accessibilitySpeechAnnouncementPriority = .high
            AccessibilityNotification.Announcement(announcement).post()
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            acknowledge(sessionID: sessionID)
        case .running, .cancelling, .cancelled, .noFilesFound, .rejected, .completed:
            guard !Task.isCancelled else { return }
            titleFocused = true
            AccessibilityNotification.LayoutChanged().post()
        case .idle:
            break
        }
    }

    private func acknowledgeCurrentSession() {
        guard let sessionID = visibleSessionID else { return }
        acknowledge(sessionID: sessionID)
    }

    private func acknowledge(sessionID: UUID) {
        acknowledgement.acknowledge(sessionID: sessionID)
        titleFocused = false
    }
}

#Preview {
    if let importService = DataManager.makePreviewImportService() {
        ImportStatusOverlay()
            .importService(importService)
    } else {
        Text("Preview unavailable")
    }
}
