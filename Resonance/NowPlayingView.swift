import SwiftUI
import Combine
import AVKit
import AVFoundation
import UIKit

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
    @State private var isSingSliderExpanded = false
    @State private var singSliderCollapseTask: Task<Void, Never>?
    @State private var isShowingPlaybackSpeed = false

    private var track: Track? { model.currentTrack }

    var body: some View {
        ZStack {
            nowPlayingBackground(track)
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
        .animation(.easeInOut(duration: 0.4), value: player.dynamicAccentColor)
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
                .presentationDetents([.fraction(0.85), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
        }
        .sheet(isPresented: $isShowingPlaybackSpeed) {
            PlaybackSpeedSheet()
                .environmentObject(player)
                .presentationDetents([.height(390)])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(30)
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
        .onChange(of: player.isSingModeActive) { _, active in
            if active {
                expandSingSlider()
            } else {
                singSliderCollapseTask?.cancel()
                singSliderCollapseTask = nil
                isSingSliderExpanded = false
            }
        }
        .onDisappear {
            singSliderCollapseTask?.cancel()
            singSliderCollapseTask = nil
        }
    }

    // MARK: Sing mode

    /// Expands the vertical vocal slider and starts the 1.5 second auto-minimize timer.
    private func expandSingSlider() {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
            isSingSliderExpanded = true
        }
        scheduleSingSliderCollapse()
    }

    /// Cancels the 1.5 second timer when a touch or drag starts on the vocal slider.
    private func beginSingSliderInteraction() {
        singSliderCollapseTask?.cancel()
        singSliderCollapseTask = nil
    }

    /// Restarts the 1.5 second timer after any touch or drag on the vocal slider.
    private func endSingSliderInteraction() {
        guard player.isSingModeActive, isSingSliderExpanded else { return }
        scheduleSingSliderCollapse()
    }

    private func scheduleSingSliderCollapse() {
        singSliderCollapseTask?.cancel()
        singSliderCollapseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                isSingSliderExpanded = false
            }
            singSliderCollapseTask = nil
        }
    }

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

    /// Preparation progress and Sing errors sit in the open space under the header
    /// so they never cover the lyrics. The vocal slider is the floating edge control.
    @ViewBuilder
    private var singStatusBanner: some View {
        if !player.isSingModeActive && isPreparingSing {
            SingPreparationPill(
                modelManager: StemModelManager.shared,
                separator: StemSeparatorService.shared,
                onCancel: { cancelSingPreparation() }
            )
        } else if !player.isSingModeActive, let message = singMessage {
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

    /// Apple Music-style backdrop: the current cover art fills the screen, blurred,
    /// with a dark overlay. A warm dark tint stands in when there is no artwork.
    @ViewBuilder
    private func nowPlayingBackground(_ track: Track?) -> some View {
        if let track,
           let image = LibraryStore.shared.artworkThumbnail(named: track.artworkName, maxPixelSize: 480) {
            GeometryReader { proxy in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .scaleEffect(1.25)
                    .blur(radius: 65)
                    .clipped()
            }
            .overlay(Color.black.opacity(0.45))
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.22, green: 0.15, blue: 0.11),
                        Color(red: 0.06, green: 0.05, blue: 0.05)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Color.black.opacity(0.45)
            }
        }
    }

    private func playerContent(_ track: Track) -> some View {
        VStack(spacing: 0) {
            topBar(track)
                .padding(.horizontal, 16)
                .padding(.top, 10)

            singStatusBanner
                .padding(.horizontal, 24)
                .padding(.top, 8)

            Group {
                if isShowingLyrics {
                    lyricsSection(track)
                        .transition(.opacity)
                } else {
                    artworkSection(track)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                singFloatingControl
                    .padding(.trailing, 10)
                    .padding(.bottom, 14)
            }

            PlaybackProgressSection()
                .padding(.horizontal, 24)
                .padding(.top, 8)

            if let error = player.playbackError {
                Text(error)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .lineLimit(1)
                    .padding(.horizontal, 24)
                    .padding(.top, 4)
            }

            controlsSection
                .padding(.top, 8)

            bottomUtilityBar
                .padding(.horizontal, 22)
                .padding(.top, 10)
                .padding(.bottom, 8)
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lyricsSection(_ track: Track) -> some View {
        VStack(spacing: 0) {
            lyricsSyncPill
                .padding(.horizontal, 20)
                .padding(.top, 4)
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

    private func topBar(_ track: Track) -> some View {
        HStack(spacing: 10) {
            Button {
                model.closeNowPlaying()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.white.opacity(0.08)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            ArtworkView(artworkName: track.artworkName, cornerRadius: 8, symbolSize: 32, maxPixelSize: 200)
                .frame(width: 42, height: 42)
                .shadow(color: Color.black.opacity(0.35), radius: 6, y: 3)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                Text(metadataLabel(for: track))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                model.toggleFavorite(trackId: track.id)
            } label: {
                Image(systemName: track.isFavorite ? "heart.fill" : "heart")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(track.isFavorite ? Color.pink : Color.white.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .background(
                        Circle().fill((track.isFavorite ? Color.pink : Color.white).opacity(track.isFavorite ? 0.18 : 0.08))
                    )
                    .overlay(
                        Circle().strokeBorder(
                            track.isFavorite ? Color.pink.opacity(0.35) : Color.white.opacity(0.10),
                            lineWidth: 1
                        )
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(track.isFavorite ? "Remove from favorites" : "Add to favorites")

            optionsButton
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

    /// Compact Liquid Glass sync capsule under the header, above the lyric fade.
    private var lyricsSyncPill: some View {
        HStack(spacing: 6) {
            Text("LYRICS SYNC")
                .font(.system(size: 9.5, weight: .bold))
                .tracking(1.0)
                .foregroundStyle(.white.opacity(0.48))
                .padding(.leading, 4)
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
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(player.dynamicAccentColor)
                    .frame(minWidth: 48)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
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

            if model.lyricsOffsetMs != 0 {
                Button {
                    model.changeLyricsOffset(0)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9, weight: .bold))
                        Text("0.0s")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset lyrics sync to 0.0 seconds")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(GlassBackground(cornerRadius: 18))
        .animation(.easeOut(duration: 0.18), value: model.lyricsOffsetMs != 0)
    }

    private func offsetChipLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.09)))
    }

    /// One shared vertical Liquid Glass Sing control. It floats on the lower-right
    /// edge of both the artwork Now Playing view and the lyrics Now Playing view.
    private var singFloatingControl: some View {
        SingVocalCapsuleControl(
            isExpanded: isSingSliderExpanded,
            isSingModeActive: player.isSingModeActive,
            value: Binding(
                get: { Double(player.vocalVolume) },
                set: { player.vocalVolume = Float($0) }
            ),
            onCompactTap: {
                if player.isSingModeActive {
                    expandSingSlider()
                } else {
                    handleSingButtonTap()
                }
            },
            onTurnOff: {
                handleSingButtonTap()
            },
            onInteractionBegan: {
                beginSingSliderInteraction()
            },
            onInteractionEnded: {
                endSingSliderInteraction()
            }
        )
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: isSingSliderExpanded)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: player.isSingModeActive)
    }

    private var equalizerButton: some View {
        Button {
            isShowingEqualizer = true
        } label: {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.isEQActive ? player.dynamicAccentColor : Color.white.opacity(0.8))
                .frame(width: 38, height: 38)
                .background(
                    Circle().fill(model.isEQActive ? player.dynamicAccentColor.opacity(0.18) : Color.white.opacity(0.07))
                )
                .overlay(
                    Circle().strokeBorder(
                        model.isEQActive ? player.dynamicAccentColor.opacity(0.35) : Color.clear,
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
        HStack(spacing: 16) {
            skipBackButton
            previousButton
            playPauseButton
            nextButton
            skipForwardButton
        }
        .frame(maxWidth: .infinity)
    }

    private var skipBackButton: some View {
        Button {
            player.skipBy(-10)
        } label: {
            Image(systemName: "gobackward.10")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.09)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back 10 seconds")
    }

    private var skipForwardButton: some View {
        Button {
            player.skipBy(10)
        } label: {
            Image(systemName: "goforward.10")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.09)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Forward 10 seconds")
    }

    private var shuffleButton: some View {
        Button {
            model.toggleShuffle()
        } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(player.shuffle ? player.dynamicAccentColor : Color.white.opacity(0.65))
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
                    .fill(player.dynamicAccentColor)
                    .frame(width: 68, height: 68)
                    .shadow(color: player.dynamicAccentColor.opacity(0.3), radius: 16, y: 4)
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
                .foregroundStyle(isShowingLyrics ? player.dynamicAccentColor : Color.white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(
                    Capsule().fill(isShowingLyrics ? player.dynamicAccentColor.opacity(0.18) : Color.clear)
                )
                .overlay(
                    Capsule().strokeBorder(isShowingLyrics ? player.dynamicAccentColor.opacity(0.35) : Color.clear, lineWidth: 1)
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

    /// One bottom utility row: Shuffle, EQ, AirPlay (center), Speed and
    /// Lyrics (right). Sing lives on the floating lyrics edge control instead.
    private var bottomUtilityBar: some View {
        ZStack {
            HStack(spacing: 10) {
                shuffleButton
                equalizerButton
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                playbackSpeedButton
                lyricsButton
            }
            AirPlayButton()
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(player.isAirPlayActive ? 0.2 : 0.07)))
                .clipShape(Circle())
                .accessibilityLabel("AirPlay")
        }
        .frame(maxWidth: .infinity)
    }

    private var playbackSpeedButton: some View {
        let rate = player.playbackRate
        let isDefaultRate = abs(rate - 1.0) < 0.001
        let rateText: String = formatPlaybackRate(rate)
        let foreground: Color = isDefaultRate ? Color.white.opacity(0.82) : player.dynamicAccentColor
        let fillColor: Color = isDefaultRate ? Color.white.opacity(0.07) : player.dynamicAccentColor.opacity(0.18)
        let borderColor: Color = isDefaultRate ? Color.white.opacity(0.10) : player.dynamicAccentColor.opacity(0.35)
        return Button {
            isShowingPlaybackSpeed = true
        } label: {
            Text(rateText)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(foreground)
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(Capsule().fill(fillColor))
                .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback speed")
        .accessibilityValue(rateText)
        .accessibilityHint("Opens playback speed controls")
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

/// Shared vertical Liquid Glass Sing capsule used on the lower-right edge of both
/// the artwork and lyrics Now Playing views. The whole capsule is the slider when
/// expanded; it morphs upward from a 44pt mic circle and back after 1.5 seconds.
private struct SingVocalCapsuleControl: View {
    let isExpanded: Bool
    let isSingModeActive: Bool
    @Binding var value: Double
    let onCompactTap: () -> Void
    let onTurnOff: () -> Void
    let onInteractionBegan: () -> Void
    let onInteractionEnded: () -> Void

    @State private var isDragging = false

    private let capsuleWidth: CGFloat = 44
    private let compactHeight: CGFloat = 44
    private let expandedHeight: CGFloat = 118
    /// The mic icon sits near the bottom; the fill changes its color when it reaches it.
    private let fillCoversMicThreshold: Double = 0.20

    private var ratio: Double { max(0, min(1, value)) }

    private var fillCoversMic: Bool { ratio > fillCoversMicThreshold }

    private var micColor: Color {
        guard isExpanded else { return isSingModeActive ? Color.accentColor : Color.white }
        return fillCoversMic ? Color.black : Color.white
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if isExpanded {
                fillLayer
                micIcon
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
                turnOffButton
            } else {
                micIcon
                    .frame(width: capsuleWidth, height: compactHeight)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: capsuleWidth, height: isExpanded ? expandedHeight : compactHeight, alignment: .bottom)
        .clipShape(Capsule())
        .glassEffect(.regular.interactive(), in: .capsule)
        .contentShape(Capsule())
        .overlay {
            if !isExpanded {
                Button(action: onCompactTap) {
                    Color.clear
                        .frame(width: capsuleWidth, height: compactHeight)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSingModeActive ? "Show vocal slider" : "Sing mode")
                .accessibilityHint(
                    isSingModeActive
                        ? "Expands the Sing vocal slider"
                        : "Separates vocals and instrumental for karaoke playback"
                )
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard isExpanded else { return }
                    if !isDragging {
                        isDragging = true
                        onInteractionBegan()
                    }
                    let height = max(1, expandedHeight)
                    let y = max(0, min(height, drag.location.y))
                    let clamped = max(0, min(1, Double(1 - y / height)))
                    let previous = ratio
                    if clamped != previous {
                        if clamped <= 0.001 && previous > 0.001 {
                            playEdgeHaptic()
                        } else if clamped >= 0.999 && previous < 0.999 {
                            playEdgeHaptic()
                        }
                    }
                    value = clamped
                }
                .onEnded { _ in
                    guard isExpanded else { return }
                    isDragging = false
                    onInteractionEnded()
                },
            including: isExpanded ? .all : .none
        )
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: isExpanded)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isExpanded ? "Vocal level" : "Sing mode")
        .accessibilityValue(
            isExpanded
                ? "\(Int((ratio * 100).rounded())) percent"
                : (isSingModeActive ? "Active" : "Off")
        )
        .accessibilityAdjustableAction { direction in
            guard isExpanded else { return }
            switch direction {
            case .increment:
                value = min(1, value + 0.05)
            case .decrement:
                value = max(0, value - 0.05)
            @unknown default:
                break
            }
        }
    }

    private var fillLayer: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.98), Color.white.opacity(0.86)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: max(0, geo.size.height * CGFloat(ratio)))
                    .animation(.easeOut(duration: 0.12), value: value)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
        }
        .allowsHitTesting(false)
    }

    private var micIcon: some View {
        Image(systemName: "music.mic")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(micColor)
            .frame(width: capsuleWidth, height: 24)
    }

    private var turnOffButton: some View {
        VStack {
            Button(action: onTurnOff) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(ratio > 0.9 ? Color.black.opacity(0.8) : Color.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Turn off Sing mode")
            Spacer(minLength: 0)
        }
        .frame(width: capsuleWidth, height: expandedHeight, alignment: .top)
    }

    private func playEdgeHaptic() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred(intensity: 0.7)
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

private let playbackSpeedPresets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

private func formatPlaybackRate(_ rate: Float) -> String {
    let stepped = (Double(rate) * 20).rounded() / 20
    var text = String(format: "%.2f", stepped)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text + "x"
}

private func playbackSpeedPresetLabel(_ rate: Float) -> String {
    if abs(rate - rate.rounded()) < 0.001 {
        return String(format: "%.1fx", rate)
    }
    return String(format: "%.2fx", rate)
}

/// Isolated Liquid Glass progress scrubber. Only this small view observes the
/// high-frequency time publisher, so the rest of Now Playing does not re-render.
private struct PlaybackProgressSection: View {
    @EnvironmentObject private var player: PlayerEngine
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var currentTime: Double = 0

    private var duration: Double { max(player.duration, 0.5) }

    private var displayedTime: Double {
        isScrubbing ? scrubValue : currentTime
    }

    private var remainingText: String {
        let remaining = max(0, player.duration - displayedTime)
        return "-" + formatTime(remaining)
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                scrubberTrack(width: max(1, geo.size.width), height: geo.size.height)
            }
            .frame(height: 26)

            ZStack {
                HStack {
                    Text(formatTime(displayedTime))
                    Spacer()
                    Text(remainingText)
                }
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.5))

                if player.isSingModeActive {
                    Text("Sing")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(Color.accentColor)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: player.isSingModeActive)
        }
        .onAppear { currentTime = player.currentTime }
        .onReceive(player.timePublisher) { newValue in
            if !isScrubbing { currentTime = newValue }
        }
    }

    private func scrubberTrack(width: CGFloat, height: CGFloat) -> some View {
        let trackHeight: CGFloat = isScrubbing ? 13 : 7
        let progress = CGFloat(max(0, min(1, displayedTime / duration)))
        let fillWidth = width * progress

        return ZStack(alignment: .leading) {
            // Native Liquid Glass capsule track with a stronger specular edge while dragging.
            Capsule()
                .fill(.clear)
                .frame(width: width, height: trackHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isScrubbing ? 0.85 : 0.32),
                                Color.white.opacity(isScrubbing ? 0.35 : 0.08)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: isScrubbing ? 1.2 : 0.75
                    )
                )
                .shadow(color: Color.white.opacity(isScrubbing ? 0.4 : 0), radius: isScrubbing ? 10 : 0)

            // Luminous white glass progress fill from the left. No knob.
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.98), Color.white.opacity(0.8)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: max(trackHeight, fillWidth), height: trackHeight)
                .shadow(color: Color.white.opacity(isScrubbing ? 0.5 : 0.3), radius: isScrubbing ? 7 : 5, y: 0)
                .opacity(fillWidth > 0.5 ? 1 : 0)
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: isScrubbing)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isScrubbing {
                        isScrubbing = true
                        scrubValue = currentTime
                        let generator = UIImpactFeedbackGenerator(style: .light)
                        generator.prepare()
                        generator.impactOccurred()
                    }
                    let x = max(0, min(width, value.location.x))
                    scrubValue = Double(x / width) * duration
                }
                .onEnded { _ in
                    let upper = player.duration > 0 ? player.duration : scrubValue
                    let target = max(0, min(scrubValue, upper))
                    player.seek(to: target)
                    currentTime = target
                    isScrubbing = false
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.prepare()
                    generator.impactOccurred()
                }
        )
    }
}

// MARK: - Playback speed sheet

private struct PlaybackSpeedSheet: View {
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    private var rateBinding: Binding<Double> {
        Binding(
            get: { Double(player.playbackRate) },
            set: { newValue in
                let stepped = (newValue * 20).rounded() / 20
                player.playbackRate = Float(max(0.5, min(2.0, stepped)))
            }
        )
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.white.opacity(0.06), Color.black.opacity(0.2)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Playback Speed")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.white)
                        Text("Current speed \(formatPlaybackRate(player.playbackRate))")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Spacer(minLength: 8)
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.white.opacity(0.10)))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close playback speed")
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(playbackSpeedPresets, id: \.self) { rate in
                        let selected = abs(player.playbackRate - rate) < 0.001
                        let label: String = playbackSpeedPresetLabel(rate)
                        let textColor: Color = selected ? Color.black : Color.white.opacity(0.85)
                        let chipFill: Color = selected ? Color.white : Color.white.opacity(0.09)
                        let chipBorder: Color = selected ? Color.clear : Color.white.opacity(0.12)
                        Button {
                            player.playbackRate = rate
                            dismiss()
                        } label: {
                            Text(label)
                                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(textColor)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(chipFill))
                                .overlay(Capsule().strokeBorder(chipBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(label) speed")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("FINE TUNE")
                            .font(.system(size: 10.5, weight: .bold))
                            .tracking(1.0)
                            .foregroundStyle(.white.opacity(0.5))
                        Spacer()
                        Text(formatPlaybackRate(player.playbackRate))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(player.dynamicAccentColor)
                    }
                    Slider(value: rateBinding, in: 0.5...2.0, step: 0.05)
                        .tint(player.dynamicAccentColor)
                        .accessibilityLabel("Fine tune playback speed")
                        .accessibilityValue(formatPlaybackRate(player.playbackRate))
                    HStack {
                        Text("0.5x")
                        Spacer()
                        Text("2.0x")
                    }
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
                        )
                )

                Button {
                    player.playbackRate = 1.0
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Reset to 1.0x")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.10))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset playback speed to 1.0x")
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
    }
}

