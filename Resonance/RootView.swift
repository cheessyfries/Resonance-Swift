import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    private var usesNativeTabAccessory: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    private var showsMiniPlayer: Bool {
        player.currentTrackId != nil && model.currentTrack != nil
    }

    var body: some View {
        ZStack {
            tabView
                .tint(.white)

            if model.showingNowPlaying {
                NowPlayingContainer()
                    .environmentObject(model)
                    .environmentObject(player)
                    .zIndex(1)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: model.showingNowPlaying)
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
        .fullScreenCover(isPresented: $model.showingLyrics) {
            LyricsView()
                .environmentObject(model)
                .environmentObject(player)
        }
        .sheet(item: $model.optionsTarget) { target in
            TrackOptionsSheet(target: target)
                .environmentObject(model)
                .environmentObject(player)
                .presentationDetents([.height(430)])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
        }
        .animation(.easeInOut(duration: 0.2), value: model.optionsTarget?.id)
    }

    @ViewBuilder
    private var tabView: some View {
        if #available(iOS 26.1, *) {
            tabs
                .tabViewBottomAccessory(isEnabled: showsMiniPlayer) {
                    MiniPlayerPill()
                }
        } else if #available(iOS 26.0, *) {
            tabs
                .tabViewBottomAccessory {
                    if showsMiniPlayer {
                        MiniPlayerPill()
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
        if usesNativeTabAccessory || !showsMiniPlayer {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { AppBackground() }
        } else {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { AppBackground() }
                .safeAreaInset(edge: .bottom, spacing: 8) {
                    MiniPlayerPill()
                        .modifier(LiquidGlassPill())
                        .padding(.horizontal, 16)
                        .shadow(color: Color.black.opacity(0.35), radius: 16, y: 8)
                }
        }
    }
}

/// Compact floating mini-player shown above the tab bar on Library, Favorites and Settings.
struct MiniPlayerPill: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        if let track = model.currentTrack {
            HStack(spacing: 4) {
                Button {
                    model.openNowPlaying()
                } label: {
                    HStack(spacing: 10) {
                        MiniPlayerArtwork(artworkName: track.artworkName)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.leading, 8)
                    .frame(height: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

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
            }
            .padding(.trailing, 8)
            .frame(height: 56)
        }
    }
}

/// Square mini-player artwork that never stretches or compresses inside the pill.
struct MiniPlayerArtwork: View {
    let artworkName: String?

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
        .frame(width: 40, height: 40)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .fixedSize()
    }
}

/// Full-screen Now Playing container. Swiping from the left edge slides the screen away
/// to reveal the tab underneath, like a native navigation pop gesture.
struct NowPlayingContainer: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @State private var dragOffset: CGFloat = 0
    @State private var isDragging = false
    @State private var containerWidth: CGFloat = 390

    private let edgeGestureWidth: CGFloat = 18

    private var progress: CGFloat {
        min(1, max(0, dragOffset / max(containerWidth, 1)))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
                .opacity(dragOffset >= containerWidth - 0.5 ? 0 : 0.45 * progress)
                .ignoresSafeArea()

            NowPlayingView()
                .environmentObject(model)
                .environmentObject(player)
                .background { AppBackground() }
                .overlay(alignment: .leading) {
                    Color.clear
                        .frame(width: edgeGestureWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(edgePanGesture)
                }
                .offset(x: dragOffset)
                .shadow(color: Color.black.opacity(dragOffset > 8 ? 0.4 : 0), radius: 18, x: -8)
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = max(geo.size.width, 1) }
                    .onChange(of: geo.size.width) { _, newValue in containerWidth = max(newValue, 1) }
            }
        )
        .onAppear { dragOffset = 0 }
    }

    private var edgePanGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .local)
            .onChanged { value in
                let dx = value.translation.width
                if !isDragging {
                    guard dx > 0, abs(dx) > abs(value.translation.height) else { return }
                    isDragging = true
                }
                dragOffset = max(0, dx)
            }
            .onEnded { value in
                guard isDragging else { return }
                isDragging = false
                let predicted = value.predictedEndTranslation.width
                let threshold = min(140, containerWidth * 0.32)
                if value.translation.width > threshold || predicted > containerWidth * 0.5 {
                    withAnimation(.easeOut(duration: 0.22)) {
                        dragOffset = max(containerWidth, 1)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                        model.closeNowPlaying()
                    }
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                }
            }
    }
}

/// Liquid Glass pill for iOS 26 with a material fallback for older iOS versions.
struct LiquidGlassPill: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().fill(
                        LinearGradient(
                            colors: [.white.opacity(0.26), .white.opacity(0.05), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.55), .white.opacity(0.12), .white.opacity(0.3)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                )
        }
    }
}

extension AppModel {
    var targetToastMessage: String? {
        importStatus
    }
}
