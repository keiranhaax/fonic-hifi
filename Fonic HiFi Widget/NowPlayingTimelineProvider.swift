//
//  NowPlayingTimelineProvider.swift
//  Fonic HiFi Widget
//
//  Created by Claude on 11/26/25.
//

import Foundation
import WidgetKit

/// Timeline provider that reads playback state from App Group
/// Uses a standard TimelineProvider; button interactivity is supplied by App Intents.
struct NowPlayingTimelineProvider: TimelineProvider {
    typealias Entry = NowPlayingEntry

    // MARK: - TimelineProvider

    /// Placeholder for widget gallery
    func placeholder(in context: Context) -> NowPlayingEntry {
        .placeholder
    }

    /// Snapshot for widget gallery preview
    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        if context.isPreview {
            completion(.preview)
        } else {
            completion(.fromAppGroup())
        }
    }

    /// Generate timeline entries
    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let entry = NowPlayingEntry.fromAppGroup()
        completion(Timeline(entries: [entry], policy: Self.reloadPolicy(for: entry)))
    }

    /// Progress advances from the entry's timer interval without reloads, and the
    /// app reloads timelines on every real playback change (track change, pause,
    /// seek, rate change) while WidgetKit reloads after each widget intent. The
    /// provider therefore schedules only a fallback reload for a playing entry, near
    /// the projected track end, so the daily reload budget lasts through long
    /// listening sessions. Paused, idle, and stale entries wait for the app.
    static func reloadPolicy(for entry: NowPlayingEntry) -> TimelineReloadPolicy {
        guard entry.hasContent,
              let reloadDate = entry.playbackProgress.fallbackReloadDate(after: entry.date)
        else {
            return .never
        }
        return .after(reloadDate)
    }
}
