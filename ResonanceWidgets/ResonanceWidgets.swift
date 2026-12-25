import SwiftUI
import WidgetKit
import AppIntents
import UIKit

// MARK: - Timeline

struct ResonanceWidgetEntry: TimelineEntry {
    let date: Date
    let state: SharedPlaybackStore.State
}

struct ResonanceTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> ResonanceWidgetEntry {
        ResonanceWidgetEntry(date: Date(), state: .idle)
    }

    func getSnapshot(in context: Context, completion: @escaping (ResonanceWidgetEntry) -> Void) {
        completion(ResonanceWidgetEntry(date: Date(), state: SharedPlaybackStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ResonanceWidgetEntry>) -> Void) {
        let entry = ResonanceWidgetEntry(date: Date(), state: SharedPlaybackStore.load())
        let refresh = Date().addingTimeInterval(15)
        completion(Timeline(entries: [entry], policy: .after(refresh)))
    }
}

// MARK: - Widget

struct ResonanceWidget: Widget {
    let kind = "ResonanceWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ResonanceTimelineProvider()) { entry in
            ResonanceWidgetEntryView(entry: entry)
                .containerBackground(for: .widget) {
                    WidgetGlassBackground()
                }
        }
        .configurationDisplayName("Resonance")
        .description("See what is playing and control playback.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct ResonanceWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ResonanceWidget()
    }
}

// MARK: - Entry view

struct ResonanceWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ResonanceWidgetEntry

    var body: some View {
        switch family {
        case .systemMedium:
            ResonanceMediumWidgetView(state: entry.state)
        default:
            ResonanceSmallWidgetView(state: entry.state)
        }
    }
}

// MARK: - Small widget

struct ResonanceSmallWidgetView: View {
    let state: SharedPlaybackStore.State

    var body: some View {
        if state.hasTrack {
            VStack(alignment: .leading, spacing: 8) {
                WidgetArtwork(data: state.artworkData, size: 66, cornerRadius: 18)
                Spacer(minLength: 0)
                Text(state.title.isEmpty ? "Unknown Title" : state.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                Text(state.artist.isEmpty ? "Unknown Artist" : state.artist)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 62, height: 62)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    )
                Spacer(minLength: 0)
                Text("Not Playing")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                Text("Resonance")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Medium widget

struct ResonanceMediumWidgetView: View {
    let state: SharedPlaybackStore.State

    var body: some View {
        HStack(spacing: 14) {
            WidgetArtwork(data: state.hasTrack ? state.artworkData : nil, size: 84, cornerRadius: 20)
            VStack(alignment: .leading, spacing: 4) {
                if state.hasTrack {
                    Text(state.title.isEmpty ? "Unknown Title" : state.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.84)
                    Text(state.artist.isEmpty ? "Unknown Artist" : state.artist)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 10) {
                        Button(intent: TogglePlayPauseIntent()) {
                            Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Circle().fill(Color.white.opacity(0.16)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(state.isPlaying ? "Pause" : "Play")

                        Button(intent: NextTrackIntent()) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Circle().fill(Color.white.opacity(0.12)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Next track")
                    }
                } else {
                    Spacer(minLength: 0)
                    Text("Not Playing")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                    Text("Open Resonance to start a song.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Shared widget visuals

struct WidgetArtwork: View {
    let data: Data?
    let size: CGFloat
    var cornerRadius: CGFloat = 18

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.23, green: 0.25, blue: 0.34),
                        Color(red: 0.09, green: 0.10, blue: 0.15)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.3, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 5)
    }
}

struct WidgetGlassBackground: View {
    var body: some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [
                    Color(red: 0.17, green: 0.18, blue: 0.26),
                    Color.black
                ],
                center: .topLeading,
                startRadius: 4,
                endRadius: 320
            )
            LinearGradient(
                colors: [
                    Color.white.opacity(0.09),
                    Color.white.opacity(0.01)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}
