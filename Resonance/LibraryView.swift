import SwiftUI
import UniformTypeIdentifiers

/// Album grouping key shared by the album grid, album detail and Go to Album.
func albumKey(for track: Track) -> String {
    "\(track.album.lowercased())::\((track.albumArtist ?? track.artist).lowercased())"
}

/// Returns the album key for a track when it belongs to a real album in the library.
/// Tracks without an album (or with only the fallback album name) return nil.
func albumGroupKey(for track: Track, in tracks: [Track]) -> String? {
    let albumName = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !albumName.isEmpty, albumName.caseInsensitiveCompare("Single / Unknown Album") != .orderedSame else {
        return nil
    }
    let key = albumKey(for: track)
    return tracks.contains { albumKey(for: $0) == key } ? key : nil
}

func buildAlbumGroups(_ tracks: [Track]) -> [AlbumGroup] {
    var groups: [String: [Track]] = [:]
    for t in tracks {
        let key = albumKey(for: t)
        groups[key, default: []].append(t)
    }
    return groups.map { key, list -> AlbumGroup in
        let sorted = list.sorted { a, b in
            let da = a.discNumber ?? 1
            let db = b.discNumber ?? 1
            if da != db { return da < db }
            switch (a.trackNumber, b.trackNumber) {
            case let (x?, y?):
                if x != y { return x < y }
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        let first = sorted[0]
        let art = sorted.first(where: { $0.artworkName != nil })?.artworkName
        return AlbumGroup(
            key: key,
            name: first.album,
            artist: first.albumArtist ?? first.artist,
            artworkName: art,
            tracks: sorted
        )
    }
    .sorted { a, b in
        let ra = a.tracks.map { max($0.lastPlayedAt ?? 0, $0.addedAt) }.max() ?? 0
        let rb = b.tracks.map { max($0.lastPlayedAt ?? 0, $0.addedAt) }.max() ?? 0
        return ra > rb
    }
}

private var audioPickerTypes: [UTType] {
    var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff, .plainText, .data]
    for ext in ["m4a", "flac", "aac", "alac", "aif", "aifc", "ogg", "opus", "lrc", "ttml"] {
        if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
    }
    return types
}

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @State private var query = ""
    @State private var showFilePicker = false
    @State private var showFolderPicker = false
    @State private var rackPosition: String?
    @State private var pendingAlbumDeletion: AlbumGroup?

    private var albums: [AlbumGroup] { buildAlbumGroups(model.tracks) }

    /// Album detail sheet driven by AppModel so Go to Album can open it from any tab.
    private var selectedAlbumBinding: Binding<AlbumGroup?> {
        Binding(
            get: { albums.first(where: { $0.key == model.selectedAlbumKey }) },
            set: { model.selectedAlbumKey = $0?.key }
        )
    }

    private var recentTracks: [Track] {
        Array(model.tracks
            .filter { $0.lastPlayedAt != nil }
            .sorted { ($0.lastPlayedAt ?? 0) > ($1.lastPlayedAt ?? 0) }
            .prefix(6))
    }

    private var allSongs: [Track] {
        model.tracks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private var searchResults: [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return allSongs.filter {
            $0.title.lowercased().contains(q)
                || $0.artist.lowercased().contains(q)
                || $0.album.lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                header
                    .padding(.bottom, 12)
                importRow
                if model.isImporting {
                    importingBanner
                        .padding(.top, 4)
                }
                searchField
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedQuery.isEmpty {
                    SectionTitle(title: "Results", subtitle: "\(searchResults.count)")
                    if searchResults.isEmpty {
                        Text("No songs match “\(query)”.")
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.vertical, 20)
                    } else {
                        let ids = searchResults.map { $0.id }
                        ForEach(searchResults) { track in
                            TrackRow(track: track, queueIds: ids)
                        }
                    }
                } else if model.tracks.isEmpty {
                    emptyState
                } else {
                    if !albums.isEmpty {
                        albumRack
                            .padding(.bottom, 8)
                    }
                    if !recentTracks.isEmpty {
                        SectionTitle(title: "Recently Played", subtitle: "\(recentTracks.count)")
                            .padding(.top, 4)
                        let ids = recentTracks.map { $0.id }
                        ForEach(recentTracks) { track in
                            TrackRow(track: track, queueIds: ids)
                        }
                    }
                    SectionTitle(title: "All Songs", subtitle: "\(allSongs.count)")
                        .padding(.top, 12)
                    let songIds = allSongs.map { $0.id }
                    ForEach(allSongs) { track in
                        TrackRow(track: track, queueIds: songIds)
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
        .sheet(isPresented: $showFilePicker) {
            DocumentPickerRepresentable(contentTypes: audioPickerTypes, allowsMultipleSelection: true) { urls in
                showFilePicker = false
                model.importPickedURLs(urls)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showFolderPicker) {
            FolderPickerRepresentable { url in
                showFolderPicker = false
                guard let url else { return }
                NSLog("[ImportFolder] picker returned %@ (directory=%@)", url.lastPathComponent, url.hasDirectoryPath ? "true" : "false")
                model.importFolderURL(url)
            }
            .ignoresSafeArea()
        }
        .sheet(item: selectedAlbumBinding) { album in
            AlbumDetailView(albumKey: album.key)
                .environmentObject(model)
                .environmentObject(player)
        }
        .alert(
            "Delete \u{201C}\(pendingAlbumDeletion?.name ?? "album")\u{201D}?",
            isPresented: Binding(
                get: { pendingAlbumDeletion != nil },
                set: { if !$0 { pendingAlbumDeletion = nil } }
            ),
            presenting: pendingAlbumDeletion
        ) { album in
            Button("Delete from Library", role: .destructive) {
                model.deleteAlbum(album)
                pendingAlbumDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                pendingAlbumDeletion = nil
            }
        } message: { album in
            Text("This removes \(album.tracks.count) \(album.tracks.count == 1 ? "track" : "tracks") from your library and deletes the imported copies stored in this app.")
        }
    }

    // MARK: Header & import

    private var header: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Library")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(model.tracks.count) \(model.tracks.count == 1 ? "song" : "songs") • \(albums.count) \(albums.count == 1 ? "album" : "albums")")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
        }
    }

    private var importRow: some View {
        HStack(spacing: 10) {
            Button {
                showFilePicker = true
            } label: {
                PrimaryButtonLabel(title: "Import Files", systemImage: "doc.badge.plus")
            }
            .buttonStyle(.plain)
            .disabled(model.isImporting)

            Button {
                showFolderPicker = true
            } label: {
                SecondaryButtonLabel(title: "Import Folder", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.plain)
            .disabled(model.isImporting)

            Spacer()
        }
    }

    private var importingBanner: some View {
        HStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(model.importStatus ?? "Preparing import…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.08)))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
            TextField("Search songs, artists, albums", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.07))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        )
    }

    // MARK: Sections

    private var albumRack: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: "Albums", subtitle: "Swipe the rack")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        Button {
                            model.selectedAlbumKey = album.key
                        } label: {
                            AlbumCard(album: album)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                model.playAlbum(album)
                            } label: {
                                Label("Play", systemImage: "play.fill")
                            }
                            Button {
                                model.shuffleAlbum(album)
                            } label: {
                                Label("Shuffle", systemImage: "shuffle")
                            }
                            Button(role: .destructive) {
                                pendingAlbumDeletion = album
                            } label: {
                                Label("Delete from Library", systemImage: "trash")
                            }
                        }
                        .id(album.key)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            content
                                .rotation3DEffect(
                                    .degrees(phase.value * -14),
                                    axis: (x: 0, y: 1, z: 0),
                                    perspective: 0.65
                                )
                                .scaleEffect(phase.isIdentity ? 1.0 : 0.88)
                                .opacity(phase.isIdentity ? 1.0 : 0.68)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $rackPosition, anchor: .center)
            .scrollClipDisabled()
            .padding(.horizontal, -20)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list")
                .font(.system(size: 42, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
            Text("Your library is empty")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            Text("Import songs or a whole folder from Files. Supported formats: M4A, MP3, FLAC, WAV, AAC. Sidecar LRC and TTML lyrics are picked up automatically.")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    showFilePicker = true
                } label: {
                    PrimaryButtonLabel(title: "Import Files", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.plain)
                Button {
                    showFolderPicker = true
                } label: {
                    SecondaryButtonLabel(title: "Import Folder", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 12)
    }
}

struct SectionTitle: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.white)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.42))
            }
            Spacer()
        }
        .padding(.horizontal, 2)
    }
}

struct AlbumCard: View {
    let album: AlbumGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(artworkName: album.artworkName, cornerRadius: 20, symbolSize: 30, maxPixelSize: 512)
                .frame(width: 184, height: 184)
                .shadow(color: Color.black.opacity(0.55), radius: 16, y: 10)
            Text(album.name)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(album.artist)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
            Text("\(album.tracks.count) \(album.tracks.count == 1 ? "track" : "tracks")")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
        }
        .frame(width: 184, alignment: .leading)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12))
    }
}

struct AlbumDetailView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    let albumKey: String

    private var album: AlbumGroup? {
        buildAlbumGroups(model.tracks).first(where: { $0.key == albumKey })
    }

    var body: some View {
        ZStack {
            AppBackground()
            if let album {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 16) {
                            ArtworkView(artworkName: album.artworkName, cornerRadius: 18, symbolSize: 34, maxPixelSize: 400)
                                .frame(width: 128, height: 128)
                                .shadow(color: Color.black.opacity(0.5), radius: 14, y: 8)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(album.name)
                                    .font(.system(size: 22, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(3)
                                Text(album.artist)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.65))
                                Text("\(album.tracks.count) \(album.tracks.count == 1 ? "track" : "tracks")")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 12) {
                            Button {
                                let ids = album.tracks.map { $0.id }
                                if let first = album.tracks.first {
                                    model.playFromList(track: first, queueIds: ids, originAlbum: album)
                                }
                                dismiss()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.fill")
                                    Text("Play Album")
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .foregroundStyle(.black)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Capsule().fill(Color.white))
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .disabled(album.tracks.isEmpty)
                            .opacity(album.tracks.isEmpty ? 0.45 : 1)
                            .accessibilityLabel("Play Album")

                            Button {
                                model.shufflePlay(album.tracks, originAlbum: album)
                                dismiss()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "shuffle")
                                    Text("Shuffle")
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(GlassBackground(cornerRadius: 22))
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .disabled(album.tracks.isEmpty)
                            .opacity(album.tracks.isEmpty ? 0.45 : 1)
                            .accessibilityLabel("Shuffle Play Album")
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 2)
                        let ids = album.tracks.map { $0.id }
                        ForEach(album.tracks) { track in
                            TrackRow(track: track, queueIds: ids, originAlbum: album)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 24)
                    .padding(.bottom, 30)
                }
                .scrollIndicators(.hidden)
                .safeAreaPadding(.top, 8)
                .topScrollFadeBar()
            } else {
                Text("Album no longer available")
                    .foregroundStyle(.white.opacity(0.6))
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .safeAreaPadding(.top, 8)
        }
    }
}
