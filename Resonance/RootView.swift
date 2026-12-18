import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Namespace private var playerNamespace

    var body: some View {
        ZStack {
            AppBackground()

            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    BottomBar(playerNamespace: playerNamespace)
                        .environmentObject(model)
                        .environmentObject(player)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
        }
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

    /// Keeps every tab alive so scroll position and local state survive tab switches.
    private var tabContent: some View {
        ZStack {
            LibraryView()
                .opacity(model.activeTab == .library ? 1 : 0)
                .allowsHitTesting(model.activeTab == .library)
                .accessibilityHidden(model.activeTab != .library)
            FavoritesView()
                .opacity(model.activeTab == .favorites ? 1 : 0)
                .allowsHitTesting(model.activeTab == .favorites)
                .accessibilityHidden(model.activeTab != .favorites)
            SettingsView()
                .opacity(model.activeTab == .settings ? 1 : 0)
                .allowsHitTesting(model.activeTab == .settings)
                .accessibilityHidden(model.activeTab != .settings)
        }
    }
}

// MARK: - Floating bottom bar

/// Floating Liquid Glass bottom bar. It stacks the mini-player above the 3-tab bar when
/// expanded, and morphs into a 52pt circle plus a compact pill in one row when minimized.
struct BottomBar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let playerNamespace: Namespace.ID
    @Namespace private var barNamespace
    @Namespace private var tabNamespace

    private let tabBarHeight: CGFloat = 62
    private let compactHeight: CGFloat = 52
    private let spacing: CGFloat = 10

    private var showsMiniPlayer: Bool {
        player.currentTrackId != nil && model.currentTrack != nil
    }

    private var minimized: Bool { model.bottomBarMinimized }

    private var expandedHeight: CGFloat {
        showsMiniPlayer ? 56 + spacing + tabBarHeight : tabBarHeight
    }

    private var barHeight: CGFloat {
        minimized ? compactHeight : expandedHeight
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if minimized {
                    minimizedTabButton
                        .frame(width: compactHeight, height: compactHeight)
                        .matchedGeometryEffect(id: "bottomTabBar", in: barNamespace)
                        .transition(.opacity)
                } else {
                    expandedTabBar
                        .frame(width: geo.size.width, height: tabBarHeight)
                        .matchedGeometryEffect(id: "bottomTabBar", in: barNamespace)
                        .transition(.opacity)
                }

                if showsMiniPlayer {
                    MiniPlayerPill(
                        compact: minimized,
                        playerNamespace: playerNamespace
                    )
                    .frame(
                        width: max(0, geo.size.width - (minimized ? compactHeight + spacing : 0)),
                        height: minimized ? compactHeight : 56
                    )
                    .offset(
                        x: minimized ? compactHeight + spacing : 0,
                        y: minimized ? 0 : -(tabBarHeight + spacing)
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
        }
        .frame(height: barHeight)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: minimized)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: showsMiniPlayer)
    }

    private var expandedTabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases) { tab in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        model.selectTab(tab)
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 17, weight: .semibold))
                        Text(tab.label)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(model.activeTab == tab ? Color.white : Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        if model.activeTab == tab {
                            TabSelectionIndicator()
                                .matchedGeometryEffect(id: "activeTabIndicator", in: tabNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.label)
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(LiquidGlassPill())
        .shadow(color: Color.black.opacity(0.28), radius: 18, y: 8)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.activeTab)
    }

    private var minimizedTabButton: some View {
        Button {
            model.expandBottomBar()
        } label: {
            Image(systemName: model.activeTab.iconName)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: compactHeight, height: compactHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(LiquidGlassPill())
        .shadow(color: Color.black.opacity(0.28), radius: 18, y: 8)
        .accessibilityLabel("\(model.activeTab.label) tab. Expand tab bar")
    }
}

/// Elevated Liquid Glass capsule that sits behind the selected tab item.
private struct TabSelectionIndicator: View {
    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: Capsule())
                    .overlay(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(rimHighlight)
            } else {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(Color.white.opacity(0.10)))
                    .overlay(rimHighlight)
            }
        }
    }

    private var rimHighlight: some View {
        Capsule().strokeBorder(
            LinearGradient(
                colors: [Color.white.opacity(0.25), Color.white.opacity(0.08), Color.white.opacity(0.02)],
                startPoint: .top,
                endPoint: .bottom
            ),
            lineWidth: 1
        )
    }
}

/// Floating mini-player pill. Works in the expanded stacked layout and in the compact
/// bottom-row layout. The content buttons never open Now Playing.
struct MiniPlayerPill: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    var compact: Bool = false
    let playerNamespace: Namespace.ID

    var body: some View {
        if let track = model.currentTrack {
            HStack(spacing: 4) {
                Button {
                    model.openNowPlaying()
                } label: {
                    HStack(spacing: 10) {
                        MiniPlayerArtwork(artworkName: track.artworkName, size: compact ? 36 : 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if !compact {
                                Text(track.artist)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.62))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.leading, 8)
                    .frame(maxHeight: .infinity)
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

                if !compact {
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
            }
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(LiquidGlassPill())
            .shadow(color: Color.black.opacity(0.28), radius: 18, y: 8)
            .matchedTransitionSource(id: "nowPlayingCard", in: playerNamespace)
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: compact)
        }
    }
}

/// Square mini-player artwork that never stretches or compresses inside the pill.
struct MiniPlayerArtwork: View {
    let artworkName: String?
    var size: CGFloat = 40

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
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .fixedSize()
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
