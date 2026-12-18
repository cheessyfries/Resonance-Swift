import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        TabView(selection: $model.activeTab) {
            SwiftUI.Tab("Library", systemImage: Tab.library.iconName, value: Tab.library) {
                tabContent { LibraryView() }
            }
            SwiftUI.Tab("Favorites", systemImage: Tab.favorites.iconName, value: Tab.favorites) {
                tabContent { FavoritesView() }
            }
            SwiftUI.Tab("Playing", systemImage: Tab.playing.iconName, value: Tab.playing) {
                tabContent { NowPlayingView() }
            }
            SwiftUI.Tab("Settings", systemImage: Tab.settings.iconName, value: Tab.settings) {
                tabContent { SettingsView() }
            }
        }
        .tint(.white)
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
    private func tabContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            AppBackground()
            content()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let target = model.targetToastMessage {
                    Text(target)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                if model.currentTrack != nil {
                    MiniPlayerPill()
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.currentTrack != nil)
        }
    }
}

/// Compact floating mini-player that sits directly above the native Liquid Glass tab bar.
struct MiniPlayerPill: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        if let track = model.currentTrack {
            HStack(spacing: 2) {
                Button {
                    model.activeTab = .playing
                } label: {
                    HStack(spacing: 10) {
                        ArtworkView(artworkName: track.artworkName, cornerRadius: 10, symbolSize: 36)
                            .frame(width: 40, height: 40)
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
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.togglePlay()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.trailing, 4)
            .modifier(LiquidGlassPill())
            .shadow(color: Color.black.opacity(0.35), radius: 16, y: 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Floating iOS 26 Liquid Glass pill with a refractive material fallback and specular rim.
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
