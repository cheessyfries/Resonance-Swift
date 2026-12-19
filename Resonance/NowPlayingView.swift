import SwiftUI
import Combine
import AVKit

struct NowPlayingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @ObservedObject private var stemManager = StemSeparationManager.shared
    @State private var showEQ = false
    @State private var isShowingLyrics = false
    @State private var isShowingLyricsFilePicker = false
    @State private var lyricsImportError: String?
    @State private var isShowingVocalReduction = false
    @State private var lastVocalReduction: Double = 0.5

    private var track: Track? { model.currentTrack }
    private var isVocalReductionActive: Bool { player.vocalReduction > 0.001 }
    private var isFullKaraoke: Bool { player.vocalReduction >= 0.999 }
    private var vocalPercent: Int { Int(((1.0 - player.vocalReduction) * 100.0).rounded()) }
    private var vocalReductionBinding: Binding<Double> {
        Binding(
            get: { player.vocalReduction },
            set: { newValue in
                if newValue > 0.02 { lastVocalReduction = newValue }
                player.setVocalReduction(newValue)
            }
        )
    }

    var body: some View {
        ZStack {
            AppBackground()
                .ignoresSafeArea()

            Group {
                if let track {
                    playerContent(track)
                } else {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .simultaneousGesture(leadingEdgeSwipeGesture)
        .sheet(isPresented: $showEQ) {
            EqualizerSheet()
                .environmentObject(model)
                .presentationDetents([.height(480)])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
        }
        .sheet(isPresented: $isShowingLyricsFilePicker) {
            LyricsDocumentPicker(
                onPick: { picked in
                    isShowingLyricsFilePicker = false
                    importLyricsFile(picked)
                },
                onCancel: {
                    isShowingLyricsFilePicker = false
                }
            )
            .ignoresSafeArea()
        }
    }

    // MARK: Lyrics file import

    private func presentLyricsImporter() {
        lyricsImportError = nil
        isShowingLyricsFilePicker = true
    }

    private func importLyricsFile(_ picked: PickedLyricsFile) {
        guard let track = model.currentTrack else { return }
        let fileName = picked.url.lastPathComponent
        if let errorMessage = picked.errorMessage, !errorMessage.isEmpty {
            lyricsImportError = errorMessage
            return
        }
        guard let decoded = picked.text else {
            lyricsImportError = "Could not read lyrics from \(fileName)."
            return
        }
        let clean = decoded.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            lyricsImportError = "\(fileName) has no lyrics text."
            return
        }
        let parseDuration: Double? = (player.currentTrackId == track.id && player.duration > 0)
            ? player.duration
            : (track.duration > 0 ? track.duration : nil)
        let parsedResult = LyricsParser.detectAndParseLyrics(clean, audioDurationSec: parseDuration)
        guard let raw = parsedResult.lyricsRaw, !raw.isEmpty else {
            lyricsImportError = "Could not parse lyrics from \(fileName)."
            return
        }
        let source = LyricsImportContent.source(for: clean, fileExtension: picked.url.pathExtension)
        model.saveLyrics(trackId: track.id, lyricsRaw: raw, source: source)
        lyricsImportError = nil
    }

    /// Non-blocking fallback for a swipe from the left edge (to the right).
    /// The system fullScreenCover keeps its own pull-down zoom dismissal.
    private var leadingEdgeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 30, coordinateSpace: .global)
            .onEnded { value in
                let t = value.translation
                guard value.startLocation.x < 28,
                      t.width > 80,
                      t.width > abs(t.height) * 1.3 else { return }
                model.closeNowPlaying()
            }
    }

    private func metadataLabel(for track: Track) -> String {
        let ext = track.fileExtension
        let format = ext.isEmpty ? track.format.uppercased() : ext.uppercased()
        if track.bitrateKbps > 0 {
            return "\(format) • \(track.bitrateKbps) kbps"
        }
        return format
    }

    // MARK: Player

    private func playerContent(_ track: Track) -> some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 20)
                .padding(.top, 10)

            if isShowingLyrics {
                lyricsSection(track)
                    .transition(.opacity)
            } else {
                artworkSection(track)
                    .transition(.opacity)
            }

            PlaybackProgressSection()
                .padding(.horizontal, 24)
                .padding(.top, 12)

            if let error = player.playbackError {
                Text(error)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .lineLimit(1)
                    .padding(.horizontal, 24)
                    .padding(.top, 4)
            }

            controlsSection
                .padding(.top, 10)

            if isShowingVocalReduction {
                vocalReductionPanel(track)
                    .padding(.horizontal, 30)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }

            utilityRow(track)
                .padding(.horizontal, 30)
                .padding(.top, 12)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func artworkSection(_ track: Track) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 6)

            ArtworkView(artworkName: track.artworkName, cornerRadius: 26, symbolSize: 26, maxPixelSize: 1000)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 330)
                .shadow(color: Color.black.opacity(0.6), radius: 26, y: 14)
                .scaleEffect(player.isPlaying ? 1.0 : 0.95)
                .animation(.spring(response: 0.45, dampingFraction: 0.8), value: player.isPlaying)
                .padding(.horizontal, 36)

            Spacer(minLength: 10)

            trackMetadata(track)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func trackMetadata(_ track: Track) -> some View {
        VStack(spacing: 4) {
            Text(track.title)
                .font(.system(size: 23, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(track.artist)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
            Text(track.album)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
                .lineLimit(1)
            Text(metadataLabel(for: track))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.07)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                .padding(.top, 4)
        }
        .padding(.horizontal, 24)
    }

    private func lyricsSection(_ track: Track) -> some View {
        VStack(spacing: 0) {
            compactTrackHeader(track)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 6)
            NowPlayingLyricsArea(
                track: track,
                importError: $lyricsImportError,
                onImportLyricsFile: presentLyricsImporter
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func compactTrackHeader(_ track: Track) -> some View {
        HStack(spacing: 12) {
            ArtworkView(artworkName: track.artworkName, cornerRadius: 12, symbolSize: 34, maxPixelSize: 200)
                .frame(width: 48, height: 48)
                .shadow(color: Color.black.opacity(0.4), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                Text(metadataLabel(for: track))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                    .padding(.top, 2)
            }
            Spacer(minLength: 4)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                model.closeNowPlaying()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 1) {
                Text("NOW PLAYING")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(.white.opacity(0.5))
                if let queueAlbum = model.playbackOriginAlbum {
                    Text("From \(queueAlbum.name)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                }
            }
            Spacer()
            AirPlayButton()
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(player.isAirPlayActive ? 0.2 : 0.07)))
            Button {
                showEQ = true
            } label: {
                Image(systemName: "slider.vertical.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(player.eqEnabled ? Color.white : Color.white.opacity(0.45))
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
    }

    private var controlsSection: some View {
        HStack(spacing: 14) {
            Button {
                model.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(player.shuffle ? Color.accentColor : Color.white.opacity(0.65))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)

            Button {
                player.prev()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)

            Button {
                player.togglePlay()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 68, height: 68)
                        .shadow(color: Color.white.opacity(0.25), radius: 16, y: 4)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(.black)
                        .offset(x: player.isPlaying ? 0 : 2)
                }
            }
            .buttonStyle(.plain)

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    isShowingLyrics.toggle()
                }
            } label: {
                Image(systemName: "text.quote")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isShowingLyrics ? Color.white : Color.white.opacity(0.8))
                    .frame(width: 40, height: 40)
                    .background(
                        Capsule().fill(isShowingLyrics ? Color.white.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        Capsule().strokeBorder(isShowingLyrics ? Color.white.opacity(0.28) : Color.clear, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isShowingLyrics ? "Hide lyrics" : "Show lyrics")

            Button {
                toggleVocalReduction()
            } label: {
                Image(systemName: isVocalReductionActive ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isFullKaraoke ? Color.accentColor : (isVocalReductionActive ? Color.white : Color.white.opacity(0.8)))
                    .frame(width: 40, height: 40)
                    .background(
                        Capsule().fill(isVocalReductionActive ? Color.white.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        Capsule().strokeBorder(isVocalReductionActive ? Color.white.opacity(0.28) : Color.clear, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isVocalReductionActive ? "Turn off vocal reduction" : "Turn on vocal reduction")
            .accessibilityValue("Vocal \(vocalPercent)%")
        }
    }

    // MARK: Vocal reduction

    /// Off resets to 0.0 (normal stereo mix). On restores the last non-zero slider value.
    private func toggleVocalReduction() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            if isShowingVocalReduction || isVocalReductionActive {
                isShowingVocalReduction = false
                player.setVocalReduction(0)
            } else {
                isShowingVocalReduction = true
                let restore = lastVocalReduction > 0.02 ? lastVocalReduction : 0.5
                player.setVocalReduction(restore)
            }
        }
    }

    private func vocalReductionPanel(_ track: Track) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(isFullKaraoke ? Color.accentColor : Color.white.opacity(0.75))
                    .fixedSize(horizontal: true, vertical: false)
                Text("Vocal Reduction")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Text("Vocal \(vocalPercent)%")
                    .font(.system(size: 12, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentTransition(.numericText())
                    .animation(.easeOut(duration: 0.15), value: vocalPercent)
                    .frame(width: 78, alignment: .trailing)
                if isVocalReductionActive {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            player.setVocalReduction(0)
                            isShowingVocalReduction = false
                        }
                    } label: {
                        Text("Reset")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Reset vocal reduction")
                }
            }
            HStack(spacing: 6) {
                Text(player.isUsingAIStems ? "AI Stems" : "Instant")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.4)
                    .foregroundStyle(player.isUsingAIStems ? Color.green : Color.white.opacity(0.7))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill((player.isUsingAIStems ? Color.green : Color.white).opacity(0.14)))
                if isFullKaraoke {
                    Text("Karaoke")
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor.opacity(0.45)))
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Slider(value: vocalReductionBinding, in: 0...1)
                    .tint(.white)
                    .accessibilityLabel("Vocal Reduction")
                    .accessibilityValue("Vocal \(vocalPercent)%")
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            stemControls(for: track)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.28), Color.white.opacity(0.06)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
        )
    }

    @ViewBuilder
    private func stemControls(for track: Track) -> some View {
        let hasStems = stemManager.hasStems(for: track.id)
        let isSeparating = stemManager.separatingTracks.contains(track.id)
        let isDownloadingModel = stemManager.isDownloading
        let progress: Double = isDownloadingModel
            ? stemManager.modelDownloadProgress
            : (stemManager.separationProgress[track.id] ?? 0)
        let error = stemManager.separationErrors[track.id]
        if hasStems {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.green)
                Text(player.isUsingAIStems ? "AI stems active" : "AI stems ready")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        } else if isSeparating {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(stemStatusText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer(minLength: 0)
                    Text("\(Int((max(0, min(1, progress)) * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                ProgressView(value: max(0, min(1, progress)))
                    .tint(Color.accentColor)
            }
            .padding(.top, 2)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    if let liveURL = player.currentAudioURL {
                        stemManager.separateStems(url: liveURL, trackID: track.id)
                    } else {
                        stemManager.reportSeparationError(
                            trackID: track.id,
                            message: "AI stem separation failed: the player has no live audio URL for this track. Play the track first, then try again."
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .bold))
                        Text("Separate Stems (AI)")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.35))
                    )
                }
                .buttonStyle(.plain)
                if let error {
                    Text(error)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.red.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
        }
    }

    private var stemStatusText: String {
        if case .downloading(_) = stemManager.modelStatus {
            return "Downloading AI model…"
        }
        return "Separating stems…"
    }

    private func utilityRow(_ track: Track) -> some View {
        let skip = model.prefs.skipIntervalSeconds
        return HStack(spacing: 12) {
            Button {
                player.skipBy(-Double(skip))
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gobackward")
                        .font(.system(size: 14, weight: .semibold))
                    Text("−\(skip)s")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Button {
                player.skipBy(Double(skip))
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "goforward")
                        .font(.system(size: 14, weight: .semibold))
                    Text("+\(skip)s")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Button {
                model.toggleFavorite(trackId: track.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: track.isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 14, weight: .semibold))
                    Text(track.isFavorite ? "Favorited" : "Favorite")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(track.isFavorite ? Color.pink : Color.white.opacity(0.8))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill((track.isFavorite ? Color.pink : Color.white).opacity(track.isFavorite ? 0.18 : 0.07))
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
            Text("Nothing Playing")
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.white)
            Text("Pick a song from your library to start listening.")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
            Button {
                model.closeNowPlaying()
                model.activeTab = .library
            } label: {
                SecondaryButtonLabel(title: "Open Library", systemImage: "books.vertical")
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Playback progress

/// Isolated progress scrubber. Only this small view observes the high-frequency
/// time publisher, so the rest of Now Playing does not re-render every frame.
private struct PlaybackProgressSection: View {
    @EnvironmentObject private var player: PlayerEngine
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var currentTime: Double = 0

    private var displayedTime: Double {
        isScrubbing ? scrubValue : currentTime
    }

    private var timeBinding: Binding<Double> {
        Binding(
            get: { isScrubbing ? scrubValue : currentTime },
            set: { newValue in
                isScrubbing = true
                scrubValue = newValue
            }
        )
    }

    var body: some View {
        VStack(spacing: 4) {
            Slider(
                value: timeBinding,
                in: 0...max(player.duration, 0.5),
                onEditingChanged: { editing in
                    if !editing {
                        player.seek(to: scrubValue)
                        currentTime = scrubValue
                        isScrubbing = false
                    }
                }
            )
            .tint(.white)
            HStack {
                Text(formatTime(displayedTime))
                Spacer()
                Text(formatTime(player.duration))
            }
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.5))
        }
        .onAppear { currentTime = player.currentTime }
        .onReceive(player.timePublisher) { newValue in
            if !isScrubbing { currentTime = newValue }
        }
    }
}

// MARK: - Equalizer sheet

struct EqualizerSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var gains: [Double] = Array(repeating: 0, count: 10)

    private let gainRange: ClosedRange<Double> = -12...12

    var body: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Equalizer")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.white)
                        Text("10-band native audio processing")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { model.prefs.eqEnabled },
                        set: { _ in model.toggleEqEnabled() }
                    ))
                    .labelsHidden()
                    .tint(Color.accentColor)
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }

                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(eqPresets) { preset in
                            Button {
                                gains = preset.gains
                                model.updateEqGains(preset.gains)
                            } label: {
                                Text(preset.name)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(model.prefs.eqGains == preset.gains ? Color.black : Color.white.opacity(0.8))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        Capsule().fill(model.prefs.eqGains == preset.gains ? Color.white : Color.white.opacity(0.09))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)

                HStack(spacing: 0) {
                    ForEach(0..<10, id: \.self) { i in
                        VStack(spacing: 6) {
                            Text(String(format: "%+.0f", gains.indices.contains(i) ? gains[i] : 0))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Slider(
                                value: Binding(
                                    get: { gains.indices.contains(i) ? gains[i] : 0 },
                                    set: { newValue in
                                        var updated = gains
                                        while updated.count < 10 { updated.append(0) }
                                        updated[i] = Preferences.clampEqGain(newValue)
                                        gains = updated
                                        model.updateEqGains(updated)
                                    }
                                ),
                                in: gainRange,
                                step: 0.5
                            )
                            .rotationEffect(.degrees(-90))
                            .frame(width: 130, height: 26)
                            .frame(width: 28, height: 132)
                            .tint(Color.accentColor)
                            .disabled(!model.prefs.eqEnabled)
                            .opacity(model.prefs.eqEnabled ? 1 : 0.4)
                            Text(eqBandLabels.indices.contains(i) ? eqBandLabels[i] : "")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 4)
                .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    Button {
                        gains = Array(repeating: 0, count: 10)
                        model.updateEqGains(gains)
                    } label: {
                        SecondaryButtonLabel(title: "Reset", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text("−12 dB  …  +12 dB")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 26)
            .padding(.bottom, 16)
        }
        .onAppear {
            gains = model.prefs.eqGains
        }
    }
}
