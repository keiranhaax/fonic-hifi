//
//  NowPlayingContent.swift
//  Fonic HiFi
//
//  Artwork-led Now Playing with a sharp sleeve and a soft continuation below it.
//  Used directly inside fullScreenCover's safeAreaInset for proper zoom transition.
//

import OSLog
import SwiftUI

@MainActor
struct NowPlayingContent: View {
    private let logger = Log.logger(.nowPlaying)
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager: DataManager?
    @Environment(\.libraryRepository) private var libraryRepository
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.themePalette) private var theme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(AppPreferenceKey.nowPlayingAnimations) private var animationEnabled = true

    let containerSize: CGSize
    let dismiss: () -> Void

    // UI State
    @State private var showingQueue = false
    @State private var trackDetailItem: TrackDetailItem?
    @State private var showSleepTimerSheet = false
    @State private var showingLyrics = false
    @State private var showingSignalPath = false
    @State private var playlistRequest: AddToPlaylistRequest?
    @State private var trackDetails: NowPlayingTrackDetails?
    @State private var showingFavoriteFailure = false
    /// Height of the drag indicator and header row, so immersive lyrics start below them.
    @State private var headerChromeHeight: CGFloat = 0
    @AccessibilityFocusState private var overflowMenuFocused: Bool

    // Haptic triggers, advanced by the tap that performs each action.
    @State private var favoriteFeedbackTrigger = 0
    @State private var playPauseFeedbackTrigger = 0
    @State private var skipFeedbackTrigger = 0
    @State private var playbackModeFeedbackTrigger = 0
    @State private var loopFeedbackTrigger = 0
    /// Advanced when a favorite is saved, so the heart bounces as it fills.
    @State private var favoriteBounceTrigger = 0
    /// Whether the sleeve cover sits at its smaller, paused size. Latched;
    /// see `sleeveRests(after:resting:)`.
    @State private var sleeveRests = false

    #if targetEnvironment(simulator)
    /// Simulator-only volume state. The simulator has no system volume service,
    /// so the volume row drives the engine mixer directly there; on device the
    /// system volume control owns volume and this storage is unused.
    @AppStorage("volume") private var simulatorVolumeStorage: Double = 1.0
    #endif

    /// Speeds offered by the overflow menu.
    static let playbackSpeedOptions: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var sleepTimerManager: SleepTimerManager {
        audioService.sleepTimerManager
    }

    private var playbackSpeed: Double {
        audioService.playbackRate
    }

    private var shuffleMode: QueueShuffleMode {
        audioService.queueManager.shuffleMode
    }

    private var repeatMode: QueueRepeatMode {
        audioService.queueManager.repeatMode
    }

    /// Persisted details for the track on screen; `nil` until they load or
    /// while they still describe the previous track.
    private var currentTrackDetails: NowPlayingTrackDetails? {
        guard let trackDetails, trackDetails.trackID == audioService.currentTrack?.id else { return nil }
        return trackDetails
    }

    private var isFavorite: Bool {
        currentTrackDetails?.isFavorite ?? audioService.currentTrack?.isFavorite ?? false
    }

    /// The library's lyrics, or the display copy's for a track the library
    /// does not store.
    private var currentLyrics: String? {
        currentTrackDetails?.lyrics ?? audioService.currentTrack?.lyrics
    }

    private var canChangeFavorite: Bool {
        audioService.currentTrack != nil && dataManager?.mutationPolicy == .normal
    }

    private var signalPathEligibility: SignalPathEligibility {
        let signalPath = audioService.diagnosticsStatus.signalPath
        return Self.signalPathEligibility(
            signalPath?.eligibility,
            measuredFor: signalPath?.trackID,
            currentTrackID: audioService.currentTrack?.id
        )
    }

    /// The verdict beside the quality pill, only while the snapshot was
    /// measured for the track on screen, the same check the pill makes; a
    /// snapshot still describing the previous track reads as unavailable.
    nonisolated static func signalPathEligibility(
        _ eligibility: SignalPathEligibility?,
        measuredFor snapshotTrackID: UUID?,
        currentTrackID: UUID?
    ) -> SignalPathEligibility {
        guard let eligibility, let currentTrackID, snapshotTrackID == currentTrackID else { return .unavailable }
        return eligibility
    }

    /// Artwork accent kept legible on the always-dark listening surface.
    private var accent: Color {
        theme.accentOnDarkSurface
    }

    static func transitionAnimation(reduceMotion: Bool, animationEnabled: Bool) -> Animation? {
        reduceMotion || !animationEnabled
            ? nil
            : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration)
    }

    private var motionEnabled: Bool {
        animationEnabled && !reduceMotion
    }

    private var transitionAnimation: Animation? {
        Self.transitionAnimation(reduceMotion: reduceMotion, animationEnabled: animationEnabled)
    }

    /// How far the sleeve cover shrinks while playback is paused.
    static let restingSleeveScale: CGFloat = 0.9

    /// Whether the sleeve cover rests at its smaller size after `state`. A
    /// pause rests it and playing audio restores it. Loading, buffering,
    /// seeking and stopping keep what it had, so a skip or a scrub, which
    /// pass through those states, does not pulse the cover.
    static func sleeveRests(after state: PlaybackState, resting: Bool) -> Bool {
        if state.isPaused { return true }
        if state.isPlaying { return false }
        return resting
    }

    private var sleeveAnimation: Animation? {
        guard motionEnabled else { return nil }
        return .spring(
            response: DesignTokens.Animation.springResponse,
            dampingFraction: DesignTokens.Animation.springDamping
        )
    }

    private var artworkSize: CGFloat {
        Self.adaptiveArtworkSize(
            for: containerSize,
            accessibilityText: dynamicTypeSize.isAccessibilitySize
        )
    }

    private var usesImmersiveArtwork: Bool {
        containerSize.width < 600 && containerSize.height > containerSize.width
            && !dynamicTypeSize.isAccessibilitySize
    }

    /// How far below the header the immersive header scrim fades out.
    static let headerScrimFadeLength: CGFloat = 90

    /// Space between the immersive cover and the track title.
    static let immersiveTitleGap: CGFloat = DesignTokens.Spacing.section

    var body: some View {
        playerLayout
        .frame(
            width: containerSize.width,
            height: containerSize.height,
            alignment: .top
        )
        .background {
            Color.black.ignoresSafeArea()
            // The immersive cover brings its own tinted backdrop.
            if !usesImmersiveArtwork, !reduceTransparency {
                LinearGradient(
                    colors: [theme.dominant.opacity(0.25), .clear],
                    startPoint: .top,
                    endPoint: .center
                )
                .ignoresSafeArea()
            }
        }
        // The listening surface stays dark even when the surrounding library is light.
        .environment(\.colorScheme, .dark)
        .playbackErrorOverlay(
            audioService.playbackError,
            accessibilityIdentifier: "NowPlayingPlaybackErrorBanner",
            dismiss: { id in audioService.dismissPlaybackControlError(id: id) }
        )
        // Haptics sit here, outside the ViewThatFits levels that build the
        // controls more than once. Transport feedback matches the mini
        // player: a medium impact for play/pause and a light one for
        // skipping. Shuffle and repeat change a setting, so they tick like a
        // selection. Each A-B loop tap (point A, point B, clear) and each
        // favorite tap gets one light impact.
        .hapticFeedback(.impact(weight: .medium), trigger: playPauseFeedbackTrigger)
        .hapticFeedback(.impact(weight: .light), trigger: skipFeedbackTrigger)
        .hapticFeedback(.selection, trigger: playbackModeFeedbackTrigger)
        .hapticFeedback(.impact(weight: .light), trigger: loopFeedbackTrigger)
        .hapticFeedback(.impact(weight: .light), trigger: favoriteFeedbackTrigger)
        .onChange(
            of: [audioService.currentState.isPaused, audioService.isPlaying],
            initial: true
        ) { previous, current in
            let rests = Self.sleeveRests(after: audioService.currentState, resting: sleeveRests)
            guard rests != sleeveRests else { return }
            // The first reading sets the size the player opens with, unanimated.
            withAnimation(previous == current ? nil : sleeveAnimation) {
                sleeveRests = rests
            }
        }
        .onChange(of: showingLyrics) { wasShowing, isShowing in
            logger.info("Lyrics toggled: \(isShowing, privacy: .public)")
            if wasShowing, !isShowing {
                overflowMenuFocused = true
            }
        }
        // Lyrics belong to one track: a new track starts with them closed.
        .onChange(of: audioService.currentTrack?.id) { _, _ in
            showingLyrics = false
        }
        .task(id: audioService.currentTrack?.id) {
            await loadTrackDetails()
        }
        .alert("Couldn't Update Favorite", isPresented: $showingFavoriteFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your change wasn't saved. Try again.")
        }
        .sheet(item: $trackDetailItem) { item in
            NavigationStack {
                if let entity = item.entity {
                    TrackDetailView(track: entity)
                } else {
                    TrackDetailView(track: item.track)
                }
            }
            .nowPlayingSheetAppearance()
        }
        .sheet(item: $playlistRequest) { request in
            AddToPlaylistSheet(trackIDs: request.trackIDs)
                .nowPlayingSheetAppearance()
        }
        .sheet(isPresented: $showSleepTimerSheet) {
            SleepTimerSheet(
                timerManager: sleepTimerManager,
                startTimer: { seconds, fadeOutDuration in
                    await audioService.startSleepTimer(
                        seconds: seconds,
                        fadeOutDuration: fadeOutDuration
                    )
                }
            )
            .presentationDetents([.medium, .large])
            // Opaque, so the play button's glow does not show through the
            // half-height sheet behind the preset rows.
            .presentationBackground(.background)
            .nowPlayingSheetAppearance()
        }
        .sheet(isPresented: $showingQueue) {
            QueueView()
                .nowPlayingSheetAppearance()
        }
        .sheet(isPresented: $showingSignalPath) {
            NavigationStack {
                SignalPathView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                showingSignalPath = false
                            }
                        }
                    }
            }
            .nowPlayingSheetAppearance()
        }
        .accessibilityAction(.escape) {
            // Back out one level: close lyrics before leaving Now Playing.
            if showingLyrics {
                showingLyrics = false
            } else {
                dismiss()
            }
        }
    }

    static func adaptiveArtworkSize(
        for containerSize: CGSize,
        accessibilityText: Bool
    ) -> CGFloat {
        let horizontalLimit = max(
            0,
            containerSize.width - (DesignTokens.Spacing.medium * 2)
        )
        let verticalFraction = accessibilityText ? 0.28 : 0.5
        let verticalLimit = containerSize.height * verticalFraction
        let minimumSize = min(120, horizontalLimit)
        return max(minimumSize, min(horizontalLimit, verticalLimit, 448))
    }

    static func playbackModeVisualState(
        isActive: Bool,
        differentiateWithoutColor: Bool
    ) -> PlaybackModeVisualState {
        PlaybackModeVisualState(
            showsBadge: isActive,
            showsOutline: isActive || differentiateWithoutColor,
            outlineWidth: isActive ? 2 : 1
        )
    }

    /// How strongly the immersive cover is dimmed behind lyrics. Reduce
    /// Transparency hides the cover completely.
    static func lyricsScrimOpacity(reduceTransparency: Bool) -> Double {
        reduceTransparency ? 1 : 0.72
    }

    /// Playback speed as a locale-formatted multiplier, such as "1.25×".
    static func formatSpeed(
        _ speed: Double,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> String {
        let multiplier = speed.formatted(
            .number
                .precision(.fractionLength(0 ... 2))
                .locale(locale)
        )
        return String(
            localized: "\(multiplier)×",
            bundle: bundle,
            locale: locale,
            comment: "Playback speed multiplier. The placeholder is a locale-formatted number."
        )
    }

    /// Remaining sleep-timer time in whole minutes, rounded up so the final
    /// minute reads "1m", with hours and minutes when longer than an hour.
    static func formatTimerBadge(_ seconds: Int, locale: Locale = .current) -> String {
        let minutes = (max(0, seconds) + 59) / 60
        return Duration.seconds(minutes * 60).formatted(
            Duration.UnitsFormatStyle(
                allowedUnits: [.hours, .minutes],
                width: .narrow
            ).locale(locale)
        )
    }

    /// The immersive layout draws the cover from the top of the screen, behind
    /// the status bar and the header, which stays in the safe area above it.
    /// The other layouts keep the header above the content.
    @ViewBuilder
    private var playerLayout: some View {
        if usesImmersiveArtwork {
            ZStack(alignment: .top) {
                GeometryReader { canvas in
                    // The canvas ignores only the top safe area, so the height
                    // it gains over the player is the top inset. The proxy's
                    // own safeAreaInsets reads 0 here.
                    let topInset = max(0, canvas.size.height - containerSize.height)
                    immersivePlaybackContent(in: canvas, topInset: topInset)
                        // Fixed, so it also protects the header over content
                        // that scrolls under it.
                        .overlay(alignment: .top) {
                            immersiveHeaderScrim(topInset: topInset)
                        }
                }
                .ignoresSafeArea(.container, edges: .top)

                headerChrome
                    // Taps between the header controls stay with the header
                    // instead of reaching the cover's track details behind it.
                    .contentShape(.rect)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerChromeHeight = $0 }
            }
        } else {
            VStack(spacing: 0) {
                headerChrome

                adaptivePlaybackContent
            }
        }
    }

    /// Keeps the status bar and the header legible over light covers: darkest
    /// at the top, still dark at the header's bottom edge, clear a little
    /// below it. A plain gradient over the cover, under the header.
    private func immersiveHeaderScrim(topInset: CGFloat) -> some View {
        let headerBottom = topInset + headerChromeHeight
        let height = headerBottom + Self.headerScrimFadeLength
        return LinearGradient(
            stops: [
                .init(color: .black.opacity(0.7), location: 0),
                .init(color: .black.opacity(0.42), location: headerBottom / height),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Last in accessibility order in every layout, so the header controls
    /// are the topmost elements where they overlap the cover and the player's
    /// layers; VoiceOver reaches them after the player content.
    private var headerChrome: some View {
        VStack(spacing: 0) {
            dragIndicator

            headerBar
                .padding(.horizontal, DesignTokens.Spacing.xLarge)
        }
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(-1)
    }

    /// The immersive player on a canvas that starts at the top of the screen.
    /// When it does not fit, the cover scrolls with the controls.
    private func immersivePlaybackContent(in canvas: GeometryProxy, topInset: CGFloat) -> some View {
        let canvasHeight = canvas.size.height
        return ViewThatFits(in: .vertical) {
            immersiveColumn(canvasHeight: canvasHeight, topInset: topInset)

            ScrollView {
                immersiveColumn(canvasHeight: canvasHeight, topInset: topInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            // Keeps the scroll view from insetting its content below the
            // status bar, so the cover starts at the top here too.
            .ignoresSafeArea(.container, edges: .top)
            .accessibilityIdentifier("NowPlayingScrollableContent")
        }
        .frame(width: canvas.size.width, height: canvasHeight, alignment: .top)
    }

    private func immersiveColumn(canvasHeight: CGFloat, topInset: CGFloat) -> some View {
        VStack(spacing: Self.immersiveTitleGap) {
            immersiveArtworkRegion(canvasHeight: canvasHeight, topInset: topInset)

            controlsColumn
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, DesignTokens.Spacing.large)
    }

    @ViewBuilder
    private var adaptivePlaybackContent: some View {
        if dynamicTypeSize.isAccessibilitySize {
            scrollingPlaybackContent
        } else {
            ViewThatFits(in: .vertical) {
                // Offered the whole height, so the gaps between the controls
                // can take up what the controls leave over.
                playbackContent

                scrollingPlaybackContent
            }
        }
    }

    private var scrollingPlaybackContent: some View {
        ScrollView {
            playbackContent
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("NowPlayingScrollableContent")
    }

    private var playbackContent: some View {
        VStack(spacing: DesignTokens.Spacing.large) {
            artworkRegion

            controlsColumn
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, DesignTokens.Spacing.large)
    }

    /// Track details, scrubber, transport and volume. Every control keeps its
    /// natural height. Spare height goes in equal shares to the three gaps
    /// between them, so the controls spread instead of pooling under the
    /// volume. The bottom margin keeps only its fixed padding: the player's
    /// canvas already ends above the home-indicator area.
    private var controlsColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                trackInfoView
                signalPathBadge()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)

            spareHeightGap

            progressView
                .padding(.top, DesignTokens.Spacing.small)
                .fixedSize(horizontal: false, vertical: true)

            spareHeightGap

            playbackControlsView
                .padding(.vertical, Self.transportGapMinimum)
                .fixedSize(horizontal: false, vertical: true)

            spareHeightGap

            volumeView
                .padding(.top, DesignTokens.Spacing.large)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Spacing.xLarge)
        .frame(maxWidth: 520)
    }

    /// Smallest gap on each side of the transport row.
    static let transportGapMinimum: CGFloat = DesignTokens.Spacing.xSmall
    /// The most spare height each gap in the controls column takes.
    static let spareGapMaximum: CGFloat = 36

    /// An equal share of the player's spare height, and nothing inside the
    /// scroll view. Fixed spacing sits on the controls themselves, so every
    /// gap grows by the same amount.
    private var spareHeightGap: some View {
        Color.clear
            .frame(minHeight: 0, idealHeight: 0, maxHeight: Self.spareGapMaximum)
            .accessibilityHidden(true)
    }

    // MARK: - Drag Indicator

    private var dragIndicator: some View {
        Capsule()
            .fill(.primary.secondary)
            .frame(width: 35, height: 3)
            .padding(.top, DesignTokens.Spacing.small)
            .padding(.bottom, DesignTokens.Spacing.xSmall)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.small) {
                dismissButton
                    .frame(width: 88 + DesignTokens.Spacing.small, alignment: .leading)
                Spacer(minLength: DesignTokens.Spacing.small)
                nowPlayingTitle
                    .fixedSize()
                Spacer(minLength: DesignTokens.Spacing.small)
                trailingHeaderControls
            }

            VStack(spacing: 0) {
                HStack(spacing: DesignTokens.Spacing.small) {
                    dismissButton
                    Spacer()
                    trailingHeaderControls
                }
                nowPlayingTitle
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xSmall)
    }

    private var dismissButton: some View {
        Button(action: dismiss) {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
        .accessibilityLabel("Dismiss Now Playing")
        .accessibilityIdentifier("DismissNowPlayingButton")
    }

    private var trailingHeaderControls: some View {
        HStack(spacing: DesignTokens.Spacing.small) {
            Button {
                showingQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape([.interaction, .accessibility], .rect)
            .accessibilityLabel("Show queue")

            AirPlayRouteButton(activeTint: accent)
                .frame(width: 44, height: 44)
        }
    }

    private var nowPlayingTitle: some View {
        Text("Now Playing")
            .font(.headline)
            .fontWeight(.medium)
            .foregroundStyle(.white)
    }

    // MARK: - Overflow Menu

    private func hasActiveOverflowFeatures(sleepTimerActive: Bool) -> Bool {
        sleepTimerActive || playbackSpeed != 1.0 || showingLyrics
    }

    private func overflowMenuAccessibilityLabel(sleepTimerActive: Bool) -> String {
        var activeItems: [String] = []
        if sleepTimerActive {
            activeItems.append(String(localized: "Sleep timer active"))
        }
        if playbackSpeed != 1.0 {
            let speed = Self.formatSpeed(playbackSpeed, locale: locale)
            activeItems.append(String(localized: "Speed \(speed)"))
        }
        if showingLyrics {
            activeItems.append(String(localized: "Lyrics showing"))
        }
        guard !activeItems.isEmpty else { return String(localized: "More options") }
        let summary = activeItems.joined(separator: ", ")
        return String(localized: "More options: \(summary)")
    }

    /// Selecting a speed hands it to the audio engine; the menu reflects
    /// whatever rate the engine reports back.
    private var playbackSpeedSelection: Binding<Double> {
        Binding(
            get: { playbackSpeed },
            set: { speed in
                Task {
                    await audioService.updatePlaybackRate(speed)
                }
            }
        )
    }

    /// The sleep timer is observed only by this menu, so its per-second ticks
    /// re-render the menu rather than the facade and every view observing it.
    private var overflowMenu: some View {
        SleepTimerObservingView(timerManager: sleepTimerManager) { timer in
            overflowMenu(
                sleepTimerActive: timer.isActive,
                sleepTimerRemainingSeconds: timer.remainingSeconds
            )
        }
    }

    private func overflowMenu(
        sleepTimerActive: Bool,
        sleepTimerRemainingSeconds: Int
    ) -> some View {
        Menu {
            // Actions on this track first, then the playback settings. The
            // order is fixed, so it does not flip with the menu's position.
            Button {
                guard let track = audioService.currentTrack else { return }
                playlistRequest = AddToPlaylistRequest(trackIDs: [track.id])
            } label: {
                Label("Add to Playlist…", systemImage: "music.note.list")
            }
            .disabled(audioService.currentTrack == nil || dataManager?.mutationPolicy != .normal)

            Toggle(isOn: $showingLyrics) {
                Label("Lyrics", systemImage: "text.quote")
            }
            // Lyrics that are already showing can always be turned off.
            .disabled(!hasLyrics && !showingLyrics)

            Button {
                showTrackInfo()
            } label: {
                Label("Track Info", systemImage: "info.circle")
            }

            Divider()

            Picker(selection: playbackSpeedSelection) {
                ForEach(Self.playbackSpeedOptions, id: \.self) { speed in
                    Text(Self.formatSpeed(speed, locale: locale))
                        .tag(speed)
                }
            } label: {
                Label("Playback Speed", systemImage: "speedometer")
            }
            .pickerStyle(.menu)

            Button {
                showSleepTimerSheet = true
            } label: {
                Label {
                    Text("Sleep Timer")
                    if sleepTimerActive {
                        Text(Self.formatTimerBadge(sleepTimerRemainingSeconds, locale: locale))
                    }
                } icon: {
                    Image(systemName: sleepTimerActive ? "moon.zzz.fill" : "moon.zzz")
                }
            }

            Button {
                showingSignalPath = true
            } label: {
                Label("Signal Path", systemImage: "waveform.path.ecg")
            }
        } label: {
            let hasActiveFeatures = hasActiveOverflowFeatures(sleepTimerActive: sleepTimerActive)
            // The filled glyph marks active options without relying on color.
            Image(systemName: hasActiveFeatures ? "ellipsis.circle.fill" : "ellipsis.circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(hasActiveFeatures ? accent : .white)
                .contentShape(.rect)
                .frame(width: 44, height: 44)
        }
        .menuOrder(.fixed)
        .accessibilityFocused($overflowMenuFocused)
        .accessibilityLabel(overflowMenuAccessibilityLabel(sleepTimerActive: sleepTimerActive))
    }

    // MARK: - Album Artwork and Lyrics

    /// Lyrics replace the artwork in place, so the track details, transport,
    /// and volume below keep their positions and stay available.
    private var artworkRegion: some View {
        ZStack {
            // The sleeve is hidden rather than removed, so the cover does not
            // reload when lyrics close.
            albumArtworkView
                .opacity(showingLyrics ? 0 : 1)
                .allowsHitTesting(!showingLyrics)
                .accessibilityHidden(showingLyrics)

            if showingLyrics {
                LyricsView(
                    lyrics: currentLyrics,
                    isPresented: $showingLyrics
                )
                // A fresh panel per track, so its scroll position starts at the top.
                .id(audioService.currentTrack?.id)
                .frame(width: lyricsRegionSize.width, height: lyricsRegionSize.height)
                .transition(.opacity)
            }
        }
        .animation(transitionAnimation, value: showingLyrics)
    }

    private var lyricsRegionSize: CGSize {
        // Use the full content column for reading; accessibility text sizes
        // scroll the whole player, so they also get more height.
        let columnWidth = min(max(0, containerSize.width - DesignTokens.Spacing.xLarge * 2), 520)
        let height = dynamicTypeSize.isAccessibilitySize
            ? max(artworkSize, containerSize.height * 0.45)
            : artworkSize
        return CGSize(width: max(artworkSize, columnWidth), height: height)
    }

    /// The immersive cover: the whole cover in a square as wide as the screen,
    /// from its top edge, under the header. The track-details action covers
    /// the square; lyrics take its place below the header and read on the
    /// dimmed cover. The action is left out while lyrics show, so VoiceOver
    /// does not find it behind them.
    private func immersiveArtworkRegion(canvasHeight: CGFloat, topInset: CGFloat) -> some View {
        let side = containerSize.width
        // Below the header's measured bottom edge in the canvas, so the
        // lyrics' close button never lies under the header controls.
        let lyricsTop = min(side, topInset + headerChromeHeight + DesignTokens.Spacing.small)
        return ZStack(alignment: .top) {
            MorphableArtwork(
                size: side,
                style: .immersive,
                animation: transitionAnimation,
                canvasHeight: canvasHeight
            )
            .overlay(alignment: .top) {
                // Lyrics read on the dimmed cover instead of on a glass panel.
                Color.black
                    .opacity(showingLyrics ? Self.lyricsScrimOpacity(reduceTransparency: reduceTransparency) : 0)
                    .frame(height: canvasHeight)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            if showingLyrics {
                LyricsView(
                    lyrics: currentLyrics,
                    isPresented: $showingLyrics
                )
                // A fresh panel per track, so its scroll position starts at the top.
                .id(audioService.currentTrack?.id)
                .padding(.horizontal, DesignTokens.Spacing.xLarge)
                .frame(width: side, height: side - lyricsTop)
                .padding(.top, lyricsTop)
                .transition(.opacity)
            } else {
                albumArtworkView
            }
        }
        .frame(width: side, height: side, alignment: .top)
        .animation(transitionAnimation, value: showingLyrics)
    }

    private var albumArtworkView: some View {
        Button {
            showTrackInfo()
        } label: {
            if usesImmersiveArtwork {
                // The cover is drawn under this square, which carries its action.
                Color.clear
                    .frame(width: containerSize.width, height: containerSize.width)
                    .contentShape(.rect)
            } else {
                MorphableArtwork(
                    size: artworkSize,
                    style: .sleeve,
                    animation: transitionAnimation
                )
                // The sleeve settles back a little while paused. Full size
                // with Reduce Motion or the animations setting off.
                .scaleEffect(sleeveRests && motionEnabled ? Self.restingSleeveScale : 1)
            }
        }
        .buttonStyle(.plain)
        .contentShape([.interaction, .accessibility], .rect(cornerRadius: DesignTokens.CornerRadius.medium))
        .disabled(audioService.currentTrack == nil)
        .accessibilityLabel(
            audioService.currentTrack.map { String(localized: "Track information for \($0.title)") }
                ?? String(localized: "Track information")
        )
        .accessibilityHint("Shows details for the current track")
        .accessibilityIdentifier("NowPlayingArtwork")
    }

    // MARK: - Track Info

    private var trackInfoView: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.small))
            : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.medium))

        return layout {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                Text(audioService.currentTrack?.title ?? String(localized: "Not Playing"))
                    .font(.title2.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white)
                    .contentTransition(motionEnabled ? .opacity : .identity)
                    .accessibilityIdentifier("NowPlayingTrackTitle")

                Text(audioService.currentTrack?.artist ?? String(localized: "No Artist"))
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(motionEnabled ? .opacity : .identity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(transitionAnimation, value: audioService.currentTrack?.id)

            HStack(spacing: DesignTokens.Spacing.small) {
                Button {
                    toggleFavorite()
                } label: {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(isFavorite ? accent : .white)
                        .contentTransition(motionEnabled ? .symbolEffect(.replace) : .identity)
                        // Marks a saved favorite. Removing one only swaps the glyph.
                        .symbolEffect(.bounce, value: favoriteBounceTrigger)
                        .animation(transitionAnimation, value: isFavorite)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
                .disabled(!canChangeFavorite)
                .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")

                overflowMenu
            }
            .frame(
                maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                alignment: .trailing
            )
        }
    }

    private func signalPathBadge() -> some View {
        let readout = TechnicalReadout(
            currentTrack: audioService.currentTrack.map { PlayableTrackSnapshot(track: $0) },
            signalPath: audioService.diagnosticsStatus.signalPath
        )
        return SignalPathBadge(
            eligibility: signalPathEligibility,
            technicalReadout: readout.string(locale: locale),
            losslessTier: readout.losslessTier,
            action: { showingSignalPath = true }
        )
    }

    // MARK: - Progress View

    private var progressView: some View {
        PlaybackProgressSection(
            progressStore: audioService.progressStore,
            abLoopState: audioService.abLoopState,
            trackDuration: audioService.currentTrack?.duration ?? 0,
            resumePosition: audioService.pendingResumePosition,
            currentEntryID: audioService.queueState.currentTrack?.entryID,
            currentTrackID: audioService.currentTrack?.id,
            reduceMotion: !motionEnabled,
            accent: accent,
            onSeek: { time, entryID, trackID in
                try await audioService.seek(to: time, expectedEntryID: entryID, expectedTrackID: trackID)
            },
            onSeekFailure: { error in
                audioService.reportPlaybackControlError(error)
            },
            onLoopTap: handleLoopTap
        )
    }

    // MARK: - Playback Controls

    private var playbackControlsView: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.small) {
                shuffleButton
                Spacer(minLength: 0)
                previousButton
                Spacer(minLength: 0)
                playPauseButton
                Spacer(minLength: 0)
                nextButton
                Spacer(minLength: 0)
                repeatButton
            }

            VStack(spacing: DesignTokens.Spacing.small) {
                HStack(spacing: DesignTokens.Spacing.section) {
                    previousButton
                    playPauseButton
                    nextButton
                }

                HStack(spacing: DesignTokens.Spacing.section) {
                    shuffleButton
                    repeatButton
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 68)
    }

    private var shuffleButton: some View {
        Button(action: toggleShuffle) {
            playbackModeIcon(
                systemName: "shuffle",
                isActive: shuffleMode.isActive
            )
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel("Shuffle")
        .accessibilityValue(shuffleMode.isActive ? "On" : "Off")
        .accessibilityIdentifier("ShuffleButton")
    }

    private var previousButton: some View {
        Button(action: playPrevious) {
            Image(systemName: "backward.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel("Previous track")
    }

    private var playPauseButton: some View {
        Button(action: togglePlayPause) {
            ZStack {
                Circle()
                    .fill(accent)
                    .shadow(color: accent.opacity(0.3), radius: 6, x: 0, y: 2)
                Image(systemName: audioService.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(ThemePalette.readableForeground(on: accent))
                    .contentTransition(motionEnabled ? .symbolEffect(.replace) : .identity)
                    .animation(transitionAnimation, value: audioService.isPlaying)
            }
            .frame(width: 68, height: 68)
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel(audioService.isPlaying ? "Pause" : "Play")
        .accessibilityIdentifier("NowPlayingPlayPauseButton")
    }

    private var nextButton: some View {
        Button(action: playNext) {
            Image(systemName: "forward.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel("Next track")
    }

    private var repeatButton: some View {
        Button(action: cycleRepeatMode) {
            playbackModeIcon(
                systemName: repeatModeIcon,
                isActive: repeatMode != .none
            )
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel("Repeat")
        .accessibilityValue(repeatModeAccessibilityValue)
        .accessibilityIdentifier("RepeatButton")
    }

    private func playbackModeIcon(systemName: String, isActive: Bool) -> some View {
        let visualState = Self.playbackModeVisualState(
            isActive: isActive,
            differentiateWithoutColor: differentiateWithoutColor
        )

        return ZStack(alignment: .topTrailing) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.6))
                .contentTransition(motionEnabled ? .symbolEffect(.replace) : .identity)

            if visualState.showsBadge {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black, .white)
                    .offset(x: 7, y: -7)
                    .accessibilityHidden(true)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .frame(width: 44, height: 44)
        .background {
            if visualState.showsOutline {
                Circle()
                    .strokeBorder(
                        .white.opacity(isActive ? 0.9 : 0.45),
                        lineWidth: visualState.outlineWidth
                    )
                    .padding(4)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        // Turning a mode on or off animates its badge, outline and tint.
        // Repeat keeps all three between "all" and "one", where only the
        // glyph changes.
        .animation(transitionAnimation, value: isActive)
        .animation(transitionAnimation, value: systemName)
    }

    // MARK: - Volume View

    private var volumeView: some View {
        HStack(spacing: DesignTokens.Spacing.medium) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            #if targetEnvironment(simulator)
            // The simulator has no system volume service, so MPVolumeView
            // exposes no slider there. Drive the engine mixer directly instead.
            Slider(
                value: Binding(
                    get: { simulatorVolumeStorage },
                    set: { newValue in
                        simulatorVolumeStorage = newValue
                        Task {
                            await audioService.setVolume(Float(newValue))
                        }
                    }
                ),
                in: 0 ... 1
            )
            .tint(accent)
            .accessibilityLabel("Playback Volume")
            .accessibilityValue("\(Int((simulatorVolumeStorage * 100).rounded())) percent")
            #else
            // System volume, not the engine mixer: it tracks hardware-button
            // changes bidirectionally and keeps digital gain at unity.
            SystemVolumeSlider(tint: accent)
            #endif

            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PlaybackVolumeControl")
    }

    // MARK: - Helpers

    private var repeatModeIcon: String {
        switch repeatMode {
        case .none: "repeat"
        case .all: "repeat"
        case .one: "repeat.1"
        }
    }

    private var repeatModeAccessibilityValue: String {
        switch repeatMode {
        case .none: String(localized: "Off", comment: "Repeat mode value: no repeat")
        case .all: String(localized: "All", comment: "Repeat mode value: repeat the queue")
        case .one: String(localized: "One", comment: "Repeat mode value: repeat the current track")
        }
    }

    private var hasLyrics: Bool {
        guard let lyrics = currentLyrics else { return false }
        return !lyrics.isEmpty
    }

    // MARK: - Track Details

    /// Reads the playing track's stored lyrics, catalog fields and favorite.
    /// Runs again for every new track; a read that finishes after the track
    /// changed is dropped.
    private func loadTrackDetails() async {
        guard let trackID = audioService.currentTrack?.id,
              let repository = libraryRepository ?? dataManager?.makeLibraryRepository()
        else {
            trackDetails = nil
            return
        }
        do {
            let details = try await NowPlayingTrackDetails.load(trackID: trackID, from: repository)
            guard !Task.isCancelled, audioService.currentTrack?.id == trackID else { return }
            trackDetails = details
        } catch is CancellationError {
            return
        } catch {
            // The display copy stays on screen; nothing the listener did failed.
            logger.error("Track details could not be loaded: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func showTrackInfo() {
        guard let track = audioService.currentTrack else { return }
        trackDetailItem = TrackDetailItem(track: track, entity: currentTrackDetails?.track)
    }

    // MARK: - A-B Loop Helpers

    private func handleLoopTap() {
        loopFeedbackTrigger += 1
        if audioService.abLoopState.isEnabled {
            audioService.clearLoop()
        } else if audioService.abLoopState.pointA != nil {
            Task { await audioService.setLoopPointB() }
        } else {
            Task { await audioService.setLoopPointA() }
        }
    }

    // MARK: - Actions

    private func togglePlayPause() {
        playPauseFeedbackTrigger += 1

        // Diagnostic logging for debugging controls issue
        let serviceID = String(describing: ObjectIdentifier(audioService))
        logger.debug("""
        togglePlayPause called
        - audioService ID: \(serviceID, privacy: .private(mask: .hash))
        - isReady: \(audioService.isReady, privacy: .public)
        - isPlaying: \(audioService.isPlaying, privacy: .public)
        - currentTrack: \(audioService.currentTrack != nil ? "present" : "nil", privacy: .public)
        """)

        Task { @MainActor in
            do {
                if audioService.isPlaying {
                    await audioService.pause()
                } else {
                    try await audioService.resume()
                }
            } catch {
                logger.error("Failed to toggle playback: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func playNext() {
        skipFeedbackTrigger += 1
        Task { @MainActor in
            do {
                try await audioService.playNext()
            } catch {
                logger.error("Failed to play next: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func playPrevious() {
        skipFeedbackTrigger += 1
        Task { @MainActor in
            do {
                try await audioService.playPrevious()
            } catch {
                logger.error("Failed to play previous: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func toggleShuffle() {
        playbackModeFeedbackTrigger += 1
        Task { @MainActor in
            let newMode: QueueShuffleMode = shuffleMode.isActive ? .off : .random
            audioService.setShuffleMode(newMode)
        }
    }

    private func cycleRepeatMode() {
        playbackModeFeedbackTrigger += 1
        Task { @MainActor in
            let newMode: QueueRepeatMode = switch repeatMode {
            case .none: .all
            case .all: .one
            case .one: .none
            }
            audioService.setRepeatMode(newMode)
        }
    }

    /// Asks for the opposite of what the heart shows, as an explicit value, so
    /// a heart that went stale cannot remove a favorite by toggling it.
    private func toggleFavorite() {
        guard let track = audioService.currentTrack,
              let trackDataActor = dataManager?.trackDataActor else { return }
        let trackID = track.id
        let requested = !isFavorite

        favoriteFeedbackTrigger += 1

        Task { @MainActor in
            do {
                let persistedValue = try await NowPlayingFavoriteUpdate.set(
                    requested,
                    save: { try await trackDataActor.setFavorite(trackUUID: trackID, isFavorite: $0) },
                    updateQueuedEntries: { audioService.updateQueuedFavorite($0, forTrackID: trackID) },
                    libraryDidChange: { dataManager?.invalidateLibrary() }
                )
                track.isFavorite = persistedValue
                if trackDetails?.trackID == trackID {
                    trackDetails?.isFavorite = persistedValue
                }
                // Only for a favorite that was saved, on the track still on screen.
                if persistedValue, motionEnabled, audioService.currentTrack?.id == trackID {
                    favoriteBounceTrigger += 1
                }
                logger.info("Favorite saved: \(persistedValue, privacy: .public)")
            } catch {
                logger.error("Failed to change favorite: \(error.localizedDescription, privacy: .private)")
                showingFavoriteFailure = true
            }
        }
    }
}

// MARK: - Supporting Types

/// What the progress bar shows and accepts. The launch-restored, stopped and
/// failed surfaces have nothing loaded: they show their position but take no
/// drag. A track that is loading or seeking keeps the bar enabled, so it does
/// not dim on every track change. A seeking track reads the position it is
/// seeking to, so the bar never shows the one it is leaving.
struct PlaybackProgressPresentation: Equatable {
    /// Seeks stop this far short of the end, which the native engine rejects
    /// as a position; the last moment then plays and the track finishes.
    static let endMargin: TimeInterval = 0.1

    /// Something is loaded or loading, so the bar takes a drag.
    let canScrub: Bool
    /// A released drag can seek now: the track is playing, paused or already
    /// seeking. While a track loads, a release returns to the real position
    /// instead of interrupting the load.
    let canCommitSeek: Bool
    let elapsed: TimeInterval
    let total: TimeInterval

    init(state: PlaybackState, trackDuration: TimeInterval, resumePosition: TimeInterval?) {
        total = state.duration ?? max(0, trackDuration)
        let hasTrack: Bool = switch state {
        case .idle, .stopped, .error: false
        default: true
        }
        let isSeekable: Bool = switch state {
        case .playing, .paused, .seeking: true
        default: false
        }
        canScrub = hasTrack && total > 0
        canCommitSeek = isSeekable && total > 0
        if state.isIdle, let resumePosition {
            elapsed = resumePosition
        } else if case let .seeking(targetTime, _) = state, targetTime.isFinite {
            // The engine still reports the position it is leaving.
            elapsed = targetTime
        } else {
            elapsed = state.currentTime ?? 0
        }
    }

    var progress: Double {
        guard total > 0, elapsed.isFinite else { return 0 }
        return min(1, max(0, elapsed / total))
    }

    /// Where a scrub released at `progress` seeks, or `nil` when nothing
    /// loaded can seek.
    func seekTarget(forProgress progress: Double) -> TimeInterval? {
        guard canCommitSeek, progress.isFinite else { return nil }
        let target = min(1, max(0, progress)) * total
        return min(target, max(0, total - Self.endMargin))
    }
}

@MainActor
private struct PlaybackProgressSection: View {
    private let logger = Log.logger(.nowPlaying)

    @ObservedObject var progressStore: PlaybackProgressStore
    let abLoopState: ABLoopState
    /// Total shown when the state carries no duration, such as the stopped
    /// end-of-queue surface that still displays its last track.
    let trackDuration: TimeInterval
    /// The saved position of a launch-restored track that has not started.
    let resumePosition: TimeInterval?
    /// The queue entry playing. A scrub that spans a track change must not
    /// seek the new track, including a repeat of the same song, which has
    /// another entry.
    let currentEntryID: UUID?
    /// The displayed track, which changes before the queue commits its new entry.
    let currentTrackID: UUID?
    let reduceMotion: Bool
    /// Artwork accent, already legible on the dark listening surface.
    let accent: Color
    /// Seeks, but only while the given queue entry and track are still playing.
    let onSeek: (TimeInterval, UUID?, UUID?) async throws -> Void
    /// Reports a seek that failed, as the transport buttons report theirs.
    let onSeekFailure: (Error) -> Void
    let onLoopTap: () -> Void

    @State private var sliderProgress = 0.0
    @State private var isUserDragging = false
    /// True from a scrub's release until its seek has returned. The bar keeps
    /// the released position meanwhile: a seek awaits several calls before
    /// the engine reports it, and a tick from the old position can land in
    /// that gap.
    @State private var isSeekInFlight = false
    /// The newest released position while an earlier seek still runs. Seeks
    /// run one at a time, because the engine refuses one that arrives during
    /// another, and only the newest position is worth seeking to.
    @State private var queuedSeekTarget: TimeInterval?
    /// The entry and track a drag began on, and the ones `queuedSeekTarget` belongs to.
    @State private var scrubEntryID: UUID?
    @State private var scrubTrackID: UUID?
    @State private var queuedSeekEntryID: UUID?
    @State private var queuedSeekTrackID: UUID?

    /// The bar shows the listener's position rather than playback's: during
    /// a drag, and after its release until the seek has returned.
    private var holdsScrubPosition: Bool {
        isUserDragging || isSeekInFlight
    }

    private var presentation: PlaybackProgressPresentation {
        PlaybackProgressPresentation(
            state: progressStore.currentState,
            trackDuration: trackDuration,
            resumePosition: resumePosition
        )
    }

    private var duration: TimeInterval {
        presentation.total
    }

    private var playbackProgress: Double {
        presentation.progress
    }

    var body: some View {
        VStack(spacing: 0) {
            CustomProgressSlider(
                progress: $sliderProgress,
                onEditingChanged: { editing in
                    isUserDragging = editing
                    if editing {
                        scrubEntryID = currentEntryID
                        scrubTrackID = currentTrackID
                        return
                    }
                    guard scrubEntryID == currentEntryID, scrubTrackID == currentTrackID else {
                        // The track changed during the drag; the released
                        // position belongs to the previous one.
                        sliderProgress = playbackProgress
                        return
                    }
                    guard let targetTime = presentation.seekTarget(forProgress: sliderProgress) else {
                        // Nothing loaded to seek: return to the real position.
                        sliderProgress = playbackProgress
                        return
                    }
                    commitSeek(to: targetTime, entryID: currentEntryID, trackID: currentTrackID)
                },
                abLoopState: abLoopState,
                duration: duration,
                animationEnabled: !reduceMotion,
                onEditingCancelled: {
                    // Nothing was committed; follow playback again, unless an
                    // earlier release still waits for its seek.
                    isUserDragging = false
                    if !isSeekInFlight {
                        sliderProgress = playbackProgress
                    }
                },
                loopTint: accent
            )
            // A drag already in progress keeps the bar until it ends.
            .disabled(!presentation.canScrub && !isUserDragging)
            .onAppear {
                sliderProgress = playbackProgress
            }
            .onChange(of: playbackProgress) { _, newValue in
                if !holdsScrubPosition {
                    sliderProgress = newValue
                }
            }
            .onChange(of: currentEntryID) {
                queuedSeekTarget = nil
            }
            .onChange(of: currentTrackID) {
                queuedSeekTarget = nil
            }

            // Top-aligned and pulled into the bar's spare touch area, so the
            // times sit close under the track. The loop control's 44-point
            // target extends down, away from the scrubber.
            HStack(alignment: .top) {
                timeLabel(holdsScrubPosition ? sliderProgress * duration : presentation.elapsed)

                Spacer()

                Button(action: onLoopTap) {
                    loopButtonLabel
                        .frame(minWidth: 44, minHeight: 44, alignment: .top)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loopAccessibilityLabel)

                Spacer()

                timeLabel(duration)
            }
            .padding(.top, -DesignTokens.Spacing.small)
        }
    }

    /// Seeks to a released scrub position and holds the bar there until the
    /// seek has returned. Then the bar follows playback again: at the new
    /// position, or at the real one when the seek failed.
    private func commitSeek(to targetTime: TimeInterval, entryID: UUID?, trackID: UUID?) {
        queuedSeekTarget = targetTime
        queuedSeekEntryID = entryID
        queuedSeekTrackID = trackID
        guard !isSeekInFlight else { return }
        isSeekInFlight = true
        Task { @MainActor in
            while let target = queuedSeekTarget {
                let targetEntryID = queuedSeekEntryID
                let targetTrackID = queuedSeekTrackID
                queuedSeekTarget = nil
                // A target that waited behind another seek is checked again:
                // playback may have stopped being seekable in the meantime.
                guard presentation.canCommitSeek else { continue }
                do {
                    try await onSeek(target, targetEntryID, targetTrackID)
                    logger.debug("Seek committed at \(target, privacy: .public)s")
                } catch {
                    logger.error("Seek failed: \(error.localizedDescription, privacy: .private)")
                    onSeekFailure(error)
                }
            }
            isSeekInFlight = false
            // A drag that began meanwhile keeps the bar until it ends.
            if !isUserDragging {
                sliderProgress = playbackProgress
            }
        }
    }

    private enum LoopPhase {
        case idle
        case awaitingPointB
        case looping
    }

    private var loopPhase: LoopPhase {
        if abLoopState.isEnabled { return .looping }
        return abLoopState.pointA == nil ? .idle : .awaitingPointB
    }

    /// One capsule for every state. Idle it names the feature, once point A is
    /// set it asks for point B, and a running loop fills it, so the states
    /// differ in wording and fill and not only in color.
    private var loopButtonLabel: some View {
        let phase = loopPhase
        return ZStack {
            // Both titles reserve their width, so the capsule keeps its size
            // when the state changes.
            loopIdleTitle
                .hidden()
            loopSetPointBTitle
                .hidden()
            if phase == .awaitingPointB {
                loopSetPointBTitle
            } else {
                loopIdleTitle
            }
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(loopTitleColor(phase))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background {
            if phase == .looping {
                Capsule()
                    .fill(accent)
            }
        }
        .overlay {
            Capsule()
                .strokeBorder(loopOutlineColor(phase), lineWidth: 1)
        }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration),
            value: phase
        )
    }

    private var loopIdleTitle: Text {
        Text(verbatim: "A–B")
    }

    private var loopSetPointBTitle: Text {
        Text("Set B", comment: "A-B loop control once point A is set; tapping it sets point B.")
    }

    private func loopTitleColor(_ phase: LoopPhase) -> Color {
        switch phase {
        case .idle: .white.opacity(0.72)
        case .awaitingPointB: accent
        case .looping: ThemePalette.readableForeground(on: accent)
        }
    }

    private func loopOutlineColor(_ phase: LoopPhase) -> Color {
        phase == .idle ? .white.opacity(0.4) : accent
    }

    private var loopAccessibilityLabel: String {
        if abLoopState.isEnabled {
            return String(localized: "Clear loop")
        }
        if abLoopState.pointA != nil {
            return String(localized: "Set loop point B")
        }
        return String(localized: "Set loop point A")
    }

    private func timeLabel(_ time: TimeInterval) -> some View {
        Text(formatTime(time))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.8))
            .contentTransition(reduceMotion ? .identity : .numericText())
            .transaction { transaction in
                transaction.animation = reduceMotion
                    ? nil
                    : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration)
            }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

struct PlaybackModeVisualState: Equatable {
    let showsBadge: Bool
    let showsOutline: Bool
    let outlineWidth: CGFloat
}

/// Scopes sleep-timer observation to the content that displays it.
private struct SleepTimerObservingView<Content: View>: View {
    @ObservedObject var timerManager: SleepTimerManager
    @ViewBuilder let content: (SleepTimerManager) -> Content

    var body: some View {
        content(timerManager)
    }
}

private struct TrackDetailItem: Identifiable {
    let id: UUID
    let track: Track
    /// The stored row, preferred because the display copy lacks genre, year,
    /// bitrate and file size.
    let entity: TrackEntity?

    init(track: Track, entity: TrackEntity?) {
        id = track.id
        self.track = track
        self.entity = entity?.id == track.id ? entity : nil
    }
}

private extension View {
    /// A sheet is its own presentation and does not inherit the player's dark
    /// environment. Applied where Now Playing presents one, so the same view
    /// stays adaptive when a light screen presents it.
    func nowPlayingSheetAppearance() -> some View {
        environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
    }
}

// MARK: - Preview

#Preview {
    GeometryReader { container in
        NowPlayingContent(containerSize: container.size, dismiss: {})
            .audioEngine(AudioEngineFacade())
    }
}
