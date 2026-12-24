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

                Button {
                    model.shufflePlay(favorites)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "shuffle")
                        Text("Shuffle Play")
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(GlassBackground(cornerRadius: 18))
                }
                .buttonStyle(.plain)
                .disabled(favorites.isEmpty)
                .opacity(favorites.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Shuffle Play Favorites")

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
        .contentMargins(.bottom, 24, for: .scrollContent)
        .safeAreaPadding(.top, 8)
        .topScrollFadeBar()
    }
}
