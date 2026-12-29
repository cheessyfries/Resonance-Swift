import SwiftUI
import UIKit
import Combine

// MARK: - Left-aligned wrapping layout for word-by-word lyrics

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var isTrailing: Bool = false

    struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func buildRows(subviews: Subviews, maxWidth: CGFloat) -> ([Row], [CGSize]) {
        var sizes: [CGSize] = []
        var rows: [Row] = []
        var current = Row()
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            sizes.append(s)
            let needed = current.indices.isEmpty ? s.width : current.width + spacing + s.width
            if !current.indices.isEmpty && needed > maxWidth {
                rows.append(current)
                current = Row()
                current.indices = [i]
                current.width = s.width
                current.height = s.height
            } else {
                current.indices.append(i)
                current.width = needed
                current.height = max(current.height, s.height)
            }
        }
        if !current.indices.isEmpty { rows.append(current) }
        return (rows, sizes)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 340
        let (rows, _) = buildRows(subviews: subviews, maxWidth: maxWidth)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * spacing
        return CGSize(width: proposal.width ?? rows.map { $0.width }.max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (rows, sizes) = buildRows(subviews: subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for row in rows {
            var x = isTrailing ? bounds.maxX - row.width : bounds.minX
            for i in row.indices {
                let s = sizes[i]
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + spacing
        }
    }
}

// MARK: - Word rendering

/// Draws one word by concatenating its syllable Text values. Text addition keeps
/// native kerning and zero gap between syllables. Static rows draw every word in
/// white; the row applies line-level opacity and scale.
struct LyricWordView: View {
    let word: LyricWord
    var isTrailing: Bool = false

    var body: some View {
        word.syllables.reduce(Text("")) { partial, syllable in
            partial + Text(syllable.text)
                .foregroundStyle(Color.white)
        }
        .tracking(-0.2)
        .multilineTextAlignment(isTrailing ? .trailing : .leading)
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Lyrics view

struct LyricsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    @State private var parsed = ParsedLyrics()
    @State private var clock = LyricClock()
    @State private var showSearchSheet = false
    @State private var showEditor = false
    @State private var editorText = ""
    @State private var showImportPicker = false

    private var track: Track? { model.currentTrack }
    private var trackId: String? { track?.id }
    private var rawLyrics: String? { track?.lyricsRaw }
    private var syncedLines: [LyricLine] { parsed.syncedLyrics ?? [] }
    private var parseKey: String {
        let raw = rawLyrics ?? ""
        return "\(trackId ?? "none")|\(raw)"
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                header
                if let track {
                    content(track)
                } else {
                    emptyTrackState
                }
            }
        }
        .onAppear {
            OrientationManager.unlockLandscape()
            clock.reset(to: player.currentTime)
        }
        .onDisappear { OrientationManager.lockPortrait() }
        .task(id: parseKey) { reparse() }
        .onReceive(player.timePublisher) { newValue in
            clock.sync(to: newValue, playing: player.isPlaying, rate: Double(player.playbackRate))
        }
        .onChange(of: player.isPlaying) { _, playing in
            clock.sync(to: player.currentTime, playing: playing, rate: Double(player.playbackRate))
        }
        .onChange(of: player.playbackRate) { _, _ in
            clock.sync(to: player.currentTime, playing: player.isPlaying, rate: Double(player.playbackRate))
        }
        .onChange(of: player.currentTrackId) { _, _ in
            clock.reset(to: player.currentTime)
        }
        .sheet(isPresented: $showSearchSheet) {
            if let trackId {
                LyricsSearchSheet(trackId: trackId)
                    .environmentObject(model)
            }
        }
        .sheet(isPresented: $showEditor) { editorSheet }
        .sheet(isPresented: $showImportPicker) { importPicker }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    Text(track?.title ?? "Lyrics")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(track?.artist ?? " ")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)

                headerButton("doc.badge.plus") { showImportPicker = true }
                headerButton("pencil") { openEditor() }
                headerButton("magnifyingglass") { showSearchSheet = true }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            offsetBar
        }
    }

    private func headerButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.white.opacity(0.10)))
        }
        .buttonStyle(.plain)
    }

    private var offsetBar: some View {
        HStack(spacing: 8) {
            LyricCurrentTimeText()
            Spacer()
            offsetChip("−0.1s") { model.changeLyricsOffset(model.lyricsOffsetMs - 100) }
            Button {
                model.changeLyricsOffset(0)
            } label: {
                Text(formatOffset(model.lyricsOffsetMs))
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 46)
            }
            .buttonStyle(.plain)
            offsetChip("+0.1s") { model.changeLyricsOffset(model.lyricsOffsetMs + 100) }
            Spacer()
            Button {
                player.togglePlay()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white))
            }
            .buttonStyle(.plain)
            Text(formatTime(player.duration))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 18)
    }

    private func offsetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.09)))
        }
        .buttonStyle(.plain)
    }

    // MARK: Content states

    @ViewBuilder
    private func content(_ track: Track) -> some View {
        if parsed.syncedLyrics?.isEmpty == false {
            syncedContent
        } else if let plain = parsed.lyricsRaw, !plain.isEmpty {
            plainContent(plain)
        } else if let raw = track.lyricsRaw, !raw.isEmpty {
            plainContent(raw)
        } else {
            noLyricsState(track)
        }
    }

    private var syncedContent: some View {
        SyncedLyricsList(
            lines: syncedLines,
            clock: clock,
            offsetSeconds: Double(model.lyricsOffsetMs) / 1000.0,
            wordSyncEnabled: model.prefs.wordSyncEnabled,
            topSpacerHeight: 80,
            bottomSpacerHeight: 140,
            syncButtonBottomPadding: 12
        )
    }

    private func plainContent(_ text: String) -> some View {
        ScrollView {
            VStack(spacing: 22) {
                Color.clear.frame(height: 50)
                ForEach(Array(splitPlainLines(text).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 25, weight: .semibold, design: .default))
                        .tracking(-0.2)
                        .foregroundStyle(.white.opacity(0.86))
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity)
                }
                Color.clear.frame(height: 80)
            }
            .padding(.horizontal, 26)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private func splitPlainLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func noLyricsState(_ track: Track) -> some View {
        VStack(spacing: 14) {
            Spacer()
            if model.isSearchingLyrics {
                ProgressView().tint(.white)
                Text(model.onlineStatusMessage ?? "Searching Monochrome, Paxsenix, BetterLyrics & LRCLIB…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            } else {
                Image(systemName: "text.quote")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
                Text("No lyrics for this song")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                Text(model.onlineStatusMessage ?? "Search online for word-synced TTML from Monochrome, Paxsenix and BetterLyrics (LRCLIB fallback), import an .lrc or .ttml file, or paste lyrics manually.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 26)
                HStack(spacing: 10) {
                    Button {
                        showSearchSheet = true
                    } label: {
                        PrimaryButtonLabel(title: "Search Online", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    Button {
                        showImportPicker = true
                    } label: {
                        SecondaryButtonLabel(title: "Import File", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
    }

    private var emptyTrackState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "text.quote")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
            Text("Nothing Playing")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            Text("Start a song to see synchronized lyrics here.")
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.55))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func reparse() {
        guard let raw = rawLyrics, !raw.isEmpty else {
            parsed = ParsedLyrics()
            return
        }
        let dur: Double? = (player.currentTrackId == trackId && player.duration > 0) ? player.duration : (track?.duration ?? 0)
        parsed = LyricsParser.detectAndParseLyrics(raw, audioDurationSec: dur)
    }

    // MARK: Editor

    private func openEditor() {
        editorText = track?.lyricsRaw ?? ""
        showEditor = true
    }

    private var editorSheet: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Edit Lyrics")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Cancel") {
                        showEditor = false
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    Button("Save") {
                        saveEditedLyrics()
                    }
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                }
                Text("Paste TTML, LRC timestamped lines, or plain text. TTML spans with begin/end enable word-by-word sync.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $editorText)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(.white)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                    )
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 12)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func saveEditedLyrics() {
        guard let id = trackId else { return }
        let text = editorText
        let source: LyricsSource
        if LyricsParser.isTtmlText(text) {
            source = .ttml
        } else if LyricsParser.parseLrc(text).count >= 2 {
            source = .lrc
        } else {
            source = .manual
        }
        model.saveLyrics(trackId: id, lyricsRaw: text, source: source)
        showEditor = false
        reparse()
    }

    // MARK: Import lyrics file

    private var importPicker: some View {
        LyricsDocumentPicker(
            onPick: { picked in
                showImportPicker = false
                applyPickedLyricsFile(picked)
            },
            onCancel: { showImportPicker = false }
        )
        .ignoresSafeArea()
    }

    private func applyPickedLyricsFile(_ picked: PickedLyricsFile) {
        guard let id = trackId else { return }
        if let errorMessage = picked.errorMessage, !errorMessage.isEmpty {
            model.onlineStatusMessage = errorMessage
            return
        }
        guard let text = picked.text else { return }
        let clean = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let ext = picked.url.pathExtension.lowercased()
        let source: LyricsSource
        if ext == "ttml" || LyricsParser.isTtmlText(clean) {
            source = .ttml
        } else if LyricsParser.parseLrc(clean).count >= 2 {
            source = .lrc
        } else {
            source = .manual
        }
        model.saveLyrics(trackId: id, lyricsRaw: clean, source: source)
    }
}

// MARK: - Online lyrics search sheet

struct LyricsSearchSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let trackId: String
    @State private var query = ""

    private var track: Track? {
        model.tracks.first(where: { $0.id == trackId })
    }

    private var matches: [OnlineCandidate] {
        model.onlineMatchesByTrack[trackId] ?? []
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Online Lyrics")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.white)
                        if let track {
                            Text("\(track.title) • \(track.artist)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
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

                HStack(spacing: 8) {
                    TextField("Custom search: title or artist", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                        )
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { runSearch() }
                    Button {
                        runSearch()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                }

                if let status = model.onlineStatusMessage, !status.isEmpty {
                    HStack(spacing: 8) {
                        if model.isSearchingLyrics {
                            ProgressView().tint(.white)
                        }
                        Text(status)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
                }

                ScrollView {
                    LazyVStack(spacing: 8) {
                        if matches.isEmpty && !model.isSearchingLyrics {
                            Text("Search pulls word-synced TTML from Monochrome, Paxsenix and BetterLyrics, with LRCLIB as fallback. Explicit word-synced TTML results are prioritized.")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.5))
                                .multilineTextAlignment(.center)
                                .padding(.vertical, 28)
                                .padding(.horizontal, 12)
                        }
                        ForEach(matches) { candidate in
                            candidateRow(candidate)
                        }
                    }
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 10)
        }
        .onAppear {
            model.onlineStatusTrackId = trackId
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let track {
                query = LyricsQueryNormalizer.prefill(title: track.title, artist: track.artist)
            }
            if matches.isEmpty, let track {
                model.searchOnlineLyrics(track: track, customQuery: nil, forceRefresh: false)
            }
        }
    }

    private func runSearch() {
        guard let track else { return }
        let custom = query.trimmingCharacters(in: .whitespacesAndNewlines)
        model.searchOnlineLyrics(track: track, customQuery: custom.isEmpty ? nil : custom, forceRefresh: true)
    }

    private func candidateRow(_ c: OnlineCandidate) -> some View {
        let isLoading = model.loadingOnlineFile == c.rawLyricFile
        let isActive = model.activeOnlineFileByTrack[trackId] == c.rawLyricFile
        return Button {
            if let track {
                model.selectOnlineMatch(track: track, candidate: c)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(c.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(c.artists.joined(separator: ", "))
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        PillBadge(text: c.badgeSourceLabel, color: sourceColor(c.source))
                        PillBadge(text: c.badgeFormatLabel, color: .white)
                        if let ttmlBadge = c.ttmlBadge {
                            PillBadge(text: ttmlBadge, color: .pink)
                        }
                        if c.hasWordSync {
                            PillBadge(text: c.badgeWordSyncLabel, color: .purple)
                        } else if c.isSynced {
                            PillBadge(text: "Synced", color: .green)
                        }
                        PillBadge(text: c.matchLabel, color: .white)
                        if c.isExplicitCandidate {
                            PillBadge(text: "Explicit", color: .pink)
                        }
                    }
                    if let dur = c.duration {
                        Text(formatTime(dur))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
                Spacer(minLength: 4)
                if isLoading {
                    ProgressView().tint(.white).padding(.top, 4)
                } else if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 2)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(isActive ? 0.12 : 0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(isActive ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.07), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sourceColor(_ source: OnlineSource) -> Color {
        switch source {
        case .paxsenix: return .orange
        case .betterlyrics: return .cyan
        case .monochrome: return .purple
        case .lrclib: return .green
        }
    }
}

// MARK: - Smooth lyric clock

/// Holds the frame-clock anchor used to interpolate lyric time between audio clock ticks.
/// It is a plain reference type on purpose: updating the anchor must not invalidate SwiftUI views.
final class LyricClock {
    private var anchorTime: Double = 0
    private var anchorDate: Date = Date()
    private var isPlaying: Bool = false
    private var rate: Double = 1.0

    func reset(to time: Double) {
        anchorTime = max(0, time)
        anchorDate = Date()
    }

    /// Pulls the anchor toward the audio clock. Small drift is corrected gently;
    /// seeks and track changes reset the anchor immediately. The rate lets the
    /// interpolation follow the real heard position when playback speed is not 1.0.
    func sync(to time: Double, playing: Bool, rate: Double = 1.0) {
        isPlaying = playing
        let safeRate = rate.isFinite && rate > 0 ? rate : 1.0
        self.rate = safeRate
        let now = Date()
        if playing {
            let predicted = anchorTime + now.timeIntervalSince(anchorDate) * safeRate
            let delta = time - predicted
            if abs(delta) < 0.10 {
                anchorDate = anchorDate.addingTimeInterval(-delta * 0.2 / safeRate)
                return
            }
        }
        anchorTime = max(0, time)
        anchorDate = now
    }

    /// Smooth audio time at the current display frame.
    func time(at date: Date) -> Double {
        let base = isPlaying ? anchorTime + date.timeIntervalSince(anchorDate) * rate : anchorTime
        return max(0, base)
    }
}

// MARK: - Synced lyrics state

/// Holds every currently active line index and the auto-scroll target. Multiple
/// lines can be active at the same time. It publishes only when one of those
/// changes, so the list and its rows stay idle on playback ticks inside the same
/// active lines.
private final class SyncedLyricsState: ObservableObject {
    struct Snapshot: Equatable {
        var activeLineIndices: Set<Int> = []
        var scrollTargetIndex: Int = 0
    }

    @Published private(set) var snapshot = Snapshot()

    private var lastAdjustedTime: Double?
    private var lastOffsetSeconds: Double?
    private var lastTrackId: String?

    /// Lets the next tick recompute the scroll target freely, for an explicit seek
    /// such as tapping a lyric line.
    func resetTracking() {
        lastAdjustedTime = nil
    }

    func update(time: Double, offsetSeconds: Double, trackId: String?, lines: [LyricLine]) {
        if trackId != lastTrackId {
            lastTrackId = trackId
            lastAdjustedTime = nil
            lastOffsetSeconds = nil
            snapshot = Snapshot()
        }

        guard !lines.isEmpty else {
            lastAdjustedTime = time
            lastOffsetSeconds = offsetSeconds
            if snapshot.activeLineIndices.isEmpty && snapshot.scrollTargetIndex == 0 { return }
            snapshot = Snapshot()
            return
        }

        var active: Set<Int> = []
        for (index, line) in lines.enumerated() where line.isActive(at: time) {
            active.insert(index)
        }

        let previousTime = lastAdjustedTime
        let previousOffset = lastOffsetSeconds
        let movedBackward = previousTime.map { time < $0 - 0.5 } ?? true
        let offsetLoweredTime = previousOffset.map { offsetSeconds < $0 - 0.0001 } ?? false
        let allowBackward = movedBackward || offsetLoweredTime
        lastAdjustedTime = time
        lastOffsetSeconds = offsetSeconds

        // Scroll target is the line with the latest start time that has begun. It
        // stays on that line after its end time passes. During forward playback it
        // never moves back; a backward seek or a lower sync offset may move it back.
        let mainLineIndices = lines.indices.filter { !lines[$0].isBackgroundVocal }
        let computed: Int
        if let mainTarget = mainLineIndices.last(where: { time >= lines[$0].startTime }) {
            computed = mainTarget
        } else {
            computed = mainLineIndices.first ?? 0
        }
        let previous = min(max(snapshot.scrollTargetIndex, 0), lines.count - 1)
        let target = allowBackward ? computed : max(previous, computed)

        if active != snapshot.activeLineIndices || target != snapshot.scrollTargetIndex {
            snapshot = Snapshot(activeLineIndices: active, scrollTargetIndex: target)
        }
    }
}

/// Small 18 Hz TimelineView driver for the active line set and scroll target. It
/// does not hold the lyrics list, so time ticks never invalidate the lyrics ForEach.
private struct SyncedLyricsTicker: View {
    let lines: [LyricLine]
    let clock: LyricClock
    let offsetSeconds: Double
    let trackId: String?
    let state: SyncedLyricsState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 18.0)) { timeline in
            Color.clear
                .onAppear { tick(at: timeline.date) }
                .onChange(of: timeline.date) { _, date in
                    tick(at: date)
                }
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func tick(at date: Date) {
        let time = max(0, clock.time(at: date) + offsetSeconds)
        state.update(time: time, offsetSeconds: offsetSeconds, trackId: trackId, lines: lines)
    }
}

// MARK: - Synced lyric list

/// One main lyric line with its grouped background vocal lines.
private struct SyncedLyricBlock: Identifiable {
    let id: Int
    var lineIndices: [Int]
}

/// Decides left/right alignment from TTML vocalist agents. Group agents such as
/// v1000 are ignored. v1 leads; other vocalists trail when more than one exists.
private struct LyricVocalistLayout {
    let vocalistAgents: [String]
    let primaryAgent: String?

    var isMultiVocalist: Bool { vocalistAgents.count > 1 }

    init(lines: [LyricLine]) {
        var ordered: [String] = []
        var seen = Set<String>()
        for line in lines {
            guard let raw = line.agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { continue }
            if line.isGroupAgent || LyricsParser.isGroupAgentIdentifier(raw) { continue }
            if seen.insert(raw).inserted { ordered.append(raw) }
        }
        vocalistAgents = ordered
        primaryAgent = ordered.contains("v1") ? "v1" : ordered.first
    }

    func isTrailing(_ line: LyricLine) -> Bool {
        guard isMultiVocalist, let primaryAgent else { return false }
        guard let raw = line.agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return false }
        if line.isGroupAgent || LyricsParser.isGroupAgentIdentifier(raw) { return false }
        return raw != primaryAgent
    }
}

/// Shared synced lyric list for Now Playing and the full Lyrics view. Only this
/// view observes the active line state, and each Equatable row receives only the
/// data it draws, so unchanged rows are skipped when a line or word changes.
struct SyncedLyricsList: View {
    let lines: [LyricLine]
    let clock: LyricClock
    let offsetSeconds: Double
    let wordSyncEnabled: Bool
    var topSpacerHeight: CGFloat = 24
    var bottomSpacerHeight: CGFloat = 72
    var syncButtonBottomPadding: CGFloat = 8

    @EnvironmentObject private var player: PlayerEngine
    @StateObject private var state = SyncedLyricsState()
    @State private var userScrolledRecently = false
    @State private var lastUserScrollAt = Date.distantPast

    private var activeLineIndices: Set<Int> { state.snapshot.activeLineIndices }
    private var scrollTargetIndex: Int {
        guard !lines.isEmpty else { return 0 }
        return min(max(state.snapshot.scrollTargetIndex, 0), lines.count - 1)
    }

    private var lyricBlocks: [SyncedLyricBlock] {
        var blocks: [SyncedLyricBlock] = []
        for (index, line) in lines.enumerated() {
            if line.isBackgroundVocal, !blocks.isEmpty {
                blocks[blocks.count - 1].lineIndices.append(index)
            } else {
                blocks.append(SyncedLyricBlock(id: index, lineIndices: [index]))
            }
        }
        return blocks
    }

    private var vocalistLayout: LyricVocalistLayout {
        LyricVocalistLayout(lines: lines)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(spacing: 18) {
                        Color.clear.frame(height: topSpacerHeight)
                        ForEach(lyricBlocks) { block in
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(block.lineIndices, id: \.self) { index in
                                    SyncedLyricRow(
                                        lineIndex: index,
                                        line: lines[index],
                                        isLineActive: activeLineIndices.contains(index),
                                        wordSyncEnabled: wordSyncEnabled,
                                        offsetSeconds: offsetSeconds,
                                        clock: clock,
                                        isTrailing: vocalistLayout.isTrailing(lines[index]),
                                        isMultiVocalist: vocalistLayout.isMultiVocalist,
                                        onTap: { target in
                                            handleTap(target: target, index: index, proxy: proxy)
                                        }
                                    )
                                    .equatable()
                                    .animation(.easeOut(duration: 0.25), value: activeLineIndices)
                                    .id(index)
                                }
                            }
                        }
                        Color.clear.frame(height: bottomSpacerHeight)
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 24)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.16),
                            .init(color: .black, location: 0.80),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { _ in
                            userScrolledRecently = true
                            lastUserScrollAt = Date()
                        }
                        .onEnded { _ in
                            let stamp = Date()
                            lastUserScrollAt = stamp
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                                if Date().timeIntervalSince(lastUserScrollAt) >= 3.0 && lastUserScrollAt == stamp {
                                    userScrolledRecently = false
                                }
                            }
                        }
                )
                .onChange(of: scrollTargetIndex) { _, newIndex in
                    guard !userScrolledRecently else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(newIndex, anchor: .center)
                    }
                }
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        proxy.scrollTo(scrollTargetIndex, anchor: .center)
                    }
                }

                SyncedLyricsTicker(
                    lines: lines,
                    clock: clock,
                    offsetSeconds: offsetSeconds,
                    trackId: player.currentTrackId,
                    state: state
                )

                if userScrolledRecently {
                    Button {
                        userScrolledRecently = false
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(scrollTargetIndex, anchor: .center)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.to.line")
                            Text("Sync to playback")
                        }
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.white))
                        .shadow(color: Color.black.opacity(0.4), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, syncButtonBottomPadding)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.22), value: scrollTargetIndex)
            .animation(.easeInOut(duration: 0.2), value: userScrolledRecently)
        }
    }

    private func handleTap(target desired: Double, index: Int, proxy: ScrollViewProxy) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()

        let upper = player.duration > 0 ? player.duration : desired
        let target = min(desired, upper)
        clock.reset(to: target)
        player.seek(to: target)
        if !player.isPlaying {
            player.resume()
        }
        state.resetTracking()

        lastUserScrollAt = .distantPast
        userScrolledRecently = false
        withAnimation(.easeOut(duration: 0.22)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

/// One lyric line. Equatable so only rows whose active state or input data
/// changed re-evaluate; inactive rows stay static and cheap.
private struct SyncedLyricRow: View, Equatable {
    let lineIndex: Int
    let line: LyricLine
    let isLineActive: Bool
    let wordSyncEnabled: Bool
    let offsetSeconds: Double
    let clock: LyricClock
    let isTrailing: Bool
    let isMultiVocalist: Bool
    let onTap: (Double) -> Void

    static func == (lhs: SyncedLyricRow, rhs: SyncedLyricRow) -> Bool {
        lhs.lineIndex == rhs.lineIndex &&
        lhs.line == rhs.line &&
        lhs.isLineActive == rhs.isLineActive &&
        lhs.wordSyncEnabled == rhs.wordSyncEnabled &&
        lhs.offsetSeconds == rhs.offsetSeconds &&
        lhs.isTrailing == rhs.isTrailing &&
        lhs.isMultiVocalist == rhs.isMultiVocalist
    }

    private var wordGroups: [LyricWord] { line.wordGroups }

    var body: some View {
        Group {
            if isLineActive && wordSyncEnabled && !wordGroups.isEmpty {
                SyncedActiveLyricLine(
                    line: line,
                    clock: clock,
                    offsetSeconds: offsetSeconds,
                    isTrailing: isTrailing
                )
            } else {
                SyncedStaticLyricLine(line: line, isTrailing: isTrailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: isTrailing ? .trailing : .leading)
        .padding(.leading, isTrailing ? 40 : 0)
        .padding(.trailing, isTrailing ? 0 : 40)
        .opacity(isLineActive ? (line.isBackgroundVocal ? 0.75 : 1.0) : 0.38)
        .scaleEffect(isLineActive ? 1.0 : 0.96, anchor: isTrailing ? .trailing : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap(max(0, line.startTime - offsetSeconds))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.text.isEmpty ? " " : line.text)
    }
}

/// Static line drawing for inactive rows and for active rows without word
/// timing. It has no TimelineView and no per-frame work. Every word is drawn in
/// white; the row applies line-level opacity and scale.
private struct SyncedStaticLyricLine: View {
    let line: LyricLine
    let isTrailing: Bool

    private var wordGroups: [LyricWord] { line.wordGroups }
    private var lineFont: Font {
        line.isBackgroundVocal
            ? Font.system(size: 16, weight: .semibold, design: .default)
            : Font.system(size: 26, weight: .bold, design: .default)
    }

    var body: some View {
        VStack(alignment: isTrailing ? .trailing : .leading, spacing: 3) {
            if !wordGroups.isEmpty {
                FlowLayout(spacing: 5, isTrailing: isTrailing) {
                    ForEach(Array(wordGroups.enumerated()), id: \.offset) { _, word in
                        LyricWordView(word: word, isTrailing: isTrailing)
                    }
                }
                .font(lineFont)
                .lineSpacing(3)
                .multilineTextAlignment(isTrailing ? .trailing : .leading)
            } else {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(lineFont)
                    .tracking(-0.2)
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(isTrailing ? .trailing : .leading)
                    .lineSpacing(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: isTrailing ? .trailing : .leading)
    }
}

/// Active line only. The 60 Hz TimelineView lives here and wraps only the
/// drawn text, so inactive rows and the parent list never update per frame.
private struct SyncedActiveLyricLine: View {
    @EnvironmentObject private var player: PlayerEngine
    let line: LyricLine
    let clock: LyricClock
    let offsetSeconds: Double
    let isTrailing: Bool

    private var wordGroups: [LyricWord] { line.wordGroups }
    private var lineFont: Font {
        line.isBackgroundVocal
            ? Font.system(size: 16, weight: .semibold, design: .default)
            : Font.system(size: 26, weight: .bold, design: .default)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !player.isPlaying)) { timeline in
            let time = max(0, clock.time(at: timeline.date) + offsetSeconds)
            VStack(alignment: isTrailing ? .trailing : .leading, spacing: 3) {
                FlowLayout(spacing: 5, isTrailing: isTrailing) {
                    ForEach(Array(wordGroups.enumerated()), id: \.offset) { _, word in
                        SyncedKaraokeWordView(word: word, time: time, isTrailing: isTrailing)
                    }
                }
                .font(lineFont)
                .lineSpacing(3)
                .multilineTextAlignment(isTrailing ? .trailing : .leading)
            }
            .frame(maxWidth: .infinity, alignment: isTrailing ? .trailing : .leading)
        }
    }
}

/// Smooth left-to-right karaoke fill for one word. Each syllable uses its own
/// start and end time, so word and syllable TTML timing both fill fluidly.
private struct SyncedKaraokeWordView: View {
    let word: LyricWord
    let time: Double
    var isTrailing: Bool = false

    var body: some View {
        word.syllables.reduce(Text("")) { partial, syllable in
            partial + syllableText(syllable)
        }
        .tracking(-0.2)
        .multilineTextAlignment(isTrailing ? .trailing : .leading)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func syllableText(_ syllable: LyricSyllable) -> Text {
        let start = syllable.startTime
        let end = syllable.effectiveEndTime
        let progress = min(1, max(0, (time - start) / max(0.05, end - start)))
        return Text(syllable.text)
            .foregroundStyle(fillGradient(progress: progress, started: time >= start))
    }

    private func fillGradient(progress: Double, started: Bool) -> LinearGradient {
        let lit = Color.white
        let dim = Color.white.opacity(0.38)
        if !started || progress >= 1 {
            let color = started ? lit : dim
            return LinearGradient(
                stops: [
                    .init(color: color, location: 0),
                    .init(color: color, location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        return LinearGradient(
            stops: [
                .init(color: lit, location: 0),
                .init(color: lit, location: progress),
                .init(color: dim, location: min(1, progress + 0.03)),
                .init(color: dim, location: 1)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

/// Small time readout for the lyric header. Only this label updates on each time tick.
private struct LyricCurrentTimeText: View {
    @EnvironmentObject private var player: PlayerEngine
    @State private var displayed: Double = 0

    var body: some View {
        Text(formatTime(displayed))
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.55))
            .onAppear { displayed = player.currentTime }
            .onReceive(player.timePublisher) { newValue in
                if Int(newValue) != Int(displayed) {
                    displayed = newValue
                }
            }
    }
}
