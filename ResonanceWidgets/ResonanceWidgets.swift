import SwiftUI
import WidgetKit
import AppIntents
import UIKit

// MARK: - Timeline

struct ResonanceWidgetEntry: TimelineEntry {
    let date: Date
    let state: WidgetSyncStore.State

    var artworkData: Data? { state.artworkData }
}

struct ResonanceTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> ResonanceWidgetEntry {
        ResonanceWidgetEntry(date: Date(), state: .idle)
    }

    func getSnapshot(in context: Context, completion: @escaping (ResonanceWidgetEntry) -> Void) {
        completion(ResonanceWidgetEntry(date: Date(), state: WidgetSyncStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ResonanceWidgetEntry>) -> Void) {
        let entry = ResonanceWidgetEntry(date: Date(), state: WidgetSyncStore.load())
        completion(Timeline(entries: [entry], policy: .never))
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
    let state: WidgetSyncStore.State

    var body: some View {
        if state.hasTrack {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 6) {
                    WidgetArtwork(data: state.artworkData, size: 46)
                    Spacer(minLength: 0)
                    SmallWidgetControls(isPlaying: state.isPlaying)
                }
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title.isEmpty ? "Unknown Title" : state.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.82)
                    Text(state.artist.isEmpty ? "Unknown Artist" : state.artist)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                WidgetArtwork(data: nil, size: 46)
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

/// Compact circular Play/Pause and Skip buttons for the small widget. They use
/// Button(intent:) directly and are not inside any widgetURL tap area.
struct SmallWidgetControls: View {
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 5) {
            Button(intent: TogglePlayPauseIntent()) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.16)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")

            Button(intent: NextTrackIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.12)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next track")
        }
        .fixedSize()
    }
}

// MARK: - Medium widget

struct ResonanceMediumWidgetView: View {
    let state: WidgetSyncStore.State

    var body: some View {
        GeometryReader { proxy in
            let artworkSize = min(proxy.size.height, proxy.size.width * 0.42)
            HStack(spacing: 14) {
                WidgetArtwork(
                    data: state.hasTrack ? state.artworkData : nil,
                    size: artworkSize
                )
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
                                    .contentShape(Circle())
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
                                    .contentShape(Circle())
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
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
    }
}

// MARK: - Shared widget visuals

/// Square artwork tile. Valid image data fills the square (aspect fill) and is
/// clipped to a rounded rectangle. Missing or undecodable data shows the dark
/// Liquid Glass music-note placeholder, never a white or blank square.
struct WidgetArtwork: View {
    let data: Data?
    let size: CGFloat
    var cornerRadius: CGFloat = 12

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        Group {
            if let data, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .widgetAccentedRenderingMode(.fullColor)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                WidgetArtworkPlaceholder(size: size, cornerRadius: cornerRadius)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 5)
    }
}

/// Dark Liquid Glass placeholder shown when artwork is missing or cannot be
/// decoded.
struct WidgetArtworkPlaceholder: View {
    let size: CGFloat
    var cornerRadius: CGFloat = 12

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        shape
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.16, green: 0.17, blue: 0.24),
                        Color(red: 0.05, green: 0.06, blue: 0.10)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                shape.fill(.ultraThinMaterial)
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: max(14, size * 0.3), weight: .semibold))
                    .foregroundStyle(.secondary)
            )
            .frame(width: size, height: size)
            .clipShape(shape)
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
