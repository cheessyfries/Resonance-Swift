import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Content types, decoding and format detection shared by the lyrics import and editor flows.
enum LyricsImportContent {
    /// Lyric file types only: .xml, .txt, .ttml and .lrc. Never folders or generic items.
    static var types: [UTType] {
        [
            .xml,
            .plainText,
            .text,
            UTType(filenameExtension: "ttml") ?? .xml,
            UTType(filenameExtension: "lrc") ?? .plainText
        ]
    }

    static func decodeText(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(2))
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
    }

    static func source(for text: String, fileExtension: String?) -> LyricsSource {
        let ext = (fileExtension ?? "").lowercased()
        if ext == "ttml" || LyricsParser.isTtmlText(text) { return .ttml }
        if LyricsParser.parseLrc(text).count >= 2 { return .lrc }
        return .manual
    }
}

/// Inline lyrics panel shown inside Now Playing. It owns its parser and smooth clock
/// so only this subtree updates while lyrics are visible.
struct NowPlayingLyricsArea: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let track: Track

    @State private var parsed = ParsedLyrics()
    @State private var clock = LyricClock()
    @State private var showEditor = false
    @State private var showLyricsImporter = false
    @State private var showLyricsSearch = false
    @State private var editorText = ""
    @State private var importError: String?

    private var rawLyrics: String? { track.lyricsRaw }
    private var hasLyrics: Bool {
        guard let raw = rawLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !raw.isEmpty
    }
    private var syncedLines: [LyricLine] { parsed.syncedLyrics ?? [] }
    private var parseKey: String {
        let raw = rawLyrics ?? ""
        return "\(track.id)|\(raw.count)|\(raw)"
    }

    var body: some View {
        Group {
            if !syncedLines.isEmpty {
                NowPlayingSyncedLyricsView(
                    lines: syncedLines,
                    clock: clock,
                    offsetSeconds: Double(model.lyricsOffsetMs) / 1000.0,
                    wordSyncEnabled: model.prefs.wordSyncEnabled
                )
                .id(parseKey)
            } else if let plain = parsed.lyricsRaw, !plain.isEmpty {
                plainLyrics(plain)
                    .id(parseKey)
            } else if let raw = rawLyrics, !raw.isEmpty {
                plainLyrics(raw)
                    .id(parseKey)
            } else {
                noLyricsPlaceholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if hasLyrics {
                lyricsMenu
                    .padding(.top, 4)
                    .padding(.trailing, 12)
            }
        }
        .overlay(alignment: .bottom) {
            if let importError, !importError.isEmpty {
                importErrorBanner(importError)
            }
        }
        .sheet(isPresented: $showEditor) {
            NowPlayingLyricsEditorSheet(
                title: hasLyrics ? "Edit Lyrics" : "Add Lyrics",
                text: $editorText,
                onSave: saveEditedLyrics,
                onCancel: { showEditor = false }
            )
        }
        .sheet(isPresented: $showLyricsImporter) {
            LyricsFilePickerRepresentable(contentTypes: LyricsImportContent.types) { url in
                showLyricsImporter = false
                if let url {
                    importLyricsFile(at: url)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showLyricsSearch) {
            NowPlayingLyricsSearchSheet(track: track) {
                clock.reset(to: player.currentTime)
                DispatchQueue.main.async { reparse() }
            }
            .environmentObject(model)
            .environmentObject(player)
        }
        .onAppear {
            clock.reset(to: player.currentTime)
            reparse()
        }
        .task(id: parseKey) {
            reparse()
            clock.reset(to: player.currentTime)
        }
        .onReceive(player.timePublisher) { newValue in
            clock.sync(to: newValue, playing: player.isPlaying)
        }
        .onChange(of: player.isPlaying) { _, playing in
            clock.sync(to: player.currentTime, playing: playing)
        }
        .onChange(of: player.currentTrackId) { _, _ in
            clock.reset(to: player.currentTime)
        }
    }

    /// Top-right menu shown while lyrics are visible, so they can be replaced or edited anytime.
    private var lyricsMenu: some View {
        Menu {
            Button {
                openLyricsSearch()
            } label: {
                Label("Search Lyrics", systemImage: "magnifyingglass")
            }
            Button {
                presentImporter()
            } label: {
                Label("Import Lyrics File", systemImage: "doc.badge.plus")
            }
            Button {
                openEditor()
            } label: {
                Label("Edit Lyrics", systemImage: "pencil")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.white.opacity(0.09)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Lyrics options")
    }

    private func plainLyrics(_ text: String) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                Color.clear.frame(height: 24)
                ForEach(Array(splitPlainLines(text).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                Color.clear.frame(height: 40)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private var noLyricsPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "text.quote")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
            Text("No lyrics for this song")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
            Text("Synced LRC and TTML lyrics appear here when available.")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            VStack(spacing: 10) {
                Button {
                    presentImporter()
                } label: {
                    PrimaryButtonLabel(title: "Import Lyrics File", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.plain)
                Button {
                    openLyricsSearch()
                } label: {
                    SecondaryButtonLabel(title: "Search Lyrics", systemImage: "magnifyingglass")
                }
                .buttonStyle(.plain)
                Button {
                    openEditor()
                } label: {
                    SecondaryButtonLabel(title: "Add / Edit Lyrics", systemImage: "pencil")
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
            if model.isSearchingLyrics {
                HStack(spacing: 6) {
                    ProgressView().tint(.white)
                    Text("Searching online sources…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func importErrorBanner(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.red.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.5), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
            .allowsHitTesting(false)
    }

    // MARK: - Import and edit actions

    private func openEditor() {
        importError = nil
        editorText = track.lyricsRaw ?? ""
        showEditor = true
    }

    private func saveEditedLyrics() {
        let text = editorText
        let source = LyricsImportContent.source(for: text, fileExtension: nil)
        model.saveLyrics(trackId: track.id, lyricsRaw: text, source: source)
        importError = nil
        showEditor = false
        clock.reset(to: player.currentTime)
        reparse()
    }

    private func presentImporter() {
        importError = nil
        showLyricsImporter = true
    }

    private func openLyricsSearch() {
        importError = nil
        showLyricsSearch = true
    }

    private func importLyricsFile(at url: URL) {
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let decoded = LyricsImportContent.decodeText(data) else {
                importError = "Could not read lyrics from \(url.lastPathComponent)."
                return
            }
            let clean = decoded.replacingOccurrences(of: "\u{FEFF}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                importError = "\(url.lastPathComponent) has no lyrics text."
                return
            }
            let parseDuration: Double? = (player.currentTrackId == track.id && player.duration > 0)
                ? player.duration
                : (track.duration > 0 ? track.duration : nil)
            let parsedResult = LyricsParser.detectAndParseLyrics(clean, audioDurationSec: parseDuration)
            guard let raw = parsedResult.lyricsRaw, !raw.isEmpty else {
                importError = "Could not parse lyrics from \(url.lastPathComponent)."
                return
            }
            let source = LyricsImportContent.source(for: clean, fileExtension: url.pathExtension)
            model.saveLyrics(trackId: track.id, lyricsRaw: raw, source: source)
            importError = nil
            clock.reset(to: player.currentTime)
            reparse()
        } catch {
            importError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func splitPlainLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func reparse() {
        guard let raw = rawLyrics, !raw.isEmpty else {
            parsed = ParsedLyrics()
            return
        }
        let dur: Double? = (player.currentTrackId == track.id && player.duration > 0)
            ? player.duration
            : (track.duration > 0 ? track.duration : nil)
        parsed = LyricsParser.detectAndParseLyrics(raw, audioDurationSec: dur)
    }
}

// MARK: - Dedicated lyrics file picker

/// File-mode document picker for lyric files only. It never allows folders or generic items.
private struct LyricsFilePickerRepresentable: UIViewControllerRepresentable {
    var contentTypes: [UTType]
    var onPicked: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        picker.modalPresentationStyle = .fullScreen
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (URL?) -> Void

        init(onPicked: @escaping (URL?) -> Void) {
            self.onPicked = onPicked
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPicked(nil)
        }
    }
}

// MARK: - Online lyrics search sheet

/// Interactive search sheet shown inside Now Playing. It lists results from Paxsenix,
/// BetterLyrics and LRCLIB, then applies a tapped result and closes.
private struct NowPlayingLyricsSearchSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    let track: Track
    let onApplied: () -> Void

    @State private var query: String
    @State private var results: [OnlineCandidate] = []
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var errorMessage: String?
    @State private var applyError: String?
    @State private var applyingId: String?

    init(track: Track, onApplied: @escaping () -> Void = {}) {
        self.track = track
        self.onApplied = onApplied
        let prefill = [track.title, track.artist]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        _query = State(initialValue: prefill)
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 12) {
                header
                searchBar
                if let applyError, !applyError.isEmpty {
                    Text(applyError)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.red.opacity(0.28))
                        )
                }
                content
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 10)
        }
        .task {
            if !hasSearched {
                await runSearch()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Search Lyrics")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(track.title) • \(track.artist)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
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
            .accessibilityLabel("Close")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                TextField("Song title or artist", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(.white)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { Task { await runSearch() } }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    )
            )
            Button {
                Task { await runSearch() }
            } label: {
                HStack(spacing: 6) {
                    if isSearching {
                        ProgressView().tint(.black).scaleEffect(0.8)
                    }
                    Text("Search")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(Capsule().fill(Color.white))
            }
            .buttonStyle(.plain)
            .disabled(isSearching)
        }
    }

    @ViewBuilder
    private var content: some View {
        if isSearching || !hasSearched {
            VStack(spacing: 12) {
                Spacer()
                ProgressView().tint(.white)
                Text("Searching Paxsenix, BetterLyrics & LRCLIB…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
        } else if results.isEmpty, let errorMessage, !errorMessage.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Color.orange.opacity(0.85))
                Text("Search failed")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                Text(errorMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Button {
                    Task { await runSearch() }
                } label: {
                    SecondaryButtonLabel(title: "Try Again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if results.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "text.quote")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
                Text("No lyrics found")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                Text("No matching lyrics came back for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”. Try a different title or artist.")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(results) { candidate in
                        resultRow(candidate)
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func resultRow(_ c: OnlineCandidate) -> some View {
        let isApplying = applyingId == c.id
        return Button {
            applyCandidate(c)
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
                        PillBadge(text: c.sourceLabel, color: sourceColor(c.source))
                        PillBadge(text: c.formatLabel, color: .white)
                        if c.isSynced {
                            PillBadge(text: "Synced", color: .green)
                        }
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
                if isApplying {
                    ProgressView().tint(.white).padding(.top, 4)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.top, 2)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(applyingId != nil)
    }

    private func sourceColor(_ source: OnlineSource) -> Color {
        switch source {
        case .paxsenix: return .orange
        case .betterlyrics: return .cyan
        case .lrclib: return .green
        }
    }

    @MainActor
    private func runSearch() async {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            results = []
            errorMessage = nil
            applyError = nil
            hasSearched = true
            isSearching = false
            return
        }
        isSearching = true
        errorMessage = nil
        applyError = nil
        let duration: Double = (player.currentTrackId == track.id && player.duration > 0)
            ? player.duration
            : track.duration
        let res = await OnlineLyricsAPI.searchOnlineTtmlMatches(
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: duration,
            customQuery: clean,
            forceRefresh: true,
            includeAlternatives: true,
            appleTrackId: track.appleTrackId,
            onStatus: nil
        )
        results = res.matches
        isSearching = false
        hasSearched = true
        if res.matches.isEmpty && res.status == "error" {
            errorMessage = res.statusMessage.isEmpty
                ? "All lyrics sources failed. Check your connection and try again."
                : res.statusMessage
        } else if res.matches.isEmpty && !res.errors.isEmpty {
            errorMessage = res.errors.joined(separator: "\n")
        } else {
            errorMessage = nil
        }
    }

    private func applyCandidate(_ candidate: OnlineCandidate) {
        guard applyingId == nil else { return }
        applyingId = candidate.id
        applyError = nil
        let duration: Double = (player.currentTrackId == track.id && player.duration > 0)
            ? player.duration
            : track.duration
        Task {
            let res = await OnlineLyricsAPI.fetchAndParseOnlineLyrics(
                candidate: candidate,
                trackTitle: track.title,
                trackArtist: track.artist,
                trackDuration: duration > 0 ? duration : nil,
                forceRefresh: false
            )
            await MainActor.run {
                applyingId = nil
                if res.status == "found", let raw = res.lyricsRaw, !raw.isEmpty {
                    let source: LyricsSource = res.lyricsFormat == .lrc ? .lrc : (res.lyricsFormat == .plain ? .manual : .ttml)
                    model.saveLyrics(trackId: track.id, lyricsRaw: raw, source: source, rawLyricFile: candidate.rawLyricFile)
                    model.activeOnlineFileByTrack[track.id] = candidate.rawLyricFile
                    onApplied()
                    dismiss()
                } else {
                    applyError = res.message.isEmpty
                        ? "Could not load lyrics from \(candidate.sourceLabel)."
                        : res.message
                }
            }
        }
    }
}

// MARK: - Synced lyric timing helpers

private func nowPlayingEffectiveEndTime(for line: LyricLine, at index: Int, in lines: [LyricLine]) -> Double {
    if let e = line.endTime, e.isFinite, e > line.startTime { return e }
    if index + 1 < lines.count, lines[index + 1].startTime > line.startTime {
        return lines[index + 1].startTime
    }
    return line.startTime + 6.0
}

/// Every line whose time window contains the current time stays active, so overlapping lines light up together.
private func nowPlayingActiveLineSet(in lines: [LyricLine], at t: Double) -> Set<Int> {
    guard !lines.isEmpty else { return [] }
    var active = Set<Int>()
    for (i, line) in lines.enumerated() {
        let end = nowPlayingEffectiveEndTime(for: line, at: i, in: lines)
        if t >= line.startTime - 0.02 && t <= end + 0.02 {
            active.insert(i)
        }
    }
    return active
}

private func nowPlayingLineIndex(in lines: [LyricLine], at time: Double) -> Int {
    guard !lines.isEmpty else { return 0 }
    var low = 0
    var high = lines.count - 1
    var answer = 0
    while low <= high {
        let mid = (low + high) / 2
        if lines[mid].startTime <= time {
            answer = mid
            low = mid + 1
        } else {
            high = mid - 1
        }
    }
    return answer
}

// MARK: - Synced lyric list

/// Renders synced lines inline on the native display refresh rate. Each row is Equatable,
/// so inactive lines only re-render when their active or past state changes.
private struct NowPlayingSyncedLyricsView: View {
    let lines: [LyricLine]
    let clock: LyricClock
    let offsetSeconds: Double
    let wordSyncEnabled: Bool

    @EnvironmentObject private var player: PlayerEngine
    @State private var userScrolledRecently = false
    @State private var lastUserScrollAt = Date.distantPast

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !player.isPlaying)) { timeline in
            let t = lyricTime(at: timeline.date)
            let active = nowPlayingActiveLineSet(in: lines, at: t)
            let currentIdx = nowPlayingLineIndex(in: lines, at: t)
            ScrollViewReader { proxy in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        LazyVStack(spacing: 22) {
                            Color.clear.frame(height: 24)
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                let isActive = active.contains(index)
                                let end = nowPlayingEffectiveEndTime(for: line, at: index, in: lines)
                                NowPlayingLyricLineRow(
                                    line: line,
                                    isActive: isActive,
                                    isPast: !isActive && t > end,
                                    time: isActive && wordSyncEnabled && !(line.words ?? []).isEmpty ? t : 0,
                                    wordSyncEnabled: wordSyncEnabled,
                                    onTap: { handleTap(line: line, index: index, proxy: proxy) }
                                )
                                .equatable()
                                .id(index)
                            }
                            Color.clear.frame(height: 72)
                        }
                        .padding(.horizontal, 22)
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.hidden)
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
                    .onChange(of: currentIdx) { _, newIndex in
                        guard !userScrolledRecently else { return }
                        withAnimation(.easeInOut(duration: 0.5)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            proxy.scrollTo(currentIdx, anchor: .center)
                        }
                    }

                    if userScrolledRecently {
                        Button {
                            userScrolledRecently = false
                            withAnimation(.easeInOut(duration: 0.45)) {
                                proxy.scrollTo(currentIdx, anchor: .center)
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
                        .padding(.bottom, 8)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: userScrolledRecently)
            }
        }
    }

    private func lyricTime(at date: Date) -> Double {
        max(0, clock.time(at: date) - offsetSeconds)
    }

    private func handleTap(line: LyricLine, index: Int, proxy: ScrollViewProxy) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()

        let desired = max(0, line.startTime + offsetSeconds)
        let upper = player.duration > 0 ? player.duration : desired
        let target = min(desired, upper)
        clock.reset(to: target)
        player.seek(to: target)
        if !player.isPlaying {
            player.resume()
        }

        lastUserScrollAt = .distantPast
        userScrolledRecently = false
        withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

/// One lyric line. Equatable so inactive lines never re-render while the active line animates.
private struct NowPlayingLyricLineRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    let isPast: Bool
    let time: Double
    let wordSyncEnabled: Bool
    let onTap: () -> Void

    static func == (lhs: NowPlayingLyricLineRow, rhs: NowPlayingLyricLineRow) -> Bool {
        lhs.line == rhs.line &&
        lhs.isActive == rhs.isActive &&
        lhs.isPast == rhs.isPast &&
        lhs.time == rhs.time &&
        lhs.wordSyncEnabled == rhs.wordSyncEnabled
    }

    private var words: [LyricWord] { line.words ?? [] }

    var body: some View {
        Group {
            if !words.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                        wordView(word)
                    }
                }
                .font(Font.system(size: 25, weight: .bold))
            } else {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(Font.system(size: 25, weight: .bold))
                    .foregroundStyle(isActive ? Color.white : (isPast ? Color.white.opacity(0.56) : Color.white.opacity(0.30)))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .opacity(line.isBackground ? 0.72 : 1.0)
        .scaleEffect(isActive ? 1.04 : 0.96, anchor: .center)
        .animation(.easeOut(duration: 0.22), value: isActive)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    @ViewBuilder
    private func wordView(_ word: LyricWord) -> some View {
        if isActive && wordSyncEnabled {
            let start = word.startTime
            let floorEnd = start + 0.05
            let end = Swift.max(word.endTime ?? floorEnd, floorEnd)
            let progress = min(1, max(0, (time - start) / max(0.05, end - start)))
            Text(word.text)
                .foregroundStyle(wordGradient(progress: progress, started: time >= start))
        } else {
            Text(word.text)
                .foregroundStyle(isActive ? Color.white : (isPast ? Color.white.opacity(0.56) : Color.white.opacity(0.30)))
        }
    }

    private func wordGradient(progress: Double, started: Bool) -> LinearGradient {
        let lit = Color.white
        let dim = Color.white.opacity(0.32)
        if !started || progress >= 1 {
            let c = started ? lit : dim
            return LinearGradient(stops: [.init(color: c, location: 0), .init(color: c, location: 1)], startPoint: .leading, endPoint: .trailing)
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

// MARK: - Lyrics editor sheet

private struct NowPlayingLyricsEditorSheet: View {
    let title: String
    @Binding var text: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Cancel", action: onCancel)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Button("Save", action: onSave)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
                Text("Paste LRC, TTML or plain lyrics. TTML spans with begin/end enable word-by-word sync.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $text)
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
}
