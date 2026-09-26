//
//  FileRowView.swift
//  Fonic HiFi
//
//  Created by Assistant on 12/22/24.
//

import SwiftUI

struct FileRowView: View {
    let item: FileItem
    let showsFileExtension: Bool
    let isEditing: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        if isEditing {
            rowContent
        } else {
            Button(action: onTap) {
                rowContent
            }
            .buttonStyle(.plain)
            .onLongPressGesture(perform: onLongPress)
            .accessibilityAction(named: "Show details", onLongPress)
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            // File icon
            Image(systemName: item.fileTypeIcon)
                .font(.title2)
                .foregroundStyle(iconColor)
                .frame(width: 24, height: 24)

            // File info
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName(showingExtension: showsFileExtension))
                    .font(.headline)
                    .lineLimit(1)

                HStack {
                    if !item.isDirectory {
                        Text(item.formattedSize)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text("•")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(item.dateModified.formatted(.relative(presentation: .numeric, unitsStyle: .wide)))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()
                }
            }

            Spacer()

            // Audio file indicator
            if item.isAudioFile {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(.blue)

                    Text(item.fileExtension.uppercased())
                        .font(.caption2)
                        .fontWeight(.medium)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.2), in: .rect(cornerRadius: 4))
                        .foregroundStyle(.blue)
                }
            }

            // Directory indicator
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var iconColor: Color {
        if item.isDirectory {
            .blue
        } else if item.isAudioFile {
            .green
        } else {
            .gray
        }
    }
}

#Preview {
    List {
        FileRowView(
            item: FileItem(
                id: "1",
                name: "My Song.mp3",
                url: URL(fileURLWithPath: "/path/to/song.mp3"),
                isDirectory: false,
                size: 3_500_000,
                dateModified: Date(),
            ),
            showsFileExtension: true,
            isEditing: false,
            onTap: {},
            onLongPress: {},
        )

        FileRowView(
            item: FileItem(
                id: "2",
                name: "Music Folder",
                url: URL(fileURLWithPath: "/path/to/folder"),
                isDirectory: true,
                size: 0,
                dateModified: Date(),
            ),
            showsFileExtension: true,
            isEditing: false,
            onTap: {},
            onLongPress: {},
        )
    }
}
