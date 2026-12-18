import SwiftUI

struct FavoritesView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine

    private var favorites: [Track] {
        model.tracks
            .filter { $0.isFavorite }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Favorites")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.white)
                        Text("\(favorites.count) \(favorites.count == 1 ? "song" : "songs")")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer()
                }
                .padding(.bottom, 4)

                if favorites.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "heart")
                            .font(.system(size: 42, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.35))
                        Text("No favorites yet")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                        Text("Tap the heart on any song to keep it here.")
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                        Button {
                            model.activeTab = .library
                        } label: {
                            SecondaryButtonLabel(title: "Browse Library", systemImage: "books.vertical")
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    let ids = favorites.map { $0.id }
                    ForEach(favorites) { track in
                        TrackRow(track: track, queueIds: ids)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, 160, for: .scrollContent)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y
        } action: { oldValue, newValue in
            model.handleBottomBarScroll(previousOffset: oldValue, currentOffset: newValue)
        }
    }
}
