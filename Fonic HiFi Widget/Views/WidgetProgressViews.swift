//
//  WidgetProgressViews.swift
//  Fonic HiFi Widget
//
//  Playback progress that the system advances while music plays, so the widget
//  does not spend timeline reloads to move a progress bar.
//

import SwiftUI
import WidgetKit

/// Linear playback progress. Playing entries use a rate-scaled timer interval the
/// system animates; paused, stale, and ended entries show the static position.
struct WidgetProgressBar: View {
    let progress: WidgetPlaybackProgress
    let tint: Color

    var body: some View {
        Group {
            if let interval = progress.progressInterval {
                ProgressView(timerInterval: interval, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: progress.fraction)
            }
        }
        .progressViewStyle(.linear)
        .tint(tint)
        .accessibilityLabel(Text("Playback progress"))
    }
}

/// Circular playback progress for the Lock Screen circular family.
struct WidgetProgressRing: View {
    let progress: WidgetPlaybackProgress
    let lineWidth: CGFloat

    var body: some View {
        Group {
            if let interval = progress.progressInterval {
                ProgressView(timerInterval: interval, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.circular)
            } else {
                ZStack {
                    Circle()
                        .stroke(lineWidth: lineWidth)
                        .opacity(0.3)

                    Circle()
                        .trim(from: 0, to: progress.fraction)
                        .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityValue(Text(progress.fraction, format: .percent.precision(.fractionLength(0))))
            }
        }
        .accessibilityLabel(Text("Playback progress"))
    }
}

/// Elapsed and remaining time. Entries playing at normal speed count on their
/// own; other entries, including other playback rates, show the position at the
/// entry date.
struct WidgetPlaybackTimeLabels: View {
    let progress: WidgetPlaybackProgress
    let font: Font
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            elapsedText
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            remainingText
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(font)
        .monospacedDigit()
        .foregroundStyle(color)
    }

    private var elapsedText: Text {
        if let interval = progress.liveInterval {
            return Text(timerInterval: interval, countsDown: false, showsHours: false)
        }
        return Text(verbatim: Self.formatTime(progress.elapsed))
    }

    private var remainingText: Text {
        if let interval = progress.liveInterval {
            return Text("-\(timerInterval: interval, countsDown: true, showsHours: false)")
        }
        return Text("-\(Self.formatTime(progress.remaining))")
    }

    private static func formatTime(_ time: TimeInterval) -> String {
        let seconds = time.isFinite ? max(Int(time), 0) : 0
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
