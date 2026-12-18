import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        ZStack(alignment: .bottom) {
            AppBackground()

            Group {
                switch model.activeTab {
                case .library:
                    LibraryView()
                case .favorites:
                    FavoritesView()
                case .playing:
                    NowPlayingView()
                case .settings:
                    SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 86)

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
                FloatingTabBar()
            }
            .padding(.bottom, 4)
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
}

struct FloatingTabBar: View {
    @EnvironmentObject private var model: AppModel
    @Namespace private var tabNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases) { tab in
                let selected = model.activeTab == tab
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        model.activeTab = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 17, weight: .semibold))
                            .frame(height: 20)
                        Text(tab.label)
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.52))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.clear)
                                .modifier(LiquidGlassActivePill())
                                .matchedGeometryEffect(id: "activeTab", in: tabNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .modifier(LiquidGlassPill())
        .padding(.horizontal, 24)
        .shadow(color: Color.black.opacity(0.35), radius: 18, y: 8)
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

/// Sliding active tab pill: tinted Liquid Glass on iOS 26, glowing translucent glass on iOS 18.
struct LiquidGlassActivePill: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.tint(.white.opacity(0.18)), in: Capsule())
        } else {
            content
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 0.8))
        }
    }
}

extension AppModel {
    var targetToastMessage: String? {
        importStatus
    }
}
