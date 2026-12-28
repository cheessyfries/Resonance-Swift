import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Namespace private var playerNamespace

    private var showsMiniPlayer: Bool {
        player.currentTrackId != nil && model.currentTrack != nil
    }

    var body: some View {
        ZStack {
            AppBackground()
            nativeTabView
        }
        .tint(.white)
        .overlay(alignment: .top) {
            if let target = model.targetToastMessage {
                Text(target)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    .safeAreaPadding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.targetToastMessage)
        .fullScreenCover(isPresented: $model.showingNowPlaying) {
            nowPlayingCover
        }
        .sheet(item: optionsSheetItem) { target in
            TrackOptionsSheet(target: target)
                .environmentObject(model)
                .environmentObject(player)
                .presentationDetents([.height(500)])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
        }
        .animation(.easeInOut(duration: 0.2), value: model.optionsTarget?.id)
    }

    /// While Now Playing is open, its own view presents the options sheet so the
    /// sheet is not blocked by the full screen cover.
    private var optionsSheetItem: Binding<OptionsTarget?> {
        Binding(
            get: { model.showingNowPlaying ? nil : model.optionsTarget },
            set: { model.optionsTarget = $0 }
        )
    }

    @ViewBuilder
    private var nativeTabView: some View {
        if #available(iOS 26.1, *) {
            tabs
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: showsMiniPlayer) {
                    MiniPlayerPill(playerNamespace: playerNamespace)
                }
        } else if #available(iOS 26.0, *) {
            tabs
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory {
                    if showsMiniPlayer {
                        MiniPlayerPill(playerNamespace: playerNamespace)
                    }
                }
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $model.activeTab) {
            SwiftUI.Tab("Library", systemImage: Tab.library.iconName, value: Tab.library) {
                tabContent { LibraryView() }
            }
            SwiftUI.Tab("Favorites", systemImage: Tab.favorites.iconName, value: Tab.favorites) {
                tabContent { FavoritesView() }
            }
            SwiftUI.Tab("Settings", systemImage: Tab.settings.iconName, value: Tab.settings) {
                tabContent { SettingsView() }
            }
        }
        .tint(player.dynamicAccentColor)
        .animation(.easeInOut(duration: 0.4), value: player.dynamicAccentColor)
    }

    @ViewBuilder
    private func tabContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.0, *) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { AppBackground() }
        } else {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { AppBackground() }
                .safeAreaInset(edge: .bottom, spacing: 8) {
                    if showsMiniPlayer {
                        MiniPlayerPill(playerNamespace: playerNamespace)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                            .shadow(color: Color.black.opacity(0.3), radius: 16, y: 8)
                            .padding(.horizontal, 16)
                    }
                }
        }
    }

    @ViewBuilder
    private var nowPlayingCover: some View {
        if #available(iOS 18.0, *) {
            NowPlayingView()
                .environmentObject(model)
                .environmentObject(player)
                .navigationTransition(.zoom(sourceID: "nowPlayingCard", in: playerNamespace))
        } else {
            NowPlayingView()
                .environmentObject(model)
                .environmentObject(player)
        }
    }
}

/// Content row shown inside the native bottom accessory pill on iOS 26,
/// and inside a simple material pill fallback on older iOS versions.
struct MiniPlayerPill: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let playerNamespace: Namespace.ID

    var body: some View {
        if let track = model.currentTrack {
            HStack(spacing: 8) {
                Button {
                    model.openNowPlaying()
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            MiniPlayerArtwork(artworkName: track.artworkName, size: 38)
                            MiniPlayerProgressRing()
                        }
                        .frame(width: 38, height: 38)
                        VStack(alignment: .leading, spacing: 1) {
                            MiniPlayerMarqueeText(
                                text: track.title,
                                font: .system(size: 13.5, weight: .semibold),
                                color: .white,
                                isPlaying: player.isPlaying,
                                height: 18
                            )
                            MiniPlayerMarqueeText(
                                text: track.artist,
                                font: .system(size: 11.5, weight: .regular),
                                color: .secondary,
                                isPlaying: player.isPlaying,
                                height: 16
                            )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipped()
                        .layoutPriority(1)
                        .id(track.id)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Now Playing for \(track.title)")

                HStack(spacing: 16) {
                    Button {
                        player.togglePlay()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                    Button {
                        player.next()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next track")
                }
            }
            .padding(.leading, 7)
            .padding(.vertical, 7)
            .padding(.trailing, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .matchedTransitionSource(id: "nowPlayingCard", in: playerNamespace)
        }
    }
}

/// Circular mini-player artwork that never stretches or compresses inside the pill.
struct MiniPlayerArtwork: View {
    let artworkName: String?
    var size: CGFloat = 34

    private var image: UIImage? {
        LibraryStore.shared.artworkThumbnail(named: artworkName, maxPixelSize: 160)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.23, green: 0.25, blue: 0.34),
                        Color(red: 0.10, green: 0.11, blue: 0.16)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.5))
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .fixedSize()
    }
}

/// Circular playback progress ring drawn around the mini-player artwork.
/// Only this small view observes time ticks, so the pill and tab bar stay still.
private struct MiniPlayerProgressRing: View {
    @EnvironmentObject private var player: PlayerEngine
    @State private var progress: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .inset(by: 1.1)
                .stroke(Color.white.opacity(0.2), lineWidth: 2.2)
            Circle()
                .inset(by: 1.1)
                .trim(from: 0, to: progress)
                .stroke(player.dynamicAccentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 38, height: 38)
        .animation(.easeInOut(duration: 0.4), value: player.dynamicAccentColor)
        .onAppear { updateProgress(player.currentTime) }
        .onReceive(player.timePublisher) { newValue in
            updateProgress(newValue)
        }
        .onChange(of: player.duration) { _, _ in
            updateProgress(player.currentTime)
        }
        .onChange(of: player.currentTrackId) { _, _ in
            updateProgress(player.currentTime)
        }
        .accessibilityHidden(true)
    }

    private func updateProgress(_ time: Double) {
        let duration = player.duration
        let next = duration > 0 ? max(0, min(1, time / duration)) : 0
        if abs(next - progress) > 0.00005 {
            progress = next
        }
    }
}

/// Single-line text with a fixed edge fade and an optional radio-style marquee.
/// Width measurement and animation live in this small view, so the pill and tab
/// bar do not re-render on each animation frame.
private struct MiniPlayerMarqueeText: View {
    let text: String
    let font: Font
    let color: Color
    let isPlaying: Bool
    var height: CGFloat = 18

    @State private var textWidth: CGFloat = 0
    @State private var anchorDate: Date?

    var body: some View {
        GeometryReader { geo in
            let containerWidth = geo.size.width
            let isOverflowing = containerWidth > 0 && textWidth > containerWidth + 0.5
            ZStack(alignment: .leading) {
                if isOverflowing && isPlaying {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                        textLabel
                            .offset(x: marqueeOffset(at: timeline.date, containerWidth: containerWidth, textWidth: textWidth))
                    }
                } else {
                    textLabel
                }
            }
            .frame(width: containerWidth, height: geo.size.height, alignment: .leading)
            .clipped()
            .mask(edgeMask(overflowing: isOverflowing))
        }
        .frame(height: height)
        .onAppear {
            if isPlaying { anchorDate = Date() }
        }
        .onChange(of: isPlaying) { _, playing in
            anchorDate = playing ? Date() : nil
        }
        .onChange(of: text) { _, _ in
            anchorDate = isPlaying ? Date() : nil
        }
    }

    private var textLabel: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { _, newWidth in
                if abs(newWidth - textWidth) > 0.5 {
                    textWidth = newWidth
                }
            }
    }

    private func marqueeOffset(at date: Date, containerWidth: CGFloat, textWidth: CGFloat) -> CGFloat {
        guard isPlaying, let anchorDate else { return 0 }
        let gap: CGFloat = 16
        let travel = max(0, textWidth - containerWidth + gap)
        guard travel > 0 else { return 0 }
        let speed: CGFloat = 34
        let glide = TimeInterval(travel / speed)
        guard glide > 0 else { return 0 }
        let startPause: TimeInterval = 1.5
        let endPause: TimeInterval = 1.0
        let cycle = startPause + glide + endPause + glide
        let elapsed = max(0, date.timeIntervalSince(anchorDate))
        let phase = elapsed.truncatingRemainder(dividingBy: cycle)
        if phase < startPause { return 0 }
        if phase < startPause + glide {
            let progress = (phase - startPause) / glide
            return -travel * CGFloat(progress)
        }
        if phase < startPause + glide + endPause {
            return -travel
        }
        let progress = (phase - startPause - glide - endPause) / glide
        return -travel * CGFloat(1 - progress)
    }

    private func edgeMask(overflowing: Bool) -> LinearGradient {
        if overflowing {
            return LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black, location: 0.03),
                    .init(color: .black, location: 0.97),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0.0),
                .init(color: .black, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

extension AppModel {
    var targetToastMessage: String? {
        importStatus
    }
}
