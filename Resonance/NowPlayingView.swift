import SwiftUI
import Combine
import AVKit
import AVFoundation

@MainActor
struct NowPlayingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @State private var isShowingLyrics = false
    @State private var isShowingLyricsFilePicker = false
    @State private var isShowingEqualizer = false
    @State private var lyricsImportError: String?
    @State private var isShowingStemModelImporter = false
    @State private var singPreparationTask: Task<Void, Never>?
    @State private var isPreparingSing = false
    @State private var singMessage: String?

    private var track: Track? { model.currentTrack }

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
        .sheet(isPresented: $isShowingEqualizer) {
            EqualizerPanel()
                .environmentObject(model)
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(30)
                .presentationBackground(.ultraThinMaterial)
        }
        .sheet(item: $model.optionsTarget) { target in
            TrackOptionsSheet(target: target)
                .environmentObject(model)
                .environmentObject(player)
                .presentationDetents([.height(500)])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
        }
        .sheet(isPresented: $isShowingStemModelImporter) {
            StemModelDocumentPicker(
                onPick: { url in
                    isShowingStemModelImporter = false
                    handleStemModelPicked(url)
                },
                onCancel: { isShowingStemModelImporter = false }
            )
            .ignoresSafeArea()
        }
        .onChange(of: player.currentTrackId) { _, newId in
            StemSeparatorService.shared.cancelIfTrackChanged(to: newId)
            if isPreparingSing {
                singPreparationTask?.cancel()
                singPreparationTask = nil
                StemSeparatorService.shared.cancel()
                StemModelManager.shared.cancelPreparation()
                isPreparingSing = false
            }
            singMessage = nil
        }
    }

    // MARK: Sing mode

    private func handleSingButtonTap() {
        singMessage = nil
        if player.isSingModeActive {
            player.deactivateSingMode()
            return
        }
        guard let track = model.currentTrack else { return }
        if StemSeparatorService.shared.cachedStems(for: track) != nil {
            activateCachedSingMode(for: track)
            return
        }
        guard !isPreparingSing else { return }
        startSingPreparation(for: track)
    }

    private func startSingPreparationForCurrentTrack() {
        guard let track = model.currentTrack else { return }
        if StemSeparatorService.shared.cachedStems(for: track) != nil {
            activateCachedSingMode(for: track)
            return
        }
        guard !isPreparingSing else { return }
        startSingPreparation(for: track)
    }

    /// Tries cached stems first. If the stems were removed as corrupt during
    /// the start attempt, run separation again instead of showing an error.
    private func activateCachedSingMode(for track: Track) {
        if player.activateSingMode() { return }
        if StemSeparatorService.shared.cachedStems(for: track) == nil {
            guard !isPreparingSing else { return }
            startSingPreparation(for: track)
        } else {
            singMessage = singModeStartFailureMessage(for: track)
        }
    }

    /// Builds a readable Sing mode failure message that includes the real
    /// audio engine or stem file error when one is available.
    private func singModeStartFailureMessage(for track: Track) -> String {
        if let playbackError = player.playbackError, !playbackError.isEmpty {
            return "Could not start Sing mode: \(playbackError)"
        }
        if let stems = StemSeparatorService.shared.cachedStems(for: track) {
            do {
                let vocal = try AVAudioFile(forReading: stems.vocals)
                let instrumental = try AVAudioFile(forReading: stems.instrumental)
                if vocal.length == 0 || instrumental.length == 0 {
                    return "Could not start Sing mode: stem read problem: a separated stem file is empty."
                }
                return "Could not start Sing mode: the audio engine could not schedule the stem playback."
            } catch {
                return "Could not start Sing mode: stem read problem: \(error.localizedDescription)"
            }
        }
        return "Could not start Sing mode: the separated stem files were not found."
    }

    private func cancelSingPreparation() {
        singPreparationTask?.cancel()
        singPreparationTask = nil
        StemSeparatorService.shared.cancel()
        StemModelManager.shared.cancelPreparation()
        isPreparingSing = false
        singMessage = nil
    }

    private func playableAudioURL(for track: Track) -> URL? {
        let fm = FileManager.default
        let primary = model.store.audioURL(for: track)
        if fm.fileExists(atPath: primary.path) { return primary }
        let fallback = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Resonance/Audio")
            .appendingPathComponent(primary.lastPathComponent)
        if fm.fileExists(atPath: fallback.path) { return fallback }
        return nil
    }

    private func startSingPreparation(for track: Track) {
        guard let audioURL = playableAudioURL(for: track) else {
            singMessage = "Audio file is missing for \(track.title)."
            return
        }
        singMessage = nil
        isPreparingSing = true
        singPreparationTask?.cancel()
        let separator = StemSeparatorService.shared
        let modelManager = StemModelManager.shared
        singPreparationTask = Task { @MainActor in
            defer {
                isPreparingSing = false
                singPreparationTask = nil
            }
            do {
                let modelURL = try await modelManager.ensureModel()
                try Task.checkCancellation()
                _ = try await separator.separate(track: track, audioURL: audioURL, modelURL: modelURL).value
                try Task.checkCancellation()
                guard model.currentTrack?.id == track.id, player.currentTrackId == track.id else { return }
                if !player.activateSingMode() {
                    singMessage = singModeStartFailureMessage(for: track)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    singMessage = "Could not start Sing mode: \(error.localizedDescription)"
                }
            }
        }
    }

    private func handleStemModelPicked(_ url: URL) {
        singMessage = nil
        isPreparingSing = true
        singPreparationTask?.cancel()
        let modelManager = StemModelManager.shared
        let separator = StemSeparatorService.shared
        singPreparationTask = Task { @MainActor in
            defer {
                isPreparingSing = false
                singPreparationTask = nil
            }
            do {
                try Task.checkCancellation()
                _ = try await modelManager.importModel(from: url)
                try Task.checkCancellation()
                guard let track = model.currentTrack, player.currentTrackId == track.id else { return }
                if separator.cachedStems(for: track) != nil {
                    activateCachedSingMode(for: track)
                    return
                }
                guard let audioURL = playableAudioURL(for: track) else {
                    singMessage = "Audio file is missing for \(track.title)."
                    return
                }
                let modelURL = try await modelManager.ensureModel()
                try Task.checkCancellation()
                _ = try await separator.separate(track: track, audioURL: audioURL, modelURL: modelURL).value
                try Task.checkCancellation()
                guard model.currentTrack?.id == track.id, player.currentTrackId == track.id else { return }
                if !player.activateSingMode() {
                    singMessage = singModeStartFailureMessage(for: track)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    singMessage = "Could not start Sing mode: \(error.localizedDescription)"
                }
            }
        }
    }

    @ViewBuilder
    private func singStatusArea(_ track: Track) -> some View {
        if player.isSingModeActive {
            SingVocalSlider()
        } else if isPreparingSing {
            SingPreparationPill(
                modelManager: StemModelManager.shared,
                separator: StemSeparatorService.shared,
                onCancel: { cancelSingPreparation() }
            )
        } else if let message = singMessage {
            SingMessagePill(
                message: message,
                onImport: { isShowingStemModelImporter = true },
                onRetry: { startSingPreparationForCurrentTrack() }
            )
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

            singStatusArea(track)
                .padding(.horizontal, 24)
                .padding(.top, 10)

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
                .overlay {
                    if let animatedURL = AnimatedArtworkResolver.animatedArtworkURL(for: track) {
                        AnimatedArtworkOverlay(url: animatedURL)
                            .id("\(track.id)|\(animatedURL.path)")
                            .transition(.opacity)
                    }
                }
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
            lyricsOffsetBar
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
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
            HStack(spacing: 10) {
                singButton
                equalizerButton
                AirPlayButton()
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(player.isAirPlayActive ? 0.2 : 0.07)))
                optionsButton
            }
        }
    }

    private var optionsButton: some View {
        Button {
            if let track = model.currentTrack {
                model.openOptions(track: track, queueIds: nil, originAlbum: model.playbackOriginAlbum)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.07)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Track options")
    }

    private var lyricsOffsetBar: some View {
        HStack(spacing: 8) {
            Text("LYRICS SYNC")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(.white.opacity(0.45))
            Spacer(minLength: 4)
            Button {
                model.changeLyricsOffset(model.lyricsOffsetMs - 100)
            } label: {
                offsetChipLabel("−0.1s")
            }
            .buttonStyle(.plain)
            .disabled(model.lyricsOffsetMs <= -5000)
            .opacity(model.lyricsOffsetMs <= -5000 ? 0.4 : 1)
            .accessibilityLabel("Lyrics sync 0.1 seconds earlier")

            Button {
                model.changeLyricsOffset(0)
            } label: {
                Text(formatOffset(model.lyricsOffsetMs))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 54)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Lyrics sync offset")
            .accessibilityValue(formatOffset(model.lyricsOffsetMs))
            .accessibilityHint("Tap to reset to zero")

            Button {
                model.changeLyricsOffset(model.lyricsOffsetMs + 100)
            } label: {
                offsetChipLabel("+0.1s")
            }
            .buttonStyle(.plain)
            .disabled(model.lyricsOffsetMs >= 5000)
            .opacity(model.lyricsOffsetMs >= 5000 ? 0.4 : 1)
            .accessibilityLabel("Lyrics sync 0.1 seconds later")
        }
    }

    private func offsetChipLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.09)))
    }

    private var singButton: some View {
        Button {
            handleSingButtonTap()
        } label: {
            Image(systemName: "music.mic")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(player.isSingModeActive ? Color.accentColor : Color.white.opacity(0.8))
                .frame(width: 38, height: 38)
                .background(
                    Circle().fill(player.isSingModeActive ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.07))
                )
                .overlay(
                    Circle().strokeBorder(
                        player.isSingModeActive ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.10),
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.isSingModeActive ? "Turn off Sing mode" : "Sing mode")
        .accessibilityHint("Separates vocals and instrumental for karaoke playback")
    }

    private var equalizerButton: some View {
        Button {
            isShowingEqualizer = true
        } label: {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.isEQActive ? Color.accentColor : Color.white.opacity(0.8))
                .frame(width: 38, height: 38)
                .background(
                    Circle().fill(model.isEQActive ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.07))
                )
                .overlay(
                    Circle().strokeBorder(
                        model.isEQActive ? Color.accentColor.opacity(0.35) : Color.clear,
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Graphic Equalizer")
        .accessibilityValue(equalizerAccessibilityValue)
        .accessibilityHint("Opens the 10-band equalizer")
    }

    private var controlsSection: some View {
        ZStack {
            HStack(spacing: 0) {
                shuffleButton
                Spacer(minLength: 0)
                lyricsButton
            }
            HStack(spacing: 10) {
                previousButton
                playPauseButton
                nextButton
            }
        }
        .padding(.horizontal, 20)
    }

    private var shuffleButton: some View {
        Button {
            model.toggleShuffle()
        } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(player.shuffle ? Color.accentColor : Color.white.opacity(0.65))
                .frame(width: 40, height: 40)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.shuffle ? "Disable shuffle" : "Enable shuffle")
    }

    private var previousButton: some View {
        Button {
            player.prev()
        } label: {
            Image(systemName: "backward.fill")
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 42, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Previous track")
    }

    private var playPauseButton: some View {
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
        .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
    }

    private var nextButton: some View {
        Button {
            player.next()
        } label: {
            Image(systemName: "forward.fill")
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 42, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Next track")
    }

    private var lyricsButton: some View {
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
    }

    private var equalizerAccessibilityValue: String {
        if !model.eqEnabled {
            return "Off"
        }
        return model.isEQActive ? "\(model.activeEQPresetName), on" : "Flat, on"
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

// MARK: - Sing controls

@MainActor
private struct SingVocalSlider: View {
    @EnvironmentObject private var player: PlayerEngine

    private var percent: Int {
        Int((max(0, min(1, player.vocalVolume)) * 100).rounded())
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "music.mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("Vocals")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            Slider(
                value: Binding(
                    get: { Double(player.vocalVolume) },
                    set: { player.vocalVolume = Float($0) }
                ),
                in: 0...1
            )
            .tint(Color.accentColor)
            .accessibilityLabel("Vocal level")
            .accessibilityValue("\(percent) percent")
            Text("\(percent)%")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.75))
                .frame(minWidth: 38, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(GlassBackground(cornerRadius: 20))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

@MainActor
private struct SingPreparationPill: View {
    @ObservedObject var modelManager: StemModelManager
    @ObservedObject var separator: StemSeparatorService
    let onCancel: () -> Void

    private var progress: Double {
        switch modelManager.state {
        case .downloading(let value):
            return value
        case .compiling:
            return 0
        default:
            return separator.isSeparating ? separator.progress : 0
        }
    }

    private var percentText: String? {
        if separator.isSeparating {
            return "\(Int((separator.progress * 100).rounded()))%"
        }
        if case .downloading(let value) = modelManager.state {
            return "\(Int((value * 100).rounded()))%"
        }
        return nil
    }

    private var title: String {
        switch modelManager.state {
        case .downloading:
            return "Downloading Vocal Model..."
        case .compiling:
            return "Preparing Vocal Model..."
        case .failed(let message):
            return message
        case .ready, .notDownloaded:
            return separator.isSeparating ? "Separating Vocals..." : "Preparing Vocals..."
        }
    }

    private var isIndeterminate: Bool {
        if modelManager.state == .compiling { return true }
        return !separator.isSeparating && progress <= 0
    }

    var body: some View {
        HStack(spacing: 10) {
            SingProgressRing(progress: progress, indeterminate: isIndeterminate)
                .frame(width: 22, height: 22)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if let percentText {
                Text(percentText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
            }
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel Sing mode preparation")
        }
        .padding(.leading, 14)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .background(GlassBackground(cornerRadius: 20))
    }
}

private struct SingProgressRing: View {
    let progress: Double
    let indeterminate: Bool
    @State private var rotating = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.16), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: indeterminate ? 0.28 : max(0.05, min(1, progress)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .rotationEffect(.degrees(indeterminate && rotating ? 360 : 0))
                .animation(
                    indeterminate
                        ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                        : .easeOut(duration: 0.2),
                    value: rotating
                )
        }
        .onAppear {
            if indeterminate { rotating = true }
        }
    }
}

@MainActor
private struct SingMessagePill: View {
    let message: String
    var onImport: (() -> Void)?
    var onRetry: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.orange.opacity(0.9))
            Text(message)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onImport {
                Button("Import", action: onImport)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                    .buttonStyle(.plain)
            }
            if let onRetry {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(GlassBackground(cornerRadius: 20))
    }
}

// MARK: - Animated cover art

/// Finds a looping animated artwork file in the track's directory.
/// Order: cover.mp4, cover.mov, then <audioFilename>.mp4 / .mov.
private enum AnimatedArtworkResolver {
    static func animatedArtworkURL(for track: Track) -> URL? {
        let audioURL = LibraryStore.shared.audioURL(for: track)
        let directory = audioURL.deletingLastPathComponent()
        let fm = FileManager.default

        var names = ["cover.mp4", "cover.mov"]
        var bases: [String] = []
        let originalBase = (track.fileName as NSString).deletingPathExtension
        if !originalBase.isEmpty { bases.append(originalBase) }
        let storedBase = audioURL.deletingPathExtension().lastPathComponent
        if !storedBase.isEmpty, storedBase != originalBase { bases.append(storedBase) }
        for base in bases {
            names.append("\(base).mp4")
            names.append("\(base).mov")
        }

        for name in names {
            let url = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { return url }
        }
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        for name in names {
            let lower = name.lowercased()
            if let match = entries.first(where: { $0.lastPathComponent.lowercased() == lower }) {
                return match
            }
        }
        return nil
    }
}

/// Crossfades the looping video over the static artwork once it is ready to play.
/// Stays fully transparent on failure, so the static artwork remains visible.
private struct AnimatedArtworkOverlay: View {
    let url: URL
    @State private var isReady = false

    var body: some View {
        AnimatedArtworkLayer(url: url, isReady: $isReady)
            .opacity(isReady ? 1 : 0)
            .animation(.easeInOut(duration: 0.35), value: isReady)
            .allowsHitTesting(false)
    }
}

private struct AnimatedArtworkLayer: UIViewRepresentable {
    let url: URL
    @Binding var isReady: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .clear
        context.coordinator.setUp(url: url, in: view) { ready in
            notifyReady(ready)
        }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        if context.coordinator.currentURL != url {
            context.coordinator.setUp(url: url, in: uiView) { ready in
                notifyReady(ready)
            }
        }
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: Coordinator) {
        uiView.playerLayer.player = nil
        coordinator.tearDown()
    }

    private func notifyReady(_ ready: Bool) {
        DispatchQueue.main.async {
            if isReady != ready { isReady = ready }
        }
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator {
        private(set) var currentURL: URL?
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var templateItem: AVPlayerItem?
        private var statusObservation: NSKeyValueObservation?
        private var failureObserver: NSObjectProtocol?

        func setUp(url: URL, in view: PlayerLayerView, onReady: @escaping (Bool) -> Void) {
            tearDown()
            currentURL = url

            let item = AVPlayerItem(url: url)
            let queuePlayer = AVQueuePlayer()
            queuePlayer.isMuted = true
            queuePlayer.actionAtItemEnd = .advance
            queuePlayer.automaticallyWaitsToMinimizeStalling = false
            let looper = AVPlayerLooper(player: queuePlayer, templateItem: item)

            let layer = view.playerLayer
            layer.player = queuePlayer
            layer.videoGravity = .resizeAspectFill
            layer.backgroundColor = UIColor.clear.cgColor
            layer.cornerRadius = 26
            layer.cornerCurve = .continuous
            layer.masksToBounds = true

            player = queuePlayer
            self.looper = looper
            templateItem = item

            statusObservation = item.observe(\.status, options: [.new, .initial]) { observed, _ in
                switch observed.status {
                case .readyToPlay:
                    onReady(true)
                    queuePlayer.play()
                case .failed:
                    onReady(false)
                default:
                    break
                }
            }
            failureObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { _ in
                onReady(false)
            }
        }

        func tearDown() {
            statusObservation?.invalidate()
            statusObservation = nil
            if let failureObserver {
                NotificationCenter.default.removeObserver(failureObserver)
            }
            failureObserver = nil
            looper?.disableLooping()
            player?.pause()
            player?.removeAllItems()
            player = nil
            looper = nil
            templateItem = nil
            currentURL = nil
        }

        deinit {
            tearDown()
        }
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

