//
//  FileDetailsView.swift
//  Fonic HiFi
//
//  Created by Assistant on 12/22/24.
//

import AVFoundation
import OSLog
import SwiftUI

struct FileDetailsView: View {
    let file: FileItem
    var onImport: (() -> Void)?
    @EnvironmentObject private var importService: LibraryImportService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager
    @AppStorage(AppPreferenceKey.showFileExtensions) private var showsFileExtension = true

    @State private var audioMetadata: AudioMetadata?
    /// False until the metadata read has finished, so the sheet opens on the
    /// loading row instead of showing an error first.
    @State private var hasLoadedMetadata = false

    private let logger = Log.logger(.presentation)

    private var displayName: String {
        file.displayName(showingExtension: showsFileExtension)
    }

    private var location: String {
        let root = FileSystemService.defaultDirectory.standardizedFileURL.pathComponents
        let components = file.url.standardizedFileURL.pathComponents
        guard components.starts(with: root) else { return displayName }
        return components.dropFirst(root.count).joined(separator: "/")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // File Header
                    VStack(spacing: 12) {
                        Image(systemName: file.fileTypeIcon)
                            .font(.system(size: 60))
                            .foregroundStyle(iconStyle)
                            .accessibilityHidden(true)

                        Text(displayName)
                            .font(.title2)
                            .fontWeight(.semibold)
                            .multilineTextAlignment(.center)

                        if file.isAudioFile {
                            Text(file.fileExtension.uppercased())
                                .font(.caption)
                                .fontWeight(.medium)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.tint.opacity(0.2))
                                .foregroundStyle(.tint)
                                .cornerRadius(6)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(cardBackground, in: cardShape)

                    // File Information
                    VStack(alignment: .leading, spacing: 16) {
                        SectionHeaderView(title: "File Information")

                        DetailRowView(label: "Name", value: displayName)
                        DetailRowView(label: "Size", value: file.formattedSize)
                        DetailRowView(label: "Modified", value: DateFormatter.longDateTime.string(from: file.dateModified))
                        DetailRowView(label: "Path", value: location)

                        if !file.isDirectory {
                            DetailRowView(label: "Type", value: file.fileExtension.uppercased())
                        }
                    }
                    .padding()
                    .background(cardBackground, in: cardShape)

                    // Audio Metadata (if audio file)
                    if file.isAudioFile {
                        VStack(alignment: .leading, spacing: 16) {
                            SectionHeaderView(title: "Audio Information")

                            if !hasLoadedMetadata {
                                HStack {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                    Text("Loading metadata...")
                                        .foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding()
                            } else if let metadata = audioMetadata {
                                AudioMetadataView(metadata: metadata)
                            } else {
                                Text("The audio information could not be read. The file may be damaged or incomplete.")
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding()
                            }
                        }
                        .padding()
                        .background(cardBackground, in: cardShape)
                    }

                    // Actions
                    if file.isAudioFile {
                        VStack(spacing: 12) {
                            Button(action: importFile) {
                                Label("Import to Library", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(importService.isImporting)

                            // ShareLink presents from this sheet; presenting a share
                            // controller from the root would fail while the sheet is up.
                            ShareLink(item: file.url) {
                                Label("Share File", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .controlSize(.large)
                    }
                }
                .padding()
            }
            // Cards one level above a grouped page, so each has an edge in
            // both appearances.
            .background(Color(.systemGroupedBackground))
            .navigationTitle("File Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .task {
            if file.isAudioFile {
                await loadAudioMetadata()
            }
        }
    }

    /// Folders and audio files take the app accent through the tint; the
    /// glyph tells them apart. Other files stay neutral.
    private var iconStyle: AnyShapeStyle {
        file.isDirectory || file.isAudioFile ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.gray)
    }

    private var cardBackground: Color {
        Color(.secondarySystemGroupedBackground)
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
    }

    private func loadAudioMetadata() async {
        defer { hasLoadedMetadata = true }

        do {
            let asset = AVURLAsset(url: file.url)
            let duration = try await asset.load(.duration)
            // The file's own tags, read the way an import reads them. A file
            // the reader rejects still shows its duration. The reader stands in
            // "Unknown Artist" and "Unknown Album" for missing tags; those
            // rows stay hidden.
            let tags = try? await dataManager?.metadataExtractor.extractTrackMetadata(from: file.url)

            await MainActor.run {
                // The file name is already shown as Name, so a title that only
                // repeats it stays out of the Title row.
                audioMetadata = duration.seconds.isFinite && duration.seconds > 0
                    ? AudioMetadata(
                        duration: duration.seconds,
                        title: tags?.title == file.displayName(showingExtension: false) ? nil : tags?.title,
                        artist: tags?.artist == "Unknown Artist" ? nil : tags?.artist,
                        album: tags?.album == "Unknown Album" ? nil : tags?.album,
                        genre: tags?.genre,
                        year: tags?.year.map(String.init),
                    )
                    : nil
            }
        } catch {
            logger.error("Failed to load audio metadata for \(file.name, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    private func importFile() {
        if let onImport {
            // Dismiss the sheet at the source so the import status surface
            // cannot be trapped behind File Details during the presentation
            // transition.
            dismiss()
            Task { @MainActor in
                // Let the sheet dismissal transaction commit before the
                // presenting binding starts the import session.
                await Task.yield()
                await Task.yield()
                onImport()
            }
        } else {
            dismiss()
            Task { @MainActor in
                await Task.yield()
                importService.importFiles(from: [file.url])
            }
        }
    }

}

// MARK: - Supporting Views

struct SectionHeaderView: View {
    let title: LocalizedStringResource

    var body: some View {
        Text(title)
            .font(.headline)
            .fontWeight(.semibold)
    }
}

struct DetailRowView: View {
    let label: LocalizedStringResource
    let value: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The label column grows with the text size, so the values stay aligned
    /// and a label such as "Modified" stays on one line.
    @ScaledMetric(relativeTo: .body) private var labelColumnWidth: CGFloat = 80

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stackedRow
        } else {
            // Side by side while the value fits on the label's line; a long
            // value, such as a path, goes under its label at full width.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    labelText
                        .fixedSize()
                        .frame(minWidth: labelColumnWidth, alignment: .leading)

                    valueText

                    Spacer(minLength: 0)
                }

                stackedRow
            }
        }
    }

    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
            labelText
            valueText
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelText: some View {
        Text(label)
            .foregroundStyle(.secondary)
    }

    private var valueText: some View {
        Text(value)
            .fontWeight(.medium)
    }
}

struct AudioMetadataView: View {
    let metadata: AudioMetadata
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let duration = metadata.formattedDuration(locale: locale) {
                DetailRowView(label: "Duration", value: duration)
            }

            if let title = metadata.title {
                DetailRowView(label: "Title", value: title)
            }

            if let artist = metadata.artist {
                DetailRowView(label: "Artist", value: artist)
            }

            if let album = metadata.album {
                DetailRowView(label: "Album", value: album)
            }

            if let genre = metadata.genre {
                DetailRowView(label: "Genre", value: genre)
            }

            if let year = metadata.year {
                DetailRowView(label: "Year", value: year)
            }
        }
    }
}

// MARK: - Supporting Types

struct AudioMetadata {
    let duration: Double?
    let title: String?
    let artist: String?
    let album: String?
    let genre: String?
    let year: String?

    /// Minutes and seconds, with hours once the file runs an hour or longer,
    /// in the locale's time format. `nil` without a usable duration.
    func formattedDuration(locale: Locale = .current) -> String? {
        guard let duration, duration.isFinite, duration >= 0 else { return nil }

        // Whole seconds, rounded down like the track durations elsewhere.
        let pattern: Duration.TimeFormatStyle.Pattern = duration >= 3600
            ? .hourMinuteSecond(padHourToLength: 1, roundFractionalSeconds: .down)
            : .minuteSecond(padMinuteToLength: 1, roundFractionalSeconds: .down)
        return Duration.seconds(duration).formatted(.time(pattern: pattern).locale(locale))
    }
}

// MARK: - Extensions

extension DateFormatter {
    static let longDateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

#Preview {
    if let importService = DataManager.makePreviewImportService() {
        FileDetailsView(
            file: FileItem(
                id: "1",
                name: "moonlight_sonata.flac",
                url: URL(fileURLWithPath: "/Music/Classical/Beethoven/moonlight_sonata.flac"),
                isDirectory: false,
                size: 58_982_400,
                dateModified: Date(),
            ),
        )
        .importService(importService)
    } else {
        Text("Preview unavailable")
    }
}
