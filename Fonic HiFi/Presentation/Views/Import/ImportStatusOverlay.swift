import SwiftUI

/// Import feedback shown as a compact floating surface along the bottom of a
/// tab's content, above the tab bar and mini player. A running import never
/// blocks tabs, navigation, or playback. An import that ends with something to
/// explain stays visible until the person acknowledges it.
@MainActor
struct ImportStatusOverlay: View {
    @EnvironmentObject private var importService: LibraryImportService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var titleFocused: Bool

    @Binding var acknowledgement: ImportOverlayAcknowledgement
    @State private var detailsPresented = false

    private var presentation: ImportProgressPresentationState {
        ImportProgressPresentationState(importService: importService)
    }

    private var visibleSessionID: UUID? {
        acknowledgement.visibleSessionID(for: presentation.outcome)
    }

    private var surfaceAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.standardFadeDuration)
    }

    var body: some View {
        // A persistent container, so insertion and removal of the surface
        // animate and the focus task runs even while nothing is shown.
        VStack(spacing: 0) {
            if visibleSessionID != nil {
                surface(for: presentation.phase)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(surfaceAnimation, value: visibleSessionID)
        .animation(surfaceAnimation, value: presentation.phase)
        // Re-run for the same session as it moves from running to a terminal
        // outcome; the session ID alone is intentionally stable throughout
        // the lifecycle.
        .task(id: importService.importOutcome) {
            focusTitleIfAcknowledgementIsNeeded()
        }
        .sheet(isPresented: $detailsPresented) {
            ImportErrorDetailsView(errors: importService.importErrors)
        }
    }

    private func surface(for phase: ImportOverlayPhase) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            summaryLayout {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.medium) {
                    statusIcon(for: phase)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                        Text(title(for: phase))
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($titleFocused)
                            .accessibilityIdentifier("ImportStatusOverlayTitle")

                        // Counts change in place: fixed-width digits keep the
                        // line from shifting, and the processed count rolls
                        // while Reduce Motion is off.
                        detail(for: phase)
                            .monospacedDigit()
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .contentTransition(
                                phase.isInProgress
                                    ? .numericText(value: Double(presentation.filesProcessed))
                                    : .interpolate
                            )
                            .animation(reduceMotion ? nil : .smooth, value: presentation.filesProcessed)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if phase.isInProgress {
                    cancelButton(isCancelling: phase == .cancelling)
                }
            }

            if phase.isInProgress {
                progressBar
            } else if phase.requiresAcknowledgement {
                acknowledgementButtons(showsDetails: showsDetails(for: phase))
            }
        }
        .padding(DesignTokens.Spacing.large)
        .frame(maxWidth: DesignTokens.ImportOverlay.maxWidth)
        .glassSurface(cornerRadius: DesignTokens.CornerRadius.xLarge)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .padding(.bottom, DesignTokens.Spacing.small)
        // Not modal: the rest of the app stays reachable while the surface
        // is visible.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ImportStatusOverlay")
    }

    /// Indeterminate until discovery has a final file count.
    @ViewBuilder
    private var progressBar: some View {
        if presentation.showsDeterminateProgress {
            ProgressView(value: presentation.progress)
                .accessibilityLabel(Text("Import progress"))
                // The bar glides between files instead of jumping.
                .animation(reduceMotion ? nil : .linear(duration: 0.25), value: presentation.progress)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
                .accessibilityLabel(Text("Import progress"))
        }
    }

    /// Text beside its action normally; stacked at accessibility sizes so
    /// neither the status nor the button truncates.
    private var summaryLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.medium))
            : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.medium))
    }

    @ViewBuilder
    private func statusIcon(for phase: ImportOverlayPhase) -> some View {
        switch phase {
        case let .completed(_, _, failed) where failed > 0:
            symbol("exclamationmark.triangle.fill", color: .orange)
        case .completed:
            symbol("checkmark.circle.fill", color: .green)
        case .cancelled:
            symbol("pause.circle.fill", color: .orange)
        case .noFilesFound:
            symbol("music.note.list", color: .secondary)
        case .rejected:
            symbol("lock.shield.fill", color: .orange)
        case .idle, .running, .cancelling:
            EmptyView()
        }
    }

    /// Each outcome has its own symbol shape, so the state never depends on
    /// color alone; the title carries it for VoiceOver.
    private func symbol(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(.title2)
            .foregroundStyle(color)
            .accessibilityHidden(true)
            // The glyph draws itself in when an outcome replaces the progress.
            // The surface's animation is nil with Reduce Motion, so then it
            // is simply there.
            .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.symbolEffect(.appear)))
    }

    private func cancelButton(isCancelling: Bool) -> some View {
        Button {
            importService.cancelImport()
        } label: {
            Text(isCancelling ? "Cancelling…" : "Cancel")
                .fontWeight(.semibold)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isCancelling)
        .accessibilityIdentifier("ImportStatusOverlayCancelButton")
    }

    private func acknowledgementButtons(showsDetails: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: DesignTokens.Spacing.small))
            : AnyLayout(HStackLayout(spacing: DesignTokens.Spacing.small))

        return layout {
            if showsDetails {
                Button("Details") {
                    detailsPresented = true
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("ImportStatusOverlayDetailsButton")
            }

            Button("Done") {
                acknowledgeCurrentSession()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("ImportStatusOverlayDoneButton")
        }
        .controlSize(.large)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func showsDetails(for phase: ImportOverlayPhase) -> Bool {
        switch phase {
        case let .completed(_, _, failed):
            failed > 0
        case .cancelled, .noFilesFound, .rejected:
            !importService.importErrors.isEmpty
        case .idle, .running, .cancelling:
            false
        }
    }

    private func title(for phase: ImportOverlayPhase) -> LocalizedStringResource {
        switch phase {
        case .idle, .running:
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
        }
    }

    private func detail(for phase: ImportOverlayPhase) -> Text {
        switch phase {
        case .idle, .running, .cancelling:
            if presentation.showsDeterminateProgress {
                Text(
                    "Processed \(presentation.filesProcessed) of \(presentation.totalFiles) files",
                    comment: "Import status progress count"
                )
            } else if presentation.totalFiles > 0 {
                Text(
                    "Found \(presentation.totalFiles) audio files so far",
                    comment: "Import status while discovery is still finding audio files"
                )
            } else {
                // Discovery has no file count yet; the service reports what it is doing.
                Text(verbatim: presentation.statusMessage)
            }
        case let .completed(imported, skipped, failed):
            Text(
                "\(imported) added, \(skipped) already in your library, \(failed) failed",
                comment: "Import status completion summary"
            )
        case .cancelled:
            Text("The import stopped before all selected files were processed.")
        case .noFilesFound:
            Text("No supported audio files were found in the selection.")
        case .rejected:
            Text(verbatim: presentation.statusMessage)
        }
    }

    /// Terminal outcomes that need a decision move VoiceOver focus to their
    /// title, like an alert would; progress is announced without moving focus.
    private func focusTitleIfAcknowledgementIsNeeded() {
        guard visibleSessionID != nil, presentation.phase.requiresAcknowledgement else { return }
        titleFocused = true
        AccessibilityNotification.LayoutChanged().post()
    }

    private func acknowledgeCurrentSession() {
        guard let sessionID = visibleSessionID else { return }
        acknowledgement.acknowledge(sessionID: sessionID)
        titleFocused = false
    }
}

/// Feedback that must happen once per import session, however many tabs host
/// the status surface: VoiceOver announcements, the setting-gated outcome
/// haptics, and hands-free dismissal of a clean completion.
@MainActor
private struct ImportStatusFeedbackModifier: ViewModifier {
    @EnvironmentObject private var importService: LibraryImportService
    @Binding var acknowledgement: ImportOverlayAcknowledgement

    /// The outcome already announced, so a task restarted by a presentation
    /// (such as Now Playing) does not repeat the announcement or haptic.
    @State private var announcedOutcome: ImportSessionOutcome?
    @State private var successCount = 0
    /// An import that ended with failures, was cancelled, or found nothing.
    @State private var attentionCount = 0
    /// An import that could not start.
    @State private var rejectionCount = 0

    func body(content: Content) -> some View {
        content
            .hapticFeedback(.success, trigger: successCount)
            .hapticFeedback(.warning, trigger: attentionCount)
            .hapticFeedback(.error, trigger: rejectionCount)
            .task(id: importService.importOutcome) {
                await respond(to: importService.importOutcome)
            }
    }

    private func respond(to outcome: ImportSessionOutcome) async {
        guard let sessionID = acknowledgement.visibleSessionID(for: outcome) else { return }
        let isNewOutcome = announcedOutcome != outcome
        announcedOutcome = outcome

        switch ImportProgressPresentationState(importService: importService).phase {
        case .running:
            guard isNewOutcome else { return }
            announce(String(localized: "Importing music", comment: "VoiceOver announcement when an import starts"))
        case .cancelling:
            guard isNewOutcome else { return }
            announce(String(localized: "Cancelling import", comment: "VoiceOver announcement after Cancel is chosen"))
        case let .completed(imported, _, failed) where failed == 0:
            if isNewOutcome {
                successCount &+= 1
                announce(
                    String(
                        localized: "Import complete, \(imported) tracks added",
                        comment: "VoiceOver import completion announcement"
                    ),
                    isUrgent: true
                )
            }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            acknowledgement.acknowledge(sessionID: sessionID)
        case .completed, .cancelled, .noFilesFound:
            // Outcomes that need acknowledgement move focus to the surface.
            if isNewOutcome {
                attentionCount &+= 1
            }
        case .rejected:
            if isNewOutcome {
                rejectionCount &+= 1
            }
        case .idle:
            break
        }
    }

    private func announce(_ message: String, isUrgent: Bool = false) {
        var announcement = AttributedString(message)
        if isUrgent {
            announcement.accessibilitySpeechAnnouncementPriority = .high
        }
        AccessibilityNotification.Announcement(announcement).post()
    }
}

extension View {
    /// Hosts the import status surface in a bar along the bottom of a tab's
    /// content. The bar insets that content's safe area, so the surface sits
    /// above the tab bar and mini player without covering them or the tab's
    /// own bottom controls.
    func importStatusBar(acknowledgement: Binding<ImportOverlayAcknowledgement>) -> some View {
        safeAreaBar(edge: .bottom, spacing: 0) {
            ImportStatusOverlay(acknowledgement: acknowledgement)
        }
    }

    /// Announces import progress and plays the success haptic once per
    /// session. Apply it once, above every tab that hosts `importStatusBar`.
    func importStatusFeedback(acknowledgement: Binding<ImportOverlayAcknowledgement>) -> some View {
        modifier(ImportStatusFeedbackModifier(acknowledgement: acknowledgement))
    }
}

#Preview {
    @Previewable @State var acknowledgement = ImportOverlayAcknowledgement()

    if let importService = DataManager.makePreviewImportService() {
        List(0 ..< 30, id: \.self) { index in
            Text(verbatim: "Row \(index)")
        }
        .importStatusBar(acknowledgement: $acknowledgement)
        .importStatusFeedback(acknowledgement: $acknowledgement)
        .importService(importService)
    } else {
        Text("Preview unavailable")
    }
}
