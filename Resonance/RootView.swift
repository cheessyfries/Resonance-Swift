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
                            .padding(.horizontal, 12)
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
            HStack(spacing: 4) {
                Button {
                    model.openNowPlaying()
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            MiniPlayerArtwork(artworkName: track.artworkName, size: 38)
                            MiniPlayerProgressRing()
                        }
                        .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 1) {
                            MiniPlayerFadingText(
                                text: track.title,
                                font: .system(size: 14, weight: .semibold),
                                color: .white
                            )
                            MiniPlayerFadingText(
                                text: track.artist,
                                font: .system(size: 12, weight: .medium),
                                color: .white.opacity(0.62)
                            )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Now Playing for \(track.title)")

                Button {
                    player.togglePlay()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next track")
            }
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .matchedTransitionSource(id: "nowPlayingCard", in: playerNamespace)
        }
    }
}

/// Circular mini-player artwork that never stretches or compresses inside the pill.
struct MiniPlayerArtwork: View {
    let artworkName: String?
    var size: CGFloat = 38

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
                .stroke(Color.white.opacity(0.2), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 44, height: 44)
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

/// Single-line text that fades under a fixed trailing mask instead of using "...".
private struct MiniPlayerFadingText: View {
    let text: String
    let font: Font
    let color: Color

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .mask(alignment: .leading) {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 0.82),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
    }
}

extension AppModel {
    var targetToastMessage: String? {
        importStatus
    }
}
