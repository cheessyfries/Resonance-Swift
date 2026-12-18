import SwiftUI
import UIKit

/// Shared, lightweight progress state for the Now Playing hero transition.
/// Kept separate from AppModel so drag updates do not re-render the library lists.
final class NowPlayingTransition: ObservableObject {
    @Published var dismissProgress: CGFloat = 0
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Namespace private var nowPlayingNamespace

    private var showsMiniPlayer: Bool {
        player.currentTrackId != nil && model.currentTrack != nil
    }

    var body: some View {
        ZStack {
            AppBackground()

            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    BottomBar(
                        heroNamespace: nowPlayingNamespace,
                        transition: model.nowPlayingTransition
                    )
                    .environmentObject(model)
                    .environmentObject(player)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .allowsHitTesting(!model.showingNowPlaying)
                }

            if model.showingNowPlaying {
                NowPlayingContainer(
                    heroNamespace: nowPlayingNamespace,
                    transition: model.nowPlayingTransition
                )
                .environmentObject(model)
                .environmentObject(player)
                .zIndex(2)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.showingNowPlaying)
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
    let heroNamespace: Namespace.ID
    let transition: NowPlayingTransition
    @Namespace private var barNamespace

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
                        heroNamespace: heroNamespace,
                        transition: transition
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
                    model.selectTab(tab)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 17, weight: .semibold))
                        Text(tab.label)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(model.activeTab == tab ? Color.white : Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.label)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(LiquidGlassPill())
        .shadow(color: Color.black.opacity(0.28), radius: 18, y: 8)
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

/// Floating mini-player pill. Works in the expanded stacked layout and in the compact
/// bottom-row layout. The content buttons never open Now Playing.
struct MiniPlayerPill: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    var compact: Bool = false
    let heroNamespace: Namespace.ID
    @ObservedObject var transition: NowPlayingTransition

    private var sourceOpacity: Double {
        model.showingNowPlaying ? Double(transition.dismissProgress) : 1
    }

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
            .matchedGeometryEffect(id: "nowPlayingCard", in: heroNamespace)
            .opacity(sourceOpacity)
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

// MARK: - Now Playing hero container

/// Full-screen Now Playing card. It is matched to the mini-player pill with
/// matchedGeometryEffect, so it grows out of the pill and shrinks back into it.
struct NowPlayingContainer: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let heroNamespace: Namespace.ID
    @ObservedObject var transition: NowPlayingTransition

    @State private var dragOffset: CGSize = .zero
    @State private var interactiveProgress: CGFloat = 0
    @State private var dragKind: DragKind = .none
    @State private var containerSize: CGSize = .zero
    @State private var appearProgress: CGFloat = 0

    private enum DragKind { case none, downward, edge }

    private let edgeGestureWidth: CGFloat = 18

    private var cornerRadius: CGFloat {
        let appearRadius = 28 * max(0, 1 - appearProgress)
        let dismissedRadius = 38 * max(interactiveProgress, transition.dismissProgress)
        return min(64, appearRadius + dismissedRadius)
    }

    private var cardScale: CGFloat {
        1 - 0.10 * interactiveProgress
    }

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            ZStack(alignment: .topLeading) {
                Color.black
                    .opacity(0.45 * interactiveProgress)
                    .ignoresSafeArea()

                NowPlayingView()
                    .environmentObject(model)
                    .environmentObject(player)
                    .padding(.top, insets.top)
                    .padding(.bottom, insets.bottom)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background { AppBackground() }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .matchedGeometryEffect(id: "nowPlayingCard", in: heroNamespace, isSource: false)
                    .scaleEffect(cardScale, anchor: .bottom)
                    .offset(x: dragOffset.width, y: dragOffset.height)
                    .overlay(alignment: .leading) {
                        Color.clear
                            .frame(width: edgeGestureWidth)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .gesture(edgePanGesture)
                    }
                    .simultaneousGesture(downwardDragGesture)
            }
            .onAppear {
                containerSize = geo.size
                appearProgress = 0
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    appearProgress = 1
                }
            }
            .onChange(of: geo.size) { _, newValue in
                containerSize = newValue
            }
        }
        .ignoresSafeArea()
    }

    private var downwardDragGesture: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { value in
                if dragKind == .none {
                    let t = value.translation
                    guard t.height > 0, t.height > abs(t.width) * 1.15 else { return }
                    dragKind = .downward
                }
                guard dragKind == .downward else { return }
                let height = max(containerSize.height, 1)
                let offsetY = max(0, value.translation.height)
                dragOffset = CGSize(width: 0, height: offsetY)
                let progress = min(1, max(0, offsetY / (height * 0.42)))
                interactiveProgress = progress
                transition.dismissProgress = progress
            }
            .onEnded { value in
                guard dragKind == .downward else { return }
                let height = max(containerSize.height, 1)
                let predicted = value.predictedEndTranslation.height
                let threshold = max(110, height * 0.16)
                let shouldClose = interactiveProgress > 0.34
                    || value.translation.height > threshold
                    || predicted > height * 0.35
                if shouldClose {
                    finishDismiss()
                } else {
                    cancelDrag()
                }
            }
    }

    private var edgePanGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                if dragKind == .none {
                    let t = value.translation
                    guard t.width > 0, abs(t.width) > abs(t.height) * 1.15 else { return }
                    dragKind = .edge
                }
                guard dragKind == .edge else { return }
                let width = max(containerSize.width, 1)
                let dx = max(0, value.translation.width)
                dragOffset = CGSize(width: dx, height: 0)
                let progress = min(1, max(0, dx / (width * 0.34)))
                interactiveProgress = progress
                transition.dismissProgress = progress
            }
            .onEnded { value in
                guard dragKind == .edge else { return }
                let width = max(containerSize.width, 1)
                let predicted = value.predictedEndTranslation.width
                let threshold = min(140, width * 0.30)
                let shouldClose = interactiveProgress > 0.34
                    || value.translation.width > threshold
                    || predicted > width * 0.45
                if shouldClose {
                    finishDismiss()
                } else {
                    cancelDrag()
                }
            }
    }

    private func finishDismiss() {
        dragKind = .none
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            dragOffset = .zero
            interactiveProgress = 0
            model.closeNowPlaying()
        }
    }

    private func cancelDrag() {
        dragKind = .none
        withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
            dragOffset = .zero
            interactiveProgress = 0
            transition.dismissProgress = 0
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
