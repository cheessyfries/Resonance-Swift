import SwiftUI

struct TrackOptionsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showDeleteConfirm = false
    let target: OptionsTarget

    private var track: Track? {
        model.tracks.first(where: { $0.id == target.trackId })
    }

    var body: some View {
        ZStack {
            AppBackground()
            if let track {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        ArtworkView(artworkName: track.artworkName, cornerRadius: 12, symbolSize: 34, maxPixelSize: 200)
                            .frame(width: 58, height: 58)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.system(size: 17, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                            Text(track.artist)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                            Text(track.formatBadge)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.4))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 4)

                    optionRow(icon: "gobackward.10", title: "Back 10 Seconds", tint: .white) {
                        player.skipBy(-10)
                        dismiss()
                    }

                    optionRow(icon: "goforward.10", title: "Forward 10 Seconds", tint: .white) {
                        player.skipBy(10)
                        dismiss()
                    }

                    optionRow(icon: "play.fill", title: "Play Now", tint: .white) {
                        let queue = target.queueIds ?? [track.id]
                        model.playbackOriginAlbum = target.originAlbum
                        player.play(trackId: track.id, queueIds: queue, autoplay: true)
                        dismiss()
                    }

                    optionRow(icon: "text.line.first.and.arrowtriangle.forward", title: "Play Next", tint: .white) {
                        if player.currentTrackId == nil {
                            let queue = target.queueIds ?? [track.id]
                            model.playbackOriginAlbum = target.originAlbum
                            player.play(trackId: track.id, queueIds: queue, autoplay: true)
                        } else {
                            player.queuePlayNext(track.id)
                        }
                        dismiss()
                    }

                    optionRow(
                        icon: track.isFavorite ? "heart.fill" : "heart",
                        title: track.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                        tint: track.isFavorite ? .pink : .white
                    ) {
                        model.toggleFavorite(trackId: track.id)
                        dismiss()
                    }

                    if model.canGoToAlbum(track: track) {
                        optionRow(icon: "square.stack", title: "Go to Album", tint: .white) {
                            dismiss()
                            model.goToAlbum(trackId: track.id)
                        }
                    }

                    optionRow(icon: "text.badge.xmark", title: "Clear Saved Lyrics", tint: .white) {
                        model.clearLyrics(trackId: track.id)
                        dismiss()
                    }

                    optionRow(icon: "trash", title: "Delete from Library", tint: .red) {
                        showDeleteConfirm = true
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.top, 26)
                .padding(.bottom, 16)
            } else {
                Text("Track no longer in library")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .confirmationDialog("Delete \u{201C}\(track?.title ?? "song")\u{201D}?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete from Library", role: .destructive) {
                model.deleteTrack(trackId: target.trackId)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the imported audio file and cached artwork from this device.")
        }
    }

    private func optionRow(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26)
                Text(title)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(tint)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
